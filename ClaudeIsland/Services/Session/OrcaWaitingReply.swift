import Foundation

/// Correlates a successful Orca reply with the original incoming mail.
nonisolated enum OrcaWaitingReply {
    /// Require the command to reply to the message ID supplied in this turn.
    static func matches(_ command: String, prompt: String?) -> Bool {
        let prefix = "[Reply: orca orchestration reply --id "
        let id = #"msg_[a-f0-9]+"#
        let directive = #"(?m)^\[Reply: orca orchestration reply --id "# + id + #"(?=\s)"#
        guard let prompt,
            let match = prompt.range(of: directive, options: .regularExpression)
        else { return false }

        let target = prompt[match].dropFirst(prefix.count)
        let decoded = (try? JSONDecoder().decode(String.self, from: Data(command.utf8))) ?? command
        let line = decoded.replacingOccurrences(
            of: #"\\+\r?\n"#, with: " ", options: .regularExpression)
        let reply =
            #"\borchestration\s+reply(?:\s+--environment\s+local)?\s+--id\s+"#
            + target + #"(?=\s|$)"#
        return line.range(of: reply, options: .regularExpression) != nil
    }

    /// Require a successful command with a sent message ID in the output.
    static func confirmsSend(_ receipt: String) -> Bool {
        let prefix = #"(?m)^Command exited with code 0\.\R\s*Command output:\R"#
        guard let header = receipt.range(of: prefix, options: .regularExpression) else {
            return false
        }
        let output = receipt[header.upperBound...]
        if output.range(of: #"(?m)^messageId=msg_[a-f0-9]+\r?$"#, options: .regularExpression)
            != nil
        {
            return true
        }
        guard let response = try? JSONDecoder().decode(Receipt.self, from: Data(output.utf8)),
            response.ok, let messageID = response.result?.messageId
        else { return false }
        return messageID.range(of: #"\Amsg_[a-f0-9]+\z"#, options: .regularExpression) != nil
    }

    /// The Orca JSON response fields that prove a reply was sent.
    private struct Receipt: Decodable {
        let ok: Bool
        let result: Result?

        struct Result: Decodable {
            let messageId: String
        }
    }
}
