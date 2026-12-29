import Combine
import Foundation

/// The drawer file as the UI sees it. Owns the published sections, the watcher
/// and the day-change observers; every read, write and parse belongs to
/// `TodoFileWorker` and happens off this actor.
///
/// Operations are chained rather than fired independently, so a burst of
/// toggles hits the file in the order the user made them, and a slow reload
/// started before an edit can never publish over the edit's result.
@MainActor
public final class TodoStore: ObservableObject {
    @Published public private(set) var todayItems: [TodoItem] = []
    @Published public private(set) var carriedItems: [TodoItem] = []
    @Published public private(set) var upcomingItems: [TodoItem] = []
    @Published public private(set) var upcomingLabel: String = ""
    @Published public private(set) var backlogItems: [TodoItem] = []
    @Published public private(set) var archiveItems: [TodoItem] = []
    @Published public private(set) var statusMessage: String?

    public private(set) var fileURL: URL
    private var watcher: FileWatcher
    private let todayProvider: @MainActor () -> String
    private let worker: TodoFileWorker
    /// Bumped by `updateFileURL`. Work already in flight against the old file
    /// finishes harmlessly instead of publishing tasks from a file we no longer
    /// show.
    private var fileToken = 0
    /// The tail of the file chain, off the main actor. Each new operation
    /// awaits this one, so transactions reach the disk in the order they were
    /// asked for. Nothing in it touches the main actor, which is what lets
    /// teardown block the main thread until it drains.
    private var fileChain: Task<TodoFileOutcome, Never>?
    /// The tail of the publish chain, on the main actor. Each publish awaits
    /// its own file operation and the publish before it, so the UI sees results
    /// in the same order.
    private var publishChain: Task<Void, Never>?
    /// Operations accepted and not yet published.
    private var pending = 0
    /// Deletes queued but not yet published. Every command captured against the
    /// display sits one row higher for each of these, so its position has to be
    /// shifted down before it runs. Each entry is dropped when its own delete
    /// publishes, because from then on the display already counts without it.
    private(set) var pendingDeletes: [(section: String, ordinal: Int)] = []
    /// The position numbering the visible items belong to. Commands carry it so
    /// the worker can tell them whether it still holds.
    private var displayEpoch = 0
    private var calendarObservers: [NSObjectProtocol] = []

    /// The sections as the file last said, before pending edits are drawn on
    /// top. The published arrays are these plus `patches`.
    private var base = TodoSections()
    /// Row identity that survives a toggle or rename, keyed by `TodoItem.id`.
    /// The id holds the raw line, so it changes with every edit; the list keys
    /// its rows (and their expanded and editing state) by this instead.
    private var rowIDs: [String: String] = [:]
    private var nextRowID = 0
    /// Edits the user made that the file has not confirmed yet, oldest first.
    /// Each one is shown right away and dropped when its own queued operation
    /// publishes: by then the file either has it (success) or never will.
    private var patches: [(seq: Int, row: String, patch: TodoPatch)] = []
    private var nextPatch = 0

    public convenience init(
        fileURL: URL,
        todayProvider: @escaping @MainActor () -> String = TodoStore.localToday
    ) {
        self.init(
            fileURL: fileURL,
            todayProvider: todayProvider,
            readData: { try Data(contentsOf: $0) },
            writeData: { try $0.write(to: $1, options: .atomic) }
        )
    }

    init(
        fileURL: URL,
        todayProvider: @escaping @MainActor () -> String,
        readData: @escaping (URL) throws -> Data,
        writeData: @escaping (Data, URL) throws -> Void
    ) {
        self.fileURL = fileURL
        self.watcher = FileWatcher(
            directory: fileURL.deletingLastPathComponent(), pollFile: fileURL)
        self.todayProvider = todayProvider
        self.worker = TodoFileWorker(
            fileURL: fileURL, readData: readData, writeData: writeData)
    }

    /// Switches the backing file at runtime (settings change). Rewires the
    /// directory watcher and reloads immediately.
    public func updateFileURL(_ url: URL) {
        guard url != fileURL else { return }
        watcher.stop()
        fileURL = url
        fileToken += 1
        // Pending edits, row identities and delete shifts belong to the old file.
        patches.removeAll()
        rowIDs = [:]
        pendingDeletes.removeAll()
        refreshDisplay()
        watcher = FileWatcher(directory: url.deletingLastPathComponent(), pollFile: url)
        watcher.onChange = { [weak self] in self?.reload() }
        watcher.start()
        let today = todayProvider()
        enqueue { worker in
            // Two calls, but nothing else can reach the worker between them:
            // the next queued operation is waiting on this whole closure.
            await worker.setFileURL(url)
            return await worker.reload(today: today)
        }
    }

    /// One cached day formatter. Building a DateFormatter is the expensive
    /// part; re-assigning the time zone per call is cheap and keeps a system
    /// time zone change from going stale (the calendar observers reload, and
    /// this picks up the new zone on the next call).
    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        // POSIX locale so day keys are Gregorian on any system calendar.
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = .current
        return f
    }()

    public static func localToday() -> String {
        dayFormatter.timeZone = .current
        return dayFormatter.string(from: Date())
    }

    public func start() {
        watcher.onChange = { [weak self] in self?.reload() }
        watcher.start()
        startCalendarObservers()
        reload()
    }

    public func stop() {
        watcher.stop()
        calendarObservers.forEach(NotificationCenter.default.removeObserver)
        calendarObservers.removeAll()
    }

    /// Waits until every queued file operation has finished and been applied.
    /// The UI never needs this: it just gets the publish when it lands. Tests
    /// do.
    public func settle() async {
        await publishChain?.value
    }

    /// Blocks the caller until every file operation already accepted has been
    /// written. For teardown: `applicationWillTerminate` runs on the main
    /// thread and the process dies the moment it returns, so a toggle queued a
    /// keystroke earlier has to land first. Blocking here is safe because the
    /// write chain never touches the main actor. The publishes that would
    /// follow are abandoned along with the UI.
    @discardableResult
    public func flushPendingWrites(timeout: TimeInterval = 5) -> Bool {
        guard let chain = fileChain else { return true }
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            _ = await chain.value
            done.signal()
        }
        guard done.wait(timeout: .now() + timeout) == .success else {
            // A stalled volume. Quitting anyway beats hanging the quit, but say
            // so: this is the one path where an accepted edit is still lost.
            NSLog("Drawer: gave up waiting for queued task writes after %.0fs", timeout)
            return false
        }
        return true
    }

    public func reload() {
        let today = todayProvider()
        enqueue { await $0.reload(today: today) }
    }

    public func toggle(_ item: TodoItem) {
        let target = target(for: item)
        mutate(showing: .toggle, on: item) { data, ours in
            try TodoWriteback.toggle(target: target.trusting(ours), in: data)
        }
    }

    public func delete(_ item: TodoItem) {
        let target = target(for: item)
        let shifting = target.ordinal != nil
        if let ordinal = target.ordinal {
            pendingDeletes.append((item.sectionDate, ordinal))
        }
        mutate(retiringADelete: shifting, showing: .delete, on: item) { data, ours in
            try TodoWriteback.delete(target: target.trusting(ours), in: data)
        }
    }

    /// The item's row identity: stable across toggles, renames and note edits,
    /// unlike `id`. Key list rows by this.
    public func rowID(for item: TodoItem) -> String { rowIDs[item.id] ?? item.id }

    /// Looks up a currently displayed item by its id, across every section.
    /// Lets the swipe coordinator act on a row it only knows by id.
    public func item(withID id: String) -> TodoItem? {
        for items in [todayItems, carriedItems, upcomingItems, backlogItems, archiveItems] {
            if let hit = items.first(where: { $0.id == id }) { return hit }
        }
        return nil
    }

    public func setInProgress(_ item: TodoItem, _ inProgress: Bool) {
        let target = target(for: item)
        mutate(showing: .inProgress(inProgress), on: item) { data, ours in
            try TodoWriteback.setInProgress(
                target: target.trusting(ours), inProgress: inProgress, in: data)
        }
    }

    public func setNote(_ item: TodoItem, _ note: String) {
        let target = target(for: item)
        mutate(showing: .note(note), on: item) { data, ours in
            try TodoWriteback.setNote(target: target.trusting(ours), note: note, in: data)
        }
    }

    public func setColor(_ item: TodoItem, _ color: String?) {
        if let color, !TodoParser.taskColorKeys.contains(color) { return }
        let target = target(for: item)
        mutate(showing: .color(color), on: item) { data, ours in
            try TodoWriteback.setTaskMetadata(target: target.trusting(ours), key: "color", value: color, in: data)
        }
    }

    public func setPriority(_ item: TodoItem, _ priority: TodoPriority?) {
        let target = target(for: item)
        mutate(showing: .priority(priority), on: item) { data, ours in
            try TodoWriteback.setTaskMetadata(target: target.trusting(ours), key: "priority", value: priority?.rawValue, in: data)
        }
    }

    /// Commits a day plan through the shared PlanWriter (the same path the MCP
    /// server uses). Throws PlanWriter's validation errors so the caller can
    /// surface a rejection instead of silently doing nothing.
    public func writeDayPlan(date: String, entries: [PlanEntry], replace: Bool) async throws {
        let today = todayProvider()
        let failure = Box<Error>()
        let task = enqueue { worker in
            do {
                // A plan replace rewrites whole day sections, so no command
                // queued behind it may trust the position it captured.
                return .display(try await worker.commit(
                    today: today, readingMissingAsEmpty: true, preservesOrdinals: false
                ) { data, _ in  // a plan replace never trusts a captured position
                    try PlanWriter.write(date: date, entries: entries, replace: replace, in: data)
                })
            } catch {
                failure.value = error
                return .unchanged
            }
        }
        await task.value
        if let error = failure.value { throw error }
    }

    public func add(_ title: String) {
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        // Capture today once: the CAS transform may run twice, and it must not
        // roll to a new day between the two passes.
        let today = todayProvider()
        write(readingMissingAsEmpty: true) { data, _ in
            try TodoWriteback.append(title: trimmed, today: today, in: data)
        }
    }

    /// Adds a task to any section (e.g. Backlog, Archive), creating the section
    /// with `displayHeading` if it does not exist yet.
    public func addTask(_ title: String, toSectionKey key: String, displayHeading: String) {
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        insertLine("- [ ] " + trimmed, intoSectionKey: key, displayHeading: displayHeading)
    }

    /// Adds a "### " subheading to a section, to group the tasks below it.
    public func addHeader(_ title: String, toSectionKey key: String, displayHeading: String) {
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        insertLine("### " + trimmed, intoSectionKey: key, displayHeading: displayHeading)
    }

    private func insertLine(_ line: String, intoSectionKey key: String, displayHeading: String) {
        write(readingMissingAsEmpty: true) { data, _ in
            try TodoWriteback.insert(
                line: line, intoSectionKey: key, displayHeading: displayHeading, in: data)
        }
    }

    /// Renames a task in place, writing the new title back to its line.
    public func rename(_ item: TodoItem, to newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != item.title else { return }
        let target = target(for: item)
        mutate(showing: .title(trimmed), on: item) { data, ours in
            try TodoWriteback.rename(target: target.trusting(ours), to: trimmed, in: data)
        }
    }

    // MARK: pipeline

    /// Queues one file transaction behind whatever is already queued and
    /// publishes its result, unless the file has been switched out from under
    /// it in the meantime.
    @discardableResult
    private func enqueue(
        retiringADelete: Bool = false,
        patch: Int? = nil,
        _ operation: @escaping @Sendable (TodoFileWorker) async -> TodoFileOutcome
    ) -> Task<Void, Never> {
        let worker = worker
        let previousFile = fileChain
        let file = Task.detached(priority: .userInitiated) { () -> TodoFileOutcome in
            _ = await previousFile?.value
            return await operation(worker)
        }
        fileChain = file

        let previousPublish = publishChain
        let token = fileToken
        let publish = Task { @MainActor [weak self] in
            await previousPublish?.value
            let outcome = await file.value
            guard let self else { return }
            // An old file's delete was cleared from `pendingDeletes` at the switch.
            defer { self.finished(retiringADelete: retiringADelete && self.fileToken == token) }
            // Whatever the outcome, this edit is no longer pending: on success
            // the snapshot shows it, on failure the row goes back to the file.
            let retiring = self.patches.first { $0.seq == patch }
            if let patch { self.patches.removeAll { $0.seq == patch } }
            if self.fileToken == token { self.publish(outcome, retiring: retiring.map { ($0.row, $0.patch) }) }
            if patch != nil { self.refreshDisplay() }
        }
        publishChain = publish
        pending += 1
        return publish
    }

    /// One operation left the queue. A delete's own publish is the moment the
    /// visible rows renumber, so its shift stops applying right there rather
    /// than when the whole queue happens to drain. Deletes publish in the order
    /// they were queued, so the oldest entry is always this one's.
    private func finished(retiringADelete: Bool) {
        if retiringADelete, !pendingDeletes.isEmpty { pendingDeletes.removeFirst() }
        pending -= 1
        guard pending == 0 else { return }
        pendingDeletes.removeAll()
        fileChain = nil
        publishChain = nil
    }

    /// The task a command means, in a form that survives the commands queued
    /// ahead of it: where the row sat when the user acted, shifted down by any
    /// delete still queued in front of it.
    private func target(for item: TodoItem) -> TodoTarget {
        var ordinal = item.ordinal
        for deleted in pendingDeletes
        where deleted.section == item.sectionDate && deleted.ordinal < ordinal {
            ordinal -= 1
        }
        return TodoTarget(
            sectionKey: item.sectionDate, rawLine: item.rawLine,
            ordinal: ordinal, occurrence: item.occurrence)
    }

    private func mutate(
        retiringADelete: Bool = false,
        showing patch: TodoPatch,
        on item: TodoItem,
        _ transform: @escaping @Sendable (Data, Bool) throws -> Data
    ) {
        let today = todayProvider()
        let epoch = displayEpoch
        let seq = nextPatch
        nextPatch += 1
        patches.append((seq, rowID(for: item), patch))
        refreshDisplay()
        enqueue(retiringADelete: retiringADelete, patch: seq) {
            await $0.mutate(today: today, epoch: epoch, transform)
        }
    }

    private func write(
        readingMissingAsEmpty: Bool,
        _ transform: @escaping @Sendable (Data, Bool) throws -> Data
    ) {
        let today = todayProvider()
        enqueue {
            await $0.write(
                today: today, readingMissingAsEmpty: readingMissingAsEmpty, transform)
        }
    }

    /// `retiring` is the edit this outcome is the write of, if any: the one
    /// row whose changed line may keep its identity.
    private func publish(_ outcome: TodoFileOutcome, retiring: (row: String, patch: TodoPatch)? = nil) {
        switch outcome {
        case .unchanged:
            break
        case let .display(snapshot):
            apply(snapshot, retiring: retiring)
        case .missingFile:
            clearSections()
            statusMessage = "No drawer file yet"
        case .unreadable:
            clearSections()
            statusMessage = "Could not read drawer file"
        case .notUTF8:
            statusMessage = "File is not UTF-8"
        case .writeFailed:
            statusMessage = "Could not save drawer file"
        }
    }

    private func clearSections() {
        base = .init()
        refreshDisplay()
        upcomingLabel = ""
    }

    private func apply(_ snapshot: TodoDisplaySnapshot, retiring: (row: String, patch: TodoPatch)? = nil) {
        displayEpoch = snapshot.epoch
        let next = TodoSections(
            today: snapshot.today, carried: snapshot.carried, upcoming: snapshot.upcoming,
            backlog: snapshot.backlog, archive: snapshot.archive)
        if next != base {
            rowIDs = Self.carryRowIDs(
                from: base.all, rowIDs, to: next.all, ownEdit: retiring, counter: &nextRowID)
            base = next
        }
        refreshDisplay()
        let label: String
        if let next = snapshot.upcomingDate {
            label = next == Self.dayAfter(todayProvider()) ? "Tomorrow" : next
        } else {
            label = ""
        }
        if upcomingLabel != label { upcomingLabel = label }
        if statusMessage != nil { statusMessage = nil }
    }

    /// Publishes `base` with the pending edits drawn on top. Only arrays that
    /// actually changed are assigned: an edit usually touches one section, and
    /// the other publishes would re-evaluate every subscriber for nothing.
    private func refreshDisplay() {
        let shown = patches.isEmpty ? base : base.map { items in
            items.compactMap { item in
                let row = rowIDs[item.id] ?? item.id
                var out: TodoItem? = item
                for p in patches where p.row == row { out = out.flatMap(p.patch.apply) }
                return out
            }
        }
        if todayItems != shown.today { todayItems = shown.today }
        if carriedItems != shown.carried { carriedItems = shown.carried }
        if upcomingItems != shown.upcoming { upcomingItems = shown.upcoming }
        if backlogItems != shown.backlog { backlogItems = shown.backlog }
        if archiveItems != shown.archive { archiveItems = shown.archive }
    }

    /// Gives each new item the row identity of the old item it continues: the
    /// same line (same id), else, for the app's own edit landing (`ownEdit`),
    /// that row's task at the same position when the result is exactly what
    /// the edit should produce and its section kept its task count. Any other
    /// changed line, such as a task another app replaced in place, is a new
    /// row, so an editor or draft left open on the old task cannot be saved
    /// over the new text.
    static func carryRowIDs(
        from old: [TodoItem], _ oldIDs: [String: String], to new: [TodoItem],
        ownEdit: (row: String, patch: TodoPatch)? = nil, counter: inout Int
    ) -> [String: String] {
        var out: [String: String] = [:]
        out.reserveCapacity(new.count)
        var used = Set<String>()
        var unmatched: [TodoItem] = []
        for item in new {
            if let row = oldIDs[item.id], used.insert(row).inserted {
                out[item.id] = row
            } else {
                unmatched.append(item)
            }
        }
        guard !unmatched.isEmpty else { return out }
        var carried: (place: String, row: String, expected: TodoItem)?
        if let ownEdit,
           let item = old.first(where: { (oldIDs[$0.id] ?? $0.id) == ownEdit.row }),
           !used.contains(ownEdit.row),
           let expected = ownEdit.patch.apply(item),
           old.filter({ $0.sectionDate == item.sectionDate }).count
               == new.filter({ $0.sectionDate == item.sectionDate }).count {
            carried = (item.sectionDate + "|" + String(item.ordinal), ownEdit.row, expected)
        }
        for item in unmatched {
            if let c = carried, c.place == item.sectionDate + "|" + String(item.ordinal),
               item.shows(sameAs: c.expected), used.insert(c.row).inserted {
                out[item.id] = c.row
            } else {
                counter += 1
                let row = "row" + String(counter)
                used.insert(row)
                out[item.id] = row
            }
        }
        return out
    }

    static func dayAfter(_ date: String) -> String? {
        dayFormatter.timeZone = .current
        guard let d = dayFormatter.date(from: date),
              let next = Calendar.current.date(byAdding: .day, value: 1, to: d)
        else { return nil }
        return dayFormatter.string(from: next)
    }

    private func startCalendarObservers() {
        guard calendarObservers.isEmpty else { return }
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            .NSCalendarDayChanged,
            .NSSystemTimeZoneDidChange,
        ]
        calendarObservers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let today = self.todayProvider()
                    self.enqueue { worker in
                        // Both caches must go: "today" changed, so identical
                        // bytes no longer mean an identical display.
                        await worker.forgetSuppression()
                        return await worker.reload(today: today)
                    }
                }
            }
        }
    }
}

/// The five lists the drawer shows, as one value.
struct TodoSections: Equatable {
    var today: [TodoItem] = []
    var carried: [TodoItem] = []
    var upcoming: [TodoItem] = []
    var backlog: [TodoItem] = []
    var archive: [TodoItem] = []

    var all: [TodoItem] { today + carried + upcoming + backlog + archive }

    func map(_ f: ([TodoItem]) -> [TodoItem]) -> TodoSections {
        TodoSections(
            today: f(today), carried: f(carried), upcoming: f(upcoming),
            backlog: f(backlog), archive: f(archive))
    }
}

/// An edit shown before the file confirms it. Each mirrors what its
/// TodoWriteback call does to the line, so the confirmed snapshot looks the
/// same and nothing jumps when it lands.
enum TodoPatch: Equatable {
    case toggle
    case inProgress(Bool)
    case title(String)
    case note(String)
    case color(String?)
    case priority(TodoPriority?)
    case delete

    func apply(_ item: TodoItem) -> TodoItem? {
        var done = item.isDone, progress = item.isInProgress
        var title = item.title, minutes = item.minutes, note = item.note
        var color = item.color, priority = item.priority
        switch self {
        case .delete: return nil
        // A done task goes back to blank; blank or "/" becomes done.
        case .toggle: done.toggle(); progress = false
        case .inProgress(let on): done = false; progress = on
        case .title(let text): (title, minutes) = TodoParser.titleAndMinutes(text[...])
        case .color(let key): color = key
        case .priority(let level): priority = level
        case .note(let text):
            let lines = text.trimmingCharacters(in: .whitespacesAndNewlines)
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
            note = lines == [""] ? nil : lines.joined(separator: "\n")
        }
        return TodoItem(
            rawLine: item.rawLine, title: title, isDone: done, isInProgress: progress,
            minutes: minutes, sectionDate: item.sectionDate, occurrence: item.occurrence,
            ordinal: item.ordinal, subsection: item.subsection, note: note,
            color: color, priority: priority)
    }
}

extension TodoItem {
    /// Same visible task, whatever the raw line looks like.
    func shows(sameAs other: TodoItem) -> Bool {
        title == other.title && minutes == other.minutes && isDone == other.isDone
            && isInProgress == other.isInProgress && note == other.note
            && subsection == other.subsection
            && color == other.color && priority == other.priority
    }
}

/// A one-slot handoff for a value produced inside a queued operation and read
/// back once that operation has finished. The pipeline puts a happens-before
/// edge between the write and the read, so there is nothing to lock.
private final class Box<T>: @unchecked Sendable {
    var value: T?
}
