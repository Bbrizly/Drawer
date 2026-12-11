import XCTest
@testable import DrawerCore

/// Edits show the moment they are made and the file catches up behind them.
/// These pin the reconcile rules: pending, confirmed, an outside edit landing
/// in between, and a failed write.
@MainActor
final class TodoStoreOverlayTests: XCTestCase {
    private var dir: URL!
    private var file: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        file = dir.appendingPathComponent("Drawer.md")
        try "## 2026-06-07\n- [ ] one\n- [ ] two (15m)\n".write(to: file, atomically: true, encoding: .utf8)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func makeStore(write: @escaping (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }) -> TodoStore {
        TodoStore(
            fileURL: file, todayProvider: { "2026-06-07" },
            readData: { try Data(contentsOf: $0) }, writeData: write)
    }

    func testEditsShowBeforeTheFileConfirmsThem() async throws {
        let store = makeStore()
        store.reload()
        await store.settle()
        let one = store.todayItems[0], two = store.todayItems[1]
        let row = store.rowID(for: one)

        store.toggle(one)
        store.rename(two, to: "deux (30m)")
        // No await: the display already shows both.
        XCTAssertTrue(store.todayItems[0].isDone)
        XCTAssertEqual(store.todayItems[1].title, "deux")
        XCTAssertEqual(store.todayItems[1].minutes, 30)

        await store.settle()
        XCTAssertTrue(store.todayItems[0].isDone)
        XCTAssertEqual(store.todayItems[1].title, "deux")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8),
                       "## 2026-06-07\n- [x] one\n- [ ] deux (30m)\n")
        // The line changed, so the id did; the row identity did not.
        XCTAssertNotEqual(store.todayItems[0].id, one.id)
        XCTAssertEqual(store.rowID(for: store.todayItems[0]), row)
    }

    func testInstantEditKeepsColorAndPriority() async throws {
        try "## 2026-06-07\n- [ ] one\n    <!-- drawer:color blue -->\n    <!-- drawer:priority high -->\n"
            .write(to: file, atomically: true, encoding: .utf8)
        let store = makeStore()
        store.reload()
        await store.settle()
        let row = store.rowID(for: store.todayItems[0])
        store.toggle(store.todayItems[0])
        // Before the file confirms, then after.
        XCTAssertEqual(store.todayItems[0].color, "blue")
        XCTAssertEqual(store.todayItems[0].priority, .high)
        await store.settle()
        XCTAssertEqual(store.todayItems[0].color, "blue")
        XCTAssertEqual(store.rowID(for: store.todayItems[0]), row)

        store.setColor(store.todayItems[0], "pink")
        store.setPriority(store.todayItems[0], nil)
        XCTAssertEqual(store.todayItems[0].color, "pink")
        XCTAssertNil(store.todayItems[0].priority)
        await store.settle()
        XCTAssertEqual(store.todayItems[0].color, "pink")
        XCTAssertNil(store.todayItems[0].priority)
    }

    func testDeleteAndProgressShowAtOnce() async throws {
        let store = makeStore()
        store.reload()
        await store.settle()
        store.setInProgress(store.todayItems[1], true)
        XCTAssertTrue(store.todayItems[1].isInProgress)
        store.delete(store.todayItems[0])
        XCTAssertEqual(store.todayItems.map(\.title), ["two"])
        XCTAssertTrue(store.todayItems[0].isInProgress)
        await store.settle()
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "## 2026-06-07\n- [/] two (15m)\n")
        XCTAssertEqual(store.todayItems.map(\.title), ["two"])
    }

    func testFailedWriteRevertsTheRow() async throws {
        struct Boom: Error {}
        let store = makeStore(write: { _, _ in throw Boom() })
        store.reload()
        await store.settle()
        store.toggle(store.todayItems[0])
        store.setNote(store.todayItems[1], "a note")
        XCTAssertTrue(store.todayItems[0].isDone)
        XCTAssertEqual(store.todayItems[1].note, "a note")
        await store.settle()
        XCTAssertFalse(store.todayItems[0].isDone)
        XCTAssertNil(store.todayItems[1].note)
    }

    /// An outside edit published while a toggle is still writing keeps the
    /// toggle drawn on top, then the toggle's own result lands.
    func testOutsideEditWhilePendingKeepsTheEdit() async throws {
        let gate = DispatchSemaphore(value: 0)
        let store = makeStore(write: { data, url in
            gate.wait()
            try data.write(to: url, options: .atomic)
        })
        store.reload()
        await store.settle()
        let one = store.todayItems[0]
        let row = store.rowID(for: one)

        try "## 2026-06-07\n- [ ] zero\n- [ ] one\n- [ ] two (15m)\n"
            .write(to: file, atomically: true, encoding: .utf8)
        store.reload()
        store.toggle(one)
        XCTAssertTrue(store.todayItems[0].isDone)

        // The reload publishes while the toggle's write is held.
        for _ in 0..<200 where store.todayItems.count != 3 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(store.todayItems.map(\.title), ["zero", "one", "two"])
        XCTAssertTrue(store.todayItems[1].isDone, "pending toggle survives the reload")
        XCTAssertFalse(store.todayItems[0].isDone)
        XCTAssertEqual(store.rowID(for: store.todayItems[1]), row)

        gate.signal()
        await store.settle()
        XCTAssertEqual(store.todayItems.map(\.isDone), [false, true, false])
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8),
                       "## 2026-06-07\n- [ ] zero\n- [x] one\n- [ ] two (15m)\n")
    }
}

extension TodoStoreOverlayTests {
    /// A pending edit on the old file never shows on the new one.
    func testSwitchingFilesDropsPendingEdits() async throws {
        let gate = DispatchSemaphore(value: 0)
        let store = makeStore(write: { data, url in
            gate.wait()
            try data.write(to: url, options: .atomic)
        })
        store.reload()
        await store.settle()
        store.toggle(store.todayItems[0])
        XCTAssertTrue(store.todayItems[0].isDone)

        let other = dir.appendingPathComponent("Other.md")
        try "## 2026-06-07\n- [ ] one\n".write(to: other, atomically: true, encoding: .utf8)
        store.updateFileURL(other)
        XCTAssertFalse(store.todayItems[0].isDone)

        gate.signal()
        await store.settle()
        XCTAssertEqual(store.todayItems.map(\.title), ["one"])
        XCTAssertFalse(store.todayItems[0].isDone)
    }

    /// A delete queued on the old file stops shifting positions at the switch,
    /// and its late publish does not retire a delete made on the new file.
    func testSwitchingFilesDropsPendingDeleteShifts() async throws {
        final class Gates: @unchecked Sendable {
            let first = DispatchSemaphore(value: 0), second = DispatchSemaphore(value: 0)
            var writes = 0
        }
        let gates = Gates()
        defer { gates.first.signal(); gates.second.signal() }  // never leave the worker blocked
        let store = makeStore(write: { data, url in
            gates.writes += 1  // writes run one at a time on the worker
            (gates.writes == 1 ? gates.first : gates.second).wait()
            try data.write(to: url, options: .atomic)
        })
        store.reload()
        await store.settle()
        store.delete(store.todayItems[0])
        XCTAssertEqual(store.pendingDeletes.count, 1)

        let other = dir.appendingPathComponent("Other.md")
        try "## 2026-06-07\n- [ ] one\n- [ ] two (15m)\n- [ ] three\n"
            .write(to: other, atomically: true, encoding: .utf8)
        store.updateFileURL(other)
        XCTAssertTrue(store.pendingDeletes.isEmpty)

        store.delete(store.todayItems.first { $0.title == "two" }!)
        XCTAssertEqual(store.pendingDeletes.count, 1)

        // The old delete publishes, then the new file's reload shows "three".
        gates.first.signal()
        for _ in 0..<200 where !store.todayItems.contains(where: { $0.title == "three" }) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(store.todayItems.contains { $0.title == "three" })
        XCTAssertEqual(store.pendingDeletes.count, 1, "old publish must not retire the new delete")

        gates.second.signal()
        await store.settle()
        XCTAssertTrue(store.pendingDeletes.isEmpty)
        XCTAssertEqual(try String(contentsOf: other, encoding: .utf8),
                       "## 2026-06-07\n- [ ] one\n- [ ] three\n")
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "## 2026-06-07\n- [ ] two (15m)\n")
    }

    /// Row identity follows the line, then the position, but never guesses
    /// across a section whose task count changed.
    func testRowIdentityCarry() {
        func item(_ line: String, _ ordinal: Int, _ section: String = "s", title: String? = nil, done: Bool = false) -> TodoItem {
            TodoItem(rawLine: line, title: title ?? line, isDone: done, minutes: 25,
                     sectionDate: section, ordinal: ordinal)
        }
        var n = 0
        let old = [item("a", 0), item("b", 1)]
        let ids = TodoStore.carryRowIDs(from: [], [:], to: old, counter: &n)
        // The app's own toggle of "b" landing: same count, same place, the
        // expected result, so it keeps its row.
        let renamed = [item("a", 0), item("b!", 1, title: "b", done: true)]
        let own = (row: ids[old[1].id]!, patch: TodoPatch.toggle)
        let t = TodoStore.carryRowIDs(from: old, ids, to: renamed, ownEdit: own, counter: &n)
        XCTAssertEqual(t[renamed[1].id], ids[old[1].id])
        XCTAssertEqual(t[renamed[0].id], ids[old[0].id])
        // The same change from another app is a new row.
        let outside = TodoStore.carryRowIDs(from: old, ids, to: renamed, counter: &n)
        XCTAssertNotEqual(outside[renamed[1].id], ids[old[1].id])
        // Own edit, but the file shows something else at that place: new row.
        let other = TodoStore.carryRowIDs(
            from: old, ids, to: [item("a", 0), item("c", 1)], ownEdit: own, counter: &n)
        XCTAssertNotEqual(other[item("c", 1).id], ids[old[1].id])
        // "a" deleted and "b" edited outside in one go: "b!" is a new row.
        let shifted = [item("b!", 0)]
        let s = TodoStore.carryRowIDs(from: old, ids, to: shifted, counter: &n)
        XCTAssertNotEqual(s[shifted[0].id], ids[old[0].id])
        XCTAssertNotEqual(s[shifted[0].id], ids[old[1].id])
    }
}

extension TodoStoreOverlayTests {
    /// A task replaced in place by another app is a new row, so a rename or
    /// note draft left open on the old row cannot be saved over the new text.
    /// The app's own edit of the same task keeps its row.
    func testOutsideInPlaceEditIsANewRow() async throws {
        let store = makeStore()
        store.reload()
        await store.settle()
        let row = store.rowID(for: store.todayItems[0])

        try "## 2026-06-07\n- [ ] uno\n- [ ] two (15m)\n".write(to: file, atomically: true, encoding: .utf8)
        store.reload()
        await store.settle()
        XCTAssertEqual(store.todayItems[0].title, "uno")
        XCTAssertNotEqual(store.rowID(for: store.todayItems[0]), row, "outside replacement must not inherit the row")

        let own = store.rowID(for: store.todayItems[0])
        store.rename(store.todayItems[0], to: "eins")
        await store.settle()
        XCTAssertEqual(store.todayItems[0].title, "eins")
        XCTAssertEqual(store.rowID(for: store.todayItems[0]), own, "own rename keeps the row")
        // A note never changes the task line, so even a note the parser reads
        // back differently (blank line) keeps the row by its id.
        store.setNote(store.todayItems[0], "first\n\nsecond")
        await store.settle()
        XCTAssertEqual(store.rowID(for: store.todayItems[0]), own, "own note keeps the row")
    }
}
