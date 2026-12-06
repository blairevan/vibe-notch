import Foundation
import XCTest
@testable import Vibe_Notch

/// Verifies DingTalk notifications derived from unified session snapshots.
@MainActor
final class DingTalkNotificationCoordinatorTests: XCTestCase {
    /// An exact NO_REPLY suppresses ordinary completion but preserves results and errors.
    func testNoReplyCompletionIsSilentAcrossClients() async {
        let cases: [(response: String, role: String, error: String?, expectedTitle: String?)] = [
            (" NO_REPLY\n", "assistant", nil, nil),
            ("NO_REPLY was recorded", "assistant", nil, "Vibe Notch - Task Completed"),
            ("NO_REPLY", "assistant", "Command failed", "Vibe Notch - Task Error"),
            ("NO_REPLY", "user", nil, "Vibe Notch - Task Completed"),
        ]
        for client in ["codex", "claude", "dsh"] {
            for (response, role, error, expectedTitle) in cases {
                var messages: [DingTalkMessage] = []
                let coordinator = DingTalkNotificationCoordinator(
                    credentialStore: TestCredentialStore(), isEnabled: { true },
                    send: { message, _ in messages.append(message) }
                )
                var session = makeSession(phase: .processing)
                session.conversationInfo.clientName = client
                await coordinator.processSnapshot([session])

                session.phase = .waitingForInput
                session.conversationInfo.isTurnCompleted = true
                session.conversationInfo.lastMessage = response
                session.conversationInfo.lastMessageRole = role
                session.conversationInfo.lastErrorMessage = error
                await coordinator.processSnapshot([session])
                XCTAssertEqual(messages.map(\.title), expectedTitle.map { [$0] } ?? [], client)
            }
        }
    }

    /// Repeated permission snapshots must not restart an exhausted retry budget.
    func testFailedPermissionDoesNotRetryOnEverySnapshot() async {
        var attempts = 0
        let coordinator = DingTalkNotificationCoordinator(
            credentialStore: TestCredentialStore(), isEnabled: { true },
            send: { _, _ in attempts += 1; throw DingTalkClientError.httpStatus(503) },
            sleep: { _ in }
        )
        await coordinator.processSnapshot([makeSession(phase: .processing)])
        await coordinator.processSnapshot([makePermissionSession(toolUseId: "limited")])
        await coordinator.processSnapshot([makePermissionSession(toolUseId: "limited")])
        XCTAssertEqual(attempts, 4)
    }

    /// Exhausted transient delivery stops after four attempts with bounded backoff.
    func testRetryBudgetIsBounded() async {
        var attempts = 0
        var delays: [UInt64] = []
        let coordinator = DingTalkNotificationCoordinator(
            credentialStore: TestCredentialStore(), isEnabled: { true },
            send: { _, _ in attempts += 1; throw DingTalkClientError.httpStatus(503) },
            sleep: { delays.append($0) }
        )
        await coordinator.processSnapshot([makeSession(phase: .processing)])
        await coordinator.processSnapshot([makeSession(phase: .waitingForInput)])
        await coordinator.processSnapshot([makeSession(phase: .waitingForInput)])
        XCTAssertEqual(attempts, 4)
        XCTAssertEqual(delays, [2_000_000_000, 5_000_000_000, 15_000_000_000])
    }

    /// Another completion transition during backoff cannot enqueue the same delivery.
    func testInFlightCompletionIsDeduplicated() async {
        var attempts = 0
        var coordinator: DingTalkNotificationCoordinator?
        coordinator = DingTalkNotificationCoordinator(
            credentialStore: TestCredentialStore(), isEnabled: { true },
            send: { _, _ in
                attempts += 1
                if attempts == 1 { throw DingTalkClientError.httpStatus(503) }
            },
            sleep: { _ in
                await coordinator?.processSnapshot([self.makeSession(phase: .processing)])
                await coordinator?.processSnapshot([self.makeSession(phase: .waitingForInput)])
            }
        )
        await coordinator?.processSnapshot([makeSession(phase: .processing)])
        await coordinator?.processSnapshot([makeSession(phase: .waitingForInput)])
        XCTAssertEqual(attempts, 2)
        coordinator = nil
    }

    /// Stopping while waiting prevents all subsequent retry attempts.
    func testStopCancelsRetry() async {
        var attempts = 0
        var coordinator: DingTalkNotificationCoordinator?
        coordinator = DingTalkNotificationCoordinator(
            credentialStore: TestCredentialStore(), isEnabled: { true },
            send: { _, _ in attempts += 1; throw DingTalkClientError.httpStatus(503) },
            sleep: { _ in coordinator?.stop() }
        )
        await coordinator?.processSnapshot([makeSession(phase: .processing)])
        await coordinator?.processSnapshot([makeSession(phase: .waitingForInput)])
        XCTAssertEqual(attempts, 1)
        coordinator = nil
    }

    /// HTTP rate limiting must honor the server's retry-after instead of early retrying.
    func testRateLimitHonorsRetryAfter() async {
        var requests = 0
        var delays: [UInt64] = []
        let client = DingTalkClient(transport: { request in
            requests += 1
            let response = try XCTUnwrap(HTTPURLResponse(
                url: try XCTUnwrap(request.url), statusCode: requests == 1 ? 429 : 200,
                httpVersion: nil, headerFields: ["Retry-After": "30"]
            ))
            return (Data(#"{"errcode":0,"errmsg":"ok"}"#.utf8), response)
        })
        let coordinator = DingTalkNotificationCoordinator(
            credentialStore: TestCredentialStore(), isEnabled: { true },
            send: { try await client.send($0, credentials: $1) },
            sleep: { delays.append($0) }
        )
        await coordinator.processSnapshot([makeSession(phase: .processing)])
        await coordinator.processSnapshot([makeSession(phase: .waitingForInput)])
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(delays, [30_000_000_000])
    }

    /// A transient send failure must be retried without another completion event.
    func testTransientFailureRetriesCompletion() async {
        var attempts = 0
        let coordinator = DingTalkNotificationCoordinator(
            credentialStore: TestCredentialStore(), isEnabled: { true },
            send: { _, _ in
                attempts += 1
                if attempts == 1 { throw DingTalkClientError.transport(code: -1005) }
            }
        )
        await coordinator.processSnapshot([makeSession(phase: .processing)])
        await coordinator.processSnapshot([makeSession(phase: .waitingForInput)])
        await coordinator.processSnapshot([makeSession(phase: .processing)])
        await coordinator.processSnapshot([makeSession(phase: .waitingForInput)])
        XCTAssertEqual(attempts, 2, "One failed attempt plus one success; later duplicates stay suppressed")
    }

    /// Failed delivery must not create a successful completion fingerprint.
    func testFailedCompletionCanBeSentOnLaterTransition() async {
        var attempts = 0
        let coordinator = DingTalkNotificationCoordinator(
            credentialStore: TestCredentialStore(), isEnabled: { true },
            send: { _, _ in
                attempts += 1
                if attempts == 1 { throw DingTalkClientError.httpStatus(401) }
            }
        )
        await coordinator.processSnapshot([makeSession(phase: .processing)])
        await coordinator.processSnapshot([makeSession(phase: .waitingForInput)])
        await coordinator.processSnapshot([makeSession(phase: .processing)])
        await coordinator.processSnapshot([makeSession(phase: .waitingForInput)])
        XCTAssertEqual(attempts, 2)
    }

    /// Verifies the initial snapshot seeds state without notifying.
    func testInitialWaitingSnapshotDoesNotNotify() async {
        let recorder = MessageRecorder()
        let coordinator = makeCoordinator(recorder: recorder)

        await coordinator.processSnapshot([makeSession(phase: .waitingForInput)])

        XCTAssertTrue(recorder.messages.isEmpty)
    }

   /// Verifies a transition to waiting-for-input notifies exactly once.
   func testTransitionToWaitingForInputNotifiesOnce() async {
       let recorder = MessageRecorder()
       let coordinator = makeCoordinator(recorder: recorder)

       await coordinator.processSnapshot([makeSession(phase: .processing)])
       await coordinator.processSnapshot([makeSession(phase: .waitingForInput)])
       await coordinator.processSnapshot([makeSession(phase: .waitingForInput)])

       XCTAssertEqual(recorder.messages.count, 1)
       XCTAssertEqual(recorder.messages.first?.title, "Vibe Notch - Task Completed")
   }

    /// Verifies repeated completion transitions with identical assistant responses are deduplicated.
    func testDuplicateCompletionSnapshotIsNotifiedOnlyOnce() async {
        let recorder = MessageRecorder()
        let coordinator = makeCoordinator(recorder: recorder)

        // Turn 1 completion
        let sessionTurn1 = makeSession(phase: .processing)
        await coordinator.processSnapshot([sessionTurn1])
        var sessionTurn1Done = sessionTurn1
        sessionTurn1Done.phase = .waitingForInput
        await coordinator.processSnapshot([sessionTurn1Done])
        XCTAssertEqual(recorder.messages.count, 1)

        // Duplicate trigger (e.g. notify bridge or repeated stop hook with identical content)
        var sessionTurn1Duplicate = sessionTurn1Done
        sessionTurn1Duplicate.phase = .processing
        await coordinator.processSnapshot([sessionTurn1Duplicate])
        await coordinator.processSnapshot([sessionTurn1Done])
        XCTAssertEqual(recorder.messages.count, 1, "Duplicate completion for same turn must be suppressed")

        // Turn 2 completion with new user input and new assistant response
        var sessionTurn2 = sessionTurn1
        sessionTurn2.conversationInfo.lastUserMessage = "新一轮提问"
        sessionTurn2.conversationInfo.lastMessage = "新一轮回答"
        sessionTurn2.phase = .processing
        await coordinator.processSnapshot([sessionTurn2])
        var sessionTurn2Done = sessionTurn2
        sessionTurn2Done.phase = .waitingForInput
        await coordinator.processSnapshot([sessionTurn2Done])
        XCTAssertEqual(recorder.messages.count, 2, "Distinct turn completion must be notified")
    }

   /// Verifies a newly discovered waiting session is not mistaken for a completed task.
    func testNewWaitingSessionDoesNotNotifyUntilKnownTransition() async {
        let recorder = MessageRecorder()
        let coordinator = makeCoordinator(recorder: recorder)

        await coordinator.processSnapshot([])
        await coordinator.processSnapshot([makeSession(phase: .waitingForInput)])
        await coordinator.processSnapshot([makeSession(phase: .processing)])
        await coordinator.processSnapshot([makeSession(phase: .waitingForInput)])

        XCTAssertEqual(recorder.messages.count, 1)
    }

    /// Verifies each permission tool identifier notifies only once.
    func testPermissionToolUseIdNotifiesOnce() async {
        let recorder = MessageRecorder()
        let coordinator = makeCoordinator(recorder: recorder)

        await coordinator.processSnapshot([makeSession(phase: .processing)])
        await coordinator.processSnapshot([makePermissionSession(toolUseId: "tool-1")])
        await coordinator.processSnapshot([makePermissionSession(toolUseId: "tool-1")])
        await coordinator.processSnapshot([makePermissionSession(toolUseId: "tool-2")])

        XCTAssertEqual(recorder.messages.count, 2)
        XCTAssertTrue(recorder.messages.allSatisfy { $0.title == "Vibe Notch - Permission Required" })
    }

    /// Verifies removing a session clears its permission deduplication state.
    func testRemovedSessionClearsDeduplicationState() async {
        let recorder = MessageRecorder()
        let coordinator = makeCoordinator(recorder: recorder)

        await coordinator.processSnapshot([makeSession(phase: .processing)])
        await coordinator.processSnapshot([makePermissionSession(toolUseId: "tool-1")])
        await coordinator.processSnapshot([])
        await coordinator.processSnapshot([makeSession(phase: .processing)])
        await coordinator.processSnapshot([makePermissionSession(toolUseId: "tool-1")])

        XCTAssertEqual(recorder.messages.count, 2)
    }

    /// Verifies disabled notifications still advance state without sending.
    func testDisabledTransitionDoesNotSendOrBackfill() async {
        let recorder = MessageRecorder()
        var isEnabled = false
        let coordinator = makeCoordinator(recorder: recorder, isEnabled: { isEnabled })

        await coordinator.processSnapshot([makeSession(phase: .processing)])
        await coordinator.processSnapshot([makeSession(phase: .waitingForInput)])
        isEnabled = true
        await coordinator.processSnapshot([makeSession(phase: .waitingForInput)])

        XCTAssertTrue(recorder.messages.isEmpty)
    }

    /// Verifies session initialization (idle to waitingForInput) does not trigger task completion.
    func testIdleToWaitingForInputDoesNotNotify() async {
        let recorder = MessageRecorder()
        let coordinator = makeCoordinator(recorder: recorder)

        await coordinator.processSnapshot([])
        await coordinator.processSnapshot([makeSession(phase: .idle)])
        await coordinator.processSnapshot([makeSession(phase: .waitingForInput)])

        XCTAssertTrue(recorder.messages.isEmpty)
    }

    /// Verifies empty session without user prompts does not trigger notification even on processing to waitingForInput.
    func testEmptySessionWithoutUserPromptDoesNotNotify() async {
        let recorder = MessageRecorder()
        let coordinator = makeCoordinator(recorder: recorder)

        let emptySessionProcessing = SessionState(
            sessionId: "empty-session",
            cwd: "/",
            projectName: "/",
            phase: .processing,
            conversationInfo: ConversationInfo()
        )
        var emptySessionWaiting = emptySessionProcessing
        emptySessionWaiting.phase = .waitingForInput

        await coordinator.processSnapshot([])
        await coordinator.processSnapshot([emptySessionProcessing])
        await coordinator.processSnapshot([emptySessionWaiting])

        XCTAssertTrue(recorder.messages.isEmpty)
    }

    /// Verifies the first waiting state after context compaction is an internal
    /// recovery boundary and does not notify with the pre-compaction response.
    func testContextCompactionDoesNotNotifyIntermediateWaitingState() async {
        let recorder = MessageRecorder()
        let coordinator = makeCoordinator(recorder: recorder)

        await coordinator.processSnapshot([makeSession(phase: .processing)])
        await coordinator.processSnapshot([makeSession(phase: .compacting)])
        await coordinator.processSnapshot([makeSession(phase: .processing)])
        await coordinator.processSnapshot([makeSession(phase: .waitingForInput)])

        XCTAssertTrue(recorder.messages.isEmpty)

        var finalSession = makeSession(phase: .processing)
        finalSession.conversationInfo.lastMessage = "压缩后生成的最终结果"
        await coordinator.processSnapshot([finalSession])
        finalSession.phase = .waitingForInput
        await coordinator.processSnapshot([finalSession])

        XCTAssertEqual(recorder.messages.count, 1)
    }

    /// Verifies context compaction where user message changed but assistant message is still pre-compaction does not notify.
    func testContextCompactionWithUpdatedUserMessageDoesNotNotifyIntermediateState() async {
        let recorder = MessageRecorder()
        let coordinator = makeCoordinator(recorder: recorder)

        var session1 = makeSession(phase: .processing)
        session1.conversationInfo.lastUserMessage = "确认"
        session1.conversationInfo.lastMessage = "旧的助手提示"
        await coordinator.processSnapshot([session1])

        session1.phase = .compacting
        await coordinator.processSnapshot([session1])

        session1.phase = .processing
        await coordinator.processSnapshot([session1])

        // When recovered into waitingForInput, user prompt was updated to 'y', but assistant has not emitted a new reply
        var recoveredSession = session1
        recoveredSession.phase = .waitingForInput
        recoveredSession.conversationInfo.lastUserMessage = "y"
        recoveredSession.conversationInfo.lastMessage = "旧的助手提示"
        await coordinator.processSnapshot([recoveredSession])

        XCTAssertTrue(recorder.messages.isEmpty)

        // Once new response is produced, it notifies
        var finalSession = recoveredSession
        finalSession.phase = .processing
        finalSession.conversationInfo.lastMessage = "新的执行结果"
        await coordinator.processSnapshot([finalSession])
        finalSession.phase = .waitingForInput
        await coordinator.processSnapshot([finalSession])

        XCTAssertEqual(recorder.messages.count, 1)
    }

    /// Verifies that Codex sessions with ongoing turns (isTurnCompleted == false) do not trigger task completion notifications.
    func testCodexActiveTaskStartedDoesNotNotifyCompletion() async {
        let recorder = MessageRecorder()
        let coordinator = makeCoordinator(recorder: recorder)

        var codexSession = makeSession(phase: .processing)
        codexSession.conversationInfo.clientName = "codex"
        codexSession.conversationInfo.isTurnCompleted = false
        codexSession.conversationInfo.lastUserMessage = "执行任务"
        codexSession.conversationInfo.lastMessage = "之前的结果"
        await coordinator.processSnapshot([codexSession])

        // Erroneously enters waitingForInput while turn is not completed
        codexSession.phase = .waitingForInput
        await coordinator.processSnapshot([codexSession])

        XCTAssertTrue(recorder.messages.isEmpty)

        // Now turn actually completes
        codexSession.phase = .processing
        codexSession.conversationInfo.isTurnCompleted = true
        codexSession.conversationInfo.lastMessage = "任务已真正完成"
        await coordinator.processSnapshot([codexSession])

        codexSession.phase = .waitingForInput
        await coordinator.processSnapshot([codexSession])

        XCTAssertEqual(recorder.messages.count, 1)
        XCTAssertTrue(recorder.messages[0].text.contains("任务已真正完成"))
    }

    /// Verifies messages include rich safe context and blockquoted summaries.
    func testMessageContainsProjectNameAndRichFields() async {
        let recorder = MessageRecorder()
        let coordinator = makeCoordinator(recorder: recorder)

        let session = SessionState(
            sessionId: "session-1",
            cwd: "/Users/private/vibe-notch",
            projectName: "vibe-notch",
            pid: 12345,
            tty: "ttys002",
            phase: .processing,
            conversationInfo: ConversationInfo(
                summary: "优化钉钉通知",
                lastMessage: "任务已顺利完成，欢迎进行测试。",
                lastMessageRole: "assistant",
                lastToolName: nil,
                firstUserMessage: "修改通知内容",
                lastUserMessageDate: nil,
                lastUserMessage: "请帮我增加本轮任务展示"
            ),
            createdAt: Date(timeIntervalSince1970: 1_700_000_000 - 85) // 85s duration
        )

        await coordinator.processSnapshot([session])
        var waitingSession = session
        waitingSession.phase = .waitingForInput
        await coordinator.processSnapshot([waitingSession])

        let text = recorder.messages.first?.text ?? ""
        XCTAssertTrue(text.contains("vibe-notch"))
        XCTAssertTrue(text.contains("优化钉钉通知"))
        XCTAssertTrue(text.contains("请帮我增加本轮任务展示"))
        XCTAssertTrue(text.contains("任务已顺利完成，欢迎进行测试。"))
        XCTAssertTrue(text.contains("1分25秒"))
        XCTAssertTrue(text.contains("Claude Code (ttys002, PID: 12345)"))
        XCTAssertFalse(text.contains("/Users/private/vibe-notch"))
    }

    /// Verifies long assistant response is truncated head-200 and tail-200 with ellipsis.
    func testLongAssistantResultTruncation() async {
        let recorder = MessageRecorder()
        let coordinator = makeCoordinator(recorder: recorder)

        let head = String(repeating: "A", count: 250)
        let tail = String(repeating: "B", count: 250)
        let longMessage = head + tail // 500 chars

        let session = SessionState(
            sessionId: "session-1",
            cwd: "/Users/private/vibe-notch",
            projectName: "vibe-notch",
            phase: .processing,
            conversationInfo: ConversationInfo(
                summary: nil,
                lastMessage: longMessage,
                lastMessageRole: "assistant",
                lastToolName: nil,
                firstUserMessage: "首条用户指令",
                lastUserMessageDate: nil
            )
        )

        await coordinator.processSnapshot([session])
        var waitingSession = session
        waitingSession.phase = .waitingForInput
        await coordinator.processSnapshot([waitingSession])

        let text = recorder.messages.first?.text ?? ""
        XCTAssertTrue(text.contains(String(repeating: "A", count: 100)))
        XCTAssertTrue(text.contains("..."))
        XCTAssertTrue(text.contains(String(repeating: "B", count: 100)))
        XCTAssertTrue(text.contains("首条用户指令"))
    }

    /// Verifies permission message contains rich metadata while excluding paths and tool input.
    func testPermissionMessageContainsRichMetadata() async {
        let recorder = MessageRecorder()
        let coordinator = makeCoordinator(recorder: recorder)

        await coordinator.processSnapshot([makeSession(phase: .processing)])
        await coordinator.processSnapshot([makePermissionSession(toolUseId: "tool-private")])

        let text = recorder.messages.first?.text ?? ""
        XCTAssertTrue(text.contains("vibe-notch"))
        XCTAssertTrue(text.contains("Bash"))
        XCTAssertTrue(text.contains("等待权限审批"))
        XCTAssertFalse(text.contains("/Users/private/vibe-notch"))
        XCTAssertTrue(text.contains("private command"))
    }

    /// Verifies GUI processes without TTY are labeled as Codex Desktop.
    func testGUIProcessTerminalFormatting() async {
        let recorder = MessageRecorder()
        let coordinator = makeCoordinator(recorder: recorder)

        let session = SessionState(
            sessionId: "session-gui",
            cwd: "/opt/app/aitools",
            projectName: "aitools",
            pid: 66809,
            tty: nil,
            phase: .processing,
            conversationInfo: ConversationInfo(
                summary: "优化钉钉通知",
                lastMessage: "完成",
                lastMessageRole: "assistant",
                lastToolName: nil,
                firstUserMessage: "修改通知",
                lastUserMessageDate: nil
            )
        )

        await coordinator.processSnapshot([session])
        var waitingSession = session
        waitingSession.phase = .waitingForInput
        await coordinator.processSnapshot([waitingSession])

        let text = recorder.messages.first?.text ?? ""
        XCTAssertTrue(text.contains("Codex Desktop (PID: 66809)"))
    }

    /// Verifies modern Codex rollout parsing with item_completed UserMessage and AgentMessage.
    func testModernCodexRolloutMessageParsing() async {
        let jsonl = [
            "{\"type\":\"session_meta\",\"payload\":{\"cli_version\":\"0.149.0-alpha.4\"}}",
            "{\"type\":\"event_msg\",\"payload\":{\"type\":\"item_completed\",\"item\":{\"type\":\"UserMessage\",\"content\":[{\"type\":\"text\",\"text\":\"<in-app-browser-context>tab 1</in-app-browser-context>\\n\\n## My request:\\n执行单元测试并验证结果\"}]}}}",
            "{\"type\":\"event_msg\",\"payload\":{\"type\":\"item_completed\",\"item\":{\"type\":\"AgentMessage\",\"content\":[{\"type\":\"Text\",\"text\":\"全部 26 个测试用例已通过！\"}]}}}"
        ].joined(separator: "\n")
        
        let info = await ConversationParser.shared.parseContentForTesting(jsonl, isCodex: true)
        XCTAssertEqual(info.lastUserMessage, "执行单元测试并验证结果")
        XCTAssertEqual(info.firstUserMessage, "执行单元测试并验证结果")
        XCTAssertEqual(info.lastMessage, "全部 26 个测试用例已通过！")
        XCTAssertEqual(info.lastMessageRole, "assistant")
    }

    /// Verifies parsing a Codex rollout when a turn terminates with task_complete containing an upstream error.
    func testCodexRolloutErrorTaskCompleteParsing() async {
        let jsonl = [
            "{\"type\":\"session_meta\",\"payload\":{\"cli_version\":\"0.151.0-alpha.7.1\"}}",
            "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\",\"turn_id\":\"turn-1\"}}",
            "{\"type\":\"event_msg\",\"payload\":{\"type\":\"item_completed\",\"item\":{\"type\":\"UserMessage\",\"content\":[{\"type\":\"text\",\"text\":\"## My request:\\n增加移动端适配\"}]}}}",
            "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_complete\",\"turn_id\":\"turn-1\",\"last_agent_message\":null,\"error\":{\"message\":\"{\\\"error\\\":{\\\"message\\\":\\\"Provider error 400: Antigravity invalid request: Function call is missing a thought_signature in functionCall parts.\\\",\\\"type\\\":\\\"upstream_error\\\"}}\"}}}"
        ].joined(separator: "\n")

        let info = await ConversationParser.shared.parseContentForTesting(jsonl, isCodex: true)
        XCTAssertEqual(info.lastUserMessage, "增加移动端适配")
        XCTAssertTrue(info.isTurnCompleted)
        XCTAssertNotNil(info.lastErrorMessage)
        XCTAssertTrue(info.lastErrorMessage?.contains("Provider error 400") ?? false)
        XCTAssertTrue(info.lastMessage?.contains("❌ 异常中断") ?? false)
    }

    /// Verifies that an ongoing turn with task_started is not marked as isTurnCompleted.
    func testCodexActiveTaskStartedIsNotTurnCompleted() async {
        let jsonl = [
            "{\"type\":\"session_meta\",\"payload\":{\"cli_version\":\"0.151.0-alpha.7.1\"}}",
            "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_complete\",\"turn_id\":\"turn-1\",\"last_agent_message\":\"第一轮完成\"}}",
            "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\",\"turn_id\":\"turn-2\"}}",
            "{\"type\":\"event_msg\",\"payload\":{\"type\":\"item_completed\",\"item\":{\"type\":\"UserMessage\",\"content\":[{\"type\":\"text\",\"text\":\"## My request:\\n搞定了吗？\"}]}}}"
        ].joined(separator: "\n")

        let info = await ConversationParser.shared.parseContentForTesting(jsonl, isCodex: true)
        XCTAssertEqual(info.lastUserMessage, "搞定了吗？")
        XCTAssertFalse(info.isTurnCompleted)
    }

    /// Verifies DingTalk notification formatting for a task ended with an error.
    func testDingTalkNotificationCoordinatorErrorTaskFormatting() async {
        let recorder = MessageRecorder()
        let coordinator = DingTalkNotificationCoordinator(
            credentialStore: TestCredentialStore(),
            isEnabled: { true },
            now: { Date(timeIntervalSince1970: 1_700_000_000) },
            send: recorder.send
        )

        let processingSession = SessionState(
            sessionId: "session-err-1",
            cwd: "/opt/app/aitools/toolhub",
            projectName: "toolhub",
            phase: .processing,
            conversationInfo: ConversationInfo(
                summary: "移动端适配",
                lastMessage: nil,
                lastMessageRole: nil,
                firstUserMessage: "增加移动端适配",
                lastUserMessageDate: Date(timeIntervalSince1970: 1_700_000_000),
                lastUserMessage: "增加移动端适配",
                clientName: "codex",
                isTurnCompleted: false,
                lastErrorMessage: nil
            )
        )

        let errorSession = SessionState(
            sessionId: "session-err-1",
            cwd: "/opt/app/aitools/toolhub",
            projectName: "toolhub",
            phase: .waitingForInput,
            conversationInfo: ConversationInfo(
                summary: "移动端适配",
                lastMessage: "❌ 异常中断: Provider error 400",
                lastMessageRole: "assistant",
                firstUserMessage: "增加移动端适配",
                lastUserMessageDate: Date(timeIntervalSince1970: 1_700_000_000),
                lastUserMessage: "增加移动端适配",
                clientName: "codex",
                isTurnCompleted: true,
                lastErrorMessage: "Provider error 400: Antigravity invalid request"
            )
        )

        await coordinator.processSnapshot([processingSession])
        await coordinator.processSnapshot([errorSession])

        XCTAssertEqual(recorder.messages.count, 1)
        if let msg = recorder.messages.first {
            XCTAssertEqual(msg.title, "Vibe Notch - Task Error")
            XCTAssertTrue(msg.text.contains("### ⚠️ Vibe Notch - 任务异常中断"))
            XCTAssertTrue(msg.text.contains("❌ 执行中断 (遇到错误)"))
            XCTAssertTrue(msg.text.contains("**异常信息**"))
            XCTAssertTrue(msg.text.contains("Provider error 400: Antigravity invalid request"))
        }
    }

    func testLegacyCodexRolloutMessageParsing() async {
        let jsonl = """
        {"type":"session_meta","payload":{"cli_version":"0.148.0-alpha.15"}}
        {"type":"event_msg","payload":{"type":"user_message","message":"审查当前修改的代码"}}
        {"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"type":"output_text","text":"审查完成，无异常。"}]}}
        """
        
        let info = await ConversationParser.shared.parseContentForTesting(jsonl, isCodex: true)
        XCTAssertEqual(info.lastUserMessage, "审查当前修改的代码")
        XCTAssertEqual(info.firstUserMessage, "审查当前修改的代码")
        XCTAssertEqual(info.lastMessage, "审查完成，无异常。")
    }


        /// Verifies DSH (DeepSeek Harness) transcript parsing with session/title, user prompt, and assistant message.
    func testDshSessionTranscriptParsing() async {
        let lines = [
            #"{"type":"session","version":0,"id":"session-ce2c609f-1e64-4391-ae57-0a1db6d1bfb2","createdAt":1787319666416,"cwd":"/opt/app/aitools"}"#,
            #"{"type":"session/title","seq":18,"time":1787319721739,"data":{"title":"http://127.0.0.1:3080/ 网页版","source":{"kind":"fallback"}}}"#,
            #"{"type":"user/message","seq":14,"time":1787319721737,"data":{"content":[{"type":"text","text":"The approval policy changed to never"}],"source":{"kind":"plugin","plugin":"user-approval"},"role":"user"}}"#,
            #"{"type":"user/message","seq":15,"time":1787319721738,"data":{"content":[{"type":"text","text":"网页版和 desktop 版不能并存吗？"}],"source":{"kind":"user"},"role":"user"}}"#,
            #"{"type":"session/title","seq":27,"time":1787319723295,"data":{"title":"网页版和desktop版能否并存","source":{"kind":"provider"}}}"#,
            #"{"type":"turn/start","seq":10,"time":1787319721723,"data":{"turn":1}}"#,
            #"{"type":"tool/call","seq":120,"time":1787319722000,"data":{"tool":"read","callId":"call-1","input":{"file_path":"config.json"}}}"#,
            #"{"type":"tool/result","seq":121,"time":1787319722100,"data":{"callId":"call-1","result":"ok"}}"#,
            #"{"type":"assistant/message","seq":3319,"time":1787321622693,"data":{"turn":1,"step":2,"message":{"role":"assistant","content":[{"type":"reasoning","text":"Analyzing port conflict..."},{"type":"text","text":"答案是：不能并存。两个实例存在账本文件锁冲突。"}],"source":{"kind":"model","provider":"deepseek-official","model":"deepseek-v4-pro"}},"usage":{"inputTokens":1299,"outputTokens":387,"cacheReadTokens":49152}}}"#,
            #"{"type":"turn/end","seq":3321,"time":1787321622694,"data":{"turn":1,"reason":{"kind":"completed"}}}"#
        ]
        let jsonl = lines.joined(separator: "\n")

        let info = await ConversationParser.shared.parseContentForTesting(jsonl, isDsh: true)
        XCTAssertEqual(info.clientName, "dsh")
        XCTAssertEqual(info.summary, "网页版和desktop版能否并存")
        XCTAssertEqual(info.firstUserMessage, "网页版和 desktop 版不能并存吗？")
        XCTAssertEqual(info.lastUserMessage, "网页版和 desktop 版不能并存吗？")
        XCTAssertEqual(info.lastMessage, "答案是：不能并存。两个实例存在账本文件锁冲突。")
        XCTAssertEqual(info.lastMessageRole, "assistant")
        XCTAssertEqual(info.usage.inputTokens, 1299)
        XCTAssertEqual(info.usage.outputTokens, 387)
    }

    /// Verifies DSH task completed notification output formatted for DingTalk.
    func testDshTaskCompletedDingTalkNotification() async {
        let recorder = MessageRecorder()
        let coordinator = makeCoordinator(recorder: recorder)

        let session = SessionState(
            sessionId: "session-ce2c609f-1e64-4391-ae57-0a1db6d1bfb2",
            cwd: "/opt/app/aitools",
            projectName: "aitools",
            pid: 38777,
            tty: nil,
            phase: .processing,
            conversationInfo: ConversationInfo(
                summary: "网页版和desktop版能否并存",
                lastMessage: "答案是：不能并存。两个实例存在账本文件锁冲突。",
                lastMessageRole: "assistant",
                lastToolName: nil,
                firstUserMessage: "网页版和 desktop 版不能并存吗？",
                lastUserMessageDate: nil,
                lastUserMessage: "网页版和 desktop 版不能并存吗？",
                clientName: "dsh"
            )
        )

        await coordinator.processSnapshot([session])
        var waitingSession = session
        waitingSession.phase = .waitingForInput
        await coordinator.processSnapshot([waitingSession])

        XCTAssertEqual(recorder.messages.count, 1)
        let text = recorder.messages.first?.text ?? ""
        XCTAssertTrue(text.contains("### 🚀 Vibe Notch - 任务已完成"))
        XCTAssertTrue(text.contains(#"- **项目**：`aitools`"#))
        XCTAssertTrue(text.contains("- **主题**：网页版和desktop版能否并存"))
        XCTAssertTrue(text.contains("- **状态**：✅ 执行完成"))
        XCTAssertFalse(text.contains("等待输入"))
        XCTAssertTrue(text.contains("网页版和 desktop 版不能并存吗？"))
        XCTAssertTrue(text.contains("答案是：不能并存。两个实例存在账本文件锁冲突。"))
        XCTAssertTrue(text.contains("- **终端**：DSH"))
    }

    /// Verifies DSH permission request notification output.
    func testDshPermissionRequestDingTalkNotification() async {
        let recorder = MessageRecorder()
        let coordinator = makeCoordinator(recorder: recorder)

        var session = SessionState(
            sessionId: "session-ce2c609f-1e64-4391-ae57-0a1db6d1bfb2",
            cwd: "/opt/app/aitools",
            projectName: "aitools",
            pid: 38777,
            tty: nil,
            phase: .processing,
            conversationInfo: ConversationInfo(
                summary: "配置修复",
                lastMessage: nil,
                lastMessageRole: nil,
                lastToolName: nil,
                firstUserMessage: "修复配置",
                lastUserMessageDate: nil,
                clientName: "dsh"
            )
        )

        await coordinator.processSnapshot([session])
        session.phase = .waitingForApproval(PermissionContext(
            toolUseId: "call-edit-1",
            toolName: "edit",
            toolInput: ["reason": AnyCodable("escalate sandbox to danger-full-access: Install dependencies")],
            receivedAt: Date(timeIntervalSince1970: 1_700_000_000)
        ))
        await coordinator.processSnapshot([session])

        XCTAssertEqual(recorder.messages.count, 1)
        let text = recorder.messages.first?.text ?? ""
        XCTAssertTrue(text.contains("### ⚠️ Vibe Notch - 需要权限审批"))
        XCTAssertTrue(text.contains(#"- **项目**：`aitools`"#))
        XCTAssertTrue(text.contains(#"- **工具**：`edit`"#))
        XCTAssertTrue(text.contains("escalate sandbox to danger-full-access: Install dependencies"))
        XCTAssertTrue(text.contains("- **状态**：⏳ 等待权限审批"))
        XCTAssertTrue(text.contains("- **终端**：DSH"))
    }

    /// Verifies system reminder and skill instruction blocks are stripped from user prompt.
    func testDshSystemReminderStripping() async {
        let lines = [
            #"{"type":"session","version":0,"id":"session-123","createdAt":1787319666416,"cwd":"/opt/app/aitools"}"#,
            #"{"type":"user/message","seq":1,"data":{"content":[{"type":"text","text":"<system-reminder>\nAvailable skills...\n</system-reminder>\n\n## My request:\n帮我分析项目结构"}],"source":{"kind":"user"},"role":"user"}}"#
        ]
        let jsonl = lines.joined(separator: "\n")

        let info = await ConversationParser.shared.parseContentForTesting(jsonl, isDsh: true)
        XCTAssertEqual(info.lastUserMessage, "帮我分析项目结构")
        XCTAssertEqual(info.firstUserMessage, "帮我分析项目结构")
    }

    /// Verifies Claude command tags such as <command-name> are cleaned properly.
    func testClaudeCommandTagCleaning() async {
        let lines = [
            #"{"type":"user","message":{"content":"<command-name>week-llmnews-podcast</command-name>\n<command-args>--mode podcast</command-args>"},"timestamp":"2026-08-29T09:47:54.000Z"}"#,
            #"{"type":"assistant","message":{"content":[{"type":"text","text":"轮询脚本已启动。"}]},"timestamp":"2026-08-29T09:47:57.000Z"}"#
        ]
        let jsonl = lines.joined(separator: "\n")

        let info = await ConversationParser.shared.parseContentForTesting(jsonl, isCodex: false, isDsh: false)
        XCTAssertEqual(info.firstUserMessage, "week-llmnews-podcast")
        XCTAssertEqual(info.lastUserMessage, "week-llmnews-podcast")
        XCTAssertEqual(info.lastMessage, "轮询脚本已启动。")
    }

    /// Tests live file parsing from disk if ~/.dsh session exists
    func testLiveDshSessionFileParsing() async {
        let sid = "session-4b2822c6-744a-4423-867b-75444f71bde2"
        let info = await ConversationParser.shared.parse(sessionId: sid, cwd: "/opt/app/aitools")
        if info.clientName == "dsh" {
            XCTAssertEqual(info.clientName, "dsh")
            XCTAssertNotNil(info.summary)
            XCTAssertNotNil(info.lastMessage)
        }
    }

    
    /// Verifies HookInstaller creates and registers the DSH plugin if ~/.dsh exists.
    func testHookInstallerDshPlugin() {
        HookInstaller.installDshPluginIfNeeded()
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        if fm.fileExists(atPath: home + "/.dsh") {
            let pkgPath = home + "/.dsh/plugins/dsh-vibe-notch/package.json"
            let indexPath = home + "/.dsh/plugins/dsh-vibe-notch/lib/index.js"
            XCTAssertTrue(fm.fileExists(atPath: pkgPath))
            XCTAssertTrue(fm.fileExists(atPath: indexPath))

            let profilePath = home + "/.dsh/profiles/web/package.json"
            if let data = try? Data(contentsOf: URL(fileURLWithPath: profilePath)),
               let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                let deps = json["dependencies"] as? [String: Any] ?? [:]
                let dsh = json["dsh"] as? [String: Any] ?? [:]
                let profile = dsh["profile"] as? [String: Any] ?? [:]
                let bundles = profile["bundles"] as? [String] ?? []
                XCTAssertNotNil(deps["dsh-vibe-notch"])
                XCTAssertTrue(bundles.contains("dsh-vibe-notch"))
            }
        }
    }

    /// Verifies HookInstaller ensures PermissionRequest is absent from ~/.codex/hooks.json.
    func testHookInstallerRemovesPermissionRequestFromCodexHooks() {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let codexDir = home + "/.codex"
        let hooksJsonFile = URL(fileURLWithPath: codexDir + "/hooks.json")
        guard fm.fileExists(atPath: codexDir) else { return }

        HookInstaller.installCodexHooksIfNeeded()

        if let data = try? Data(contentsOf: hooksJsonFile),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let hooks = json["hooks"] as? [String: Any] {
            XCTAssertNil(hooks["PermissionRequest"], "PermissionRequest must not be installed in Codex hooks.json")
            XCTAssertNotNil(hooks["PreToolUse"])
            XCTAssertNotNil(hooks["PostToolUse"])
            XCTAssertNotNil(hooks["UserPromptSubmit"])
            XCTAssertNotNil(hooks["Stop"])
        }
    }

    /// A session's latest approval policy must override older never-policy turns.
    func testCodexApprovalPolicyControlsPermissionNotification() async {
        for (policy, expectedCount) in [(Optional("never"), 0), (Optional("on-request"), 1), (nil, 0)] {
            let recorder = MessageRecorder()
            let coordinator = makeCoordinator(recorder: recorder)
            let content: String
            if let policy = policy {
                content = """
                {"type":"turn_context","payload":{"approval_policy":"never"}}
                {"type":"turn_context","payload":{"approval_policy":"\(policy)"}}
                """
            } else {
                content = """
                {"type":"session_meta","payload":{"id":"session-1","session_id":"session-1"}}
                """
            }
            let info = await ConversationParser.shared.parseContentForTesting(content, isCodex: true)
            var session = makeSession(phase: .processing)
            session.conversationInfo = info
            await coordinator.processSnapshot([session])
            session.phase = makePermissionSession(toolUseId: "policy-test").phase
            await coordinator.processSnapshot([session])
            XCTAssertEqual(recorder.messages.count, expectedCount, "Policy: \(String(describing: policy))")
        }
    }

    /// Verifies that Codex subagent completions are suppressed and do not notify.
    func testCodexSubagentDoesNotNotify() async {
        let recorder = MessageRecorder()
        let coordinator = makeCoordinator(recorder: recorder)

        var session = makeSession(phase: .processing)
        session.conversationInfo.clientName = "codex"
        session.conversationInfo.isTurnCompleted = true
        session.conversationInfo.isSubagent = true

        await coordinator.processSnapshot([session])

        var sessionCompleted = session
        sessionCompleted.phase = .waitingForInput
        await coordinator.processSnapshot([sessionCompleted])

        XCTAssertTrue(recorder.messages.isEmpty, "Subagent turn completion must not trigger DingTalk notification")
    }

    /// Verifies ConversationParser parses subagent metadata from Codex session_meta.
    func testConversationParserDetectsCodexSubagent() async {
        let subagentJSONL = """
        {"timestamp":"2026-10-22T07:29:28.533Z","ordinal":0,"type":"session_meta","payload":{"id":"child-1","session_id":"parent-1","parent_thread_id":"parent-1","thread_source":"subagent"}}
        {"timestamp":"2026-10-22T07:29:28.536Z","ordinal":1,"type":"event_msg","payload":{"type":"task_started"}}
        {"timestamp":"2026-10-22T07:29:30.000Z","ordinal":2,"type":"response_item","payload":{"role":"user","content":[{"type":"input_text","text":"子任务Prompt"}]}}
        {"timestamp":"2026-10-22T07:30:41.000Z","ordinal":3,"type":"event_msg","payload":{"type":"task_complete"}}
        """
        let subagentInfo = await ConversationParser.shared.parseContentForTesting(subagentJSONL, isCodex: true)
        XCTAssertTrue(subagentInfo.isSubagent)
        XCTAssertTrue(subagentInfo.isTurnCompleted)

        let topLevelJSONL = """
        {"timestamp":"2026-10-22T07:29:28.533Z","ordinal":0,"type":"session_meta","payload":{"id":"top-1","session_id":"top-1","thread_source":"user"}}
        {"timestamp":"2026-10-22T07:29:28.536Z","ordinal":1,"type":"event_msg","payload":{"type":"task_started"}}
        {"timestamp":"2026-10-22T07:29:30.000Z","ordinal":2,"type":"response_item","payload":{"role":"user","content":[{"type":"input_text","text":"主任务Prompt"}]}}
        {"timestamp":"2026-10-22T07:30:41.000Z","ordinal":3,"type":"event_msg","payload":{"type":"task_complete"}}
        """
        let topLevelInfo = await ConversationParser.shared.parseContentForTesting(topLevelJSONL, isCodex: true)
        XCTAssertFalse(topLevelInfo.isSubagent)
        XCTAssertTrue(topLevelInfo.isTurnCompleted)
    }

        /// Creates a coordinator with deterministic credentials, time, and transport.
    private func makeCoordinator(
        recorder: MessageRecorder,
        isEnabled: @escaping () -> Bool = { true }
    ) -> DingTalkNotificationCoordinator {
        DingTalkNotificationCoordinator(
            credentialStore: TestCredentialStore(),
            isEnabled: isEnabled,
            now: { Date(timeIntervalSince1970: 1_700_000_000) },
            send: recorder.send
        )
    }

    /// Creates a session with deterministic identity and project metadata.
    private func makeSession(phase: SessionPhase) -> SessionState {
        SessionState(
            sessionId: "session-1",
            cwd: "/Users/private/vibe-notch",
            projectName: "vibe-notch",
            phase: phase,
            conversationInfo: ConversationInfo(
                summary: "任务测试",
                lastMessage: "测试完成",
                lastMessageRole: "assistant",
                firstUserMessage: "测试指令",
                lastUserMessage: "测试指令"
            )
        )
    }

    /// Creates a permission session containing intentionally private tool input.
    private func makePermissionSession(toolUseId: String) -> SessionState {
        makeSession(
            phase: .waitingForApproval(
                PermissionContext(
                    toolUseId: toolUseId,
                    toolName: "Bash",
                    toolInput: ["command": AnyCodable("private command")],
                    receivedAt: Date(timeIntervalSince1970: 1_700_000_000)
                )
            )
        )
    }
}

/// Records coordinator output without making network requests.
@MainActor
private final class MessageRecorder {
    private(set) var messages: [DingTalkMessage] = []

    /// Records one outgoing message.
    func send(_ message: DingTalkMessage, credentials: DingTalkCredentials) async throws {
        XCTAssertFalse(credentials.token.isEmpty)
        messages.append(message)
    }
}

/// Supplies deterministic credentials to coordinator tests.
@MainActor
private final class TestCredentialStore: DingTalkCredentialStoring {
    /// Returns a configured test token.
    func load() throws -> DingTalkCredentials {
        DingTalkCredentials(token: "token", signingSecret: "")
    }

    /// Saves are not used by coordinator tests.
    func save(_ credentials: DingTalkCredentials) throws {}

    /// Clears are not used by coordinator tests.
    func clear() throws {}
}
