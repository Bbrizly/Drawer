import Foundation
import Testing
@testable import DrawerCore

@Suite("Task metadata")
struct TodoTaskMetadataTests {
    @Test("Parser reads color and priority without leaking metadata into notes")
    func parserReadsMetadata() throws {
        let source = """
        ## 2026-09-10
        - [ ] Ship it (30m)
            Human description.
            <!-- drawer:color blue -->
            <!-- drawer:priority high -->
        """
        let item = try #require(TodoParser.parse(source).first?.items.first)
        #expect(item.color == "blue")
        #expect(item.priority == .high)
        #expect(item.note == "Human description.")
        #expect(item.id == "2026-09-10|0|- [ ] Ship it (30m)")
    }

    @Test("Hand written capitals still count, unknown colors do not")
    func parserIsForgivingAboutCase() throws {
        let source = "## 2026-09-10\n- [ ] A\n    <!-- drawer:color Blue -->\n- [ ] B\n    <!-- drawer:color teal -->\n"
        let items = try #require(TodoParser.parse(source).first?.items)
        #expect(items.map(\.color) == ["blue", nil])
        #expect(items.allSatisfy { $0.note == nil })
    }

    @Test("Writeback changes one metadata key and preserves the rest")
    func writebackChangesMetadata() throws {
        let source = """
        ## 2026-09-10
        - [ ] Ship it
            Human description.
            <!-- drawer:color blue -->
            <!-- drawer:priority high -->
        """
        let item = try #require(TodoParser.parse(source).first?.items.first)
        let target = TodoTarget(
            sectionKey: item.sectionDate, rawLine: item.rawLine,
            ordinal: item.ordinal, occurrence: item.occurrence)
        let colored = try TodoWriteback.setTaskMetadata(
            target: target, key: "color", value: "green", in: Data(source.utf8))
        let cleared = try TodoWriteback.setTaskMetadata(
            target: target, key: "priority", value: nil, in: colored)
        let text = String(decoding: cleared, as: UTF8.self)
        #expect(text.contains("drawer:color green"))
        #expect(!text.contains("drawer:color blue"))
        #expect(!text.contains("drawer:priority"))
        #expect(text.contains("Human description."))
    }

    @Test("Writeback adds and removes metadata on a task without notes")
    func writebackAddsAndRemovesMetadata() throws {
        let source = "## 2026-09-10\n- [ ] Ship it\n"
        let item = try #require(TodoParser.parse(source).first?.items.first)
        let target = TodoTarget(sectionKey: item.sectionDate, rawLine: item.rawLine)
        let added = try TodoWriteback.setTaskMetadata(
            target: target, key: "priority", value: "low", in: Data(source.utf8))
        #expect(String(decoding: added, as: UTF8.self).contains("    <!-- drawer:priority low -->"))
        let addedItem = try #require(TodoParser.parse(String(decoding: added, as: UTF8.self)).first?.items.first)
        let removed = try TodoWriteback.setTaskMetadata(
            target: TodoTarget(sectionKey: addedItem.sectionDate, rawLine: addedItem.rawLine),
            key: "priority", value: nil, in: added)
        #expect(!String(decoding: removed, as: UTF8.self).contains("drawer:priority"))
    }

    @Test("Writeback separates metadata from a final note without a newline")
    func writebackSeparatesFinalNote() throws {
        let source = "## 2026-09-10\n- [ ] Ship it\n    A final note"
        let item = try #require(TodoParser.parse(source).first?.items.first)
        let output = try TodoWriteback.setTaskMetadata(
            target: TodoTarget(sectionKey: item.sectionDate, rawLine: item.rawLine),
            key: "color", value: "blue", in: Data(source.utf8))
        let text = String(decoding: output, as: UTF8.self)
        #expect(text.contains("    A final note\n    <!-- drawer:color blue -->\n"))
        #expect(TodoParser.parse(text).first?.items.first?.note == "A final note")
    }

    @Test("Editing a note preserves task metadata")
    func noteEditPreservesMetadata() throws {
        let source = """
        ## 2026-09-10
        - [ ] Ship it
            Old note.
            <!-- drawer:color blue -->
            <!-- drawer:priority high -->
        """
        let item = try #require(TodoParser.parse(source).first?.items.first)
        let output = try TodoWriteback.setNote(
            target: TodoTarget(sectionKey: item.sectionDate, rawLine: item.rawLine),
            note: "New note.", in: Data(source.utf8))
        let parsed = try #require(TodoParser.parse(String(decoding: output, as: UTF8.self)).first?.items.first)
        #expect(parsed.note == "New note.")
        #expect(parsed.color == "blue")
        #expect(parsed.priority == .high)
    }
}
