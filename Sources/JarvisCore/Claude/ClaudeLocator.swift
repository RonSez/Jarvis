import Foundation

/// Finds the `claude` CLI in its usual install locations.
public enum ClaudeLocator {
    /// Candidate paths, in lookup order.
    public static func candidates(home: URL) -> [URL] {
        [
            home.appendingPathComponent(".local/bin/claude"),
            home.appendingPathComponent(".claude/local/claude"),
            URL(fileURLWithPath: "/opt/homebrew/bin/claude"),
            URL(fileURLWithPath: "/usr/local/bin/claude"),
        ]
    }

    /// The first candidate that exists and is executable, or `nil`.
    public static func find(home: URL = .homeDirectory, fileManager: FileManager = .default) -> URL? {
        candidates(home: home).first { fileManager.isExecutableFile(atPath: $0.path) }
    }
}
