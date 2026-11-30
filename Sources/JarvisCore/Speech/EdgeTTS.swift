import Foundation
import Synchronization

/// Produces speech audio (mp3) for a piece of text. Runs off the main actor.
public protocol Synth: Sendable {
    func synthesize(_ text: String) async throws -> Data
}

/// Microsoft Edge "Read Aloud" neural voice.
public struct EdgeSynth: Synth {
    public let voice: String

    public init(voice: String) {
        self.voice = voice
    }

    public func synthesize(_ text: String) async throws -> Data {
        try await EdgeTTS.synthesize(text, voice: voice)
    }
}

public enum EdgeTTSError: Error, Equatable {
    /// The websocket handshake was rejected with an HTTP status (403 means a bad/expired Sec-MS-GEC).
    case handshakeRejected(status: Int)
    case noAudioReceived
}

/// Client for Edge's free neural TTS websocket.
///
/// Protocol ported from rany2/edge-tts (master, 2026-11-29):
/// `src/edge_tts/constants.py`, `drm.py`, `protocol.py`, `communicate.py`.
public enum EdgeTTS {
    public static let defaultVoice = "en-GB-RyanNeural"
    public static let alternateVoice = "en-GB-ThomasNeural"

    public static let trustedClientToken = "6A5AA1D4EAFF4E9FB37E23D68491D6F4"
    static let chromiumFullVersion = "143.0.3650.75"
    static let chromiumMajorVersion = "143"
    static let secMsGecVersion = "2-\(chromiumFullVersion)"
    static let wssURL = "wss://speech.platform.bing.com/consumer/speech/synthesize/readaloud/edge/v1"
        + "?TrustedClientToken=\(trustedClientToken)"
    static let outputFormat = "audio-24khz-48kbitrate-mono-mp3"
    static let headers: [String: String] = [
        "Pragma": "no-cache",
        "Cache-Control": "no-cache",
        "Origin": "chrome-extension://jdiccldimpdaibmpdkjnbmckianbfold",
        "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36"
            + " (KHTML, like Gecko) Chrome/\(chromiumMajorVersion).0.0.0 Safari/537.36"
            + " Edg/\(chromiumMajorVersion).0.0.0",
        "Accept-Encoding": "gzip, deflate, br, zstd",
        "Accept-Language": "en-US,en;q=0.9",
    ]

    /// Seconds to add to the local clock (corrected from a 403 response's `Date` header).
    private static let clockSkew = Mutex<TimeInterval>(0)
    private static let session = URLSession(configuration: .ephemeral)

    // MARK: Sec-MS-GEC

    /// Sec-MS-GEC v2 token: `<CS64 16 hex>-<SHA256 64 hex>`, uppercase, stable per 5-minute window.
    public static func secMsGec(now: Date) -> String {
        let unix = now.timeIntervalSince1970
        let ticks = Int64(((unix + 11_644_473_600) / 300).rounded(.down)) * 300 * 10_000_000
        return GecV2.token(for: Array("\(ticks)\(trustedClientToken)".utf8))
    }

    // MARK: Messages

    public static func ssml(text: String, voice: String) -> String {
        "<speak version='1.0' xmlns='http://www.w3.org/2001/10/synthesis' xml:lang='en-US'>"
            + "<voice name='\(voice)'>"
            + "<prosody pitch='+0Hz' rate='+0%' volume='+0%'>"
            + escapeXML(removeIncompatibleCharacters(text))
            + "</prosody></voice></speak>"
    }

    static func speechConfigMessage(timestamp: String) -> String {
        "X-Timestamp:\(timestamp)\r\n"
            + "Content-Type:application/json; charset=utf-8\r\n"
            + "Path:speech.config\r\n\r\n"
            + "{\"context\":{\"synthesis\":{\"audio\":{\"metadataoptions\":{"
            + "\"sentenceBoundaryEnabled\":\"true\",\"wordBoundaryEnabled\":\"false\"},"
            + "\"outputFormat\":\"\(outputFormat)\"}}}}\r\n"
    }

    static func ssmlMessage(requestId: String, timestamp: String, ssml: String) -> String {
        "X-RequestId:\(requestId)\r\n"
            + "Content-Type:application/ssml+xml\r\n"
            + "X-Timestamp:\(timestamp)Z\r\n" // trailing Z mirrors an Edge quirk
            + "Path:ssml\r\n\r\n"
            + ssml
    }

    /// Binary frame: 2-byte big-endian header length, header text, payload.
    /// Returns the payload when the header's `Path` is `audio`, otherwise nil.
    public static func audioPayload(fromBinaryFrame frame: Data) -> Data? {
        let bytes = [UInt8](frame)
        guard bytes.count >= 2 else { return nil }
        let headerLength = Int(bytes[0]) << 8 | Int(bytes[1])
        guard 2 + headerLength <= bytes.count else { return nil }
        let header = String(decoding: bytes[2..<(2 + headerLength)], as: UTF8.self)
        guard headerValue("Path", in: header) == "audio" else { return nil }
        return Data(bytes[(2 + headerLength)...])
    }

    static func headerValue(_ name: String, in header: String) -> String? {
        for line in header.components(separatedBy: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            if parts.count == 2, parts[0] == name { return String(parts[1]) }
        }
        return nil
    }

    /// Parses an RFC 2616 HTTP date (e.g. `Sun, 30 Nov 2026 12:00:00 GMT`).
    static func parseServerDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value)
    }

    // MARK: Synthesis

    /// Synthesizes `text` to mp3. On a 403 it corrects the clock skew from the server `Date` and retries once.
    public static func synthesize(_ text: String, voice: String) async throws -> Data {
        do {
            return try await synthesizeOnce(text, voice: voice)
        } catch let error as HandshakeFailure where error.status == 403 && error.serverDate != nil {
            let skew = error.serverDate!.timeIntervalSince(currentDate())
            clockSkew.withLock { $0 += skew }
            return try await synthesizeOnce(text, voice: voice)
        } catch let error as HandshakeFailure {
            throw EdgeTTSError.handshakeRejected(status: error.status)
        }
    }

    private struct HandshakeFailure: Error {
        let status: Int
        let serverDate: Date?
    }

    private static func currentDate() -> Date {
        Date().addingTimeInterval(clockSkew.withLock { $0 })
    }

    private static func synthesizeOnce(_ text: String, voice: String) async throws -> Data {
        let url = URL(string: wssURL
            + "&ConnectionId=\(connectId())"
            + "&Sec-MS-GEC=\(secMsGec(now: currentDate()))"
            + "&Sec-MS-GEC-Version=\(secMsGecVersion)")!
        var request = URLRequest(url: url, timeoutInterval: 10)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue("muid=\(connectId().uppercased());", forHTTPHeaderField: "Cookie")

        let task = session.webSocketTask(with: request)
        task.resume()
        defer { task.cancel(with: .normalClosure, reason: nil) }

        return try await withTaskCancellationHandler {
            do {
                try await task.send(.string(speechConfigMessage(timestamp: timestamp())))
                try await task.send(.string(ssmlMessage(
                    requestId: connectId(), timestamp: timestamp(), ssml: ssml(text: text, voice: voice))))

                var audio = Data()
                receive: while true {
                    switch try await task.receive() {
                    case .data(let frame):
                        if let payload = audioPayload(fromBinaryFrame: frame) { audio.append(payload) }
                    case .string(let message):
                        let header = message.components(separatedBy: "\r\n\r\n").first ?? ""
                        if headerValue("Path", in: header) == "turn.end" { break receive }
                    @unknown default:
                        break
                    }
                }
                guard !audio.isEmpty else { throw EdgeTTSError.noAudioReceived }
                return audio
            } catch {
                if let http = task.response as? HTTPURLResponse, http.statusCode != 101 {
                    let date = (http.value(forHTTPHeaderField: "Date")).flatMap(parseServerDate)
                    throw HandshakeFailure(status: http.statusCode, serverDate: date)
                }
                throw error
            }
        } onCancel: {
            task.cancel()
        }
    }

    private static func connectId() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    /// JavaScript-style date string, e.g. `Sun Nov 30 2026 12:00:00 GMT+0000 (Coordinated Universal Time)`.
    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "EEE MMM dd yyyy HH:mm:ss 'GMT+0000 (Coordinated Universal Time)'"
        return formatter.string(from: Date())
    }

    private static func escapeXML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    /// Replaces control characters the service rejects (U+0000–U+0008, U+000B–U+000C, U+000E–U+001F) with spaces.
    private static func removeIncompatibleCharacters(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { scalar in
            let v = scalar.value
            return (v <= 8 || v == 11 || v == 12 || (14...31).contains(v)) ? " " : scalar
        }))
    }
}

/// Port of edge-tts `generate_sec_ms_gec_v2`: a salted SHA-256 (resumed from a fixed midstate) plus a CS64 checksum.
private enum GecV2 {
    static let initial: [UInt32] = [
        0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A, 0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19,
    ]
    static let midState: [UInt32] = [
        0xFD9FBEA2, 0x91243CE7, 0xBE499094, 0xCD2E1E0A, 0x6C006F49, 0x04BD35AB, 0xFEB0A7E4, 0x03EFFBD2,
    ]
    static let schedule: [UInt32] = [
        0xEB24BF9E, 0x1558691F, 0xA0C09EE2, 0x0CFA32BA, 0xA622EE8C, 0xD1DD9491, 0xC0DD25A0,
        0xF9E70AB6, 0xF0C31573, 0x7058CE4E, 0x7188E606, 0x00E5AB33, 0xD258B060, 0x72766564,
    ]
    static let k: [UInt32] = [
        0x428A2F98, 0x71374491, 0xB5C0FBCF, 0xE9B5DBA5, 0x3956C25B, 0x59F111F1, 0x923F82A4, 0xAB1C5ED5,
        0xD807AA98, 0x12835B01, 0x243185BE, 0x550C7DC3, 0x72BE5D74, 0x80DEB1FE, 0x9BDC06A7, 0xC19BF174,
        0xE49B69C1, 0xEFBE4786, 0x0FC19DC6, 0x240CA1CC, 0x2DE92C6F, 0x4A7484AA, 0x5CB0A9DC, 0x76F988DA,
        0x983E5152, 0xA831C66D, 0xB00327C8, 0xBF597FC7, 0xC6E00BF3, 0xD5A79147, 0x06CA6351, 0x14292967,
        0x27B70A85, 0x2E1B2138, 0x4D2C6DFC, 0x53380D13, 0x650A7354, 0x766A0ABB, 0x81C2C92E, 0x92722C85,
        0xA2BFE8A1, 0xA81A664B, 0xC24B8B70, 0xC76C51A3, 0xD192E819, 0xD6990624, 0xF40E3585, 0x106AA070,
        0x19A4C116, 0x1E376C08, 0x2748774C, 0x34B0BCB5, 0x391C0CB3, 0x4ED8AA4A, 0x5B9CCA4F, 0x682E6FF3,
        0x748F82EE, 0x78A5636F, 0x84C87814, 0x8CC70208, 0x90BEFFFA, 0xA4506CEB, 0xBEF9A3F7, 0xC67178F2,
    ]
    static let adjustment: UInt32 = 0xC9DC06A7
    static let sigma0Adjustment: UInt32 = 0x059C0B80
    static let sigma1Adjustment: UInt32 = 0x000B92C0
    static let cs64Coefficients: [(UInt32, UInt32)] = [
        (0xE82E91B1, 0xB32700D0), (0x44DE24C6, 0x88DFF51D), (0x3BEB65BC, 0x29514038),
        (0xC89C5933, 0xB328CBDF), (0x8D1EC211, 0xD405B4D5), (0x314EF5D5, 0x26E55F3C),
        (0xE92491B1, 0x607801C6), (0xF0A5B9D5, 0x82B2C1FB), (0x06064CF3, 0xFA51A3DA),
        (0xDA79FA60, 0x207CC464), (0xBED20560, 0x3C3C74F3), (0x89F9C9F8, 0xD2D14B61),
        (0x35FA38C6, 0xBB04A2C1), (0xCB49E3C6, 0xC5626167),
    ]
    static let cs64Factor: UInt32 = 0x82893933
    static let cs64Adjustment0: UInt32 = 0xF2F90B1A
    static let cs64Adjustment1: UInt32 = 0x0B1A0000

    static func token(for data: [UInt8]) -> String {
        let digest = sha256(data)
        let (lo, hi) = cs64(data, digest: digest)
        return hex(littleEndian(lo) + littleEndian(hi)) + "-" + hex(digest)
    }

    // MARK: SHA-256 helpers

    static func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }
    static func sigma0(_ x: UInt32) -> UInt32 { rotr(x, 7) ^ rotr(x, 18) ^ (x >> 3) }
    static func sigma1(_ x: UInt32) -> UInt32 { rotr(x, 17) ^ rotr(x, 19) ^ (x >> 10) }

    static func expand(_ words: inout [UInt32], from first: Int) {
        for i in first..<64 {
            words.append(sigma1(words[i - 2]) &+ words[i - 7] &+ sigma0(words[i - 15]) &+ words[i - 16])
        }
    }

    static func rounds(_ state: [UInt32], _ w: [UInt32], from first: Int, constants: [UInt32]) -> [UInt32] {
        var (a, b, c, d, e, f, g, h) = (state[0], state[1], state[2], state[3], state[4], state[5], state[6], state[7])
        for i in first..<64 {
            let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
            let ch = g ^ (e & (f ^ g))
            let t1 = h &+ s1 &+ ch &+ constants[i] &+ w[i]
            let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
            let maj = (a & b) | (c & (a | b))
            (h, g, f, e, d, c, b, a) = (g, f, e, d &+ t1, c, b, a, t1 &+ s0 &+ maj)
        }
        return [a, b, c, d, e, f, g, h]
    }

    static func add(_ x: [UInt32], _ y: [UInt32]) -> [UInt32] { zip(x, y).map { $0 &+ $1 } }

    static func bigEndianWord(_ bytes: ArraySlice<UInt8>) -> UInt32 {
        bytes.reduce(0) { $0 << 8 | UInt32($1) }
    }

    /// State after the secret first block, which ends with the first 7 bytes of `prefix`.
    static func initialState(_ prefix: [UInt8]) -> [UInt32] {
        var w = [UInt32](repeating: 0, count: 14)
        w.append(bigEndianWord(prefix[0..<3]))
        w.append(bigEndianWord(prefix[3..<7]))
        for i in 16..<30 {
            var value = schedule[i - 16]
            if i - 2 >= 14 { value &+= i == 16 ? sigma1(w[i - 2]) ^ sigma1Adjustment : sigma1(w[i - 2]) }
            if i - 7 >= 14 { value &+= w[i - 7] }
            if i - 15 >= 14 { value &+= i == 29 ? sigma0(w[i - 15]) ^ sigma0Adjustment : sigma0(w[i - 15]) }
            w.append(value)
        }
        w.append(sigma1(w[28]) &+ w[23] &+ sigma0(w[15]) &+ w[14] &+ adjustment &- k[14])
        expand(&w, from: 31)
        var blockConstants = k
        blockConstants[14] = adjustment
        return add(initial, rounds(midState, w, from: 14, constants: blockConstants))
    }

    static func sha256(_ data: [UInt8]) -> [UInt8] {
        precondition(data.count >= 7, "Token salt must contain at least seven bytes")
        let length = 57 + data.count
        var padded = Array(data[7...]) + [0x80]
        padded += [UInt8](repeating: 0, count: ((55 - length) % 64 + 64) % 64)
        let bitLength = UInt64(length * 8)
        padded += (0..<8).reversed().map { UInt8(truncatingIfNeeded: bitLength >> (UInt64($0) * 8)) }
        var state = initialState(Array(data[0..<7]))
        for offset in stride(from: 0, to: padded.count, by: 64) {
            var w = (0..<16).map { bigEndianWord(padded[(offset + $0 * 4)..<(offset + $0 * 4 + 4)]) }
            expand(&w, from: 16)
            state = add(state, rounds(state, w, from: 0, constants: k))
        }
        return state.flatMap { word in (0..<4).reversed().map { UInt8(truncatingIfNeeded: word >> (UInt32($0) * 8)) } }
    }

    // MARK: CS64

    static func rol16(_ x: UInt32) -> UInt32 { (x << 16) | (x >> 16) }

    static func littleEndianWord(_ bytes: ArraySlice<UInt8>) -> UInt32 {
        bytes.reversed().reduce(0) { $0 << 8 | UInt32($1) }
    }

    static func littleEndian(_ x: UInt32) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: x >> (UInt32($0) * 8)) }
    }

    static func cs64(_ data: [UInt8], digest: [UInt8]) -> (UInt32, UInt32) {
        let keyA = littleEndianWord(digest[0..<4]) | 1
        let keyB = littleEndianWord(digest[4..<8]) | 1
        let factors = [keyA &* cs64Factor, keyB &* cs64Factor]
        var terms = cs64Coefficients.enumerated().map { $0.element.0 &* factors[$0.offset % 2] }
        var offsets = cs64Coefficients.map(\.1)

        var bytes = [0] + data
        bytes += [UInt8](repeating: 0, count: (4 - bytes.count % 4) % 4)
        var words = stride(from: 0, to: bytes.count, by: 4).map { littleEndianWord(bytes[$0..<($0 + 4)]) }
        if words.count % 2 == 1 { words.append(0) }
        for (index, word) in words.enumerated() {
            let even = index % 2 == 0
            var term = word &* (even ? keyA : keyB)
            var offset = rol16(word) &* (even ? 0xEF0569FB : 0xC31713DB)
            if index == 0 {
                term &+= cs64Adjustment0 &* factors[0]
                offset &+= cs64Adjustment1
            }
            terms.append(term)
            offsets.append(offset)
        }

        var swapAcc: UInt32 = 0, swapLast: UInt32 = 0, state: UInt32 = 0, acc: UInt32 = 0
        for i in stride(from: 0, to: terms.count, by: 2) {
            let x = terms[i], y = terms[i + 1]
            var q = rol16(offsets[i] &+ x) &* 0x76F50F34
            swapAcc &+= rol16(q) &* 0xC3EFEA97 &+ q
            q = rol16(offsets[i + 1] &+ y) &* 0x1881CE3C
            swapLast = rol16(q) &* 0x35BD1EC9 &+ q
            swapAcc &+= swapLast

            state = state &* keyA &+ x
            state = rol16(state) &* 0xCF98B111
            state = rol16(state) &* 0x87085B9F
            state = rol16(state) &* 0x12CEB96D
            state = rol16(state) &* 0x257E1D83
            acc &+= state
            var t = state &* keyB &+ y
            t = rol16(t) &* 0xA27416F5
            t = rol16(t) &* 0xD38396FF
            state = rol16(rol16(t) &* 0x7C932B89) &* 0xBFA49F69
            acc &+= state
        }
        return (swapLast ^ state, swapAcc ^ acc)
    }

    static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02X", $0) }.joined()
    }
}
