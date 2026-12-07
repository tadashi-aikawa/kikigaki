import Foundation
import Testing
import KikigakiCore
import KikigakiAIIO
@testable import Kikigaki

extension AppKitTests {
@Suite @MainActor struct AIRecordStoreTests {
    private struct LegacyArchive: Encodable {
        let original: MeetingMarkdown.Meeting
        let markdownURL: URL
        let processed: [Utterance]
        let candidateCount = 1
        let ownsRawFile = true
        let omissionDisabledAfterFailure = false
    }

    @Test func 音量だけの保存失敗をポーリングで繰り返さず明示再試行できる() throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let registry = try testDirectory(); defer { try? FileManager.default.removeItem(at: registry) }
        let store = AIRecordStore(directory: registry, makeHerdr: { AIHerdr(run: { _, _ in throw AIHerdrError.notReady }) })
        let id = UUID(), markdown = root.appendingPathComponent("meeting.md")
        let record = try store.begin(meetingID: id, markdownURL: markdown, config: .init(config: AIConfig(), home: root))
        var meter = AudioLevelMeter(); meter.append(Array(repeating: 0.1, count: 1600))
        var archive = MeetingArchive(original: .init(startedAt: Date(), duration: 0.1, utterances: [], names: SpeakerNames(), audioLevels: meter.track()), markdownURL: markdown)
        let levels = MeetingFiles.levelsURL(for: markdown)
        try Data("別のファイル".utf8).write(to: levels)
        let saved = store.save(&archive, for: id)
        #expect(saved.succeeded && !saved.levelsSucceeded && record.saveWarning != nil)
        try "再保存が走らない目印".write(to: markdown, atomically: true, encoding: .utf8)
        record.controller.onChange?()
        #expect(try String(contentsOf: markdown, encoding: .utf8) == "再保存が走らない目印")
        #expect(record.saveWarning != nil)
        try FileManager.default.removeItem(at: levels)
        store.retrySaves()
        #expect(record.saveResult?.levelsSucceeded == true && record.saveWarning == nil)
        #expect(try String(contentsOf: markdown, encoding: .utf8).contains("# KIKIGAKI"))
    }
    @Test func archive保存失敗ではMarkdownを変えず回復後に再保存する() throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let registry = try testDirectory(); defer { try? FileManager.default.removeItem(at: registry) }
        let config = ResolvedAIConfig(config: AIConfig(), home: root)
        let store = AIRecordStore(directory: registry, makeHerdr: { AIHerdr(run: { _, _ in throw AIHerdrError.notReady }) })
        let id = UUID(), markdown = root.appendingPathComponent("meeting.md")
        try "既存本文".write(to: markdown, atomically: true, encoding: .utf8)
        let record = try store.begin(meetingID: id, markdownURL: markdown, config: config)
        let base = [".kikigaki-context", id.uuidString, "ai"]
        let archivePath = (base + ["archive.json"]).reduce(root) { $0.appendingPathComponent($1) }
        try FileManager.default.createSymbolicLink(at: archivePath, withDestinationURL: root.appendingPathComponent("absent"))
        var archive = MeetingArchive(original: .init(startedAt: Date(), duration: 1, utterances: [], names: SpeakerNames()), markdownURL: markdown)
        #expect(!store.save(&archive, for: id).succeeded)
        #expect(try String(contentsOf: markdown, encoding: .utf8) == "既存本文")
        #expect(record.needsRecovery)
        try FileManager.default.removeItem(at: archivePath)
        store.retrySaves()
        #expect(record.saveResult?.succeeded == true)
        #expect(record.saveWarning == nil)
        #expect(try String(contentsOf: markdown, encoding: .utf8).contains("# KIKIGAKI"))
    }
    @Test func 新会議中の旧会議への回答を元のMarkdownへ保存する() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let registry = try testDirectory(); defer { try? FileManager.default.removeItem(at: registry) }
        let fake = FakeHerdr(), config = ResolvedAIConfig(config: AIConfig(), home: root)
        let store = AIRecordStore(directory: registry, makeHerdr: { AIHerdr(run: { try await fake.run($0, $1) }) })
        let first = try store.begin(meetingID: UUID(), markdownURL: root.appendingPathComponent("first.md"), config: config)
        let request = try first.controller.prepare(lines: ["[12:00:00] 田中: 質問"], question: "質問", voiceQuestion: "",
            capturedAt: Date(), cutoff: 1, tail: nil, config: config, helper: root.appendingPathComponent("helper"))
        try await first.controller.connect(config: config, label: "test", executable: URL(fileURLWithPath: "/tmp/fake"), arguments: [])
        try await first.controller.send(request, config: config)
        let utterances = [Utterance(speaker: 0, start: 0, end: 1, text: "本文")]
        var archive = MeetingArchive(original: .init(startedAt: Date(), duration: 1, utterances: utterances, names: SpeakerNames()),
            markdownURL: first.manifest.markdownURL)
        #expect(store.save(&archive, for: first.manifest.meetingID).succeeded)
        let second = try store.begin(meetingID: UUID(), markdownURL: root.appendingPathComponent("second.md"), config: config)
        let result = try AIReceiveEvent(request: request, kind: .answered, recordedAt: Date(), body: "旧会議への回答")
        let base = [".kikigaki-context", first.manifest.meetingID.uuidString, "ai"]
        try AIFileStore(root: root).write(AIJSON.encode(result), to: base + ["inbox", result.filename], replacing: false)
        first.controller.scan()
        #expect(second.controller.conversation.questions.isEmpty)
        let markdown = try String(contentsOf: first.manifest.markdownURL, encoding: .utf8)
        #expect(markdown.contains("旧会議への回答"))
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("first.raw.md").path))
        archive.original.names.set("変更後", for: 0)
        #expect(store.save(&archive, for: first.manifest.meetingID).succeeded)
        #expect(try String(contentsOf: first.manifest.markdownURL, encoding: .utf8).contains("変更後"))
        #expect(try String(contentsOf: first.manifest.markdownURL, encoding: .utf8).contains("旧会議への回答"))
        let entries = try AIJSON.decode([AIRegistration].self, from: AIFileStore(root: registry).read(["ai-roots.json"]))
        #expect(!entries.contains { $0.meetingID == first.manifest.meetingID })
    }
    @Test(arguments: [false, true])
    func 再起動時は旧省略形式を含む未完了会議を回収して起動しない(_ legacy: Bool) async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let registry = try testDirectory(); defer { try? FileManager.default.removeItem(at: registry) }
        let fake = FakeHerdr(), config = ResolvedAIConfig(config: AIConfig(), home: root)
        var initial: AIRecordStore? = AIRecordStore(directory: registry, makeHerdr: { AIHerdr(run: { try await fake.run($0, $1) }) })
        let id = UUID(), markdown = root.appendingPathComponent("stopped.md")
        var record: AIRecordStore.Record? = try initial!.begin(meetingID: id, markdownURL: markdown, config: config)
        let request = try record!.controller.prepare(lines: ["[12:00:00] A: 会話"], question: "質問", voiceQuestion: "",
            capturedAt: Date(), cutoff: 1, tail: nil, config: config, helper: root.appendingPathComponent("helper"))
        try await record!.controller.connect(config: config, label: "test", executable: URL(fileURLWithPath: "/tmp/fake"), arguments: [])
        try await record!.controller.send(request, config: config)
        let original = MeetingMarkdown.Meeting(startedAt: Date(), duration: 1,
            utterances: [.init(speaker: 0, start: 0, end: 1, text: "うんうん本文")], names: SpeakerNames())
        var archive = MeetingArchive(original: original, markdownURL: markdown)
        #expect(initial!.save(&archive, for: id).succeeded)
        let raw = root.appendingPathComponent("stopped.raw.md")
        if legacy {
            let saved = LegacyArchive(original: original, markdownURL: markdown,
                processed: [.init(speaker: 0, start: 0.5, end: 1, text: "本文")])
            try AIFileStore(root: root).write(AIJSON.encode(saved), to: [".kikigaki-context", id.uuidString, "ai", "archive.json"])
            try "旧原文ファイル".write(to: raw, atomically: true, encoding: .utf8)
        }
        record = nil; initial = nil
        let result = try AIReceiveEvent(request: request, kind: .answered, recordedAt: Date(), body: "終了中に保存した回答")
        try AIFileStore(root: root).write(AIJSON.encode(result), to: [".kikigaki-context", id.uuidString, "ai", "inbox", result.filename], replacing: false)
        var starts = 0, sounds = 0
        let restored = AIRecordStore(directory: registry, makeHerdr: { starts += 1; throw AIHerdrError.notReady })
        restored.onNewResult = { _, _ in sounds += 1 }
        restored.recover()
        #expect(starts == 0 && sounds == 0)
        #expect(restored.records[id]?.controller.connection == nil)
        #expect(restored.records[id]?.controller.canSend == false)
        #expect(restored.records[id]?.saveWarning == nil)
        #expect(restored.records[id]?.archive?.original.utterances == original.utterances)
        #expect(try String(contentsOf: markdown, encoding: .utf8).contains("終了中に保存した回答"))
        #expect(try String(contentsOf: markdown, encoding: .utf8).contains("うんうん本文"))
        if legacy { #expect(try String(contentsOf: raw, encoding: .utf8) == "旧原文ファイル") }
        else { #expect(!FileManager.default.fileExists(atPath: raw.path)) }
        #expect(try AIJSON.decode([AIRegistration].self, from: AIFileStore(root: registry).read(["ai-roots.json"])).isEmpty)
    }
    @Test func 回収した会議は返事待ちが片付くか上限を過ぎたら終え取消と未回答の確認質問は待たない() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let registry = try testDirectory(); defer { try? FileManager.default.removeItem(at: registry) }
        let fake = FakeHerdr(), config = ResolvedAIConfig(config: AIConfig(), home: root)
        var initial: AIRecordStore? = AIRecordStore(directory: registry, makeHerdr: { AIHerdr(run: { try await fake.run($0, $1) }) })
        /// 依頼を1件送り、会議データを保存した会議を作る
        func meeting(_ name: String) async throws -> (UUID, AIRequest) {
            let id = UUID(), markdown = root.appendingPathComponent("\(name).md")
            let record = try initial!.begin(meetingID: id, markdownURL: markdown, config: config)
            let request = try record.controller.prepare(lines: ["[12:00:00] A: 会話"], question: "質問", voiceQuestion: "",
                capturedAt: Date(), cutoff: 1, tail: nil, config: config, helper: root.appendingPathComponent("helper"))
            try await record.controller.connect(config: config, label: name, executable: URL(fileURLWithPath: "/tmp/fake"), arguments: [])
            try await record.controller.send(request, config: config)
            var archive = MeetingArchive(original: .init(startedAt: Date(), duration: 1,
                utterances: [.init(speaker: 0, start: 0, end: 1, text: "本文")], names: SpeakerNames()), markdownURL: markdown)
            #expect(initial!.save(&archive, for: id).succeeded)
            return (id, request)
        }
        let (waiting, _) = try await meeting("waiting")
        let (cancelled, cancelledRequest) = try await meeting("cancelled")
        try initial!.records[cancelled]!.controller.cancel(cancelledRequest.id)
        let (clarifying, clarifyingRequest) = try await meeting("clarifying")
        let question = try AIReceiveEvent(request: clarifyingRequest, kind: .needsInput, recordedAt: Date(), body: "どちらですか",
                                          reason: "clarification")
        try AIFileStore(root: root).write(AIJSON.encode(question),
            to: [".kikigaki-context", clarifying.uuidString, "ai", "inbox", question.filename], replacing: false)
        initial!.records[clarifying]!.controller.scan()
        func registered() throws -> Set<UUID> {
            Set(try AIJSON.decode([AIRegistration].self, from: AIFileStore(root: registry).read(["ai-roots.json"])).map(\.meetingID))
        }
        // 取り消した依頼と未回答の確認質問では、会議を回収の対象に残さない
        #expect(try registered() == [waiting])
        initial = nil
        let restored = AIRecordStore(directory: registry, makeHerdr: { throw AIHerdrError.notReady })
        restored.recoveryTimeout = 0.5; restored.recoveryPollInterval = 0.05
        restored.recover()
        #expect(restored.records[waiting]?.controller.isMonitoring == true)
        try await Task.sleep(for: .milliseconds(150))
        #expect(restored.records[waiting]?.ended == false && restored.records[waiting]?.controller.isMonitoring == true)
        // 上限を過ぎたら、返事待ちが残っていても終える
        try await Task.sleep(for: .milliseconds(600))
        #expect(restored.records[waiting]?.ended == true && restored.records[waiting]?.controller.isMonitoring == false)
        #expect(try registered().isEmpty)
    }
    @Test func 回収した会議は返事が届いたら上限を待たずに終える() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let registry = try testDirectory(); defer { try? FileManager.default.removeItem(at: registry) }
        let fake = FakeHerdr(), config = ResolvedAIConfig(config: AIConfig(), home: root)
        var initial: AIRecordStore? = AIRecordStore(directory: registry, makeHerdr: { AIHerdr(run: { try await fake.run($0, $1) }) })
        let id = UUID(), markdown = root.appendingPathComponent("waiting.md")
        let record = try initial!.begin(meetingID: id, markdownURL: markdown, config: config)
        let request = try record.controller.prepare(lines: ["[12:00:00] A: 会話"], question: "質問", voiceQuestion: "",
            capturedAt: Date(), cutoff: 1, tail: nil, config: config, helper: root.appendingPathComponent("helper"))
        try await record.controller.connect(config: config, label: "test", executable: URL(fileURLWithPath: "/tmp/fake"), arguments: [])
        try await record.controller.send(request, config: config)
        var archive = MeetingArchive(original: .init(startedAt: Date(), duration: 1,
            utterances: [.init(speaker: 0, start: 0, end: 1, text: "本文")], names: SpeakerNames()), markdownURL: markdown)
        #expect(initial!.save(&archive, for: id).succeeded)
        initial = nil
        let restored = AIRecordStore(directory: registry, makeHerdr: { throw AIHerdrError.notReady })
        restored.recoveryTimeout = 60; restored.recoveryPollInterval = 0.05
        restored.recover()
        #expect(restored.records[id]?.controller.isMonitoring == true)
        let result = try AIReceiveEvent(request: request, kind: .answered, recordedAt: Date(), body: "再起動の後の回答")
        try AIFileStore(root: root).write(AIJSON.encode(result), to: [".kikigaki-context", id.uuidString, "ai", "inbox", result.filename],
                                          replacing: false)
        restored.records[id]!.controller.scan()
        try await Task.sleep(for: .milliseconds(200))
        #expect(restored.records[id]?.ended == true && restored.records[id]?.controller.isMonitoring == false)
        #expect(try String(contentsOf: markdown, encoding: .utf8).contains("再起動の後の回答"))
    }
    @Test func 会議を終える直前に届いた返事を取り込み保存できなければ登録に残して再試行で取り込む() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let registry = try testDirectory(); defer { try? FileManager.default.removeItem(at: registry) }
        let fake = FakeHerdr(), config = ResolvedAIConfig(config: AIConfig(), home: root)
        let store = AIRecordStore(directory: registry, makeHerdr: { AIHerdr(run: { try await fake.run($0, $1) }) })
        func registered() throws -> Set<UUID> {
            Set(try AIJSON.decode([AIRegistration].self, from: AIFileStore(root: registry).read(["ai-roots.json"])).map(\.meetingID))
        }
        /// 依頼を1件送って会議データを保存し、走査せずに返事を受信箱へ書く
        func meeting(_ name: String) async throws -> (UUID, URL) {
            let id = UUID(), markdown = root.appendingPathComponent("\(name).md")
            let record = try store.begin(meetingID: id, markdownURL: markdown, config: config)
            let request = try record.controller.prepare(lines: ["[12:00:00] A: 会話"], question: "質問", voiceQuestion: "",
                capturedAt: Date(), cutoff: 1, tail: nil, config: config, helper: root.appendingPathComponent("helper"))
            try await record.controller.connect(config: config, label: name, executable: URL(fileURLWithPath: "/tmp/fake"), arguments: [])
            try await record.controller.send(request, config: config)
            var archive = MeetingArchive(original: .init(startedAt: Date(), duration: 1,
                utterances: [.init(speaker: 0, start: 0, end: 1, text: "本文")], names: SpeakerNames()), markdownURL: markdown)
            #expect(store.save(&archive, for: id).succeeded)
            let result = try AIReceiveEvent(request: request, kind: .answered, recordedAt: Date(), body: "\(name)の回答")
            try AIFileStore(root: root).write(AIJSON.encode(result),
                to: [".kikigaki-context", id.uuidString, "ai", "inbox", result.filename], replacing: false)
            return (id, markdown)
        }
        // 最後の走査の後に届いた返事は、終える直前の走査で取り込む
        let (late, lateMarkdown) = try await meeting("late")
        store.end(meetingID: late)
        #expect(store.records[late]?.controller.conversation.questions.last?.result?.body == "lateの回答")
        #expect(try String(contentsOf: lateMarkdown, encoding: .utf8).contains("lateの回答"))
        #expect(try !registered().contains(late))
        // 取り込みを保存できなければ、返事待ちが残ったまま終えても登録に残す
        let (unsaved, unsavedMarkdown) = try await meeting("unsaved")
        // 会話の状態の保存先をディレクトリへすり替え、受信箱は読めて取り込みの保存だけが失敗する状態を作る
        let state = root.appendingPathComponent(".kikigaki-context/\(unsaved.uuidString)/ai/state.json")
        let saved = try Data(contentsOf: state)
        try FileManager.default.removeItem(at: state)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false)
        try Data("塞ぐ".utf8).write(to: state.appendingPathComponent("block"))
        store.end(meetingID: unsaved)
        let record = try #require(store.records[unsaved])
        #expect(record.ended && record.controller.hasUnsavedIngestion)
        #expect(record.controller.conversation.questions.last?.isAwaitingResult == true)
        #expect(try registered().contains(unsaved))
        // 受信箱を一覧できない走査では、保存の失敗を忘れない
        let inbox = state.deletingLastPathComponent().appendingPathComponent("inbox")
        let moved = state.deletingLastPathComponent().appendingPathComponent("inbox-moved")
        try FileManager.default.moveItem(at: inbox, to: moved)
        record.controller.scan()
        #expect(record.controller.hasUnsavedIngestion)
        try FileManager.default.moveItem(at: moved, to: inbox)
        // 一覧できても返事のファイルだけを読めない走査でも、保存の失敗を忘れない
        let requestID = try #require(record.controller.conversation.questions.last?.request.id)
        let resultFile = inbox.appendingPathComponent(requestID.uuidString + ".result.json")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: resultFile.path)
        record.controller.scan()
        #expect(record.controller.hasUnsavedIngestion)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: resultFile.path)
        // 保存先が直ったら、「保存を再試行」で取り込んで登録から外す
        try FileManager.default.removeItem(at: state)
        try saved.write(to: state)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: state.path)
        store.retrySaves()
        #expect(record.controller.conversation.questions.last?.result?.body == "unsavedの回答")
        #expect(try String(contentsOf: unsavedMarkdown, encoding: .utf8).contains("unsavedの回答"))
        #expect(try !registered().contains(unsaved))
    }
    @Test func 壊れた登録簿を上書きせず新規送信を拒否する() throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let bytes = Data("broken".utf8), files = AIFileStore(root: root)
        try files.write(bytes, to: ["ai-roots.json"])
        let store = AIRecordStore(directory: root); store.recover()
        #expect(!store.warnings.isEmpty)
        #expect(throws: AIError.invalid("registry unavailable")) {
            try store.begin(meetingID: UUID(), markdownURL: root.appendingPathComponent("new.md"), config: .init(config: AIConfig(), home: root))
        }
        #expect(try files.read(["ai-roots.json"]) == bytes)
    }
    @Test func manifest欠損だけは登録を保持して警告を出さない() throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), files = AIFileStore(root: root)
        let entries = [AIRegistration(meetingID: id, outputDirectory: root)]
        try files.write(AIJSON.encode(entries), to: ["ai-roots.json"])
        let store = AIRecordStore(directory: root); store.recover()
        #expect(store.warnings.isEmpty && store.records.isEmpty)
        #expect(try AIJSON.decode([AIRegistration].self, from: files.read(["ai-roots.json"])) == entries)
        try files.write(Data("broken".utf8), to: [".kikigaki-context", id.uuidString, "ai", "manifest.json"])
        let corrupted = AIRecordStore(directory: root); corrupted.recover()
        #expect(!corrupted.warnings.isEmpty)
    }
}
}
