import Foundation
import Testing
@testable import KikigakiCore

@Suite struct ReplacementSuggestionTests {
    private let lines = ["[10:05:12] 話者A: ハッシュアップで持てば", "[10:05:20] 話者B: 時期リリースで"]
    private let evidence = "[10:05:12] ハッシュアップで持てば\nキーで引く話なのでハッシュマップの聞き違い"

    private func request(question: String = "質問", replacements: ReplacementSuggestionContext? = .init(),
                         identification: SpeakerIdentification? = nil) throws -> AIRequest {
        let meeting = UUID(), root = URL(fileURLWithPath: "/tmp/replacement-core")
        var history = try AIStreamHistory(meetingID: meeting)
        let snapshot = try history.prepare(lines: lines, outputDirectory: root)
        let p = AIParticipantContext(streamID: snapshot.streamID, requestID: UUID(), sessionGeneration: 1,
            participantName: "迅雷", cliPath: "/tmp/helper", sessionPath: root.appendingPathComponent(
                ".kikigaki-context/\(meeting)/ai/sessions/1.json").path, requestToken: "token",
            question: question, capturedAt: Date(timeIntervalSince1970: 100), audioCutoffSeconds: 1,
            speakerIdentification: identification, replacementSuggestion: replacements)
        return try AIRequest(envelope: AIEnvelope(snapshot: snapshot, participant: p), number: 1,
                             voiceQuestion: "声の問い", snapshot: snapshot, voiceUtteranceStart: 0)
    }

    private func event(_ r: AIRequest, _ index: Int = 1, misheard: String = "ハッシュアップ", correct: String = "ハッシュマップ") throws -> AIReplacementEvent {
        try AIReplacementEvent(request: r, index: index, misheard: misheard, correct: correct, evidence: evidence,
                               recordedAt: Date(timeIntervalSince1970: 200))
    }

    @Test(arguments: ["", "質問"])
    func envelopeに前提と内蔵節を載せ元の問いを残す(_ question: String) throws {
        let r = try request(question: question, replacements: .init(rejected: [.init(misheard: "金型", correct: "KANAGATA")]))
        let json = try #require(JSONSerialization.jsonObject(with: AIJSON.encode(r.envelope)) as? [String: Any])
        let p = try #require(json["participant"] as? [String: Any])
        let fixed = try #require(p["replacement_suggestion"] as? [String: Any])
        #expect((fixed["rejected"] as? [[String: String]]) == [["misheard": "金型", "correct": "KANAGATA"]])
        #expect(r.envelope.participant.question.hasSuffix(ReplacementSuggestionPrompt.builtIn))
        #expect(r.envelope.participant.userQuestion == question)
        #expect(r.displayQuestion == (question.isEmpty ? "声の問い" : question))
        #expect(try AIJSON.decode(AIRequest.self, from: AIJSON.encode(r)) == r)
        let old = try request(replacements: nil)
        #expect(!String(decoding: try AIJSON.encode(old.envelope), as: UTF8.self).contains("replacement_suggestion"))
        #expect(!old.envelope.participant.question.contains(ReplacementSuggestionPrompt.builtIn))
    }

    @Test func 話者名の割当と並べるときは割当の後に置く() throws {
        let r = try request(identification: .init(unresolved: ["A"], candidates: ["タダシ"]))
        let question = r.envelope.participant.question
        #expect(question == "質問\n\n" + SpeakerIdentificationPrompt.builtIn + "\n\n" + ReplacementSuggestionPrompt.builtIn)
        let overhead = AIBuiltInPrompts.overhead(identification: .init(unresolved: ["A"], candidates: []), replacements: .init())
        #expect(overhead == question.utf8.count - "質問".utf8.count)
        #expect(AIBuiltInPrompts.overhead(identification: nil, replacements: nil) == 0)
    }

    @Test(arguments: ["null", "string", "blank", "duplicate"])
    func envelopeの不正な前提は拒否する(_ kind: String) throws {
        var p = try #require(JSONSerialization.jsonObject(with: AIJSON.encode(try request().envelope.participant)) as? [String: Any])
        switch kind {
        case "null": p["replacement_suggestion"] = NSNull()
        case "string": p["replacement_suggestion"] = "金型"
        case "blank": p["replacement_suggestion"] = ["rejected": [["misheard": " ", "correct": "語"]]]
        default: p["replacement_suggestion"] = ["rejected": [["misheard": "金型", "correct": "A"], ["misheard": "金型", "correct": "B"]]]
        }
        #expect(throws: (any Error).self) { try AIJSON.decode(AIParticipantContext.self, from: JSONSerialization.data(withJSONObject: p)) }
    }

    @Test func 内蔵文面を仕様書と機械照合する() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let doc = try String(contentsOf: repo.appendingPathComponent("docs/ai-participant.md"), encoding: .utf8)
        let start = try #require(doc.range(of: "````text\n## 置換辞書の提案\n"))
        let end = try #require(doc.range(of: "\n````", range: start.upperBound..<doc.endIndex))
        #expect("## 置換辞書の提案\n" + String(doc[start.upperBound..<end.lowerBound]) == ReplacementSuggestionPrompt.builtIn)
    }

    @Test func イベントの固定情報と番号とファイル名を検証する() throws {
        let r = try request()
        let e = try event(r, 3)
        #expect(e.eventID == "\(r.id)/replacement/3" && e.filename == "\(r.id).replacement.3.json")
        #expect(try AIInbox.decodeReplacement(AIJSON.encode(e), filename: e.filename, for: r) == e)
        #expect(throws: AIError.mismatch) { try AIInbox.decodeReplacement(AIJSON.encode(e), filename: "\(r.id).replacement.1.json", for: r) }
        #expect(throws: AIError.mismatch) { try e.validate(for: request()) }
        #expect(throws: AIError.mismatch) { try event(request(replacements: nil)) }
        for index in [0, AIReplacementEvent.maxPerRequest + 1] { #expect(throws: AIError.mismatch) { try event(r, index) } }
        #expect(throws: (any Error).self) {
            try AIReplacementEvent(request: r, index: 1, misheard: "a", correct: "b", evidence: " ", recordedAt: Date())
        }
    }

    @Test func 取り込みは本文と引用の実在と辞書と既存の提案を確かめる() throws {
        let r = try request()
        let dictionary = try ReplacementDictionary(entries: [.init(word: "次期リリース", variants: ["時期リリース"])])
        let originals = ["ハッシュアップで持てば", "時期リリースで"]
        try ReplacementSuggestions.check(event(r), dictionary: dictionary, existing: [], originals: originals, lines: lines)
        // 辞書に登録済み
        #expect(throws: (any Error).self) {
            try ReplacementSuggestions.check(event(r, misheard: "時期リリース", correct: "次期リリース"), dictionary: dictionary,
                                             existing: [], originals: originals, lines: lines)
        }
        // 同じ会議で提案済み(決定を問わない)
        var rejected = AIReplacementSuggestion(event: try event(r, 2), participant: "迅雷")
        try rejected.decide(.rejected, at: Date())
        #expect(throws: (any Error).self) {
            try ReplacementSuggestions.check(event(r), dictionary: dictionary, existing: [rejected], originals: originals, lines: lines)
        }
        // 置き換える前の本文に無い
        #expect(throws: (any Error).self) {
            try ReplacementSuggestions.check(event(r, misheard: "会話に無い"), dictionary: dictionary, existing: [],
                                             originals: originals, lines: lines)
        }
        // 引用の時刻が会話の行に無い
        let missing = try AIReplacementEvent(request: r, index: 1, misheard: "ハッシュアップ", correct: "ハッシュマップ",
                                             evidence: "[10:09:99] 無い行", recordedAt: Date())
        #expect(throws: (any Error).self) {
            try ReplacementSuggestions.check(missing, dictionary: dictionary, existing: [], originals: originals, lines: lines)
        }
    }

    @Test func 提案中の組だけを辞書へ重ね辞書を優先する() throws {
        let r = try request()
        let dictionary = try ReplacementDictionary(entries: [.init(word: "ハッシュマップ", variants: ["ハッシュ真ップ"])])
        let pending = AIReplacementSuggestion(event: try event(r), participant: "迅雷")
        var rejected = AIReplacementSuggestion(event: try event(r, 2, misheard: "金型", correct: "KANAGATA"), participant: "迅雷")
        try rejected.decide(.rejected, at: Date())
        let clash = AIReplacementSuggestion(event: try event(r, 3, misheard: "ハッシュ真ップ", correct: "別の語"), participant: "迅雷")
        let overlaid = ReplacementSuggestions.overlay(dictionary, with: [pending, rejected, clash])
        #expect(overlaid.entries == [.init(word: "ハッシュマップ", variants: ["ハッシュ真ップ", "ハッシュアップ"])])
        #expect(overlaid.apply("ハッシュアップと金型").text == "ハッシュマップと金型")
        #expect(ReplacementSuggestions.overlay(dictionary, with: [rejected]) == dictionary)
        #expect(ReplacementSuggestions.context(for: [pending, rejected]).rejected == [.init(misheard: "金型", correct: "KANAGATA")])
    }

    @Test func 返事の行が出ない依頼の提案は当てずAI節にも当てていないと書く() throws {
        let r = try request()
        var conversation = AIConversation(meetingID: r.envelope.meetingID)
        try conversation.append(r)
        try conversation.recordReplacement(event(r), accepted: true)
        // 送信を試す前の依頼には行が出ない
        #expect(conversation.appliedReplacementSuggestions.isEmpty)
        #expect(AIMarkdown.section(conversation).contains("(当てていない、"))
        try conversation.update(r.id) { try $0.beginSending(at: Date()); try $0.submitted() }
        #expect(conversation.appliedReplacementSuggestions.count == 1)
        #expect(AIMarkdown.section(conversation).contains("(未確定、この会議に当てた、"))
        try conversation.update(r.id) { try $0.cancel(at: Date()) }
        #expect(conversation.appliedReplacementSuggestions.isEmpty)
    }

    @Test func 会議の記録は取り込みと決定を残し決めた後は戻さない() throws {
        let r = try request()
        var conversation = AIConversation(meetingID: r.envelope.meetingID)
        try conversation.append(r)
        try conversation.recordReplacement(event(r), accepted: true)
        try conversation.recordReplacement(event(r, 2, misheard: "金型", correct: "KANAGATA"), accepted: false)
        // 読み終えた提案は再走査で取り込み直さない
        try conversation.recordReplacement(event(r), accepted: true)
        #expect(conversation.replacementSuggestions.map(\.event.misheard) == ["ハッシュアップ"])
        #expect(conversation.processedReplacementIDs == ["\(r.id)/replacement/1", "\(r.id)/replacement/2"])
        #expect(throws: AIError.conflict) { try conversation.recordReplacement(event(r, 3), accepted: true) }
        let id = "\(r.id)/replacement/1"
        try conversation.decideReplacement(id, .registered, at: Date(timeIntervalSince1970: 300))
        #expect(throws: AIError.invalidTransition) { try conversation.decideReplacement(id, .rejected, at: Date()) }
        #expect(throws: AIError.mismatch) { try conversation.decideReplacement("\(r.id)/replacement/2", .rejected, at: Date()) }
        let restored = try AIJSON.decode(AIConversation.self, from: AIJSON.encode(conversation))
        #expect(restored == conversation)
        #expect(restored.replacementSuggestions.first?.decision == .registered)
        #expect(restored.replacementSuggestions.first?.decidedAt == Date(timeIntervalSince1970: 300))
        // 旧stateはキーを持たない
        var json = try #require(JSONSerialization.jsonObject(with: AIJSON.encode(conversation)) as? [String: Any])
        json["replacementSuggestions"] = nil; json["processedReplacementIDs"] = nil
        #expect(try AIJSON.decode(AIConversation.self, from: JSONSerialization.data(withJSONObject: json)).replacementSuggestions.isEmpty)
    }

    @Test func 読み終えた印の無い提案と決定の食い違いは復元で拒否する() throws {
        let r = try request()
        var conversation = AIConversation(meetingID: r.envelope.meetingID)
        try conversation.append(r)
        try conversation.recordReplacement(event(r), accepted: true)
        var json = try #require(JSONSerialization.jsonObject(with: AIJSON.encode(conversation)) as? [String: Any])
        json["processedReplacementIDs"] = [String]()
        #expect(throws: (any Error).self) { try AIJSON.decode(AIConversation.self, from: JSONSerialization.data(withJSONObject: json)) }
        json = try #require(JSONSerialization.jsonObject(with: AIJSON.encode(conversation)) as? [String: Any])
        var suggestions = try #require(json["replacementSuggestions"] as? [[String: Any]])
        suggestions[0]["decidedAt"] = 0
        json["replacementSuggestions"] = suggestions
        #expect(throws: (any Error).self) { try AIJSON.decode(AIConversation.self, from: JSONSerialization.data(withJSONObject: json)) }
    }

    @Test func AI節に提案と決定と根拠を残す() throws {
        let r = try request()
        var conversation = AIConversation(meetingID: r.envelope.meetingID)
        try conversation.append(r)
        try conversation.recordReplacement(event(r), accepted: true)
        try conversation.update(r.id) { try $0.beginSending(at: Date()); try $0.submitted() }
        let markdown = AIMarkdown.section(conversation)
        #expect(markdown.contains("- 辞書の提案: ハッシュアップ → ハッシュマップ(未確定、この会議に当てた、根拠: [10:05:12] ハッシュアップで持てば キーで引く話なのでハッシュマップの聞き違い)"))
        try conversation.decideReplacement("\(r.id)/replacement/1", .rejected, at: Date())
        #expect(AIMarkdown.section(conversation).contains("- 辞書の提案: ハッシュアップ → ハッシュマップ(却下、"))
    }

    @Test func この会議だけと決めた提案は未確定と同じに当て一覧から外し決めた後は戻さない() throws {
        let r = try request()
        var conversation = AIConversation(meetingID: r.envelope.meetingID)
        try conversation.append(r)
        try conversation.recordReplacement(event(r), accepted: true)
        try conversation.update(r.id) { try $0.beginSending(at: Date()); try $0.submitted() }
        #expect(conversation.pendingReplacementSuggestions.count == 1)
        try conversation.decideReplacement("\(r.id)/replacement/1", .meetingOnly, at: Date(timeIntervalSince1970: 300))
        // 「要判断」の一覧からは外れ、返事の行の下には残る
        #expect(conversation.pendingReplacementSuggestions.isEmpty)
        #expect(conversation.visibleReplacementSuggestions.count == 1)
        #expect(conversation.appliedReplacementSuggestions.map(\.decision) == [.meetingOnly])
        let overlaid = ReplacementSuggestions.overlay(.empty, with: conversation.replacementSuggestions)
        #expect(overlaid.word(for: "ハッシュアップ") == "ハッシュマップ")
        #expect(AIMarkdown.section(conversation).contains("- 辞書の提案: ハッシュアップ → ハッシュマップ(この会議だけ、根拠: "))
        // 却下の前提には載せない。AIへ同じ聞き違いを提案させない扱いは既存の提案と同じ
        #expect(ReplacementSuggestions.context(for: conversation.replacementSuggestions).rejected.isEmpty)
        #expect(throws: (any Error).self) { try conversation.decideReplacement("\(r.id)/replacement/1", .registered, at: Date()) }
        let restored = try AIJSON.decode(AIConversation.self, from: AIJSON.encode(conversation))
        #expect(restored.replacementSuggestions.first?.decision == .meetingOnly)
        #expect(try AIJSON.encode(conversation).range(of: Data("\"meeting_only\"".utf8)) != nil)
        // 決めた後に依頼を取り消すと本文から外れるので、Markdownも「当てていない」と書く
        try conversation.update(r.id) { try $0.cancel(at: Date()) }
        #expect(conversation.appliedReplacementSuggestions.isEmpty)
        let cancelled = AIMarkdown.section(conversation)
        #expect(cancelled.contains("- 辞書の提案: ハッシュアップ → ハッシュマップ(当てていない、"))
    }

    @Test func すべてこの会議だけは渡した未確定の提案だけを決め知らない提案があれば何も決めない() throws {
        let r = try request()
        var conversation = AIConversation(meetingID: r.envelope.meetingID)
        try conversation.append(r)
        try conversation.recordReplacement(event(r), accepted: true)
        try conversation.recordReplacement(event(r, 2, misheard: "時期リリース", correct: "次期リリース"), accepted: true)
        try conversation.recordReplacement(event(r, 3, misheard: "金型", correct: "KANAGATA"), accepted: true)
        let ids = (1...3).map { "\(r.id)/replacement/\($0)" }
        try conversation.decideReplacement(ids[0], .registered, at: Date(timeIntervalSince1970: 300))
        // 知らない提案が混じれば、ほかの提案も決めない
        #expect(throws: AIError.mismatch) { try conversation.decideMeetingOnly([ids[1], "\(r.id)/replacement/9"], at: Date()) }
        #expect(conversation.replacementSuggestions.map(\.decision) == [.registered, .pending, .pending])
        // 先に決めた提案は飛ばし、渡さなかった提案は未確定のまま残す
        let decided = try conversation.decideMeetingOnly([ids[0], ids[1]], at: Date(timeIntervalSince1970: 400))
        #expect(decided == [ids[1]])
        #expect(conversation.replacementSuggestions.map(\.decision) == [.registered, .meetingOnly, .pending])
        #expect(conversation.replacementSuggestions[1].decidedAt == Date(timeIntervalSince1970: 400))
        #expect(try conversation.decideMeetingOnly([ids[1]], at: Date()).isEmpty)
    }

    @Test func キーの既定とmanifest互換と型を検証する() throws {
        let old = ResolvedAIConfig(config: AIConfig(), home: URL(fileURLWithPath: "/tmp"))
        let enabled = ResolvedAIConfig(config: AIConfig(suggestReplacements: true), home: URL(fileURLWithPath: "/tmp"))
        #expect(!old.suggestReplacements && enabled.suggestReplacements)
        #expect(try ConfigLoader.parse(toml: "[[ai]]\nsuggestReplacements = true").ai?.first?.suggestReplacements == true)
        for raw in ["1", "\"true\"", "[]"] {
            #expect(throws: (any Error).self) { try ConfigLoader.parse(toml: "[[ai]]\nsuggestReplacements = \(raw)") }
        }
        var json = try #require(JSONSerialization.jsonObject(with: AIJSON.encode(enabled)) as? [String: Any])
        json["suggestReplacements"] = nil
        #expect(try !AIJSON.decode(ResolvedAIConfig.self, from: JSONSerialization.data(withJSONObject: json)).suggestReplacements)
    }
}
