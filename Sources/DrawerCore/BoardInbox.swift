import Foundation

/// A card another process wants on the idea board. The app is the only writer
/// of board.json, so other tools leave one file per card in `inbox/` and the
/// app takes them in, right away or at the next launch.
public struct BoardCardRequest: Codable, Equatable, Sendable {
    public let id: UUID
    public let board: String
    public let title: String
    public let body: String?
    public let color: String?

    public init(id: UUID = UUID(), board: String, title: String, body: String? = nil, color: String? = nil) {
        self.id = id
        self.board = board
        self.title = title
        self.body = body
        self.color = color
    }
}

public enum BoardInbox {
    public static func directory(in ideas: URL) -> URL {
        ideas.appendingPathComponent("inbox", isDirectory: true)
    }

    public static func add(_ request: BoardCardRequest, in ideas: URL) throws {
        let inbox = directory(in: ideas)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try JSONEncoder().encode(request).write(
            to: inbox.appendingPathComponent(request.id.uuidString + ".json"), options: .atomic)
    }

    /// Waiting cards, oldest first. A file that does not decode is left alone.
    static func pending(in ideas: URL) -> [(url: URL, request: BoardCardRequest)] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory(in: ideas), includingPropertiesForKeys: [.creationDateKey],
            options: [.skipsHiddenFiles])) ?? []
        func created(_ url: URL) -> Date {
            (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
        }
        return files.filter { $0.pathExtension == "json" }
            .sorted { created($0) < created($1) }
            .compactMap { url in
                guard let data = try? Data(contentsOf: url),
                      let request = try? JSONDecoder().decode(BoardCardRequest.self, from: data)
                else { return nil }
                return (url, request)
            }
    }
}
