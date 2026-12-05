import AppKit
import Foundation
import Testing
import KikigakiCore
import KikigakiAIIO
@testable import Kikigaki
@testable import KikigakiCLI

extension AppKitTests {
@Suite(.serialized) @MainActor struct ReplacementSuggestionAppTests {
    private func session(_ root: URL, enabled: Bool = true) -> MeetingSession {
        let fake = FakeHerdr()
        let store = AIRecordStore(directory: root, makeHerdr: { AIHerdr(run: { try await fake.run($0, $1) }) })
        var configured = ResolvedConfig(config: KikigakiConfig(), home: root)
        configured.aiProfiles = [ResolvedAIConfig(config: AIConfig(command: "/bin/echo", cwd: root.path,
            suggestReplacements: enabled), home: root)]
        let session = MeetingSession(testingRecordingAt: root.appendingPathComponent("meeting.md"),
            config: configured, aiStore: store, recordedSamples: 16000, diarizationEnabled: true)
        session.publishForTesting(tokens: [.init(text: "ハッシュアップで持てば。", phraseId: 0, start: 0, end: 0.3),
                                          .init(text: "時期リリースで。", phraseId: 1, start: 0.5, end: 0.8)],
            speakers: [0, 2], elapsed: 1)
        return session
    }
    private func submit(_ session: MeetingSession) async throws -> AIRequest {
        session.submitAI(question: "議事録を更新", full: false, parent: nil, helper: URL(fileURLWithPath: "/bin/echo"), trigger: nil)
        if let task = session.submissionTaskForTesting { await task.value }
        return try #require(session.aiRecord?.controller.conversation.questions.last?.request)
    }
    private func suggest(_ session: MeetingSession, _ request: AIRequest, misheard: String, correct: String) throws {
        let lines = TranscriptRenderer.lines(session.snapshot.utterances, names: session.snapshot.names,
                                              timeline: session.snapshot.timeline)
        let p = request.envelope.participant
        let evidence = try #require(lines.first) + "\nキーで引く話なので聞き違い"
        _ = try ReturnCommand(["replacement", "--session", p.sessionPath, "--request", request.id.uuidString,
            "--token", p.requestToken, "--misheard", misheard, "--correct", correct])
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
        list.onDecide = { decided.append("\($0) \($1.rawValue)") }
        list.update([suggestion], editable: true)
        list.frame = NSRect(x: 0, y: 0, width: 560, height: list.height(for: 560)); list.layoutSubtreeIfNeeded()
        #expect(list.displayedLines == ["ハッシュアップ → ハッシュマップ [登録][この会議だけ][却下]"])
        #expect(list.height(for: 560) == 48)
        // 3つの決定は右端の1本のカプセルに、左から「登録」「この会議だけ」「却下」の順で隙間なく並ぶ
        let capsule = try #require(list.decisionCapsules.first)
        #expect(!capsule.isHidden && capsule.frame.maxX == 560)
        #expect(capsule.segments.map(\.title) == ["登録", "この会議だけ", "却下"])
        #expect(zip(capsule.segments, capsule.segments.dropFirst()).allSatisfy { $0.frame.maxX == $1.frame.minX })
        #expect(capsule.segments.last?.frame.maxX == capsule.bounds.width)
        #expect(capsule.segments.map(\.toolTip) == AIDecisionCapsule.tips)
        // 決めると次の提案が同じ位置へ詰まるので、ダブルクリックの2回目を受けない
        #expect(capsule.segments.filter { !$0.ignoresMultiClick }.isEmpty)
        // 時刻の列は置かない。根拠の時刻と発言は語の組のツールチップで読む
        #expect(list.subviews.compactMap { $0 as? NSTextField }.allSatisfy { $0.isHidden || !$0.stringValue.contains(":") })
        let pair = try #require(list.pairViews.first)
        #expect(pair.toolTip?.contains("キーで引く話なので聞き違い") == true)
        // 返事の下では返事の行へ移る先が無いので、語の組は押せず、読み上げでも文字として扱う
        #expect(!pair.isEnabled && pair.frame.minX == -AIReplacementPair.inset)
        #expect(pair.accessibilityRole() == .staticText)
        // 狭いウィンドウで文字を拡大すると、カプセルを語の組の下へ回し、語の組を潰さない
        list.setTextScale(2)
        let narrow: CGFloat = 296
        #expect(abs(list.height(for: narrow) - (20 + 52) * 2) < 0.001)
        list.frame = NSRect(x: 0, y: 0, width: narrow, height: list.height(for: narrow)); list.layoutSubtreeIfNeeded()
        // 語の組は行の幅いっぱいを使い、収まらない分だけ末尾を省く
        #expect(pair.frame.maxX == min(narrow, pair.frame.minX + pair.intrinsicContentSize.width))
        #expect(capsule.frame.minX == 0 && capsule.frame.minY >= pair.frame.maxY)
        // カプセルが行の幅に収まらない分は、カプセルだけ倍率を下げて「却下」を右端で切らない
        #expect(capsule.frame.maxX <= narrow && capsule.scale < 2)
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
        list.setTextScale(1.5)
        #expect(list.height(for: 560) == 72)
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
        controller.onDecideReplacement = { decided.append("\($0) \($1.rawValue)") }
        footer.onSelect = { selected.append($0) }
        footer.replacements.callback?()
        let popover = try #require(controller.replacementPopover)
        #expect(popover.isShown)
        #expect(popover.list.headingText == "辞書の提案")
        // 長い語で末尾が省かれても、ツールチップで正しい語まで確かめられる
        #expect(popover.list.pairViews.compactMap(\.toolTip).contains { $0.hasPrefix("ハッシュアップ → ハッシュマップ\n") })
        #expect(popover.list.displayedLines == ["ハッシュアップ → ハッシュマップ [登録][この会議だけ][却下]",
                                                "時期リリース → 次期リリース [登録][この会議だけ][却下]"])
        // 幅440ptで語の組を省かずに出し、カプセルを右端で切らない。返事の行へ移れる語の組は押せる
        for (pair, capsule) in zip(popover.list.pairViews, popover.list.decisionCapsules) {
            #expect(pair.isEnabled && pair.accessibilityRole() == .button && pair.frame.width == pair.intrinsicContentSize.width)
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
        // 要返答・警告・議事録が並ぶ420ptでは、手動の行に137ptを残せないので「…」から開く
        let narrow = controller.windowWillResize(window, to: NSSize(width: 420, height: 600))
        window.setFrame(NSRect(origin: window.frame.origin, size: narrow), display: false)
        footer.confirmation.isHidden = false; footer.warning.isHidden = false; footer.minutesNotice.isHidden = false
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
