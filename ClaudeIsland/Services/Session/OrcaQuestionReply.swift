import Foundation

/// Correlates an Orca question's reply directive with a successful send in the same turn.
nonisolated enum OrcaQuestionReply {
    /// Require a reply command targeting the message ID printed by Orca in the incoming question.
    static func matches(command: String, prompt: String?) -> Bool {
        let directive = #"(?m)^\[Reply: orca orchestration reply --id "#
        let identifier = #"msg_[a-f0-9]+(?=\s)"#
        guard let prompt,
            let match = prompt.range(of: directive + identifier, options: .regularExpression)
        else { return false }
        let messageID = prompt[match].dropFirst("[Reply: orca orchestration reply --id ".count)
        let decodedCommand =
            (try? JSONDecoder().decode(String.self, from: Data(command.utf8))) ?? command
        let command = decodedCommand.replacingOccurrences(
            of: #"\\+\r?\n"#, with: " ", options: .regularExpression)
        return command.range(
            of: #"\borchestration\s+reply\s+--id\s+"# + messageID + #"(?=\s|$)"#,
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
