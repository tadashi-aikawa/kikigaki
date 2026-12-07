import Foundation
import Testing
@testable import Kikigaki
import KikigakiCore
import KikigakiAIIO

extension AppKitTests {
@Suite @MainActor struct AIConversationControllerTests {
    @MainActor private final class CancelOnObserve {
        var action: (() throws -> Void)?
        func run() throws { try action?() }
    }
    @Test(arguments: [1, 2]) func 生存確認の応答待ち中の取消を送信前に検出する(cancelAt: Int) async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeHerdr(), hook = CancelOnObserve(), config = ResolvedAIConfig(config: AIConfig(), home: root)
        let adapter = AIHerdr(run: { args, timeout in
            if args.prefix(2) == ["agent", "get"] { try await hook.run() }
            return try await fake.run(args, timeout)
        })
        let controller = try testAIController(meetingID: UUID(), outputDirectory: root, herdr: adapter)
        let request = try prepare(controller, config)
        try await controller.connect(config: config, label: "test", executable: URL(fileURLWithPath: "/tmp/fake"), arguments: [])
        var observations = 0
        hook.action = { observations += 1; if observations == cancelAt { try controller.cancel(request.id) } }
        await #expect(throws: AIError.invalidTransition) { try await controller.send(request, config: config) }
        #expect(controller.conversation.questions[0].state == .cancelled)
        #expect(await fake.commands.filter { $0.prefix(2) == ["agent", "prompt"] }.isEmpty)
    }
    private func prepare(_ controller: AIConversationController, _ config: ResolvedAIConfig, lines: [String] = ["[12:00:00] A: 会話"]) throws -> AIRequest {
        try controller.prepare(lines: lines, question: "質問", voiceQuestion: "", capturedAt: Date(), cutoff: 1,
            tail: nil, config: config, helper: URL(fileURLWithPath: "/tmp/helper"))
    }
    @Test(arguments: [false, true]) func 開発用の次問は失敗や取消で送信不可でも旧問を再送せず進む(cancelled: Bool) async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeHerdr(), config = ResolvedAIConfig(config: AIConfig(), home: root)
        let controller = try testAIController(meetingID: UUID(), outputDirectory: root, herdr: AIHerdr(run: { try await fake.run($0, $1) }))
        let first = try prepare(controller, config)
        if cancelled {
            try await controller.connect(config: config, label: "test", executable: URL(fileURLWithPath: "/tmp/fake"), arguments: [])
            try await controller.send(first, config: config)
            await fake.setStatuses(["working"]); try await controller.refreshConnection()
            try controller.cancel(first.id)
        } else {
            await fake.rejectNextStart()
            await #expect(throws: AIHerdrError.server("invalid_agent_name")) {
                try await controller.connect(config: config, label: "test", executable: URL(fileURLWithPath: "/tmp/fake"), arguments: [])
            }
            try controller.fail(first.id, reason: "入力前に停止しました")
        }
        #expect(!controller.canSend)
        try ReplayDebugOptions.recoverForNextQuestion(controller, preparing: true)
        #expect(controller.generation == 1)
        try ReplayDebugOptions.recoverForNextQuestion(controller, preparing: false)
        #expect(controller.generation == 2 && controller.canSend)
        let second = try prepare(controller, config)
        await fake.setStatuses(["idle"])
        try await controller.connect(config: config, label: "test", executable: URL(fileURLWithPath: "/tmp/fake"), arguments: [])
        try await controller.send(second, config: config)
        #expect(controller.conversation.questions[0].state == (cancelled ? .cancelled : .failed))
        #expect(controller.conversation.questions[1].state == .submitted)
        let starts = await fake.commands.filter { $0.prefix(2) == ["agent", "start"] }
        #expect(starts.last?[2].hasSuffix("-g2") == true)
        #expect(starts.allSatisfy { $0[2].utf8.count <= 32 })
        #expect(await fake.commands.filter { $0.prefix(2) == ["agent", "prompt"] }.count == (cancelled ? 2 : 1))
    }
    @Test func 編集と返答は自己申告を正としフックを補助にし結果後の申告は無視する() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeHerdr(); await fake.setProvider("claude"); await fake.setSession("main")
        let config = ResolvedAIConfig(config: AIConfig(cli: .claude), home: root)
        let controller = try testAIController(meetingID: UUID(), outputDirectory: root, herdr: AIHerdr(run: { try await fake.run($0, $1) }))
        let request = try prepare(controller, config)
        try await controller.connect(config: config, label: "test", executable: URL(fileURLWithPath: "/tmp/fake"), arguments: [])
        try await controller.send(request, config: config)
        let base = [".kikigaki-context", controller.meetingID.uuidString, "ai"]
        let files = AIFileStore(root: root)
        let session = try AIJSON.decode(AISessionRecord.self, from: files.read(base + ["sessions", "1.json"]))
        let sent = try #require(controller.conversation.questions[0].sendAttemptedAt)
        func hook(_ tool: String, _ file: String, at date: Date) throws -> AIHookObservation {
            let payload = Data("{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"main\",\"tool_name\":\"\(tool)\",\"tool_input\":{\"file_path\":\"\(file)\"}}".utf8)
            let observation = try AIHookObservation(payload: payload, session: session, now: date)
            try files.write(AIJSON.encode(observation), to: base + ["inbox", observation.filename], replacing: false)
            return observation
        }
        controller.scan()
        #expect(controller.progressReports.isEmpty)
        // 送信より前の観測は今回の依頼の編集ではない。
        _ = try hook("Edit", "/tmp/before.md", at: sent.addingTimeInterval(-1))
        controller.scan()
        #expect(controller.progressReports.isEmpty)
        // 編集系以外のツールはステージを進めない。
        #expect(throws: (any Error).self) {
            try AIHookObservation(payload: Data("{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"main\",\"tool_name\":\"Bash\"}".utf8),
                                  session: session, now: sent)
        }
        let observation = try hook("Write", "/tmp/after.md", at: sent.addingTimeInterval(1))
        #expect(observation.observesEditing && !observation.runningBackgroundTasks)
        controller.scan()
        #expect(controller.progressReports[request.id] == .editing())
        // 編集の観測でStopフックの背景処理判定を塗り替えない。
        #expect(controller.isReturnUnconfirmed(controller.conversation.questions[0], now: sent.addingTimeInterval(10)))
        // 自己申告は総数を添えて補助を上書きする。
        let report = try AIProgressEvent(request: request, phase: .editing, recordedAt: sent.addingTimeInterval(2), total: 5)
        try files.write(AIJSON.encode(report), to: base + ["inbox", report.filename], replacing: false)
        controller.scan()
        #expect(controller.progressReports[request.id] == .editing(total: 5) && controller.progressReports.count == 1)
        // 返答の申告は別ファイルなので、編集の申告と総数を消さずに重なる。
        let replying = try AIProgressEvent(request: request, phase: .replying, recordedAt: sent.addingTimeInterval(2.5))
        try files.write(AIJSON.encode(replying), to: base + ["inbox", replying.filename], replacing: false)
        controller.scan()
        #expect(controller.progressReports[request.id]
                == AIProgressReport(isEditing: true, editingTotal: 5, isReplying: true))
        // 結果より前の申告は、返答が届いた後も編集・返答を通った証拠として残す。
        let first = try AIReceiveEvent(request: request, kind: .answered, recordedAt: sent.addingTimeInterval(3), body: "回答")
        try files.write(AIJSON.encode(first), to: base + ["inbox", first.filename], replacing: false)
        controller.scan()
        #expect(controller.conversation.questions[0].state == .answered)
        #expect(controller.progressReports[request.id]?.editingTotal == 5)
        #expect(controller.progressReports[request.id]?.isReplying == true)
        let second = try prepare(controller, config)
        try await controller.send(second, config: config)
        let answered = try AIReceiveEvent(request: second, kind: .answered, recordedAt: sent.addingTimeInterval(3), body: "回答")
        try files.write(AIJSON.encode(answered), to: base + ["inbox", answered.filename], replacing: false)
        // 結果より後の申告は、編集・返答のどちらも無視する。
        let late = try AIProgressEvent(request: second, phase: .editing, recordedAt: sent.addingTimeInterval(30), total: 3)
        try files.write(AIJSON.encode(late), to: base + ["inbox", late.filename], replacing: false)
        let lateReply = try AIProgressEvent(request: second, phase: .replying, recordedAt: sent.addingTimeInterval(31))
        try files.write(AIJSON.encode(lateReply), to: base + ["inbox", lateReply.filename], replacing: false)
        controller.scan()
        #expect(controller.conversation.questions[1].state == .answered)
        #expect(controller.progressReports[second.id] == nil && controller.progressReports.count == 1)
        #expect(controller.progressReports[request.id]?.editingTotal == 5)
        #expect(controller.warning == nil && controller.invalidInboxFiles.isEmpty)
    }
    @Test func 取り込み済みの依頼のファイルは走査で読み直さず未取り込みの返事は取り込む() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeHerdr(); await fake.setProvider("claude"); await fake.setSession("main")
        let config = ResolvedAIConfig(config: AIConfig(cli: .claude), home: root)
        let controller = try testAIController(meetingID: UUID(), outputDirectory: root, herdr: AIHerdr(run: { try await fake.run($0, $1) }))
        let request = try prepare(controller, config)
        try await controller.connect(config: config, label: "test", executable: URL(fileURLWithPath: "/tmp/fake"), arguments: [])
        try await controller.send(request, config: config)
        let base = [".kikigaki-context", controller.meetingID.uuidString, "ai"]
        let files = AIFileStore(root: root)
        let session = try AIJSON.decode(AISessionRecord.self, from: files.read(base + ["sessions", "1.json"]))
        let sent = try #require(controller.conversation.questions[0].sendAttemptedAt)
        let payload = Data("{\"hook_event_name\":\"PreToolUse\",\"session_id\":\"main\",\"tool_name\":\"Write\",\"tool_input\":{\"file_path\":\"/tmp/a.md\"}}".utf8)
        let hook = try AIHookObservation(payload: payload, session: session, now: sent.addingTimeInterval(1))
        let report = try AIProgressEvent(request: request, phase: .editing, recordedAt: sent.addingTimeInterval(2), total: 5)
        let accept = try AIReceiveEvent(request: request, kind: .accept, recordedAt: sent.addingTimeInterval(1))
        let answered = try AIReceiveEvent(request: request, kind: .answered, recordedAt: sent.addingTimeInterval(3), body: "回答")
        try files.write(AIJSON.encode(hook), to: base + ["inbox", hook.filename], replacing: false)
        for (name, event) in [(report.filename, try AIJSON.encode(report)), (accept.filename, try AIJSON.encode(accept)),
                              (answered.filename, try AIJSON.encode(answered))] {
            try files.write(event, to: base + ["inbox", name], replacing: false)
        }
        controller.scan()
        #expect(controller.conversation.questions[0].state == .answered)
        #expect(controller.progressReports[request.id] == .editing(total: 5))
        // 取り込み済みのファイルが壊れても、読み直さないので警告も記録の変化も起きない
        let received = controller.conversation
        for name in [hook.filename, report.filename, accept.filename, answered.filename] {
            try files.write(Data("broken".utf8), to: base + ["inbox", name])
        }
        controller.scan()
        #expect(controller.invalidInboxFiles.isEmpty && controller.warning == nil)
        #expect(controller.conversation == received)
        #expect(controller.progressReports[request.id] == .editing(total: 5))
        // 返事の後に保存されたアラートも、返事を取り込んだ後の走査で拾う
        let alert = try AIAlertEvent(request: request, body: "見積もりの件", recordedAt: sent.addingTimeInterval(4))
        try files.write(AIJSON.encode(alert), to: base + ["inbox", AIAlertEvent.filename(requestID: request.id)], replacing: false)
        controller.scan()
        #expect(controller.conversation.questions[0].alert != nil)
        // まだ取り込んでいない返事は従来どおり取り込む
        let second = try prepare(controller, config)
        try await controller.send(second, config: config)
        let reply = try AIReceiveEvent(request: second, kind: .answered, recordedAt: sent.addingTimeInterval(5), body: "次の回答")
        try files.write(AIJSON.encode(reply), to: base + ["inbox", reply.filename], replacing: false)
        controller.scan()
        #expect(controller.conversation.questions[1].result?.body == "次の回答")
        #expect(controller.invalidInboxFiles.isEmpty && controller.warning == nil)
    }
    @Test func Claude背景処理の観測中は返送未確認を出さず別sessionを混ぜない() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeHerdr(); await fake.setProvider("claude"); await fake.setSession("main")
        let config = ResolvedAIConfig(config: AIConfig(cli: .claude), home: root)
        let controller = try testAIController(meetingID: UUID(), outputDirectory: root, herdr: AIHerdr(run: { try await fake.run($0, $1) }))
        let request = try prepare(controller, config)
        try await controller.connect(config: config, label: "test", executable: URL(fileURLWithPath: "/tmp/fake"), arguments: [])
        try await controller.send(request, config: config)
        let base = [".kikigaki-context", controller.meetingID.uuidString, "ai"]
        let files = AIFileStore(root: root)
        let session = try AIJSON.decode(AISessionRecord.self, from: files.read(base + ["sessions", "1.json"]))
        let now = Date()
        #expect(controller.isReturnUnconfirmed(controller.conversation.questions[0], now: now.addingTimeInterval(10)))
        for (id, running, offset) in [("main", true, 0.0), ("other", false, 1.0), ("main", false, 2.0)] {
            let payload = Data("{\"hook_event_name\":\"Stop\",\"session_id\":\"\(id)\",\"prompt_id\":\"p\",\"background_tasks\":[{\"status\":\"\(running ? "running" : "completed")\"}]}".utf8)
            let observation = try AIHookObservation(payload: payload, session: session, now: now.addingTimeInterval(offset))
            try files.write(AIJSON.encode(observation), to: base + ["inbox", observation.filename], replacing: false)
            controller.scan()
            #expect(controller.isReturnUnconfirmed(controller.conversation.questions[0], now: now.addingTimeInterval(10)) == (offset == 2))
        }
    }
    @Test func 起動直後の未検知は切断とせず入力可能になるまで待つ() async throws {
        // 実測: command指定の pane run 直後は agent get が agent_not_found を返し、初回の質問だけ失敗していた
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeHerdr(), config = ResolvedAIConfig(config: AIConfig(command: "/tmp/codex"), home: root)
        await fake.setStatuses(["missing", "missing", "unknown", "idle"])
        let controller = try testAIController(meetingID: UUID(), outputDirectory: root, herdr: AIHerdr(run: { try await fake.run($0, $1) }))
        let request = try prepare(controller, config)
        // 締切が60秒なのは、全体実行だと主スレッドの順番待ちで13秒ほど進まず、短い締切では待ちが実時刻で尽きるため
        // (実測: 単独0.4秒に対し全体実行は13.4秒で締切2秒を超過)。ここは時間ではなく状態遷移を見るテストなので数字に意味はない。
        // 待ちの締切をテストから差し込む別対応は見送った。
        // 全体実行でこのテストが締切切れになったら、締切をテストから差し込める形へ変える。
        try await controller.connect(config: config, label: "会議", executable: URL(fileURLWithPath: "/tmp/codex"), arguments: [], readinessTimeout: 60)
        #expect(controller.connectionStatus == .idle)
        #expect(await fake.commands.filter { $0.prefix(2) == ["pane", "run"] }.count == 1)
        try await controller.send(request, config: config)
        #expect(controller.conversation.questions[0].state == .submitted)
        // 起動後の通常の監視では未検知は切断のまま
        await fake.setStatuses(["missing"])
        await #expect(throws: AIHerdrError.missing) { try await controller.refreshConnection() }
        #expect(controller.connectionStatus == .disconnected)
    }
    @Test func 接続情報を排他保存し状態を見て起動を待つ() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeHerdr(), meeting = UUID(), config = ResolvedAIConfig(config: AIConfig(), home: root)
        await fake.setStatuses(["unknown", "working", "idle"])
        let controller = try testAIController(meetingID: meeting, outputDirectory: root, herdr: AIHerdr(run: { try await fake.run($0, $1) }))
        let request = try prepare(controller, config)
        #expect(!FileManager.default.fileExists(atPath: request.envelope.participant.sessionPath))
        // 締切を60秒にする理由は上のテストと同じ。CIの全体実行では主スレッドの順番待ちで締切2秒を超えた。
        try await controller.connect(config: config, label: "会議", executable: URL(fileURLWithPath: "/tmp/codex"), arguments: [], readinessTimeout: 60)
        let bytes = try AIFileStore(root: root).read([".kikigaki-context", meeting.uuidString, "ai", "sessions", "1.json"])
        let session = try AIJSON.decode(AISessionRecord.self, from: bytes)
        #expect(session.schemaVersion == 1 && session.provider == .codex && session.connection?.paneID == "p")
        #expect(!session.token.isEmpty)
        #expect(controller.connectionStatus == .idle)
        #expect(await fake.commands.filter { $0.prefix(2) == ["agent", "get"] }.count == 3)
        try await controller.send(request, config: config)
        #expect(controller.conversation.questions[0].state == .submitted)
    }
    @Test func Claudeがidleのままsessionを報告せずに待ちが切れたら連携の確認を促す() async throws {
        // 実測(herdr 0.9.5): Claude連携が無いと agent_status は idle、agent_session は無い
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeHerdr(), config = ResolvedAIConfig(config: AIConfig(cli: .claude), home: root)
        await fake.setProvider("claude")
        await fake.setStatuses(["idle"])
        let controller = try testAIController(meetingID: UUID(), outputDirectory: root, herdr: AIHerdr(run: { try await fake.run($0, $1) }))
        _ = try prepare(controller, config)
        await #expect(throws: AIHerdrError.claudeIntegrationMissing) {
            try await controller.connect(config: config, label: "会議", executable: URL(fileURLWithPath: "/tmp/claude"), arguments: [], readinessTimeout: 0.05)
        }
        #expect(controller.warning == "Claudeの準備を確認できません。herdrのClaude連携を確認してください")
        #expect(MeetingSession.aiSendFailureMessages(AIHerdrError.claudeIntegrationMissing) == (
            "入力前に停止しました。herdrのClaude連携を確認してください", "送信を完了できません。herdrのClaude連携を確認してください"))
        // 連携を入れてsessionが報告されれば、同じ接続のまま送れる
        await fake.setSession("s1")
        try await controller.connect(config: config, label: "会議", executable: URL(fileURLWithPath: "/tmp/claude"), arguments: [])
        #expect(controller.connectionStatus == .idle)
        #expect(await fake.commands.filter { $0.prefix(2) == ["workspace", "create"] }.count == 1)
    }
    @Test(arguments: ["blocked", "unknown"]) func Claudeの信頼確認や未確定の状態では連携の確認を促さない(status: String) async throws {
        // 信頼確認のダイアログ中は blocked で、agent_session は無い(実測: herdr 0.9.5)。従来の文言のまま止める
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeHerdr(), config = ResolvedAIConfig(config: AIConfig(cli: .claude), home: root)
        await fake.setProvider("claude")
        await fake.setStatuses([status])
        let controller = try testAIController(meetingID: UUID(), outputDirectory: root, herdr: AIHerdr(run: { try await fake.run($0, $1) }))
        _ = try prepare(controller, config)
        do {
            try await controller.connect(config: config, label: "会議", executable: URL(fileURLWithPath: "/tmp/claude"), arguments: [], readinessTimeout: 0.05)
            Issue.record("準備できていないのに接続できた")
        } catch {
            #expect(error as? AIHerdrError != .claudeIntegrationMissing)
            #expect(MeetingSession.aiSendFailureMessages(error) == (
                "入力前に停止しました。接続先と設定を確認してください", "送信を完了できません。herdrのペインと設定を確認してください"))
        }
        #expect(controller.warning?.contains("Claude連携") != true)
    }
    @Test func 期限後の再確認は同じ接続を使い再起動しない() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let fake = FakeHerdr(), config = ResolvedAIConfig(config: AIConfig(), home: root)
        await fake.setStatuses(["unknown"])
        let controller = try testAIController(meetingID: UUID(), outputDirectory: root, herdr: AIHerdr(run: { try await fake.run($0, $1) }))
        _ = try prepare(controller, config)
        await #expect(throws: AIProcessError.timeout) {
            try await controller.connect(config: config, label: "会議", executable: URL(fileURLWithPath: "/tmp/codex"), arguments: [], readinessTimeout: 0.02)
        }
        #expect(controller.connection != nil)
        await fake.setStatuses(["idle"])
        try await controller.connect(config: config, label: "会議", executable: URL(fileURLWithPath: "/tmp/codex"), arguments: [])
        #expect(await fake.commands.filter { $0.prefix(2) == ["workspace", "create"] }.count == 1)
        #expect(await fake.commands.filter { $0.prefix(2) == ["agent", "start"] }.count == 1)
    }
    @Test func 返事の知らせは自動送信の回答だけ人が待たない返事として渡す() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let meeting = UUID(), store = AIFileStore(root: root), fake = FakeHerdr()
        let base = [".kikigaki-context", meeting.uuidString, "ai"]
        let controller = try testAIController(meetingID: meeting, outputDirectory: root, herdr: AIHerdr(run: { try await fake.run($0, $1) }))
        let config = ResolvedAIConfig(config: AIConfig(), home: root)
        var notices: [AIReplyNotice] = []
        controller.onResult = { notices.append($0) }
        func deliver(_ request: AIRequest, _ kind: AIReceiveEvent.Kind, _ body: String?, reason: String? = nil) throws {
            let event = try AIReceiveEvent(request: request, kind: kind, recordedAt: Date(), body: body, reason: reason)
            try store.write(AIJSON.encode(event), to: base + ["inbox", event.filename], replacing: false)
            controller.scan()
        }
        let manual = try prepare(controller, config)
        try await controller.connect(config: config, label: "test", executable: URL(fileURLWithPath: "/tmp/fake"), arguments: [])
        try await controller.send(manual, config: config)
        try deliver(manual, .accept, nil)
        try deliver(manual, .failed, "**書き込み**を拒まれました", reason: "work_failed")
        let scheduled = try controller.prepare(lines: ["[12:00:00] A: 会話", "[12:00:01] A: 続き"], question: "更新", voiceQuestion: "",
            capturedAt: Date(), cutoff: 2, tail: nil, config: config, helper: URL(fileURLWithPath: "/tmp/helper"), trigger: .scheduled)
        try await controller.send(scheduled, config: config)
        try deliver(scheduled, .answered, "## 更新\n- 決定事項を追加")
        #expect(notices == [
            AIReplyNotice(slot: 1, kind: .failed, awaited: true, body: "**書き込み**を拒まれました"),
            AIReplyNotice(slot: 1, kind: .answered, awaited: false, body: "## 更新\n- 決定事項を追加"),
        ])
        #expect(notices.map { $0.enabled(nil) } == [true, false])
        #expect(notices.map(\.text) == ["失敗: 書き込みを拒まれました", "更新 決定事項を追加"])
    }
    @Test func 送信試行を先に保存し遅延回答と二重回収を扱う() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let meeting = UUID(), store = AIFileStore(root: root), fake = FakeHerdr()
        let base = [".kikigaki-context", meeting.uuidString, "ai"]
        await fake.failPrompt {
            let state = try AIJSON.decode(AIConversation.self, from: store.read(base + ["state.json"]))
            #expect(state.questions[0].state == .deliveryUnknown)
        }
        let herdr = AIHerdr(run: { try await fake.run($0, $1) })
        let controller = try testAIController(meetingID: meeting, outputDirectory: root, herdr: herdr)
        let config = ResolvedAIConfig(config: AIConfig(), home: root)
        let request = try prepare(controller, config)
        try await controller.connect(config: config, label: "検証", executable: URL(fileURLWithPath: "/tmp/codex"), arguments: [])
        await #expect(throws: AIProcessError.timeout) { try await controller.send(request, config: config) }
        #expect(controller.conversation.questions[0].state == .deliveryUnknown)
        var results = 0
        controller.onResult = { _ in results += 1 }
        let event = try AIReceiveEvent(request: request, kind: .answered, recordedAt: Date(), body: "遅延回答")
        try store.write(AIJSON.encode(event), to: base + ["inbox", event.filename], replacing: false)
        controller.scan(); controller.scan()
        #expect(results == 1)
        #expect(controller.warning == nil)
        #expect(controller.conversation.questions[0].result?.body == "遅延回答")
        let next = try prepare(controller, config, lines: ["[12:00:00] A: 会話", "[12:00:01] A: 続き"])
        #expect(next.envelope.kind == .update)
        #expect(next.envelope.readStartLine == 2)
        try controller.cancel(next.id)
        let state = try AIJSON.decode(AIConversation.self, from: store.read(base + ["state.json"]))
        let recovered = try testAIController(meetingID: meeting, outputDirectory: root, herdr: herdr, recovered: state)
        recovered.scan()
        #expect(recovered.conversation == state)
        #expect(!recovered.canSend && recovered.connection == nil)
        #expect(throws: AIHerdrError.notReady) { try prepare(recovered, config) }
    }
    @Test func 回答は質問順でなく保存時刻順に取り込む() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let meeting = UUID(), fake = FakeHerdr(), config = ResolvedAIConfig(config: AIConfig(), home: root)
        let controller = try testAIController(meetingID: meeting, outputDirectory: root, herdr: AIHerdr(run: { try await fake.run($0, $1) }))
        let first = try prepare(controller, config)
        try await controller.connect(config: config, label: "会議", executable: URL(fileURLWithPath: "/tmp/codex"), arguments: [])
        try await controller.send(first, config: config)
        try controller.cancel(first.id)
        let second = try prepare(controller, config)
        try await controller.send(second, config: config)
        let store = AIFileStore(root: root), base = [".kikigaki-context", meeting.uuidString, "ai", "inbox"]
        for (request, time) in [(first, 20.0), (second, 10.0)] {
            let event = try AIReceiveEvent(request: request, kind: .answered, recordedAt: Date(timeIntervalSince1970: time), body: "回答")
            try store.write(AIJSON.encode(event), to: base + [event.filename], replacing: false)
        }
        controller.scan()
        #expect(controller.conversation.questions[1].resultOrder! < controller.conversation.questions[0].resultOrder!)
        try controller.newGeneration()
        let third = try prepare(controller, config)
        #expect(third.envelope.participant.sessionGeneration == 2)
        #expect(third.envelope.participant.streamID != first.envelope.participant.streamID)
        #expect(third.envelope.kind == .full)
    }
    @Test func 既存の世代ファイルを上書きせず接続を公開しない() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let meeting = UUID(), fake = FakeHerdr(), config = ResolvedAIConfig(config: AIConfig(), home: root)
        let controller = try testAIController(meetingID: meeting, outputDirectory: root, herdr: AIHerdr(run: { try await fake.run($0, $1) }))
        _ = try prepare(controller, config)
        let store = AIFileStore(root: root), path = [".kikigaki-context", meeting.uuidString, "ai", "sessions", "1.json"]
        try store.write(Data("既存".utf8), to: path, replacing: false)
        await #expect(throws: AIError.conflict) {
            try await controller.connect(config: config, label: "会議", executable: URL(fileURLWithPath: "/tmp/codex"), arguments: [])
        }
        #expect(controller.connection == nil)
        #expect(try store.read(path) == Data("既存".utf8))
        #expect(await fake.commands.filter { $0.prefix(2) == ["agent", "start"] }.isEmpty)
    }
}
}
