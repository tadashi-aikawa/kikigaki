import AppKit
import Foundation
import Testing
import KikigakiCore
import KikigakiAIIO
@testable import Kikigaki
@testable import KikigakiCLI

extension AppKitTests {
@Suite(.serialized) @MainActor struct ReplacementSuggestionAppTests {
    private func session(_ root: URL, enabled: Bool = true, long: Bool = false) -> MeetingSession {
        let fake = FakeHerdr()
        let store = AIRecordStore(directory: root, makeHerdr: { AIHerdr(run: { try await fake.run($0, $1) }) })
        var configured = ResolvedConfig(config: KikigakiConfig(), home: root)
        configured.aiProfiles = [ResolvedAIConfig(config: AIConfig(command: "/bin/echo", cwd: root.path,
            suggestReplacements: enabled), home: root)]
        let session = MeetingSession(testingRecordingAt: root.appendingPathComponent("meeting.md"),
            config: configured, aiStore: store, recordedSamples: 16000, diarizationEnabled: true)
        // 長い語の組の一覧を確かめるときは、実機で末尾を省かれた長さの語を本文に置く
        let text = long ? "プレジェクトリクトリー名とプレジェクトリフトリームの話。" : "時期リリースで。"
        session.publishForTesting(tokens: [.init(text: "ハッシュアップで持てば。", phraseId: 0, start: 0, end: 0.3),
                                          .init(text: text, phraseId: 1, start: 0.5, end: 0.8)],
            speakers: [0, 2], elapsed: 1)
        return session
    }
    private func submit(_ session: MeetingSession) async throws -> AIRequest {
        session.submitAI(question: "議事録を更新", full: false, parent: nil, helper: URL(fileURLWithPath: "/bin/echo"), trigger: nil)
        if let task = session.submissionTaskForTesting { await task.value }
        return try #require(session.aiRecord?.controller.conversation.questions.last?.request)
    }
    private func suggest(_ session: MeetingSession, _ request: AIRequest, misheard: String, correct: String, part: [String] = []) throws {
        let lines = TranscriptRenderer.lines(session.snapshot.utterances, names: session.snapshot.names,
                                              timeline: session.snapshot.timeline)
        let p = request.envelope.participant
        let evidence = try #require(lines.first) + "\nキーで引く話なので聞き違い"
        _ = try ReturnCommand(["replacement", "--session", p.sessionPath, "--request", request.id.uuidString,
            "--token", p.requestToken, "--misheard", misheard, "--correct", correct] + part)
            .execute(input: { Data(evidence.utf8) }, environment: [:])
        session.aiRecord?.controller.scan()
    }
    private var texts: (MeetingSession) -> [String] { { $0.snapshot.utterances.map(\.text) } }
    private var id: (AIRequest) -> String { { "\($0.id)/replacement/1" } }

    @Test(arguments: [true, false])
    func 有効な宛先の送信にだけ前提と内蔵節を付ける(_ enabled: Bool) async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let request = try await submit(session(root, enabled: enabled))
        #expect((request.envelope.participant.replacementSuggestion != nil) == enabled)
        #expect(request.envelope.participant.question.hasSuffix(ReplacementSuggestionPrompt.builtIn) == enabled)
        #expect(request.displayQuestion == "議事録を更新")
    }

    @Test func 提案はその会議にだけすぐ当て却下で元の文字へ戻し次の依頼へ渡す() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let session = session(root)
        let request = try await submit(session)
        try suggest(session, request, misheard: "ハッシュアップ", correct: "ハッシュマップ")
        #expect(session.replacementSuggestion(id(request))?.decision == .pending)
        #expect(texts(session).first?.hasPrefix("ハッシュマップで持てば") == true)
        #expect(session.fileDictionary.entries.isEmpty)
        try session.decideReplacement(id(request), .rejected)
        #expect(texts(session).first?.hasPrefix("ハッシュアップで持てば") == true)
        let p = request.envelope.participant
        _ = try ReturnCommand(["reply", "--session", p.sessionPath, "--request", request.id.uuidString,
                               "--token", p.requestToken, "--kind", "answered"])
            .execute(input: { Data("更新しました".utf8) }, environment: [:])
        session.aiRecord?.controller.scan()
        let next = try await submit(session)
        #expect(next.id != request.id)
        #expect(next.envelope.participant.replacementSuggestion?.rejected == [.init(misheard: "ハッシュアップ", correct: "ハッシュマップ")])
        // 却下した聞き違いを返し直されても取り込まない
        try suggest(session, next, misheard: "ハッシュアップ", correct: "ハッシュマップ")
        #expect(session.aiRecord?.controller.conversation.replacementSuggestions.count == 1)
        #expect(texts(session).first?.hasPrefix("ハッシュアップ") == true)
    }

    @Test func 登録は辞書ファイルの辞書へ入れ替わり文字は戻らない() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let session = session(root)
        let request = try await submit(session)
        try suggest(session, request, misheard: "時期リリース", correct: "次期リリース")
        #expect(texts(session).last?.hasPrefix("次期リリース") == true)
        // AppDelegateと同じ順: 辞書ファイルへ書けた辞書を当ててから決定を残す
        session.update(dictionary: try ReplacementDictionary(entries: [.init(word: "次期リリース", variants: ["時期リリース"])]))
        try session.decideReplacement(id(request), .registered)
        #expect(texts(session).last?.hasPrefix("次期リリース") == true)
        #expect(session.replacementSuggestion(id(request))?.decision == .registered)
        #expect(throws: AIError.invalidTransition) { try session.decideReplacement(id(request), .rejected) }
    }

    @Test func 停止後の却下はウィンドウと保存した本文を元の文字へ戻す() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let session = session(root)
        let request = try await submit(session)
        try suggest(session, request, misheard: "ハッシュアップ", correct: "ハッシュマップ")
        session.finishedTokensForTesting = [.init(text: "ハッシュアップで持てば。", phraseId: 0, start: 0, end: 0.3),
                                            .init(text: "時期リリースで。", phraseId: 1, start: 0.5, end: 0.8)]
        await session.stop()
        let markdownURL = try #require(session.snapshot.markdownURL)
        #expect(try String(contentsOf: markdownURL, encoding: .utf8).contains("ハッシュマップで持てば"))
        try session.decideReplacement(id(request), .rejected)
        #expect(texts(session).first?.hasPrefix("ハッシュアップで持てば") == true)
        let saved = try String(contentsOf: markdownURL, encoding: .utf8)
        #expect(saved.contains("ハッシュアップで持てば") && !saved.contains("ハッシュマップで持てば"))
        #expect(saved.contains("(却下、"))
    }

    @Test func 取り消した依頼の提案は当てない() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let session = session(root)
        let request = try await submit(session)
        try suggest(session, request, misheard: "ハッシュアップ", correct: "ハッシュマップ")
        #expect(texts(session).first?.hasPrefix("ハッシュマップ") == true)
        session.cancelAI(request.id)
        #expect(session.replacementSuggestion(id(request))?.decision == .pending)
        #expect(texts(session).first?.hasPrefix("ハッシュアップ") == true)
    }

    @Test func 内蔵節で上限を超える長い問いは提案を外して届ける() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let session = session(root)
        let question = String(repeating: "あ", count: (AILimits.questionBytes - ReplacementSuggestionPrompt.builtIn.utf8.count) / 3)
        session.submitAI(question: question, full: false, parent: nil, helper: URL(fileURLWithPath: "/bin/echo"), trigger: nil)
        if let task = session.submissionTaskForTesting { await task.value }
        let request = try #require(session.aiRecord?.controller.conversation.questions.last?.request)
        #expect(request.envelope.participant.replacementSuggestion == nil)
        #expect(request.envelope.participant.question == question)
    }

    @Test func 本文に無い語と辞書に登録済みの語は取り込まない() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let session = session(root)
        session.update(dictionary: try ReplacementDictionary(entries: [.init(word: "次期リリース", variants: ["時期リリース"])]))
        let request = try await submit(session)
        try suggest(session, request, misheard: "会話に無い語", correct: "語")
        try suggest(session, request, misheard: "時期リリース", correct: "次期リリース")
        let conversation = try #require(session.aiRecord?.controller.conversation)
        #expect(conversation.replacementSuggestions.isEmpty)
        #expect(conversation.processedReplacementIDs.count == 2)
    }

    @Test func 返事の行の下に提案と登録と却下を出し決めた後は決定を出す() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let session = session(root)
        let request = try await submit(session)
        try suggest(session, request, misheard: "ハッシュアップ", correct: "ハッシュマップ")
        let suggestion = try #require(session.replacementSuggestion(id(request)))
        let list = AIReplacementListView()
        var decided: [String] = []
        list.onDecide = { id, decision, _ in decided.append("\(id) \(decision.rawValue)") }
        list.update([suggestion], editable: true)
        list.frame = NSRect(x: 0, y: 0, width: 560, height: list.height(for: 560)); list.layoutSubtreeIfNeeded()
        #expect(list.displayedLines == ["ハッシュアップ → ハッシュマップ [登録][この会議だけ][却下]"])
        // 見出し22ptと、変更前と変更後の20ptずつの2行に、間の1ptと上下の余白5ptずつ
        #expect(abs(list.height(for: 560) - (22 + 51)) < 0.001)
        // 3つの決定は右端の1本のカプセルに、左から「登録」「この会議だけ」「却下」の順で隙間なく並ぶ
        let capsule = try #require(list.decisionCapsules.first)
        #expect(!capsule.isHidden && capsule.frame.maxX == 560)
        #expect(abs(capsule.frame.midY - (list.pairViews[0].frame.midY)) < 0.001)
        #expect(capsule.segments.map(\.title) == ["登録", "この会議だけ", "却下"])
        #expect(zip(capsule.segments, capsule.segments.dropFirst()).allSatisfy { $0.frame.maxX == $1.frame.minX })
        #expect(capsule.segments.last?.frame.maxX == capsule.bounds.width)
        // 「登録」は辞書へ書く組を言い切る
        #expect(capsule.segments.map(\.toolTip) == ["「ハッシュアップ → ハッシュマップ」を辞書へ書き、次の会議からも置き換える"]
            + AIDecisionCapsule.tips.dropFirst())
        // 決めると次の提案が同じ位置へ詰まるので、ダブルクリックの2回目を受けない
        #expect(capsule.segments.filter { !$0.ignoresMultiClick }.isEmpty)
        // 時刻の列は置かない。根拠の時刻と発言は2行のツールチップで読む
        #expect(list.subviews.compactMap { $0 as? NSTextField }.allSatisfy { $0.isHidden || !$0.stringValue.contains(":") })
        let pair = try #require(list.pairViews.first)
        #expect(pair.toolTip?.contains("キーで引く話なので聞き違い") == true)
        // 2行は見出しと同じ左端から、カプセルの手前12ptまでを使う
        #expect(pair.frame.minX == 0 && pair.frame.maxX == capsule.frame.minX - 12)
        #expect(pair.lineCounts(for: pair.frame.width) == (1, 1))
        // 返事の下では返事の行へ移る先が無いので、2行は押せず、読み上げでも文字として扱う
        #expect(!pair.isEnabled && pair.accessibilityRole() == .staticText)
        // 狭いウィンドウで文字を拡大すると、カプセルを2行の下へ右寄せで回し、2行に幅を全部使う
        list.setTextScale(2)
        let narrow: CGFloat = 296
        list.frame = NSRect(x: 0, y: 0, width: narrow, height: list.height(for: narrow)); list.layoutSubtreeIfNeeded()
        #expect(pair.frame.minX == 0 && pair.frame.width == narrow && pair.frame.height == pair.height(for: narrow))
        #expect(capsule.frame.maxX == narrow && capsule.frame.minY >= pair.frame.maxY)
        // カプセルが行の幅に収まらない分は、カプセルだけ倍率を下げて「却下」を切らない
        #expect(capsule.frame.minX >= 0 && capsule.scale < 2)
        // 決めても行の高さは変わらない。書き起こしがずれないため
        let decidedAt = list.height(for: narrow)
        var meetingOnly = suggestion
        try meetingOnly.decide(.meetingOnly, at: Date())
        list.update([meetingOnly], editable: true)
        #expect(list.height(for: narrow) == decidedAt)
        list.setTextScale(1)
        list.update([suggestion], editable: true)
        capsule.segments[2].callback?()
        capsule.segments[1].callback?()
        #expect(decided == ["\(id(request)) rejected", "\(id(request)) meeting_only"])
        // 読み取り専用と決めた後は、ボタンの代わりに決定を出す。まだ決めていない提案は「未確定」
        list.update([suggestion], editable: false)
        #expect(list.displayedLines == ["ハッシュアップ → ハッシュマップ · 未確定"])
        try session.decideReplacement(id(request), .rejected)
        list.update([try #require(session.replacementSuggestion(id(request)))], editable: true)
        #expect(list.displayedLines == ["ハッシュアップ → ハッシュマップ · 却下"])
        // 決めた後の決定は、カプセルがあった位置に右寄せで出す
        list.setTextScale(1.5)
        list.frame = NSRect(x: 0, y: 0, width: 560, height: list.height(for: 560)); list.layoutSubtreeIfNeeded()
        let status = try #require(list.statusViews.first)
        #expect(!status.isHidden && status.frame.maxX == 560 && status.frame.minY >= pair.frame.maxY)
        #expect(pair.decided)
        list.update([], editable: true)
        #expect(list.height(for: 560) == 0 && list.isEmpty)
    }

    @Test func フッターの要判断から未確定の提案の一覧を開き返事の行へ移り決められる() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let suite = "ReplacementSuggestionAppTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = session(root)
        let controller = TranscriptWindowController(shouldReduceMotion: { true }, minutesDefaults: defaults, textDefaults: defaults)
        let window = try #require(controller.window)
        window.setFrameAutosaveName("")
        window.setFrameOrigin(NSPoint(x: 20000, y: 20000)); window.orderFront(nil)
        defer { window.orderOut(nil) }
        let footer = controller.compactFooter
        let request = try await submit(session)
        controller.apply(session.snapshot)
        // 提案が無い間は出さない
        #expect(footer.replacements.isHidden)
        try suggest(session, request, misheard: "ハッシュアップ", correct: "ハッシュマップ")
        try suggest(session, request, misheard: "時期リリース", correct: "次期リリース")
        controller.apply(session.snapshot)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(!footer.replacements.isHidden)
        // アイコンの右上の数は、まだ決めていない提案の数
        #expect(footer.replacements.visibleLabel == "要判断")
        #expect(footer.replacements.badgeCount == 2)
        #expect(footer.replacements.countBadgeFrame.maxX <= footer.replacements.bounds.width)
        #expect(footer.replacements.tint == Washi.muted)
        #expect(footer.replacements.accessibilityLabel() == "未確定の辞書の提案 2件、一覧を開く")
        #expect(footer.replacements.toolTip == "未確定の辞書の提案 2件を一覧で見る")

        var decided: [String] = [], selected: [String] = []
        controller.onDecideReplacement = { id, decision, _ in decided.append("\(id) \(decision.rawValue)") }
        footer.onSelect = { selected.append($0) }
        footer.replacements.callback?()
        let popover = try #require(controller.replacementPopover)
        #expect(popover.isShown)
        #expect(popover.heading.stringValue == "辞書の提案")
        // 根拠の時刻と発言は、ツールチップで読む
        #expect(popover.list.pairViews.compactMap(\.toolTip).allSatisfy { $0.contains("の提案 · ") })
        #expect(popover.list.displayedLines == ["ハッシュアップ → ハッシュマップ [登録][この会議だけ][却下]",
                                                "時期リリース → 次期リリース [登録][この会議だけ][却下]"])
        // 幅480ptで、2行の右にカプセルを置き、右端で切らない。返事の行へ移れる2行は押せる
        for (pair, capsule) in zip(popover.list.pairViews, popover.list.decisionCapsules) {
            #expect(pair.isEnabled && pair.accessibilityRole() == .button && !pair.decided)
            #expect(pair.frame.maxX < capsule.frame.minX && capsule.frame.maxX <= popover.list.bounds.width)
        }
        if let output = ProcessInfo.processInfo.environment["KIKIGAKI_STATE_CAPTURE"] {
            for (name, view) in [("replacement-popover", popover.list.superview?.superview?.superview),
                                 ("replacement-footer", footer as NSView?)] {
                guard let view, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                view.cacheDisplay(in: view.bounds, to: bitmap)
                try bitmap.representation(using: NSBitmapImageRep.FileType.png, properties: [:])?
                    .write(to: URL(fileURLWithPath: output).appendingPathComponent(name + ".png"))
            }
        }
        popover.list.decisionCapsules.first?.segments.first { $0.title == "登録" }?.callback?()
        #expect(decided == ["\(id(request)) registered"])

        // 決めた提案は開いたまま一覧から消える
        try session.decideReplacement(id(request), .rejected)
        controller.apply(session.snapshot)
        #expect(popover.list.displayedLines == ["時期リリース → 次期リリース [登録][この会議だけ][却下]"])
        #expect(footer.replacements.badgeCount == 1)
        // 行のクリックで、提案が付いた返事の行へ移って閉じる
        popover.list.select(0)
        #expect(selected == [request.id.uuidString + "/reply"])
        #expect(!popover.isShown)

        // 読み取り専用の会議では決められないので「要判断」を出さない
        var readOnly = session.snapshot
        readOnly.ai?.readOnly = true
        controller.apply(readOnly)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(footer.replacements.isHidden && !footer.hasReplacementSuggestions)
        controller.apply(session.snapshot)
        window.contentView?.layoutSubtreeIfNeeded()
        // 開いている間にもう一度クリックすると閉じる
        footer.replacements.callback?()
        #expect(controller.replacementPopover?.isShown == true)
        footer.replacements.callback?()
        #expect(controller.replacementPopover?.isShown == false)
        // 最小の420ptで要返答・警告が並んでも、「要判断」はフッターに出る
        let narrow = controller.windowWillResize(window, to: NSSize(width: 420, height: 600))
        window.setFrame(NSRect(origin: window.frame.origin, size: narrow), display: false)
        footer.confirmation.isHidden = false; footer.warning.isHidden = false
        window.contentView?.layoutSubtreeIfNeeded(); window.contentView?.layoutSubtreeIfNeeded()
        #expect(!footer.replacements.isHidden && !footer.showsReplacementsInMenu)
        // フッターに部品が増えて手動の行に137ptを残せなくなったら、「…」から開く
        // 30ptなら「要判断」を足すと溢れ、外せば宛先の幅を保てる
        let added = NSView(); added.widthAnchor.constraint(equalToConstant: 30).isActive = true
        footer.insertArrangedSubview(added, at: footer.arrangedSubviews.count - 2)
        defer { added.removeFromSuperview() }
        window.contentView?.layoutSubtreeIfNeeded(); window.contentView?.layoutSubtreeIfNeeded()
        #expect(footer.replacements.isHidden && footer.showsReplacementsInMenu)
        #expect(footer.manualDestination.frame.width >= 112)
        let item = try #require(controller.footerMenu().items.last)
        #expect(item.title == "未確定の辞書の提案 1件…")
        #expect(NSApp.sendAction(try #require(item.action), to: item.target, from: item))
        #expect(controller.replacementPopover?.isShown == true)
        #expect(controller.replacementPopover?.list.displayedLines.count == 1)
        // 全部決めると一覧を閉じ、「要判断」も「…」の項目も出さない
        try session.decideReplacement("\(request.id)/replacement/2", .meetingOnly)
        controller.apply(session.snapshot)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(controller.replacementPopover == nil)
        #expect(footer.replacements.isHidden && !footer.hasReplacementSuggestions && !footer.showsReplacementsInMenu)
        #expect(!controller.footerMenu().items.contains { $0.title.hasPrefix("未確定の辞書の提案") })
    }

    /// 一覧の行の上を、文字の位置から文字の位置までドラッグする。イベントはウィンドウから配る
    private func drag(_ pair: AIReplacementPair, from: NSPoint, to: NSPoint, steps: Int = 4) throws {
        let window = try #require(pair.window)
        func send(_ type: NSEvent.EventType, _ point: NSPoint) throws {
            window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: pair.convert(point, to: nil), modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        try send(.leftMouseDown, from)
        for step in stride(from: 1, through: steps, by: 1) where from != to {
            let ratio = CGFloat(step) / CGFloat(steps)
            try send(.leftMouseDragged, NSPoint(x: from.x + (to.x - from.x) * ratio, y: from.y + (to.y - from.y) * ratio))
        }
        try send(.leftMouseUp, to)
    }

    @Test func 登録する部分はAIが選んだ部分から始まりドラッグで直せて返事の下と一覧で共有する() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let suite = "ReplacementSuggestionAppTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = session(root)
        let controller = TranscriptWindowController(shouldReduceMotion: { true }, minutesDefaults: defaults, textDefaults: defaults)
        let window = try #require(controller.window)
        window.setFrameAutosaveName("")
        window.setFrameOrigin(NSPoint(x: 20000, y: 20000)); window.orderFront(nil)
        defer { window.orderOut(nil) }
        let request = try await submit(session)
        try suggest(session, request, misheard: "ハッシュアップで持てば", correct: "ハッシュマップで持てば",
                    part: ["--register-misheard", "ハッシュアップ", "--register-correct", "ハッシュマップ"])
        controller.apply(session.snapshot)
        window.contentView?.layoutSubtreeIfNeeded()
        var decided: [ReplacementPair] = [], selected = 0
        controller.onDecideReplacement = { _, _, pair in decided.append(pair) }
        controller.compactFooter.onSelect = { _ in selected += 1 }
        controller.compactFooter.replacements.callback?()
        let popover = try #require(controller.replacementPopover)
        let pair = try #require(popover.list.pairViews.first), capsule = try #require(popover.list.decisionCapsules.first)
        let reply = try #require(controller.aiRows.values.compactMap { $0 as? AIReplyRow }.first).replacements
        // 開いたときは、AIが選んだ「ハッシュアップ」だけが濃い。2行とも7文字で同じ幅
        let initial = pair.partRects
        #expect(initial.before.count == 1 && initial.after.count == 1)
        let left = initial.before[0].minX + 1, character = (initial.before[0].width - 2) / 7
        #expect(abs(character - 13) < 1.5)
        #expect(capsule.segments[0].toolTip == AIDecisionCapsule.registerTip(.init(misheard: "ハッシュアップ", correct: "ハッシュマップ")))
        #expect(pair.toolTip?.contains("ドラッグで登録する部分を選び直す") == true)
        #expect(pair.interactionCursor == .iBeam)
        try shoot(popover.list.superview?.superview?.superview, "replacement-part-initial")
        let height = pair.height(for: pair.frame.width)

        // 正しい語の行を右端までドラッグすると、聞き違いの行も同じ範囲になる
        try drag(pair, from: NSPoint(x: left + 1, y: initial.after[0].midY), to: NSPoint(x: pair.bounds.maxX - 1, y: initial.after[0].midY))
        #expect(pair.partRects.before[0].width > initial.before[0].width + character * 3)
        #expect(pair.height(for: pair.frame.width) == height)
        capsule.segments[0].callback?()
        #expect(decided.last == .init(misheard: "ハッシュアップで持てば", correct: "ハッシュマップで持てば"))
        // 返事の下の一覧も同じ範囲になる
        #expect(reply.pairViews.first?.selection == pair.selection)

        // 逆向きに、行の外まで動かしても選べる。録音中の更新が来ても初期値へ戻さない
        try drag(pair, from: NSPoint(x: left + character * 8, y: initial.before[0].midY), to: NSPoint(x: left - 30, y: -40))
        controller.apply(session.snapshot)
        capsule.segments[0].callback?()
        #expect(decided.last == .init(misheard: "ハッシュアップで", correct: "ハッシュマップで"))
        #expect(selected == 0 && popover.isShown)

        // 返事の下ではクリックの行き先が無いが、ドラッグはできる
        let replyPair = try #require(reply.pairViews.first)
        #expect(!replyPair.isEnabled && replyPair.interactionCursor == .iBeam)
        let top = try #require(replyPair.partRects.before.first)
        try drag(replyPair, from: NSPoint(x: top.minX + 1, y: top.midY), to: NSPoint(x: top.minX + 1 + character * 7, y: top.midY))
        #expect(replyPair.selection == pair.selection && pair.partRects.before == initial.before)

        // 途中の移動が届かず、離した位置だけが届いてもドラッグとして扱う
        try drag(pair, from: NSPoint(x: left + 1, y: initial.before[0].midY), to: NSPoint(x: pair.bounds.maxX - 1, y: initial.before[0].midY), steps: 0)
        #expect(pair.partRects.before[0].width > initial.before[0].width + character * 3 && popover.isShown)
        try drag(pair, from: NSPoint(x: left + 1, y: initial.before[0].midY), to: NSPoint(x: left + 1 + character * 7, y: initial.before[0].midY))
        #expect(pair.partRects.before == initial.before)

        // 右クリックから打ち直しを開く。一覧は閉じ、選んでいる部分が入る
        let rightClick = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let menu = try #require(pair.menu(for: rightClick))
        #expect(menu.items.map(\.title) == ["語を打ち直して登録…"])
        var retyped: [ReplacementPair] = []
        popover.onRetype = { retyped.append($1) }
        #expect(NSApp.sendAction(try #require(menu.items[0].action), to: menu.items[0].target, from: menu.items[0]))
        #expect(retyped == [.init(misheard: "ハッシュアップ", correct: "ハッシュマップ")] && !popover.isShown)

        // 動かさずに離せばクリックとして返事の行へ移る
        controller.compactFooter.replacements.callback?()
        let again = try #require(controller.replacementPopover), row = try #require(again.list.pairViews.first)
        try drag(row, from: NSPoint(x: left + 1, y: 10), to: NSPoint(x: left + 1, y: 10))
        #expect(selected == 1 && !again.isShown)

        // 決めた後は濃い部分を外し、ドラッグも右クリックも受けない
        try session.decideReplacement(id(request), .registered, registering: .init(misheard: "ハッシュアップ", correct: "ハッシュマップ"))
        controller.apply(session.snapshot)
        #expect(replyPair.partRects.before.isEmpty && !replyPair.choosesPart && replyPair.interactionCursor != .iBeam)
        #expect(replyPair.toolTip?.hasSuffix("辞書に登録した組: ハッシュアップ → ハッシュマップ") == true)
    }

    @Test func 登録する部分は折り返しても各行に出し選び直しても行の高さを変えない() throws {
        let words = ReplacementAlignment(.init(misheard: "このコードミラーでビムモードを使って", correct: "このCodeMirrorでVim Modeを使って"))
        let pair = AIReplacementPair(action: {})
        pair.set(.init(misheard: "このコードミラーでビムモードを使って", correct: "このCodeMirrorでVim Modeを使って"))
        pair.choosesPart = true
        for scale in [CGFloat(1), 2] {
            pair.scale = scale
            for width in stride(from: CGFloat(80), through: 480, by: 20) {
                pair.setPart(words.whole, of: words)
                pair.frame = NSRect(x: 0, y: 0, width: width, height: pair.height(for: width))
                let counts = pair.lineCounts(for: width), whole = pair.partRects
                // 全体を選べば、折り返した全ての行が濃くなる
                #expect(whole.before.count == counts.before && whole.after.count == counts.after)
                #expect((whole.before + whole.after).allSatisfy { $0.maxX <= width && $0.maxY <= pair.frame.height }, "\(width)")
                for lower in 0..<17 {
                    guard let part = words.selection(dragging: .misheard, over: lower..<lower + 1) else { continue }
                    pair.setPart(part, of: words)
                    #expect(pair.height(for: width) == pair.frame.height)
                    #expect(!pair.partRects.before.isEmpty && !pair.partRects.after.isEmpty)
                }
                pair.decided = true
                #expect(pair.height(for: width) == pair.frame.height)
                pair.decided = false
            }
        }
        let surface = NSView(frame: NSRect(x: 0, y: 0, width: 232, height: 300))
        Washi.surface(surface, color: Washi.paper)
        pair.scale = 1.5
        pair.setPart(try #require(words.selection(dragging: .misheard, over: 2..<11)), of: words)
        pair.frame = NSRect(x: 16, y: 16, width: 200, height: pair.height(for: 200))
        surface.addSubview(pair)
        try shoot(surface, "replacement-part-wrapped")
    }

    private func shoot(_ view: NSView?, _ name: String) throws {
        guard let output = ProcessInfo.processInfo.environment["KIKIGAKI_STATE_CAPTURE"], let view,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: output).appendingPathComponent(name + ".png"))
    }

    @Test func 一部だけを登録しても会議の文字は戻らず語はほかの箇所にも効く() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let session = session(root)
        session.publishForTesting(tokens: [.init(text: "ハッシュアップで持てば時期リリース。", phraseId: 0, start: 0, end: 0.3),
                                          .init(text: "ハッシュアップは速い。", phraseId: 1, start: 0.5, end: 0.8)],
                                  speakers: [0, 2], elapsed: 1)
        let request = try await submit(session)
        try suggest(session, request, misheard: "ハッシュアップで持てば時期リリース", correct: "ハッシュマップで持てば次期リリース")
        #expect(texts(session) == ["ハッシュマップで持てば次期リリース。", "ハッシュアップは速い。"])
        let pair = ReplacementPair(misheard: "ハッシュアップ", correct: "ハッシュマップ")
        session.update(dictionary: try ReplacementDictionary(entries: [.init(word: pair.correct, variants: [pair.misheard])]))
        try session.decideReplacement(id(request), .registered, registering: pair)
        // 辞書に入れなかった「次期リリース」も、この会議では元へ戻らない
        #expect(texts(session) == ["ハッシュマップで持てば次期リリース。", "ハッシュマップは速い。"])
        #expect(session.replacementSuggestion(id(request))?.registeredPair == pair)
    }

    @Test func 長い語は省かずに折り返し要判断の一覧の幅は変えない() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let suite = "ReplacementSuggestionAppTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = session(root, long: true)
        let controller = TranscriptWindowController(shouldReduceMotion: { true }, minutesDefaults: defaults, textDefaults: defaults)
        let window = try #require(controller.window)
        window.setFrameAutosaveName("")
        window.setFrameOrigin(NSPoint(x: 20000, y: 20000)); window.orderFront(nil)
        defer { window.orderOut(nil) }
        let request = try await submit(session)
        try suggest(session, request, misheard: "プレジェクトリクトリー名", correct: "プロジェクトディレクトリ名")
        try suggest(session, request, misheard: "プレジェクトリフトリーム", correct: "プロジェクトリフトリーム")
        controller.apply(session.snapshot)
        window.contentView?.layoutSubtreeIfNeeded()
        controller.compactFooter.replacements.callback?()
        let popover = try #require(controller.replacementPopover)
        // 実機で末尾を省かれた長さの組も、480ptの一覧の2行に省かずに収まる
        let surface = try #require(popover.list.superview?.superview?.superview)
        #expect(surface.frame.width == AIReplacementPopover.width)
        for (pair, capsule) in zip(popover.list.pairViews, popover.list.decisionCapsules) {
            #expect(pair.frame.height == pair.height(for: pair.frame.width) && pair.frame.maxX < capsule.frame.minX)
            #expect(capsule.frame.maxX <= popover.list.bounds.width)
        }
        if let output = ProcessInfo.processInfo.environment["KIKIGAKI_STATE_CAPTURE"],
           let view = popover.list.superview?.superview?.superview,
           let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try bitmap.representation(using: NSBitmapImageRep.FileType.png, properties: [:])?
                .write(to: URL(fileURLWithPath: output).appendingPathComponent("replacement-popover-long.png"))
        }
        // 決めて行が消えても、一覧の幅は変わらず、残りの行のカプセルは横へ動かない
        let capsuleX = popover.list.decisionCapsules[1].frame.minX
        let pending = session.snapshot.ai?.conversation?.visibleReplacementSuggestions ?? []
        try session.decideReplacement(id(request), .meetingOnly)
        controller.apply(session.snapshot)
        #expect(popover.list.displayedLines.count == 1 && surface.frame.width == AIReplacementPopover.width)
        #expect(popover.list.decisionCapsules[0].frame.minX == capsuleX)
        // 返事の下の狭い幅で文字を拡大すると、収まらない語は2行の中で折り返す。末尾は省かない
        let list = AIReplacementListView()
        list.update(session.snapshot.ai?.conversation?.visibleReplacementSuggestions ?? [], editable: true)
        list.setTextScale(2)
        let narrow: CGFloat = 296
        list.frame = NSRect(x: 0, y: 0, width: narrow, height: list.height(for: narrow)); list.layoutSubtreeIfNeeded()
        let pair = try #require(list.pairViews.first)
        #expect(pair.lineCounts(for: pair.frame.width).after >= 2)
        #expect(pair.frame.height == pair.height(for: pair.frame.width) && pair.frame.maxY <= list.frame.height)
        // 決めて正しい語が細字になっても、どの幅でも行の高さは決める前と変わらない
        let before = AIReplacementListView()
        before.update(pending, editable: true)
        before.setTextScale(2)
        for width in stride(from: CGFloat(200), through: 480, by: 7) {
            #expect(list.height(for: width) == before.height(for: width), "\(width)")
        }
        if let output = ProcessInfo.processInfo.environment["KIKIGAKI_STATE_CAPTURE"] {
            for (name, width, scale) in [("replacement-flow-480", CGFloat(480), CGFloat(1)), ("replacement-flow-296x2", 296, 2)] {
                list.setTextScale(scale)
                let surface = NSView(frame: NSRect(x: 0, y: 0, width: width + 32, height: list.height(for: width) + 24))
                Washi.surface(surface, color: Washi.paper)
                surface.addSubview(list)
                list.frame = NSRect(x: 16, y: 12, width: width, height: list.height(for: width)); list.layoutSubtreeIfNeeded()
                guard let bitmap = surface.bitmapImageRepForCachingDisplay(in: surface.bounds) else { continue }
                surface.cacheDisplay(in: surface.bounds, to: bitmap)
                try bitmap.representation(using: NSBitmapImageRep.FileType.png, properties: [:])?
                    .write(to: URL(fileURLWithPath: output).appendingPathComponent(name + ".png"))
            }
        }
    }

    @Test func 見出しのすべてこの会議だけは一覧に並んだ提案だけをまとめて決めて一覧を閉じる() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let suite = "ReplacementSuggestionAppTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = session(root)
        let controller = TranscriptWindowController(shouldReduceMotion: { true }, minutesDefaults: defaults, textDefaults: defaults)
        let window = try #require(controller.window)
        window.setFrameAutosaveName("")
        window.setFrameOrigin(NSPoint(x: 20000, y: 20000)); window.orderFront(nil)
        defer { window.orderOut(nil) }
        let footer = controller.compactFooter
        let request = try await submit(session)
        try suggest(session, request, misheard: "ハッシュアップ", correct: "ハッシュマップ")
        try suggest(session, request, misheard: "時期リリース", correct: "次期リリース")
        controller.apply(session.snapshot)
        window.contentView?.layoutSubtreeIfNeeded()
        var bulk: [[String]] = []
        controller.onDecideMeetingOnly = { bulk.append($0) }
        footer.replacements.callback?()
        let popover = try #require(controller.replacementPopover)
        // 見出しは一覧のスクロールの外で、一覧の上に固定する。ボタンは見出しの右端に置き、右端で切らない
        let scroll = try #require(popover.list.enclosingScrollView)
        let surface = try #require(scroll.superview)
        #expect(popover.heading.superview === surface && popover.decideAll.superview === surface)
        #expect(popover.heading.frame.minY >= scroll.frame.maxY && popover.decideAll.frame.minY >= scroll.frame.maxY)
        #expect(popover.decideAll.frame.maxY <= surface.bounds.height && popover.decideAll.frame.maxX <= surface.bounds.width - 14)
        #expect(popover.decideAll.frame.minX > popover.heading.frame.minX)
        // 右端は行のカプセルの右端にそろう
        let capsule = try #require(popover.list.decisionCapsules.first)
        #expect(abs(surface.convert(capsule.bounds, from: capsule).maxX - popover.decideAll.frame.maxX) < 0.5)
        #expect(popover.decideAll.segments.map(\.title) == [AIReplacementPopover.decideAllTitle] && !popover.decideAll.isHidden)
        #expect(popover.decideAll.segments.first?.toolTip == AIReplacementPopover.decideAllTip)
        #expect(popover.decideAll.segments.first?.accessibilityLabel() == "未確定の辞書の提案 2件をすべてこの会議だけにする")
        // 見出しが一覧の中に重ならない
        #expect(popover.list.pairViews.first?.frame.minY ?? 0 < 10)
        if let output = ProcessInfo.processInfo.environment["KIKIGAKI_STATE_CAPTURE"],
           let bitmap = surface.bitmapImageRepForCachingDisplay(in: surface.bounds) {
            surface.cacheDisplay(in: surface.bounds, to: bitmap)
            try bitmap.representation(using: NSBitmapImageRep.FileType.png, properties: [:])?
                .write(to: URL(fileURLWithPath: output).appendingPathComponent("replacement-popover-decide-all.png"))
        }
        popover.decideAll.segments.first?.callback?()
        // クリックした時点で一覧に並んでいた提案だけを渡す
        #expect(bulk == [[id(request), "\(request.id)/replacement/2"]])

        // 渡した提案を決めた後に届いた提案は、未確定のまま一覧に残る
        try suggest(session, request, misheard: "持てば", correct: "保てば")
        try session.decideMeetingOnly(bulk[0])
        controller.apply(session.snapshot)
        #expect(session.replacementSuggestion(id(request))?.decision == .meetingOnly)
        #expect(session.replacementSuggestion("\(request.id)/replacement/2")?.decision == .meetingOnly)
        #expect(popover.list.displayedLines.count == 1)
        #expect(popover.decideAll.segments.first?.accessibilityLabel() == "未確定の辞書の提案 1件をすべてこの会議だけにする")
        // 本文には当てたまま。後から届いた未確定の提案も当たっている
        #expect(texts(session).first?.hasPrefix("ハッシュマップで保てば") == true)
        #expect(texts(session).last?.hasPrefix("次期リリース") == true)
        popover.decideAll.segments.first?.callback?()
        try session.decideMeetingOnly(bulk[1])
        controller.apply(session.snapshot)
        window.contentView?.layoutSubtreeIfNeeded()
        // 全部決めると一覧を閉じ、「要判断」も消える
        #expect(controller.replacementPopover == nil)
        #expect(footer.replacements.isHidden && !footer.hasReplacementSuggestions)
    }

    @Test func 別の会議へ切り替えると要判断の一覧を閉じる() async throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let suite = "ReplacementSuggestionAppTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = session(root)
        let controller = TranscriptWindowController(shouldReduceMotion: { true }, minutesDefaults: defaults, textDefaults: defaults)
        let window = try #require(controller.window)
        window.setFrameAutosaveName("")
        window.setFrameOrigin(NSPoint(x: 20000, y: 20000)); window.orderFront(nil)
        defer { window.orderOut(nil) }
        let request = try await submit(session)
        try suggest(session, request, misheard: "ハッシュアップ", correct: "ハッシュマップ")
        controller.apply(session.snapshot)
        window.contentView?.layoutSubtreeIfNeeded()
        controller.compactFooter.replacements.callback?()
        #expect(controller.replacementPopover?.isShown == true)
        controller.apply(SessionSnapshot())
        #expect(controller.replacementPopover == nil)
        #expect(controller.compactFooter.replacements.isHidden && !controller.compactFooter.hasReplacementSuggestions)
    }
}
}
