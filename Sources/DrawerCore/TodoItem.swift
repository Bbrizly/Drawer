import Foundation

public enum TodoPriority: String, CaseIterable, Codable, Sendable {
    case high
    case medium
    case low
}

public struct TodoItem: Equatable, Identifiable, Sendable {
    public let id: String          // sectionDate + "|" + occurrence + "|" + rawLine
    public let rawLine: String     // exact line as in the file (no trailing \r)
    public let title: String       // duration hint stripped
    public let isDone: Bool
    /// Marked "[/]" in the file: started but not finished. Mutually exclusive
    /// with isDone. The view floats these to the top and brightens them.
    public let isInProgress: Bool
    public let minutes: Int        // duration hint, default 25
    public let sectionDate: String // "YYYY-MM-DD"
    /// Index among identical rawLines within the same date section, so
    /// duplicate task lines stay distinct for SwiftUI and writeback.
    public let occurrence: Int
    /// Position among all task lines of the section, counting from 0. Unlike
    /// `occurrence` it does not move when a line's text changes, so a command
    /// queued against this item still finds it after an earlier queued command
    /// has toggled or renamed it.
    public let ordinal: Int
    /// Title of the nearest "### " subheading above the task within its
    /// section, nil if none. Lets grouped sections (Archive) render their
    /// sub-structure.
    public let subsection: String?
    /// Optional free-text description. In the file this is the indented
    /// lines directly under the task (until a blank line). nil if none.
    /// Identity ignores it: a task is still the same task with or without
    /// a note, so editing the note never changes `id`.
    public let note: String?
    public let color: String?
    public let priority: TodoPriority?

    public init(
        rawLine: String,
        title: String,
        isDone: Bool,
        isInProgress: Bool = false,
        minutes: Int,
        sectionDate: String,
        occurrence: Int = 0,
        ordinal: Int = 0,
        subsection: String? = nil,
        note: String? = nil,
        color: String? = nil,
        priority: TodoPriority? = nil
    ) {
        self.id = sectionDate + "|" + String(occurrence) + "|" + rawLine
        self.rawLine = rawLine
        self.title = title
        self.isDone = isDone
        self.isInProgress = isInProgress
        self.minutes = minutes
        self.sectionDate = sectionDate
        self.occurrence = occurrence
        self.ordinal = ordinal
        self.subsection = subsection
        self.note = note
        self.color = color
        self.priority = priority
    }
}

public struct DaySection: Equatable, Sendable {
    public let date: String
    public let items: [TodoItem]

    public init(date: String, items: [TodoItem]) {
        self.date = date
        self.items = items
    }
}
