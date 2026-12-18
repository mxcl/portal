#if os(macOS)
import Foundation

/// The helper creates sessions through the signed bridge. UI clients use the same wire format.
public enum SessionAttachment {
    public static func encode(version: UInt16, role: String, clientID: String, sessionID: String,
                              directory: String, shell: String, environment: [String: String]) -> String {
        let variables = environment.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: "\0")
        let fields = [clientID, sessionID, directory, shell, variables].map { Data($0.utf8).base64EncodedString() }
        return (["ATTACH2", String(version), role] + fields).joined(separator: " ")
    }
}
#endif
