#if os(macOS)
import Foundation

public struct AgentState: Codable, Equatable, Sendable {
    public let enabled: [String]
    public let priority: [String]
    public let jobs: [AgentJob]
    let user: Int
    let claim: AgentClaim?
}

public struct AgentJob: Codable, Equatable, Sendable, Identifiable {
    public let repository: String
    public let kind: String
    public let number: Int
    public let created: TimeInterval
    public let machine: String?
    public let result: String?
    public var id: String { "\(repository)#\(number)" }
}

struct AgentInput: Encodable {
    var machine = ""
    var available = [String]()
    var priority: [String]?
    var repository: String?
    var enabled: Bool?
    var confirm: Int?
    var finished: Int?
    var result: String?
}
#endif
