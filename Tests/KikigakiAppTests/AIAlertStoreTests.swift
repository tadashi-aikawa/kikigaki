import Foundation
import Testing
import KikigakiCore
import KikigakiAIIO
@testable import Kikigaki

extension AppKitTests {
@Suite @MainActor struct AIAlertStoreTests {
    @Test func 停止後に届いたアラートを渡し確認した時刻をMarkdownへ残す() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let registry = try testDirectory(); defer { try? FileManager.default.removeItem(at: registry) }
        let fake = FakeHerdr(), config = ResolvedAIConfig(config: AIConfig(), home: root)
        let store = AIRecordStore(directory: registry, makeHerdr: { AIHerdr(run: { try await fake.run($0, $1) }) })
        let record = try store.begin(meetingID: UUID(), markdownURL: root.appendingPathComponent("meeting.md"), config: config)
        let request = try record.controller.prepare(lines: ["[15:30:00] タダシ: 16時前に思い出させて"], question: "質問", voiceQuestion: "",
            capturedAt: Date(), cutoff: 1, tail: nil, config: config, helper: root.appendingPathComponent("helper"))
        try await record.controller.connect(config: config, label: "test", executable: URL(fileURLWithPath: "/tmp/fake"), arguments: [])
        try await record.controller.send(request, config: config)
        var archive = MeetingArchive(original: .init(startedAt: Date(), duration: 1,
            utterances: [Utterance(speaker: 0, start: 0, end: 1, text: "本文")], names: SpeakerNames()),
            markdownURL: record.manifest.markdownURL)
        #expect(store.save(&archive, for: record.manifest.meetingID).succeeded)

        var received: [(UUID, AIAlertRecord, AIRequest)] = []
        store.onNewAlert = { received.append(($0, $1, $2)) }
        let event = try AIAlertEvent(request: request, body: "見積もりの件を佐藤さんへ返す", recordedAt: Date())
        let base = [".kikigaki-context", record.manifest.meetingID.uuidString, "ai"]
        try AIFileStore(root: root).write(AIJSON.encode(event), to: base + ["inbox", event.filename], replacing: false)
        record.controller.scan()
        record.controller.scan()
        #expect(received.count == 1)
        // 保存した時刻はミリ秒へ丸まるので、時刻を除いた中身で比べる。
        #expect(received.first?.0 == record.manifest.meetingID && received.first?.1.event.sameContent(as: event) == true
            && received.first?.2.id == request.id)
        var markdown = try String(contentsOf: record.manifest.markdownURL, encoding: .utf8)
        #expect(markdown.contains("- アラート: 見積もりの件を佐藤さんへ返す\n- アラートの確認: 未確認"))

        // 別のアラートの確認を保存できなければ警告を出し、ほかの確認の成功では消さない。
        let warning = "アラートの確認を保存できません"
        let unsaved = UUID()
        #expect(!store.acknowledgeAlert(meetingID: record.manifest.meetingID, requestID: unsaved))
        #expect(store.warnings.contains(warning))
        #expect(store.acknowledgeAlert(meetingID: record.manifest.meetingID, requestID: request.id))
        #expect(record.controller.conversation.unacknowledgedAlerts.isEmpty)
        #expect(store.warnings.contains(warning))
        // 保存できていない確認が無くなったら消す。
        #expect(store.acknowledgeAlert(meetingID: UUID(), requestID: unsaved))
        #expect(!store.warnings.contains(warning))
        markdown = try String(contentsOf: record.manifest.markdownURL, encoding: .utf8)
        #expect(markdown.contains("- アラートの確認: ") && !markdown.contains("- アラートの確認: 未確認"))
        let saved = try AIJSON.decode(AIConversation.self, from: AIFileStore(root: root).read(base + ["state.json"]))
        #expect(saved.questions.first?.alert?.acknowledgedAt != nil)
    }

    @Test func 返事と同じ走査で拾ったアラートは返事より先に取り込む() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let registry = try testDirectory(); defer { try? FileManager.default.removeItem(at: registry) }
        let fake = FakeHerdr(), config = ResolvedAIConfig(config: AIConfig(), home: root)
        let store = AIRecordStore(directory: registry, makeHerdr: { AIHerdr(run: { try await fake.run($0, $1) }) })
        let record = try store.begin(meetingID: UUID(), markdownURL: root.appendingPathComponent("meeting.md"), config: config)
        let request = try record.controller.prepare(lines: ["[15:30:00] タダシ: 質問"], question: "質問", voiceQuestion: "",
            capturedAt: Date(), cutoff: 1, tail: nil, config: config, helper: root.appendingPathComponent("helper"))
        try await record.controller.connect(config: config, label: "test", executable: URL(fileURLWithPath: "/tmp/fake"), arguments: [])
        try await record.controller.send(request, config: config)
        var archive = MeetingArchive(original: .init(startedAt: Date(), duration: 1,
            utterances: [Utterance(speaker: 0, start: 0, end: 1, text: "本文")], names: SpeakerNames()),
            markdownURL: record.manifest.markdownURL)
        #expect(store.save(&archive, for: record.manifest.meetingID).succeeded)
        let base = [".kikigaki-context", record.manifest.meetingID.uuidString, "ai"]
        let alert = try AIAlertEvent(request: request, body: "見積もりの件", recordedAt: Date())
        try AIFileStore(root: root).write(AIJSON.encode(alert), to: base + ["inbox", alert.filename], replacing: false)
        let result = try AIReceiveEvent(request: request, kind: .answered, recordedAt: Date(), body: "返事")
        try AIFileStore(root: root).write(AIJSON.encode(result), to: base + ["inbox", result.filename], replacing: false)
        // 返事を取り込んだ時点で、アラートがもう記録に入っていること。
        store.onNewAlert = { _, _, _ in }
        let original = record.controller.onResult
        defer { record.controller.onResult = original }
        var alertAtResult: [Bool] = []
        record.controller.onResult = { [weak controller = record.controller] notice in
            original?(notice)
            alertAtResult.append(controller?.conversation.questions.first?.alert != nil)
        }
        record.controller.scan()
        #expect(alertAtResult == [true])
        let markdown = try String(contentsOf: record.manifest.markdownURL, encoding: .utf8)
        #expect(markdown.contains("- アラート: 見積もりの件"))
    }

    @Test func 壊れたアラートは取り込まず受信箱の警告にする() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let registry = try testDirectory(); defer { try? FileManager.default.removeItem(at: registry) }
        let fake = FakeHerdr(), config = ResolvedAIConfig(config: AIConfig(), home: root)
        let store = AIRecordStore(directory: registry, makeHerdr: { AIHerdr(run: { try await fake.run($0, $1) }) })
        let record = try store.begin(meetingID: UUID(), markdownURL: root.appendingPathComponent("meeting.md"), config: config)
        let request = try record.controller.prepare(lines: ["[15:30:00] タダシ: 質問"], question: "質問", voiceQuestion: "",
            capturedAt: Date(), cutoff: 1, tail: nil, config: config, helper: root.appendingPathComponent("helper"))
        try await record.controller.connect(config: config, label: "test", executable: URL(fileURLWithPath: "/tmp/fake"), arguments: [])
        try await record.controller.send(request, config: config)
        var received = 0
        store.onNewAlert = { _, _, _ in received += 1 }
        let base = [".kikigaki-context", record.manifest.meetingID.uuidString, "ai"]
        try AIFileStore(root: root).write(Data("{}".utf8), to: base + ["inbox", AIAlertEvent.filename(requestID: request.id)], replacing: false)
        record.controller.scan()
        #expect(received == 0 && record.controller.conversation.questions[0].alert == nil)
        #expect(record.controller.invalidInboxFiles.contains(AIAlertEvent.filename(requestID: request.id)))
    }
}
}
