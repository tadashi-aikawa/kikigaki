import AppKit
import KikigakiCore

/// メニューバー常駐アイコン。録音の開始・停止・一時停止・再開と、更新の確認・ドキュメント・ウィンドウ・保存先・設定・終了の入口
@MainActor
final class StatusItem {
    private let item: NSStatusItem
    let menu = NSMenu()
    private let statusMenuItem: NSMenuItem
    private let startStopItem: NSMenuItem
    private let pauseResumeItem: NSMenuItem
    let transcribeFileItem = NSMenuItem(title: "音声ファイルから書き起こす…", action: nil, keyEquivalent: "")
    var onTranscribeFile: (() -> Void)?
    let minutesItem = NSMenuItem(title: "議事録を表示", action: nil, keyEquivalent: "")
    var onToggleMinutes: (() -> Void)?

    // バンドル済みのアイコンを共有する。毎秒の経過更新でディスクから読み直さない。
    private static let owlIcon: NSImage? = {
        guard let url = Bundle.main.url(forResource: "kikigaki", withExtension: "icns") else { return nil }
        return NSImage(contentsOf: url)
    }()
    // 状態ごとに一度だけ組む。毎秒の経過更新で同じ画像を作り直さない。
    private static var stateIcons: [RecordingState: NSImage] = [:]

    var onStartStop: (() -> Void)?
    var onPauseResume: (() -> Void)?
    var onShowWindow: (() -> Void)?
    var onOpenOutputDir: (() -> Void)?
    var onReloadConfig: (() -> Void)?
    var onCheckForUpdates: (() -> Void)?
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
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

        // 有効・無効は自分で決める。自動判定だと target のある項目が常に押せてしまう。
        menu.autoenablesItems = false
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        let versionItem = NSMenuItem(title: "KIKIGAKI \(version ?? "0.0.0-development")", action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        menu.addItem(versionItem)
        let updateItem = NSMenuItem(title: "アップデートを確認…", action: #selector(checkForUpdates), keyEquivalent: "")
        updateItem.target = self
        menu.addItem(updateItem)
        // ほかの常駐アプリでも同じ場所を探せるよう、アプリ固有の操作より前に並べる。
        let documentationItem = NSMenuItem(title: "ドキュメントを開く", action: #selector(openDocumentation), keyEquivalent: "")
        documentationItem.target = self
        menu.addItem(documentationItem)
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
        if let button = item.button { Self.describe(button, label: label) }
    }

    /// 画像の説明は録音の状態だけを持つ。書き起こし中・仕上げ中もツールチップと同じ状態を読み上げる
    static func describe(_ button: NSButton, label: String) {
        button.toolTip = "KIKIGAKI \(label)"
        button.setAccessibilityLabel("KIKIGAKI \(label)")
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
    @objc private func openDocumentation() {
        openURL(URL(string: "https://tadashi-aikawa.github.io/kikigaki/docs/getting-started/")!)
    }
    @objc private func openConfigFile() { onOpenConfigFile?() }
    @objc private func openDictionaryFile() { onOpenDictionaryFile?() }

    private static func icon(for state: RecordingState) -> NSImage? {
        // どの状態でも採用ロゴを出し、動作中は右下のバッジで状態を示す。仕様は docs/logo.md
        // 記号だけに替えると、録音中にKIKIGAKIのアイコンが消えたように見える。
        // swift run など .app 外での実行には従来のシンボルを残す。
        if let owlIcon {
            if let cached = stateIcons[state] { return cached }
            let image = owlStatusIcon(owl: owlIcon, state: state)
            stateIcons[state] = image
            return image
        }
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

    /// メニューバーの1枠に収まるキャンバス。フクロウは中央の18ptで、待機中の見た目と位置を変えない
    /// `NSStatusBar.system.thickness` は22ptで、squareLengthのボタンの画像の枠も22pt四方。ノッチ付きの画面で実測した。
    /// 枠が22ptを割ると、scaleProportionallyDown でフクロウごと縮む
    static let canvasSize = NSSize(width: 22, height: 22)
    static let owlRect = NSRect(x: 2, y: 2, width: 18, height: 18)
    /// 右下のバッジ。フクロウの角に重ね、キャンバスの端まで寄せる
    static let badgeRect = NSRect(x: 13, y: 0, width: 9, height: 9)
    /// バッジの周りをフクロウから抜く幅。メニューバーの背景の色は壁紙で変わるので、色で縁取らず透明に抜く
    static let badgeGap: CGFloat = 1.5

    /// フクロウに状態のバッジを重ねた画像。録音中は赤い点、一時停止中は‖を抜いた丸、準備中・保存中は輪
    /// 描画時に呼ばれるハンドラで描き、メニューバーのライト・ダークに合わせて色を解決する
    static func owlStatusIcon(owl: NSImage, state: RecordingState) -> NSImage {
        let image = NSImage(size: canvasSize, flipped: false) { _ in
            owl.draw(in: owlRect, from: .zero, operation: .sourceOver, fraction: 1)
            guard state != .idle, let context = NSGraphicsContext.current else { return true }
            context.saveGraphicsState()
            context.compositingOperation = .destinationOut
            NSColor.black.setFill()
            NSBezierPath(ovalIn: badgeRect.insetBy(dx: -badgeGap, dy: -badgeGap)).fill()
            context.restoreGraphicsState()
            switch state {
            case .recording:
                NSColor.systemRed.setFill()
                NSBezierPath(ovalIn: badgeRect).fill()
            case .paused:
                NSColor.labelColor.setFill()
                NSBezierPath(ovalIn: badgeRect).fill()
                // 2本の棒を透明に抜くため .destinationOut を指定する。
                // 抜く量は塗りの不透明度で決まる。文字色は半透明なので、不透明な色に替えてから抜く
                NSColor.black.setFill()
                let barHeight = badgeRect.height - 4.4
                for x in [badgeRect.midX - 2.2, badgeRect.midX + 0.7] {
                    NSRect(x: x, y: badgeRect.midY - barHeight / 2, width: 1.5, height: barHeight).fill(using: .destinationOut)
                }
            case .preparing, .finishing:
                NSColor.labelColor.setStroke()
                let ring = NSBezierPath(ovalIn: badgeRect.insetBy(dx: 1, dy: 1))
                ring.lineWidth = 1.6
                ring.stroke()
            case .idle:
                break
            }
            return true
        }
        image.isTemplate = false
        image.accessibilityDescription = "KIKIGAKI \(state.statusLabel)"
        return image
    }
}
