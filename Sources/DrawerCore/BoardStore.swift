import Combine
import CoreGraphics
import Foundation

public struct BoardMetrics: Equatable, Sendable {
    public static let smoothLayerBudget = 320
    public static let smoothAreaBudget = 2_000_000

    public var itemCount: Int
    public var textCount: Int
    public var imageCount: Int
    public var jsonBytes: Int
    public var mediaBytes: Int
    public var canvasLayerCount: Int
    public var canvasPointArea: Int

    public var totalBytes: Int { jsonBytes + mediaBytes }

    public var canvasLoadPercent: Int {
        guard itemCount > 0 else { return 0 }
        let layerLoad = Double(canvasLayerCount) / Double(Self.smoothLayerBudget)
        let areaLoad = Double(canvasPointArea) / Double(Self.smoothAreaBudget)
        return min(999, max(1, Int((max(layerLoad, areaLoad) * 100).rounded())))
    }
}

/// Holds the idea board and saves it to `board.json`. Modeled on NotesStore:
/// loads on demand, autosaves with a debounce so a burst of drags is one write,
/// and flushes on teardown via `saveNow`. IO is injected so tests never touch
/// disk. The app is the only writer, so there is no file watcher.
@MainActor
public final class BoardStore: ObservableObject {
    @Published public private(set) var document = BoardDocument()
    /// Bumped only when something other than the canvas moves the camera: a
    /// board switch, the zoom buttons, undo/redo, a load. The canvas owns the
    /// viewport during a gesture and ignores store values it did not ask for,
    /// so it needs this to tell a programmatic move from the echo of its own
    /// commit. Its own `setViewport` commits never bump it.
    @Published public private(set) var viewportRevision = 0

    public let directory: URL
    public var boardFile: URL { directory.appendingPathComponent("board.json") }
    public var mediaDirectory: URL { directory.appendingPathComponent("media", isDirectory: true) }
    public var activeBoardName: String { document.activeBoard.name }

    private let readData: (URL) throws -> Data
    private let writeData: (Data, URL) throws -> Void
    private let now: () -> Date
    private let debounce: TimeInterval
    private var saveTask: Task<Void, Never>?
    /// board.json exists but `load` could not read it.
    private var isUnread = false
    private let persistenceQueue = DispatchQueue(label: "drawer.board.persistence", qos: .utility)
    /// Handed to the persistence queue so a late debounced write can see what
    /// already landed. Only ever touched from that serial queue.
    private let writeLog = WriteLog()
    private var generationCounter = 0
    private var cachedMetrics: (MetricsKey, BoardMetrics)?
    /// Counts cache misses in `metrics(for:)`. Tests read it to prove a repeat
    /// call did not re-encode the board.
    private(set) var metricsComputeCount = 0

    public convenience init(directory: URL, debounce: TimeInterval = 0.4) {
        self.init(
            directory: directory,
            debounce: debounce,
            readData: { try Data(contentsOf: $0) },
            writeData: { data, url in
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try data.write(to: url, options: .atomic)
            },
            now: { Date() }
        )
    }

    init(
        directory: URL,
        debounce: TimeInterval,
        readData: @escaping (URL) throws -> Data,
        writeData: @escaping (Data, URL) throws -> Void,
        now: @escaping () -> Date
    ) {
        self.directory = directory
        self.debounce = max(0, debounce)
        self.readData = readData
        self.writeData = writeData
        self.now = now
    }

    /// Reads board.json into memory. A missing or unreadable file leaves an
    /// empty board. An unreadable one stays put until the first edit, since it
    /// may only be an iCloud file that is offline right now.
    public func load() {
        guard let data = try? readData(boardFile),
              let doc = try? Self.decoder.decode(BoardDocument.self, from: data)
        else {
            isUnread = FileManager.default.fileExists(atPath: boardFile.path)
            document = BoardDocument()
            viewportRevision += 1
            return
        }
        isUnread = false
        document = doc
        viewportRevision += 1
    }

    /// Write immediately, cancelling any pending debounce. Call on teardown.
    /// Blocks until the bytes are down, which is the point: the app is quitting
    /// and an async write would not survive it.
    public func saveNow() {
        guard !isUnread else { return }
        saveTask?.cancel()
        saveTask = nil
        let doc = document
        let generation = nextGeneration()
        persistenceQueue.sync { [writeData, boardFile, writeLog] in
            guard writeLog.claim(generation) else { return }
            Self.encodeAndWrite(doc, to: boardFile, writeData: writeData)
        }
    }

    /// Puts the cards waiting in `inbox/` on their boards, making a board that
    /// does not exist yet, as one undo step. A card's file is deleted only once
    /// board.json holds it, and a card already on a board is not added twice.
    public func importInbox() {
        guard !isUnread else { return }
        let pending = BoardInbox.pending(in: directory)
        guard !pending.isEmpty else { return }
        let known = Set(document.boards.flatMap { $0.items.map(\.id) })
        let fresh = pending.map(\.request).filter { !known.contains($0.id) }
        if !fresh.isEmpty { snapshot() }
        for request in fresh {
            let index: Int
            if let found = document.boards.firstIndex(where: {
                $0.name.caseInsensitiveCompare(request.board) == .orderedSame
            }) {
                index = found
            } else {
                document.boards.append(BoardRecord(name: request.board))
                index = document.boards.count - 1
            }
            let items = document.boards[index].items
            let spot = Self.freeSpot(among: items)
            document.boards[index].items.append(BoardItem(
                id: request.id, kind: .text,
                x: Double(spot.x), y: Double(spot.y), width: 220, height: 140,
                z: (items.map(\.z).max() ?? 0) + 1, created: now(),
                title: request.title, body: request.body, color: request.color))
        }
        saveTask?.cancel()
        saveTask = nil
        guard let data = try? Self.encoder.encode(document),
              (try? writeOrdered(data, generation: nextGeneration())) != nil
        else { return }
        for file in pending { try? FileManager.default.removeItem(at: file.url) }
    }

    /// The first open slot in rows of five, reading from the board's top left.
    private static func freeSpot(among items: [BoardItem]) -> CGPoint {
        let left = items.map(\.x).min() ?? 0
        let top = items.map { $0.y + $0.height }.max() ?? 0
        var n = 0
        while true {
            let slot = CGRect(
                x: left + Double(n % 5) * 240, y: top - 140 - Double(n / 5) * 160,
                width: 220, height: 140)
            let taken = items.contains {
                CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height).intersects(slot)
            }
            if !taken { return slot.origin }
            n += 1
        }
    }

    // MARK: mutations

    @discardableResult
    public func addBoard() -> BoardRecord {
        snapshot()
        let board = BoardRecord(name: nextBoardName())
        document.boards.append(board)
        document.activeBoardID = board.id
        viewportRevision += 1
        scheduleSave()
        return board
    }

    public func selectBoard(_ id: UUID) {
        guard document.activeBoardID != id,
              document.boards.contains(where: { $0.id == id })
        else { return }
        document.activeBoardID = id
        viewportRevision += 1
        scheduleSave()
    }

    public func removeBoard(_ id: UUID) {
        guard document.boards.count > 1,
              let index = document.boards.firstIndex(where: { $0.id == id })
        else { return }
        snapshot()
        let wasActive = document.activeBoardID == id
        document.boards.remove(at: index)
        if wasActive {
            document.activeBoardID = document.boards[min(index, document.boards.count - 1)].id
            viewportRevision += 1
        }
        scheduleSave()
    }

    public func renameBoard(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let index = document.boards.firstIndex(where: { $0.id == id }),
              document.boards[index].name != trimmed
        else { return }
        snapshot()
        document.boards[index].name = trimmed
        scheduleSave()
    }

    /// Size and render-load numbers for the board popover. The JSON size covers
    /// the whole record (name and viewport included) and the media size comes
    /// off disk, so the cache key has to carry both: keying on items alone
    /// returned a stale size after a rename or an externally replaced image.
    /// Stat calls are cheap and always run; only the encode is cached.
    public func metrics(for board: BoardRecord) -> BoardMetrics {
        let files = Set(board.items.compactMap(\.file)).sorted()
        let media = files.map { MediaStamp(file: $0, url: directory.appendingPathComponent($0)) }
        let key = MetricsKey(board: board, media: media)
        if let cachedMetrics, cachedMetrics.0 == key { return cachedMetrics.1 }
        metricsComputeCount += 1
        let jsonBytes = (try? Self.encoder.encode(board).count) ?? 0
        let mediaBytes = media.reduce(0) { $0 + $1.size }
        let textCount = board.items.filter { $0.kind == .text }.count
        let imageCount = board.items.filter { $0.kind == .image }.count
        let canvasPointArea = board.items.reduce(0) { total, item in
            total + Int((item.width * item.height).rounded())
        }
        let result = BoardMetrics(
            itemCount: board.items.count,
            textCount: textCount,
            imageCount: imageCount,
            jsonBytes: jsonBytes,
            mediaBytes: mediaBytes,
            canvasLayerCount: 5 + board.items.count * 2,
            canvasPointArea: canvasPointArea
        )
        cachedMetrics = (key, result)
        return result
    }

    /// Media files no board or current undo/redo step still references.
    public var unreferencedMedia: [URL] {
        let documents = [document] + undoStack + redoStack
        let referenced = Set(documents.flatMap {
            $0.boards.flatMap { $0.items.compactMap(\.file) }
        })
        let files = try? FileManager.default.contentsOfDirectory(
            at: mediaDirectory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )
        return (files ?? []).filter { file in
            let isFile = try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile
            return isFile == true && !referenced.contains("media/" + file.lastPathComponent)
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    public func removeUnreferencedMedia() throws {
        for file in unreferencedMedia {
            try FileManager.default.removeItem(at: file)
        }
    }

    /// Replace every board with a fresh empty document and remove its media.
    /// Other files beside board.json in a user-chosen folder are left alone.
    public func clear() throws {
        let empty = BoardDocument()
        let data = try Self.encoder.encode(empty)

        saveTask?.cancel()
        saveTask = nil
        isUnread = false
        document = empty
        viewportRevision += 1
        undoStack.removeAll()
        redoStack.removeAll()
        // Through the same ordered writer as every other save, so a debounced
        // write still in flight cannot land after this and resurrect the board.
        try writeOrdered(data, generation: nextGeneration())

        if FileManager.default.fileExists(atPath: mediaDirectory.path) {
            try FileManager.default.removeItem(at: mediaDirectory)
        }
    }

    @discardableResult
    public func addText(
        title: String, body: String, at point: CGPoint? = nil, color: String? = nil
    ) -> BoardItem {
        snapshot()
        let p = point ?? cascadePoint()
        let item = BoardItem(
            kind: .text,
            x: Double(p.x), y: Double(p.y),
            width: 220, height: 140,
            z: nextZ(), created: now(),
            title: title,
            body: body.isEmpty ? nil : body,
            color: color
        )
        document.items.append(item)
        scheduleSave()
        return item
    }

    @discardableResult
    public func addImage(
        file: String,
        naturalSize: CGSize,
        displaySize: CGSize,
        at point: CGPoint
    ) -> BoardItem {
        snapshot()
        let item = BoardItem(
            kind: .image,
            x: Double(point.x), y: Double(point.y),
            width: Double(displaySize.width), height: Double(displaySize.height),
            z: nextZ(), created: now(),
            file: file,
            naturalWidth: Double(naturalSize.width),
            naturalHeight: Double(naturalSize.height)
        )
        document.items.append(item)
        scheduleSave()
        return item
    }

    public func updateText(_ id: UUID, title: String, body: String) {
        guard let i = index(of: id) else { return }
        snapshot()
        document.items[i].title = title
        document.items[i].body = body.isEmpty ? nil : body
        scheduleSave()
    }

    public func setColor(_ id: UUID, _ color: String?) {
        guard let i = index(of: id) else { return }
        snapshot()
        document.items[i].color = color
        scheduleSave()
    }

    public func setFontSize(_ id: UUID, _ size: Double) {
        guard let i = index(of: id) else { return }
        snapshot()
        document.items[i].fontSize = size
        scheduleSave()
    }

    public func move(_ id: UUID, to point: CGPoint) {
        guard let i = index(of: id) else { return }
        snapshot()
        document.items[i].x = Double(point.x)
        document.items[i].y = Double(point.y)
        scheduleSave()
    }

    /// Move and resize in one undoable step (the grip drag commits here).
    /// `fontSize` is optional and normally nil; text wraps to the box instead.
    public func moveAndResize(_ id: UUID, to rect: CGRect, fontSize: Double? = nil) {
        guard let i = index(of: id) else { return }
        snapshot()
        document.items[i].x = Double(rect.minX)
        document.items[i].y = Double(rect.minY)
        document.items[i].width = Double(rect.width)
        document.items[i].height = Double(rect.height)
        if let fontSize { document.items[i].fontSize = fontSize }
        scheduleSave()
    }

    /// Move several items at once (marquee drag), as a single undo step.
    public func setPositions(_ positions: [UUID: CGPoint]) {
        guard !positions.isEmpty else { return }
        let changed = document.items.contains { item in
            guard let p = positions[item.id] else { return false }
            return item.x != Double(p.x) || item.y != Double(p.y)
        }
        guard changed else { return }
        snapshot()
        for i in document.items.indices {
            guard let p = positions[document.items[i].id] else { continue }
            document.items[i].x = Double(p.x)
            document.items[i].y = Double(p.y)
        }
        scheduleSave()
    }

    /// Delete several items at once, as a single undo step.
    public func removeMany(_ ids: Set<UUID>) {
        guard ids.contains(where: { index(of: $0) != nil }) else { return }
        snapshot()
        document.items.removeAll { ids.contains($0.id) }
        scheduleSave()
    }

    public func bringToFront(_ id: UUID) {
        guard let i = index(of: id) else { return }
        document.items[i].z = nextZ()
        scheduleSave()
    }

    public func remove(_ id: UUID) {
        guard index(of: id) != nil else { return }
        snapshot()
        document.items.removeAll { $0.id == id }
        scheduleSave()
    }

    /// The canvas committing the camera it already drew. Does not bump the
    /// revision: the canvas must read this back as the echo of its own move,
    /// not as an order to snap somewhere.
    public func setViewport(_ viewport: BoardViewport) {
        guard document.viewport != viewport else { return }
        document.viewport = viewport
        scheduleSave()
    }

    /// Moves the camera from outside the canvas (zoom buttons, a restored
    /// board). Bumps the revision so the canvas applies it even mid-gesture.
    public func applyViewport(_ viewport: BoardViewport) {
        viewportRevision += 1
        guard document.viewport != viewport else { return }
        document.viewport = viewport
        scheduleSave()
    }

    /// Zoom by `factor`, clamped 0.25...4, keeping the content's center fixed on
    /// screen. Drives the +/- buttons; needs no view size.
    public func zoomBy(_ factor: CGFloat) {
        var vp = document.viewport
        let newZoom = min(4, max(0.25, vp.zoom * Double(factor)))
        let c = contentCenter()
        let screenX = vp.x + c.x * vp.zoom
        let screenY = vp.y + c.y * vp.zoom
        vp.zoom = newZoom
        vp.x = screenX - c.x * newZoom
        vp.y = screenY - c.y * newZoom
        applyViewport(vp)
    }

    private func contentCenter() -> (x: Double, y: Double) {
        guard !document.items.isEmpty else { return (0, 0) }
        let minX = document.items.map(\.x).min()!
        let minY = document.items.map(\.y).min()!
        let maxX = document.items.map { $0.x + $0.width }.max()!
        let maxY = document.items.map { $0.y + $0.height }.max()!
        return ((minX + maxX) / 2, (minY + maxY) / 2)
    }

    // MARK: undo / redo

    private var undoStack: [BoardDocument] = []
    private var redoStack: [BoardDocument] = []

    /// Snapshot the document before an edit. Pan/zoom and selection do not call
    /// this, so each undo step is a real edit, not a camera move.
    private func snapshot() {
        undoStack.append(document)
        if undoStack.count > 100 { undoStack.removeFirst() }
        redoStack.removeAll()
    }

    public func undo() {
        guard let prev = undoStack.popLast() else { return }
        redoStack.append(document)
        document = prev
        viewportRevision += 1
        scheduleSave()
    }

    public func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(document)
        document = next
        viewportRevision += 1
        scheduleSave()
    }

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }

    // MARK: helpers

    private func index(of id: UUID) -> Int? {
        document.items.firstIndex { $0.id == id }
    }

    /// New cards always land above whatever is already on the board.
    private func nextZ() -> Int {
        (document.items.map(\.z).max() ?? 0) + 1
    }

    private func nextBoardName() -> String {
        let names = Set(document.boards.map(\.name))
        var n = 2
        while names.contains("Board \(n)") { n += 1 }
        return "Board \(n)"
    }

    /// A spot near the current top-left of the view, cascaded a little so
    /// freshly parked ideas do not stack perfectly on top of each other.
    private func cascadePoint() -> CGPoint {
        let step = Double(document.items.count % 6) * 22
        let inset = 40.0 + step
        let v = document.viewport
        return CGPoint(x: (inset - v.x) / v.zoom, y: (inset - v.y) / v.zoom)
    }

    /// Every write takes its number the moment its snapshot is taken, so the
    /// queue can tell an old snapshot from a new one no matter what order the
    /// debounce, a teardown `saveNow`, and `clear` reach it in.
    private func nextGeneration() -> Int {
        generationCounter += 1
        return generationCounter
    }

    private func scheduleSave() {
        if isUnread {
            let aside = directory.appendingPathComponent("board-unreadable-\(UUID().uuidString).json")
            guard (try? FileManager.default.moveItem(at: boardFile, to: aside)) != nil else { return }
            isUnread = false
        }
        saveTask?.cancel()
        let snapshot = document
        let generation = nextGeneration()
        let delay = debounce
        saveTask = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard !Task.isCancelled, let self else { return }
            self.persistenceQueue.async {
                [writeData = self.writeData, boardFile = self.boardFile, writeLog = self.writeLog] in
                guard writeLog.claim(generation) else { return }
                Self.encodeAndWrite(snapshot, to: boardFile, writeData: writeData)
            }
        }
    }

    /// Already-encoded bytes through the same ordered writer, so `clear` cannot
    /// be undone by a write that was queued before it. Throws what the injected
    /// writer throws, which is why it does not go through `encodeAndWrite`.
    private func writeOrdered(_ data: Data, generation: Int) throws {
        var thrown: Error?
        persistenceQueue.sync { [writeData, boardFile, writeLog] in
            guard writeLog.claim(generation) else { return }
            do { try writeData(data, boardFile) } catch { thrown = error }
        }
        if let thrown { throw thrown }
    }

    private nonisolated static func encodeAndWrite(
        _ doc: BoardDocument, to url: URL, writeData: (Data, URL) throws -> Void
    ) {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        guard let data = try? e.encode(doc) else { return }
        try? writeData(data, url)
    }

    private nonisolated static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    private nonisolated static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}

/// One media file as the metrics cache sees it. Size and modification date, so
/// a file swapped underneath us invalidates instead of reporting the old bytes.
private struct MediaStamp: Equatable {
    var file: String
    var size: Int
    var modified: Date?

    init(file: String, url: URL) {
        self.file = file
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
        modified = attributes?[.modificationDate] as? Date
    }
}

/// Everything `metrics(for:)` reads. Comparing the whole record is a value
/// compare over items already in memory, far cheaper than the JSON encode it
/// saves.
private struct MetricsKey: Equatable {
    var board: BoardRecord
    var media: [MediaStamp]
}

/// The highest write generation that has reached disk. A serial queue keeps
/// writes in the order they were submitted, but not in the order their
/// snapshots were taken: a debounced write scheduled before a `saveNow` can be
/// submitted after it. Stale writes drop themselves here instead.
/// ponytail: unchecked because the persistence queue is the only toucher.
final class WriteLog: @unchecked Sendable {
    private var landed = 0

    /// True if this generation is newer than whatever is already on disk.
    func claim(_ generation: Int) -> Bool {
        guard generation > landed else { return false }
        landed = generation
        return true
    }
}
