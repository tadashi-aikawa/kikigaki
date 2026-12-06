import Foundation
import Testing
@testable import KikigakiCore

@Suite struct AIAlertTests {
    private let now = Date(timeIntervalSince1970: 1000)
    private let tokyo = TimeZone(identifier: "Asia/Tokyo")!
    private func request(_ conversation: AIConversation, meeting: UUID? = nil, slot: Int? = nil) throws -> AIRequest {
        var history = try AIStreamHistory(meetingID: meeting ?? conversation.meetingID)
        let root = URL(fileURLWithPath: "/tmp/alert-tests")
        let snapshot = try history.prepare(lines: ["[15:30:00] タダシ: 16時前に見積もりの件を思い出させて"], outputDirectory: root)
        let participant = AIParticipantContext(streamID: history.streamID, requestID: UUID(), sessionGeneration: 1,
            participantName: "迅雷", cliPath: "/tmp/helper",
            sessionPath: root.appendingPathComponent(".kikigaki-context/\(snapshot.meetingID)/"
                + AIEnvelope.sessionPath(slot: slot, generation: 1)).path,
            requestToken: "token", question: "続き", capturedAt: now, audioCutoffSeconds: 1,
            profile: slot.map { "宛先\($0)" }, profileSlot: slot)
        return try AIRequest(envelope: AIEnvelope(snapshot: snapshot, participant: participant), number: conversation.questions.count + 1)
    }
    private func sent() throws -> (AIConversation, AIRequest) {
        var state = AIConversation(meetingID: UUID())
        let value = try request(state)
        try state.append(value)
        try state.update(value.id) { try $0.beginSending(at: now) }
        return (state, value)
    }

    @Test func 本文の前後の空白を除き改行を保ち空と上限超と制御文字を拒否する() throws {
        let (_, value) = try sent()
        let event = try AIAlertEvent(request: value, body: "\n  16時までに見積もり\n佐藤さんへ返す \n", recordedAt: now)
        #expect(event.body == "16時までに見積もり\n佐藤さんへ返す")
        #expect(event.oneLine == "16時までに見積もり 佐藤さんへ返す")
        #expect(event.eventID == value.id.uuidString + "/alert" && event.filename == value.id.uuidString + ".alert.json")
        #expect(throws: (any Error).self) { try AIAlertEvent(request: value, body: " \n ", recordedAt: now) }
        #expect(throws: AIError.tooLarge) {
            try AIAlertEvent(request: value, body: String(repeating: "あ", count: 171), recordedAt: now)
        }
        _ = try AIAlertEvent(request: value, body: String(repeating: "あ", count: 170), recordedAt: now)
        #expect(throws: (any Error).self) { try AIAlertEvent(request: value, body: "鳴らす\u{07}", recordedAt: now) }
    }

    @Test func 受信箱の形を検証し別会議とファイル名違いを拒否する() throws {
        let (state, value) = try sent()
        let event = try AIAlertEvent(request: value, body: "見積もりの件", recordedAt: now)
        let data = try AIJSON.encode(event)
        let keys = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any]).keys
        #expect(Set(keys) == ["schema_version", "event_id", "kind", "meeting_id", "request_id", "session_generation",
                               "snapshot_id", "recorded_at", "body"])
        #expect(try AIInbox.decodeAlert(data, filename: event.filename, for: value) == event)
        #expect(throws: AIError.mismatch) { try AIInbox.decodeAlert(data, filename: "wrong.json", for: value) }
        let foreign = try request(state, meeting: UUID())
        #expect(throws: AIError.mismatch) { try event.validate(for: foreign) }
    }

    @Test func 取り込みは1件で再受信は何もせず違う本文は競合にする() throws {
        var (state, value) = try sent()
        let event = try AIAlertEvent(request: value, body: "見積もりの件", recordedAt: now)
        #expect(try state.receive(event, at: now))
        #expect(!(try state.receive(AIAlertEvent(request: value, body: "見積もりの件", recordedAt: now.addingTimeInterval(5)), at: now)))
        #expect(throws: AIError.conflict) {
            try state.receive(AIAlertEvent(request: value, body: "別の件", recordedAt: now), at: now)
        }
        #expect(state.unacknowledgedAlerts.map(\.event) == [event])
    }

    @Test func 送信前の依頼には取り込まない() throws {
        var state = AIConversation(meetingID: UUID())
        let value = try request(state)
        try state.append(value)
        #expect(throws: AIError.invalidTransition) {
            try state.receive(AIAlertEvent(request: value, body: "見積もりの件", recordedAt: now), at: now)
        }
    }

    @Test func 確認は最初の時刻を保ち復元とMarkdownと注記へ残す() throws {
        var (state, value) = try sent()
        try state.receive(AIAlertEvent(request: value, body: "16時までに\n見積もりの件", recordedAt: now), at: now)
        #expect(AIMarkdown.section(state, timeZone: tokyo).contains("- アラート: 16時までに 見積もりの件\n- アラートの確認: 未確認"))
        #expect(try #require(state.questions[0].alert).note(timeZone: tokyo) == "アラート「16時までに 見積もりの件」未確認")
        let acknowledged = Date(timeIntervalSince1970: 1060)
        #expect(try state.acknowledgeAlert(value.id, at: acknowledged))
        #expect(!(try state.acknowledgeAlert(value.id, at: acknowledged.addingTimeInterval(30))))
        #expect(state.unacknowledgedAlerts.isEmpty)
        let restored = try AIJSON.decode(AIConversation.self, from: AIJSON.encode(state))
        #expect(restored == state)
        let markdown = AIMarkdown.section(restored, timeZone: tokyo)
        #expect(markdown.contains("- アラートの確認: 1970-01-01 09:17:40 +0900"))
        #expect(try #require(restored.questions[0].alert).note(timeZone: tokyo) == "アラート「16時までに 見積もりの件」確認 09:17:40")
    }

    @Test func アラートの無い依頼の確認は拒否する() throws {
        var (state, value) = try sent()
        #expect(throws: AIError.invalidTransition) { try state.acknowledgeAlert(value.id, at: now) }
    }

    @Test func 旧保存物はアラート無しで読める() throws {
        let (state, _) = try sent()
        var object = try #require(JSONSerialization.jsonObject(with: AIJSON.encode(state)) as? [String: Any])
        var questions = try #require(object["questions"] as? [[String: Any]])
        for index in questions.indices { questions[index].removeValue(forKey: "alert") }
        object["questions"] = questions
        let restored = try AIJSON.decode(AIConversation.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(restored.questions.allSatisfy { $0.alert == nil })
    }

    @Test func 返事の行はアラートを注記に混ぜず付随物として持つ() throws {
        var (state, value) = try sent()
        try state.update(value.id) { try $0.submitted() }
        try state.receive(AIAlertEvent(request: value, body: "16時までに\n見積もりの件", recordedAt: now), at: now)
        try state.receive(AIReceiveEvent(request: value, kind: .answered, recordedAt: now, body: "了解です。"),
                          at: now.addingTimeInterval(5))
        let items = AITimeline.items(conversation: state, utterances: [], timeline: .init(startedAt: now))
        let reply = try #require(items.first { !$0.isSend })
        #expect(reply.alert?.event.body == "16時までに\n見積もりの件")
        #expect(!reply.notes.contains { $0.contains("アラート") })
        #expect(try #require(reply.alert).status(timeZone: tokyo) == "未確認")
        #expect(items.first { $0.isSend }?.alert == nil)
        try state.acknowledgeAlert(value.id, at: Date(timeIntervalSince1970: 1060))
        #expect(try #require(state.questions[0].alert).status(timeZone: tokyo) == "確認 09:17:40")
    }

    @Test func 返事の行が無い依頼のアラートは送信の行の注記に出す() throws {
        var (state, value) = try sent()
        // 送信を始めたまま受領が届いていない依頼は送達不明で、返事の行を作らない。
        try state.receive(AIAlertEvent(request: value, body: "見積もりの件", recordedAt: now), at: now)
        #expect(state.questions[0].state == .deliveryUnknown)
        let items = AITimeline.items(conversation: state, utterances: [], timeline: .init(startedAt: now))
        #expect(items.count == 1)
        let send = try #require(items.first)
        #expect(send.notes.contains("アラート「見積もりの件」未確認") && send.alert == nil)
    }

    @Test func 送信の行の注記は40文字で切る() throws {
        var (state, value) = try sent()
        let long = String(repeating: "見", count: 45)
        try state.receive(AIAlertEvent(request: value, body: long, recordedAt: now), at: now)
        #expect(try #require(state.questions[0].alert).note() == "アラート「\(String(repeating: "見", count: 40))…」未確認")
    }

    // MARK: - パネルの並び

    private func item(_ seconds: TimeInterval, _ name: String = "迅雷") -> AIAlertQueue.Item {
        .init(meetingID: UUID(), requestID: UUID(), participantName: name, body: "アラート\(Int(seconds))",
              receivedAt: Date(timeIntervalSince1970: seconds))
    }

    @Test func 未確認を全件新しい順に出し確認したものだけを外す() {
        var queue = AIAlertQueue()
        #expect(queue.display == .hidden)
        let (a, b, c) = (item(10), item(20), item(15))
        queue.add(a); queue.add(b); queue.add(c)
        #expect(queue.items == [a, c, b])
        #expect(queue.display == .panel([b, c, a]))
        let again = queue.add(a)
        #expect(!again)
        // 真ん中の1件だけを確認しても、ほかは並びを保って残る。
        let acknowledged = queue.acknowledge(c.requestID)
        #expect(acknowledged == c)
        #expect(queue.display == .panel([b, a]))
        let unknown = queue.acknowledge(UUID())
        #expect(unknown == nil && queue.display == .panel([b, a]))
        _ = queue.acknowledge(b.requestID); _ = queue.acknowledge(a.requestID)
        #expect(queue.display == .hidden)
    }

    @Test func 同じ時刻に届いたものは後に積んだほうを上に出す() {
        var queue = AIAlertQueue()
        let (a, b) = (item(10), item(10))
        queue.add(a); queue.add(b)
        #expect(queue.display == .panel([b, a]))
    }

    @Test func アバターは送信元の枠から引き枠を省いた単一プロファイルは既定の枠で引く() throws {
        let home = URL(fileURLWithPath: "/Users/test")
        let profiles = [ResolvedAIConfig(config: AIConfig(name: "一", avatar: "~/one.png"), home: home, slot: 1),
                        ResolvedAIConfig(config: AIConfig(name: "二", avatar: "https://example.com/two.webp"), home: home, slot: 2)]
        let state = AIConversation(meetingID: UUID())
        func avatar(slot: Int?, profiles: [ResolvedAIConfig], defaultSlot: Int = 1) throws -> String? {
            let value = try request(state, slot: slot)
            let record = AIAlertRecord(event: try AIAlertEvent(request: value, body: "見積もり", recordedAt: now), receivedAt: now)
            return AIAlertQueue.Item(meetingID: state.meetingID, record: record, request: value,
                                     profiles: profiles, defaultSlot: defaultSlot).avatar
        }
        #expect(try avatar(slot: nil, profiles: Array(profiles.prefix(1))) == "/Users/test/one.png")
        #expect(try avatar(slot: 2, profiles: profiles) == "https://example.com/two.webp")
        // 記録に無い枠は、ほかの枠の画像へ戻さない。
        #expect(try avatar(slot: 3, profiles: profiles) == nil)
    }

    @Test func あとでで畳み新しいアラートとクリックでパネルへ戻す() {
        var queue = AIAlertQueue()
        queue.collapse()
        #expect(queue.display == .hidden)
        let (a, b) = (item(10), item(20))
        queue.add(a)
        queue.collapse()
        #expect(queue.display == .badge(count: 1))
        // 畳んでいる間の「確認した」は出しているものが無いので何もしない。
        let none = queue.acknowledge(a.requestID)
        #expect(none == nil && queue.display == .badge(count: 1))
        queue.add(b)
        #expect(queue.display == .panel([b, a]))
        queue.collapse()
        #expect(queue.display == .badge(count: 2))
        queue.expand()
        #expect(queue.display == .panel([b, a]))
    }

    @Test func 音は書かなければ鳴らし明示のfalseで止める() {
        #expect(AIReplyNotice.alertEnabled(nil))
        #expect(AIReplyNotice.alertEnabled(true))
        #expect(!AIReplyNotice.alertEnabled(false))
    }
}
