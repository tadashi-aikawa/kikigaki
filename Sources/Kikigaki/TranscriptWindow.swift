import AppKit
import KikigakiCore

@MainActor
final class TranscriptWindowController: NSWindowController, NSSearchFieldDelegate, NSMenuItemValidation, NSWindowDelegate {
    var onRename: ((Int, String) -> Void)?
    /// 「辞書に登録…」の確定。聞き違いと正しい語を渡し、書けなければ理由を投げる。仕様は docs/replacement-dictionary.md
    /// 聞き違い・正しい語・登録先・シートで見せたプロジェクトの辞書
    var onRegisterReplacement: ((String, String, ReplacementDictionaryTarget, URL?) throws -> Void)?
    /// 登録のシートで正しい語の候補に出す、辞書の正しい語
    var dictionaryWords: [String] = []
    /// 表示中の会議のプロジェクトの辞書。あれば登録のシートで登録先を選べる
    var projectDictionaryURL: URL?
    /// AIの置換辞書の提案への「登録」「却下」。イベントIDと決定と、提案のうち登録する部分を渡す。
    /// 仕様は docs/ai-participant.md の「置換辞書の提案」
    var onDecideReplacement: ((String, AIReplacementSuggestion.Decision, ReplacementPair) -> Void)?
    /// 提案の「語を打ち直して登録…」の確定。イベントID・打った組・登録先・シートで見せたプロジェクトの辞書。書けなければ理由を投げる
    var onRegisterSuggestion: ((String, ReplacementPair, ReplacementDictionaryTarget, URL?) throws -> Void)?
    /// 提案のうち登録する部分。返事の下と「要判断」の一覧で共有する
    private let replacementSelections = AIReplacementSelections()
    /// 「要判断」の一覧の「すべてこの会議だけ」。クリックした時点で一覧に並んでいた提案のイベントIDを渡す
    var onDecideMeetingOnly: (([String]) -> Void)?
    var onSubmitTyped: ((String, [TypedImageDraft]) -> Bool)?
    let typedEntry = TypedEntryField()
    var onStartStop: (() -> Void)?
    /// 録音していないときに音声ファイルを落とした。仕様は docs/audio-file.md
    var onDropAudioFile: ((URL) -> Void)?
    private(set) var audioFileDrop: AudioFileDropView?
    var onPauseResume: (() -> Void)?
    var onCopy: (() -> Void)?
    var onOpenMarkdown: (() -> Void)?
    var onSpeakerMappingChange: ((Int, Int?) -> Void)?
    var onAskAI: ((UUID?) -> Void)?
    var onResolveAI: ((UUID) -> Void)?
    var onScheduleAI: (() -> Void)?
    var onStopScheduleAI: (() -> Void)?
    var onFireScheduleAI: (() -> Void)?
    var onSendManualDraft: (() -> Void)?
    /// 発言の行の再生。元の音声を開けなかった理由をヘッダーへ1行出す
    let player = UtterancePlayer()
    var onPlaybackFailure: ((String) -> Void)?
    let compactFooter = AICompactFooter()
    let speakerRevealBanner = SpeakerRevealBanner()
    private struct PendingSpeakerReveals {
        let id: UUID
        var reveals: [SpeakerReveal]
        let timer: Timer
    }
    private var pendingSpeakerReveals: [PendingSpeakerReveals] = []
    let recordingRange = Washi.label(size: 11, color: Washi.muted)
    var onOpenAIPane: (() -> Void)?
    var onCaptureScreen: (() -> Void)?
    /// ヘッダーの画面のメニューで選んだ対象。nilは「撮らない」。
    var onSelectScreen: ((ScreenDisplay?) -> Void)?
    /// メニューを開いた時点でつながっているディスプレイ。検証で差し替える。
    var connectedScreenDisplays: () -> [ScreenDisplay] = { ScreenDisplay.connected() }
    /// 開いている画面のメニューに並べたディスプレイ。項目のtagはこの添字。
    private var screenMenuDisplays: [ScreenDisplay] = []
    var onCancelAI: ((UUID) -> Void)?
    /// 失敗した依頼を送り直す。元requestを渡し、送信文・宛先・親・作業許可を戻したシートを開く。
    var onResendAI: ((UUID) -> Void)?
    var onRecreateAI: (() -> Void)?
    var onRetrySave: (() -> Void)?
    var aiRows: [String: any AITimelineRowView] = [:]
    private var microphoneRows: [UUID: MicrophoneSwitchRow] = [:]
    private var aiProgress: [UUID: AIProgress] = [:]
    private let speakerButton = SpeakerCountButton(title: "話者…", target: nil, action: nil)
    private var speakerSettingsPopover: SpeakerSettingsPopover?
    var onAudioExclusionChange: ((AudioExclusion) -> Void)?
    private let startStopButton = WashiActionButton()
    private var startStopWidth: NSLayoutConstraint?
    private var pauseWidth: NSLayoutConstraint?
    private(set) var headerControls: NSStackView?
    private var minutesHeader: NSView?
    let pauseButton = WashiActionButton()
    private let openButton = HoverButton()
    let minutesButton = MinutesToggleButton(title: "議事録", target: nil, action: nil)
    private(set) var minutesSplit: MinutesSplitView!
    private var minutesStore: MinutesStore?
    var onMinutesVisibility: ((Bool) -> Void)?
    var onSelectMinutes: ((String?) throws -> Void)?
    private var waitingMinutesPath: String?
    private let latestButton = HoverButton(title: "最新の発言へ ↓", target: nil, action: nil)
    private var transcriptBottom: NSLayoutConstraint?
    let statusChip = RecordingStatusChip()
    let messageLabel = NSTextField(wrappingLabelWithString: "")
    private var handoffNotice: (text: String, failed: Bool)?
    private var noticeDismissal: DispatchWorkItem?
    private var copyRequested = false
    private let emptyView = NSStackView()
    private let emptyLabel = Washi.label(size: 13, color: Washi.muted)
    private var renamePopover: SpeakerPopover?
    let tentativeRow = TranscriptRow(tentative: true)
    let avatars: AvatarStore
    let shouldReduceMotion: () -> Bool
    // 話者での絞り込み。TranscriptWindowFilter.swift も読む。表示だけを絞り、会議ごとに解除から始める
    enum FilterRowKey: Hashable { case utterance(RowID), ai(String), microphone(UUID) }
    var filterSelection: Set<TranscriptFilter.Subject> = []
    /// 「ほかの発言N件」を押して開いた行。絞り込みを変えると閉じる。
    var filterExpanded: Set<FilterRowKey> = []
    var gapRows: [FilterRowKey: TranscriptFilterGapRow] = [:]
    let filterButton = HoverButton()
    /// 画面の記録の状態と対象。ヘッダーの絞り込みの右に置き、録音中と一時停止中だけ出す。
    let screenButton = ScreenTargetButton()
    private let headerSpacer = NSView()
    let filterBar = TranscriptFilterBar()
    var filterPopover: TranscriptFilterPopover?
    /// フッターの「辞書」から開く提案の一覧。開いている間は会議の更新に追従する
    var replacementPopover: AIReplacementPopover?
    // ここから下は TranscriptWindowSearch.swift の検索も読む。extension には保存プロパティを
    // 置けないため、検索の状態もこの本体で持つ
    let scrollView = NSScrollView()
    let transcriptDocument = TranscriptDocument()
    var snapshot = SessionSnapshot()
    let searchField = NSSearchField()
    let searchCount = Washi.label(color: Washi.muted)
    let searchBar = NSStackView()
    let searchPrevious = HoverButton(title: "↑", target: nil, action: nil)
    let searchNext = HoverButton(title: "↓", target: nil, action: nil)
    var searchOpen = false
    var searchHits: [SearchHit] = []
    var currentHit: Int?
    // 開始時刻が重複しても落とさず、同時刻の出現順で別ビューとして扱う。
    struct RowKey: Hashable { let kind: Utterance.Kind; let start: Double }
    struct RowID: Hashable { let kind: Utterance.Kind; let start: Double; let occurrence: Int }
    var rows: [RowID: TranscriptRow] = [:]
    // 画像レーン。TranscriptWindowScreenLane.swift も読む。割り当ては毎回導き、ここには表示の状態だけを持つ
    /// 「+N枚」を押して開いた画像のパス。会議が変わると閉じる。
    var screenLaneExpanded: Set<String> = []
    /// 境目のドラッグを始めた時点のレーンの幅。ドラッグの間だけ持つ。
    var screenLaneDragStart: CGFloat?
    /// 「+N枚」「畳む」を押した並べ直しの間だけ真。レーンの枠を伸び縮みさせる。
    var screenLaneAnimates = false
    /// 伸び縮みしているレーン。1コマごとに進め、文書を1回だけ並べ直す。
    var screenLaneTransitions: [ScreenLaneView] = []
    var screenLaneTimer: Timer?
    /// 末尾の「畳む」で畳んでいる間、トレイの下端を合わせる画面上の位置と、そのトレイの画像のパス。
    /// 押した末尾の行も持ち、伸び縮みの間はそのいまの下端を合わせる。消え終えたら畳んだ頭のトレイへ引き継ぐ。
    var screenLaneEndAnchor: (paths: Set<String>, bottom: CGFloat, pressed: ScreenLaneFoldButton)?
    /// 伸び縮みの時刻。テストは差し替えて任意の時点を再現する。
    var screenLaneClock: () -> CFTimeInterval = { CACurrentMediaTime() }
    /// 後ろに発言がまだ無い画面を、聞き取り中の行が無いときに出す末尾の行。
    let screenLaneTrailing = ScreenLaneRow()
    /// Quick Lookへ渡す会議の全画像。パネルのデータ源とデリゲートはこのオブジェクトで、コントローラー自身は渡さない。
    let screenPreview = ScreenPreviewSource()
    /// Quick Lookのパネルを出す。テストはパネルを出さずに差し替える。
    var presentScreenPreview: () -> Void = { QLPreviewPanelPresenter.present() }
    static let textScaleDefaultsKey = "KikigakiTranscriptTextPercent"
    private let textDefaults: UserDefaults
    private(set) var textScale: TranscriptTextScale

    init(shouldReduceMotion: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }, minutesDefaults: UserDefaults = .standard, textDefaults: UserDefaults = .standard, avatars: AvatarStore? = nil) {
        self.shouldReduceMotion = shouldReduceMotion
        self.avatars = avatars ?? AvatarStore()
        self.textDefaults = textDefaults
        textScale = TranscriptTextScale(savedValue: textDefaults.object(forKey: Self.textScaleDefaultsKey))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 578),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "KIKIGAKI"
        window.appearance = NSAppearance(named: .aqua)
        window.backgroundColor = Washi.shade
        window.isReleasedWhenClosed = false
        // 会議中は会議アプリが前面で、このウィンドウは横で見るだけのことが多い。
        // 時刻の経過などのツールチップを、その間も出す。置換した箇所の元の文字は自前の吹き出しで出す(TranscriptBodyText)
        window.allowsToolTipsWhenApplicationIsInactive = true
        window.minSize = NSSize(width: 420, height: 460)
        window.center()
        window.setFrameAutosaveName("KikigakiTranscript")
        super.init(window: window)
        window.delegate = self
        minutesSplit = MinutesSplitView(left: buildContent(), defaults: minutesDefaults)
        window.contentView = minutesSplit
        // 帯の出入りで表示域の高さが変わっても、末尾追従と読んでいる行を維持する。
        let keepReadingPosition = { [weak self] in
            guard let self else { return }
            let anchor = self.transcriptDocument.anchor()
            self.window?.contentView?.layoutSubtreeIfNeeded()
            self.transcriptDocument.reflow(anchor: anchor)
            self.scrolled()
        }
        speakerRevealBanner.onChange = keepReadingPosition
        filterBar.onHeightChange = keepReadingPosition
        filterBar.onRemove = { [weak self] subject in
            guard let self else { return }
            setFilter(filterSelection.subtracting([subject]))
        }
        if let minutesHeader {
            // 閉じている間の議事録ペインは高さ0になる。通知の行の圧縮抵抗(750)より強く縛ると、
            // 会話ヘッダーまで引きずられて通知の行が潰れる。
            let height = minutesSplit.preview.headerBar.heightAnchor.constraint(equalTo: minutesHeader.heightAnchor)
            height.priority = .defaultHigh - 1
            height.isActive = true
        }
        minutesSplit.onLayout = { [weak self] in
            guard let self else { return }; self.updateHeader(width: self.minutesSplit.left.frame.width)
            self.applyScreenLaneWidth()
        }
        transcriptDocument.onLaneDrag = { [weak self] in self?.dragScreenLane($0) }
        minutesSplit.onVisibility = { [weak self] _ in self?.refreshMinutes() }
        // 見えていないウィンドウや視差効果を減らす設定では、開閉を一瞬で切り替える。
        minutesSplit.animates = { [weak self] in
            guard let self, self.window?.isVisible == true, self.window?.inLiveResize != true else { return false }
            return !self.shouldReduceMotion()
        }
        minutesSplit.preview.onSelect = { [weak self] path in try self?.onSelectMinutes?(path) }
        minutesSplit.restore()
        tentativeRow.setTextScale(CGFloat(textScale.multiplier))
        minutesSplit.preview.setTextScale(CGFloat(textScale.multiplier))
        updateHeader(width: minutesSplit.left.frame.width)
        player.onChange = { [weak self] in self?.refreshPlayback() }
        self.avatars.onChange = { [weak self] in
            guard let self else { return }
            for row in rows.values { row.updateAvatar(speakers: snapshot.speakers, store: self.avatars, editable: snapshot.canShare) }
            for row in aiRows.values { (row as? AIReplyRow)?.updateAvatar(store: self.avatars) }
            renamePopover?.refreshAvatars()
            updateFilterControls()
        }
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification,
                                               object: scrollView.contentView)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(motionChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    }
    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// グローバルキーで最前面の固定を切り替える。仕様は docs/transcript-window.md の「最前面への固定」
    /// - 固定したとき: 閉じた・最小化した・裏に隠れたウィンドウも前に出す。押した瞬間に書き起こしを見られるようにする
    ///   - KIKIGAKIを前面のアプリにしない。キーの入力先は押す前のアプリのまま
    /// - 解除したとき: ウィンドウは動かさない
    func togglePinFromHotkey() {
        guard compactFooter.togglePin(), let window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.orderFrontRegardless()
        refreshMinutes()
    }

    func show() {
        // 初回表示でAppKitは初期first responder(既定はcontentView)からキービューループの先頭を選ぶ。
        // 待機中は手入力欄が無効なため、議事録のパス欄が先頭になり、ただ開いただけでカーソルが入る。
        // initialFirstResponderの差し替えではなく、この表示で移った場合だけ外す。すでに利用者が
        // どこかへ置いていた焦点は動かさない。
        let previous = window?.firstResponder
        window?.makeKeyAndOrderFront(nil)
        if let window, window.firstResponder !== previous,
           let editor = minutesSplit.preview.pathField.currentEditor(), window.firstResponder === editor {
            window.makeFirstResponder(nil)
        }
        refreshMinutes(); NSApp.activate(ignoringOtherApps: true)
    }

    func connectMinutes(_ store: MinutesStore?, waitingPath: String? = nil) {
        if minutesStore !== store {
            minutesSplit.preview.resetContext()
            minutesStore?.isVisible = false; minutesStore?.onPreviewChange = nil
            minutesStore = store
            store?.onPreviewChange = { [weak self] in self?.refreshMinutes() }
        }
        waitingMinutesPath = waitingPath; refreshMinutes()
    }
    private func refreshMinutes() {
        guard let minutesSplit else { return }
        let visible = minutesSplit.isPreviewVisible
        minutesStore?.isVisible = visible && window?.isVisible == true
        minutesSplit.preview.update(path: minutesStore?.state.minutesPath ?? (minutesStore == nil ? waitingMinutesPath : nil),
            source: minutesStore?.state.targetSource, active: visible && window?.isVisible == true, warning: minutesStore?.warning,
            boardHeading: minutesStore?.state.boardHeading)
        // ペインを閉じている間のAIの議事録の通知は、ボタンの朱の点で知らせる。開くと消える。
        let unseen = minutesStore?.hasUnseenMinutes == true
        minutesButton.hasUnseen = unseen
        minutesButton.toolTip = visible ? "議事録を隠す" : "議事録を表示"
        minutesButton.setAccessibilityLabel((unseen ? "議事録あり。" : "") + (minutesButton.toolTip ?? ""))
        minutesButton.setAccessibilityValue(visible ? "ON" : "OFF")
        minutesButton.isOn = visible
        placeMinutesButton(visible: visible)
        onMinutesVisibility?(visible)
    }
    /// 開閉ボタンはいつもウィンドウの右上に置く。閉じている間は会話ヘッダーの右端、開いている間は議事録ペインの右端。
    private func placeMinutesButton(visible: Bool) {
        guard let controls = headerControls else { return }
        if visible {
            guard minutesButton.superview !== minutesSplit.preview.headerBar else { return }
            minutesSplit.preview.placeToggle(minutesButton, centerYWith: controls)
        } else {
            guard minutesButton.superview !== controls else { return }
            minutesSplit.preview.placeToggle(nil)
            minutesButton.removeFromSuperview(); controls.addArrangedSubview(minutesButton)
        }
    }
    @objc func toggleMinutes() { minutesSplit.setVisible(!minutesSplit.isPreviewVisible) }
    /// 開始シートで議事録を指定したときだけ使う。隠れていれば開き、開いていればそのまま。
    func showMinutes() { minutesSplit.setVisible(true) }
    func windowWillClose(_ notification: Notification) {
        minutesSplit.preview.stop(); minutesStore?.isVisible = false
        cancelPendingSpeakerReveals()
        speakerRevealBanner.clear()
        rows.values.forEach { $0.stopAnimations() }
    }
    func windowDidChangeScreen(_ notification: Notification) { minutesSplit.fitWindow() }
    func windowDidExitFullScreen(_ notification: Notification) { minutesSplit.fitWindow() }
    func windowDidEndLiveResize(_ notification: Notification) { minutesSplit.fitWindow() }
    func windowDidDeminiaturize(_ notification: Notification) { refreshMinutes() }

    func apply(_ value: SessionSnapshot) {
        let previous = snapshot
        snapshot = value
        // 新しい録音を始めたら止める。鳴らした声をマイクが拾わないようにするため
        if previous.playbackAudioURL != value.playbackAudioURL { player.stop() }
        // 仮の話者名の行しか無くても台帳画像を先読みし、割当時に共有ストアから使えるようにする。
        if previous.speakers != value.speakers {
            for speaker in value.speakers { _ = avatars.image(for: speaker.avatar) }
        }
        compactFooter.update(value, reduceMotion: shouldReduceMotion())
        screenButton.update(value.screenControl)
        if previous.ai?.conversation?.meetingID != value.ai?.conversation?.meetingID {
            replacementPopover?.close(); replacementPopover = nil
        } else if replacementPopover?.isShown == true {
            updateReplacementList()
        }
        // 音声ファイルの会議は当日とは限らないので、保存後は日付を添える。
        // 書き起こし中は状態の札が位置と長さで伸びるので添えない。添えると狭い幅で札が押し縮められた。
        let date = value.state == .idle ? value.audioFile.map { _ in AudioFile.datePrefix(value.timeline.startedAt) } ?? "" : ""
        recordingRange.stringValue = value.markdownURL == nil ? "" : date + value.timeline.clock(at: 0) + "〜"
            + (value.state == .idle ? value.timeline.clock(at: value.elapsed) : "")
        typedEntry.update(enabled: value.canSubmitTyped,
                          resetDraft: value.state == .preparing && previous.state != .preparing)
        transcriptBottom?.constant = value.ai == nil ? 0 : -34
        // 依頼の送信と編集の開始でだけ、議事録の更新強調の基準を今の本文へ置き直す。
        let highlightBaseline = value.ai?.minutesHighlightRevision ?? 0
        if highlightBaseline > 0, highlightBaseline != (previous.ai?.minutesHighlightRevision ?? 0) {
            minutesSplit?.preview.markUpdateBaseline()
        }
        if previous.state != value.state || previous.timeline.startedAt != value.timeline.startedAt { clearHandoffNotice() }
        if copyRequested || previous.handoffMessage != value.handoffMessage || previous.handoffFailed != value.handoffFailed {
            clearHandoffNotice()
            if let text = value.handoffMessage, !text.isEmpty {
                handoffNotice = (text, value.handoffFailed)
                if !value.handoffFailed {
                    let dismissal = DispatchWorkItem { [weak self] in
                        self?.handoffNotice = nil
                        self?.updateRangeLabel()
                    }
                    noticeDismissal = dismissal
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: dismissal)
                }
            }
        }
        if value.state == .preparing || previous.timeline.startedAt != value.timeline.startedAt { renamePopover?.close() }
        if (value.state == .preparing && previous.state != .preparing) || previous.timeline.startedAt != value.timeline.startedAt {
            resetFilter()
        }
        startStopButton.isEnabled = value.state.canStart || value.state.canStop
        pauseButton.isEnabled = value.canPauseOrResume
        // 音声ファイルの書き起こしは止めて待つものがないので、一時停止を出さない。
        pauseButton.isHidden = value.state == .idle || value.transcribingFile
        openButton.isHidden = !(value.state == .idle && value.saved)
        statusChip.update(value, reduceMotion: shouldReduceMotion())
        let message = value.headerMessage
        messageLabel.stringValue = message.text
        messageLabel.isHidden = message.text.isEmpty
        messageLabel.textColor = message.isError ? Washi.red : Washi.muted
        speakerButton.update(snapshot: value)
        updateHeader(width: minutesSplit.left.frame.width)
        speakerSettingsPopover?.update(snapshot: value)
        updateRangeLabel()
        emptyView.isHidden = !value.utterances.isEmpty || !value.microphoneSwitches.isEmpty || value.tentativeText != nil || !(value.ai?.conversation?.questions.isEmpty ?? true)
        emptyLabel.stringValue = value.state == .idle ? "録音を開始すると、会話がここに表示されます。" : "発言を待っています…"
        reconcilePendingSpeakerReveals(previous: previous)
        updateRows(previous: previous)
        updateFilterControls()
        refreshSearch(reset: previous.timeline.startedAt != value.timeline.startedAt, reveal: false)
        showSpeakerReveals(previous: previous)
    }

    private func showSpeakerReveals(previous: SessionSnapshot) {
        guard previous.timeline.startedAt == snapshot.timeline.startedAt,
              snapshot.ai?.readOnly != true else {
            speakerRevealBanner.clear()
            rows.values.forEach { $0.stopSpeakerReveal() }
            return
        }
        guard snapshot.canSubmitTyped else { return }
        let previousIDs = Set(previous.speakerReveals.map(\.id))
        let now = Date()
        let reveals = snapshot.speakerReveals.filter {
            !previousIDs.contains($0.id) && now.timeIntervalSince($0.receivedAt) < 3
                && snapshot.names.name(for: $0.slot) == $0.name
                && snapshot.names.attributions[$0.slot]?.event.eventID == $0.id
        }
        guard !reveals.isEmpty else { return }
        if shouldReduceMotion() {
            speakerRevealBanner.enqueue(reveals, reduceMotion: true)
            return
        }
        // 行が画面外でも同じ5秒後に帯を出す。同時に決まった枠は一度に停止させる。
        let batchID = UUID()
        let timer = Timer(timeInterval: SpeakerRevealCoin.duration, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.finishPendingSpeakerReveals(id: batchID) }
        }
        pendingSpeakerReveals.append(.init(id: batchID, reveals: reveals, timer: timer))
        guard window?.isVisible == true else {
            RunLoop.main.add(timer, forMode: .common)
            return
        }
        let visible = scrollView.contentView.bounds
        // 絞り込みで畳んだ行の枠は古いまま残るので、表示中の行だけで判定する。
        let displayed = Set(transcriptDocument.rows.map { ObjectIdentifier($0) })
        var occurrences: [RowKey: Int] = [:]
        for utterance in snapshot.utterances {
            let key = RowKey(kind: utterance.kind, start: utterance.start)
            let occurrence = occurrences[key, default: 0]
            occurrences[key] = occurrence + 1
            guard utterance.kind == .voice, let reveal = reveals.first(where: { $0.slot == utterance.speaker }) else { continue }
            let id = RowID(kind: utterance.kind, start: utterance.start, occurrence: occurrence)
            guard let row = rows[id], displayed.contains(ObjectIdentifier(row)), row.frame.intersects(visible) else { continue }
            row.revealSpeaker(reveal, animated: !shouldReduceMotion())
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private func finishPendingSpeakerReveals(id: UUID) {
        guard let index = pendingSpeakerReveals.firstIndex(where: { $0.id == id }) else { return }
        let batch = pendingSpeakerReveals.remove(at: index)
        batch.timer.invalidate()
        let ids = Set(batch.reveals.map(\.id))
        for row in rows.values where row.activeSpeakerRevealID.map(ids.contains) == true {
            if shouldReduceMotion() { row.stopSpeakerReveal() }
            else { row.finishSpeakerReveal() }
        }
        speakerRevealBanner.enqueue(batch.reveals, reduceMotion: shouldReduceMotion())
    }

    private func cancelPendingSpeakerReveals() {
        pendingSpeakerReveals.forEach { $0.timer.invalidate() }
        pendingSpeakerReveals.removeAll()
        rows.values.forEach { $0.stopSpeakerReveal() }
    }

    deinit {
        pendingSpeakerReveals.forEach { $0.timer.invalidate() }
        // 繰り返しのタイマーはRunLoopが持ち続ける。弱参照で何もしなくなっても、止めないと残る。
        screenLaneTimer?.invalidate()
    }

    private func reconcilePendingSpeakerReveals(previous: SessionSnapshot) {
        guard previous.timeline.startedAt == snapshot.timeline.startedAt,
              snapshot.canSubmitTyped, snapshot.ai?.readOnly != true else {
            cancelPendingSpeakerReveals()
            speakerRevealBanner.clear()
            return
        }
        // 人の確認・改名・統合・推定し直しで由来が消えた枠は、古い答えを後から出さない。
        let names = snapshot.names
        let isValid = { (reveal: SpeakerReveal) in
            names.name(for: reveal.slot) == reveal.name && names.attributions[reveal.slot]?.event.eventID == reveal.id
        }
        for index in pendingSpeakerReveals.indices {
            pendingSpeakerReveals[index].reveals.removeAll { !isValid($0) }
        }
        speakerRevealBanner.prune(keeping: isValid)
        let ids = Set(pendingSpeakerReveals.flatMap { $0.reveals.map(\.id) })
        for row in rows.values where row.activeSpeakerRevealID.map({ !ids.contains($0) }) == true {
            row.stopSpeakerReveal()
        }
        pendingSpeakerReveals.removeAll { batch in
            guard batch.reveals.isEmpty else { return false }
            batch.timer.invalidate()
            return true
        }
    }

    /// 画面の外から届いた指定を断る1行。会話の受け渡しの知らせと同じ枠へ出し、4秒で消す。
    /// 状態が変わるまで残すと、録音を止めた後も断り文句が居座る。
    func showNotice(_ text: String) {
        clearHandoffNotice()
        handoffNotice = (text, false)
        let dismissal = DispatchWorkItem { [weak self] in
            self?.handoffNotice = nil
            self?.updateRangeLabel()
        }
        noticeDismissal = dismissal
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: dismissal)
        updateRangeLabel()
    }
    /// いまヘッダーに出ている1行。
    var noticeText: String { messageLabel.isHidden ? "" : messageLabel.stringValue }

    private func clearHandoffNotice() {
        noticeDismissal?.cancel()
        noticeDismissal = nil
        handoffNotice = nil
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        // リサイズ前に固定幅を外す。事後だけだとAuto Layoutが旧ボタン幅で縮小を阻む。
        updateHeader(width: minutesSplit.isPreviewVisible ? min(minutesSplit.left.frame.width, frameSize.width - MinutesLayout.minimumRight - minutesSplit.dividerThickness) : frameSize.width)
        return frameSize
    }

    func windowDidResize(_ notification: Notification) {
        updateHeader(width: minutesSplit.left.frame.width)
        // 縦だけの変更は表示域の境界の通知が来ず、文書の幅も変わらない。載せる行をここで揃える。
        transcriptDocument.mountVisibleRows()
    }

    private func updateHeader(width: CGFloat) {
        // 境目の600ptは `fitRecordingRange` も使う
        let compact = width < 600
        minutesButton.showsTitle = !compact
        let value = snapshot
        // 開始は前の会議の表示中も朱の塗りにし、同じ操作を状態で別物に見せない。
        startStopButton.emphasis = value.state.canStart ? .primary : .accentOutline
        pauseButton.emphasis = .goldOutline
        // 音声ファイルの書き起こしの停止は中止で、保存しない。仕上げ中は「新しい録音」の代わりに「完了」を出す。
        let cancels = value.transcribingFile && value.state.canStop
        let title = value.reviewingFile ? "完了"
            : value.state == .idle && value.markdownURL != nil ? "新しい録音"
            : value.state.canStart ? value.state.startStopTitle : cancels ? "中止" : "停止"
        let icon = value.reviewingFile ? "checkmark" : value.state.canStart ? "record.circle" : cancels ? "xmark" : "stop.fill"
        symbol(startStopButton, name: icon, title: title, showTitle: !compact)
        symbol(pauseButton, name: value.state == .paused ? "play.fill" : "pause.fill",
               title: value.state.pauseResumeTitle, showTitle: !compact)
        // 最長ラベルでも左右に14pt以上を残し、開始/停止・一時停止/再開で幅を変えない。
        startStopWidth?.constant = compact ? 34 : 120
        pauseWidth?.constant = compact ? 34 : 120
        headerControls?.spacing = compact ? 6 : 8
        // 経過時間が長くてもボタンを押し出さない。省略時の実時刻はホバーでも読める。
        recordingRange.setContentCompressionResistancePriority(compact ? .defaultLow : .required, for: .horizontal)
        // 状態表示から外した保存後の録音の長さは、時刻帯のホバーで読めるようにする。
        recordingRange.toolTip = recordingRange.stringValue.isEmpty || value.state != .idle ? recordingRange.stringValue
            : "\(recordingRange.stringValue)(録音 \(TranscriptRenderer.elapsed(value.elapsed)))"
        fitRecordingRange(width: width)
        startStopButton.refreshStyle(); pauseButton.refreshStyle()
    }
    /// 画面の記録の操作が並ぶ録音中に収まらないときは、開始時刻から隠す。経過時間は録音の表示が出しているので、
    /// 開始時刻は録音の表示のツールチップへ移す。画面の操作が無いときは、これまでどおり中央を省いて残す
    /// 600pt未満でも隠す。600ptで一時停止と停止が文字付きに広がるので、収まるかだけで決めると、
    /// 599ptで出ていた開始時刻が600ptへ広げた途端に消える
    private func fitRecordingRange(width: CGFloat) {
        guard let controls = headerControls else { return }
        let views = controls.arrangedSubviews.filter { !$0.isHidden || $0 === recordingRange }
        let required = views.filter { $0 !== headerSpacer }.map(\.fittingSize.width).reduce(0, +)
            + controls.spacing * CGFloat(views.count - 1) + 24
        let hide = !screenButton.isHidden && !recordingRange.stringValue.isEmpty && (width < 600 || required > width)
        if recordingRange.isHidden != hide { recordingRange.isHidden = hide }
        let tip = hide ? "開始 \(recordingRange.stringValue)" : nil
        if statusChip.toolTip != tip { statusChip.toolTip = tip; statusChip.setAccessibilityHelp(tip) }
    }
    private func updateRangeLabel() {
        compactFooter.more.toolTip = handoffNotice?.text ?? "その他の操作"
        if let notice = handoffNotice {
            // コピー失敗の通知は自動で消えない。途中保存の失敗を隠さないよう先に並べる
            let warning = snapshot.interimSaveWarning
            messageLabel.stringValue = [warning, notice.text].compactMap { $0 }.joined(separator: " / ")
            messageLabel.textColor = notice.failed || warning != nil ? Washi.red : Washi.muted
            messageLabel.isHidden = false
        } else {
            let message = snapshot.headerMessage
            messageLabel.stringValue = message.text
            messageLabel.textColor = message.isError ? Washi.red : Washi.muted
            messageLabel.isHidden = messageLabel.stringValue.isEmpty
        }
    }

    /// 再生中の行をもう一度押すと止め、別の行を押すとその行へ切り替える。仕様は docs/utterance-playback.md
    private func togglePlayback(id: RowID, utterance: Utterance) {
        if player.playingID == AnyHashable(id) { return player.stop() }
        guard let url = snapshot.playbackAudioURL, let range = UtterancePlayback.range(for: utterance) else { return }
        do {
            try player.play(url: url, range: range, id: id)
        } catch {
            onPlaybackFailure?("音声を再生できません: \(url.lastPathComponent) (\(error.localizedDescription))")
        }
    }
    private func refreshPlayback() {
        for (id, row) in rows { row.updatePlayback(available: row.playbackAvailable, playing: player.playingID == AnyHashable(id)) }
    }

    /// 絞り込みの変更や区間を開いた時の並べ直し。行の内容は変わらないので点灯させない。
    func refreshRows(anchor: TranscriptDocument.Anchor? = nil) { updateRows(previous: snapshot, anchor: anchor) }

    private func updateRows(previous: SessionSnapshot, anchor preferred: TranscriptDocument.Anchor? = nil) {
        var anchor = preferred ?? transcriptDocument.anchor()
        let sameMeeting = previous.timeline.startedAt == snapshot.timeline.startedAt
        if !sameMeeting {
            // 別の会議へ移る行に、前の会議の返答到着の点灯を持ち越さない。
            for row in aiRows.values { (row as? AIReplyRow)?.stopArrival() }
            finishScreenLaneTransitions(reflow: false)
            rows.removeAll(); aiRows.removeAll(); aiProgress.removeAll(); microphoneRows.removeAll(); gapRows.removeAll()
            screenLaneExpanded.removeAll()
            anchor = .init(candidates: [], y: 0, atBottom: true)
        }
        var lane = screenLane()
        if lane.shown != minutesSplit.laneShown {
            minutesSplit.setLaneShown(lane.shown)
            window?.contentView?.layoutSubtreeIfNeeded()
        }
        // 幅は会話側の幅で決まるので、レーンの出入りでウィンドウを直した後に読む。
        lane.width = minutesSplit.laneWidth
        transcriptDocument.laneWidth = lane.width
        transcriptDocument.laneHasImages = lane.hasImages
        // AIの追加・状態変化も発話と同じ追従規則にする。上へスクロール中はanchor、
        // 検索中はfollowsBottomが末尾移動を抑え、読んでいる位置を保つ。
        // 位置はCoreの純関数が決める。AIはUtteranceにしないので併合結果へは混ぜない。
        // 世代と接続はその行を送った宛先のものを引く。選択中の宛先には依存させない。
        let ai = snapshot.ai
        var nextProgress: [UUID: AIProgress] = [:]
        if let ai {
            for question in ai.conversation?.questions ?? [] {
                let request = question.request
                nextProgress[request.id] = AIProgress(question: question, connection: ai.connection(for: request),
                    connectionGeneration: ai.generation(for: request), isUnconfirmed: ai.unconfirmed.contains(request.id),
                    report: ai.progressReports[request.id],
                    previous: aiProgress[request.id], isHistorical: ai.readOnly)
            }
        }
        aiProgress = nextProgress
        let items = AITimeline.items(conversation: ai?.conversation, utterances: snapshot.utterances,
                                     timeline: snapshot.timeline,
                                     generation: { ai?.generation(for: $0) },
                                     endedAt: snapshot.state == .idle ? snapshot.timeline.date(at: snapshot.elapsed) : nil)
        var attached: [Int: [AITimeline.Item]] = [:]
        for item in items { attached[item.slot, default: []].append(item) }
        let animated = sameMeeting && !shouldReduceMotion()
        var next: [RowID: TranscriptRow] = [:]
        var ordered: [FilterEntry] = []
        var rangeRows: [NSView] = []
        var occurrences: [RowKey: Int] = [:]
        var inserted: [TranscriptRow] = []
        var changed: [TranscriptRow] = []
        let microphoneEvents = snapshot.microphoneSwitches.sorted { $0.audioTime < $1.audioTime }
        var microphoneIndex = 0
        func appendMicrophoneEvents(through time: Double) {
            while microphoneIndex < microphoneEvents.count, microphoneEvents[microphoneIndex].audioTime <= time {
                let event = microphoneEvents[microphoneIndex]
                let row = microphoneRows[event.id] ?? MicrophoneSwitchRow(event)
                microphoneRows[event.id] = row
                ordered.append(FilterEntry(row: row, key: .microphone(event.id), subject: nil))
                microphoneIndex += 1
            }
        }
        func appendAI(_ item: AITimeline.Item) {
            ordered.append(FilterEntry(row: aiRowView(item), key: .ai(item.rowID), subject: .ai(item.participantName)))
        }
        for item in attached[-1, default: []] { appendAI(item) }
        for (index, utterance) in snapshot.utterances.enumerated() {
            // 画面の行の位置までのマイク切替を先に置く。画面の行の後ろに付くAIの行より前に出すため。
            appendMicrophoneEvents(through: utterance.start)
            guard utterance.kind != .screen else {
                // 画面の行は発言の列に出さず、レーンへ回す。AIの行と範囲の印は行の並びの添字で引くので、
                // 添字の対応だけを保つ。範囲の印は画面の行を候補にしないので、ここの行には付かない。
                for item in attached[index, default: []] { appendAI(item) }
                rangeRows.append(ordered.last?.row ?? screenLaneTrailing)
                continue
            }
            let key = RowKey(kind: utterance.kind, start: utterance.start)
            let occurrence = occurrences[key, default: 0]
            occurrences[key] = occurrence + 1
            let id = RowID(kind: utterance.kind, start: utterance.start, occurrence: occurrence)
            let row = rows[id] ?? TranscriptRow()
            row.setTextScale(CGFloat(textScale.multiplier))
            if rows[id] == nil { inserted.append(row) }
            if row.update(utterance, names: snapshot.names, timeline: snapshot.timeline) { changed.append(row) }
            row.updateConfirmation(unconfirmed: snapshot.unconfirmedRows.contains(index))
            row.updateAudioLevel(snapshot.audioLevels.indices.contains(index) ? snapshot.audioLevels[index] : nil)
            row.updateExclusion(snapshot.excludedRows.contains(index))
            row.updateAvatar(speakers: snapshot.speakers, store: avatars, editable: snapshot.canShare)
            row.onRename = { [weak self] slot, view in self?.showRename(slot: slot, relativeTo: view) }
            if row.onRegisterReplacement == nil {
                row.onRegisterReplacement = { [weak self] in self?.showReplacementRegistration(variant: $0) }
            }
            row.updatePlayback(available: snapshot.playbackAudioURL != nil && UtterancePlayback.isPlayable(utterance),
                               playing: player.playingID == AnyHashable(id))
            row.onPlay = { [weak self] in self?.togglePlayback(id: id, utterance: utterance) }
            configureLane(row.lane, row: row)
            row.updateLane(utterance.kind == .voice ? lane.items(lane.assignment.beside[index] ?? []) : [], width: lane.width,
                           animated: screenLaneAnimates)
            next[id] = row
            ordered.append(FilterEntry(row: row, key: .utterance(id), subject: TranscriptFilter.subject(for: utterance)))
            for item in attached[index, default: []] { appendAI(item) }
            rangeRows.append(ordered.last!.row)
        }
        appendMicrophoneEvents(through: .infinity)
        let microphoneIDs = Set(microphoneEvents.map(\.id))
        microphoneRows = microphoneRows.filter { microphoneIDs.contains($0.key) }
        var displayed = arrangeFiltered(ordered)
        // 聞き取り中の行には話者が無いので、絞り込み中は出さない。
        let trailing = lane.items(lane.assignment.trailing)
        configureLane(tentativeRow.lane, row: tentativeRow)
        if let tentative = snapshot.tentativeText, filterSelection.isEmpty {
            tentativeRow.updateTentative(tentative, replacements: snapshot.tentativeReplacements)
            tentativeRow.updateExclusion(snapshot.tentativeExcluded)
            // 後ろに発言がまだ無い画面は、いま話している発言の横に置く。確定すればその行へ移る。
            tentativeRow.updateLane(trailing, width: lane.width, animated: screenLaneAnimates)
            displayed.append(tentativeRow)
        } else if !trailing.isEmpty {
            // 次の発言がまだ無い。発言の列は空けたまま、末尾にレーンだけを出す。
            // 割り当て先の発言が無いので、絞り込み中も出す。
            tentativeRow.updateLane([], width: lane.width)
            configureLane(screenLaneTrailing.lane, row: screenLaneTrailing)
            screenLaneTrailing.lane.setTextScale(CGFloat(textScale.multiplier))
            screenLaneTrailing.lane.setLaneWidth(lane.width)
            screenLaneTrailing.lane.update(trailing, animated: screenLaneAnimates)
            displayed.append(screenLaneTrailing)
        }
        rows = next
        let rowIDs = Set(items.map(\.rowID))
        aiRows = aiRows.filter { rowIDs.contains($0.key) }
        transcriptDocument.setRows(displayed, anchor: anchor)
        transcriptDocument.setRangeBoundaries(ai?.rangeBoundaries ?? AIRangeBoundaries(),
            utteranceRows: rangeRows)
        for row in inserted {
            row.appear(animated: animated && snapshot.canSubmitTyped)
            // 停止時の再分割で開始位置が変わった行も、最終結果の変更として同時に点灯する。
            if snapshot.state == .idle && !previous.utterances.isEmpty { row.highlight(animated: animated) }
        }
        for row in changed { row.highlight(animated: animated) }
        scrolled()
    }

    private func buildContent() -> NSView {
        configure(startStopButton, #selector(startStopPressed))
        configure(pauseButton, #selector(pausePressed))
        configure(openButton, #selector(openPressed))
        configure(latestButton, #selector(latestPressed))
        configure(speakerButton, #selector(speakerPressed))
        speakerButton.setAccessibilityLabel("話者")
        // 固有の高さ38ptのままだとヘッダーが通知の無いときも56ptを超える。ほかのボタンと同じ32ptに揃える。
        speakerButton.heightAnchor.constraint(equalToConstant: 32).isActive = true
        configure(filterButton, #selector(filterPressed))
        filterButton.isBordered = false
        filterButton.widthAnchor.constraint(equalToConstant: 32).isActive = true
        filterButton.heightAnchor.constraint(equalToConstant: 32).isActive = true
        for button in [startStopButton, pauseButton] {
            button.isBordered = false
            button.heightAnchor.constraint(equalToConstant: 32).isActive = true
        }
        startStopWidth = startStopButton.widthAnchor.constraint(equalToConstant: 120)
        startStopWidth?.isActive = true
        pauseWidth = pauseButton.widthAnchor.constraint(equalToConstant: 120)
        pauseWidth?.isActive = true
        openButton.widthAnchor.constraint(equalToConstant: 34).isActive = true
        openButton.heightAnchor.constraint(equalToConstant: 32).isActive = true
        symbol(openButton, name: "doc.plaintext", title: "Markdownを開く")
        latestButton.isHidden = true
        latestButton.controlSize = .small
        messageLabel.font = .systemFont(ofSize: 12)
        messageLabel.maximumNumberOfLines = 3
        recordingRange.setContentCompressionResistancePriority(.required, for: .horizontal)
        recordingRange.lineBreakMode = .byTruncatingMiddle
        minutesButton.target = self; minutesButton.action = #selector(toggleMinutes)
        minutesButton.image = NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: "議事録")
        minutesButton.isBordered = false; minutesButton.refresh()
        minutesButton.heightAnchor.constraint(equalToConstant: 32).isActive = true
        let controls = row([Washi.logoView(size: 26), statusChip, recordingRange, speakerButton, filterButton, screenButton, headerSpacer, pauseButton, startStopButton, openButton, minutesButton], spacing: 8)
        headerControls = controls
        let header = column([controls, messageLabel], spacing: 8, inset: 12)
        minutesHeader = header
        Washi.surface(header)
        scrollView.documentView = transcriptDocument
        transcriptDocument.wantsLayer = true
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .noBorder
        scrollView.backgroundColor = Washi.paper
        transcriptDocument.autoresizingMask = [.width]
        let body = NSView()
        Washi.surface(body, color: Washi.paper)
        body.addSubview(scrollView)
        body.addSubview(emptyView)
        body.addSubview(latestButton)
        emptyView.orientation = .vertical
        emptyView.alignment = .centerX
        emptyView.spacing = 20
        emptyView.addArrangedSubview(Washi.logoView(size: 96))
        emptyView.addArrangedSubview(Washi.label("会話を、ここに書き留める。", size: 17))
        emptyView.addArrangedSubview(emptyLabel)
        for view in [scrollView, emptyView, latestButton] { view.translatesAutoresizingMaskIntoConstraints = false }
        let bottom = scrollView.bottomAnchor.constraint(equalTo: body.bottomAnchor)
        transcriptBottom = bottom
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: body.topAnchor), bottom,
            scrollView.leadingAnchor.constraint(equalTo: body.leadingAnchor), scrollView.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            emptyView.centerXAnchor.constraint(equalTo: body.centerXAnchor), emptyView.centerYAnchor.constraint(equalTo: body.centerYAnchor),
            latestButton.centerXAnchor.constraint(equalTo: body.centerXAnchor),
            latestButton.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: -10),
            body.heightAnchor.constraint(greaterThanOrEqualToConstant: 150)
        ])
        compactFooter.onSelect = { [weak self] id in
            guard let self, let view: NSView = aiRows[id] else { return }
            revealFilteredRow(.ai(id))
            // 画面外の行はサブビューに載っていないので、行自身ではなく文書側からスクロールする。
            transcriptDocument.scrollRowToVisible(view); scrolled()
        }
        compactFooter.automaticDestination.callback = { [weak self] in self?.showAutomaticMenu() }
        compactFooter.manualDestination.callback = { [weak self] in self?.askPressed() }
        compactFooter.manualSend.callback = { [weak self] in self?.onSendManualDraft?() }
        compactFooter.more.callback = { [weak self] in self?.showFooterMenu() }
        compactFooter.onShowReplacements = { [weak self] in self?.showReplacementList() }
        screenButton.callback = { [weak self] in self?.showScreenMenu() }
        let footer = compactFooter
        Washi.surface(footer)
        searchField.placeholderString = "会話を検索"
        searchField.setAccessibilityLabel("会話を検索")
        searchField.sendsSearchStringImmediately = true
        searchField.delegate = self
        searchField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        searchCount.widthAnchor.constraint(equalToConstant: 90).isActive = true
        configure(searchPrevious, #selector(findPrevious(_:)))
        configure(searchNext, #selector(findNext(_:)))
        searchPrevious.toolTip = "前を検索 (Shift+Return)"
        searchNext.toolTip = "次を検索 (Return)"
        searchPrevious.setAccessibilityLabel("前を検索")
        searchNext.setAccessibilityLabel("次を検索")
        let close = HoverButton(title: "完了", target: self, action: #selector(closeSearch(_:)))
        close.bezelStyle = .rounded
        searchBar.orientation = .horizontal
        searchBar.alignment = .centerY
        searchBar.spacing = 8
        searchBar.edgeInsets = NSEdgeInsets(top: 8, left: 16, bottom: 8, right: 16)
        for view in [searchField, searchCount, searchPrevious, searchNext, close] { searchBar.addArrangedSubview(view) }
        Washi.surface(searchBar)
        searchBar.isHidden = true
        typedEntry.onSubmit = { [weak self] text, images in
            guard let self, onSubmitTyped?(text, images) == true else { return false }
            latestPressed()
            return true
        }
        let entryArea = column([typedEntry, typedEntry.attachmentsView, typedEntry.attachmentError], spacing: 4, inset: 12)
        Washi.surface(entryArea, color: Washi.paper)
        let drop = column([header, filterBar, searchBar, speakerRevealBanner, separator(), body, entryArea, separator(), footer],
                          spacing: 0, inset: 0, stack: AudioFileDropView())
        drop.installOverlay()
        drop.accepts = { [weak self] in self?.snapshot.state.canStart == true }
        drop.onDrop = { [weak self] in self?.onDropAudioFile?($0) }
        audioFileDrop = drop
        return drop
    }

    override func cancelOperation(_ sender: Any?) {
        // WKWebViewなどで未処理のEscapeがresponder chainからここへ届く。
        // NSResponderのキー操作メソッドは宣言だけで、NSWindowControllerにも実装がない。
        // superへ送るとunrecognized selectorでアプリが落ちるため、検索以外はここで受け止める。
        // 入力中のIME・検索欄・シート等は先のresponderで処理され、⌘Wや赤ボタンのclose経路には触れない。
        // 検索欄から本文へ焦点を戻した場合も、検索開始・次の一致と同じペインへ振り分ける。
        let preview = minutesSplit.preview
        if minutesSplit.isPreviewVisible && preview.hasSearchFocus && preview.isSearchOpen {
            preview.closeSearch(); return
        }
        if searchOpen { closeSearch(sender) }
    }
    private func symbol(_ button: NSButton, name: String, title: String, showTitle: Bool = false) {
        // Apple CoreGlyphsのname_availability.plistとNSImage APIで存在を確認した名称。
        button.image = NSImage(systemSymbolName: name, accessibilityDescription: title)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: .regular))
        button.imageScaling = .scaleProportionallyDown
        button.imagePosition = showTitle ? .imageLeading : .imageOnly
        button.imageHugsTitle = showTitle
        button.title = showTitle ? title : ""
        button.toolTip = title
        button.setAccessibilityLabel(title)
    }
    private func configure(_ button: NSButton, _ action: Selector) {
        button.target = self
        button.action = action
        button.bezelStyle = .rounded
        button.keyEquivalent = ""
    }
    private func row(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.distribution = .fill
        stack.alignment = .centerY
        stack.spacing = spacing
        return stack
    }
    private func column(_ views: [NSView], spacing: CGFloat, inset: CGFloat) -> NSStackView {
        column(views, spacing: spacing, inset: inset, stack: NSStackView())
    }
    private func column<Stack: NSStackView>(_ views: [NSView], spacing: CGFloat, inset: CGFloat, stack: Stack) -> Stack {
        views.forEach(stack.addArrangedSubview)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        stack.edgeInsets = NSEdgeInsets(top: inset, left: inset, bottom: inset, right: inset)
        for view in views { view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -2 * inset).isActive = true }
        return stack
    }
    private func separator() -> NSView {
        let view = NSView()
        Washi.surface(view, color: Washi.rule)
        view.heightAnchor.constraint(equalToConstant: 0.5).isActive = true
        return view
    }
    @objc private func startStopPressed() { onStartStop?() }
    /// 行IDごとにビューを再利用する。送信の形はrequestで固定なので、
    /// 到着で変わりうるのはAIの行だけ。同じ行を状態更新するので高さが跳ねない。
    private func aiRowView(_ item: AITimeline.Item) -> any DocumentRow {
        let state = snapshot.ai ?? AIViewState()
        let view: any AITimelineRowView
        if let existing = aiRows[item.rowID] { existing.update(item, state: state); view = existing }
        else {
            switch item.kind {
            case .sendLine: view = AISendLineRow(item: item, state: state)
            case .sendRow: view = AITypedSendRow(item: item, state: state)
            case .reply, .failure: view = AIReplyRow(item: item, state: state)
            }
        }
        let id = item.requestID
        // 送達不明の送信行にも取消を置く。返事の行を作らないので、他に取り消す場所がない。
        (view as? AISendLineRow)?.onCancel = { [weak self] in self?.onCancelAI?(id) }
        (view as? AITypedSendRow)?.onCancel = { [weak self] in self?.onCancelAI?(id) }
        if let reply = view as? AIReplyRow {
            reply.updateProgress(aiProgress[id], reduceMotion: shouldReduceMotion())
            reply.updateAvatar(store: avatars)
            reply.onReply = { [weak self] in self?.onAskAI?(id) }
            reply.onResolve = { [weak self] in self?.onResolveAI?(id) }
            reply.replacements.selections = replacementSelections
            reply.onDecideReplacement = { [weak self] in self?.onDecideReplacement?($0, $1, $2) }
            reply.replacements.onRetype = { [weak self] in self?.showReplacementRegistration(retyping: $1, of: $0) }
            reply.onCancel = { [weak self] in self?.onCancelAI?(id) }
            reply.onRetry = { [weak self] in self?.onResendAI?(id) }
            reply.onResize = { [weak self, weak reply] in
                guard let self, let reply else { return }
                let y = scrollView.contentView.bounds.minY
                // 引用を伸ばした行の上端をその場に保つ。末尾追従で全文の末尾へ飛ばさない。
                transcriptDocument.reflow(anchor: .init(candidates: [(reply, reply.frame.minY - y)], y: y, atBottom: false))
                scrolled()
            }
            reply.onArrivalEnd = { [weak self] in
                guard let self else { return }
                // 本文への入れ替えは発話の追加と同じ追従規則にする。末尾にいれば伸びた本文の末尾まで追い、
                // 上を読んでいる間と検索中は位置を保つ。anchorは再配置前の枠で取る。
                transcriptDocument.reflow(anchor: transcriptDocument.anchor())
                scrolled()
            }
        }
        aiRows[item.rowID] = view
        view.setTextScale(CGFloat(textScale.multiplier))
        return view
    }

    @objc private func askPressed() {
        guard snapshot.ai != nil && snapshot.canSubmitAI else { return }
        onAskAI?(nil)
    }
    func footerMenu() -> NSMenu {
        let menu = NSMenu(); menu.autoenablesItems = false
        func add(_ title: String, _ action: Selector, enabled: Bool = true) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self; item.isEnabled = enabled; menu.addItem(item)
        }
        add("会話をコピー", #selector(copyPressed), enabled: snapshot.canCopy)
        menu.items.last?.toolTip = snapshot.handoffMessage
        // AIの項目と保存の再試行は使える時だけ出す。停止後などに押せない項目を並べて読み飛ばさせない。
        // 保存の再試行はAIの会議か否かを問わない。
        let panes = snapshot.ai?.canOpenPane == true, saveFailed = snapshot.canRetrySave
        let recreate = snapshot.canSubmitAI && snapshot.ai?.canRecreate == true
        if panes || saveFailed || recreate { menu.addItem(.separator()) }
        if panes { add("ペインを開く", #selector(panePressed)) }
        if saveFailed { add("保存を再試行", #selector(retrySavePressed)) }
        if recreate { add("AIセッションを作り直す", #selector(recreatePressed)) }
        // 狭くてフッターに「要判断」を出せないときだけ、同じ一覧をここから開く
        if compactFooter.showsReplacementsInMenu {
            let pending = snapshot.ai?.conversation?.pendingReplacementSuggestions.count ?? 0
            menu.addItem(.separator())
            add("未確定の辞書の提案 \(pending)件…", #selector(replacementsPressed))
        }
        return menu
    }
    @objc private func replacementsPressed() { showReplacementList() }
    private func showFooterMenu() {
        let menu = footerMenu()
        compactFooter.more.popUpMenu(menu, at: footerMenuPosition(menu))
    }
    func footerMenuPosition(_ menu: NSMenu) -> NSPoint {
        NSPoint(x: compactFooter.more.bounds.maxX - menu.size.width,
                y: compactFooter.more.bounds.maxY + menu.size.height + 6)
    }

    /// ヘッダーの画面のメニュー。「撮らない」と、開いた時点でつながっているディスプレイ。最後に選んだ対象に印を付ける。
    /// 画面収録の許可はここでは確かめない。ディスプレイを選んで撮り始める時点で確かめる。
    func screenMenu() -> NSMenu {
        let menu = NSMenu(); menu.autoenablesItems = false
        guard let control = snapshot.screenControl else { return menu }
        func add(_ title: String, _ action: Selector, checked: Bool = false, tag: Int = -1) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self; item.tag = tag; item.state = checked ? .on : .off
            menu.addItem(item)
        }
        add("撮らない", #selector(screenDisplayPressed(_:)), checked: control.selected == nil)
        let displays = connectedScreenDisplays()
        screenMenuDisplays = displays
        if !displays.isEmpty { menu.addItem(.separator()) }
        // 番号は再起動や接続し直しで変わりうるが、開いている間の一覧の中では同じディスプレイを指す。
        for (index, display) in displays.enumerated() {
            add(display.name, #selector(screenDisplayPressed(_:)), checked: control.selected?.id == display.id, tag: index)
        }
        // 自動の判定が拾わない瞬間(動画の一場面など)を残す。選んだ対象を撮っている録音中だけ出す。
        if snapshot.canCaptureScreenNow {
            menu.addItem(.separator())
            add("いま撮る", #selector(captureScreenPressed))
        }
        return menu
    }
    /// ヘッダーのボタンの下へ開く。メニューの左上の角を指す
    func screenMenuPosition(_ menu: NSMenu) -> NSPoint {
        NSPoint(x: 0, y: screenButton.bounds.minY - 6)
    }
    private func showScreenMenu() {
        let menu = screenMenu()
        screenButton.menuOpen = true
        defer { screenButton.menuOpen = false }
        screenButton.popUpMenu(menu, at: screenMenuPosition(menu))
    }
    @objc private func screenDisplayPressed(_ item: NSMenuItem) {
        let display = screenMenuDisplays.indices.contains(item.tag) ? screenMenuDisplays[item.tag] : nil
        onSelectScreen?(display)
    }
    private var canFireAutomatic: Bool {
        snapshot.canFireAutomatic
    }
    func automaticMenu() -> NSMenu {
        let menu = NSMenu(); menu.autoenablesItems = false
        func add(_ title: String, _ action: Selector, enabled: Bool) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self; item.isEnabled = enabled; menu.addItem(item)
        }
        if snapshot.aiSchedule.active {
            add("今すぐ送る", #selector(fireAutomaticPressed), enabled: canFireAutomatic)
            add("自動実行解除", #selector(stopAutomaticPressed), enabled: snapshot.ai != nil)
        } else {
            // 音声ファイルの書き起こし中は周期の送信を後から足さない。
            add("自動実行…", #selector(configureAutomaticPressed),
                enabled: snapshot.ai != nil && (snapshot.state == .recording || snapshot.state == .paused) && !snapshot.transcribingFile)
        }
        return menu
    }
    func automaticMenuPosition(_ menu: NSMenu) -> NSPoint {
        NSPoint(x: 0, y: compactFooter.automaticDestination.bounds.maxY + menu.size.height + 6)
    }
    private func showAutomaticMenu() {
        let menu = automaticMenu()
        compactFooter.automaticDestination.popUpMenu(menu, at: automaticMenuPosition(menu))
    }
    @objc private func configureAutomaticPressed() { onScheduleAI?() }
    @objc private func stopAutomaticPressed() { onStopScheduleAI?() }
    @objc private func fireAutomaticPressed() {
        guard canFireAutomatic else { return }
        onFireScheduleAI?()
    }
    @objc private func captureScreenPressed() { onCaptureScreen?() }
    @objc private func panePressed() { onOpenAIPane?() }
    @objc private func recreatePressed() { onRecreateAI?() }
    @objc private func retrySavePressed() { onRetrySave?() }
    @objc private func pausePressed() { onPauseResume?() }
    @objc private func openPressed() { onOpenMarkdown?() }
    /// フッターの「要判断」。もう一度押すと閉じる
    func showReplacementList() {
        if let popover = replacementPopover, popover.isShown { popover.close(); return }
        let popover = AIReplacementPopover()
        popover.list.selections = replacementSelections
        popover.onDecide = { [weak self] in self?.onDecideReplacement?($0, $1, $2) }
        popover.onRetype = { [weak self] in self?.showReplacementRegistration(retyping: $1, of: $0) }
        popover.onDecideAll = { [weak self] in self?.onDecideMeetingOnly?($0) }
        popover.onSelect = { [weak self] id in self?.compactFooter.onSelect?(id) }
        replacementPopover = popover
        updateReplacementList()
        let button = compactFooter.replacements.isHidden ? compactFooter.more : compactFooter.replacements
        popover.present(relativeTo: button.bounds, of: button)
    }
    func updateReplacementList() {
        guard let popover = replacementPopover else { return }
        // 未確定の提案だけを並べる。決めた提案は返事の行の下に残る
        let suggestions = snapshot.ai?.readOnly == true ? [] : snapshot.ai?.conversation?.pendingReplacementSuggestions ?? []
        // 全部決めた・別の会議を開いた・読み取り専用になったときは閉じる
        guard !suggestions.isEmpty else { popover.close(); replacementPopover = nil; return }
        popover.update(suggestions, editable: true)
    }
    @objc func filterPressed() {
        if let popover = filterPopover, popover.isShown { popover.close(); return }
        renamePopover?.close(); speakerSettingsPopover?.close()
        let popover = TranscriptFilterPopover()
        popover.onToggle = { [weak self] subject, on in
            guard let self else { return }
            setFilter(on ? filterSelection.union([subject]) : filterSelection.subtracting([subject]))
        }
        filterPopover = popover
        updateFilterControls()
        popover.present(relativeTo: filterButton.bounds, of: filterButton)
    }
    @objc private func speakerPressed() {
        if let popover = speakerSettingsPopover, popover.isShown { popover.close(); return }
        renamePopover?.close(); filterPopover?.close()
        let popover = SpeakerSettingsPopover(snapshot: snapshot)
        popover.onMappingChange = { [weak self] slot, target in self?.onSpeakerMappingChange?(slot, target) }
        popover.onAudioExclusionChange = { [weak self] value in self?.onAudioExclusionChange?(value) }
        speakerSettingsPopover = popover
        popover.present(relativeTo: speakerButton.bounds, of: speakerButton)
    }
    private func copyWithNotice(_ action: () -> Void) {
        clearHandoffNotice()
        updateRangeLabel()
        copyRequested = true
        action()
        copyRequested = false
    }
    @objc private func copyPressed() { copyWithNotice { onCopy?() } }
    @objc func increaseTextSize(_ sender: Any?) { setTextScale(textScale.increased()) }
    @objc func decreaseTextSize(_ sender: Any?) { setTextScale(textScale.decreased()) }
    @objc func resetTextSize(_ sender: Any?) { setTextScale(.actual) }

    func setTextScale(_ value: TranscriptTextScale) {
        guard value != textScale else { return }
        // フォントの更新より先に、読んでいる行と画面上の位置を記録する。
        let anchor = transcriptDocument.anchor()
        textScale = value
        textDefaults.set(value.percent, forKey: Self.textScaleDefaultsKey)
        let scale = CGFloat(value.multiplier)
        for row in rows.values { row.setTextScale(scale) }
        tentativeRow.setTextScale(scale)
        screenLaneTrailing.lane.setTextScale(scale)
        for row in aiRows.values { row.setTextScale(scale) }
        minutesSplit.preview.setTextScale(scale)
        window?.contentView?.layoutSubtreeIfNeeded()
        transcriptDocument.reflow(anchor: anchor)
        scrolled()
    }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(increaseTextSize(_:)): return textScale.canIncrease
        case #selector(decreaseTextSize(_:)): return textScale.canDecrease
        case #selector(resetTextSize(_:)): return textScale != .actual
        default: break
        }
        if menuItem.action == #selector(toggleMinutes) {
            menuItem.title = minutesSplit.isPreviewVisible ? "議事録を隠す" : "議事録を表示"
            menuItem.state = minutesSplit.isPreviewVisible ? .on : .off
            return true
        }
        return true
    }
    @objc func latestPressed() {
        finishScreenLaneTransitions()
        transcriptDocument.scroll(NSPoint(x: 0, y: max(0, transcriptDocument.frame.height - scrollView.contentSize.height)))
        latestButton.isHidden = true
    }
    @objc func scrolled() {
        // 新しく載った行の進行表示が下で可視判定を読むので、載せ替えを先に済ませる。
        transcriptDocument.mountVisibleRows()
        let visible = scrollView.contentView.bounds
        for row in rows.values where !row.speakerRevealCoin.isHidden && !row.frame.intersects(visible) {
            row.stopSpeakerReveal()
        }
        latestButton.isHidden = transcriptDocument.anchor().atBottom || (snapshot.utterances.isEmpty && snapshot.tentativeText == nil)
        for row in aiRows.values { (row as? AIReplyRow)?.progressView.updateVisibility() }
    }
    @objc func motionChanged() {
        if shouldReduceMotion() {
            finishScreenLaneTransitions()
            for id in pendingSpeakerReveals.map(\.id) { finishPendingSpeakerReveals(id: id) }
            rows.values.forEach { $0.stopAnimations() }
            speakerRevealBanner.stopAnimations()
        }
        statusChip.update(snapshot, reduceMotion: shouldReduceMotion())
        compactFooter.update(snapshot, reduceMotion: shouldReduceMotion())
        for row in aiRows.values {
            (row as? AIReplyRow)?.updateProgress(aiProgress[row.item.requestID], reduceMotion: shouldReduceMotion())
        }
    }
    private func showRename(slot: Int, relativeTo view: NSView) {
        guard snapshot.canShare, (0..<SpeakerNames.slotCount).contains(slot) else { return }
        speakerSettingsPopover?.close(); filterPopover?.close()
        renamePopover?.close()
        let popover = makeSpeakerPopover(slot: slot)
        popover.onRename = { [weak self] name in self?.onRename?(slot, name) }
        renamePopover = popover
        // 行が再分割で消えても編集は維持するため、安定したscrollViewをアンカーにする。
        popover.present(relativeTo: scrollView.convert(view.bounds, from: view), of: scrollView)
    }
    /// 表示と生成を分け、会議・議事録の読み取りをウィンドウの焦点に依存させない。
    func makeSpeakerPopover(slot: Int) -> SpeakerPopover {
        let minutesPath = minutesStore?.state.minutesPath ?? (minutesStore == nil ? waitingMinutesPath : nil)
        let participants = SpeakerSuggestions.participants(at: minutesPath.map { URL(fileURLWithPath: $0) },
                                                          key: snapshot.participantsKey)
        let frequent = SpeakerSuggestions.frequentNames(in: snapshot.markdownURL?.deletingLastPathComponent(),
                                                       excluding: snapshot.markdownURL)
        return SpeakerPopover(slot: slot, names: snapshot.names, speakers: snapshot.speakers, avatars: avatars,
                              participants: participants, frequentNames: frequent)
    }
}
