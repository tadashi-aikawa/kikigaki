import Foundation
import KikigakiCore

/// 画面に渡す状態。保存先の予約と保存成功は別の情報として扱う。
struct SessionSnapshot {
    var aiSchedule = AIScheduleViewState()
    var ai: AIViewState?
    var aiRecoveryWarning: String?
    var manualDestination: AIDestinationPicker.Item?
    var manualDraftSendState: ManualDraftSendState = .unavailable("AI設定がありません")
    var automaticDestination: AIDestinationPicker.Item?
    var state: RecordingState = .idle
    var utterances: [Utterance] = []
    var microphoneSwitches: [MicrophoneSwitch] = []
    var audioLevels: [AudioLevelAssessment?] = []
    var audioExclusion = AudioExclusion()
    var excludedRows: Set<Int> = []
    var includedUtterances: [Utterance] { utterances.enumerated().filter { !excludedRows.contains($0.offset) }.map(\.element) }
    var canChangeAudioExclusion: Bool { state != .preparing && state != .finishing }
    var tentativeText: String?
    /// 暫定末尾で置換辞書が置き換えた範囲。確定行と同じ点線と元の文字を出す
    var tentativeReplacements: [Utterance.Replacement] = []
    var tentativeExcluded = false
    var pendingSpeakerRows: Set<Int> = []
    /// 録音中に薄く表示する未確定の声の行。停止結果では空にする。
    var unconfirmedRows: Set<Int> = []
    var timeline = MeetingTimeline(startedAt: Date())
    var names = SpeakerNames()
    /// 最後に受け入れた一組だけを保持する。再描画で同じIDを再演せず、保存・回収には使わない。
    var speakerReveals: [SpeakerReveal] = []
    var speakers: [KikigakiConfig.Speaker] = []
    var participantsKey = ResolvedConfig.defaultParticipantsKey
    /// 一時停止中を除いた会議の経過秒。
    var elapsed: Double = 0
    var markdownURL: URL?
    var message: String?
    var saved = false
    /// 停止後の会議の保存に、本文か音量の記録で失敗しているか。「…」の「保存を再試行」を出す。
    /// AIの会議と通常の会議で同じ条件にする。仕様は docs/transcript-window.md の「フッターの「…」メニュー」
    var canRetrySave = false
    /// 録音中の途中保存の失敗。成功した途中保存はヘッダーに出さない。次の成功と停止で消す
    var interimSaveWarning: String?
    /// 画面の記録の取得不能と、保存の3回連続の失敗。次に1枚保存できたら保存の失敗だけ消す。仕様は docs/screen-capture.md
    var screenCaptureWarning: String?
    /// ヘッダーの画面のメニューの「いま撮る」を押せるか。選んだ対象を撮っている録音中だけ
    var canCaptureScreenNow = false
    /// ヘッダーの画面の操作。録音中と一時停止中で、画面を撮れる会議だけ持つ。仕様は docs/screen-capture.md の「録音中の切り替え」
    var screenControl: ScreenControlState?
    /// 撮っているディスプレイの上のバッジと知らせ。仕様は docs/screen-capture.md の「撮っている画面の印」
    var screenIndicator: ScreenIndicator<ScreenDisplay> = .hidden
    /// ヘッダーの1行と赤で出すか。保存成功の通知は出さず、途中保存と画面の記録の失敗はほかの通知より先に置く
    var headerMessage: (text: String, isError: Bool) {
        var message = self.message ?? ""
        if saved, message.hasPrefix("保存:") {
            message = message.components(separatedBy: " / ").dropFirst().joined(separator: " / ")
        }
        let text = [interimSaveWarning, screenCaptureWarning, message.isEmpty ? nil : message].compactMap { $0 }.joined(separator: " / ")
        return (text, interimSaveWarning != nil || screenCaptureWarning != nil || (state == .idle && !saved && !message.isEmpty))
    }
    var handoffMessage: String?
    var handoffFailed = false
    var detectedSpeakerSlots: [Int] = []
    var speakerMapping: [Int: Int] = [:]
    var speakerOverrides: [Int: Int] = [:]
    var nextDiarizationEnabled = true
    /// 本文のある会議を優先する。停止後に次回設定を変えてもヘッダーを塗り替えない。
    var displayedDiarizationEnabled: Bool {
        markdownURL != nil || state != .idle ? names.diarizationEnabled : nextDiarizationEnabled
    }
    var canChangeDiarization: Bool { state == .idle }

    /// 音声ファイルの書き起こしの音源。書き起こし中と、その結果を表示している間だけ持つ。仕様は docs/audio-file.md
    var audioFile: AudioFile?
    /// 書き起こし中は、録音の操作のうち時間の流れに依存するものを止める
    var transcribingFile: Bool { audioFile != nil && state != .idle }
    /// 書き起こしを保存した後の仕上げ。「完了」までは話者を決めてAIへ頼める
    var reviewingFile = false
    /// 発言の行を流す元の音声。停止して保存した後だけ持つ。録音中は持たない。仕様は docs/utterance-playback.md
    var playbackAudioURL: URL?

    var canSubmitTyped: Bool { (state == .recording || state == .paused) && !transcribingFile }
    var canPauseOrResume: Bool { state.canPauseOrResume && !transcribingFile }
    var voiceQuestionPlaceholder: String {
        let last = utterances.lastIndex(where: { $0.kind == .voice })
        if tentativeExcluded || (tentativeText == nil && last.map { excludedRows.contains($0) } == true) {
            return "末尾の声は小音量のため除外されます。問いを入力してください"
        }
        return tentativeText ?? last.flatMap { excludedRows.contains($0) ? nil : utterances[$0].text } ?? "空欄なら声の末尾を送ります"
    }
    /// 音声消費が遅れていても、投稿・公開済みの位置までを表示範囲に含める。
    var contextEnd: Double { max(elapsed, utterances.filter(\.isEntry).map(\.start).max() ?? 0) }
    var contextEndClock: String {
        if let latest = utterances.filter(\.isEntry).compactMap(\.postedAt).max(),
           latest > timeline.date(at: contextEnd) {
            return MeetingTimeline(startedAt: latest).clock(at: 0, seconds: true)
        }
        return timeline.clock(at: contextEnd, seconds: true)
    }

    var canShare: Bool {
        markdownURL != nil && (state == .recording || state == .paused || state == .idle)
    }
    var canCopy: Bool { canShare && !includedUtterances.isEmpty }

    /// AIへ新しく依頼を出せるのは録音中と一時停止中だけ。停止後はherdrのペインを閉じるので、
    /// 会議が終わった後の相談は送らない(自動の「最後の1回」はこの入口を通らない)。
    /// 例外として、音声ファイルの仕上げ中は保存後でも送れる。「完了」でペインを閉じる。
    var canSubmitAI: Bool {
        markdownURL != nil && ((state == .recording || state == .paused) && !transcribingFile || reviewingFile)
    }

    /// 自動のボタンのメニューから即時送信する入口。
    var canFireAutomatic: Bool {
        aiSchedule.active && aiSchedule.nextFire != nil && aiSchedule.canFireNow
            && ai?.isPreparing != true
            && ai?.conversation?.questions.contains { $0.isAwaitingResult } != true
    }
}
