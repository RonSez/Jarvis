import Foundation
import Testing
@testable import JarvisCore

struct EdgeTTSTests {
    // Sec-MS-GEC v2 ("<16 hex CS64>-<64 hex SHA256>"). Reference values generated with
    // rany2/edge-tts `generate_sec_ms_gec_v2(unix_timestamp)` (drm.py, master @ 2026-11-29).
    @Test func gecMatchesReferenceImplementation() {
        #expect(EdgeTTS.secMsGec(now: Date(timeIntervalSince1970: 1_764_547_200))
            == "AD78445844A657B8-868991A1C10143DD7C6697169B2EC026AB4D2AD0EBB4999FA46E6483FFA5B694")
        #expect(EdgeTTS.secMsGec(now: Date(timeIntervalSince1970: 1_800_000_000))
            == "99E54519B490BE5C-E162DB0977FBDCB9B86DD8148BF1BCDC3C0303176CE39852A42B415935C20654")
    }

    @Test func gecIsStableWithinFiveMinutes() {
        let start = Date(timeIntervalSince1970: 1_764_547_200) // a 300 s window boundary
        let a = EdgeTTS.secMsGec(now: start)
        let b = EdgeTTS.secMsGec(now: start.addingTimeInterval(60))
        let c = EdgeTTS.secMsGec(now: start.addingTimeInterval(301))
        #expect(a == b)
        #expect(a != c)
        let parts = a.split(separator: "-")
        #expect(parts.count == 2)
        #expect(parts.first?.count == 16)
        #expect(parts.last?.count == 64)
        #expect(a.allSatisfy { "0123456789ABCDEF-".contains($0) })
    }

    @Test func ssmlEscapesAndNamesVoice() {
        let s = EdgeTTS.ssml(text: "Tom & Jerry <3", voice: "en-GB-RyanNeural")
        #expect(s.contains("Tom &amp; Jerry &lt;3"))
        #expect(s.contains("name='en-GB-RyanNeural'"))
    }

    @Test func extractsAudioPayload() {
        let header = Data("X-RequestId:1\r\nPath:audio\r\n".utf8)
        let frame = Data([0x00, UInt8(header.count)]) + header + Data([0xFF, 0xFB])
        #expect(EdgeTTS.audioPayload(fromBinaryFrame: frame) == Data([0xFF, 0xFB]))

        let endHeader = Data("X-RequestId:1\r\nPath:turn.end\r\n".utf8)
        let endFrame = Data([0x00, UInt8(endHeader.count)]) + endHeader
        #expect(EdgeTTS.audioPayload(fromBinaryFrame: endFrame) == nil)
        #expect(EdgeTTS.audioPayload(fromBinaryFrame: Data([0x00])) == nil)
    }

    @Test func parsesServerDateForClockSkew() {
        let date = EdgeTTS.parseServerDate("Sun, 30 Nov 2026 12:00:00 GMT")
        #expect(date == Date(timeIntervalSince1970: 1_796_040_000))
        #expect(EdgeTTS.parseServerDate("garbage") == nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["JARVIS_LIVE"] == "1"))
    func liveEdge() async throws {
        let mp3 = try await EdgeTTS.synthesize("Good evening, sir.", voice: "en-GB-RyanNeural")
        print("liveEdge: received \(mp3.count) bytes of mp3")
        #expect(mp3.count > 2048)
    }
}
