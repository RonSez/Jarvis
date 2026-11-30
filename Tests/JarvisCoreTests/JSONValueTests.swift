import Testing
import Foundation
@testable import JarvisCore

@Suite struct JSONValueTests {
    @Test func decodeRoundTrip() throws {
        let json = #"{"a":"x","n":1.5,"b":true,"z":null,"l":[1,"two"]}"#
        let v = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
        #expect(v["a"] == .string("x"))
        #expect(v["n"] == .number(1.5))
        #expect(v["b"] == .bool(true))
        #expect(v["z"] == .null)
        #expect(v["l"] == .array([.number(1), .string("two")]))
        let again = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(v))
        #expect(again == v)
    }

    @Test func subscriptAndStringValue() {
        #expect(JSONValue.string("s")["k"] == nil)
        #expect(JSONValue.string("s").stringValue == "s")
        #expect(JSONValue.number(1).stringValue == nil)
    }
}
