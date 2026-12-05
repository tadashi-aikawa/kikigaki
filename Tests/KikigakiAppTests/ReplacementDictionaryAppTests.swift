import AppKit
import Testing
import KikigakiCore
@testable import Kikigaki

extension AppKitTests {
@Suite(.timeLimit(.minutes(1))) @MainActor struct ReplacementDictionaryAppTests {
    private func config(_ root: URL) throws -> ResolvedConfig {
        ResolvedConfig(config: try ConfigLoader.parse(toml: ""), home: root)
    }
    private func dictionary(_ entries: [String: [String]]) throws -> ReplacementDictionary {
        try ReplacementDictionary(entries: entries.map { .init(word: $0.key, variants: $0.value) })
    }

    @Test func 録音中は最初の行から置き換え停止後の差し替えは保存し直す() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("meeting.md")
        let session = MeetingSession(testingRecordingAt: url, config: try config(root),
                                     aiStore: AIRecordStore(directory: root), recordedSamples: 32_000)
        #expect(session.submitTyped("聞き書きは手入力"))
        session.publishForTesting(tokens: [.init(text: "聞き書きの", phraseId: 0, start: 0, end: 0.5),
                                          .init(text: "ハッシュアップ", phraseId: 1, start: 0.5, end: 1)],
                                  speakers: [0, 0], elapsed: 1, finalCount: 1)
        #expect(session.snapshot.utterances.first?.text == "聞き書きの")
        // 録音の途中で辞書を足すと、既に出ている行と暫定末尾も置き換わる
        session.update(dictionary: try dictionary(["KIKIGAKI": ["聞き書き"], "ハッシュマップ": ["ハッシュアップ"]]))
        let voice = try #require(session.snapshot.utterances.first { $0.kind == .voice })
        #expect(voice.text == "KIKIGAKIの" && voice.replacements == [.init(location: 0, length: 8, original: "聞き書き")])
        #expect(session.snapshot.tentativeText == "ハッシュマップ")
        #expect(session.snapshot.tentativeReplacements == [.init(location: 0, length: 7, original: "ハッシュアップ")])
        #expect(session.snapshot.utterances.first { $0.kind == .typed }?.text == "聞き書きは手入力")

        session.finishedTokensForTesting = [.init(text: "聞き書きの", phraseId: 0, start: 0, end: 0.5),
                                            .init(text: "ハッシュアップ", phraseId: 1, start: 0.5, end: 1)]
        await session.stop()
        var saved = try String(contentsOf: url, encoding: .utf8)
        #expect(saved.contains("KIKIGAKIのハッシュマップ") && saved.contains("手入力: 聞き書きは手入力"))

        // 停止後にウィンドウへ出ている会議は、元の文字から当て直して保存し直す
        session.update(dictionary: try dictionary(["キキガキ": ["聞き書き"]]))
        saved = try String(contentsOf: url, encoding: .utf8)
        #expect(saved.contains("キキガキのハッシュアップ"))
        #expect(session.snapshot.utterances.first { $0.kind == .voice }?.originalText == "聞き書きのハッシュアップ")
    }

    @Test func 置き換えた箇所に点線と元の文字を出し声の行だけに登録の項目を出す() throws {
        let value = try dictionary(["KIKIGAKI": ["聞き書き"]])
        let voice = value.apply(to: Utterance(speaker: 0, start: 0, end: 1, text: "聞き書きの話"))
        let row = TranscriptRow()
        row.update(voice, names: SpeakerNames(), timeline: MeetingTimeline(startedAt: Date(timeIntervalSince1970: 0)))
        var registered: [String] = []
        row.onRegisterReplacement = { registered.append($0) }
        let body = try #require(row.content.subviews.compactMap { $0 as? TranscriptBodyText }.first)
        #expect(body.string == "KIKIGAKIの話")
        #expect(body.textStorage?.attribute(.toolTip, at: 0, effectiveRange: nil) as? String == "元の文字: 聞き書き")
        let underline = body.textStorage?.attribute(.underlineStyle, at: 0, effectiveRange: nil) as? Int
        #expect(underline == NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue)
        #expect(body.textStorage?.attribute(.toolTip, at: 8, effectiveRange: nil) == nil)

        let event = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                    windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        body.setSelectedRange(NSRange(location: 0, length: 8))
        let item = try #require(body.menu(for: event)?.items.first)
        #expect(item.title == "辞書に登録…")
        _ = item.target?.perform(item.action, with: item)
        #expect(registered == ["KIKIGAKI"])

        let typed = TranscriptRow()
        typed.update(try Utterance(typedText: "手入力", at: 0, postedAt: Date(timeIntervalSince1970: 0)),
                     names: SpeakerNames(), timeline: MeetingTimeline(startedAt: Date(timeIntervalSince1970: 0)))
        typed.onRegisterReplacement = { _ in }
        let typedBody = try #require(typed.content.subviews.compactMap { $0 as? TranscriptBodyText }.first)
        #expect(typedBody.menu(for: event)?.items.contains { $0.title == "辞書に登録…" } != true)
    }
}
}
