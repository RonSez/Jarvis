import Foundation
import Testing
@testable import JarvisCore

@Suite struct ChatStoreTests {
    private func tempURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("jarvis-chat-\(UUID().uuidString)")
            .appendingPathComponent("chat.json")
    }

    @Test func chatStoreRoundTripsAndCaps() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = ChatStore(fileURL: url)
        let messages = (0..<510).map {
            ChatMessage(role: $0.isMultiple(of: 2) ? .user : .jarvis, text: "m\($0)")
        }
        store.save(messages)
        let loaded = store.load()
        #expect(loaded.count == 500)
        #expect(loaded == Array(messages.suffix(500)))
        #expect(loaded.first?.text == "m10")
        #expect(loaded.last?.text == "m509")
    }

    @Test func missingFileLoadsEmpty() {
        #expect(ChatStore(fileURL: tempURL()).load() == [])
    }

    @Test func corruptedFileLoadsEmpty() throws {
        let url = tempURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        #expect(ChatStore(fileURL: url).load() == [])
    }

    @Test func defaultURLIsInApplicationSupport() {
        let path = ChatStore.defaultURL.path
        #expect(path.hasSuffix("Library/Application Support/Jarvis/chat.json"))
    }
}
