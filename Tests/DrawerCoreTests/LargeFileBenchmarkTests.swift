@testable import DrawerCore
import XCTest

/// Timing guards for a large task file (about 300 day sections and a big
/// Archive). They print XCTest averages and fail only on a gross regression.
final class LargeFileBenchmarkTests: XCTestCase {
    static let today = "2026-12-07"

    static let largeFile: String = {
        var lines = ["# Drawer", ""]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        let start = formatter.date(from: "2026-04-01")!
        var n = 0
        for day in 0..<300 {
            let date = formatter.string(from: start.addingTimeInterval(Double(day) * 86_400))
            lines.append("## \(date)")
            for _ in 0..<6 {
                n += 1
                lines.append("- [ ] Task number \(n) (25m)")
                lines.append("    A note line with some words in it for task \(n)")
                lines.append("    <!-- drawer:color blue -->")
            }
            lines.append("")
        }
        lines.append("## Archive")
        lines.append("### Done")
        for i in 0..<3_000 {
            lines.append("- [x] Archived task \(i)")
            lines.append("    Old note \(i)")
        }
        return lines.joined(separator: "\n") + "\n"
    }()

    func testArchiveSweepOnLargeFileIsFast() {
        let text = Self.largeFile
        // Nothing is done in a dated section, so the sweep must return the
        // file untouched; the cost is the scan itself.
        XCTAssertEqual(TodoArchiver.archiveCompleted(in: text, today: Self.today), text)
        measure {
            _ = TodoArchiver.archiveCompleted(in: text, today: Self.today)
        }
        // Debug build: about 2.0 s a run before the per-heading date check
        // and the done-task prefilter, about 0.14 s after.
        let start = Date()
        _ = TodoArchiver.archiveCompleted(in: text, today: Self.today)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.7)
    }

    func testParseAndDisplayOnLargeFile() {
        let text = Self.largeFile
        measure {
            _ = TodoParser.display(sections: TodoParser.parse(text), today: Self.today)
        }
    }
}
