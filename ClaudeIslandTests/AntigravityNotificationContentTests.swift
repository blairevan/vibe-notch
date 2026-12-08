import Foundation
import XCTest

@testable import Vibe_Notch

/// Checks the Codex-compatible message contract for Antigravity clients.
@MainActor
final class AntigravityNotificationContentTests: XCTestCase {
    /// All three clients must include the same sections and content as Codex.
    func testRichMessageIncludesCurrentTaskAndResultForEveryClient() async throws {
        for source in ["antigravity", "antigravity-cli", "antigravity-ide"] {
            var messages: [DingTalkMessage] = []
            let coordinator = DingTalkNotificationCoordinator(
                credentialStore: ContentTestCredentials(), isEnabled: { true },
                send: { message, _ in messages.append(message) }
            )
            var session = SessionState(
                sessionId: source + ":test", cwd: "/workspace/demo", phase: .processing)
            session.conversationInfo = ConversationInfo(
                summary: "Current title", lastMessage: "Current answer",
                lastMessageRole: "assistant",
                lastUserMessage: """
                    [Orca: if you asked your owner a question in this chat that's clearly still unanswered and still matters, put it on an item as Needs you. Add an item if you need one.]

                    Current request
                    """,
                clientName: source
            )
            var state = AntigravitySession(conversationId: "test")
            let start = try JSONDecoder().decode(
                AntigravityHookMetadata.self,
                from: Data(#"{"conversationId":"test","hasError":false,"isSubagent":false}"#.utf8))
            let stop = try JSONDecoder().decode(
                AntigravityHookMetadata.self,
                from: Data(
                    #"{"conversationId":"test","hasError":false,"isSubagent":false,"fullyIdle":true,"terminationReason":"NO_TOOL_CALL"}"#
                        .utf8))
            state.apply(event: "PreInvocation", metadata: start)
            session.antigravity = state
            await coordinator.processSnapshot([session])
            state.apply(event: "Stop", metadata: stop)
            session.antigravity = state
            session.phase = .waitingForInput
            await coordinator.processSnapshot([session])
            let text = try XCTUnwrap(messages.first?.text)
            XCTAssertTrue(text.contains("**本轮任务**\n> [Orca]\n> Current request"))
            XCTAssertFalse(text.contains("[Orca: if you asked your owner"))
            for expected in [
                "**项目与会话**", "**主题**", "Current title", "**本轮任务**", "Current request", "**最新结果**",
                "Current answer", "**执行详情**",
            ] {
                XCTAssertTrue(text.contains(expected), "Missing \(expected) for \(source)")
            }
        }
    }

    /// Suppress exact NO_REPLY for agy regardless of the prompt and preserve errors.
    func testAntigravitySilencesOnlyExactNoReply() async throws {
        let statusMail = """
            ──── From: ORCA_SESSION_ID:A1234567-ABCD-4321-ABCD-0123456789AB (orca_session_id:a1234567-abcd-4321-abcd-0123456789ab) (status) ────
            Subject: Re: Design QA Round 2
            Design QA passed.

            [When you answer agent mail, answer once and only what it asks.]
            """
        let itemStatusMail = """
            ──── From: ORCA:ITEMS (orca:items) (status) ────
            Subject: Your owner commented (item 16 "P0")
            Your owner changed item 16.
            """
        let cases: [(name: String, prompt: String?, response: String, hasError: Bool, expectedTitle: String?)] = [
            ("silent status", statusMail, " NO_REPLY\n", false, nil),
            ("silent item update", itemStatusMail, "NO_REPLY", false, nil),
            ("rules update", "[Orca rules update: SeaRD]\nYour name is SeaRD.", "NO_REPLY", false, nil),
            ("normal request", "Return NO_REPLY as a fixture", "NO_REPLY", false, nil),
            ("missing prompt", nil, "NO_REPLY", false, nil),
            ("real reply", statusMail, "NO_REPLY was recorded", false, "Vibe Notch - Task Completed"),
            ("failed status", statusMail, "NO_REPLY", true, "Vibe Notch - Task Error"),
        ]
        for item in cases {
            var notifications: [DingTalkMessage] = []
            let coordinator = DingTalkNotificationCoordinator(
                credentialStore: ContentTestCredentials(), isEnabled: { true },
                send: { message, _ in notifications.append(message) }
            )
            let start = AntigravityHookMetadata(
                conversationId: "test", executionNum: nil, invocationNum: nil, fullyIdle: nil,
                terminationReason: nil, hasError: false, isSubagent: false
            )
            let stop = AntigravityHookMetadata(
                conversationId: "test", executionNum: nil, invocationNum: nil, fullyIdle: true,
                terminationReason: "NO_TOOL_CALL",
                hasError: item.hasError, isSubagent: false
            )
            var state = AntigravitySession(conversationId: "test")
            state.apply(event: "PreInvocation", metadata: start)
            var session = SessionState(sessionId: "antigravity-cli:test", cwd: "/workspace/pm", phase: .processing)
            session.antigravity = state
            await coordinator.processSnapshot([session])

            state.apply(event: "Stop", metadata: stop)
            session.antigravity = state
            session.phase = .waitingForInput
            session.conversationInfo = ConversationInfo(
                lastMessage: item.response, lastMessageRole: "assistant",
                firstUserMessage: statusMail, lastUserMessage: item.prompt, clientName: "antigravity-cli"
            )
            await coordinator.processSnapshot([session])
            await coordinator.processSnapshot([session])
            XCTAssertEqual(notifications.map(\.title), item.expectedTitle.map { [$0] } ?? [], item.name)
        }
    }

    /// A verified pending decision still produces its own card after a silent response.
    func testNoReplyKeepsOrcaPendingDecision() async throws {
        for (pending, expectedTitle) in [(false, nil), (true, "Vibe Notch - 待确认")] as [(Bool, String?)] {
            var messages: [DingTalkMessage] = []
            let coordinator = DingTalkNotificationCoordinator(
                credentialStore: ContentTestCredentials(), isEnabled: { true },
                send: { message, _ in messages.append(message) }
            )
            let start = AntigravityHookMetadata(
                conversationId: "test", executionNum: nil, invocationNum: nil, fullyIdle: nil,
                terminationReason: nil, hasError: false, isSubagent: false
            )
            let stop = AntigravityHookMetadata(
                conversationId: "test", executionNum: nil, invocationNum: nil, fullyIdle: true,
                terminationReason: "NO_TOOL_CALL", hasError: false, isSubagent: false
            )
            var state = AntigravitySession(conversationId: "test")
            state.apply(event: "PreInvocation", metadata: start)
            var session = SessionState(sessionId: "antigravity-cli:test", cwd: "/workspace/project", phase: .processing)
            session.antigravity = state
            await coordinator.processSnapshot([session])

            state.apply(event: "Stop", metadata: stop)
            if pending {
                state.orcaPendingDecision = OrcaPendingDecision(
                    number: 56, botName: "Design", title: "Project", questions: ["Merge?"]
                )
            }
            session.antigravity = state
            session.phase = .waitingForInput
            session.conversationInfo = ConversationInfo(
                lastMessage: "NO_REPLY", lastMessageRole: "assistant",
                lastUserMessage: """
                    ──── From: ORCA_SESSION_ID:A1234567-ABCD-4321-ABCD-0123456789AB (orca_session_id:a1234567-abcd-4321-abcd-0123456789ab) (question) ────
                    Subject: Question
                    """,
                clientName: "antigravity-cli"
            )
            await coordinator.processSnapshot([session])
            XCTAssertEqual(messages.map(\.title), expectedTitle.map { [$0] } ?? [])
        }
    }

    /// Waiting handoffs are quiet unless the turn also needs owner input or reports an error.
    func testVerifiedWaitingHandoffPreservesPendingAndErrorNotifications() async {
        for (pending, failed, expected) in [
            (false, false, nil), (true, false, "Vibe Notch - 待确认"),
            (false, true, "Vibe Notch - Task Error"),
        ] as [(Bool, Bool, String?)] {
            var messages: [DingTalkMessage] = []
            let coordinator = DingTalkNotificationCoordinator(
                credentialStore: ContentTestCredentials(), isEnabled: { true },
                send: { message, _ in messages.append(message) }
            )
            var state = AntigravitySession(conversationId: "waiting")
            var session = SessionState(sessionId: "antigravity-cli:waiting", cwd: "/workspace/qa", phase: .processing)
            session.antigravity = state
            await coordinator.processSnapshot([session])

            state.completionID = "completed"
            state.outcome = failed ? .failed : .completed
            state.orcaWaitingHandoff = true
            if pending {
                state.orcaPendingDecision = OrcaPendingDecision(number: 124, botName: nil, title: "QA", questions: ["Proceed?"])
            }
            session.phase = .waitingForInput
            session.antigravity = state
            session.conversationInfo = ConversationInfo(lastMessage: "QA FAIL", lastMessageRole: "assistant")
            await coordinator.processSnapshot([session])
            XCTAssertEqual(messages.map(\.title), expected.map { [$0] } ?? [])
        }
    }

    /// Pending decisions use Orca's current status, actor and structured questions.
    func testOrcaDecisionRequiresCurrentNeedsYouTransition() throws {
        let json = """
            {"ok":true,"result":{"item":{"number":53,"status":"needs_you","title":"P0",
            "owner":{"botId":"4dbde965-e261-4c48-8efc-fab8df9e8a60","name":"SeaDevOps"}},
            "events":[{"kind":"commented","at":2000,
              "actor":{"botId":"4dbde965-e261-4c48-8efc-fab8df9e8a60","chatId":"home"},
              "data":{"ask":{"questions":[{"prompt":"现在合并 PR #1 吗？"}]}}},
              {"kind":"status","at":2000,
               "actor":{"botId":"4dbde965-e261-4c48-8efc-fab8df9e8a60","chatId":"home"},
               "data":{"to":"needs_you"}}]}}
            """
        let startedAt = Date(timeIntervalSince1970: 1)
        let endedAt = Date(timeIntervalSince1970: 3)
        let decision = try XCTUnwrap(
            OrcaPendingDecision.decode(json, itemNumber: 53, startedAt: startedAt, endedAt: endedAt)
        )
        XCTAssertEqual(decision.source, "Orca · SeaDevOps · 待办 #53")
        XCTAssertEqual(decision.title, "P0")
        XCTAssertEqual(decision.questions, ["现在合并 PR #1 吗？"])
        let unverifiedBot = json.replacingOccurrences(
            of: "4dbde965-e261-4c48-8efc-fab8df9e8a60", with: "unknown")
        XCTAssertEqual(
            OrcaPendingDecision.decode(
                unverifiedBot, itemNumber: 53, startedAt: startedAt, endedAt: endedAt)?.source,
            "Orca · 待办 #53"
        )
        XCTAssertNil(
            OrcaPendingDecision.decode(json, itemNumber: 54, startedAt: startedAt, endedAt: endedAt)
        )
        XCTAssertNil(
            OrcaPendingDecision.decode(json, itemNumber: 53, startedAt: endedAt, endedAt: endedAt))
        let answered = json.replacingOccurrences(
            of: #""status":"needs_you""#, with: #""status":"in_progress""#)
        XCTAssertNil(
            OrcaPendingDecision.decode(
                answered, itemNumber: 53, startedAt: startedAt, endedAt: endedAt))
        XCTAssertEqual(OrcaPendingDecision.itemNumber(in: "[Orca: Item 53 is In progress]"), 53)
        XCTAssertNil(OrcaPendingDecision.itemNumber(in: "讨论 [Orca: Item 53]"))
    }

    /// A long-lived item may return only old events until its current question is used as the cursor.
    func testOrcaDecisionReadsCurrentQuestionAfterOldEventPage() throws {
        let item = """
            {"number":16,"status":"needs_you","title":"P0","lastEventId":"e656",
             "owner":{"botId":"4dbde965-e261-4c48-8efc-fab8df9e8a60","name":"SeaPM"},
             "question":{"eventId":"e655","decisions":[{"question":"下一步如何推进？"}]}}
            """
        let oldPage = """
            {"ok":true,"result":{"item":\(item),
            "events":[{"id":"e298","kind":"status","at":1000,"data":{"to":"waiting"}}]}}
            """
        let currentPage = """
            {"ok":true,"result":{"item":\(item),
            "events":[{"id":"e656","kind":"status","at":2000,
            "actor":{"botId":"4dbde965-e261-4c48-8efc-fab8df9e8a60"},"data":{"to":"needs_you"}}]}}
            """
        var cursors: [String?] = []
        let decision = OrcaPendingDecision.lookup(
            itemNumber: 16, startedAt: Date(timeIntervalSince1970: 1.5),
            endedAt: Date(timeIntervalSince1970: 3)
        ) { number, after in
            XCTAssertEqual(number, 16)
            cursors.append(after)
            switch after {
            case nil: return oldPage
            case "e655": return currentPage
            default: return nil
            }
        }
        XCTAssertEqual(cursors, [nil, "e655"])
        XCTAssertEqual(decision?.source, "Orca · SeaPM · 待办 #16")
        XCTAssertEqual(decision?.questions, ["下一步如何推进？"])
    }

    /// Renders pending questions independently of the truncated assistant response.
    func testOrcaPendingDecisionCardIncludesSourceAndQuestion() async throws {
        var messages: [DingTalkMessage] = []
        let coordinator = DingTalkNotificationCoordinator(
            credentialStore: ContentTestCredentials(), isEnabled: { true },
            send: { message, _ in messages.append(message) }
        )
        let start = AntigravityHookMetadata(
            conversationId: "test", executionNum: nil, invocationNum: nil, fullyIdle: nil,
            terminationReason: nil, hasError: false, isSubagent: false
        )
        let stop = AntigravityHookMetadata(
            conversationId: "test", executionNum: nil, invocationNum: nil, fullyIdle: true,
            terminationReason: "NO_TOOL_CALL", hasError: false, isSubagent: false
        )
        var session = SessionState(
            sessionId: "antigravity-cli:test", cwd: "/workspace/pm", phase: .processing)
        var state = AntigravitySession(conversationId: "test")
        state.apply(event: "PreInvocation", metadata: start)
        session.antigravity = state
        await coordinator.processSnapshot([session])

        state.apply(event: "Stop", metadata: stop)
        state.orcaPendingDecision = OrcaPendingDecision(
            number: 53, botName: "SeaDevOps", title: "P0", questions: ["现在合并 PR #1 吗？"]
        )
        session.antigravity = state
        session.phase = .waitingForInput
        session.conversationInfo = ConversationInfo(
            lastMessage: String(repeating: "结果", count: 220), clientName: "antigravity-cli"
        )
        await coordinator.processSnapshot([session])
        await coordinator.processSnapshot([session])

        XCTAssertEqual(messages.map(\.title), ["Vibe Notch - 待确认"])
        let card = try XCTUnwrap(messages.first?.text)
        XCTAssertTrue(card.contains("**来源**：Orca · SeaDevOps · 待办 #53"))
        XCTAssertTrue(card.contains("**状态**：⏳ 待确认"))
        XCTAssertTrue(card.contains("**待确认**\n- 现在合并 PR #1 吗？"))
        XCTAssertFalse(card.contains("执行完成"))
    }

    /// Whitespace-only summary and prompt strings must fall back to non-empty fields rather than rendering blank lines.
    func testWhitespaceSummaryAndPromptFallbackCleanly() async throws {
        var messages: [DingTalkMessage] = []
        let coordinator = DingTalkNotificationCoordinator(
            credentialStore: ContentTestCredentials(), isEnabled: { true },
            send: { message, _ in messages.append(message) }
        )

        var state = AntigravitySession(conversationId: "fallback-1")
        let start = try JSONDecoder().decode(
            AntigravityHookMetadata.self,
            from: Data(#"{"conversationId":"fallback-1","hasError":false,"isSubagent":false}"#.utf8)
        )
        let stop = try JSONDecoder().decode(
            AntigravityHookMetadata.self,
            from: Data(
                #"{"conversationId":"fallback-1","hasError":false,"isSubagent":false,"fullyIdle":true,"terminationReason":"NO_TOOL_CALL"}"#
                    .utf8))
        state.apply(event: "PreInvocation", metadata: start)

        var session = SessionState(
            sessionId: "antigravity:fallback-1", cwd: "/workspace/demo", phase: .processing)
        session.conversationInfo = ConversationInfo(
            summary: "   ",
            lastMessage: "已完成排查",
            lastMessageRole: "assistant",
            firstUserMessage: "",
            lastUserMessage: "排查钉钉通知来源",
            clientName: "antigravity"
        )
        session.antigravity = state
        await coordinator.processSnapshot([session])

        state.apply(event: "Stop", metadata: stop)
        session.antigravity = state
        session.phase = .waitingForInput
        await coordinator.processSnapshot([session])

        let firstText = try XCTUnwrap(messages.first?.text)
        XCTAssertTrue(firstText.contains("- **主题**：排查钉钉通知来源"))
        XCTAssertTrue(firstText.contains("> 排查钉钉通知来源"))

        // Also verify empty lastUserMessage falls back to 未提供任务描述 instead of a bare "> "
        messages.removeAll()
        var emptyState = AntigravitySession(conversationId: "fallback-2")
        let start2 = try JSONDecoder().decode(
            AntigravityHookMetadata.self,
            from: Data(#"{"conversationId":"fallback-2","hasError":false,"isSubagent":false}"#.utf8)
        )
        let stop2 = try JSONDecoder().decode(
            AntigravityHookMetadata.self,
            from: Data(
                #"{"conversationId":"fallback-2","hasError":false,"isSubagent":false,"fullyIdle":true,"terminationReason":"NO_TOOL_CALL"}"#
                    .utf8))
        emptyState.apply(event: "PreInvocation", metadata: start2)
        var emptySession = SessionState(
            sessionId: "antigravity:fallback-2", cwd: "/workspace/demo", phase: .processing)
        emptySession.conversationInfo = ConversationInfo(
            summary: "",
            lastMessage: "",
            lastMessageRole: nil,
            firstUserMessage: "   ",
            lastUserMessage: "",
            clientName: "antigravity"
        )
        emptySession.antigravity = emptyState
        await coordinator.processSnapshot([emptySession])

        emptyState.apply(event: "Stop", metadata: stop2)
        emptySession.antigravity = emptyState
        emptySession.phase = .waitingForInput
        await coordinator.processSnapshot([emptySession])

        let secondText = try XCTUnwrap(messages.first?.text)
        XCTAssertTrue(secondText.contains("- **主题**：未命名会话"))
        XCTAssertTrue(secondText.contains("> 未提供任务描述"))
        XCTAssertTrue(secondText.contains("> 未能获取本轮最终回复，请返回原会话查看。"))
    }
}

/// Supplies fixtures only to the in-memory message recorder.
@MainActor
private final class ContentTestCredentials: DingTalkCredentialStoring {
    /// Return synthetic credentials without touching disk.
    func load() throws -> DingTalkCredentials {
        DingTalkCredentials(token: "fixture", signingSecret: "")
    }
    /// Keep the user's credentials unchanged.
    func save(_ credentials: DingTalkCredentials) throws {}
    /// Keep the user's credentials unchanged.
    func clear() throws {}
}
