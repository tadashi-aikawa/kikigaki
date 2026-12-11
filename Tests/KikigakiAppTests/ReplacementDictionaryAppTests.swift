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
        #expect((body.textStorage?.attribute(TranscriptBodyText.hoverNoteKey, at: 0, effectiveRange: nil) as? TranscriptBodyText.HoverNote)?.text == "元の文字: 聞き書き")
        let underline = body.textStorage?.attribute(.underlineStyle, at: 0, effectiveRange: nil) as? Int
        #expect(underline == NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue)
        #expect(body.textStorage?.attribute(TranscriptBodyText.hoverNoteKey, at: 8, effectiveRange: nil) == nil)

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

    @Test func 置き換えた語に載せると少し待って吹き出しを出し本文が伸びても消さない() async throws {
        let value = try dictionary(["KIKIGAKI": ["聞き書き"], "ハッシュマップ": ["ハッシュアップ"]])
        let timeline = MeetingTimeline(startedAt: Date(timeIntervalSince1970: 0))
        let row = TranscriptRow()
        // 「KIKIGAKI」が0〜7、「と」が8、「ハッシュマップ」が9〜15
        row.update(value.apply(to: Utterance(speaker: 0, start: 0, end: 1, text: "聞き書きとハッシュアップ")), names: SpeakerNames(), timeline: timeline)
        // 子ウィンドウの表示まで確かめるため、親を画面の外で表示する
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 420, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = row
        window.orderFront(nil)
        row.frame = NSRect(x: 0, y: 0, width: 420, height: row.height(for: 420))
        row.layoutSubtreeIfNeeded()
        let body = try #require(row.content.subviews.compactMap { $0 as? TranscriptBodyText }.first)
        let manager = try #require(body.layoutManager), container = try #require(body.textContainer)
        func local(atCharacter index: Int) -> NSPoint {
            let rect = manager.boundingRect(forGlyphRange: NSRange(location: index, length: 1), in: container)
            return NSPoint(x: rect.midX + body.textContainerOrigin.x, y: rect.midY + body.textContainerOrigin.y)
        }
        /// マウスの位置はウィンドウの座標で渡す
        func point(atCharacter index: Int) -> NSPoint { body.convert(local(atCharacter: index), to: nil) }
        let hover = HoverNotePanel.shared
        defer { hover.mouseLocationForTesting = nil; hover.clear(); window.close() }
        func waitPastDelay() async throws { try await Task.sleep(for: .seconds(HoverNotePanel.delay + 0.1)) }

        #expect(body.hoverNote(at: local(atCharacter: 2))?.text == "元の文字: 聞き書き")
        #expect(body.hoverNote(at: local(atCharacter: 8)) == nil)
        // 横切っただけでは出さず、載せたままなら待ちの後に出す
        hover.mouseLocationForTesting = point(atCharacter: 2)
        hover.track(body)
        #expect(hover.shownText == nil)
        try await waitPastDelay(); hover.recheck()
        #expect(hover.shownText == "元の文字: 聞き書き")

        // 録音中の更新で本文が伸びても、同じ置き換えの上なら出したまま
        row.update(value.apply(to: Utterance(speaker: 0, start: 0, end: 2, text: "聞き書きとハッシュアップです")), names: SpeakerNames(), timeline: timeline)
        row.layoutSubtreeIfNeeded()
        hover.recheck()
        #expect(hover.shownText == "元の文字: 聞き書き")
        // 前に文字が足されて範囲がずれても、同じ語の上なら出したまま
        row.update(value.apply(to: Utterance(speaker: 0, start: 0, end: 2, text: "あ、聞き書きとハッシュアップです")), names: SpeakerNames(), timeline: timeline)
        row.layoutSubtreeIfNeeded()
        hover.mouseLocationForTesting = point(atCharacter: 4)
        hover.recheck()
        #expect(hover.shownText == "元の文字: 聞き書き")
        row.update(value.apply(to: Utterance(speaker: 0, start: 0, end: 2, text: "聞き書きとハッシュアップです")), names: SpeakerNames(), timeline: timeline)
        row.layoutSubtreeIfNeeded()

        // 隣の置き換えへ移ったら前の吹き出しはすぐ消し、待ちの後に新しい語の吹き出しを出す
        hover.mouseLocationForTesting = point(atCharacter: 11)
        hover.recheck()
        #expect(hover.shownText == nil)
        try await waitPastDelay(); hover.recheck()
        #expect(hover.shownText == "元の文字: ハッシュアップ")

        // 置き換えの外へ動かすと消す
        hover.mouseLocationForTesting = point(atCharacter: 8)
        hover.recheck()
        #expect(hover.shownText == nil)

        // 同じ行の同じ聞き違いでも、別の箇所へ移ったら待ち直す。「KIKIGAKI」が0〜7と9〜16
        row.update(value.apply(to: Utterance(speaker: 0, start: 0, end: 2, text: "聞き書きと聞き書き")), names: SpeakerNames(), timeline: timeline)
        row.layoutSubtreeIfNeeded()
        hover.mouseLocationForTesting = point(atCharacter: 2)
        hover.recheck()
        try await waitPastDelay(); hover.recheck()
        #expect(hover.shownText == "元の文字: 聞き書き")
        hover.mouseLocationForTesting = point(atCharacter: 11)
        hover.recheck()
        #expect(hover.shownText == nil)
        try await waitPastDelay(); hover.recheck()
        #expect(hover.shownText == "元の文字: 聞き書き")
        // 本文が伸びた直後に別の箇所へ移っても、待ち直す
        row.update(value.apply(to: Utterance(speaker: 0, start: 0, end: 2, text: "聞き書きと聞き書きです")), names: SpeakerNames(), timeline: timeline)
        row.layoutSubtreeIfNeeded()
        hover.mouseLocationForTesting = point(atCharacter: 2)
        hover.recheck()
        #expect(hover.shownText == nil)

        // 区切りなしで続く同じ聞き違いも別の箇所として見分ける。「KIKIGAKI」が0〜7と8〜15
        row.update(value.apply(to: Utterance(speaker: 0, start: 0, end: 2, text: "聞き書き聞き書き")), names: SpeakerNames(), timeline: timeline)
        row.layoutSubtreeIfNeeded()
        try await waitPastDelay(); hover.recheck()
        #expect(hover.shownText == "元の文字: 聞き書き")
        hover.mouseLocationForTesting = point(atCharacter: 11)
        hover.recheck()
        #expect(hover.shownText == nil)

        // 最小化すると、待ちも表示も解く
        row.update(value.apply(to: Utterance(speaker: 0, start: 0, end: 2, text: "聞き書きと聞き書き")), names: SpeakerNames(), timeline: timeline)
        row.layoutSubtreeIfNeeded()
        hover.mouseLocationForTesting = point(atCharacter: 2)
        hover.recheck()
        try await waitPastDelay(); hover.recheck()
        #expect(hover.shownText == "元の文字: 聞き書き")
        NotificationCenter.default.post(name: NSWindow.willMiniaturizeNotification, object: window)
        #expect(hover.shownText == nil && !hover.isTracking(body))
    }

    @Test func スクロールで別の行がマウスの下に来たらその行を追う() async throws {
        let value = try dictionary(["KIKIGAKI": ["聞き書き"], "ハッシュマップ": ["ハッシュアップ"]])
        let timeline = MeetingTimeline(startedAt: Date(timeIntervalSince1970: 0))
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 420, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 200))
        window.contentView = content
        window.orderFront(nil)
        let rows = [("聞き書きの話", 0.0), ("ハッシュアップの話", 1.0)].map { text, start in
            let row = TranscriptRow()
            row.update(value.apply(to: Utterance(speaker: 0, start: start, end: start + 1, text: text)), names: SpeakerNames(), timeline: timeline)
            content.addSubview(row)
            return row
        }
        let height = rows[0].height(for: 420)
        rows[0].frame = NSRect(x: 0, y: 100, width: 420, height: height)
        rows[1].frame = NSRect(x: 0, y: 100 - height - 10, width: 420, height: rows[1].height(for: 420))
        content.layoutSubtreeIfNeeded()
        let bodies = try rows.map { try #require($0.content.subviews.compactMap { $0 as? TranscriptBodyText }.first) }
        let hover = HoverNotePanel.shared
        defer { hover.mouseLocationForTesting = nil; hover.clear(); window.close() }
        func point(in body: TranscriptBodyText, atCharacter index: Int) throws -> NSPoint {
            let manager = try #require(body.layoutManager), container = try #require(body.textContainer)
            let rect = manager.boundingRect(forGlyphRange: NSRange(location: index, length: 1), in: container)
            return body.convert(NSPoint(x: rect.midX + body.textContainerOrigin.x, y: rect.midY + body.textContainerOrigin.y), to: nil)
        }
        /// 吹き出しは待ちのタイマーと確かめ直しのタイマーが出す。全件を流すCIではタイマーが遅れるので、決まった秒数でなく出るまで待つ。
        /// - start: 語に載せた時点。待ちが明ける前に見つけたら失敗にする。前の行の待ちを引き継いだ表示を拾うため。
        ///   見つけるのは10msごとなので、明ける直前に出たものは拾えないことがある
        /// - 期限: 載せてから3秒。過ぎてから出たものも失敗にする
        func waitUntilShown(_ text: String, since start: ContinuousClock.Instant,
                            sourceLocation: SourceLocation = #_sourceLocation) async throws {
            let limit = Duration.seconds(3)
            while hover.shownText != text, ContinuousClock.now - start < limit { try await Task.sleep(for: .milliseconds(10)) }
            let elapsed = ContinuousClock.now - start
            #expect(hover.shownText == text && elapsed < limit, "\(elapsed)", sourceLocation: sourceLocation)
            #expect(elapsed >= .seconds(HoverNotePanel.delay - 0.01), "\(elapsed)", sourceLocation: sourceLocation)
        }

        let mouse = try point(in: bodies[0], atCharacter: 2)
        hover.mouseLocationForTesting = mouse
        var start = ContinuousClock.now
        hover.track(bodies[0])
        try await waitUntilShown("元の文字: 聞き書き", since: start)

        // 行が入れ替わって、マウスを動かさないまま下の行の置き換えが同じ位置に来た
        let frames = (rows[0].frame, rows[1].frame)
        rows[0].frame = frames.1
        rows[1].frame = NSRect(x: 0, y: frames.0.minY, width: 420, height: frames.1.height)
        content.layoutSubtreeIfNeeded()
        hover.mouseLocationForTesting = try point(in: bodies[1], atCharacter: 2)
        start = .now
        hover.recheck()
        #expect(hover.isTracking(bodies[1]))
        #expect(hover.shownText == nil)
        try await waitUntilShown("元の文字: ハッシュアップ", since: start)

        // 追っていた行がウィンドウから外れ、元の文字が同じ別の行が同じ位置に来た。前の表示と待ちは引き継がない
        let third = TranscriptRow()
        third.update(value.apply(to: Utterance(speaker: 0, start: 2, end: 3, text: "ハッシュアップの続き")), names: SpeakerNames(), timeline: timeline)
        let tracked = rows[1].frame
        rows[1].removeFromSuperview()
        #expect(hover.shownText == nil)
        content.addSubview(third)
        third.frame = NSRect(x: 0, y: tracked.minY, width: 420, height: third.height(for: 420))
        content.layoutSubtreeIfNeeded()
        let thirdBody = try #require(third.content.subviews.compactMap { $0 as? TranscriptBodyText }.first)
        hover.mouseLocationForTesting = try point(in: thirdBody, atCharacter: 2)
        start = .now
        hover.recheck()
        #expect(hover.isTracking(thirdBody))
        #expect(hover.shownText == nil)
        try await waitUntilShown("元の文字: ハッシュアップ", since: start)

        // ウィンドウの外へ出たら追うのをやめる
        hover.mouseLocationForTesting = NSPoint(x: -50, y: -50)
        hover.recheck()
        #expect(hover.shownText == nil && !hover.isTracking(thirdBody))
    }

    @Test func 登録のシートはプロジェクトの辞書があるときだけ登録先を出しプロジェクトを既定にする() {
        let personal = ReplacementRegistrationForm(variant: "陣内", words: ["KIKIGAKI"], projectURL: nil)
        #expect(personal.targetPopup == nil && personal.target == .personal && personal.grid.numberOfRows == 2)
        #expect(personal.projectURL == nil)

        let url = URL(fileURLWithPath: "/Users/tadashi/work/docs/.kikigaki/dictionary.toml")
        let form = ReplacementRegistrationForm(variant: "陣内", words: [], projectURL: url)
        let popup = form.targetPopup
        #expect(form.grid.numberOfRows == 3)
        #expect(popup?.itemTitles == ["プロジェクト(docs)", "個人"])
        #expect(popup?.item(at: 0)?.toolTip == url.path)
        #expect(form.target == .project && form.projectURL == url)
        popup?.selectItem(at: 1)
        #expect(form.target == .personal)
    }
}
}
