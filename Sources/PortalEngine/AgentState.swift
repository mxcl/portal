#if os(macOS)
import Foundation
import CryptoKit

public struct AgentState: Codable, Equatable, Sendable {
    public let enabled: [String]
    public let priority: [String]
    public let jobs: [AgentJob]
    let user: Int
    let claim: AgentClaim?

    public func sessionID(for job: AgentJob) -> String {
        Self.sessionID(user: user, repository: job.repository, number: job.number)
    }

    static func sessionID(user: Int, repository: String, number: Int) -> String {
        let key = "\(user)/\(repository)#\(number)"
        return "agent-" + SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }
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
