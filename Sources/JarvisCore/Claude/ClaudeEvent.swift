import Foundation

public struct PermissionRequest: Equatable, Sendable {
    public let requestID: String
    public let toolName: String
    public let input: JSONValue
    public let toolUseID: String?

    public init(requestID: String, toolName: String, input: JSONValue, toolUseID: String? = nil) {
        self.requestID = requestID
        self.toolName = toolName
        self.input = input
        self.toolUseID = toolUseID
    }
}
