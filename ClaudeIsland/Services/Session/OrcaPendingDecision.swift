import Foundation

/// A pending owner decision verified against Orca's local item history.
nonisolated struct OrcaPendingDecision: Equatable, Sendable {
    let number: Int
    let botName: String?
    let title: String
    let questions: [String]

    /// Names the confirmed Orca item and its bot when the status actor matches its owner.
    var source: String {
        ["Orca", botName, "待办 #\(number)"].compactMap { $0 }.joined(separator: " · ")
    }

    /// Reads only the leading system-formatted Orca item reminder.
    static func itemNumber(in prompt: String?) -> Int? {
        guard let prompt,
            let match = prompt.range(
                of: #"\A\[Orca: Item [1-9][0-9]*(?=\s|\])"#, options: .regularExpression)
        else { return nil }
        return Int(prompt[match].dropFirst("[Orca: Item ".count))
    }

    /// Extract the item targeted by a local Orca command that explicitly requests Needs you.
    static func requestedItem(in command: String) -> Int? {
        guard
            command.range(of: #"\s--status\s+needs-you(?=\s|$)"#, options: .regularExpression)
                != nil,
            let item = command.range(
                of: #"\bbot item set [1-9][0-9]*(?=\s|$)"#, options: .regularExpression)
        else { return nil }
        return Int(command[item].dropFirst("bot item set ".count))
    }

    /// Verify the command succeeded and reported the same item as Needs you.
    static func confirmsItem(_ number: Int, in receipt: String) -> Bool {
        let prefix = #"(?m)^Command exited with code 0\.\R\s*Command output:\R"#
        guard let header = receipt.range(of: prefix, options: .regularExpression) else {
            return false
        }
        let output = receipt[header.upperBound...]
        if output.hasPrefix("item \(number) · Needs you · ") { return true }

        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: Data(output.utf8)),
            envelope.ok, let result = envelope.result, result.eventId != nil
        else { return false }
        return result.item.number == number && result.item.status == "needs_you"
    }

    /// Queries the installed Orca CLI without changing the item or routing to a paired host.
    static func resolve(itemNumber number: Int, startedAt: Date, endedAt: Date) async -> Self? {
        let output = await Task.detached(priority: .utility) {
            readItem(number)
        }.value
        guard let output else { return nil }
        return decode(output, itemNumber: number, startedAt: startedAt, endedAt: endedAt)
    }

    /// Runs the read-only command off the UI thread with bounded time and output.
    private static func readItem(_ number: Int) -> String? {
        let path = "/Applications/Orca.app/Contents/Resources/bin/orca"
        guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = [
            "bot", "item", "show", String(number), "--environment", "local", "--json",
        ]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let timeout = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        do {
            try process.run()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2, execute: timeout)
            defer { timeout.cancel() }
            let limit = 512 * 1024
            var data = Data()
            while let chunk = try pipe.fileHandleForReading.read(upToCount: 8192), !chunk.isEmpty {
                guard data.count + chunk.count <= limit else {
                    if process.isRunning { process.terminate() }
                    return nil
                }
                data.append(chunk)
            }
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return String(data: data, encoding: .utf8)
        } catch {
            if process.isRunning { process.terminate() }
            return nil
        }
    }

    /// Accepts a still-pending Orca status transition that occurred during this invocation.
    static func decode(_ output: String, itemNumber: Int, startedAt: Date, endedAt: Date) -> Self? {
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: Data(output.utf8)),
            envelope.ok,
            let result = envelope.result,
            result.item.number == itemNumber,
            result.item.status == "needs_you",
            let events = result.events,
            let transition = events.last(where: { $0.kind == "status" }),
            transition.data.to == "needs_you",
            (startedAt...max(startedAt, endedAt)).contains(
                Date(timeIntervalSince1970: transition.at / 1000))
        else { return nil }

        let questions =
            events
            .filter {
                $0.kind == "commented" && $0.at == transition.at && $0.actor == transition.actor
            }
            .flatMap { $0.data.ask?.questions ?? [] }
            .map { $0.prompt.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let owner = result.item.owner
        let botName = transition.actor?.botId.flatMap { botID in
            UUID(uuidString: botID) != nil && owner?.botId == botID ? owner?.name : nil
        }
        return Self(
            number: itemNumber, botName: botName, title: result.item.title, questions: questions)
    }

    /// The shared fields from Orca's item lookup and mutation responses.
    private struct Envelope: Decodable {
        let ok: Bool
        let result: Result?

        struct Result: Decodable {
            let item: Item
            let events: [Event]?
            let eventId: String?
        }
    }

    /// Identity and current status of the requested item.
    private struct Item: Decodable {
        let number: Int
        let status: String
        let title: String
        let owner: Owner?

        struct Owner: Decodable {
            let botId: String?
            let name: String?
        }
    }

    /// A recorded status change or comment with structured questions.
    private struct Event: Decodable {
        let kind: String
        let at: Double
        let actor: Actor?
        let data: Details

        struct Actor: Decodable, Equatable {
            let botId: String?
            let chatId: String?
        }

        struct Details: Decodable {
            let to: String?
            let ask: Ask?

            struct Ask: Decodable {
                let questions: [Question]

                struct Question: Decodable {
                    let prompt: String
                }
            }
        }
    }
}
