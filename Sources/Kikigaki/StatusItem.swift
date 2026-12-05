import AppKit
import KikigakiCore

/// メニューバー常駐アイコン。録音の開始・停止・一時停止・再開と、更新の確認・ウィンドウ・保存先・設定・終了の入口
@MainActor
final class StatusItem {
    private let item: NSStatusItem
    private let statusMenuItem: NSMenuItem
    private let startStopItem: NSMenuItem
    private let pauseResumeItem: NSMenuItem
    let transcribeFileItem = NSMenuItem(title: "音声ファイルから書き起こす…", action: nil, keyEquivalent: "")
    var onTranscribeFile: (() -> Void)?
    let minutesItem = NSMenuItem(title: "議事録を表示", action: nil, keyEquivalent: "")
    var onToggleMinutes: (() -> Void)?

    // バンドル済みのアイコンを共有する。毎秒の経過更新でディスクから読み直さない。
    private static let owlIcon: NSImage? = {
        guard let url = Bundle.main.url(forResource: "kikigaki", withExtension: "icns"),
              let image = NSImage(contentsOf: url) else { return nil }
        image.size = NSSize(width: 18, height: 18)
        image.isTemplate = false
        image.accessibilityDescription = "KIKIGAKI 待機中"
        return image
    }()

    var onStartStop: (() -> Void)?
    var onPauseResume: (() -> Void)?
    var onShowWindow: (() -> Void)?
    var onOpenOutputDir: (() -> Void)?
    var onReloadConfig: (() -> Void)?
    var onCheckForUpdates: (() -> Void)?
    var onOpenConfigFile: (() -> Void)?
    var onOpenDictionaryFile: (() -> Void)?

    init() {
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleProportionallyDown
        }

        statusMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        startStopItem = NSMenuItem(title: "", action: #selector(startStop), keyEquivalent: "")
        pauseResumeItem = NSMenuItem(title: "", action: #selector(pauseResume), keyEquivalent: "")
        startStopItem.target = self
        pauseResumeItem.target = self

        let menu = NSMenu()
        // 有効・無効は自分で決める。自動判定だと target のある項目が常に押せてしまう。
        menu.autoenablesItems = false
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        let versionItem = NSMenuItem(title: "KIKIGAKI \(version ?? "0.0.0-development")", action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        menu.addItem(versionItem)
        let updateItem = NSMenuItem(title: "アップデートを確認…", action: #selector(checkForUpdates), keyEquivalent: "")
        updateItem.target = self
        menu.addItem(updateItem)
        menu.addItem(.separator())
        menu.addItem(statusMenuItem)
        menu.addItem(.separator())
        // ウィンドウを開くのが最も多い操作。版数・状態の直下に置き、録音操作より先に手が届くようにする。
        let showItem = NSMenuItem(title: "開く", action: #selector(showWindow), keyEquivalent: "")
        showItem.target = self
        menu.addItem(showItem)
        menu.addItem(.separator())
        menu.addItem(startStopItem)
        transcribeFileItem.target = self; transcribeFileItem.action = #selector(transcribeFile)
        menu.addItem(transcribeFileItem)
        menu.addItem(pauseResumeItem)
        menu.addItem(.separator())
        minutesItem.target = self; minutesItem.action = #selector(toggleMinutes)
        menu.addItem(minutesItem)
        let openItem = NSMenuItem(title: "保存先を開く", action: #selector(openOutputDir), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)
        let configItem = NSMenuItem(title: "設定ファイルを開く", action: #selector(openConfigFile), keyEquivalent: "")
        configItem.target = self
        menu.addItem(configItem)
        let dictionaryItem = NSMenuItem(title: "辞書ファイルを開く", action: #selector(openDictionaryFile), keyEquivalent: "")
        dictionaryItem.target = self
        menu.addItem(dictionaryItem)
        let reloadItem = NSMenuItem(title: "設定を再読込", action: #selector(reloadConfig), keyEquivalent: "")
        reloadItem.target = self
        menu.addItem(reloadItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit KIKIGAKI", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu

        update(state: .idle, elapsed: 0)
    }

    func update(state: RecordingState, elapsed: Double, transcribingFile: Bool = false, reviewingFile: Bool = false) {
        let label = state.statusLabel(transcribingFile: transcribingFile, reviewingFile: reviewingFile)
        statusMenuItem.title = state.canStop ? "\(label)  \(TranscriptRenderer.elapsed(elapsed))" : label
        startStopItem.title = state.startStopTitle(transcribingFile: transcribingFile, reviewingFile: reviewingFile)
        startStopItem.isEnabled = state.canStart || state.canStop
        transcribeFileItem.isEnabled = state.canStart
        pauseResumeItem.title = state.pauseResumeTitle
        pauseResumeItem.isEnabled = state.canPauseOrResume && !transcribingFile
        item.button?.image = Self.icon(for: state)
        item.button?.toolTip = "KIKIGAKI \(label)"
    }

    @objc private func startStop() { onStartStop?() }
    @objc private func transcribeFile() { onTranscribeFile?() }
    @objc private func pauseResume() { onPauseResume?() }
    @objc private func showWindow() { onShowWindow?() }
    @objc func toggleMinutes() { onToggleMinutes?() }
    func setMinutesVisible(_ visible: Bool) {
        minutesItem.title = visible ? "議事録を隠す" : "議事録を表示"
        minutesItem.state = visible ? .on : .off
    }
    @objc private func openOutputDir() { onOpenOutputDir?() }
    @objc private func reloadConfig() { onReloadConfig?() }
    @objc private func checkForUpdates() { onCheckForUpdates?() }
    @objc private func openConfigFile() { onOpenConfigFile?() }
    @objc private func openDictionaryFile() { onOpenDictionaryFile?() }

    private static func icon(for state: RecordingState) -> NSImage? {
        // 待機中は採用ロゴ。動作中は録音・一時停止などの状態を優先する。
        // swift run など .app 外での実行には従来のシンボルを残す。
        if state == .idle, let owlIcon { return owlIcon }
        let name: String
        switch state {
        case .idle: name = "waveform"
        case .preparing, .finishing: name = "waveform.circle"
        case .recording: name = "record.circle.fill"
        case .paused: name = "pause.circle.fill"
        }
        let image = NSImage(systemSymbolName: name, accessibilityDescription: "KIKIGAKI \(state.statusLabel)")
        image?.isTemplate = true
        return image
    }
}
