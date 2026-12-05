import AppKit
import Foundation
import KikigakiCore

#if DEBUG
// 話者補正の試験の比較。UIもモデルも起動せず、書き出した入力だけを読む
if let index = CommandLine.arguments.firstIndex(of: "--align-compare") {
    exit(SpeakerTrialCompare.run(arguments: Array(CommandLine.arguments[(index + 1)...])))
}
#endif

let replayDebug: ReplayDebugOptions
do { replayDebug = try ReplayDebugOptions.load() }
catch {
    FileHandle.standardError.write(Data("Kikigaki: invalid replay debug flags\n".utf8))
    exit(1)
}

// --smoke: UIを起動せず設定の読み込みだけ確認して終了する(CI・動作確認用)
if CommandLine.arguments.contains("--smoke") {
    do {
        let config = try AppDelegate.loadConfig()
        // 通常起動と同じ読み方。置き場のリンク切れも失敗にする
        _ = try ProjectDictionary.load(from: AppDelegate.dictionaryPath())
        if let name = replayDebug.automaticProfile {
            guard let profile = config.aiProfiles.first(where: { $0.name == name }) else { throw AIError.invalid("unknown automatic profile") }
            if let issue = profile.boardStartIssue(minutesPath: replayDebug.minutesPath) { throw AIError.invalid(issue) }
        }
        print("Kikigaki (smoke): outputDir=\(config.outputDir.path) saveRecording=\(config.saveRecording)")
        if CommandLine.arguments.contains("--replay") {
            print("Kikigaki (replay debug): questions=\(replayDebug.questions.count) hold=\(replayDebug.hold) rename=\(replayDebug.rename != nil) typed=\(replayDebug.typedEntries.count) verifyTyped=\(replayDebug.verifyTyped) automatic=\(replayDebug.automatic != nil) systemAudio=\(replayDebug.systemAudioPath != nil)")
        }
    } catch {
        FileHandle.standardError.write(Data("Kikigaki: failed to load config: \(error)\n".utf8))
        exit(1)
    }
    exit(0)
}

// Swift 5 言語モードではトップレベルコードが MainActor 扱いにならないため明示する
MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    #if DEBUG
    if let output = ProcessInfo.processInfo.environment["KIKIGAKI_PROMPT_HINT_HOVER_OUTPUT"] {
        let delegate = PromptHintHoverCheck(output: output)
        app.delegate = delegate; app.run(); return
    }
    if let output = ProcessInfo.processInfo.environment["KIKIGAKI_BOARD_APPKIT_PERF"] {
        app.setActivationPolicy(.regular)
        let delegate = BoardAppKitPerformance(output: output)
        app.delegate = delegate; app.run(); return
    }
    if let index = CommandLine.arguments.firstIndex(of: "--utterance-confirmation"), index + 1 < CommandLine.arguments.count {
        let delegate = UtteranceConfirmationHarness(output: CommandLine.arguments[index + 1])
        app.delegate = delegate; app.run(); return
    }
    if CommandLine.arguments.contains("--show-window"),
       ProcessInfo.processInfo.environment["KIKIGAKI_DEBUG_AI_PROGRESS_VERIFY"] == "1" {
        let delegate = AIProgressWindowVerification()
        app.delegate = delegate; app.run(); return
    }
    if CommandLine.arguments.contains("--show-window"),
       let output = ProcessInfo.processInfo.environment["KIKIGAKI_DEBUG_AI_PROGRESS_CAPTURE"] {
        let delegate = AIProgressCaptureHarness(output: output)
        app.delegate = delegate; app.run(); return
    }
    if let index = CommandLine.arguments.firstIndex(of: "--minutes-history-ui"), index + 1 < CommandLine.arguments.count {
        let delegate = MinutesHistoryHarness(output: CommandLine.arguments[index + 1])
        app.delegate = delegate; app.run(); return
    }
    if let index = CommandLine.arguments.firstIndex(of: "--preview-minutes"), index + 1 < CommandLine.arguments.count {
        let delegate = MinutesPreviewHarness(path: CommandLine.arguments[index + 1])
        app.delegate = delegate; app.run(); return
    }
    #endif
    let delegate = AppDelegate(replayDebug: replayDebug)
    app.delegate = delegate
    app.run()
}
