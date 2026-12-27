import AppKit
import FluidAudio
import KikigakiCore
import KikigakiAIIO

/// replayだけで使う開発用入力。通常起動では環境変数自体を解釈しない。
struct ReplayDebugOptions {
    var systemAudioPath: String?
    var diarizationEnabled: Bool?
    struct Question { let seconds: Double; let text: String }
    var questions: [Question] = []
    var hold: Double = 0
    var rename: (slot: Int, name: String)?
    struct TypedEntry: Decodable { let seconds: Double; let text: String; let pauseSeconds: Double? }
    var typedEntries: [TypedEntry] = []
    var verifyTyped = false
    var verifyMinutes: String?
    var automatic: AIScheduleOptions?
    /// 設定の `autoStart` を短い間隔で試すための上書き。分単位の設定ではreplayに収まらない
    var automaticSeconds: Double?
    /// 手動送信の宛先。自動と別のプロファイルへ同時に送ることを試す
    var askProfile: String?
    var automaticProfile: String?
    var minutesPath: String?
    /// 録音の模擬ではなく、音声ファイルの書き起こしの経路を通す
    var fileTranscription = false
    @MainActor static func recoverForNextQuestion(_ controller: AIConversationController?, preparing: Bool) throws {
        guard !preparing, let controller, !controller.canSend,
              let previous = controller.conversation.questions.last,
              previous.state == .failed || previous.state == .cancelled else { return }
        try controller.newGeneration()
    }
    static func load(arguments: [String] = CommandLine.arguments, environment env: [String: String] = ProcessInfo.processInfo.environment) throws -> Self {
        guard arguments.contains("--replay") else { return Self() }
        var result = Self()
        if let input = env["KIKIGAKI_DEBUG_REPLAY_SYSTEM"] {
            guard !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !input.contains("\0"), !input.contains(where: \.isNewline) else {
                throw AIError.invalid("KIKIGAKI_DEBUG_REPLAY_SYSTEM")
            }
            result.systemAudioPath = (input as NSString).expandingTildeInPath
        }
        if let input = env["KIKIGAKI_DEBUG_AI_AUTO_PROFILE"] {
            guard !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !input.contains("\0"), !input.contains(where: \.isNewline) else { throw AIError.invalid("KIKIGAKI_DEBUG_AI_AUTO_PROFILE") }
            result.automaticProfile = input
        }
        if let input = env["KIKIGAKI_DEBUG_MINUTES_PATH"] {
            try MinutesPath.validate(input); result.minutesPath = input
        }
        if let input = env["KIKIGAKI_DEBUG_REPLAY_FILE"] {
            guard ["0", "1"].contains(input) else { throw AIError.invalid("KIKIGAKI_DEBUG_REPLAY_FILE") }
            result.fileTranscription = input == "1"
        }
        if let mode = env["KIKIGAKI_DEBUG_DIARIZATION"] {
            guard ["on", "off"].contains(mode) else { throw AIError.invalid("KIKIGAKI_DEBUG_DIARIZATION") }
            result.diarizationEnabled = mode == "on"
        }
        if let mode = env["KIKIGAKI_DEBUG_MINUTES_VERIFY"] {
            guard ["main", "outside"].contains(mode) else { throw AIError.invalid("KIKIGAKI_DEBUG_MINUTES_VERIFY") }
            result.verifyMinutes = mode
        }
        if let input = env["KIKIGAKI_DEBUG_AI_AUTO"] {
            let pair = input.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, let seconds = Double(pair[0]) else {
                throw AIError.invalid("KIKIGAKI_DEBUG_AI_AUTO")
            }
            result.automatic = try AIScheduleOptions(prompt: String(pair[1]), interval: seconds)
        }
        if let input = env["KIKIGAKI_DEBUG_AI_ASK"], !input.isEmpty {
            for entry in input.split(separator: ";", omittingEmptySubsequences: false) {
                let pair = entry.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                guard pair.count == 2, let seconds = Double(pair[0]), seconds.isFinite, seconds >= 0 else {
                    throw AIError.invalid("KIKIGAKI_DEBUG_AI_ASK")
                }
                result.questions.append(Question(seconds: seconds, text: String(pair[1])))
            }
            result.questions = result.questions.enumerated().sorted {
                $0.element.seconds == $1.element.seconds ? $0.offset < $1.offset : $0.element.seconds < $1.element.seconds
            }.map(\.element)
        }
        if let input = env["KIKIGAKI_DEBUG_AI_AUTO_SECONDS"] {
            guard let seconds = Double(input), seconds.isFinite, seconds > 0, seconds <= 3600 else {
                throw AIError.invalid("KIKIGAKI_DEBUG_AI_AUTO_SECONDS")
            }
            result.automaticSeconds = seconds
        }
        if let input = env["KIKIGAKI_DEBUG_AI_ASK_PROFILE"] {
            // 長い宛名から補ったプロファイル名も指定できるよう、長さは制限しない。
            guard !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !input.contains("\0"),
                  !input.contains(where: \.isNewline) else {
                throw AIError.invalid("KIKIGAKI_DEBUG_AI_ASK_PROFILE")
            }
            result.askProfile = input
        }
        if let input = env["KIKIGAKI_DEBUG_REPLAY_HOLD"] {
            guard let seconds = Double(input), seconds.isFinite, (0...86400).contains(seconds) else {
                throw AIError.invalid("KIKIGAKI_DEBUG_REPLAY_HOLD")
            }
            result.hold = seconds
        }
        if let input = env["KIKIGAKI_DEBUG_AI_RENAME"] {
            let pair = input.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, let slot = Int(pair[0]), (0..<SpeakerNames.slotCount).contains(slot) else {
                throw AIError.invalid("KIKIGAKI_DEBUG_AI_RENAME")
            }
            result.rename = (slot, String(pair[1]))
        }
        if let input = env["KIKIGAKI_DEBUG_TYPED_ENTRIES"] {
            let entries = try JSONDecoder().decode([TypedEntry].self, from: Data(input.utf8))
            guard entries.allSatisfy({ $0.seconds.isFinite && $0.seconds >= 0
                && ($0.pauseSeconds.map { $0.isFinite && $0 > 0 && $0 <= 60 } ?? true)
                && (try? Utterance(typedText: $0.text, at: $0.seconds, postedAt: Date(timeIntervalSince1970: 0))) != nil }) else {
                throw AIError.invalid("KIKIGAKI_DEBUG_TYPED_ENTRIES")
            }
            result.typedEntries = entries.enumerated().sorted {
                $0.element.seconds == $1.element.seconds ? $0.offset < $1.offset : $0.element.seconds < $1.element.seconds
            }.map(\.element)
        }
        if let input = env["KIKIGAKI_DEBUG_TYPED_VERIFY"] {
            guard ["0", "1"].contains(input) else { throw AIError.invalid("KIKIGAKI_DEBUG_TYPED_VERIFY") }
            result.verifyTyped = input == "1"
        }
        return result
    }
}

/// 全体の配線。設定の読み込み、モデルの先読み、メニュー・ウィンドウとセッションの接続
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var voiceCueNotification: VoiceCueNotification?
    /// 設定のキー名ごとの登録。
    private var hotkeys: [String: (hotkey: GlobalHotkey, registration: GlobalHotkeyRegistration)] = [:]
    private var statusItem: StatusItem?
    private var updater: UpdaterFeature?
    private var window: TranscriptWindowController?
    /// 撮っているディスプレイの上のバッジと知らせ。
    private lazy var screenIndicator = ScreenIndicatorOverlay()
    private var session: MeetingSession?
    /// 個人の辞書と、表示中の会議のプロジェクトの辞書。仕様は docs/replacement-dictionary.md の「プロジェクトの辞書」
    private var dictionaries = ReplacementDictionarySources(personalURL: AppDelegate.dictionaryPath())
    private var config: ResolvedConfig?
    /// 話者判別モデルの先読み。開始操作を待たせないよう起動直後に走らせる
    private var modelsTask: Task<DiarizationModels.Loaded, Error>?
    /// `--replay <wav>`: マイクの代わりに音声ファイルを流し、流し終えたら保存して終了する(開発用)
    private var replayURL: URL?
    /// 停止処理(最終判定と保存)の最中に終了操作を受けたら、保存が終わってから終了する
    private var terminateWhenIdle = false
    private var aiStore: AIRecordStore?
    /// AIのアラートのパネル。会議をまたいでアプリに1つ
    let aiAlerts = AIAlertPanelController()
    private(set) var aiSheet: AIQuestionSheet?
    private(set) var scheduleSheet: AIScheduleSheet?
    private var scheduleSheetMeetingID: UUID?
    private var aiSheetMeetingID: UUID?
    /// 確認への返答シートが固定している枠。通常のシートはnilで選択中の宛先へ追随する
    private var aiSheetSlot: Int?
    /// 開いている開始シート。録音を始めるまでは何も起きていない
    private(set) var startSheet: StartSheet?
    private var nextMeetingStore: NextMeetingStore?
    private let replayDebug: ReplayDebugOptions
    private var nextDebugQuestion = 0
    private var nextDebugTyped = 0
    private var debugTypedPausing = false
    private var replayHolding = false
    private let minutesVerification = ReplayMinutesVerification()
    #if DEBUG
    private let progressVerification = ReplayAIProgressVerification()
    #endif
    private var debugRenamed = false
    private var performingReplayDebug = false
    /// 宛先の指定を当て終えるまでデバッグ送信を保留する。0秒指定の質問は start 内の
    /// 通知から呼ばれるため、保留しないと先頭宛で飛んでしまう
    private var replayDestinationPending = false
    /// 開始シートを閉じてから音声ファイルの変換が終わるまで。会議はまだ待機中なので、ほかの開始操作を止める
    private var loadingAudioFile = false
    init(replayDebug: ReplayDebugOptions = .init()) { self.replayDebug = replayDebug; super.init() }

    private var aiHelper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/kikigaki-cli")

    convenience init(testingSession: MeetingSession, config: ResolvedConfig,
                     window: TranscriptWindowController? = nil, nextMeetingStore: NextMeetingStore? = nil,
                     aiHelper: URL? = nil) {
        self.init()
        self.session = testingSession; self.config = config
        self.window = window
        self.nextMeetingStore = nextMeetingStore
        if let aiHelper { self.aiHelper = aiHelper }
    }

    /// `KIKIGAKI_TRIAL=1 ./scripts/make-app.sh` が組む試験用 `.app` の識別子
    nonisolated static let trialBundleIdentifier = "com.tadashi-aikawa.kikigaki.trial"

    /// AI会議の登録先。起動時に `recover()` するので、試験用 `.app` は本体の会議を拾わない別の固定先にする。
    /// 識別子を分けてもUserDefaultsが別になるだけで、この置き場は変わらないため
    nonisolated static func aiSupportDirectory(isolatedReplay: Bool, bundleIdentifier: String?, outputDir: URL, home: URL) -> URL {
        if isolatedReplay { return outputDir.appendingPathComponent(".typed-test-support") }
        return NextMeetingStore.supportDirectory(home: home, bundleIdentifier: bundleIdentifier)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = ApplicationMenu.make()
        let config: ResolvedConfig
        do {
            config = try Self.loadConfig()
        } catch {
            Self.log("設定の読み込みに失敗: \(error)")
            let alert = NSAlert()
            alert.messageText = "KIKIGAKI の設定を読み込めません"
            alert.informativeText = "\(Self.configPath().path)\n\(error)"
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        self.config = config
        replayURL = Self.argument(after: "--replay").map { URL(fileURLWithPath: $0) }
        voiceCueNotification = VoiceCueNotification(replay: replayURL != nil)

        let support = Self.aiSupportDirectory(
            isolatedReplay: replayURL != nil && (replayDebug.verifyTyped || replayDebug.verifyMinutes != nil || replayDebug.automaticProfile != nil
                || ProcessInfo.processInfo.environment["KIKIGAKI_DEBUG_AI_PROGRESS_REPLAY"] != nil),
            bundleIdentifier: Bundle.main.bundleIdentifier, outputDir: config.outputDir,
            home: FileManager.default.homeDirectoryForCurrentUser)
        do { try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true) }
        catch { Self.log("AI会議の登録先を作成できません") }
        // herdrはPATHか既知の置き場で探し、設定 `[[ai]]` の `herdrCommand` があればそれを使う(GUI起動のPATH不足への備え)。
        // adapterは全チャネルで共有するので、この設定はプロファイル共通で、不一致は設定エラーにしている。
        let aiStore = AIRecordStore(directory: support, makeHerdr: { [weak self] in
            AIHerdr(executable: try AIProcessRunner.executable(self?.config?.ai?.herdrCommand ?? "herdr"))
        })
        self.aiStore = aiStore
        nextMeetingStore = NextMeetingStore(directory: support.appendingPathComponent("next"))
        aiStore.recover()
        // 通知音は返答元のプロファイルの設定で決める。先頭の設定で全チャネルを鳴らさない。
        aiStore.onNewResult = { [weak self] id, notice in
            let profiles = self?.aiStore?.records[id]?.manifest.profiles ?? []
            let source = profiles.first { $0.slot == notice.slot } ?? profiles.first
            if notice.enabled(source?.notifySound) { NSSound(named: "Glass")?.play() }
            if notice.enabled(source?.notifyBanner) {
                self?.voiceCueNotification?.post(title: "KIKIGAKI · \(source?.name ?? "AI")", body: notice.text)
            }
        }
        // アラートは会議をまたいで1枚のパネルに積む。OSの通知は出さず、音だけ返答元の設定に従う。
        aiAlerts.onAcknowledge = { [weak self] item in
            self?.aiStore?.acknowledgeAlert(meetingID: item.meetingID, requestID: item.requestID) ?? true
        }
        aiStore.onNewAlert = { [weak self] id, alert, request in
            guard let self else { return }
            let record = self.aiStore?.records[id]
            let profiles = record?.manifest.profiles ?? []
            let slot = request.envelope.participant.profileSlot
            let source = profiles.first { $0.slot == slot } ?? profiles.first
            if AIReplyNotice.alertEnabled(source?.notifySound) { NSSound(named: "Glass")?.play() }
            aiAlerts.add(.init(meetingID: id, record: alert, request: request, profiles: profiles,
                               defaultSlot: record?.controller.defaultSlot ?? 1))
            // 会話欄の「未確認」の色はパネルに出ているかで決まる。記録の変更より後にパネルへ積むことがあるので描き直す
            if let session = self.session { self.applyToWindow(session.snapshot) }
        }
        let session = MeetingSession(config: config, models: { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.loadModels()
        }, log: Self.log, aiStore: aiStore, diarizationDefaults: replayURL == nil ? .standard : nil)
        if let enabled = replayDebug.diarizationEnabled { session.setDiarizationEnabled(enabled) }
        if session.snapshot.nextDiarizationEnabled { preloadModels() }
        self.session = session

        let window = TranscriptWindowController()
        window.minutesSplit.preview.herdrCommand = { [weak self] in self?.config?.ai?.herdrCommand }
        window.onRename = { session.rename(slot: $0, to: $1) }
        window.onRegisterReplacement = { [weak self] variant, word, target, shownProject in
            guard let self else { return }
            let target = try self.registrationTarget(variant: variant, word: word, target: target, shownProject: shownProject)
            let dictionary = try ReplacementDictionaryFile.register(variant: variant, to: word, at: self.dictionaries.url(for: target))
            // 語は会議の本文から選ぶので、診断フラグの無い通常ログには出さない
            Self.log(target == .project ? "プロジェクトの辞書に登録した" : "辞書に登録した")
            self.dictionaries.replace(target, with: dictionary)
            self.applyDictionaries()
        }
        window.onDecideReplacement = { [weak self] eventID, decision, pair in self?.decideReplacement(eventID, decision, pair) }
        window.onRegisterSuggestion = { [weak self] eventID, pair, target, shownProject in
            guard let self else { return }
            // シートを開いている間に別の経路で決めたか、別の会議へ替わったら、決定を残せないので辞書へも書かない
            guard self.session?.replacementSuggestion(eventID)?.decision == .pending else {
                throw ReplacementRegistrationError.suggestionUnavailable
            }
            let target = try self.registrationTarget(variant: pair.misheard, word: pair.correct, target: target, shownProject: shownProject)
            try self.registerSuggested(pair, to: target)
            self.saveDecision(eventID, .registered, registering: pair)
        }
        window.onDecideMeetingOnly = { [weak self] in self?.decideMeetingOnly($0) }
        window.onSubmitTyped = { session.submitTyped($0, images: $1) }
        window.onSelectMinutes = { try session.selectMinutes($0) }
        window.onSpeakerMappingChange = { session.setSpeakerMapping(source: $0, target: $1) }
        window.onAudioExclusionChange = { value in session.setAudioExclusion(value) }
        window.onStartStop = { [weak self] in self?.toggleRecording() }
        window.onDropAudioFile = { [weak self] in self?.openAudioFile($0) }
        window.onPauseResume = { session.togglePause() }
        window.onPlaybackFailure = { session.showMessage($0) }
        window.onCopy = { session.copyContext(writeClipboard: Self.writeClipboard) }
        window.onAskAI = { [weak self] in self?.showAISheet(parent: $0) }
        window.onResolveAI = { [weak self] in self?.session?.resolveAI($0) }
        window.onResendAI = { [weak self] in self?.showAISheet(parent: nil, resend: $0) }
        window.onScheduleAI = { [weak self] in self?.showScheduleSheet() }
        window.onStopScheduleAI = { [weak session] in session?.stopAISchedule() }
        window.onFireScheduleAI = { [weak session] in session?.fireAIScheduleNow() }
        window.onSendManualDraft = { [weak session] in session?.sendManualDraft() }
        window.onCancelAI = { session.cancelAI($0) }
        window.onOpenAIPane = { session.showAIPane() }
        window.onCaptureScreen = { session.captureScreenNow() }
        // 録音中に替えた対象はこの会議にだけ効く。次の開始シートの前回値は書き換えない。
        window.onSelectScreen = { session.selectScreen($0) }
        window.onRecreateAI = { session.recreateAI() }
        window.onRetrySave = { session.retrySave() }
        window.onOpenMarkdown = {
            if session.snapshot.saved, let url = session.snapshot.markdownURL { NSWorkspace.shared.open(url) }
        }
        self.window = window
        reloadDictionary()
        voiceCueNotification?.onClick = { [weak window] in
            if window?.window?.isMiniaturized == true { window?.window?.deminiaturize(nil) }
            window?.show()
        }
        session.notifyVoiceCue = { [weak self] in self?.voiceCueNotification?.post($0) }
        session.notifyHotkey = { [weak self] in self?.voiceCueNotification?.post($0, title: "KIKIGAKI · グローバルキー") }
        session.notifyScreenHotkey = { [weak self] in self?.voiceCueNotification?.post(title: "KIKIGAKI · グローバルキー", body: $0) }
        session.notifyScreenCaptured = { [weak self] in self?.screenIndicator.flashCaptured() }
        registerHotkeys(config)

        let statusItem = StatusItem()
        statusItem.onStartStop = { [weak self] in self?.toggleRecording() }
        statusItem.onTranscribeFile = { [weak self] in self?.presentAudioFilePicker() }
        statusItem.onPauseResume = { session.togglePause() }
        statusItem.onShowWindow = { window.show() }
        statusItem.onToggleMinutes = { window.show(); window.toggleMinutes() }
        window.onMinutesVisibility = { [weak statusItem] in statusItem?.setMinutesVisible($0) }
        statusItem.setMinutesVisible(window.minutesSplit.isPreviewVisible)
        statusItem.onOpenOutputDir = { [weak self] in self?.openOutputDir() }
        statusItem.onReloadConfig = { [weak self] in self?.reloadConfig() }
        let updater = UpdaterFeature(quitBlocker: { [weak self, weak session] in
            guard let self, let session else { return nil }
            return UpdateQuitBlocker.current(
                state: session.snapshot.state, reviewingFile: session.snapshot.reviewingFile,
                loadingAudioFile: self.loadingAudioFile, hasUnsavedMeeting: session.hasUnsavedMeeting)
        })
        self.updater = updater
        statusItem.onCheckForUpdates = { updater.checkForUpdates() }
        statusItem.onOpenConfigFile = { ConfigEditor.open(Self.configPath()) }
        statusItem.onOpenDictionaryFile = { ConfigEditor.openDictionary(Self.dictionaryPath()) }
        self.statusItem = statusItem

        session.onChange = { [weak self] snapshot in
            guard let self else { return }
            self.statusItem?.update(state: snapshot.state, elapsed: snapshot.elapsed, transcribingFile: snapshot.transcribingFile,
                                    reviewingFile: snapshot.reviewingFile)
            self.applyToWindow(snapshot)
            // 撮れなくなったディスプレイが外れていたら、書き起こしウィンドウのある画面へ知らせを出す。
            self.screenIndicator.update(snapshot.screenIndicator, fallback: self.window?.window?.screen)
            #if DEBUG
            if self.replayURL != nil, let window = self.window,
               let directory = ProcessInfo.processInfo.environment["KIKIGAKI_DEBUG_AI_PROGRESS_REPLAY"] {
                do { try self.progressVerification.capture(snapshot: snapshot, window: window, directory: directory) }
                catch { Self.log("replay AI進行検証失敗: \(error)") }
            }
            #endif
            self.window?.connectMinutes(try? session.previewMinutesStore(), waitingPath: session.waitingMinutesPath)
            self.performReplayDebugActions(snapshot)
            if let sheet = self.aiSheet {
                // 停止でシートも閉じる。停止後は新しい依頼を送れず、ペインも後片付けで閉じる。
                if self.aiSheetMeetingID != session.aiMeetingID || !snapshot.canSubmitAI || snapshot.ai?.submissionID != nil {
                    sheet.close(); self.aiSheet = nil; self.aiSheetSlot = nil; session.endAIDraft()
                } else {
                    // 返答シートは固定した枠の状態を見る。選択中の宛先が返事待ちでも無効にしない。
                    let slot = sheet.owningSlot
                    sheet.update(progress: snapshot.ai?.progress(slot: slot),
                                 canSubmit: snapshot.ai?.canSubmit(slot: slot) == true && (sheet.permitsAppendix || snapshot.ai?.appendingSlots.contains(slot) != true), warning: snapshot.ai?.warning,
                                 appending: sheet.permitsAppendix && snapshot.ai?.appendingSlots.contains(slot) == true,
                                 workAllowed: snapshot.ai?.appendingWorkAllowed(slot: slot))
                }
            }
            if let sheet = self.scheduleSheet,
               self.scheduleSheetMeetingID != session.aiMeetingID || (snapshot.state != .recording && snapshot.state != .paused) {
                sheet.close(); self.scheduleSheet = nil
            }
            if self.terminateWhenIdle, snapshot.state == .idle {
                self.terminateWhenIdle = false
                NSApp.reply(toApplicationShouldTerminate: true)
            }
            // 最後に行う。差し替えると会議が当て直して通知し直すので、この通知の古いスナップショットで後の処理を進めない
            self.refreshProjectDictionary()
        }
        window.apply(session.snapshot)

        // --show-window: 起動直後に書き起こしウィンドウを表示する(動作確認用)
        if CommandLine.arguments.contains("--show-window") {
            window.show()
        }
        if replayURL != nil {
            toggleRecording()
        }
    }

    /// 録音中・停止処理中に終了されたら、保存してから終了する(書き起こしを失わないため)
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let session else { return .terminateNow }
        session.stopAISchedule()
        // 音声ファイルの書き起こしは中止と同じ扱いにし、途中までの結果を保存しない。
        if session.snapshot.transcribingFile, session.snapshot.state == .recording {
            Task {
                await session.cancelFileTranscription()
                // 中止より先に流し終えて保存が始まっていたら、保存が終わるのを待ってから終了する。
                if session.snapshot.state == .idle { NSApp.reply(toApplicationShouldTerminate: true) }
                else { terminateWhenIdle = true }
            }
            return .terminateLater
        }
        switch session.snapshot.state {
        case .recording, .paused:
            Task {
                await session.stop()
                NSApp.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        case .finishing:
            terminateWhenIdle = true
            return .terminateLater
        case .idle, .preparing:
            return .terminateNow
        }
    }

    // MARK: - 操作

    private func toggleRecording() {
        guard let session, !loadingAudioFile else { return }
        if session.snapshot.reviewingFile {
            // 仕上げ中の開始・停止の位置は「完了」。新しい録音は完了してから始める
            session.completeFileReview()
        } else if session.snapshot.state.canStart {
            // replayと検証は開始シートを出さない。前回の値と環境変数の指定で同じ開始経路を通す。
            if replayURL != nil { Task { await startRecording(options: nil) } }
            else { presentStartSheet() }
        } else if session.snapshot.transcribingFile {
            // 音声ファイルの停止は中止。途中で止めた書き起こしは保存しない
            Task { await session.cancelFileTranscription() }
        } else if session.snapshot.state.canStop {
            Task { await session.stop() }
        }
    }

    /// メニューバーの「音声ファイルから書き起こす…」。仕様は docs/audio-file.md
    func presentAudioFilePicker() {
        guard let session, session.snapshot.state.canStart, replayURL == nil, startSheet == nil, !loadingAudioFile else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false; panel.canChooseDirectories = false
        panel.allowedContentTypes = [.audio]
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openAudioFile(url)
    }

    /// メニューとドロップの共通の入口。読めるファイルなら開始シートをファイルの形で開く。
    func openAudioFile(_ url: URL) {
        guard let session, session.snapshot.state.canStart, replayURL == nil, startSheet == nil, !loadingAudioFile else { return }
        window?.show()
        Task {
            do { presentStartSheet(audioFile: try await AudioFileProbe.load(url)) }
            catch {
                Self.log("音声ファイルを読めない: \(error)")
                session.showMessage(error.localizedDescription)
            }
        }
    }

    /// 録音を始める前に、その会議だけの指定を決めるシートを出す。
    /// `audioFile` を渡すと音声ファイルの書き起こしの形で開く。予約は録音の会議のものなので出さない。
    func presentStartSheet(audioFile: AudioFile? = nil) {
        guard let session, let config, session.snapshot.state.canStart, replayURL == nil, !loadingAudioFile else { return }
        if let startSheet {
            startSheet.focus()
            return
        }
        window?.show()
        guard let parent = window?.window else { return }
        var nextMeetings: [NextMeeting] = []
        if audioFile == nil {
            do { nextMeetings = try nextMeetingStore?.expire().candidates ?? [] }
            catch { Self.log("次の会議を読み込めません: \(error)") }
        }
        let sheet = StartSheet(profiles: config.aiProfiles, audioFile: audioFile,
                               diarizationEnabled: session.snapshot.nextDiarizationEnabled,
                               exclusion: session.snapshot.audioExclusion,
                               minutesPath: session.waitingMinutesPath,
                               minutesHistory: window?.minutesSplit.preview.history.paths ?? [],
                               nextMeetings: nextMeetings,
                               systemAudioMode: UserDefaults.standard.string(forKey: StartSheet.systemAudioDefaultsKey)
                                    .flatMap(SystemAudioMode.init(rawValue:)) ?? .automatic,
                               screenDisplays: ScreenDisplay.connected(),
                               screenDisplayName: UserDefaults.standard.string(forKey: StartSheet.screenDefaultsKey),
                               screenPreviewLoader: ScreenPreview.isPermitted ? ScreenPreview.load : nil,
                               outputKind: SystemAudioOutput.current,
                               voiceIsolation: { MicrophoneMode.isVoiceIsolation })
        sheet.onDiarizationPreload = { [weak self] in self?.preloadModels() }
        sheet.onRemoveNextMeeting = { [weak self] id in self?.removeNextMeeting(id: id) }
        sheet.onCancel = { [weak self] in self?.startSheet = nil }
        sheet.onStart = { [weak self] options in
            // 音声ファイルのシートはシステム音声を出さないので、録音の前回値を書き換えない。
            if options.audioFile == nil {
                UserDefaults.standard.set(options.systemAudioMode.rawValue, forKey: StartSheet.systemAudioDefaultsKey)
                StartSheet.rememberScreenDisplay(options.screenDisplay?.name, in: .standard)
            }
            self?.startSheet = nil
            Task { await self?.startRecording(options: options) }
        }
        startSheet = sheet
        sheet.present(on: parent)
    }

    private func startRecording(options: StartSheet.Options?) async {
        guard let session else { return }
        let source: AudioSource
        var audioFile: AudioFile?
        if let replayURL {
            do {
                // 既定は録音の模擬で、間を置いて流す。指定があれば音声ファイルの書き起こしの経路を通す
                let fileMode = replayDebug.fileTranscription
                if fileMode { audioFile = try await AudioFileProbe.load(replayURL) }
                let file = try await FileSource.load(url: replayURL, systemAudioURL: replayDebug.systemAudioPath.map { URL(fileURLWithPath: $0) },
                                                     paced: !fileMode)
                file.onEnd = { [weak self, weak file] in
                    Task { @MainActor in
                        if fileMode { if let file { await self?.session?.finishFileInput(from: file) } }
                        else { await self?.session?.stop() }
                        Self.log("replay 完了: \(self?.session?.snapshot.markdownURL?.path ?? "-")")
                        if let self, self.replayDebug.verifyTyped, let session = self.session {
                            do { try ReplayTypedVerification.finish(session, rename: self.replayDebug.rename, window: self.window?.window); self.debugRenamed = true }
                            catch { Self.log("replay 手入力検証失敗: \(error)") }
                        }
                        if let self, self.replayDebug.hold > 0 {
                            self.replayHolding = true
                            Self.log("replay HOLD開始: \(self.replayDebug.hold)秒")
                            if let snapshot = self.session?.snapshot { self.performReplayDebugActions(snapshot) }
                            try? await Task.sleep(nanoseconds: UInt64(self.replayDebug.hold * 1_000_000_000))
                            self.performReplayRename()
                            self.replayHolding = false
                        }
                        NSApp.terminate(nil)
                    }
                }
                source = file
            } catch {
                Self.log("replay の音声を読めない: \(error)")
                NSApp.terminate(nil)
                return
            }
        } else if let file = options?.audioFile {
            // 変換の間は待機中のまま。別の開始操作を受けると、預けた指定が混ざる
            loadingAudioFile = true
            defer { loadingAudioFile = false }
            do {
                let loaded = try await FileSource.load(url: file.url, paced: false)
                loaded.onEnd = { [weak self, weak loaded] in
                    Task { @MainActor in if let loaded { await self?.session?.finishFileInput(from: loaded) } }
                }
                source = loaded
                audioFile = file
            } catch {
                Self.log("音声ファイルを読めない: \(error)")
                session.showMessage("音声として読めません: \(file.name)")
                return
            }
        } else {
            source = options?.recordSystemAudio == true ? MicAndSystemSource() : MicSource()
        }
        // シートの値はこの録音にだけ効く。設定ファイルへは書き戻さない。
        if let options {
            session.setDiarizationEnabled(options.diarizationEnabled)
            // しきい値はシートで変えない。ON/OFFだけを次回設定へ重ねる。
            var exclusion = session.snapshot.audioExclusion
            exclusion.enabled = options.exclusionEnabled
            session.setAudioExclusion(exclusion)
            do { try session.prepareMinutes(options.minutesPath) }
            catch { Self.log("議事録の指定を引き継げません: \(error)") }
            session.pendingAutomaticSchedule = .init(slot: options.scheduleSlot, options: options.schedule)
            session.pendingManualDestination = .init(slot: options.manualSlot)
            // replayと音声ファイルでは撮らない。過去の音声に画面は無い。
            session.pendingScreenDisplay = replayURL == nil && options.audioFile == nil ? options.screenDisplay : nil
        }
        window?.show()
        if replayURL != nil {
            session.automaticIntervalOverride = replayDebug.automaticSeconds
            replayDestinationPending = replayDebug.askProfile != nil
            do {
                if let path = replayDebug.minutesPath { try session.prepareMinutes(path) }
                if let name = replayDebug.automaticProfile {
                    guard let profile = config?.aiProfiles.first(where: { $0.name == name }) else {
                        throw AIError.invalid("KIKIGAKI_DEBUG_AI_AUTO_PROFILE: 設定にない宛先")
                    }
                    let options = try AIScheduleOptions(prompt: profile.scheduledPrompt,
                        interval: replayDebug.automaticSeconds ?? Double(profile.autoIntervalMinutes) * 60,
                        workAllowed: profile.allowWork, sendFinal: profile.sendFinal)
                    session.pendingAutomaticSchedule = .init(slot: profile.slot, options: options)
                }
            } catch { Self.log("replay 自動送信の指定が不正: \(error)"); exit(1) }
        }
        let started = await session.start(source: source, audioFile: audioFile)
        // 音声ファイルのシートは手動送信を出さないので、録音の前回値を書き換えない。
        if started, let options, options.audioFile == nil, !session.meetingAIProfiles.isEmpty {
            let name = session.meetingAIProfiles.first { $0.slot == options.manualSlot }?.name ?? ""
            UserDefaults.standard.set(name, forKey: StartSheet.manualDefaultsKey)
        }
        consumeNextMeeting(options: options, started: started)
        // 議事録を指定したら、開始と同時に右のペインへ出す。
        if started, options?.minutesPath != nil || replayDebug.minutesPath != nil { window?.showMinutes() }
        // 宛先の指定は録音開始のリセットより後に当てる。start()が先頭へ戻すので、
        // 前に当てると2つ目を指定しても先頭へ送ってしまう。
        if started, replayURL != nil, let name = replayDebug.askProfile {
            guard let profile = session.meetingAIProfiles.first(where: { $0.name == name }) else {
                Self.log("replay 手動の宛先が設定にない: \(name)"); exit(1)
            }
            session.selectAIProfile(slot: profile.slot)
            replayDestinationPending = false
            Self.log("replay 手動の宛先: \(profile.name)(slot \(profile.slot))")
        }
        if started, replayURL != nil, let schedule = session.aiScheduleConfiguration, schedule.autoStart {
            Self.log("replay autoStart: \(schedule.name)(slot \(schedule.slot))へ \(session.lastScheduleOptions?.interval ?? 0)秒間隔")
        }
        if started, replayURL != nil, let automatic = replayDebug.automatic {
            do {
                let options = try AIScheduleOptions(prompt: automatic.prompt, interval: automatic.interval,
                                                    workAllowed: session.aiWorkAllowed)
                try session.startAISchedule(options: options,
                    helper: aiHelper)
                Self.log("replay 自動送信開始: \(options.interval)秒")
            } catch { Self.log("replay 自動送信を開始できない: \(error)"); exit(1) }
        }
        if !started, replayURL != nil {
            Self.log("replay を開始できなかったので終了する")
            exit(1)
        }
    }

    /// シートの×は予約ファイルだけを消す。失敗は診断ログだけに残す。
    func removeNextMeeting(id: UUID) {
        do { try nextMeetingStore?.remove(id) }
        catch { Self.log("次の会議を削除できません: \(error)") }
    }

    /// 開始結果が確定してから、シートが使った予約1件だけを消費する。
    func consumeNextMeeting(options: StartSheet.Options?, started: Bool) {
        guard started, let id = options?.nextMeetingID else { return }
        do { try nextMeetingStore?.consume(id: id) }
        catch { Self.log("次の会議を消費できません: \(error)") }
    }

    private func openOutputDir() {
        guard let dir = config?.outputDir else { return }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    /// 書き起こしウィンドウへ渡す前に、アラートのパネルに出ている依頼を足す。パネルは会議をまたいでアプリに1つなので、
    /// 会議のセッションは知らない
    private func applyToWindow(_ snapshot: SessionSnapshot) {
        var snapshot = snapshot
        snapshot.ai?.alertsInPanel = Set(aiAlerts.queue.items.map(\.requestID))
        window?.apply(snapshot)
    }

    private func performReplayDebugActions(_ snapshot: SessionSnapshot) {
        guard replayURL != nil, !performingReplayDebug, !debugTypedPausing,
              snapshot.state == .recording || replayHolding else { return }
        performingReplayDebug = true
        defer { performingReplayDebug = false }
        if let mode = replayDebug.verifyMinutes, let session, let window {
            do { try minutesVerification.step(session: session, window: window, mode: mode) }
            catch { Self.log("replay minutes検証失敗: \(error)") }
        }
        if let session, snapshot.state == .recording {
            while nextDebugTyped < replayDebug.typedEntries.count,
                  replayDebug.typedEntries[nextDebugTyped].seconds <= snapshot.elapsed {
                let entry = replayDebug.typedEntries[nextDebugTyped]
                nextDebugTyped += 1
                if let seconds = entry.pauseSeconds {
                    debugTypedPausing = true
                    session.togglePause()
                    Self.log("replay 手入力: 音声\(session.snapshot.elapsed)秒で一時停止、\(seconds)秒後に投稿")
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(seconds))
                        guard let self else { return }
                        let accepted = session.submitTyped(entry.text)
                        Self.log("replay 一時停止中の手入力: 受理\(accepted)")
                        if accepted, self.replayDebug.verifyTyped {
                            do { try ReplayTypedVerification.capture(session, phase: "paused", window: self.window?.window) }
                            catch { Self.log("replay 一時停止中の検証失敗: \(error)") }
                        }
                        if session.snapshot.state == .paused { session.togglePause() }
                        self.debugTypedPausing = false
                        if self.replayDebug.verifyTyped {
                            do { try ReplayTypedVerification.capture(session, phase: "resumed", window: self.window?.window) }
                            catch { Self.log("replay 再開直後の検証失敗: \(error)") }
                        }
                    }
                    return
                }
                let accepted = session.submitTyped(entry.text)
                Self.log("replay 手入力\(nextDebugTyped): 指定\(entry.seconds)秒、受理\(accepted)")
                if accepted, replayDebug.verifyTyped {
                    do { try ReplayTypedVerification.capture(session, phase: "recording-\(nextDebugTyped)", window: window?.window) }
                    catch { Self.log("replay 手入力の途中保存失敗: \(error)") }
                }
            }
        }
        if replayHolding, snapshot.ai?.conversation?.questions.contains(where: { $0.result != nil }) == true {
            performReplayRename()
        }
        // 停止後は手動の依頼を送れない(ペインを後片付けで閉じるため)。HOLD中の送信はしない。
        // 音声ファイルの仕上げ中だけは送れるので、書き起こしの後に順に送る。
        guard !replayHolding || snapshot.reviewingFile else { return }
        guard !replayDestinationPending, nextDebugQuestion < replayDebug.questions.count, let session else { return }
        if replayDebug.verifyMinutes == "main", !minutesVerification.canAsk(index: nextDebugQuestion) { return }
        let question = replayDebug.questions[nextDebugQuestion]
        guard snapshot.elapsed >= question.seconds else { return }
        do { try ReplayDebugOptions.recoverForNextQuestion(session.aiRecord?.controller, preparing: snapshot.ai?.progress != nil) }
        catch { Self.log("replay AI次質問の接続準備待ち"); return }
        guard session.snapshot.ai?.canSubmit == true else { return }
        // callbackの再入や回答待ちで二重送信しない。送信可能になるまで順番を保って待つ。
        nextDebugQuestion += 1
        let target = session.aiConfiguration
        Self.log("replay AI質問\(nextDebugQuestion): 指定\(question.seconds)秒、音声\(snapshot.elapsed)秒、宛先\(target?.name ?? "-")で送信開始")
        let helper = aiHelper
        session.submitAI(question: question.text, full: false, parent: nil, helper: helper, profile: target)
        // 入口で弾かれると何も起きない。始まったかどうかを残す。
        Self.log("replay AI質問\(nextDebugQuestion): 送信タスク開始 \(session.isAIBusy(slot: target?.slot ?? 1))")
    }
    private func performReplayRename() {
        guard replayHolding, !debugRenamed, let rename = replayDebug.rename, let session else { return }
        debugRenamed = true
        Self.log("replay AI改名: 枡\(rename.slot)")
        session.rename(slot: rename.slot, to: rename.name)
    }

    /// 有効なら先読みし、開始要求と同じTaskを共有する。失敗を永続キャッシュしない。
    private func loadModels() async throws -> DiarizationModels.Loaded {
        if let modelsTask { return try await modelsTask.value }
        Self.log("話者モデルを準備中...")
        let task = Task { try await DiarizationModels.load() }
        modelsTask = task
        do { return try await task.value }
        catch { modelsTask = nil; throw error }
    }

    private func preloadModels() {
        Task { [weak self] in
            do { _ = try await self?.loadModels() }
            catch { Self.log("話者モデルの準備に失敗。録音開始時に再試行します: \(error)") }
        }
    }

    /// 置換辞書を読み直す。個人の辞書とプロジェクトの辞書の両方を読む。
    /// 読めなければ知らせ、前の辞書のまま続ける。仕様は docs/replacement-dictionary.md
    private func reloadDictionary() {
        do { try dictionaries.reloadPersonal() }
        catch {
            Self.log("辞書の読み込みに失敗: \(error)")
            showAlert("辞書ファイルを読み込めません", detail: "\(dictionaries.personalURL.path)\n\(error)")
        }
        if case let .failed(url, error) = dictionaries.refreshProject(minutesPath: currentMinutesPath(), force: true) {
            Self.log("プロジェクトの辞書の読み込みに失敗: \(error)")
            showAlert("プロジェクトの辞書を読み込めません", detail: "\(url.path)\n\(error)")
        }
        applyDictionaries()
    }

    /// 表示中の会議の議事録。会議の議事録がまだ無ければ、パス欄から置いた待機中の指定
    private func currentMinutesPath() -> String? {
        guard let session else { return nil }
        if let store = try? session.previewMinutesStore() { return store.state.minutesPath }
        return session.waitingMinutesPath
    }

    /// 議事録が変わったら、そこから最も近いプロジェクトの辞書へ切り替える。同じ議事録の間はファイルを探さない
    private func refreshProjectDictionary() {
        switch dictionaries.refreshProject(minutesPath: currentMinutesPath()) {
        case .unchanged: return
        case .changed: applyDictionaries()
        case let .failed(url, error):
            Self.log("プロジェクトの辞書の読み込みに失敗: \(error)")
            applyDictionaries()
            // 会議の更新の通知の中から呼ばれるので、モーダルは通知を抜けてから出す
            DispatchQueue.main.async { [weak self] in
                self?.showAlert("プロジェクトの辞書を読み込めません", detail: "\(url.path)\n\(error)")
            }
        }
    }

    /// シートで選んだ登録先を、実際に書く先へ直す。書いても見せたとおりに効かないなら理由を投げる
    private func registrationTarget(variant: String, word: String, target: ReplacementDictionaryTarget,
                                    shownProject: URL?) throws -> ReplacementDictionaryTarget {
        // シートを開いた後に議事録が変わり、見せたプロジェクトの辞書と書き先がずれたら書かない
        if target == .project, dictionaries.projectURL != shownProject { throw ReplacementRegistrationError.projectChanged }
        let target = dictionaries.resolved(target)
        // 個人の辞書へ足しても、同じ聞き違いはプロジェクトの別の語が勝つので効かない
        if let shadowing = dictionaries.shadowingWord(for: variant, word: word, target: target) {
            throw ReplacementRegistrationError.shadowedByProject(variant: variant, word: shadowing)
        }
        return target
    }

    /// AIの提案から選んだ組を辞書ファイルへ書いて当てる。
    /// 手か別の提案で同じ組を登録していたら、書かずに辞書を読み直して当てる。読めなければ組を当てられないので投げる
    private func registerSuggested(_ pair: ReplacementPair, to target: ReplacementDictionaryTarget) throws {
        let url = dictionaries.url(for: target)
        let dictionary: ReplacementDictionary
        do {
            dictionary = try ReplacementDictionaryFile.register(variant: pair.misheard, to: pair.correct, at: url)
            Self.log(target == .project ? "AIの提案をプロジェクトの辞書に登録した" : "AIの提案を辞書に登録した")
        } catch let ReplacementDictionaryFile.FileError.alreadyRegistered(_, word) where word == pair.correct {
            dictionary = try ReplacementDictionaryFile.load(from: url)
        }
        dictionaries.replace(target, with: dictionary)
        applyDictionaries()
    }

    private func saveDecision(_ eventID: String, _ decision: AIReplacementSuggestion.Decision, registering pair: ReplacementPair?) {
        do { try session?.decideReplacement(eventID, decision, registering: pair) }
        catch {
            Self.log("AIの提案の決定を保存できません: \(error)")
            showAlert("提案の決定を保存できません", detail: decision == .registered
                ? "辞書ファイルへの登録は済んでいます。提案は未確定のまま残ります"
                : (error as? CustomStringConvertible)?.description ?? "\(error)")
        }
    }

    /// AIの置換辞書の提案への決定。`pair` は提案のうち登録する部分。「登録」は先に辞書ファイルへ書き、書けたら決定を残す。
    /// 先に辞書を差し替えるので、表示中の会議の文字は戻らない。
    /// 仕様は docs/ai-participant.md の「置換辞書の提案」
    private func decideReplacement(_ eventID: String, _ decision: AIReplacementSuggestion.Decision, _ pair: ReplacementPair) {
        guard let session, let suggestion = session.replacementSuggestion(eventID), suggestion.decision == .pending else { return }
        // 辞書ファイルの語だけで提案と同じ文字になる。手で登録したか、別の提案から同じ語を登録したか、
        // 前の「登録」で書けた後に決定だけを保存できなかった。
        // 却下として残すと、却下の表示のまま次の会議でも置き換わるので、登録として残す
        // 判定はファイルを読み直して行い、読んだ辞書を当てる。エディタで足した組も消した組も、再読込を待たずに見る。
        // 読めなければ登録済みか分からないので、却下を残さない
        // 個人の辞書とプロジェクトの辞書の両方を見る
        if decision == .rejected {
            var reloaded = dictionaries
            do { try reloaded.reloadPersonal() }
            catch {
                Self.log("却下の前に辞書ファイルを読めません: \(error)")
                showAlert("提案を却下できません", detail: "辞書ファイルを読み込めません。\n\(dictionaries.personalURL.path)\n\(error)")
                return
            }
            if case let .failed(url, error) = reloaded.refreshProject(minutesPath: currentMinutesPath(), force: true) {
                Self.log("却下の前にプロジェクトの辞書を読めません: \(error)")
                showAlert("提案を却下できません", detail: "プロジェクトの辞書を読み込めません。\n\(url.path)\n\(error)")
                return
            }
            dictionaries = reloaded
            applyDictionaries()
            let covering = ReplacementSuggestions.covering(suggestion.event, by: session.fileDictionary)
            if !covering.isEmpty {
                showAlert("辞書ファイルに登録済みです",
                          detail: "\(covering.map { "「\($0.text)」" }.joined())が辞書ファイルにあります。取り消すときは辞書ファイルを直してください")
                // 2つ以上の語に分かれるときは1組で表せないので、提案の全体として残す
                saveDecision(eventID, .registered, registering: covering.count == 1 ? covering[0] : nil)
                return
            }
        }
        if decision == .registered {
            // 提案の「登録」はプロジェクトの辞書へ書く。無ければ個人の辞書
            do { try registerSuggested(pair, to: dictionaries.resolved(.project)) }
            catch {
                Self.log("AIの提案を辞書に登録できません: \(error)")
                showAlert("辞書に登録できません", detail: (error as? CustomStringConvertible)?.description ?? "\(error)")
                return
            }
        }
        saveDecision(eventID, decision, registering: pair)
    }

    /// 一覧の「すべてこの会議だけ」。辞書ファイルへは書かないので、決定を残すだけ。
    /// 仕様は docs/replacement-dictionary.md の「提案の一覧」
    private func decideMeetingOnly(_ eventIDs: [String]) {
        guard let session else { return }
        do { try session.decideMeetingOnly(eventIDs) }
        catch {
            Self.log("AIの提案の決定を保存できません: \(error)")
            showAlert("提案の決定を保存できません", detail: (error as? CustomStringConvertible)?.description ?? "\(error)")
        }
    }

    private func applyDictionaries() {
        let dictionary = dictionaries.dictionary
        // 個人とプロジェクトの両方にある語は1つにする
        var seen = Set<[UInt8]>()
        window?.dictionaryWords = dictionary.entries.map(\.word).filter { seen.insert(Array($0.utf8)).inserted }
        window?.projectDictionaryURL = dictionaries.projectURL
        session?.update(dictionary: dictionary)
    }

    private func reloadConfig() {
        // 辞書は設定と別のファイル。設定が読めなくても辞書は読み直す
        reloadDictionary()
        let config: ResolvedConfig
        do {
            config = try Self.loadConfig()
        } catch {
            Self.log("設定の再読込に失敗: \(error)")
            showAlert("設定を再読込できません", detail: "\(error)")
            return
        }
        self.config = config
        session?.update(config: config)
        registerHotkeys(config)
        Self.log("設定を再読込した")
    }

    /// AI設定と違い、キーは会議に属さないので再読込ですぐ差し替える。
    /// 録音外でも登録したままにし、押されたら効かない理由を返す(押して何も起きない、を作らない)
    private func registerHotkeys(_ config: ResolvedConfig) {
        // replayは利用者が起動中の本体とキーを奪い合わないよう登録しない
        guard replayURL == nil else { return }
        let wanted: [(key: String, hotkey: GlobalHotkey?, handler: (GlobalHotkey) -> Void)] = [
            ("manualSendHotkey", config.manualSendHotkey, { [weak self] in self?.session?.sendManualDraft(trigger: .hotkey($0)) }),
            ("screenCaptureHotkey", config.screenCaptureHotkey, { [weak self] in self?.session?.toggleScreenCapture(hotkey: $0) }),
            ("screenCaptureNowHotkey", config.screenCaptureNowHotkey, { [weak self] in self?.session?.captureScreenNow(hotkey: $0) }),
            // ピンはウィンドウの状態なので、録音していなくても効かせる
            ("pinWindowHotkey", config.pinWindowHotkey, { [weak self] _ in self?.window?.togglePinFromHotkey() }),
        ]
        let changed = wanted.filter { $0.hotkey != hotkeys[$0.key]?.hotkey }
        // 替わる方を先に全部外してから登録する。再読込でキーを入れ替えても、外す前の自分のキーとぶつからない
        for item in changed {
            hotkeys[item.key]?.registration.unregister()
            hotkeys[item.key] = nil
        }
        for item in changed {
            guard let hotkey = item.hotkey else { continue }
            let handler = item.handler
            hotkeys[item.key] = registerHotkey(hotkey, key: item.key) { handler(hotkey) }
        }
    }

    private func registerHotkey(_ hotkey: GlobalHotkey, key: String,
                                handler: @escaping () -> Void) -> (hotkey: GlobalHotkey, registration: GlobalHotkeyRegistration)? {
        guard let registration = GlobalHotkeyRegistration(hotkey, handler: handler) else {
            Self.log("グローバルキー \(hotkey.display) を登録できない")
            showAlert("グローバルキー \(hotkey.display) を登録できません",
                      detail: "他のアプリが同じキーを使っています。設定の \(key) を別のキーにしてください。")
            return nil
        }
        return (hotkey, registration)
    }

    private func showAlert(_ message: String, detail: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = detail
        alert.runModal()
    }

    /// 閉じる・Esc・外側クリックは表示だけを閉じる。送信準備やAIの実行は継続する。
    func dismissAISheet() {
        session?.endAIDraft(); aiSheet = nil; aiSheetSlot = nil
    }

    func showAISheet(parent: UUID?, resend: UUID? = nil) {
        guard let session, session.snapshot.canSubmitAI, let window = window?.window else { return }
        let questions = session.aiRecord?.controller.conversation.questions
        // 失敗した依頼はそのまま送り直せるよう、送信文・親・作業許可を元requestから戻す。
        let source = resend.flatMap { id in questions?.first { $0.request.id == id } }
        let parent = parent ?? source?.request.envelope.participant.inReplyToRequestID
        // 確認への返答と再送はシート全体を元質問の宛先へ固定する。送信先だけ直しても、
        // 送信可否・進捗・範囲・ペイン操作・表題が現在の選択を見ていては噛み合わない。
        if parent == nil && resend == nil && aiSheet == nil { session.selectManualSheetDestination() }
        guard let config = (resend ?? parent).flatMap({ session.aiProfile(forRequest: $0) }) ?? session.aiConfiguration else { return }
        let fixed = parent != nil || resend != nil
        if let aiSheet { aiSheet.window.makeFirstResponder(aiSheet.window.firstResponder); return }
        if let scheduleSheet { self.window?.show(); scheduleSheet.focus(); return }
        if let source {
            session.updateAIDraft(source.request.displayQuestion)
            session.updateAIWorkAllowed(source.request.envelope.participant.workAllowed)
        }
        session.beginAIDraft(slot: config.slot)
        let snapshot = session.snapshot
        let question = parent.flatMap { id in questions?.first { $0.request.id == id } }
        let slot = config.slot
        let range = session.aiRangePreview(full: false, slot: slot)
        let sheet = AIQuestionSheet(participant: config.participantName, parentNumber: question?.request.number,
            draft: fixed ? session.aiDraft : session.manualDraft(for: config), voice: snapshot.voiceQuestionPlaceholder,
            range: range, tentative: snapshot.tentativeText != nil,
            canSubmit: snapshot.ai?.canSubmit(slot: slot) == true, confirmation: question?.result?.body,
            workAllowed: session.aiWorkAllowed, fixedSlot: fixed ? slot : nil, alwaysPrompt: config.alwaysPrompt)
        sheet.updateDestinations(session.aiDestinationItems, selected: slot, participant: config.participantName)
        sheet.update(progress: snapshot.ai?.progress(slot: slot), canSubmit: snapshot.ai?.canSubmit(slot: slot) == true,
                     appending: !fixed && snapshot.ai?.appendingSlots.contains(slot) == true,
                     workAllowed: snapshot.ai?.appendingWorkAllowed(slot: slot))
        // 紐づけがsessionの選択を先に変えても、表示していた宛先へ編集内容を保存する。
        var displayedSlot = slot
        // 宛先の選び直しで動かすもの。
        let applyDestination: @MainActor (Int) -> Void = { [weak self, weak sheet] chosen in
            guard let sheet, session.meetingAIProfiles.contains(where: { $0.slot == chosen }) else { return }
            session.updateManualDraft(sheet.draft, slot: displayedSlot)
            session.selectAIProfile(slot: chosen)
            guard let profile = session.aiConfiguration else { return }
            displayedSlot = profile.slot
            sheet.restoreDraft(session.manualDraft(for: profile))
            sheet.updateAlwaysPrompt(profile.alwaysPrompt)
            // シートが持つ枠も選び直しに追随させる。開始処理と抑制判定の対象を揃える。
            session.beginAIDraft(slot: profile.slot)
            self?.aiSheetSlot = profile.slot
            sheet.updateDestinations(session.aiDestinationItems, selected: profile.slot, participant: profile.participantName)
            // 選択前のemitは旧owningSlotで可否を描く。一時停止中も次の発話を待たず更新する。
            sheet.update(progress: session.snapshot.ai?.progress(slot: profile.slot),
                          canSubmit: session.snapshot.ai?.canSubmit(slot: profile.slot) == true,
                          warning: session.snapshot.ai?.warning,
                          appending: session.snapshot.ai?.appendingSlots.contains(profile.slot) == true,
                          workAllowed: session.snapshot.ai?.appendingWorkAllowed(slot: profile.slot))
        }
        if !fixed { sheet.onDestination = applyDestination }
        sheet.onDraft = {
            if fixed { session.updateAIDraft($0) }
            else { session.updateManualDraft($0, slot: displayedSlot) }
        }
        sheet.onWorkAllowedChange = { session.updateAIWorkAllowed($0) }
        // 返答シートは親の枠に固定。それ以外は開いている間の選び直しへ追随する。
        sheet.rangePreview = { session.aiRangePreview(full: $0, slot: fixed ? slot : session.aiConfiguration?.slot) }
        sheet.onCancel = { [weak self, weak sheet] in
            if !fixed, let sheet { session.updateManualDraft(sheet.draft, slot: displayedSlot) }
            self?.dismissAISheet()
        }
        sheet.onPane = { session.showAIPane(slot: fixed ? slot : session.aiConfiguration?.slot) }
        sheet.onSubmit = { [weak self] text, full in
            if !fixed { session.updateManualDraft(text, slot: displayedSlot) }
            guard let self else { return }
            let helper = self.aiHelper
            let target = fixed ? config : session.aiConfiguration
            self.aiSheetSlot = target?.slot
            session.submitAI(question: text, full: full, parent: parent, helper: helper, profile: target,
                             updateManualDestination: !fixed)
        }
        aiSheet = sheet; aiSheetMeetingID = session.aiMeetingID
        aiSheetSlot = slot
        self.window?.show(); sheet.present(on: window)
    }
    func showScheduleSheet() {
        guard let session, let config = session.aiConfiguration, let parent = window?.window,
              session.snapshot.state == .recording || session.snapshot.state == .paused,
              // 音声ファイルの書き起こし中は周期の送信を後から足さない。AIへは仕上げで頼む。
              !session.snapshot.transcribingFile,
              aiSheet == nil, scheduleSheet == nil else { return }
        let target = session.aiScheduleConfiguration ?? config
        let helper = aiHelper
        let sheet = AIScheduleSheet(session: session, profile: target)
        sheet.onCancel = { [weak self] in self?.scheduleSheet = nil }
        sheet.onStart = { [weak self, weak sheet] options in
            do {
                try session.startAISchedule(options: options,
                    helper: helper,
                    profile: session.aiScheduleConfiguration)
                sheet?.close(); self?.scheduleSheet = nil
            } catch {
                Self.log("自動送信を開始できません: \(error)")
                if case AIError.invalid(let reason) = error {
                    sheet?.update(warning: reason)
                } else { sheet?.update(warning: "開始できませんでした。録音状態を確認して、もう一度開始してください") }
            }
        }
        scheduleSheet = sheet; scheduleSheetMeetingID = session.aiMeetingID
        window?.show(); sheet.present(on: parent)
    }

    // MARK: - 補助

    private static func writeClipboard(_ prompt: String) -> Bool {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString(prompt, forType: .string)
    }

    /// `--config <path>` で設定ファイルを差し替えられる(開発・検証用。既定は ~/.config/kikigaki/config.toml)
    nonisolated static func configPath() -> URL {
        argument(after: "--config").map { URL(fileURLWithPath: $0) } ?? ConfigLoader.defaultPath()
    }

    nonisolated static func dictionaryPath() -> URL {
        ReplacementDictionaryFile.url(nextTo: configPath())
    }

    nonisolated static func loadConfig() throws -> ResolvedConfig {
        ResolvedConfig(config: try ConfigLoader.load(from: configPath()))
    }

    nonisolated private static func argument(after flag: String) -> String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    nonisolated static func log(_ message: String) {
        FileHandle.standardError.write(Data("Kikigaki: \(message)\n".utf8))
    }
}
