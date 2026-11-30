import Foundation
import Testing
@testable import JarvisCore

@Suite struct ClaudeLocatorTests {
    @Test func locatorFindsFirstExisting() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("jarvis-loc-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: home) }
        let bin = home.appendingPathComponent(".local/bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        let exe = bin.appendingPathComponent("claude")
        try Data("#!/bin/sh\n".utf8).write(to: exe)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)

        #expect(ClaudeLocator.find(home: home, fileManager: fm)?.standardizedFileURL == exe.standardizedFileURL)
    }

    @Test func locatorEmptyHomeReturnsNilForHomeCandidates() throws {
        let fm = FileManager.default
        let home = fm.temporaryDirectory.appendingPathComponent("jarvis-loc-\(UUID().uuidString)")
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: home) }
        let found = ClaudeLocator.find(home: home, fileManager: fm)
        // An empty home has no candidates; only the system-wide locations could match.
        let systemWide = ["/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
            .filter { fm.isExecutableFile(atPath: $0) }
        if systemWide.isEmpty {
            #expect(found == nil)
        } else {
            #expect(found?.path == systemWide.first)
        }
    }

    @Test func candidateOrder() {
        let home = URL(fileURLWithPath: "/Users/x")
        #expect(ClaudeLocator.candidates(home: home).map(\.path) == [
            "/Users/x/.local/bin/claude",
            "/Users/x/.claude/local/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
        ])
    }
}
