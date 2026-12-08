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

    /// Extract the item targeted by a local Orca command requesting a supported status.
    static func requestedItem(in command: String, waiting: Bool = false) -> Int? {
        let status = waiting ? "waiting" : "needs-you"
        guard
            command.range(
                of: #"\s--status\s+"# + status + #"(?=\s|$)"#, options: .regularExpression)
                != nil,
            let item = command.range(
                of: #"\bbot item set [1-9][0-9]*(?=\s|$)"#, options: .regularExpression)
        else { return nil }
        return Int(command[item].dropFirst("bot item set ".count))
    }

    /// Verify the command succeeded and reported the intended item and status.
    static func confirmsItem(_ number: Int, in receipt: String, waiting: Bool = false) -> Bool {
        let prefix = #"(?m)^Command exited with code 0\.\R\s*Command output:\R"#
        guard let header = receipt.range(of: prefix, options: .regularExpression) else {
            return false
        }
        let output = receipt[header.upperBound...]
        let statusLabel = waiting ? "Waiting" : "Needs you"
        let itemLine = "item \(number) · \(statusLabel) · "
        if output.split(whereSeparator: \.isNewline).contains(where: { $0.hasPrefix(itemLine) }) {
            return true
        }

        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: Data(output.utf8)),
            envelope.ok, let result = envelope.result, result.eventId != nil
        else { return false }
        return result.item.number == number
            && result.item.status == (waiting ? "waiting" : "needs_you")
    }

    /// Check the live item and require its current waiting note to have been set in this turn.
    static func confirmsLiveWait(itemNumber: Int, startedAt: Date, endedAt: Date) async -> Bool {
        await Task.detached(priority: .utility) {
            guard let output = readItem(itemNumber, after: nil),
                let envelope = try? JSONDecoder().decode(Envelope.self, from: Data(output.utf8)),
                envelope.ok, let item = envelope.result?.item,
                item.number == itemNumber, item.status == "waiting",
                let wait = item.wait,
                !wait.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return false }
            return (startedAt...max(startedAt, endedAt)).contains(
                Date(timeIntervalSince1970: wait.at / 1000))
        }.value
    }

    /// Queries the installed Orca CLI without changing the item or routing to a paired host.
    static func resolve(itemNumber number: Int, startedAt: Date, endedAt: Date) async -> Self? {
        await Task.detached(priority: .utility) {
            lookup(itemNumber: number, startedAt: startedAt, endedAt: endedAt, read: readItem)
        }.value
    }

    /// Follow Orca's event pages, starting near the current question when the first page is stale.
    static func lookup(
        itemNumber: Int, startedAt: Date, endedAt: Date,
        read: (Int, String?) -> String?
    ) -> Self? {
        var cursor: String?
        var seenCursors: Set<String> = []
        let deadline = Date().addingTimeInterval(4)
        repeat {
            guard let output = read(itemNumber, cursor),
                let result = pendingResult(output, itemNumber: itemNumber),
                let events = result.events
            else { return nil }

            guard let latest = result.item.lastEventId, events.last?.id != latest else {
                return decision(from: result, startedAt: startedAt, endedAt: endedAt)
            }
            let questionCursor = result.item.question?.eventId
            let next =
                cursor == nil && questionCursor != latest
                ? questionCursor ?? events.last?.id : events.last?.id
            guard let next, seenCursors.insert(next).inserted else { return nil }
            cursor = next
        } while Date() < deadline
        return nil
    }

    /// Runs the read-only command off the UI thread with bounded time and output.
    private static func readItem(_ number: Int, after cursor: String?) -> String? {
        let path = "/Applications/Orca.app/Contents/Resources/bin/orca"
        guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = [
            "bot", "item", "show", String(number), "--environment", "local", "--json",
        ]
        if let cursor { process.arguments?.append(contentsOf: ["--after", cursor]) }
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

    /// Accepts a still-pending Orca status transition on a complete event page.
    static func decode(_ output: String, itemNumber: Int, startedAt: Date, endedAt: Date) -> Self? {
        guard let result = pendingResult(output, itemNumber: itemNumber),
            result.item.lastEventId == nil || result.events?.last?.id == result.item.lastEventId
        else { return nil }
        return decision(from: result, startedAt: startedAt, endedAt: endedAt)
    }

    /// Verify the identity and live status returned by Orca before processing events.
    private static func pendingResult(_ output: String, itemNumber: Int) -> Envelope.Result? {
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: Data(output.utf8)),
            envelope.ok, let result = envelope.result,
            result.item.number == itemNumber, result.item.status == "needs_you"
        else { return nil }
        return result
    }

    /// Require the latest status transition to belong to this agent turn.
    private static func decision(from result: Envelope.Result, startedAt: Date, endedAt: Date)
        -> Self?
    {
        guard let events = result.events,
            let transition = events.last(where: { $0.kind == "status" }),
            transition.data.to == "needs_you",
            (startedAt...max(startedAt, endedAt)).contains(
                Date(timeIntervalSince1970: transition.at / 1000))
        else { return nil }

        let loggedQuestions =
            events
            .filter {
                $0.kind == "commented" && $0.at == transition.at && $0.actor == transition.actor
            }
            .flatMap { $0.data.ask?.questions ?? [] }
            .map(\.prompt)
        let questions = (result.item.question?.decisions?.map(\.question) ?? loggedQuestions)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let owner = result.item.owner
        let botName = transition.actor?.botId.flatMap { botID in
            UUID(uuidString: botID) != nil && owner?.botId == botID ? owner?.name : nil
        }
        return Self(
            number: result.item.number, botName: botName, title: result.item.title,
            questions: questions)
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
        let lastEventId: String?
        let question: Question?
        let wait: Wait?

        struct Wait: Decodable {
            let text: String
            let at: Double
        }

        struct Question: Decodable {
            let eventId: String?
            let decisions: [Decision]?

            struct Decision: Decodable {
                let question: String
            }
        }

        struct Owner: Decodable {
            let botId: String?
            let name: String?
        }
    }

    /// A recorded status change or comment with structured questions.
    private struct Event: Decodable {
        let id: String?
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
