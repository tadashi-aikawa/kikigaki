import AppKit
import FluidAudio
import Foundation
import KikigakiCore

/// 音声スレッド側の消費ループから読む一時停止フラグ
final class PauseFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var clock = RecordedAudioClock(startedAt: Date())
    var timeline: MeetingTimeline { lock.withLock { clock.timeline } }
    var audioTime: Double { lock.withLock { Double(clock.acceptedSamples) / 16000 } }

    func reset(startedAt: Date) {
        lock.withLock { clock = RecordedAudioClock(startedAt: startedAt) }
    }
    func pause(at date: Date = Date()) {
        lock.withLock { clock.pause(at: date) }
    }
    func resume(at date: Date = Date()) {
        lock.withLock { clock.resume(at: date) }
    }

    func acceptGap(sampleCount: Int, start: Date, end: Date, into continuation: AsyncStream<[Float]>.Continuation) {
        lock.withLock {
            // 再接続待ちの途中に一時停止・再開していても、その秒数を二重に数えない。
            var remaining = clock.acceptGap(sampleCount: sampleCount, start: start, end: end)
            // まだ一時停止中でも、停止前に欠落した分だけは記録する。
            while remaining > 0 {
                let count = min(8000, remaining)
                continuation.yield(Array(repeating: 0, count: count)); remaining -= count
            }
        }
    }

    func accept(_ chunk: [Float], into continuation: AsyncStream<[Float]>.Continuation) {
        lock.withLock {
            // 計数とyieldを一体にして、再開操作をまたいでチャンクの位置が入れ替わらないようにする。
            if clock.accept(sampleCount: chunk.count) { continuation.yield(chunk) }
        }
    }
}

/// 消費ループが終了時に返すもの
private struct PipelineResult {
    var fedSamples = 0
    var frozen: [Int?] = []
    /// 1回でも書けなかったWAVは行の時刻と位置がずれうる。発言の再生の音源にしない
    var wavWriteFailed = false
}

private struct SpeakerTranscript {
    var tokens: [TimedToken] = []
    var speakers: [Int?] = []
    var finalCount = 0
    var accurateFinalCount: Int
    var frozenCount = 0
}

/// 会議1本の録音〜保存の流れ。音源→(WAV)+話者判別+文字起こし→突き合わせ→表示、停止で Markdown を保存
@MainActor
final class MeetingSession {
    private(set) var snapshot = SessionSnapshot()
    var onChange: ((SessionSnapshot) -> Void)?

    private var config: ResolvedConfig
    /// 表示中の会議に当てる置換辞書。辞書ファイルの辞書に、その会議のAIの提案のうち提案中のものを重ねる。
    /// 会議に固定せず、再読込・「辞書に登録」・提案の取り込みと決定ですぐ差し替える。仕様は docs/replacement-dictionary.md
    private(set) var dictionary = ReplacementDictionary.empty
    /// 辞書ファイルの辞書。提案の取り込みで、登録済みの聞き違いを見分けるのに使う
    private(set) var fileDictionary = ReplacementDictionary.empty
    private let replacementCache = ReplacementCache()
    private let models: () async throws -> DiarizationModels.Loaded
    private let log: (String) -> Void
    static let diarizationDefaultsKey = "KikigakiDiarizationEnabled"
    private let diarizationDefaults: UserDefaults?
    private var nextDiarizationEnabled: Bool

    private var source: AudioSource?
    private var samplesIn: AsyncStream<[Float]>.Continuation?
    private var consumer: Task<PipelineResult, Never>?
    private var transcriber: AppleTranscriber?
    private var diarizer: SpeakerDiarizer?
    private var wav: WavWriter?
    private let pause = PauseFlag()
    private var startedAt = Date()
    /// 停止後に話者名を付け直して保存し直すために持つ
    private var archive: MeetingArchive?
    /// 直前の保存で音量の記録だけ書けなかったか。本文の成否は `snapshot.saved`
    private var levelsSaveFailed = false
    /// 録音中の途中保存。archiveは停止後の再保存の判定に使うので、録音中は作らずこちらで書く
    private var interimSave = InterimSave()
    private var interimSaveTask: Task<Void, Never>?
    private var interimSaveIntervalSeconds = ResolvedConfig.defaultAutoSaveIntervalSeconds
    /// 音声ファイルの書き起こしの間だけApp Napを止める
    private var fileActivity: NSObjectProtocol?
    private var audioLevelMeter: AudioLevelMeter?
    static let audioExclusionDefaultsKey = "KikigakiAudioExclusion"
    private var audioExclusion = AudioExclusion()
    private var showAudioLevels = false
    private struct AudioInterval: Hashable { let start: Double; let end: Double }
    private var cachedAudioLevels: [AudioInterval: Double?] = [:]
#if DEBUG
    private(set) var audioLevelCalculationCount = 0
#endif
    private var speakerMapping = SpeakerMapping()
    /// 話者の割当と固定の検証用の書き出し。DEBUGの環境変数を録音開始で読んで会議ごとに固定する
    private var trialDump: SpeakerTrialDump?
    private var liveSource = SpeakerTranscript(accurateFinalCount: 0)
    private var lastUndiarizedDraw = -Double.infinity
    private var lastUndiarizedFinalCount = 0
    private var pendingUndiarizedDraw: Task<Void, Never>?
    /// 声以外の行。手入力と、公開済みの画面の記録の行。投稿・公開の順に持つ。
    private var typedEntries: [Utterance] = []
    /// 開始シートで選んだディスプレイ。次の録音の開始で使い、開始と同時に消す。音声ファイルとreplayでは撮らない。
    var pendingScreenDisplay: ScreenDisplay?
    /// この会議の画面の記録。録音できる会議では「撮らない」で始めても作り、録音中に対象を替える。
    /// 音声ファイルの書き起こしとreplayはnil。仕様は docs/screen-capture.md
    private var screenRecorder: ScreenRecorder?
    /// 録音中の画面の記録の対象と、ヘッダーの表示。開始シートの選択も録音中の選び直しも `selectScreen` の1本の入口を通す。
    /// 会議ごとの値で、次の開始シートへは引き継がない。設定ファイルにも書き戻さない。
    private var screenTarget = ScreenTarget<ScreenDisplay>()
    private var screenHealth = ScreenCaptureHealth()
    /// 書き込みを終え、公開を待っている自動の画面。無音の間の画面はここに残し、話し始めに最後の1枚だけを出す。
    /// 会議ごとのメモリだけの値で、`screenRecorder` を替えるときに必ず捨てる。仕様は docs/screen-capture.md の「無音の間の保留」
    private var screenHold = ScreenSilenceHold<HeldScreen>()
    /// order: 自動と「いま撮る」を合わせた受付の番号。行の挿入位置を決める
    private struct HeldScreen { let entry: Utterance; let url: URL; let order: Int }
    /// `typedEntries` の各行の受付の番号。行と同じ添字で並び、小さい順を保つ。このセッションのメモリにだけ持ち、保存しない。
    /// - 画面の行: その画面の受付の番号
    /// - 手入力とイベントの行: 足したときまでに受け付けた保存の数。番号がこれより小さい画面は、この行より前に受け付けている
    /// 遅れて届いた画面は、自分の番号より大きい最初の行の前へ置く。境界で公開した画面や手入力より前に受け付けた画面も、受付の順に並ぶ。
    private var entryOrders: [Int] = []
    /// 消せなかった公開しない画像。片付けのときに消し直す。会議をまたいで持つ。パスは絶対パスなので、古い会議の保存先を指したまま消し直せる。
    private var undeletedScreenFiles: [URL] = []
    /// 公開しなかった画像を消す。初期化のときだけ差し替えられる。検証で失敗を差し込むため。
    private let removeScreenFile: (URL) throws -> Void
    /// 画面の記録の開始・一時停止・停止を、操作した順に1本で流す。素早い一時停止と再開で、後の開始を先の停止が止めないため。
    private var screenOperation: Task<Void, Never>?
    /// 画面の眠りと目覚めの知らせの登録。セッションはアプリと同じ寿命なので外さない。
    private var screenSleepObservers: [NSObjectProtocol] = []
    private var finalTokens: [TimedToken] = []
    /// 話者区間。録音中は消費タスクが判定を進めたときに `consumedAudioTime` と同じ更新で受け取り、
    /// 停止後は最終判定を持つ。MainActor から話者判別のエンジンへ直接触れないための置き場
    private var speakerSegments: [SpeakerSegment] = []
    private var preparationID = UUID()
    private var handoff = HandoffHistory()
    private let diagnostics = Diagnostics()
    private let aiStore: AIRecordStore?
    private(set) var waitingMinutesPath: String?
    func previewMinutesStore() throws -> MinutesStore? {
        guard let url = snapshot.markdownURL, let aiStore else { return nil }
        let store = try aiStore.minutesStores.store(meetingID: handoff.meetingID, markdownURL: url)
        if let waiting = waitingMinutesPath {
            waitingMinutesPath = nil
            // 成否にかかわらず自動適用は1回。失敗はstoreの警告に残し、人が再確定する。
            do { try store.select(waiting) }
            catch { log("議事録の指定を引き継げません: \(error)") }
        }
        return store
    }
    func selectMinutes(_ path: String?) throws {
        if let store = try previewMinutesStore() { try store.select(path) }
        else {
            if let path { try MinutesPath.validate(path) }
            waitingMinutesPath = path
        }
        emit()
    }
    /// 開始シートが決めた議事録。**シートを出したら必ず設定し、「指定なし」も区別する。**
    /// 未指定(nil)なら、パス欄から置いた待機指定をそのまま使う。
    private struct PendingMinutes { let path: String? }
    private var pendingMinutes: PendingMinutes?
    /// 開始シートで決めた議事録。**この場では表示中の会議のstoreへ当てない。**
    /// 停止後も前の会議のMarkdownは残るので、いま当てると前の会議の議事録になってしまう。
    /// 次の録音の開始で待機指定へ移し、`previewMinutesStore` が引き継ぐ。
    func prepareMinutes(_ path: String?) throws {
        if let path { try MinutesPath.validate(path) }
        pendingMinutes = PendingMinutes(path: path)
    }
    /// 会議開始時に固定したプロファイル。並び順が宛先ポップアップの並びになる
    private(set) var meetingAIProfiles: [ResolvedAIConfig] = []
    /// 手動実行シート内で選んだ、その送信の宛先。
    private var meetingAI: ResolvedAIConfig?
    /// 開始シートの宛先。通常の手動シートから送信に成功したら、その宛先へ切り替える。
    private(set) var meetingManualAI: ResolvedAIConfig? {
        didSet { autoSendPhraseState.replacePhrases(meetingManualAI?.autoSendPhrases ?? meetingAutoSendPhrases) }
    }
    struct PendingManualDestination { let slot: Int? }
    var pendingManualDestination: PendingManualDestination?
#if DEBUG
    func setMeetingManualDestination(slot: Int?) {
        meetingManualAI = meetingAIProfiles.first { $0.slot == slot }
        emit()
    }
#endif
    func selectManualSheetDestination() {
        meetingAI = meetingManualAI ?? meetingAIProfiles.first
        emit()
    }
    /// 自動送信の宛先。手動と別に覚え、別プロファイルなら同時に使える
    private var scheduleAI: ResolvedAIConfig?
    /// 送信の進行はプロファイルごとに持つ。会議に1つだと、Aの確定待ちや起動待ちの間
    /// Bへ送れなくなり、手動と自動を同時に使えるという契約が崩れる。
    private var aiTasks: [Int: Task<Void, Never>] = [:]
    private var aiSubmissionOwners: [Int: UUID] = [:]
    private var aiSubmissionTriggers: [Int: AIParticipantContext.Trigger] = [:]
    private var cancelledAutomaticOwners: [Int: UUID] = [:]
    private var aiSchedule: AIScheduleState?
    private var autoSendPhraseState: AutoSendPhraseState
    private var meetingAutoSendPhrases: [String]
    /// 現在の手動宛先で有効な設定表記。宛先の切替に追従し、再読込は次の会議から反映する。
    private var voiceCueDisplayPhrases: [String] {
        meetingManualAI?.autoSendPhrases ?? meetingAutoSendPhrases
    }
    var notifyVoiceCue: (VoiceCueFeedback) -> Void = { _ in }
    var notifyHotkey: (VoiceCueFeedback) -> Void = { _ in }
    /// 画面の記録のグローバルキーの通知の本文。表題は手動送信のキーと同じ
    var notifyScreenHotkey: (String) -> Void = { _ in }
    /// グローバルキーの「いま撮る」で画像を取れた。撮っているディスプレイのバッジで知らせる
    var notifyScreenCaptured: () -> Void = {}
    /// グローバルキーで入れ直す先を決める材料。検証で差し替える
    var connectedScreenDisplays: () -> [ScreenDisplay] = { ScreenDisplay.connected() }
    var mainScreenDisplayID: () -> CGDirectDisplayID? = { CGMainDisplayID() }
    var lastSheetScreenDisplayName: () -> String? = {
        UserDefaults.standard.string(forKey: StartSheet.lastScreenDisplayDefaultsKey)
    }
    /// 合図の音は返事のnotifySoundと独立。テストでは音を捕捉する。
    var playAutoSendSound: (Bool) -> Void = { sent in
        NSSound(named: sent ? "Pop" : "Basso")?.play()
    }
    private var rangeAutomaticSlot: Int?
#if DEBUG
    func setMinutesPreparationForTesting() {
        handoff = HandoffHistory()
        // start() と同じ順で、開始シートの指定を待機指定へ移す。
        if let pendingMinutes { waitingMinutesPath = pendingMinutes.path }
        pendingMinutes = nil
        snapshot = SessionSnapshot(state: .preparing)
    }
    func completeMinutesPreparationForTesting(at url: URL) throws {
        snapshot.state = .recording; snapshot.markdownURL = url
        _ = try previewMinutesStore()
    }
    private(set) var scheduleLinesBuildCount = 0
#endif
    private var aiScheduleTimer: Timer?
    private var aiScheduleHelper: URL?
    /// 同梱CLIの置き場。録音開始で自動送信を始めるときに使う。バンドル実行でない検証では差し替える
    var automaticHelper: URL? = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/kikigaki-cli") {
        didSet { emit() }
    }
    /// replayだけで使う間隔の上書き。分単位の設定値では実行時間に収まらない
    var automaticIntervalOverride: Double?
    /// 開始シートで決めた自動送信。**シートを出したら必ず設定する。**
    /// `slot` が nil なら「送らない」で、設定の `autoStart` も使わない。
    /// この値そのものは設定ファイルへ書き戻さず、次の録音へも持ち越さない。
    struct PendingAutomaticSchedule { let slot: Int?; let options: AIScheduleOptions? }
    var pendingAutomaticSchedule: PendingAutomaticSchedule?
    private var aiScheduleWarning: String?
    /// 停止後の返事待ちの上限。超えたら待たずにペインを閉じる。人が答えない確認質問と、
    /// 返事の来ない依頼を無限に待たないための値。検証では短くする
    var aiPaneCloseTimeout: TimeInterval = 600
    /// 後片付けの判定周期
    var aiPaneClosePollInterval: TimeInterval = 0.5
    /// 会議ごとの後片付け。次の会議を止めても、前の会議の後片付けは取り消さずに続ける
    private var aiCleanupTasks: [UUID: Task<Void, Never>] = [:]
    /// 開いている手動シートが持つ枠。抑制も譲りもこの枠だけに効かせる
    private var manualAISheetSlot: Int?
    private(set) var lastScheduleOptions: AIScheduleOptions?
    private var scheduleDrafts: [Int: AIScheduleSheet.Draft] = [:]
    func updateScheduleDraft(_ value: AIScheduleSheet.Draft, slot: Int) { scheduleDrafts[slot] = value }
    func scheduleDraft(for profile: ResolvedAIConfig) -> AIScheduleSheet.Draft {
        scheduleDrafts[profile.slot] ?? .init(prompt: profile.scheduledPrompt, minutes: profile.autoIntervalMinutes,
                                             workAllowed: profile.allowWork)
    }
    private enum AIPhase { case confirmationWait, preparingAndSending }
    private var aiPhases: [Int: AIPhase] = [:]
    private var pendingAIDispatch: [Int: UUID] = [:]
    /// requestの取消対象を、その送信を始めた所有者へ結び付ける。
    private var aiRequestOwners: [UUID: UUID] = [:]
    private var aiProgresses: [Int: String] = [:]
    /// 議事録プレビューの強調の基準。依頼の送信と編集の観測でだけ置き直す。
    private var minutesHighlight = MinutesHighlightBaseline()
    private var aiWarning: String?
    private(set) var aiDraft = ""
    /// 通常の手動依頼は自動と独立して宛先ごとに保持する。空文字も編集済みとして扱う。
    private var manualDrafts: [Int: String] = [:]
    func manualDraft(for profile: ResolvedAIConfig) -> String {
        manualDrafts[profile.slot] ?? profile.initialPrompt
    }
    func updateManualDraft(_ text: String, slot: Int) { manualDrafts[slot] = text }
    private(set) var aiWorkAllowed: Bool
    private var aiCompleted: UUID?
    private var consumedAudioTime: Double = 0
    var aiMeetingID: UUID { handoff.meetingID }
    var aiRecord: AIRecordStore.Record? { aiStore?.records[handoff.meetingID] }
    /// 取り止めの後始末が登録簿まで届いたかの検証に使う
    var aiStoreForTesting: AIRecordStore? { aiStore }
    var aiConfiguration: ResolvedAIConfig? { meetingAI }
    /// 自動送信の宛先。手動と独立に覚えるので、手動をBへ変えても自動はAのままにする
    var aiScheduleConfiguration: ResolvedAIConfig? { scheduleAI }
    /// 共通設定を引く先。宛先の選択では動かない
    var aiPrimaryConfiguration: ResolvedAIConfig? { meetingAIProfiles.first }

    /// 宛先を選び直す。会議の固定プロファイルとその場限りの接続先だけを受け付ける。
    func selectAIProfile(slot: Int, forSchedule: Bool = false) {
        guard let profile = meetingAIProfiles.first(where: { $0.slot == slot }) else { return }
        if forSchedule { scheduleAI = profile } else { meetingAI = profile }
        emit()
    }

    /// そのrequestを送ったプロファイル。確認への返答は元質問の宛先へ固定する
    func aiProfile(forRequest id: UUID) -> ResolvedAIConfig? {
        guard let slot = aiRecord?.controller.conversation.questions.first(where: { $0.request.id == id })?
            .request.envelope.participant.profileSlot else { return nil }
        return meetingAIProfiles.first { $0.slot == slot }
    }

    /// この会議の保存先
    var aiContextRoot: URL? { snapshot.markdownURL?.deletingLastPathComponent() }

    /// 宛先ポップアップへ並べる項目
    var aiDestinationItems: [AIDestinationPicker.Item] {
        meetingAIProfiles.map(AIDestinationPicker.Item.init(profile:))
    }

    /// その枠を会議側が使っている(送信中)。
    func isAIBusy(slot: Int) -> Bool { aiTasks[slot] != nil }

    /// 会議をまたいで引き継がないAIの状態。録音開始のたびにここを通す。
    /// 宛先の選択も前の会議のものを残さない。
    private func resetMeetingAIState(_ meetingConfig: ResolvedConfig) {
        snapshot.speakerReveals = []
        meetingAutoSendPhrases = meetingConfig.autoSendPhrases
        autoSendPhraseState = AutoSendPhraseState(phrases: meetingConfig.autoSendPhrases)
        scheduleDrafts = [:]
        manualDrafts = [:]
        meetingAIProfiles = meetingConfig.aiProfiles
        let manualSlot = pendingManualDestination.map(\.slot) ?? meetingConfig.aiProfiles.first?.slot
        meetingManualAI = meetingConfig.aiProfiles.first { $0.slot == manualSlot }
        pendingManualDestination = nil
        meetingAI = meetingConfig.aiProfiles.first; scheduleAI = meetingConfig.aiProfiles.first
        aiDraft = ""; aiWarning = nil; aiCompleted = nil
        pendingAIDispatch = [:]
        aiRequestOwners = [:]
        minutesHighlight = MinutesHighlightBaseline()
        aiWorkAllowed = meetingConfig.ai?.allowWork ?? true
    }

    init(config: ResolvedConfig, models: @escaping () async throws -> DiarizationModels.Loaded, log: @escaping (String) -> Void,
         aiStore: AIRecordStore? = nil, diarizationDefaults: UserDefaults? = nil,
         removeScreenFile: @escaping (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }) {
        self.config = config
        self.removeScreenFile = removeScreenFile
        meetingAutoSendPhrases = config.autoSendPhrases
        autoSendPhraseState = AutoSendPhraseState(phrases: config.aiProfiles.first?.autoSendPhrases ?? config.autoSendPhrases)
        self.aiStore = aiStore; meetingAIProfiles = config.aiProfiles
        meetingManualAI = config.aiProfiles.first
        // 手動と自動の宛先はどちらも先頭で独立に初期化する。
        meetingAI = config.aiProfiles.first; scheduleAI = config.aiProfiles.first
        aiWorkAllowed = config.ai?.allowWork ?? true
        self.models = models
        self.log = log
        self.diarizationDefaults = diarizationDefaults
        nextDiarizationEnabled = diarizationDefaults?.object(forKey: Self.diarizationDefaultsKey) as? Bool ?? true
        if let data = diarizationDefaults?.data(forKey: Self.audioExclusionDefaultsKey),
           let saved = try? JSONDecoder().decode(AudioExclusion.self, from: data) { audioExclusion = saved }
        snapshot.speakers = config.speakers
        snapshot.participantsKey = config.participantsKey
        aiStore?.onChange = { [weak self] in self?.aiChanged() }
        observeScreenSleep()
        emit()
    }

    /// Macのスリープの手前と画面だけのスリープで画面の記録を中断し、目覚めたら続ける。
    /// Macの目覚めの後も画面が眠ったままのことがあるので、Macと画面の両方の目覚めで試す。続けるかは `ScreenRecorder.wake` が決める。
    private func observeScreenSleep() {
        let center = NSWorkspace.shared.notificationCenter
        let observe = { (name: Notification.Name, action: @escaping @MainActor (MeetingSession) -> Void) -> NSObjectProtocol in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { if let self { action(self) } }
            }
        }
        screenSleepObservers = [
            observe(NSWorkspace.willSleepNotification) { $0.screensDidSleep() },
            observe(NSWorkspace.screensDidSleepNotification) { $0.screensDidSleep() },
            observe(NSWorkspace.didWakeNotification) { $0.screensDidWake() },
            observe(NSWorkspace.screensDidWakeNotification) { $0.screensDidWake() },
        ]
    }

    /// 設定の再読込。次の会議から反映する(進行中の会議の保存先は開始時に確定済み)
    func update(config: ResolvedConfig) {
        self.config = config
        snapshot.speakers = config.speakers
        snapshot.participantsKey = config.participantsKey
        emit()
    }

    /// 置換辞書の差し替え。録音中の会議は最初の行から、停止後にウィンドウへ出ている会議は保存し直して当て直す。
    /// AIへ送り済みの文と、ほかの保存済みの会議は変わらない
    func update(dictionary: ReplacementDictionary) {
        fileDictionary = dictionary
        if applyEffectiveDictionary() { emit() }
    }

    /// 辞書ファイルの辞書へ、表示中の会議の提案中の組を重ねたもの。仕様は docs/ai-participant.md の「置換辞書の提案」
    private var effectiveDictionary: ReplacementDictionary {
        let suggestions = aiRecord?.controller.conversation.appliedReplacementSuggestions ?? []
        guard !suggestions.isEmpty else { return fileDictionary }
        return ReplacementSuggestions.overlay(fileDictionary, with: suggestions)
    }

    /// 当てる辞書が変わったら当て直す。変わったらtrue。表示の更新は呼び手が行う
    @discardableResult
    private func applyEffectiveDictionary() -> Bool {
        let dictionary = effectiveDictionary
        guard self.dictionary != dictionary else { return false }
        self.dictionary = dictionary
        if snapshot.state == .recording || snapshot.state == .paused {
            refreshLive()
            // 当て直しで変わった過去の行を、新しい声の合図として送らない
            autoSendPhraseState.acknowledge(snapshot.utterances)
        } else if var archive {
            let replaced = dictionary.apply(to: archive.original.utterances)
            guard replaced != archive.original.utterances else { return true }
            archive.original.utterances = replaced
            self.archive = archive
            save()
        }
        return true
    }

    /// AIの提案への人の決定。登録は辞書ファイルへ書けた後に呼ぶ
    func decideReplacement(_ eventID: String, _ decision: AIReplacementSuggestion.Decision) throws {
        guard let controller = aiRecord?.controller else { throw AIError.mismatch }
        try controller.decideReplacement(eventID, decision)
    }

    /// 一覧の「すべてこの会議だけ」。辞書ファイルへは書かない
    func decideMeetingOnly(_ eventIDs: [String]) throws {
        guard let controller = aiRecord?.controller else { throw AIError.mismatch }
        try controller.decideMeetingOnly(eventIDs)
    }

    func replacementSuggestion(_ eventID: String) -> AIReplacementSuggestion? {
        aiRecord?.controller.conversation.replacementSuggestions.first { $0.event.eventID == eventID }
    }

    // MARK: - 操作

    func setDiarizationEnabled(_ enabled: Bool) {
        guard snapshot.canChangeDiarization else { return }
        nextDiarizationEnabled = enabled
        diarizationDefaults?.set(enabled, forKey: Self.diarizationDefaultsKey)
        emit()
    }

    func setAudioExclusion(_ value: AudioExclusion) {
        guard snapshot.canChangeAudioExclusion, value != audioExclusion else { return }
        audioExclusion = value
        if let data = try? JSONEncoder().encode(value) { diarizationDefaults?.set(data, forKey: Self.audioExclusionDefaultsKey) }
        if archive != nil { archive?.original.audioExclusion = value; save() }
        emit()
    }

    /// 録音を始める。準備に失敗したら false(理由は snapshot.message とログ)
    ///
    /// `audioFile` を渡すと音声ファイルの書き起こしになる。速報を止め、時間の流れに依存する操作を持ち込まない。
    /// 仕様は docs/audio-file.md
    @discardableResult
    func start(source: AudioSource, audioFile: AudioFile? = nil) async -> Bool {
        guard snapshot.state.canStart else { return false }
        // 仕上げ中の会議から次の会議へ進んだら、完了として扱う。AIのペインを前の会議のまま残さない。
        completeFileReview()
        cancelAIPreparation()
        stopAISchedule()
        aiSchedule = nil; lastScheduleOptions = nil; aiScheduleWarning = nil
        rangeAutomaticSlot = nil
        let preparation = UUID()
        preparationID = preparation
        // 準備中や録音中の再読込で、同じ会議の保存方針を途中から切り替えない。
        let meetingConfig = config
        let diarizationEnabled = nextDiarizationEnabled
        resetMeetingAIState(meetingConfig)
        consumedAudioTime = 0
        audioLevelMeter = AudioLevelMeter()
        cachedAudioLevels = [:]
        showAudioLevels = meetingConfig.measureAudioLevels
        // 開始・停止の進捗は状態チップに任せ、短時間のメッセージでヘッダーを伸縮させない。
        snapshot = SessionSnapshot(state: .preparing, speakers: config.speakers, participantsKey: config.participantsKey)
        snapshot.audioFile = audioFile
        // 開始シートの指定はここで待機指定へ移す。前の会議のMarkdownはもう snapshot にない。
        if let pendingMinutes { waitingMinutesPath = pendingMinutes.path }
        pendingMinutes = nil
        snapshot.names.diarizationEnabled = diarizationEnabled
        speakerMapping = SpeakerMapping()
        liveSource = SpeakerTranscript(accurateFinalCount: 0)
        pendingUndiarizedDraw?.cancel(); pendingUndiarizedDraw = nil
        lastUndiarizedDraw = -Double.infinity; lastUndiarizedFinalCount = 0
        typedEntries = []; entryOrders = []
        screenRecorder?.invalidate(); screenRecorder = nil
        discardHeldScreens()
        screenTarget = ScreenTarget()
        screenHealth = ScreenCaptureHealth()
        finalTokens = []
        speakerSegments = []
        handoff = HandoffHistory()
        // 前の会議のAIの提案を次の会議へ持ち越さない
        dictionary = fileDictionary
        archive = nil
        levelsSaveFailed = false
        emit()
        var reservation: URL?
        do {
            if source is MicSource || source is MicAndSystemSource, !(await MicSource.requestPermission()) {
                throw NSError(domain: "kikigaki", code: 3, userInfo: [NSLocalizedDescriptionKey: "マイクの使用が許可されていない。システム設定 > プライバシーとセキュリティ > マイク で KIKIGAKI を許可する"])
            }
            let loaded = diarizationEnabled ? try await models() : nil
            // 反映はMainActorの同期処理。閉包の隔離を明示し、待つものが無い `await` を書かない。
            let onResult: ((TranscriptMerge.Snapshot) async -> Void)? = diarizationEnabled ? nil : { @MainActor [weak self] value in
                self?.publishUndiarized(value, generation: preparation)
            }
            // 音声ファイルは速報を並走させない。表示を急ぐ必要がなく、並走は高精度側の認識結果も変えるため。
            // 速報なしなら流す速さによらず等倍と同じ結果になる(試作で実測)
            let transcriber = try await AppleTranscriber(log: log, usesFastResults: audioFile == nil, onResult: onResult)
            let diarizer = loaded.map { SpeakerDiarizer(models: $0) }
            guard snapshot.state == .preparing, preparationID == preparation else { return false }

            // 音声ファイルは録った日時を会議の開始にする。ファイル名・行の時刻・保存先の並びを実際の会議と揃える
            startedAt = audioFile?.recordedAt ?? Date()
            pause.reset(startedAt: startedAt)
            snapshot.timeline = pause.timeline
            handoff = HandoffHistory(startedAt: startedAt)
            try PrivateFileIO.createDirectory(at: meetingConfig.outputDir)
            let markdownURL = try MeetingFiles.reserveMarkdownURL(in: meetingConfig.outputDir, startedAt: startedAt)
            reservation = markdownURL
            // 音声ファイルは元のファイルが残るので、同じ音声を書き出さない。
            if meetingConfig.saveRecording, audioFile == nil {
                wav = try WavWriter(url: MeetingFiles.wavURL(for: markdownURL))
            }
            self.transcriber = transcriber
            self.diarizer = diarizer
            try configureSpeakerTrial(markdownURL: markdownURL, diarizationEnabled: diarizationEnabled)

            // バッファは無制限のまま。実時間より遅れると溜まるが、音声を捨てると時刻がずれて
            // 書き起こしが壊れるので、遅れは受け入れて停止時に全部処理する(M4 Pro で Nemotron 3 fast128 は
            // 実時間の約350倍、SpeechTranscriber も実時間に十分追いつく。試作で実測)
            let (stream, continuation) = AsyncStream<[Float]>.makeStream()
            samplesIn = continuation
            consumer = makeConsumer(stream: stream, transcriber: transcriber, diarizer: diarizer, wav: wav,
                                    feedGate: (source as? FileSource)?.feedGate, generation: preparation)
            let pause = self.pause
            if let microphone = source as? MicSource {
                configureMicrophone(microphone, generation: preparation)
                microphone.onGap = { count, start, end in
                    pause.acceptGap(sampleCount: count, start: start, end: end, into: continuation)
                }
            }
            if let mixed = source as? MicAndSystemSource {
                mixed.onWarning = { [weak self] reason in
                    Task { @MainActor in
                        guard let self, self.preparationID == preparation,
                              self.snapshot.state == .preparing || self.snapshot.state == .recording || self.snapshot.state == .paused else { return }
                        self.snapshot.message = reason
                        self.log(reason)
                        self.emit()
                    }
                }
            }
            // 一時停止の判定は収録時(音声スレッド)に行う。消費側で判定すると、処理が遅れている間に
            // 収録した分が利用者の操作した境界とずれる
            let onSamples: ([Float]) -> Void = { chunk in
                pause.accept(chunk, into: continuation)
            }
            // HALの初回許可待ちは長くなり得る。MainActorを占有せず、音源の準備を待つ。
            if let mixed = source as? MicAndSystemSource { try await mixed.prepare(onSamples: onSamples) }
            else { try source.start(onSamples: onSamples) }
            guard preparationID == preparation, snapshot.state == .preparing else {
                source.stop()
                return false
            }
            self.source = source

            snapshot.state = .recording
            snapshot.markdownURL = markdownURL
            snapshot.message = (source as? MicAndSystemSource)?.warning
            do { _ = try previewMinutesStore() }
            catch { snapshot.message = "議事録の設定を引き継げません。パスを指定し直してください" }
            if audioFile != nil {
                // 中止では保存しないので途中保存もしない。数十秒で終わる処理でもある。
                // AIへの依頼は書き起こしの後の仕上げで行うので、自動送信は始めない。
                // 窓を隠されてもApp Napで供給の待ちを間引かれないよう、書き起こしの間だけ止める
                fileActivity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "音声ファイルの書き起こし")
                pendingAutomaticSchedule = nil
            } else {
                startAutomaticSchedule()
                startInterimSaves(intervalSeconds: meetingConfig.autoSaveIntervalSeconds)
                startScreenCapture(markdownURL: markdownURL, source: source)
            }
            emit()
            return true
        } catch {
            guard preparationID == preparation, snapshot.state == .preparing else { return false }
            log("開始に失敗: \(error)")
            await tearDown()
            // 自分が確保した空の予約だけを片付ける。WAVや書き込み済みの本文は残す。
            if let reservation, (try? Data(contentsOf: reservation)) == Data() {
                do { try FileManager.default.removeItem(at: reservation) } catch { log("予約ファイルの片付けに失敗: \(error)") }
            }
            snapshot = SessionSnapshot(state: .idle, message: "開始に失敗: \(error.localizedDescription)")
            snapshot.speakers = config.speakers
            snapshot.participantsKey = config.participantsKey
            emit()
            return false
        }
    }

    func stop() async {
        guard snapshot.state.canStop else { return }
        // 最終保存と同じファイルを書くので、停止の操作より後に途中保存を走らせない。
        interimSaveTask?.cancel(); interimSaveTask = nil
        snapshot.interimSaveWarning = nil
        // 撮れなかった期間は取得不能の行として本文に残る。停止後のヘッダーには出し続けない。
        snapshot.screenCaptureWarning = nil
        aiSchedule?.recordingStopped()
        var finalizationSucceeded = true
        // 録音の停止で破棄するのは、まだ会話を確定していない問いだけ。
        // prepare以降は固定済みの会話を使い、最終保存と並行して接続・送信を続ける。
        for (slot, phase) in aiPhases where phase == .confirmationWait { cancelAIPreparation(slot: slot) }
        snapshot.state = .finishing
        pendingUndiarizedDraw?.cancel(); pendingUndiarizedDraw = nil
        snapshot.message = nil
        emit()
        // 停止の操作の時点で画面の新しい保存を受け付けない。受付済みの保存は最終保存の直前まで公開を待つ。
        // ストリームの片付けは待たずに後から流す。開始待ちの間も音源の停止を遅らせない。
        let screen = screenRecorder
        if let screen {
            screen.stopAccepting()
            enqueueScreen { await screen.closeStream() }
        }

        source?.stop()
        source = nil
        samplesIn?.finish()
        samplesIn = nil
        let result = await consumer?.value ?? PipelineResult()
        consumer = nil
        // 閉じてヘッダのデータ長を書き戻した後でないと、再生側から読むと0サンプルに見える。
        let recordedWAV = wav != nil && !result.wavWriteFailed
        wav?.close()
        wav = nil

        var note: String?
        var tokens: [TimedToken] = []
        if let transcriber {
            do {
                tokens = try await transcriber.finish()
            } catch {
                // 最終化に失敗しても、それまでに得た確定・暫定トークンは残す(空の Markdown を書かない)
                finalizationSucceeded = false
                log("文字起こしの終了に失敗。取得済みの結果で保存する: \(error)")
                tokens = await transcriber.tokens()
                note = "文字起こしの最終化に失敗したため途中までの結果"
            }
        }
#if DEBUG
        if transcriber == nil, let finishedTokensForTesting { tokens = finishedTokensForTesting }
#endif
        var segments: [SpeakerSegment] = []
        if let diarizer {
            do { try diarizer.finish() } catch { finalizationSucceeded = false; log("話者判別の終了に失敗: \(error)") }
            segments = diarizer.segments()
            receiveSpeakerState(segments: segments)
        }
        transcriber = nil
        diarizer = nil
        finalTokens = tokens

        diagnostics.liveLines(snapshot.utterances, names: snapshot.names).forEach(log)
        // 置換辞書は最後のawaitの後で当てる。停止を待つ間に読み直した辞書も最終保存へ入れる
        let final = snapshot.names.diarizationEnabled
            ? MeetingResult.make(tokens: tokens, segments: segments, mapping: speakerMapping)
            : MeetingResult.withoutDiarization(tokens: tokens)
        diagnostics.phraseLines(tokens: tokens, segments: segments, speakers: final.speakers).forEach(log)

        let duration = Double(result.fedSamples) / 16000
        if snapshot.names.diarizationEnabled {
            trialDump?.writeFinal(SpeakerTrial.FinalRecord(tokens: tokens, segments: segments, duration: duration))
        }
        trialDump = nil
        snapshot.timeline = pause.timeline
        // 受付済みの画面の保存を、公開まで最大3秒待つ。超えた分は無効にし、最終保存の後から公開しない。
        await screen?.drain(timeout: .seconds(3))
        if screenRecorder === screen {
            // 無音の間に保留していた画面も、最終保存と最後の1回に入れる。書き込みは済んでいるので待ちの3秒を使わない。
            // 消費は終わり、音量は最後まで届いている。
            releaseHeldScreens()
            retryUndeletedScreens()
            screenRecorder = nil
        }
        snapshot.screenCaptureWarning = nil
        let merged = TranscriptEntries.merge(voice: dictionary.apply(to: final.utterances), typed: typedEntries,
                                             timeline: snapshot.timeline).utterances
        var meeting = MeetingMarkdown.Meeting(startedAt: startedAt, duration: duration, utterances: merged,
                                              names: snapshot.names, pauses: snapshot.timeline.pauses,
                                              audioLevels: audioLevelMeter?.track(includingPartial: true))
        meeting.audioExclusion = audioExclusion
        meeting.showAudioLevels = showAudioLevels
        meeting.sourceAudio = snapshot.audioFile?.name
        if let url = snapshot.markdownURL {
            archive = MeetingArchive(original: meeting, markdownURL: url)
        }
        endFileActivity()
        // 音声ファイルは保存してから仕上げに入る。話者を決めてからAIへ頼めるよう、完了までペインを閉じない。
        snapshot.reviewingFile = snapshot.audioFile != nil
        // 行の時刻は、録音WAVにも元の音声ファイルにもそのまま位置として当たる。
        // 録音中は渡さない。鳴らした声をマイクが拾い、書き込み中のWAVはデータ長がまだ無いため
        snapshot.playbackAudioURL = snapshot.audioFile?.url
            ?? (recordedWAV ? snapshot.markdownURL.map(MeetingFiles.wavURL(for:)) : nil)

        snapshot.state = .idle
        snapshot.utterances = merged
        snapshot.tentativeText = nil
        snapshot.tentativeReplacements = []
        snapshot.pendingSpeakerRows = []
        snapshot.unconfirmedRows = []
        snapshot.elapsed = duration
        consumedAudioTime = duration
        traceUtteranceConfirmation(finalized: true)
        save()
        if aiSchedule?.finalSaveCompleted(succeeded: finalizationSucceeded && snapshot.saved) == .skipped(.saveFailed) {
            aiScheduleWarning = "保存が完了していないため最後の1回を中止しました"
        }
        evaluateAISchedule()
        if !snapshot.reviewingFile { startAIPaneCleanup() }
        if let note { snapshot.message = note + " / " + (snapshot.message ?? "") }
        if result.wavWriteFailed {
            snapshot.message = "録音WAVの書き出しに失敗したため、発言の音声は再生できない / " + (snapshot.message ?? "")
        }
        emit()
    }

    /// 音声ファイルの仕上げを終える。録音の停止後と同じく、返事待ちが片付いたらAIのペインを閉じる。
    /// 仕様は docs/audio-file.md
    func completeFileReview() {
        guard snapshot.reviewingFile else { return }
        snapshot.reviewingFile = false
        startAIPaneCleanup()
        emit()
    }

    /// 待機中のヘッダーへ1行出す。音声ファイルを読めなかったときのように、会議を始めずに断る場面で使う
    func showMessage(_ text: String) {
        guard snapshot.state == .idle else { return }
        snapshot.message = text
        emit()
    }

    /// 音声ファイルを流し終えた。消費が終端まで追いつくのを待ってから、録音の停止と同じ保存へ進む。
    /// 待たずに停止すると、残りを処理する間の進み具合が「保存中」に隠れる。
    ///
    /// 流し終えた音源が今の会議のものかを確かめる。中止の後に届いた古い通知で、次の会議を止めないため。
    func finishFileInput(from finished: FileSource) async {
        guard snapshot.transcribingFile, snapshot.state == .recording, source === finished else { return }
        let generation = preparationID
        samplesIn?.finish()
        samplesIn = nil
        _ = await consumer?.value
        // 待っている間に中止されたり、次の会議が始まったりしていれば止めない。
        guard preparationID == generation, source === finished else { return }
        await stop()
    }

    /// 音声ファイルの書き起こしの中止。保存せず、予約した会議Markdownも消す。仕様は docs/audio-file.md
    func cancelFileTranscription() async {
        guard snapshot.transcribingFile, snapshot.state == .recording else { return }
        stopAISchedule()
        aiSchedule = nil
        snapshot.state = .finishing
        emit()
        let reservation = snapshot.markdownURL
        let transcriber = self.transcriber
        await tearDown()
        await transcriber?.cancel()
        endFileActivity()
        // 途中保存はしないので空のはず。空でなければ利用者の書いたものとして残す。
        if let reservation, (try? Data(contentsOf: reservation)) == Data() {
            do { try FileManager.default.removeItem(at: reservation) } catch { log("予約ファイルの片付けに失敗: \(error)") }
        }
        snapshot = SessionSnapshot(state: .idle, message: "書き起こしを中止しました")
        snapshot.speakers = config.speakers
        snapshot.participantsKey = config.participantsKey
        emit()
    }

    private func endFileActivity() {
        if let fileActivity { ProcessInfo.processInfo.endActivity(fileActivity) }
        fileActivity = nil
    }

    /// 停止後の後片付け。最後の1回と返事待ちの依頼が片付いたら、この会議のAIのペインを閉じる。
    /// 会議ごとにペインが残り続けるのを避けるための操作で、閉じた後は送信も再表示もしない。
    ///
    /// 待つのは自分が始めた送信と、返事が来る見込みのある依頼だけ。**未回答の確認質問は待たない**
    /// (人が答えないまま次の録音へ進むため)。上限を過ぎたら待たずに閉じる。閉じられなくても
    /// 保存は成功のままにして、警告だけを残す。
    private func startAIPaneCleanup() {
        let meetingID = handoff.meetingID
        // **ペインの有無で始めるかを決めない。** 停止と同時に始まる最後の1回は、この時点で
        // まだ接続も会議の登録簿も作っていない。待つものが無くなってから接続を確かめる。
        guard let aiStore, aiStore.records[meetingID] != nil || isAIPaneCleanupPending(meetingID: meetingID) else { return }
        let deadline = Date().addingTimeInterval(max(0, aiPaneCloseTimeout))
        let interval = max(0.05, aiPaneClosePollInterval)
        let log = self.log
        aiCleanupTasks[meetingID]?.cancel()
        aiCleanupTasks[meetingID] = Task { [weak self] in
            while let self, !Task.isCancelled, Date() < deadline,
                  self.isAIPaneCleanupPending(meetingID: meetingID) {
                try? await Task.sleep(for: .seconds(interval))
            }
            guard !Task.isCancelled else { return }
            // 後片付けの終わりを会議の終わりにする。返事待ちが残っていても上限を過ぎたら終え、監視をやめて登録簿から外す。
            // ペインを閉じた後は返事が来ないので、閉じてから終える。済んだタスクは捨てる
            defer {
                aiStore.end(meetingID: meetingID)
                self?.aiCleanupTasks[meetingID] = nil
            }
            guard let controller = aiStore.records[meetingID]?.controller, controller.hasOpenPanes else { return }
            // 警告も画面の更新も controller の onChange から流れる。
            let closed = await controller.closePanes()
            log(closed ? "AIのペインを閉じた" : "AIのペインを閉じられない")
        }
    }

    /// 停止後にまだ片付いていないもの。次の録音が始まった後は、その会議の送信状態を見ない。
    private func isAIPaneCleanupPending(meetingID: UUID) -> Bool {
        if meetingID == handoff.meetingID {
            // 会議の登録簿より先に、始まったばかりの送信と最後の1回の判定を見る。
            if !aiTasks.isEmpty { return true }
            if let phase = aiSchedule?.phase, phase != .stopped { return true }
        }
        guard let controller = aiStore?.records[meetingID]?.controller else { return false }
        return controller.hasPendingAppendices || controller.conversation.questions.contains { $0.isAwaitingResult }
    }

    func togglePause() {
        guard !snapshot.transcribingFile else { return }
        switch snapshot.state {
        case .recording:
            pause.pause()
            snapshot.state = .paused
            // 一時停止中は撮らず、ストリームも止める。音声位置が進まない間の画面は会議の一部ではない。
            // 撮影は操作の時点で止め、ストリームの片付けは後から順に流す。
            if let screenRecorder {
                screenRecorder.pauseCapturing()
                enqueueScreen { await screenRecorder.closeStream() }
            }
            // 一時停止の空白の手前の最後の画面を残す。撮影を止めた後に境界を引くので、一時停止より前に受け付けた保存は
            // 後から届いても公開する。再開の直後の1枚は、この画面を比較の基準に引き継いで決める。
            releaseHeldScreens()
        case .paused:
            pause.resume()
            snapshot.state = .recording
            // 再開の直後に、一時停止の前と違えば1枚撮る。一時停止の間に変わった画面を取りこぼさない。
            if let screenRecorder, !screenRecorder.isUnavailable {
                // 閉じたストリームを準備し直す間は「いま撮る」を出さない。世代は増やさず、比較の基準を保つ。
                screenTarget.resume()
                let epoch = screenRecorder.resumeCapturing()
                enqueueScreen { await screenRecorder.start(epoch: epoch) }
            }
        default:
            return
        }
        refreshLive()
        // 休憩の区切りを取りこぼさない。休憩中は中身が変わらないので、後の周期では書かない
        if snapshot.state == .paused { saveInterim() }
        emit()
    }

    /// 画面が眠った。撮っていれば撮影を中断し、ストリームを閉じる。仕様は docs/screen-capture.md の「画面のスリープ」
    /// 行は残さず、ヘッダーの表示と撮っている画面の印も替えない。目覚めたら同じ対象で続けるので、利用者から見て止めていない。
    /// 保留は放さない。眠っている間も音声の判定はそのまま進み、話し始めで公開する。
    func screensDidSleep() {
        guard let screenRecorder, screenRecorder.sleep() else { return }
        log("画面が眠ったので画面の記録を中断します")
        enqueueScreen { await screenRecorder.closeStream() }
    }

    /// 画面が目覚めた。眠りで中断していれば、同じ対象で撮り直す。一時停止中・停止後・撮れなくなった後は何もしない。
    /// 目覚めた後は、戻った画面が落ち着くのを待ってから、眠る前の画面と違えば撮る。明るくなりきる前の暗い画面を残さないため。
    func screensDidWake() {
        guard let screenRecorder, let epoch = screenRecorder.wake() else { return }
        log("画面が目覚めたので画面の記録を続けます")
        enqueueScreen { await screenRecorder.start(epoch: epoch) }
    }

    private func startInterimSaves(intervalSeconds: Int) {
        interimSaveTask?.cancel()
        interimSave = InterimSave()
        interimSaveIntervalSeconds = intervalSeconds
        let generation = preparationID
        interimSaveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(intervalSeconds))
                guard !Task.isCancelled, let self, self.preparationID == generation else { return }
                self.saveInterim()
                self.emit()
            }
        }
    }

    /// 録音中の会議Markdownへ、画面の行をそのまま書く。半透明の行も今の話者で含め、暫定末尾は含めない
    /// (「会話をコピー」と同じ範囲)。音量記録の `.levels.json` は停止時だけ書く。
    /// 音量は確定した窓だけを使う。未完の窓まで読むと、コピーでは未計測として残す発話を小音量で除外してしまう
    private func saveInterim(now: Date = Date()) {
        guard snapshot.state == .recording || snapshot.state == .paused, archive == nil,
              let url = snapshot.markdownURL else { return }
        var meeting = MeetingMarkdown.Meeting(startedAt: startedAt, duration: snapshot.elapsed, utterances: snapshot.utterances,
                                              names: snapshot.names, pauses: pause.timeline.pauses,
                                              ai: aiRecord?.controller.conversation,
                                              audioLevels: audioLevelMeter?.track())
        meeting.audioExclusion = audioExclusion
        meeting.showAudioLevels = showAudioLevels
        do {
            try interimSave.save(meeting, at: now) { try PrivateFileIO.write($0, to: url) }
            snapshot.interimSaveWarning = nil
        } catch {
            let interval = InterimSave.intervalLabel(seconds: interimSaveIntervalSeconds)
            snapshot.interimSaveWarning = "途中保存に失敗: \(error.localizedDescription)。\(interval)後に再試行します"
            log("途中保存に失敗: \(error)")
        }
    }

    /// 注記の位置は消費側ではなく収録側の時計を読む。ASRが遅れても位置は動かない。
    func configureMicrophone(_ microphone: MicSource, generation: UUID? = nil) {
        let generation = generation ?? preparationID
        let pause = self.pause
        microphone.onSwitch = { [weak self] name, date in
            let event = MicrophoneSwitch(audioTime: pause.audioTime, date: date, name: name)
            Task { @MainActor in
                guard let self, self.preparationID == generation,
                      self.snapshot.state == .recording || self.snapshot.state == .paused else { return }
                self.snapshot.microphoneSwitches.append(event)
                self.emit()
            }
        }
        microphone.onWarning = { [weak self] reason in
            Task { @MainActor in
                guard let self, self.preparationID == generation,
                      self.snapshot.state == .preparing || self.snapshot.state == .recording || self.snapshot.state == .paused else { return }
                // 復帰で消すのはマイクの警告だけ。別の保存・AI警告は消さない。
                if let reason { self.snapshot.message = reason; self.log(reason) }
                else if self.snapshot.message?.hasPrefix("マイクを再接続できません。") == true { self.snapshot.message = nil }
                self.emit()
            }
        }
    }

    /// 投稿受付からemitまでawaitを挟まない。停止より先に受理した行は最終保存に含める。
    @discardableResult
    func submitTyped(_ text: String, images: [TypedImageDraft] = []) -> Bool {
        guard snapshot.canSubmitTyped, let markdownURL = snapshot.markdownURL,
              !text.contains("\0"), !Utterance.normalizedTypedText(text).isEmpty || !images.isEmpty else { return false }
        let audioTime = pause.audioTime, postedAt = Date()
        var paths: [String] = []
        do {
            paths = try TypedImageDraft.save(images, beside: markdownURL)
            let entry = try Utterance(typedText: text, at: audioTime, postedAt: postedAt, imagePaths: paths)
            appendEntry(entry)
        } catch {
            for path in paths { try? FileManager.default.removeItem(atPath: path) }
            snapshot.message = "画像付きの投稿を保存できませんでした: \(error.localizedDescription)"
            emit()
            return false
        }
        refreshLive()
        emit()
        return true
    }

    // MARK: - 画面の記録

    @discardableResult
    private func enqueueScreen(_ operation: @escaping () async -> Void) -> Task<Void, Never> {
        let previous = screenOperation
        let task = Task { @MainActor in
            await previous?.value
            await operation()
        }
        screenOperation = task
        return task
    }

    /// マイクの録音では、「撮らない」で始めても記録を作り、録音中に選び直せるようにする。
    /// replayと音声ファイルの書き起こしは画面を撮らないので作らない。ヘッダーの切り替えも出さない。
    private func startScreenCapture(markdownURL: URL, source: AudioSource) {
        defer { pendingScreenDisplay = nil }
        guard source is MicSource || source is MicAndSystemSource else { return }
        screenRecorder = makeScreenRecorder(markdownURL: markdownURL)
        if let display = pendingScreenDisplay { selectScreen(display) }
    }

    private func makeScreenRecorder(markdownURL: URL) -> ScreenRecorder {
        let pause = self.pause
        return ScreenRecorder(markdownURL: markdownURL, acceptedAudioTime: { pause.audioTime },
            publish: { [weak self] recorder, shot, url in self?.publishScreen(recorder, shot, url) ?? .rejected },
            discardUnpublished: { [weak self] url in
                // 公開を拒んだ画像も、保留の破棄と同じ削除と消し直しへ渡す。会議が替わった後の古い保存も同じ。
                if let self { self.removeUnpublishedScreen(url) } else { try? FileManager.default.removeItem(at: url) }
            },
            failed: { [weak self] recorder, reason in self?.screenSaveFailed(recorder, reason) },
            becameUnavailable: { [weak self] recorder, reason, generation in self?.screenBecameUnavailable(recorder, reason, generation: generation) },
            started: { [weak self] recorder, generation in self?.screenStarted(recorder, generation: generation) },
            isCurrentTarget: { [weak self] generation in self?.screenTarget.isCurrent(generation) ?? false })
    }

    /// 画面の記録の対象を選ぶ。開始シートの選択も、録音中・一時停止中のヘッダーのメニューも、この1本の入口を通す。
    /// いまの撮影を止めて、新しい対象で始め直す。仕様は docs/screen-capture.md の「録音中の切り替え」
    /// - 止める: その場で撮影を止め、保留を一時停止と同じ境界で公開する。替える前に受け付けた保存は、後から届いても公開する
    /// - 始め直す: 録音中ならすぐ、一時停止中なら再開から。ヘッダーの表示は撮影を始められた時点で替わる
    /// - 続けて選んだら、最後に選んだものだけが効く。前の開始は世代が変わって開かずに戻る
    /// - 許可の確認はここで始める撮影の中で行う。メニューを開いた時点では行わない
    func selectScreen(_ display: ScreenDisplay?) {
        guard snapshot.state == .recording || snapshot.state == .paused, let recorder = screenRecorder else { return }
        let action = screenTarget.select(display)
        switch action {
        case .keep:
            return
        case let .stop(recordStopped, generation):
            _ = recorder.retarget(nil, generation: generation, capture: false)
            enqueueScreen { await recorder.closeStream() }
            // 撮影を止めた後に境界を引く。切る手前の最後の画面を、`記録を停止` の行より前に残す。
            releaseHeldScreens()
            // 自分で切った後は、撮れなかった理由を出し続けない。撮れなかった期間は行として本文に残る。
            screenHealth = ScreenCaptureHealth()
            snapshot.screenCaptureWarning = nil
            if recordStopped, let event = try? Utterance(screenEvent: .stopped, at: pause.audioTime, postedAt: Date()) {
                appendEntry(event)
            }
        case let .start(display, generation):
            let epoch = recorder.retarget(display, generation: generation, capture: snapshot.state == .recording)
            enqueueScreen { await recorder.closeStream() }
            releaseHeldScreens()
            if let epoch { enqueueScreen { await recorder.start(epoch: epoch) } }
        }
        refreshLive()
        emit()
    }

    /// グローバルキーで画面の記録を止める・入れ直す。仕様は docs/screen-capture.md の「グローバルキー」
    /// 中身はヘッダーのメニューと同じ `selectScreen` を通す。行き先は `ScreenHotkeyChoice` が決める。
    /// - 録音中: 結果は撮っている画面の印の知らせで見えるので、通知は出さない
    /// - 一時停止中: 印を出さないので、通知で結果を知らせる。入れ直しはヘッダーのメニューと同じく再開から効く
    /// - 切り替えられない: ウィンドウが見えないまま押すので、手動送信のキーと同じく `Basso` と通知で断る
    @discardableResult
    func toggleScreenCapture(hotkey: GlobalHotkey) -> Bool {
        let refuse = { [self] (reason: String) -> Bool in
            playAutoSendSound(false)
            notifyScreenHotkey("画面の記録を切り替えられませんでした。\(reason)（\(hotkey.display)）")
            return false
        }
        guard snapshot.state == .recording || snapshot.state == .paused else {
            return refuse("録音中・一時停止中だけ切り替えられます")
        }
        guard screenRecorder != nil else { return refuse("この会議では画面を記録しません") }
        let displays = connectedScreenDisplays()
        let key = { (display: ScreenDisplay) in ScreenHotkeyChoice.Display(id: display.id, name: display.name) }
        let choice = ScreenHotkeyChoice.choose(engaged: screenTarget.isEngaged, lastCaptured: screenTarget.lastCaptured.map(key),
                                               sheetName: lastSheetScreenDisplayName(), connected: displays.map(key),
                                               mainID: mainScreenDisplayID())
        let paused = snapshot.state == .paused
        switch choice {
        case .stop:
            selectScreen(nil)
            if paused { notifyScreenHotkey("画面の記録を停止しました（\(hotkey.display)）") }
        case let .start(index):
            selectScreen(displays[index])
            if paused { notifyScreenHotkey("再開すると\(displays[index].name)の記録を始めます（\(hotkey.display)）") }
        case .noDisplay:
            return refuse("つながっているディスプレイがありません")
        }
        return true
    }

    /// 選んだ対象で撮影を始められた。画面の記録の操作の表示を替え、撮れなかった理由のヘッダーを消す。
    /// 切った後に始めたなら `記録を再開` を残す。ストリームを動かす前に呼ばれるので、替えた先の最初の1枚より前に置く。
    /// 古い対象の知らせは `ScreenTarget` が捨てる。
    private func screenStarted(_ recorder: ScreenRecorder, generation: Int) {
        guard recorder === screenRecorder, snapshot.state == .recording || snapshot.state == .paused,
              let resumed = screenTarget.started(generation: generation) else { return }
        screenHealth = ScreenCaptureHealth()
        snapshot.screenCaptureWarning = nil
        if resumed, let event = try? Utterance(screenEvent: .resumed, at: pause.audioTime, postedAt: Date()) {
            appendEntry(event)
            refreshLive()
        }
        emit()
    }

    /// 保存を終えた1枚を、公開する前に一体で確かめる。会議が同じで、無効にされておらず、受け付ける状態か。
    /// 停止処理中も、停止前に受け付けて無効にされていない処理は公開できる。最終保存を始めた後は `drain` が無効にしている。
    private func publishScreen(_ recorder: ScreenRecorder, _ shot: ScreenShot, _ url: URL) -> ScreenRecorder.PublishResult {
        guard recorder === screenRecorder, !recorder.isInvalidated,
              snapshot.state == .recording || snapshot.state == .paused || snapshot.state == .finishing,
              let order = shot.order,
              let entry = try? Utterance(screenLabel: shot.label, imagePath: url.path, at: shot.audioTime, postedAt: shot.observedAt)
        else { return .rejected }
        let published: Bool
        let result: ScreenRecorder.PublishResult
        if shot.frame != nil {
            // 自動の1枚は、話している間なら決まった時点で出し、無音の間なら保留する。保留も判定器には保存の成功として返す。
            // 行き先は届いた順ではなく受付の番号の順で決める。境界より前に受け付けた保存は、境界の後に届いても境界の扱いになる。
            screenHold.receive(HeldScreen(entry: entry, url: url, order: order), at: shot.audioTime, sequence: order)
            let outcome = advanceHeldScreenOutcome()
            // この1枚のその場の行き先は、判定器へ保存の結果と一緒に返す。後から知らせるのは、保留へ入れた画像の公開と破棄だけ。
            published = outcome.map { applyHeldScreens($0, arrived: order) } ?? false
            if outcome?.publish.contains(where: { $0.order == order }) == true { result = .published }
            else if outcome?.discard.contains(where: { $0.order == order }) == true { result = .discarded }
            else { result = .held }
        } else {
            // 「いま撮る」は保留を通さない。受付の番号がこれより小さい自動の保留は、それより古いので捨てる。
            // 後に受け付けた保留は、手動の完了が遅れて後から届いても残す。
            for old in screenHold.supersede(below: order) { discardHeldScreen(old) }
            // 境界より前に押して境界の後に届いた1枚も、境界の後の行より前へ置く。
            insertScreen(HeldScreen(entry: entry, url: url, order: order))
            published = true
            result = .published
        }
        screenHealth.saved()
        if snapshot.state != .finishing {
            snapshot.screenCaptureWarning = screenHealth.warning
            if published { refreshLive() }
        }
        emit()
        return result
    }

    private func screenSaveFailed(_ recorder: ScreenRecorder, _ reason: String) {
        log("画面の記録を保存できません: \(reason)")
        // 停止処理中の失敗はヘッダーへ出さない。停止後のヘッダーに警告を残さないため。
        // まだ届いていない自動の保存が減ったので、それを待っていた話し始めの判定を進める。
        if recorder === screenRecorder, advanceHeldScreens(), snapshot.state == .recording || snapshot.state == .paused { refreshLive(); emit() }
        guard recorder === screenRecorder, snapshot.state == .recording || snapshot.state == .paused else { return }
        screenHealth.failed(reason)
        snapshot.screenCaptureWarning = screenHealth.warning
        emit()
    }

    /// 撮れなくなった。以後は撮らず、ヘッダーに1行を出し、取得不能のイベントの行を残す。再接続しても自動では追わない。
    /// 知らせが届くまでに別の対象を選んでいたら、古い対象の知らせとして `ScreenTarget` が捨て、何もしない。
    /// 片付けは、撮れなくなった対象の世代で開いたストリームだけを閉じる。
    private func screenBecameUnavailable(_ recorder: ScreenRecorder, _ reason: String, generation: Int) {
        guard recorder === screenRecorder, snapshot.state == .recording || snapshot.state == .paused else { return }
        guard screenTarget.failed(generation: generation) else {
            log("画面を記録できません(替える前の対象。取り合わない): \(reason)")
            return
        }
        log("画面を記録できません: \(reason)")
        screenHealth.becameUnavailable(reason)
        snapshot.screenCaptureWarning = screenHealth.warning
        // 撮れなくなる手前の最後の画面を、イベントの行より前に残す。
        releaseHeldScreens()
        if let event = try? Utterance(screenEvent: .unavailable(reason), at: pause.audioTime, postedAt: Date()) {
            appendEntry(event)
        }
        // 撮影は知らせる前に止まっている。ストリームの片付けだけを流す。
        enqueueScreen { await recorder.closeStream(target: generation) }
        refreshLive()
        emit()
    }

    /// ヘッダーの画面のメニューの「いま撮る」。録音中だけ。押した時点で1枚取り、しきい値によらず保存する。
    /// 受け付けたらtrue。
    @discardableResult
    func captureScreenNow() -> Bool {
        // 時刻・音声位置・受付は押した処理の中で確定する。撮影だけを後から流す。
        guard canCaptureScreenNow, let screenRecorder, let request = screenRecorder.beginCapture() else { return false }
        Task { await screenRecorder.capture(request) }
        return true
    }

    /// グローバルキーの「いま撮る」。仕様は docs/screen-capture.md の「グローバルキー」
    /// 撮れる場面はヘッダーのメニューの「いま撮る」と同じ。受け付けたら撮っているディスプレイのバッジで知らせる。
    /// - 知らせは受け付けた時点で出す。撮った音声位置と時刻も押した時点に置くので、押した瞬間を知らせる
    ///   - 撮影APIが失敗したときは、ヘッダーのメニューの「いま撮る」と同じ失敗の扱いになる
    /// - 撮れない: ウィンドウが見えないまま押すので、画面の記録のキーと同じく `Basso` と通知で断る
    @discardableResult
    func captureScreenNow(hotkey: GlobalHotkey) -> Bool {
        let refusal = ScreenCaptureNowRefusal.check(recording: snapshot.state == .recording, screenCapture: screenRecorder != nil,
                                                    target: screenTarget, ready: screenRecorder?.canCaptureNow == true)
        if let refusal {
            playAutoSendSound(false)
            notifyScreenHotkey("画面を撮れませんでした。\(refusal.reason)（\(hotkey.display)）")
            return false
        }
        // 受付は撮影側の状態をロックの中で見直す。確かめた直後に撮影が止まっていたら、撮り始めるのを待つ間として断る
        guard captureScreenNow() else {
            playAutoSendSound(false)
            notifyScreenHotkey("画面を撮れませんでした。\(ScreenCaptureNowRefusal.starting.reason)（\(hotkey.display)）")
            return false
        }
        notifyScreenCaptured()
        return true
    }

    /// 選んだ対象を撮っている録音中で、その撮影に要るものが揃っている間だけ。
    /// 一時停止中・停止後・替える途中・再開でストリームを準備し直す間・撮れなくなった後は出さない。
    var canCaptureScreenNow: Bool {
        screenTarget.canCaptureNow(recording: snapshot.state == .recording) && screenRecorder?.canCaptureNow == true
    }

    /// ヘッダーの画面の操作。録音中と一時停止中で、画面を撮れる会議だけ。
    private var screenControl: ScreenControlState? {
        guard snapshot.state == .recording || snapshot.state == .paused, screenRecorder != nil else { return nil }
        return ScreenControlState(display: screenTarget.display, selected: screenTarget.selected, paused: snapshot.state == .paused)
    }

    // MARK: - 無音の間の保留

    /// 声とみなす音量は小音量の除外のしきい値と同じ。除外のオン・オフによらず、その時点の値を使う。
    private var voiceActivity: VoiceActivity { VoiceActivity(thresholdDBFS: audioExclusion.thresholdDBFS) }

    /// 届いた音量で、公開を待つ画面の行き先を決める。公開した行があればtrue。表示の更新は呼び出し側が行う。
    /// 音量は確定したウィンドウだけを読む。伸びている途中のウィンドウで無音と決めないため。
    /// まだ届いていない自動の保存は、受け付けた数と届いた数を持つ `ScreenRecorder` のロックから読む。こちらに数を写さない。
    @discardableResult
    private func advanceHeldScreens() -> Bool {
        advanceHeldScreenOutcome().map { applyHeldScreens($0) } ?? false
    }

    /// 届いた音量で行き先を決めた結果。公開を待つ画面が無ければnil。
    private func advanceHeldScreenOutcome() -> ScreenSilenceHold<HeldScreen>.Outcome? {
        guard !screenHold.isEmpty else { return nil }
        return screenHold.advance(levels: audioLevelMeter?.track().levels ?? [], voice: voiceActivity,
                                  outstanding: screenRecorder?.hasAutomaticSavesInFlight ?? false)
    }

    /// 公開を待つ画面を全部出す。送信とコピーの値を取る前、一時停止と取得不能のイベントの行の前、停止の待ちの中で呼ぶ。
    /// 書き込みは済んでいるので、符号化を待たずに同期で終わる。送信の操作が値を取る前に公開を終えられる。
    /// 境界は、その時点までに受け付けた保存の数で引く。自動と「いま撮る」で共通の受付の番号と比べる。
    /// まだ届いていない分は、届いたときにその場で公開する。
    /// 一時停止と取得不能では撮影を止めた後に呼ぶ。止めた後は新しい受付が無いので、境界より前の受付を数え終えている。
    private func releaseHeldScreens() {
        let bound = screenRecorder?.savesAccepted ?? 0
        let published = applyHeldScreens(screenHold.release(below: bound, levels: audioLevelMeter?.track().levels ?? [], voice: voiceActivity))
        if published, snapshot.state == .recording || snapshot.state == .paused { refreshLive() }
    }

    /// - arrived: いま届いた1枚の受付の番号。その1枚の行き先は保存の結果と一緒に判定器へ返すので、ここでは知らせない
    private func applyHeldScreens(_ outcome: ScreenSilenceHold<HeldScreen>.Outcome, arrived: Int? = nil) -> Bool {
        // 捨てた画面は公開していないので、行も会議Markdownも指していない。画像ファイルだけを片付ける。
        for item in outcome.discard { discardHeldScreen(item, notify: item.order != arrived) }
        for item in outcome.publish {
            insertScreen(item)
            // 判定器は、公開した画面だけを直近の画面として比べる。保留へ入れていた画像の公開だけを知らせる。
            if item.order != arrived { screenRecorder?.heldScreen(order: item.order, published: true) }
        }
        return !outcome.publish.isEmpty
    }

    /// 自動の画面を、公開せずに捨てる。画像を片付ける。
    /// - notify: 保留へ入れていた画像なら、判定器の直近の画面からも抜く。抜かないと、捨てた画面へ戻ったときに同じ画面とみなし、
    ///   会議Markdownにも画像レーンにも1度も出ない。届いた時点で捨てた画像は、保存の結果の `discarded` で判定器へ返す
    private func discardHeldScreen(_ item: HeldScreen, notify: Bool = true) {
        removeUnpublishedScreen(item.url)
        if notify { screenRecorder?.heldScreen(order: item.order, published: false) }
    }

    /// 公開する画面を、受付の番号の順の位置へ置く。自分より後に受け付けた画面と、受け付けた後に足した手入力・イベントの行より前。
    /// 理由: 併合は同じ音声位置の声以外の行を届いた順に並べる。録音の開始直後のように画面と取得不能のイベントが同じ位置だと、
    /// 後から届いた画面がイベントの後ろに回り、「取得不能 → その前の画面」の順になる。届く順は受付の順と限らない。
    private func insertScreen(_ item: HeldScreen) {
        let at = entryOrders.firstIndex { item.order < $0 } ?? typedEntries.count
        typedEntries.insert(item.entry, at: at)
        entryOrders.insert(item.order, at: at)
    }

    /// 手入力とイベントの行を足す。番号は、足したときまでに受け付けた保存の数。
    private func appendEntry(_ entry: Utterance) {
        typedEntries.append(entry)
        entryOrders.append(screenRecorder?.savesAccepted ?? 0)
    }

    /// 会議の切替・無効化で、公開していない画面を画像ごと捨てる。古い会議の保留を新しい会議へ出さない。
    /// 前に消せなかった画像も、ここでもう一度消す。
    private func discardHeldScreens() {
        for item in screenHold.removeAll() { removeUnpublishedScreen(item.url) }
        retryUndeletedScreens()
    }

    /// 公開しなかった画像を消す。消せなければパスを持ち続け、片付けのときに消し直す。無い画像は消えたものとみなす。
    /// 公開した画像は渡さない。画像の名前は排他的に作るので、消せなかったパスを後の画像が使うことも無い。
    private func removeUnpublishedScreen(_ url: URL) {
        do {
            try removeScreenFile(url)
        } catch let error as CocoaError where error.code == .fileNoSuchFile {
            return
        } catch {
            log("公開しなかった画面の画像を消せません。片付けのときに消し直します: \(url.path): \(error)")
            if !undeletedScreenFiles.contains(url) { undeletedScreenFiles.append(url) }
        }
    }

    private func retryUndeletedScreens() {
        let pending = undeletedScreenFiles
        undeletedScreenFiles = []
        // 念のため、今の会議で公開した画像は消さない。
        let published = Set(typedEntries.flatMap(\.imagePaths))
        for url in pending where !published.contains(url.path) { removeUnpublishedScreen(url) }
    }

    /// 枡に名前を付ける。停止後なら Markdown を保存し直す
    func rename(slot: Int, to name: String) {
        guard snapshot.canShare, snapshot.names.diarizationEnabled, (0..<SpeakerNames.slotCount).contains(slot) else { return }
        var names = snapshot.names
        names.confirm(name, for: slot)
        guard names != snapshot.names else { return }
        // stateを先に更新する。人の確認状態が保存できないときはAIが再度触る恐れがある。
        do { try aiRecord?.controller.setSpeakerNames(names) }
        catch { log("話者名の確認を保存できません: \(error)"); return }
        snapshot.names = names
        if archive != nil {
            archive?.original.names = names
            save()
        }
        emit()
    }

    func setSpeakerMapping(source: Int, target: Int?) {
        guard snapshot.canShare, snapshot.names.diarizationEnabled, snapshot.detectedSpeakerSlots.contains(source),
              target == nil || snapshot.detectedSpeakerSlots.contains(target!) else { return }
        speakerMapping.overrides[source] = target
        refreshSpeakerMapping()
        if archive != nil {
            let result = replacing(MeetingResult.make(tokens: finalTokens, segments: speakerSegments, mapping: speakerMapping))
            archive?.replaceResult(result)
            save()
        } else {
            refreshLive()
        }
        emit()
    }

    func copyContext(writeClipboard: (String) -> Bool) {
        guard snapshot.canCopy, let url = snapshot.markdownURL else { return }
        // 無音の間に保留していた今の画面も渡す。
        releaseHeldScreens()
        do {
            if try handoff.copy(utterances: snapshot.includedUtterances, names: snapshot.names,
                                outputDirectory: url.deletingLastPathComponent(), timeline: snapshot.timeline,
                                minutesPath: copyableMinutesPath(markdownURL: url),
                                meetingMarkdown: url, writeClipboard: writeClipboard) != nil {
                snapshot.handoffMessage = "会話をコピーしました。AIへ貼り付けられます"
                snapshot.handoffFailed = false
            }
        } catch {
            snapshot.handoffMessage = "コピーできません: \(error.localizedDescription)"
            snapshot.handoffFailed = true
        }
        emit()
    }

    /// 表示中の議事録を渡す。まだ無いファイルは読めないので、書き先の予定だけでは渡さない。
    private func copyableMinutesPath(markdownURL: URL) -> String? {
        guard let path = try? aiStore?.minutesStores.store(meetingID: handoff.meetingID, markdownURL: markdownURL).state.minutesPath,
              FileManager.default.fileExists(atPath: path) else { return nil }
        return path
    }

    // MARK: - 内部

    private func refreshAudioSnapshot() {
        let track = archive?.original.audioLevels ?? audioLevelMeter?.track()
        snapshot.audioExclusion = audioExclusion
        // 確定窓に収まった区間のP90は、その後の音声・設定・AI通知では変化しない。
        // 未到着はキャッシュせず、再分割で使わなくなった区間は解放する。
        var used = Set<AudioInterval>()
        func level(_ start: Double, _ end: Double) -> Double? {
            let key = AudioInterval(start: start, end: end)
            used.insert(key)
            if let value = cachedAudioLevels[key] { return value }
#if DEBUG
            audioLevelCalculationCount += 1
#endif
            let value = track?.level(start: start, end: end)
            if let track, end <= track.duration { cachedAudioLevels.updateValue(value, forKey: key) }
            return value
        }
        let assessments: [AudioLevelAssessment?] = snapshot.utterances.map { row in
            row.isEntry ? nil : AudioLevelAssessment(dbFS: level(row.start, row.end), exclusion: audioExclusion)
        }
        snapshot.excludedRows = audioExclusion.enabled
            ? Set(assessments.indices.filter { assessments[$0]?.isCandidate == true }) : []
        let pending = liveSource.tokens.dropFirst(min(liveSource.finalCount, liveSource.tokens.count))
        snapshot.tentativeExcluded = snapshot.tentativeText != nil && pending.first.flatMap { first in pending.last.map { last in
            audioExclusion.enabled && audioExclusion.belowThreshold(level(first.start, last.end))
        } } == true
        snapshot.audioLevels = (archive?.original.displaysAudioLevels ?? showAudioLevels)
            ? assessments : []
        cachedAudioLevels = cachedAudioLevels.filter { used.contains($0.key) }
    }

    private func emit() {
        snapshot.nextDiarizationEnabled = nextDiarizationEnabled
        snapshot.canRetrySave = canRetrySave
        snapshot.canCaptureScreenNow = canCaptureScreenNow
        snapshot.screenControl = screenControl
        snapshot.screenIndicator = ScreenIndicator(target: screenControl == nil ? nil : screenTarget, paused: snapshot.state == .paused)
        refreshAudioSnapshot()
        snapshot.timeline = pause.timeline
        snapshot.aiRecoveryWarning = aiStore?.warnings.first
        snapshot.manualDestination = meetingManualAI.map(AIDestinationPicker.Item.init(profile:))
        snapshot.manualDraftSendState = manualDraftSendState
        snapshot.automaticDestination = aiScheduleConfiguration.map(AIDestinationPicker.Item.init(profile:))
        snapshot.aiSchedule = AIScheduleViewState(schedule: aiSchedule, warning: aiScheduleWarning,
            destination: meetingAIProfiles.count > 1 ? aiScheduleConfiguration?.name : nil,
            availability: scheduleAvailability, hasChanges: scheduleHasChanges)
        if let config = meetingAI {
            let controller = aiRecord?.controller
            let slot = config.slot
            // 各印の接続状態と現世代は、その質問を送った枠のものを渡す。選択中の宛先で全行を
            // 塗ると、Aを作り直しただけでBの正常な返事まで「旧接続から」になる。
            var connections: [Int: AIConnectionStatus] = [:], generations: [Int: Int] = [:]
            var canSubmits: [Int: Bool] = [:], progresses: [Int: String] = [:]
            var participants: [Int: String] = [:], openablePanes: Set<Int> = []
            for profile in meetingAIProfiles {
                connections[profile.slot] = controller?.connectionStatus(slot: profile.slot) ?? .unknown
                generations[profile.slot] = controller?.generation(slot: profile.slot) ?? 1
                canSubmits[profile.slot] = snapshot.canSubmitAI && aiTasks[profile.slot] == nil
                    && ((controller?.canSend(slot: profile.slot) ?? true) || controller?.canAppend(slot: profile.slot) == true)
                progresses[profile.slot] = aiProgresses[profile.slot]
                participants[profile.slot] = profile.participantName
                if controller?.canOpenPane(slot: profile.slot) == true { openablePanes.insert(profile.slot) }
            }
            // 引数が多すぎると型検査が通らなくなるので、組み立ててから渡す。
            var state = AIViewState()
            state.rangeBoundaries = controller?.rangeBoundaries(slot: rangeAutomaticSlot, utterances: snapshot.utterances) ?? AIRangeBoundaries()
            state.conversation = controller?.conversation
            state.participant = config.participantName
            state.connection = connections[slot] ?? .unknown
            state.warning = aiWarning ?? aiRecord?.saveWarning ?? controller?.warning
            state.progress = aiProgresses[slot]
            state.isPreparing = !pendingAIDispatch.isEmpty
            state.automaticPreparing = pendingAIDispatch.keys.contains { aiSubmissionTriggers[$0] == .scheduled }
            state.manualPreparing = pendingAIDispatch.keys.contains { aiSubmissionTriggers[$0] != .scheduled }
            let unconfirmed = controller?.conversation.questions.filter { controller!.isReturnUnconfirmed($0) } ?? []
            state.unconfirmed = Set(unconfirmed.map { $0.request.id })
            state.progressReports = controller?.progressReports ?? [:]
            // 編集の直前で基準を置き直し、送信後・編集前に人が触った分を強調へ混ぜない。
            minutesHighlight.observe(state.progressReports)
            state.minutesHighlightRevision = minutesHighlight.revision
            state.canSubmit = canSubmits[slot] ?? true
            state.canAsk = snapshot.canSubmitAI
            state.submissionID = aiCompleted
            state.draft = aiDraft
            state.canOpenPane = openablePanes.contains(slot)
            state.canRecreate = controller != nil && aiTasks[slot] == nil
                && (aiWarning != nil || connections[slot] == .disconnected)
            state.generation = generations[slot] ?? 1
            state.profiles = meetingAIProfiles.map { ($0.slot, $0.name) }
            state.selectedSlot = slot
            state.defaultSlot = controller?.defaultSlot ?? 1
            state.connections = connections
            state.generations = generations
            state.canSubmits = canSubmits
            state.appendingSlots = Set(meetingAIProfiles.filter { controller?.awaitingRequest(slot: $0.slot) != nil }.map(\.slot))
            state.progresses = progresses
            state.participants = participants
            state.openablePanes = openablePanes
            state.avatarSources = Dictionary(uniqueKeysWithValues: meetingAIProfiles.compactMap { profile in
                profile.avatar.map { (profile.slot, $0) }
            })
            state.modelLabels = Dictionary(uniqueKeysWithValues: meetingAIProfiles.map {
                ($0.slot, AIModelLabel(profile: $0))
            })
            snapshot.ai = state
        } else { snapshot.ai = nil }
        onChange?(snapshot)
    }

    /// 停止後の会議の保存に失敗し、最新の会議の記録がメモリにだけ残っているか。
    /// 保存に失敗しても状態は待機中へ戻るので、終了すると失う。「アップデートを確認…」が終了させない条件
    /// 音量の記録だけ書けなかった場合も含む。終了すると、書き直しに要るメモリ上の音量の記録を失う。
    /// AIの記録が会議データを持っていれば記録の保存の警告で、持つ前はセッションの保存の結果で決める。
    /// AIの記録は、返事を取り込んだ後の保存だけが失敗することがある。そのときセッションの保存の結果は成功のまま。
    /// 停止後の初回のAI送信では、記録を作ってから会議データを渡すまでの間に失敗することがある
    var hasUnsavedMeeting: Bool {
        guard snapshot.state == .idle, archive != nil else { return false }
        if let aiRecord, aiRecord.archive != nil { return aiRecord.saveWarning != nil }
        return !snapshot.saved || levelsSaveFailed
    }

    /// 「…」の「保存を再試行」を出すか。「アップデートを確認…」が終了させない未保存と同じ条件にする
    private var canRetrySave: Bool { hasUnsavedMeeting }

    /// 「保存を再試行」。会議の内容と設定は変えず、停止時と同じ保存をやり直す。
    /// AIの記録が会議データを持っていれば登録簿ごと保存し直し、結果は `aiChanged` で受け取る。
    /// 持つ前はセッションの保存を通し、メモリにある会議データを記録へ渡す
    func retrySave() {
        if aiRecord?.archive != nil { aiStore?.retrySaves(); return }
        guard canRetrySave else { return }
        save()
        emit()
    }

    private func save() {
        guard var archive else { return }
        let result = aiStore?.save(&archive, for: handoff.meetingID) ?? archive.save()
        self.archive = archive
        applySaveResult(result)
    }

    private func applySaveResult(_ result: MeetingArchive.SaveResult) {
        snapshot.utterances = result.utterances
        refreshAudioSnapshot()
        snapshot.message = result.message
        snapshot.saved = result.succeeded
        levelsSaveFailed = !result.levelsSucceeded
        if !result.succeeded { log(result.message) }
    }

    func updateAIDraft(_ text: String) { aiDraft = text }
    func updateAIWorkAllowed(_ allowed: Bool) { aiWorkAllowed = allowed }
    /// シートが持つ枠を受け取る。確認への返答は元質問の枠で開くので、選択中の宛先とは限らない。
    func beginAIDraft(slot requested: Int? = nil) {
        let slot = requested ?? meetingAI?.slot
        manualAISheetSlot = slot
        // 手動へ譲るのは同じ宛先の自動だけ。別プロファイルの自動送信は止めない。
        if let slot { yieldAutomatic(slot: slot) }
        aiCompleted = nil
        emit()
    }
    func endAIDraft() { manualAISheetSlot = nil }

    /// 進行中の自動送信を手動へ譲る。送信試行済みのrequestは取り消さず、既存の返事待ちに従う。
    private func yieldAutomatic(slot: Int) {
        // 返事待ちの判定はこの枠だけで行う。会議全体で見ると、別プロファイルが返事待ちの間
        // 自動送信を止められず、停止したはずの依頼が接続完了後に飛ぶ。
        let awaiting = aiRecord?.controller.conversation.questions.contains {
            ($0.request.envelope.participant.profileSlot ?? aiRecord?.controller.defaultSlot ?? 1) == slot
                && $0.isAwaitingResult
        } ?? false
        guard aiSubmissionTriggers[slot] == .scheduled, aiTasks[slot] != nil, !awaiting else { return }
        if aiPhases[slot] == .confirmationWait || aiRecord?.controller.isSending == true { cancelAIPreparation(slot: slot) }
        else {
            cancelledAutomaticOwners[slot] = aiSubmissionOwners[slot]
            pendingAIDispatch[slot] = nil
        }
    }

    func cancelAIPreparation(slot: Int? = nil) {
        let targets = slot.map { [$0] } ?? Array(aiTasks.keys) + aiSubmissionOwners.keys.filter { aiTasks[$0] == nil }
        for target in Set(targets) {
            aiSubmissionOwners[target] = UUID(); aiSubmissionTriggers[target] = nil
            aiTasks[target]?.cancel(); aiTasks[target] = nil
            aiPhases[target] = nil; aiProgresses[target] = nil
            pendingAIDispatch[target] = nil
        }
        guard let controller = aiRecord?.controller else { return }
        for q in controller.conversation.questions where q.state == .prepared {
            let owner = q.request.envelope.participant.profileSlot ?? controller.defaultSlot
            guard slot == nil || slot == owner else { continue }
            try? controller.cancel(q.request.id)
        }
    }

    func cancelAI(_ id: UUID) {
        do {
            let wasPrepared = aiRecord?.controller.conversation.questions.first(where: { $0.request.id == id })?.state == .prepared
            let owner = aiRequestOwners[id]
            try aiRecord?.controller.cancel(id)
            if wasPrepared, let owner, let question = aiRecord?.controller.conversation.questions.first(where: { $0.request.id == id }) {
                let slot = question.request.envelope.participant.profileSlot ?? aiRecord?.controller.defaultSlot ?? 1
                if pendingAIDispatch[slot] == owner { pendingAIDispatch[slot] = nil }
            }
        } catch { aiWarning = "取消を保存できません" }
        emit()
    }

    func resolveAI(_ id: UUID) {
        guard snapshot.canSubmitAI, let controller = aiRecord?.controller else { return }
        do { try controller.resolveManually(id); aiWarning = nil }
        catch { aiWarning = "確認を返答済みにできません" }
        emit()
    }
    func recreateAI() {
        do { try aiRecord?.controller.newGeneration(slot: meetingAI?.slot); aiWarning = nil }
        catch { aiWarning = "接続を作り直せません" }
        emit()
    }
    func showAIPane(slot requested: Int? = nil) {
        let slot = requested ?? meetingAI?.slot
        Task { do { try await aiRecord?.controller.showPane(slot: slot) } catch { aiWarning = "herdrのペインを開けません"; emit() } }
    }

    func aiRangePreview(full: Bool, slot: Int? = nil) -> String {
        let lines = TranscriptRenderer.lines(snapshot.includedUtterances, names: snapshot.names, timeline: snapshot.timeline)
        guard let url = snapshot.markdownURL else { return "確定した会話はまだありません" }
        let context: AIContextSnapshot?
        if let controller = aiRecord?.controller { context = try? controller.preview(lines: lines, full: full, slot: slot ?? meetingAI?.slot) }
        else {
            var history = try? AIStreamHistory(meetingID: aiMeetingID)
            context = try? history?.prepare(lines: lines, outputDirectory: url.deletingLastPathComponent(), full: full)
        }
        guard let context, context.readLineCount > 0 else { return "追加の確定行なし · 送信時点で範囲を確定" }
        let time = context.timeRange.map { " · \($0.start)〜\($0.end)" } ?? ""
        return "対象: \(context.readStartLine)〜\(context.lines.count)行\(time) · 送信時に確定"
    }

    /// 手動と自動の共通入口。収録位置・宛先・問いは最初に固定し、待ち中の追加発話を混ぜない。
    func submitAI(question: String, full: Bool, parent: UUID?, helper: URL,
                  launch: ((ResolvedAIConfig, URL, AIConversationController) throws -> (URL, [String]))? = nil,
                  trigger: AIParticipantContext.Trigger? = nil, workAllowed suppliedWorkAllowed: Bool? = nil,
                  profile: ResolvedAIConfig? = nil, updateManualDestination: Bool = false,
                  onSent: ((Bool, String?) -> Void)? = nil) {
        // 確認への返答は元質問の宛先へ固定する。呼び手が別の宛先を渡していても、そちらを優先しない。
        let parentSlot = parent.flatMap { id in
            aiRecord?.controller.conversation.questions.first { $0.request.id == id }?
                .request.envelope.participant.profileSlot
        }
        let selected = parentSlot.flatMap { slot in meetingAIProfiles.first { $0.slot == slot } }
            ?? profile ?? (trigger == .scheduled ? aiScheduleConfiguration : meetingAI)
        // 停止後に送れるのは自動の「最後の1回」だけ。人の依頼はペインを閉じる前に締め切る。
        guard trigger == .scheduled ? snapshot.canShare : snapshot.canSubmitAI,
              let config = selected, aiTasks[config.slot] == nil,
              let url = snapshot.markdownURL, let aiStore else { return }
        let slot = config.slot
        let appendixRequest = trigger == nil && parent == nil
            ? aiRecord?.controller.awaitingRequest(slot: slot)?.request.id : nil
        let meetingID = handoff.meetingID, capturedAt = Date(), cutoff = snapshot.state == .idle ? snapshot.elapsed : pause.audioTime
        // 書き先は送信操作の入口で固定する。ボードの会議は人の指定が無ければAI通知を引き継ぐ。
        let minutesPath: String?
        let boardHeading: String?
        let participantNames: [String]
        do {
            let state = try aiStore.minutesStores.store(meetingID: meetingID, markdownURL: url).state
            minutesPath = state.participantMinutesPath
            participantNames = SpeakerSuggestions.participants(at: state.minutesPath.map { URL(fileURLWithPath: $0) },
                                                               key: snapshot.participantsKey)
            // ボードを持たない宛先の自動送信を、ボードの更新として記録・解釈しない。
            // 手動は宛先を問わず会議のボードを保護する。
            boardHeading = trigger == .scheduled ? config.board : state.boardHeading
        }
        catch { aiWarning = "議事録の書き先を確認できません"; emit(); return }
        // 開始時のプロンプトを使い回すと初版の作成指示が残る。毎回、固定したパスに合わせる。
        let question = trigger == .scheduled && config.board != nil
            ? config.scheduledPrompt(minutesPath: minutesPath) : question
        let identification = config.identifySpeakers ? speakerIdentification(participants: participantNames, url: url) : nil
        // 無音の間に保留していた今の画面を、値を取る前に公開する。公開は同期で終わるので、送信の準備は待たない。
        // 定期自動送信は、保留を除いた変更で送ると決まった後にここへ来る。
        releaseHeldScreens()
        let names = snapshot.names, timeline = snapshot.timeline, typed = typedEntries
        let exclusion = audioExclusion
        let workAllowed = suppliedWorkAllowed ?? aiWorkAllowed
        let owner = UUID(), scheduleRun = aiSchedule?.runID
        aiSubmissionOwners[slot] = owner; aiSubmissionTriggers[slot] = trigger
        pendingAIDispatch[slot] = owner
        if trigger == nil { aiDraft = question; aiCompleted = nil }
        aiWarning = nil; aiProgresses[slot] = "送信の準備中"
        aiPhases[slot] = .confirmationWait
        aiTasks[slot] = Task { [weak self] in
            guard let self else { return }
            var sent = false
            var failureReason = "送信が中断されました"
            defer { onSent?(sent, sent ? nil : failureReason) }
            var request: AIRequest?
            defer {
                if let request { aiRequestOwners[request.id] = nil }
                if meetingID == handoff.meetingID, aiSubmissionOwners[slot] == owner {
                    aiTasks[slot] = nil; aiPhases[slot] = nil; aiProgresses[slot] = nil; aiSubmissionTriggers[slot] = nil
                    if pendingAIDispatch[slot] == owner { pendingAIDispatch[slot] = nil }
                    observeAIScheduleResults(); emit()
                }
            }
            do {
                let record = try aiStore.begin(meetingID: meetingID, markdownURL: url, profiles: meetingAIProfiles)
                configureSpeakerIdentification(record.controller)
                try record.controller.setSpeakerNames(snapshot.names)
                if let slot = rangeAutomaticSlot { aiStore.setAutomaticSlot(slot, for: record) }
                try record.controller.register(meetingAIProfiles)
                // 受付後に返事が到着しても、固定した元の依頼へ追記を記録して送り直す。
                guard appendixRequest != nil || record.controller.canSend(slot: config.slot) else { throw AIHerdrError.notReady }
                if snapshot.state == .idle, var archive, record.archive == nil {
                    let saved = aiStore.save(&archive, for: meetingID); self.archive = archive
                    // 今の会議なら、結果をヘッダーと「保存を再試行」へ返す。送信が後で失敗しても表示を古いまま残さない
                    if meetingID == handoff.meetingID { applySaveResult(saved) }
                    guard saved.succeeded else { throw AIError.unsafeFile }
                }
                let capture = try await AIConfirmationWait.capture(waitForFinalResults: !(transcriber?.hasFastResults ?? false), latest: {
                    guard self.handoff.meetingID == meetingID, self.snapshot.canShare else { throw CancellationError() }
                    if let transcriber = self.transcriber {
                        let latest = await transcriber.snapshot()
                        let tokens = latest.tokens, count = latest.finalCount
                        // 区間は processedUntil と同じ時点に消費タスクから受け取ったもの
                        let speakers = names.diarizationEnabled
                            ? self.speakerMapping.apply(Aligner.speakers(for: tokens, segments: self.speakerSegments))
                            : Array<Int?>(repeating: nil, count: tokens.count)
                        return try AICapture(tokens: tokens, speakers: speakers, finalCount: count, processedUntil: self.consumedAudioTime,
                            cutoff: cutoff, names: names, timeline: timeline, typed: typed,
                            audioExclusion: exclusion, audioLevels: self.audioLevelMeter?.track(), dictionary: self.dictionary)
                    } else {
                        let speakers = names.diarizationEnabled
                            ? self.speakerMapping.apply(Aligner.speakers(for: self.finalTokens, segments: self.speakerSegments))
                            : Array<Int?>(repeating: nil, count: self.finalTokens.count)
                        return try AICapture(tokens: self.finalTokens, speakers: speakers,
                            finalCount: self.finalTokens.count, processedUntil: self.snapshot.elapsed, cutoff: cutoff, names: names, timeline: timeline, typed: typed,
                            audioExclusion: exclusion, audioLevels: self.archive?.original.audioLevels ?? self.audioLevelMeter?.track(),
                            dictionary: self.dictionary)
                    }
                }, progress: { seconds in self.aiProgresses[slot] = "聞き取りの確定待ち · あと\(seconds)秒"; self.emit() })
                try Task.checkCancellation()
                guard aiSubmissionOwners[slot] == owner else { throw CancellationError() }
                guard consumedAudioTime >= cutoff else { throw AIError.invalid("audio not processed") }
                if question.isEmpty, capture.voiceExcluded {
                    failureReason = "末尾の声は小音量のため除外されました。問いを入力するか、除外設定を調整してください"
                    aiWarning = failureReason
                    return
                }
                if trigger == .scheduled, !record.controller.hasChanges(lines: capture.lines, slot: config.slot) { return }
                if let appendixRequest {
                    aiPhases[slot] = .preparingAndSending
                    try await record.controller.append(to: appendixRequest, lines: capture.lines, question: question,
                        capturedAt: capturedAt, cutoff: cutoff, tail: capture.tail, config: config)
                    sent = true; aiDraft = ""
                    return
                }
                // prepareの通知から録音停止が始まっても、確定待ちの取消へ戻さない。
                aiPhases[slot] = .preparingAndSending
                // 内蔵節を付けると上限を超える長い問いは、提案、割当の順に外して本文を届ける。外したものは次の送信で渡せる
                var identification = identification
                var replacements = config.suggestReplacements
                    ? ReplacementSuggestions.context(for: record.controller.conversation.replacementSuggestions) : nil
                if question.utf8.count + AIBuiltInPrompts.overhead(identification: identification, replacements: replacements)
                    > AILimits.questionBytes { replacements = nil }
                if question.utf8.count + AIBuiltInPrompts.overhead(identification: identification, replacements: nil)
                    > AILimits.questionBytes { identification = nil }
                let fixed = try record.controller.prepare(lines: capture.lines, question: question, voiceQuestion: capture.voice,
                    capturedAt: capturedAt, cutoff: cutoff, tail: capture.tail, config: config, helper: helper, parent: parent, full: full,
                    workAllowed: workAllowed, voiceUtteranceStart: capture.voiceUtteranceStart, trigger: trigger,
                    minutesPath: minutesPath, boardHeading: boardHeading, speakerIdentification: identification,
                    replacementSuggestion: replacements)
                request = fixed
                aiRequestOwners[fixed.id] = owner
                if trigger == .scheduled, let scheduleRun {
                    aiSchedule?.register(requestID: fixed.id, meetingID: meetingID, runID: scheduleRun)
                }
                let executable: URL, arguments: [String]
                if let launch { (executable, arguments) = try launch(config, helper, record.controller) }
                else {
                    let settings = try AILaunchConfiguration(config: config, helper: helper, controller: record.controller)
                    executable = settings.executable; arguments = settings.arguments
                }
                aiProgresses[slot] = "AIの入力準備を確認中。初回設定はherdrで確認してください"; emit()
                let format = DateFormatter(); format.dateFormat = "HH:mm"
                try await record.controller.connect(config: config, label: "KIKIGAKI \(config.participantName) \(format.string(from: startedAt))", executable: executable, arguments: arguments)
                try Task.checkCancellation()
                guard handoff.meetingID == meetingID, aiSubmissionOwners[slot] == owner else { throw CancellationError() }
                guard cancelledAutomaticOwners[slot] != owner else { throw CancellationError() }
                aiProgresses[slot] = "送信中"; emit()
                try await record.controller.send(fixed, config: config, willBeginSending: { [self] in
                    guard self.handoff.meetingID == meetingID, self.aiSubmissionOwners[slot] == owner,
                          self.cancelledAutomaticOwners[slot] != owner,
                          trigger != .scheduled || self.aiSchedule?.runID == scheduleRun else { throw CancellationError() }
                }, didBeginSending: { [self] sentAt in
                    guard self.handoff.meetingID == meetingID, self.aiSubmissionOwners[slot] == owner else { return }
                    if self.pendingAIDispatch[slot] == owner { self.pendingAIDispatch[slot] = nil }
                    // 議事録の強調は、この依頼で編集された箇所だけを残す。送った時点の本文を基準にする。
                    self.minutesHighlight.didSend(fixed.id)
                    if trigger == .scheduled, let scheduleRun {
                        self.aiSchedule?.didBeginSending(requestID: fixed.id, meetingID: meetingID, runID: scheduleRun, at: sentAt)
                        if CommandLine.arguments.contains("--replay"), ProcessInfo.processInfo.environment["KIKIGAKI_DEBUG_AI_AUTO"] != nil {
                            FileHandle.standardError.write(Data("[schedule-dispatch] at=\(sentAt.timeIntervalSince1970) next=\(self.aiSchedule?.nextFire?.timeIntervalSince1970 ?? 0) request=\(fixed.id)\n".utf8))
                        }
                    }
                    self.emit()
                })
                sent = true
                // 選び直しだけでは変えず、送信成功後に合図と次のシートの宛先へ反映する。
                // 返答・再送・自動・声の合図の呼び出しでは、この指定を渡さない。
                if updateManualDestination, parent == nil, trigger == nil,
                   handoff.meetingID == meetingID, aiSubmissionOwners[slot] == owner {
                    meetingManualAI = config
                }
                if trigger == nil { aiDraft = ""; aiCompleted = fixed.id }
            } catch is CancellationError {
                if let request { try? aiStore.records[meetingID]?.controller.cancel(request.id) }
            } catch {
                let messages = Self.aiSendFailureMessages(error)
                if let request, aiStore.records[meetingID]?.controller.conversation.questions.first(where: { $0.request.id == request.id })?.state == .prepared {
                    try? aiStore.records[meetingID]?.controller.fail(request.id, reason: messages.request)
                }
                log("AI送信に失敗(slot \(slot)): \(error)")
                failureReason = messages.footer
                if meetingID == handoff.meetingID { aiWarning = failureReason }
            }
        }
        emit()
    }

    /// 送信の失敗を、依頼の行の理由とフッターの警告へ分ける。
    /// 信頼確認の待ちと見分けられるのは、Claudeの連携が無くて準備待ちが切れたときだけ。他の理由は従来の文言のまま。
    static func aiSendFailureMessages(_ error: Error) -> (request: String, footer: String) {
        if error as? AIHerdrError == .claudeIntegrationMissing {
            return ("入力前に停止しました。herdrのClaude連携を確認してください", "送信を完了できません。herdrのClaude連携を確認してください")
        }
        return ("入力前に停止しました。接続先と設定を確認してください", "送信を完了できません。herdrのペインと設定を確認してください")
    }

    private func aiChanged() {
        if let names = aiRecord?.controller.conversation.speakerNames {
            snapshot.names = names
            archive?.original.names = names
        }
        observeAIScheduleResults()
        if snapshot.state == .idle, let result = aiRecord?.saveResult {
            snapshot.saved = result.succeeded; snapshot.message = result.message
            levelsSaveFailed = !result.levelsSucceeded
        }
        // 記録の側で保存し直した会議データを受け取る。`.levels.json` を書けたかもここに乗るので、
        // 古いままだと次の改名や除外の変更で、書けたはずの音量の記録を再び書けなくなる
        if snapshot.state == .idle, archive != nil, var updated = aiRecord?.archive {
            if let names = aiRecord?.controller.conversation.speakerNames { updated.original.names = names }
            archive = updated
        }
        // AIの提案の取り込みと決定で、この会議に当てる辞書が変わる
        applyEffectiveDictionary()
        emit()
    }

    /// 会議IDを捕捉し、次の録音が始まったあとの旧会議への適用を防ぐ。
    func configureSpeakerIdentification(_ controller: AIConversationController) {
        let meetingID = handoff.meetingID
        controller.speakerDiagnostic = log
        controller.onSpeakersIdentified = { [weak self] previous, current in
            guard let self, self.handoff.meetingID == meetingID else { return }
            self.snapshot.speakerReveals = SpeakerReveal.changes(from: previous, to: current, state: self.snapshot.state)
        }
        controller.speakerContext = { [weak self] in
            guard let self, self.handoff.meetingID == meetingID else { return nil }
            return (self.snapshot.names, self.snapshot.detectedSpeakerSlots, self.snapshot.speakerMapping,
                TranscriptRenderer.lines(self.snapshot.utterances, names: self.snapshot.names, timeline: self.snapshot.timeline),
                self.snapshot.utterances.map(\.text))
        }
        controller.replacementContext = { [weak self] in
            guard let self, self.handoff.meetingID == meetingID else { return nil }
            return (self.fileDictionary, self.snapshot.utterances.filter { $0.kind == .voice }.map(\.originalText),
                TranscriptRenderer.lines(self.snapshot.utterances, names: self.snapshot.names, timeline: self.snapshot.timeline))
        }
        // 追記の送り直しは新しい依頼なので、元の依頼の固定情報ではなく、いまの名前で作り直す。
        controller.speakerIdentification = { [weak self] in
            guard let self, self.handoff.meetingID == meetingID, let url = self.snapshot.markdownURL, let aiStore = self.aiStore,
                  let state = try? aiStore.minutesStores.store(meetingID: meetingID, markdownURL: url).state else { return nil }
            let participants = SpeakerSuggestions.participants(at: state.minutesPath.map { URL(fileURLWithPath: $0) },
                                                               key: self.snapshot.participantsKey)
            return self.speakerIdentification(participants: participants, url: url)
        }
    }

    private func speakerIdentification(participants: [String], url: URL) -> SpeakerIdentification? {
        SpeakerIdentification.make(
            names: snapshot.names, detected: snapshot.detectedSpeakerSlots, mapping: snapshot.speakerMapping,
            participants: participants,
            speakers: snapshot.speakers,
            frequent: SpeakerSuggestions.frequentNames(in: url.deletingLastPathComponent(), excluding: url))
    }

#if DEBUG
    /// 音声エンジンを起動せず、送信と録音終了の競合を本番メソッドで検証するための初期状態。
    convenience init(testingRecordingAt url: URL, config: ResolvedConfig, aiStore: AIRecordStore,
                     recordedSamples: Int = 0, finishAudio: @escaping () async -> Void = {}, diarizationEnabled: Bool = true) {
        self.init(config: config, models: { throw CancellationError() }, log: { _ in }, aiStore: aiStore)
        snapshot.state = .recording; snapshot.markdownURL = url
        snapshot.names.diarizationEnabled = diarizationEnabled
        let (stream, continuation) = AsyncStream<[Float]>.makeStream()
        pause.accept(Array(repeating: 0, count: recordedSamples), into: continuation)
        continuation.finish()
        consumer = Task {
            for await _ in stream { }
            await finishAudio()
            return PipelineResult(fedSamples: recordedSamples)
        }
        emit()
    }
    /// 次の会議へ移った状態を作る。録音の全経路を通さずに、会議IDの入れ替わりと
    /// 会議をまたがない状態の初期化だけを再現する。録音中の状態も作り直す
    func beginNextMeetingForTesting(recording: Bool = false) {
        preparationID = UUID()
        handoff = HandoffHistory()
        resetMeetingAIState(config)
        if recording { snapshot.state = .recording }
    }
    var undiarizedResultHandlerForTesting: ([TimedToken], Int) -> Void {
        let generation = preparationID
        return { [weak self] tokens, count in
            self?.publishUndiarized(.init(tokens: tokens, finalCount: count, accurateFinalCount: count), generation: generation)
        }
    }
    var undiarizedSnapshotHandlerForTesting: (TranscriptMerge.Snapshot) -> Void {
        let generation = preparationID
        return { [weak self] value in self?.publishUndiarized(value, generation: generation) }
    }
    /// ASRを起動しない検証では、送信のcaptureが読む確定本文も同時に用意する。
    func publishUndiarizedForTesting(_ value: TranscriptMerge.Snapshot, elapsed: Double) {
        finalTokens = value.tokens
        consumedAudioTime = elapsed; snapshot.elapsed = elapsed
        publishUndiarized(value, generation: preparationID)
    }
    var pendingUndiarizedDrawForTesting: Task<Void, Never>? { pendingUndiarizedDraw }
    func saveInterimForTesting(now: Date = Date()) { saveInterim(now: now); emit() }
    /// 文字起こしを起動しない検証で、停止時に最終化した結果として使うトークン
    var finishedTokensForTesting: [TimedToken]?
    /// 音声エンジンを起動せず、音声ファイルの会議として停止から仕上げを検証するため。
    func setAudioFileForTesting(_ file: AudioFile) { snapshot.audioFile = file; emit() }
    func startInterimSavesForTesting(intervalSeconds: Int) { startInterimSaves(intervalSeconds: intervalSeconds) }
    var submissionTaskForTesting: Task<Void, Never>? { aiTasks[meetingAI?.slot ?? 1] ?? aiTasks.values.first }
    var paneCleanupTaskForTesting: Task<Void, Never>? { aiCleanupTasks[handoff.meetingID] }
    func paneCleanupTaskForTesting(meetingID: UUID) -> Task<Void, Never>? { aiCleanupTasks[meetingID] }
    func submissionTaskForTesting(slot: Int) -> Task<Void, Never>? { aiTasks[slot] }
    func publishForTesting(tokens: [TimedToken], speakers: [Int?], elapsed: Double,
                           finalCount: Int? = nil, accurateFinalCount: Int? = nil, frozenCount: Int = 0) {
        finalTokens = tokens
        receiveSpeakerState(segments: zip(tokens, speakers).compactMap { token, slot in
            slot.map { SpeakerSegment(speaker: $0, start: token.start, end: token.end) }
        })
        consumedAudioTime = elapsed
        publishLive(SpeakerTranscript(tokens: tokens, speakers: speakers, finalCount: finalCount ?? tokens.count,
                                     accurateFinalCount: accurateFinalCount ?? tokens.count, frozenCount: frozenCount), elapsed: elapsed)
    }
#endif

    /// 検証用の書き出しの環境変数を読む。DEBUGビルドだけで効く。
    /// 廃止した試験変数は録音を始めずに止める。試したつもりで本番の判定のまま比べないため
    private func configureSpeakerTrial(markdownURL: URL, diarizationEnabled: Bool) throws {
        trialDump = nil
#if DEBUG
        let trial = try SpeakerTrial.Settings(environment: ProcessInfo.processInfo.environment)
        guard let dump = trial.dumpDirectory else { return }
        guard diarizationEnabled else { log("[trial] 話者判別が無効の会議なので書き出さない"); return }
        let replay = CommandLine.arguments.contains("--replay")
        let pace = !replay ? "mic"
            : ProcessInfo.processInfo.environment["KIKIGAKI_DEBUG_REPLAY_REALTIME"] == "1" ? "replay-realtime" : "replay-accelerated"
        trialDump = try SpeakerTrialDump(
            directory: URL(fileURLWithPath: dump).appendingPathComponent(markdownURL.deletingPathExtension().lastPathComponent),
            meta: SpeakerTrial.Meta(pace: pace))
        log("[trial] dump=\(trialDump?.directory.path ?? "なし")")
#endif
    }

    private func tearDown() async {
        if let screenRecorder {
            screenRecorder.invalidate()
            await enqueueScreen { await screenRecorder.closeStream() }.value
            self.screenRecorder = nil
        }
        discardHeldScreens()
        interimSaveTask?.cancel(); interimSaveTask = nil
        pendingUndiarizedDraw?.cancel(); pendingUndiarizedDraw = nil
        source?.stop()
        source = nil
        samplesIn?.finish()
        samplesIn = nil
        _ = await consumer?.value
        consumer = nil
        wav?.close()
        wav = nil
        diarizer = nil
        transcriber = nil
        trialDump = nil
    }

    /// 音声を1本の消費タスクで処理する。WAV書き出し→話者判別→文字起こしの順に同じチャンクを流し、
    /// 0.5秒ごとに突き合わせて表示へ渡す。話者判定は `SpeakerFreeze` の猶予を過ぎた分から凍結する
    private func makeConsumer(
        stream: AsyncStream<[Float]>, transcriber: AppleTranscriber, diarizer: SpeakerDiarizer?, wav: WavWriter?,
        feedGate: FileFeedGate? = nil, generation: UUID
    ) -> Task<PipelineResult, Never> {
        let log = self.log
        let trialDump = trialDump
        // self を強く持つ。stop() が消費タスクの終了を待つので、タスクの寿命は会議の間だけ
        return Task.detached(priority: .userInitiated) {
            var result = PipelineResult()
            var lastDraw = Date.distantPast
            var segments: [SpeakerSegment] = []
            var judgedUntil = 0.0
            for await chunk in stream {
                result.fedSamples += chunk.count
                do { try wav?.write(chunk) } catch { result.wavWriteFailed = true; log("WAV書き出しに失敗: \(error)") }
                do { try diarizer?.process(chunk) } catch { log("話者判別に失敗。以後は判定済みの区間だけを使う: \(error)") }
                do { try transcriber.feed(chunk) } catch { log("文字起こしへの入力に失敗: \(error)") }
                feedGate?.consume(chunk.count)
                let consumed = Double(result.fedSamples) / 16000
                // 区間は判定が進んだときだけ変わる。描画の間引きとは独立に、消費位置と同じ更新で渡す。
                // AI送信が別々の時点の区間と消費位置を組み合わせないようにするため
                let advanced = diarizer.map { $0.finalizedDuration > judgedUntil } ?? false
                if let diarizer, advanced {
                    judgedUntil = diarizer.finalizedDuration
                    segments = diarizer.segments()
                }
                let judged = advanced ? segments : nil
                // 既存の供給後の更新へ計測を併せる。OFF時に供給前のMainActor待ちを増やさない。
                await MainActor.run {
                    guard self.preparationID == generation else { return }
                    self.audioLevelMeter?.append(chunk)
                    self.consumedAudioTime = consumed
                    // 音量の計測と同じ更新で、話し始めと音量待ちの画面を決める。
                    if self.advanceHeldScreens(), self.snapshot.state == .recording || self.snapshot.state == .paused {
                        self.refreshLive(); self.emit()
                    }
                    if let judged { self.receiveSpeakerState(segments: judged) }
                }

                guard Date().timeIntervalSince(lastDraw) >= 0.5 else { continue }
                lastDraw = Date()
                // 無効時の本文は結果通知だけで更新する。古いsnapshotが新しい確定結果を戻さない。
                guard diarizer != nil else {
                    await MainActor.run {
                        guard self.preparationID == generation,
                              self.snapshot.state == .recording || self.snapshot.state == .paused else { return }
                        self.snapshot.elapsed = consumed
                        self.emit()
                    }
                    continue
                }
                let latest = await transcriber.snapshot()
                let tokens = latest.tokens, finalCount = latest.finalCount
                let elapsed = Double(result.fedSamples) / 16000
                let frozenBefore = result.frozen.count
                let speakers = Aligner.speakers(for: tokens, segments: segments, frozen: result.frozen)
                result.frozen = SpeakerFreeze.advanceByPhrase(
                    frozen: result.frozen, speakers: speakers, tokens: tokens, accurateFinalCount: latest.accurateFinalCount,
                    judgedUntil: judgedUntil)
                trialDump?.record(SpeakerTrial.Snapshot(
                    elapsed: elapsed, uptime: ProcessInfo.processInfo.systemUptime, tokens: tokens, finalCount: finalCount,
                    accurateFinalCount: latest.accurateFinalCount, judgedUntil: judgedUntil, segments: segments),
                    frozenAppended: Array(result.frozen.dropFirst(frozenBefore)))
                let live = SpeakerTranscript(tokens: tokens, speakers: speakers, finalCount: finalCount,
                                             accurateFinalCount: latest.accurateFinalCount, frozenCount: result.frozen.count)
                await MainActor.run {
                    self.publishLive(live, elapsed: elapsed)
                }
            }
            return result
        }
    }

    /// 入力が止まった一時停止中にも確定を反映する。有効時の凍結列には触れない。
    private func publishUndiarized(_ value: TranscriptMerge.Snapshot, generation: UUID) {
        guard preparationID == generation, !snapshot.names.diarizationEnabled,
              snapshot.state == .recording || snapshot.state == .paused else { return }
        let newlyFinalized = value.finalCount > liveSource.finalCount
            || value.accurateFinalCount > liveSource.accurateFinalCount
        liveSource.tokens = value.tokens
        liveSource.finalCount = value.finalCount
        liveSource.accurateFinalCount = value.accurateFinalCount
        let remaining = 0.5 - (ProcessInfo.processInfo.systemUptime - lastUndiarizedDraw)
        if newlyFinalized || remaining <= 0 {
            pendingUndiarizedDraw?.cancel(); pendingUndiarizedDraw = nil
            flushUndiarized(generation: generation)
        } else if pendingUndiarizedDraw == nil {
            // 暫定だけをまとめる。最後の通知の後に入力が止まっても最新の暫定文字を反映する。
            let deadline = lastUndiarizedDraw + 0.5
            pendingUndiarizedDraw = Task { [weak self] in
                // MainActorが混んでTaskの開始が遅れても、そこからさらに0.5秒待たない。
                let delay = deadline - ProcessInfo.processInfo.systemUptime
                if delay > 0 {
                    do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                }
                guard !Task.isCancelled, let self, self.preparationID == generation else { return }
                self.pendingUndiarizedDraw = nil
                self.flushUndiarized(generation: generation)
            }
        }
    }

    private func flushUndiarized(generation: UUID) {
        guard preparationID == generation, !snapshot.names.diarizationEnabled,
              snapshot.state == .recording || snapshot.state == .paused else { return }
        let newlyFinalized = liveSource.finalCount > lastUndiarizedFinalCount
        lastUndiarizedFinalCount = liveSource.finalCount
        lastUndiarizedDraw = ProcessInfo.processInfo.systemUptime
        refreshLive()
        diagnostics.liveTraceLines(snapshot.utterances, names: snapshot.names, elapsed: consumedAudioTime).forEach(log)
        emit()
        observeAutoSendPhrases()
        if diagnostics.showsLiveTrace && newlyFinalized {
            log(String(format: "[undiarized-final count=%d published=%.6f]", liveSource.finalCount, ProcessInfo.processInfo.systemUptime))
        }
    }

    private func receiveSpeakerState(segments: [SpeakerSegment]) {
        speakerSegments = segments
        // 一度検出した枠は、手動で指定した統合先を画面から確認・解除できるよう保持する。
        snapshot.detectedSpeakerSlots = Set(snapshot.detectedSpeakerSlots)
            .union(segments.map(\.speaker).filter { (0..<SpeakerNames.slotCount).contains($0) }).sorted()
        refreshSpeakerMapping()
    }

    private func refreshSpeakerMapping() {
        snapshot.speakerOverrides = speakerMapping.overrides
        snapshot.speakerMapping = Dictionary(uniqueKeysWithValues: snapshot.detectedSpeakerSlots.compactMap { source in
            speakerMapping.destination(for: source).map { (source, $0) }
        })
    }

    private func replacing(_ result: MeetingResult) -> MeetingResult {
        MeetingResult(speakers: result.speakers, utterances: dictionary.apply(to: result.utterances))
    }

    private func refreshLive() {
        let live = LiveTranscript(tokens: liveSource.tokens, speakers: speakerMapping.apply(liveSource.speakers),
                                  finalCount: liveSource.finalCount, frozenCount: liveSource.frozenCount,
                                  diarizationEnabled: snapshot.names.diarizationEnabled)
        // 確定前の薄い行と暫定末尾にも当て、確定した瞬間に文字が変わるちらつきを防ぐ。
        // 更新ごとに全行を組み直すので、本文が前回と同じ行は前回の置換結果を使い回す
        let (voice, tentative) = replacementCache.apply(to: live.utterances, tentative: live.tentativeText, dictionary: dictionary)
        let merged = TranscriptEntries.merge(voice: voice, typed: typedEntries, timeline: pause.timeline,
                                             pendingVoiceRows: live.pendingSpeakerRows,
                                             unconfirmedVoiceRows: live.unconfirmedRows(accurateFinalCount: liveSource.accurateFinalCount))
        snapshot.utterances = merged.utterances
        snapshot.tentativeText = tentative?.text
        snapshot.tentativeReplacements = tentative?.replacements ?? []
        snapshot.pendingSpeakerRows = merged.pendingSpeakerRows
        snapshot.unconfirmedRows = merged.unconfirmedRows
        traceUtteranceConfirmation(finalized: false)
    }

    private func traceUtteranceConfirmation(finalized: Bool) {
        diagnostics.utteranceConfirmationLines(unconfirmedRows: snapshot.unconfirmedRows, hasTentative: snapshot.tentativeText != nil,
            utterances: snapshot.utterances, elapsed: consumedAudioTime,
            diarizationEnabled: snapshot.names.diarizationEnabled, finalized: finalized).forEach(log)
    }

    private func publishLive(_ live: SpeakerTranscript, elapsed: Double) {
        guard snapshot.state == .recording || snapshot.state == .paused else { return }
        liveSource = live
        refreshLive()
        snapshot.elapsed = elapsed
        diagnostics.liveTraceLines(snapshot.utterances, names: snapshot.names, elapsed: elapsed).forEach(log)
        emit()
        observeAutoSendPhrases()
    }
}

extension MeetingSession {
    /// 録音開始と同時に自動送信を始める。
    ///
    /// 開始シートを出した会議は**シートの値だけ**を使う。「送らない」を選んだ会議では、
    /// 設定に `autoStart` があっても始めない。シートを出さないreplayと検証だけが設定を使う。
    /// 設定だけで決まる非対話の開始なので、接続先を解決できなければ理由を出して開始しない。
    func startAutomaticSchedule(now: Date = Date()) {
        let pending = pendingAutomaticSchedule
        pendingAutomaticSchedule = nil
        guard let helper = automaticHelper else { return }
        let profile: ResolvedAIConfig
        let prompt: String, interval: Double, workAllowed: Bool, sendFinal: Bool
        if let pending {
            guard let slot = pending.slot, let options = pending.options,
                  let chosen = meetingAIProfiles.first(where: { $0.slot == slot }) else { return }
            profile = chosen; prompt = options.prompt; interval = options.interval
            workAllowed = options.workAllowed; sendFinal = options.sendFinal
        } else {
            guard let configured = meetingAIProfiles.first(where: \.autoStart) else { return }
            profile = configured; prompt = configured.scheduledPrompt
            interval = Double(configured.autoIntervalMinutes) * 60
            workAllowed = configured.allowWork; sendFinal = true
        }
        do {
            // replayの秒指定は分の指定より優先する。実行時間に収めるための上書きのため。
            let options = try AIScheduleOptions(prompt: prompt, interval: automaticIntervalOverride ?? interval,
                                                workAllowed: workAllowed, sendFinal: sendFinal)
            try startAISchedule(options: options, helper: helper, now: now, profile: profile)
        } catch {
            if case AIError.invalid(let reason) = error { aiScheduleWarning = reason }
            else { aiScheduleWarning = "自動送信を開始できません。宛先と依頼を確認してください" }
            log("自動送信を開始できません: \(error)")
        }
    }

    func startAISchedule(options: AIScheduleOptions, helper: URL, now: Date = Date(), profile: ResolvedAIConfig? = nil) throws {
        guard snapshot.state == .recording || snapshot.state == .paused, meetingAI != nil else {
            throw AIError.invalid("schedule recording state")
        }
        // 音声ファイルの書き起こし中は自動送信を始めない。周期の送信は時間の流れに依存し、AIへは仕上げで頼むため。
        guard !snapshot.transcribingFile else { throw AIError.invalid("音声ファイルの書き起こし中は自動送信を始められません") }
        if let profile { scheduleAI = profile }
        var options = options
        if let profile = aiScheduleConfiguration, let heading = profile.board {
            guard let url = snapshot.markdownURL, let aiStore else { throw AIError.invalid("議事録の書き先を確認できません") }
            let store = try aiStore.minutesStores.store(meetingID: aiMeetingID, markdownURL: url)
            if let issue = profile.boardStartIssue(minutesPath: store.state.participantMinutesPath) { throw AIError.invalid(issue) }
            try store.bindBoard(heading)
            // ボードの全文差し替えは設定だけで行う。シートの古い下書きで内蔵規則を上書きしない。
            options = try AIScheduleOptions(prompt: profile.scheduledPrompt(minutesPath: store.state.participantMinutesPath), interval: options.interval,
                                            workAllowed: options.workAllowed, sendFinal: options.sendFinal)
        }
        var next = aiSchedule ?? AIScheduleState(meetingID: aiMeetingID)
        try next.start(options: options, now: now, runID: UUID())
        if let record = aiRecord, let slot = aiScheduleConfiguration?.slot { aiStore?.setAutomaticSlot(slot, for: record) }
        aiSchedule = next
        rangeAutomaticSlot = aiScheduleConfiguration?.slot
        lastScheduleOptions = options; aiScheduleHelper = helper; aiScheduleWarning = nil
        if let slot = aiScheduleConfiguration?.slot {
            updateScheduleDraft(.init(prompt: options.prompt, minutes: Int(options.interval / 60),
                                      workAllowed: options.workAllowed, sendFinal: options.sendFinal), slot: slot)
        }
        aiScheduleTimer?.invalidate()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                self.evaluateAISchedule()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        aiScheduleTimer = timer
        evaluateAISchedule(now: now, immediately: true)
    }

    func stopAISchedule() {
        aiSchedule?.stop(); aiScheduleTimer?.invalidate(); aiScheduleTimer = nil
        if let slot = aiScheduleConfiguration?.slot { yieldAutomatic(slot: slot) }
        emit()
    }

    private var scheduleAvailability: AIScheduleAvailability {
        let controller = aiRecord?.controller
        let slot = aiScheduleConfiguration?.slot ?? 1
        if let controller, controller.connection(slot: slot) != nil {
            let status = controller.connectionStatus(slot: slot)
            if status == .disconnected || status == .blocked || status == .unknown { return .disconnected }
        }
        // 手動シートを開いている間に止めるのは、そのシートが持つ枠と同じときだけ。
        // 選択中の宛先で判定すると、Aへの返答シートを開いている間にBの自動送信が止まる。
        if aiTasks[slot] != nil || manualAISheetSlot == slot { return .busy }
        if let controller {
            let generation = controller.generation(slot: slot)
            let current = controller.conversation.questions.filter {
                ($0.request.envelope.participant.profileSlot ?? controller.defaultSlot) == slot
                    && $0.request.envelope.participant.sessionGeneration == generation
            }
            if current.contains(where: { $0.isAwaitingResult }) { return .awaitingResult }
            // 同じボードを持つ宛先は複数ありうる。担当を替えた直後に、旧担当の返事待ちの依頼と同じ節を並行して書き換えさせない。
            // 後片付けで旧担当のペインを閉じたら返事は来ない。閉じた後も待つと、最後の1回が終わらない。
            // 接続状態の .disconnected は見ない。一時的な見失いから同じ世代のまま戻るため、並行送信を許してしまう。
            if let heading = aiScheduleConfiguration?.board, controller.conversation.questions.contains(where: {
                let participant = $0.request.envelope.participant
                let owner = participant.profileSlot ?? controller.defaultSlot
                return $0.request.trigger == .scheduled && participant.boardHeading == heading
                    && participant.sessionGeneration == controller.generation(slot: owner)
                    && !controller.isPaneClosed(slot: owner) && $0.isAwaitingResult
            }) { return .awaitingResult }
            if !controller.canSend(slot: slot) { return controller.connectionStatus(slot: slot) == .working ? .busy : .disconnected }
            // 未回答の確認はenvelopeへ添え、声で答えたかをAIが判断する機会を残す。
        }
        return .ready
    }

    private var scheduleHasChanges: Bool {
        guard aiSchedule?.phase == .running else { return false }
#if DEBUG
        scheduleLinesBuildCount += 1
#endif
        let lines = TranscriptRenderer.lines(snapshot.includedUtterances, names: snapshot.names, timeline: snapshot.timeline)
        return aiRecord?.controller.hasChanges(lines: lines, slot: aiScheduleConfiguration?.slot) ?? !lines.isEmpty
    }

    @discardableResult
    func fireAIScheduleNow(now: Date = Date()) -> AIScheduleState.Effect {
        guard snapshot.canFireAutomatic else { return .skipped(.unavailable) }
        return evaluateAISchedule(now: now, immediately: true)
    }

    private func observeAutoSendPhrases(now: Date = Date()) {
        // 音声ファイルの中の合図は、いまの利用者の指示ではない。
        guard !snapshot.transcribingFile else { return }
        // 通常行はfinalCountの範囲。手入力と暫定末尾はCoreへ渡さない。
        for row in snapshot.utterances where row.kind == .voice {
            guard let event = autoSendPhraseState.observe(row, now: now.timeIntervalSince1970,
                automaticActive: meetingManualAI != nil && snapshot.canSubmitAI,
                canFireNow: manualDraftSendState.canSend) else { continue }
            log(diagnostics.autoSendPhraseLine(event))
            let phrase = voiceCueDisplayPhrases.first { AutoSendPhrase.normalize($0) == event.phrase } ?? event.phrase
            switch event.decision {
            case .fire, .unavailable: sendManualDraft(voiceCuePhrase: phrase)
            case .cooldown, .watermark: break
            }
        }
    }

    /// ▶ ボタン・声の合図・グローバルキーの区別。音は共通で、通知の有無と括弧の表記が変わる
    enum ManualDraftTrigger: Equatable {
        case button
        case voiceCue(phrase: String)
        case hotkey(GlobalHotkey)
    }

    /// 水位・10秒の無視には触れず、声の合図とクリックを同じ本番入口へ通す。
    @discardableResult
    func sendManualDraft(voiceCuePhrase: String? = nil) -> Bool {
        sendManualDraft(trigger: voiceCuePhrase.map { .voiceCue(phrase: $0) } ?? .button)
    }

    @discardableResult
    func sendManualDraft(trigger: ManualDraftTrigger) -> Bool {
        // キーは窓が見えないまま押すので、録音外や「指定しない」でも黙らず断る。
        if case .hotkey = trigger {
            // 音声ファイルの仕上げ中も、録音中と同じく手動宛先へ送れる。
            let recording = snapshot.state == .recording || snapshot.state == .paused || snapshot.reviewingFile
            if !recording || meetingManualAI == nil {
                reportManualDraft(.failed(destination: nil,
                    reason: recording ? manualDraftSendState.toolTip : "録音中・一時停止中だけ送れます"), trigger: trigger)
                return false
            }
        }
        guard let profile = meetingManualAI else { return false }
        let destination = profile.name
        guard case let .ready(appendix) = manualDraftSendState, let helper = automaticHelper else {
            reportManualDraft(.failed(destination: destination, reason: manualDraftSendState.toolTip), trigger: trigger)
            return false
        }
        submitAI(question: manualDraft(for: profile), full: false, parent: nil, helper: helper,
                 profile: profile, onSent: { [weak self] sent, reason in
                     guard let self, !sent else { return }
                     self.reportManualDraft(.failed(destination: destination, reason: reason ?? "送信が中断されました"),
                                            trigger: trigger)
                 })
        // 非同期の確定待ち・起動へ進む前に受付を知らせる。入口で失敗なら低い音だけ。
        let accepted = aiTasks[profile.slot] != nil
        let label = switch trigger {
        case .button: ""
        case let .voiceCue(phrase): phrase
        case let .hotkey(hotkey): hotkey.display
        }
        reportManualDraft(accepted
            ? .accepted(destination: destination, phrase: label, appendix: appendix)
            : .failed(destination: destination, reason: aiWarning ?? "送信を始められません"), trigger: trigger)
        return accepted
    }
    private func reportManualDraft(_ feedback: VoiceCueFeedback, trigger: ManualDraftTrigger) {
        playAutoSendSound(feedback.accepted)
        switch trigger {
        case .button: break
        case .voiceCue: notifyVoiceCue(feedback)
        case .hotkey: notifyHotkey(feedback)
        }
    }
    var manualDraftSendState: ManualDraftSendState {
        guard !meetingAIProfiles.isEmpty else { return .unavailable("AI設定がありません") }
        guard !snapshot.transcribingFile else { return .unavailable("音声ファイルの書き起こし中は送れません") }
        guard let profile = meetingManualAI else { return .unavailable("手動宛先を指定してください") }
        guard snapshot.state == .recording || snapshot.state == .paused || snapshot.reviewingFile else {
            return .unavailable("録音中・一時停止中だけ送れます")
        }
        guard snapshot.markdownURL != nil else { return .unavailable("会議の保存先がありません") }
        guard aiStore != nil, automaticHelper != nil else { return .unavailable("送信の設定がありません") }
        guard aiTasks[profile.slot] == nil else { return .unavailable("送信の準備中です") }
        let controller = aiRecord?.controller
        guard (controller?.canSend(slot: profile.slot) ?? true) || controller?.canAppend(slot: profile.slot) == true else {
            return .unavailable("接続先と設定を確認してください")
        }
        return .ready(appendix: controller?.awaitingRequest(slot: profile.slot) != nil)
    }

    @discardableResult
    func evaluateAISchedule(now: Date = Date(), immediately: Bool = false) -> AIScheduleState.Effect {
        guard let phase = aiSchedule?.phase, phase != .stopped else {
            aiScheduleTimer?.invalidate(); aiScheduleTimer = nil; return .none
        }
        observeAIScheduleResults()
        guard immediately || aiSchedule?.phase == .awaitingFinal ||
              (aiSchedule?.phase == .running && aiSchedule?.nextFire.map({ now >= $0 }) == true) else { return .none }
        // 無音の間に保留している画面は公開せずに判定する。保留だけでは送らない。
        // 声や手入力の変更で送ると決まったら、`submitAI` が値を取る前に公開して一緒に渡す。
        let lines = TranscriptRenderer.lines(snapshot.includedUtterances, names: snapshot.names, timeline: snapshot.timeline)
        let changed = aiRecord?.controller.hasChanges(lines: lines, slot: aiScheduleConfiguration?.slot) ?? !lines.isEmpty
        let availability = scheduleAvailability
        let effect: AIScheduleState.Effect?
        if immediately {
            effect = aiSchedule?.fireNow(now: now, availability: availability, hasChanges: changed)
        } else if phase == .awaitingFinal {
            effect = aiSchedule?.finalDecision(availability: availability, hasChanges: changed)
        } else {
            effect = aiSchedule?.tick(now: now, availability: availability, hasChanges: changed)
        }
        if CommandLine.arguments.contains("--replay"), ProcessInfo.processInfo.environment["KIKIGAKI_DEBUG_AI_AUTO"] != nil,
           let effect, effect != .none {
            let count = aiRecord?.controller.conversation.questions.count ?? 0
            FileHandle.standardError.write(Data("[schedule] \(effect) availability=\(availability) changed=\(changed) requests=\(count) at=\(now.timeIntervalSince1970) next=\(aiSchedule?.nextFire?.timeIntervalSince1970 ?? 0) immediate=\(immediately)\n".utf8))
        }
        switch effect {
        case .send:
            if let options = aiSchedule?.options, let helper = aiScheduleHelper {
                submitAI(question: options.prompt, full: false, parent: nil, helper: helper,
                         trigger: .scheduled, workAllowed: options.workAllowed)
            }
        case .skipped(.disconnected): aiScheduleWarning = "接続できないため最後の1回を中止しました"
        default: break
        }
        emit()
        return effect ?? .none
    }

#if DEBUG
    /// ストリームを開かずに、この会議の画面の記録を据える。フレームは `observeForTesting` で渡す。
    /// 前の記録があれば、録音の開始と同じく無効にして公開を待つ画面を捨てる。
    /// display: nilなら撮らずに始めた会議。`selectScreen` で途中から選ぶ検証に使う
    /// start: 選んだ後の開始。nilを返せば撮影を始められた、文字列なら取得不能の理由。ScreenCaptureKitには触れない
    func installScreenRecorderForTesting(display: ScreenDisplay?, markdownURL: URL,
                                         start: @escaping (ScreenDisplay) -> String? = { _ in nil }) -> ScreenRecorder {
        screenRecorder?.invalidate()
        discardHeldScreens()
        screenTarget = ScreenTarget()
        let recorder = makeScreenRecorder(markdownURL: markdownURL)
        recorder.startForTesting = start
        // ストリームの停止を眠りか確かめる待ちは、検証では取らない。待ちそのものを確かめる検証は差し替える。
        recorder.setStopGraceForTesting(.milliseconds(0))
        screenRecorder = recorder
        if let display {
            // ストリームを開かずに撮影中にする。ヘッダーの表示も撮っている状態にそろえる。
            _ = screenTarget.select(display)
            _ = recorder.retarget(display, generation: screenTarget.generation, capture: snapshot.state == .recording)
            recorder.openForTesting()
            _ = screenTarget.started(generation: screenTarget.generation)
        }
        emit()
        return recorder
    }
    /// 選び直した後の開始を待つ。開始は操作した順に1本で流れる。
    func waitScreenOperationsForTesting() async { await screenOperation?.value }
    var screenEntriesForTesting: [Utterance] { typedEntries.filter { $0.kind == .screen } }
    var heldScreenCountForTesting: Int { screenHold.count }
    /// 声以外の行。公開の順と挿入の位置を確かめる。
    var entriesForTesting: [Utterance] { typedEntries }

    /// 音声を受け付ける。画面の観測位置はここまで進む。`measured` なら消費のループと同じ更新で音量も足す。
    /// 消費の遅れを作るときは false にし、後から `measureAudioForTesting` で追いつかせる。
    func acceptAudioForTesting(_ chunk: [Float], measured: Bool = true) {
        let (_, continuation) = AsyncStream<[Float]>.makeStream()
        pause.accept(chunk, into: continuation)
        continuation.finish()
        if measured { measureAudioForTesting(chunk) }
    }
    func measureAudioForTesting(_ chunk: [Float]) {
        if audioLevelMeter == nil { audioLevelMeter = AudioLevelMeter() }
        audioLevelMeter?.append(chunk)
        if advanceHeldScreens(), snapshot.state == .recording || snapshot.state == .paused { refreshLive(); emit() }
    }

    func setAudioTranscriptForTesting(_ utterances: [Utterance], meter: AudioLevelMeter, url: URL) {
        snapshot.state = .recording; snapshot.markdownURL = url
        snapshot.utterances = utterances; audioLevelMeter = meter
        cachedAudioLevels = [:]
        finalTokens = utterances.filter { $0.kind == .voice }.enumerated().map {
            TimedToken(text: $0.element.text, phraseId: $0.offset, start: $0.element.start, end: $0.element.end)
        }
        typedEntries = utterances.filter(\.isEntry)
        entryOrders = Array(repeating: 0, count: typedEntries.count)
        consumedAudioTime = meter.track().duration; snapshot.elapsed = consumedAudioTime
        emit()
    }
    /// - start: 発言の位置。画面の行をそれより前の位置に遅れて届かせる検証で後ろへずらす
    /// - elapsed: 処理済みの音声位置。録音の固定に渡した音声の長さと合わせ、確定待ちを起こさない
    func setScheduleTranscriptForTesting(_ text: String, speaker: Int? = nil, start: Double = 0, elapsed: Double = 1) {
        finalTokens = [.init(text: text, phraseId: 0, start: start, end: start)]
        snapshot.utterances = [.init(speaker: speaker, start: start, end: start, text: text)]
        consumedAudioTime = elapsed; snapshot.elapsed = elapsed
        emit()
    }
#endif

    private func observeAIScheduleResults() {
        guard let run = aiSchedule?.runID, let controller = aiRecord?.controller else { return }
        for question in controller.conversation.questions where question.request.trigger == .scheduled {
            let outcome: AIScheduleState.Outcome?
            if let result = question.result {
                switch result.kind {
                case .answered: outcome = .answered
                case .needsInput: outcome = .needsInput
                case .failed: outcome = .failed
                case .accept: outcome = nil
                }
            } else if question.state == .failed { outcome = .failed }
            else if question.state == .deliveryUnknown && !controller.isSending { outcome = .deliveryUnknown }
            else { outcome = nil }
            if let outcome, aiSchedule?.observe(requestID: question.request.id, meetingID: aiMeetingID, runID: run, outcome: outcome) == .stoppedAfterFailures {
                aiScheduleWarning = "自動送信が3回続けて失敗したため停止しました"
                aiScheduleTimer?.invalidate(); aiScheduleTimer = nil
            }
        }
    }
}
