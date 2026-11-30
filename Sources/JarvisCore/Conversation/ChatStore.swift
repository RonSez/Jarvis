import Foundation

public struct ChatMessage: Codable, Identifiable, Equatable, Sendable {
    public enum Role: String, Codable, Sendable { case user, jarvis, tool, system }

    public let id: UUID
    public var role: Role
    public var text: String
    public let date: Date

    public init(id: UUID = UUID(), role: Role, text: String, date: Date = Date()) {
        self.id = id
        self.role = role
        self.text = text
        self.date = date
    }
}

/// Persists the chat transcript as JSON, keeping only the most recent messages.
public final class ChatStore {
    public static let limit = 500

    /// ~/Library/Application Support/Jarvis/chat.json
    public static var defaultURL: URL {
        URL.applicationSupportDirectory
            .appendingPathComponent("Jarvis", isDirectory: true)
            .appendingPathComponent("chat.json")
    }

    private let fileURL: URL

    public init(fileURL: URL = ChatStore.defaultURL) {
        self.fileURL = fileURL
    }

    /// Returns the saved messages, or `[]` if the file is missing or unreadable.
    public func load() -> [ChatMessage] {
        guard let data = try? Data(contentsOf: fileURL),
              let messages = try? JSONDecoder().decode([ChatMessage].self, from: data) else { return [] }
        return Array(messages.suffix(Self.limit))
    }

    public func save(_ messages: [ChatMessage]) {
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(Array(messages.suffix(Self.limit)))
            try data.write(to: fileURL, options: .atomic)
        } catch {
            // Losing history is not worth interrupting the user over.
        }
    }
}
