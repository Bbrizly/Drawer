import CoreGraphics
import XCTest
@testable import DrawerCore

@MainActor
final class BoardStoreTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeStore(
        debounce: TimeInterval = 0,
        onWrite: ((Data, URL) -> Void)? = nil
    ) -> BoardStore {
        BoardStore(
            directory: dir,
            debounce: debounce,
            readData: { try Data(contentsOf: $0) },
            writeData: { data, url in
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try data.write(to: url, options: .atomic)
                onWrite?(data, url)
            },
            now: { Date(timeIntervalSince1970: 0) }
        )
    }

    func testBatchMoveAndDeleteAreOneUndoStep() {
        let store = makeStore()
        let a = store.addText(title: "a", body: "", at: .zero)
        let b = store.addText(title: "b", body: "", at: .zero)
        store.setPositions([a.id: CGPoint(x: 10, y: 20), b.id: CGPoint(x: 30, y: 40)])
        XCTAssertEqual(store.document.items.first { $0.id == a.id }?.x, 10)
        XCTAssertEqual(store.document.items.first { $0.id == b.id }?.y, 40)
        store.undo() // one step undoes both moves
        XCTAssertEqual(store.document.items.first { $0.id == a.id }?.x, 0)
        store.removeMany([a.id, b.id])
        XCTAssertEqual(store.document.items.count, 0)
        store.undo() // one step brings both back
        XCTAssertEqual(store.document.items.count, 2)
    }

    func testUndoRedoRoundTrips() {
        let store = makeStore()
        store.addText(title: "one", body: "")
        store.addText(title: "two", body: "")
        XCTAssertEqual(store.document.items.count, 2)
        store.undo()
        XCTAssertEqual(store.document.items.map(\.title), ["one"])
        store.undo()
        XCTAssertEqual(store.document.items.count, 0)
        store.redo()
        XCTAssertEqual(store.document.items.map(\.title), ["one"])
        // A fresh edit clears the redo stack.
        store.addText(title: "three", body: "")
        store.redo() // no-op now
        XCTAssertEqual(store.document.items.map(\.title), ["one", "three"])
    }

    func testAddTextAppendsTextItem() {
        let store = makeStore()
        let item = store.addText(title: "Buy milk", body: "2%")
        XCTAssertEqual(store.document.items.count, 1)
        XCTAssertEqual(item.kind, .text)
        XCTAssertEqual(item.title, "Buy milk")
        XCTAssertEqual(item.body, "2%")
    }

    func testAddTextEmptyBodyIsNil() {
        let store = makeStore()
        let item = store.addText(title: "Solo", body: "")
        XCTAssertNil(item.body)
    }

    func testAddImageAppendsImageItem() {
        let store = makeStore()
        let item = store.addImage(
            file: "media/x.png",
            naturalSize: CGSize(width: 800, height: 600),
            displaySize: CGSize(width: 360, height: 270),
            at: CGPoint(x: 10, y: 20)
        )
        XCTAssertEqual(item.kind, .image)
        XCTAssertEqual(item.file, "media/x.png")
        XCTAssertEqual(item.width, 360, accuracy: 0.001)
    }

    func testMoveUpdatesPosition() {
        let store = makeStore()
        let item = store.addText(title: "a", body: "")
        store.move(item.id, to: CGPoint(x: 100, y: 200))
        XCTAssertEqual(store.document.items.first?.x, 100)
        XCTAssertEqual(store.document.items.first?.y, 200)
    }

    func testBringToFrontRaisesZAboveMax() {
        let store = makeStore()
        let a = store.addText(title: "a", body: "")
        let b = store.addText(title: "b", body: "")
        store.bringToFront(a.id)
        let za = store.document.items.first { $0.id == a.id }!.z
        let zb = store.document.items.first { $0.id == b.id }!.z
        XCTAssertGreaterThan(za, zb)
    }

    func testRemoveDeletesItem() {
        let store = makeStore()
        let a = store.addText(title: "a", body: "")
        store.remove(a.id)
        XCTAssertTrue(store.document.items.isEmpty)
    }

    func testRoundTripThroughDisk() {
        let store = makeStore()
        store.addText(title: "Idea", body: "ramble")
        store.addImage(
            file: "media/x.png",
            naturalSize: CGSize(width: 100, height: 100),
            displaySize: CGSize(width: 50, height: 50),
            at: CGPoint(x: 5, y: 6)
        )
        store.setViewport(BoardViewport(x: 12, y: 34, zoom: 1.5))
        store.saveNow()

        let reloaded = makeStore()
        reloaded.load()
        XCTAssertEqual(reloaded.document.items.count, 2)
        XCTAssertEqual(reloaded.document.viewport.zoom, 1.5, accuracy: 0.001)
        XCTAssertEqual(reloaded.document.items.first?.title, "Idea")
    }

    func testUnreadableBoardIsMovedAsideNotOverwritten() throws {
        let bad = Data("{ not a board".utf8)
        try bad.write(to: dir.appendingPathComponent("board.json"))
        let store = makeStore()
        store.load()
        store.addText(title: "New", body: "")
        store.saveNow()
        let kept = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("board-unreadable-") }
        XCTAssertEqual(try kept.map { try Data(contentsOf: $0) }, [bad])
    }

    func testBoardThatCannotBeReadOnceComesBack() throws {
        let first = makeStore()
        first.addText(title: "Mine", body: "")
        first.saveNow()
        try BoardInbox.add(BoardCardRequest(board: "Ideas", title: "Wait"), in: dir)

        struct Offline: Error {}
        let offline = BoardStore(
            directory: dir, debounce: 0, readData: { _ in throw Offline() },
            writeData: { try $0.write(to: $1) }, now: { Date() })
        offline.load()
        offline.importInbox()
        offline.saveNow()

        let back = makeStore()
        back.load()
        back.importInbox()
        XCTAssertEqual(back.document.items.map(\.title), ["Mine", "Wait"])
    }

    func testInboxCardsLandOnTheirBoardsOnceAndAreSaved() throws {
        let store = makeStore()
        store.addText(title: "Mine", body: "", at: .zero)
        let active = store.document.activeBoardID
        let cards = (0..<7).map { BoardCardRequest(board: "Lantern", title: "Card \($0)", color: "blue") }
        for card in cards { try BoardInbox.add(card, in: dir) }
        try BoardInbox.add(BoardCardRequest(board: "ideas", title: "Beside mine"), in: dir)
        store.importInbox()

        XCTAssertEqual(store.document.activeBoardID, active)
        XCTAssertEqual(store.document.boards.map(\.name), ["Ideas", "Lantern"])
        XCTAssertEqual(store.document.boards[0].items.count, 2)
        XCTAssertEqual(Set(store.document.boards[1].items.map(\.id)), Set(cards.map(\.id)))
        for board in store.document.boards {
            let rects = board.items.map { CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
            for i in rects.indices {
                XCTAssertFalse(rects[(i + 1)...].contains { $0.intersects(rects[i]) })
            }
        }
        let inbox = BoardInbox.directory(in: dir)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: inbox.path), [])

        // A file left by a crash after the save must not make a second card.
        try BoardInbox.add(cards[0], in: dir)
        let reloaded = makeStore()
        reloaded.load()
        reloaded.importInbox()
        XCTAssertEqual(reloaded.document.boards[1].items.count, 7)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: inbox.path), [])
    }

    func testInboxCardsWaitWhenTheBoardCannotBeSaved() throws {
        struct Boom: Error {}
        let store = BoardStore(
            directory: dir, debounce: 0, readData: { try Data(contentsOf: $0) },
            writeData: { _, _ in throw Boom() }, now: { Date() })
        try BoardInbox.add(BoardCardRequest(board: "Ideas", title: "Wait"), in: dir)
        store.importInbox()
        let inbox = BoardInbox.directory(in: dir)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: inbox.path).count, 1)
    }

    func testAddBoardSelectsEmptyBoardAndKeepsPreviousBoard() {
        let store = makeStore()
        let firstID = store.document.activeBoardID
        store.addText(title: "First", body: "")

        let second = store.addBoard()
        XCTAssertEqual(store.document.activeBoardID, second.id)
        XCTAssertEqual(store.activeBoardName, "Board 2")
        XCTAssertTrue(store.document.items.isEmpty)

        store.selectBoard(firstID)
        XCTAssertEqual(store.document.items.map(\.title), ["First"])
    }

    func testRemoveActiveBoardFallsBackAndKeepsOneBoard() {
        let store = makeStore()
        let firstID = store.document.activeBoardID
        let second = store.addBoard()

        store.removeBoard(second.id)
        XCTAssertEqual(store.document.activeBoardID, firstID)
        XCTAssertEqual(store.document.boards.count, 1)

        store.removeBoard(firstID)
        XCTAssertEqual(store.document.boards.count, 1, "The last board should not be deleted.")
    }

    func testRenameBoardTrimsAndIgnoresEmptyNames() {
        let store = makeStore()
        let id = store.document.activeBoardID

        store.renameBoard(id, to: "  Work  ")
        XCTAssertEqual(store.activeBoardName, "Work")

        store.renameBoard(id, to: "   ")
        XCTAssertEqual(store.activeBoardName, "Work")
    }

    func testBoardMetricsCountsStorageAndCanvasCost() throws {
        let media = dir.appendingPathComponent("media", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        try Data([1, 2, 3, 4]).write(to: media.appendingPathComponent("image.png"))

        let store = makeStore()
        _ = store.addText(title: "Text", body: "")
        _ = store.addImage(
            file: "media/image.png",
            naturalSize: CGSize(width: 100, height: 100),
            displaySize: CGSize(width: 50, height: 50),
            at: .zero
        )

        let metrics = store.metrics(for: store.document.activeBoard)
        XCTAssertEqual(metrics.itemCount, 2)
        XCTAssertEqual(metrics.textCount, 1)
        XCTAssertEqual(metrics.imageCount, 1)
        XCTAssertGreaterThan(metrics.jsonBytes, 0)
        XCTAssertEqual(metrics.mediaBytes, 4)
        XCTAssertEqual(metrics.canvasLayerCount, 9)
        XCTAssertEqual(metrics.canvasPointArea, 220 * 140 + 50 * 50)
        XCTAssertEqual(BoardMetrics.smoothLayerBudget, 320)
        XCTAssertEqual(BoardMetrics.smoothAreaBudget, 2_000_000)
        XCTAssertEqual(metrics.canvasLoadPercent, 3)
    }

    func testLoadMigratesLegacySingleBoardJSON() throws {
        let legacyID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let legacy = """
        {
          "version": 1,
          "viewport": { "x": 12, "y": 34, "zoom": 1.5 },
          "items": [
            {
              "id": "\(legacyID.uuidString)",
              "kind": "text",
              "x": 1,
              "y": 2,
              "width": 220,
              "height": 140,
              "z": 1,
              "created": "1970-01-01T00:00:00Z",
              "title": "Legacy"
            }
          ]
        }
        """
        try Data(legacy.utf8).write(to: dir.appendingPathComponent("board.json"))

        let store = makeStore()
        store.load()

        XCTAssertEqual(store.document.boards.count, 1)
        XCTAssertEqual(store.activeBoardName, "Ideas")
        XCTAssertEqual(store.document.viewport.zoom, 1.5, accuracy: 0.001)
        XCTAssertEqual(store.document.items.first?.id, legacyID)
        XCTAssertEqual(store.document.items.first?.title, "Legacy")
    }

    func testLoadMalformedGivesEmptyBoard() throws {
        let file = dir.appendingPathComponent("board.json")
        try Data("not json".utf8).write(to: file)
        let store = makeStore()
        store.load()
        XCTAssertTrue(store.document.items.isEmpty)
    }

    func testRapidMutationsCollapseToOneWrite() {
        var writes = 0
        let store = makeStore(debounce: 0.05) { _, _ in writes += 1 }
        store.addText(title: "a", body: "")
        store.addText(title: "b", body: "")
        store.addText(title: "c", body: "")

        let exp = expectation(description: "settled")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { exp.fulfill() }
        wait(for: [exp], timeout: 1.0)

        XCTAssertEqual(writes, 1, "debounce should collapse rapid mutations")
    }

    func testSaveNowWritesImmediately() {
        var writes = 0
        let store = makeStore(debounce: 10) { _, _ in writes += 1 }
        store.addText(title: "a", body: "")  // scheduled far in the future
        store.saveNow()
        XCTAssertEqual(writes, 1)
    }

    // MARK: media preservation

    private func makeMedia(_ store: BoardStore, _ name: String) throws -> URL {
        try FileManager.default.createDirectory(
            at: store.mediaDirectory, withIntermediateDirectories: true)
        let url = store.mediaDirectory.appendingPathComponent(name)
        try Data([1, 2, 3]).write(to: url)
        return url
    }

    func testAddingImageNeverDeletesItsOwnFile() throws {
        // Board media is user data. Adding a board item must never remove the
        // image file that was just persisted for it.
        let store = makeStore()
        store.addText(title: "seed", body: "")
        store.undo()
        let file = try makeMedia(store, "a.png")
        store.addImage(
            file: "media/a.png", naturalSize: .init(width: 10, height: 10),
            displaySize: .init(width: 10, height: 10), at: .zero)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testLoadKeepsInUseMediaAndUnreferencedFiles() throws {
        // Board media is user data. A launch-time cleanup cannot know whether
        // an unreferenced file is stale, temporarily unsaved, or about to be
        // relinked, so load must not delete it.
        let seed = makeStore()
        _ = try makeMedia(seed, "keep.png")
        seed.addImage(
            file: "media/keep.png", naturalSize: .init(width: 10, height: 10),
            displaySize: .init(width: 10, height: 10), at: .zero)
        seed.saveNow()
        let orphan = try makeMedia(seed, "old.png")

        makeStore().load()
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: seed.mediaDirectory.appendingPathComponent("keep.png").path))
    }

    func testDeletedImageMediaSurvivesNextLoad() throws {
        let seed = makeStore()
        let file = try makeMedia(seed, "a.png")
        let img = seed.addImage(
            file: "media/a.png", naturalSize: .init(width: 10, height: 10),
            displaySize: .init(width: 10, height: 10), at: .zero)
        seed.saveNow()

        seed.remove(img.id) // delete it; still undoable this session, so file stays
        seed.saveNow()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

        makeStore().load()
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testManualCleanupKeepsBoardAndUndoMedia() throws {
        let store = makeStore()
        let firstBoardFile = try makeMedia(store, "first.png")
        let secondBoardFile = try makeMedia(store, "second.png")
        let undoFile = try makeMedia(store, "undo.png")
        let orphan = try makeMedia(store, "orphan.png")

        store.addImage(
            file: "media/first.png", naturalSize: .init(width: 10, height: 10),
            displaySize: .init(width: 10, height: 10), at: .zero)
        store.addBoard()
        store.addImage(
            file: "media/second.png", naturalSize: .init(width: 10, height: 10),
            displaySize: .init(width: 10, height: 10), at: .zero)
        let undoItem = store.addImage(
            file: "media/undo.png", naturalSize: .init(width: 10, height: 10),
            displaySize: .init(width: 10, height: 10), at: .zero)
        store.remove(undoItem.id)

        XCTAssertEqual(store.unreferencedMedia.map(\.lastPathComponent), ["orphan.png"])
        try store.removeUnreferencedMedia()

        XCTAssertTrue(FileManager.default.fileExists(atPath: firstBoardFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondBoardFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: undoFile.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
    }

    func testClearResetsBoardAndKeepsOtherFolderFiles() throws {
        let store = makeStore()
        let image = try makeMedia(store, "image.png")
        let other = dir.appendingPathComponent("keep-me.txt")
        try Data("mine".utf8).write(to: other)
        store.addImage(
            file: "media/image.png", naturalSize: .init(width: 10, height: 10),
            displaySize: .init(width: 10, height: 10), at: .zero)
        store.addBoard()

        try store.clear()

        XCTAssertEqual(store.document.boards.count, 1)
        XCTAssertTrue(store.document.items.isEmpty)
        XCTAssertFalse(store.canUndo)
        XCTAssertFalse(FileManager.default.fileExists(atPath: image.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))

        let reloaded = makeStore()
        reloaded.load()
        XCTAssertTrue(reloaded.document.items.isEmpty)
    }
}
