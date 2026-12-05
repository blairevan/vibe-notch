import Foundation

/// Identifies replies to Orca mail and verifies their send receipts.
nonisolated enum OrcaMailReply {
    /// Match the specific message ID when Orca provides one, or the Agent Mail footer when it does not.
    static func matches(command: String, prompt: String?) -> Bool {
        guard let prompt else { return false }
        let directivePrefix = "[Reply: orca orchestration reply --id "
        let identifier = #"msg_[a-f0-9]+"#
        let directive = #"(?m)^\[Reply: orca orchestration reply --id "# + identifier + #"(?=\s)"#
        let footer =
            #"(?m)^\[Agent mail\. [^\r\n]*When you answer agent mail, answer once and only what it asks;[^\r\n]*\]\s*\z"#
        let target: String
        if let match = prompt.range(of: directive, options: .regularExpression) {
            target = String(prompt[match].dropFirst(directivePrefix.count))
        } else {
            guard prompt.range(of: footer, options: .regularExpression) != nil else { return false }
            target = identifier
        }

        let decodedCommand =
            (try? JSONDecoder().decode(String.self, from: Data(command.utf8))) ?? command
        let command = decodedCommand.replacingOccurrences(
            of: #"\\+\r?\n"#, with: " ", options: .regularExpression)
        return command.range(
            of: #"\borchestration\s+reply\s+--id\s+"# + target + #"(?=\s|$)"#,
            options: .regularExpression) != nil
    }

    /// Require a zero exit and the outgoing message ID from Orca's text or JSON response.
    static func confirmsSend(in receipt: String) -> Bool {
        let prefix = #"(?m)^Command exited with code 0\.\R\s*Command output:\R"#
        guard let header = receipt.range(of: prefix, options: .regularExpression) else {
            return false
        }
        let output = receipt[header.upperBound...]
        let messageID = #"msg_[a-f0-9]+"#
        if output.range(of: #"(?m)^messageId="# + messageID + #"\r?$"#, options: .regularExpression)
            != nil
        {
            return true
        }
        guard let envelope = try? JSONDecoder().decode(Receipt.self, from: Data(output.utf8)),
            envelope.ok, let id = envelope.result?.messageId
        else { return false }
        return id.range(of: #"\A"# + messageID + #"\z"#, options: .regularExpression) != nil
    }

    /// Minimal successful Orca reply envelope.
    private struct Receipt: Decodable {
        let ok: Bool
        let result: Result?

        struct Result: Decodable {
            let messageId: String?
        }
    }
}
