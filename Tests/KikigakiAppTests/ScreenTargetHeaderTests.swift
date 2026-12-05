import AppKit
import Testing
import KikigakiCore
@testable import Kikigaki

extension AppKitTests {
/// ヘッダーの画面の記録の操作。絞り込みの右にアイコンと▼だけで置く。仕様は docs/screen-capture.md の「録音中の切り替え」
///
/// `KIKIGAKI_UI_CAPTURE=<出力先>` で、記録中・撮らない・一時停止中・撮れなくなった状態と、長い名前を撮る。
@Suite(.serialized, .timeLimit(.minutes(1))) @MainActor struct ScreenTargetHeaderTests {
    private let display = ScreenDisplay(id: 1, name: "EV3895", points: CGSize(width: 64, height: 36), menuBarFraction: 0)
    private let long = ScreenDisplay(id: 2, name: "Built-in Retina Display", points: CGSize(width: 64, height: 36), menuBarFraction: 0)

    private func window(width: CGFloat) throws -> (TranscriptWindowController, UserDefaults, String) {
        _ = NSApplication.shared
        let suite = "ScreenTargetHeaderTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let controller = TranscriptWindowController(shouldReduceMotion: { true }, minutesDefaults: defaults, textDefaults: defaults)
        let window = try #require(controller.window)
        window.setFrameAutosaveName("")
        window.setContentSize(NSSize(width: width, height: 578))
        window.setFrameOrigin(NSPoint(x: 20000, y: 20000)); window.orderFront(nil)
        controller.apply(state(nil))
        let size = controller.windowWillResize(window, to: NSSize(width: width, height: 600))
        window.setFrame(NSRect(origin: window.frame.origin, size: size), display: false)
        let content = try #require(window.contentView)
        content.layoutSubtreeIfNeeded()
        #expect(abs(content.bounds.width - width) < 1)
        return (controller, defaults, suite)
    }

    /// 自動は「送らない」、手動は宛先を選んだ録音中の会議。開始時刻を出すため保存先を持つ。
    private func state(_ control: ScreenControlState?, paused: Bool = false) -> SessionSnapshot {
        var state = SessionSnapshot(ai: AIViewState(conversation: AIConversation(meetingID: UUID())), state: paused ? .paused : .recording,
            utterances: [.init(speaker: 0, start: 0, end: 1, text: "資料の2ページ目を見てください。")])
        state.markdownURL = URL(fileURLWithPath: "/tmp/kikigaki-screen-header/meeting.md")
        state.manualDestination = .init(slot: 2, name: "相談")
        state.manualDraftSendState = .ready(appendix: false)
        state.screenControl = control
        return state
    }

    private func capture(_ name: String, _ view: NSView) throws {
        guard let output = ProcessInfo.processInfo.environment["KIKIGAKI_UI_CAPTURE"] else { return }
        view.layoutSubtreeIfNeeded(); view.displayIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        // 描画キャッシュの中間物。確認用はcwebpで非可逆WebPへ変換する。
        try #require(bitmap.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: output).appendingPathComponent("screen-header-\(name).png"))
    }

    @Test(arguments: [820, 600, 420]) func 画面の操作は絞り込みの右に置き_狭い幅では開始時刻を録音の表示のツールチップへ移す(width: Int) throws {
        let (controller, defaults, suite) = try window(width: CGFloat(width))
        defer { defaults.removePersistentDomain(forName: suite); controller.window?.orderOut(nil) }
        let header = try #require(controller.headerControls)
        let button = controller.screenButton
        let content = try #require(controller.window?.contentView)
        let cases: [(String, ScreenControlState?, Bool)] = [
            ("on", ScreenControlState(display: .on(display), selected: display, paused: false), false),
            ("off", ScreenControlState(display: .off, selected: nil, paused: false), false),
            ("paused", ScreenControlState(display: .on(display), selected: display, paused: true), true),
            ("failed", ScreenControlState(display: .failed(display), selected: display, paused: false), false),
            ("long", ScreenControlState(display: .on(long), selected: long, paused: false), false),
            ("stopped", nil, false)
        ]
        for (name, control, paused) in cases {
            controller.apply(state(control, paused: paused))
            content.layoutSubtreeIfNeeded(); content.layoutSubtreeIfNeeded()
            #expect(button.isHidden == (control == nil))
            // フッターには画面の操作を置かない
            #expect(!controller.compactFooter.arrangedSubviews.contains { $0 is ScreenTargetButton })
            for view in header.arrangedSubviews where !view.isHidden {
                #expect(view.frame.minX >= -0.5 && view.frame.maxX <= header.bounds.width + 0.5, "\(name) \(view) \(view.frame) \(header.bounds)")
            }
            if control != nil {
                // 絞り込みのすぐ右。一時停止のボタンと重ならない。名前の長さで幅を変えない
                #expect(abs(button.frame.minX - header.spacing - controller.filterButton.frame.maxX) < 1)
                #expect(button.frame.maxX <= controller.pauseButton.frame.minX - header.spacing + 0.5)
                #expect(abs(button.frame.width - ScreenTargetButton.width) < 0.5)
            }
            let hidden = controller.recordingRange.isHidden
            if control == nil {
                // 画面の操作が無いときは、これまでどおり開始時刻を出す
                #expect(!hidden && controller.statusChip.toolTip == nil)
            } else if hidden {
                #expect(controller.statusChip.toolTip == "開始 \(controller.recordingRange.stringValue)")
            } else {
                #expect(controller.statusChip.toolTip == nil)
            }
            if width == 420 && control != nil { #expect(hidden) }
            if width == 820 { #expect(!hidden) }
            try capture("\(name)-\(width)", header)
        }
        // 撮れなくなった状態は、ヘッダーの1行と合わせてウィンドウ全体でも撮る。
        var failed = state(ScreenControlState(display: .failed(display), selected: display, paused: false))
        failed.screenCaptureWarning = "画面を記録できません: ディスプレイが見つかりません"
        controller.apply(failed)
        try capture("full-failed-\(width)", content)
    }

    @Test func 広げるほど開始時刻は出る側へだけ動き_600ptの境目で消えない() throws {
        let (controller, defaults, suite) = try window(width: 420)
        defer { defaults.removePersistentDomain(forName: suite); controller.window?.orderOut(nil) }
        let window = try #require(controller.window)
        let content = try #require(window.contentView)
        controller.apply(state(ScreenControlState(display: .on(display), selected: display, paused: false)))
        var shown: [Bool] = []
        for width in [420, 560, 599, 600, 601, 640, 700, 760, 820, 1000, 820, 700, 600, 599, 420] {
            let size = controller.windowWillResize(window, to: NSSize(width: CGFloat(width), height: 600))
            window.setFrame(NSRect(origin: window.frame.origin, size: size), display: false)
            content.layoutSubtreeIfNeeded(); content.layoutSubtreeIfNeeded()
            shown.append(!controller.recordingRange.isHidden)
        }
        // 往路は一度出たら隠れない。復路は一度隠れたら出ない
        let forward = shown.prefix(10), backward = shown.suffix(6)
        #expect(zip(forward, forward.dropFirst()).allSatisfy { !$0 || $1 }, "\(shown)")
        #expect(zip(backward, backward.dropFirst()).allSatisfy { $0 || !$1 }, "\(shown)")
        #expect(shown[2] == false && shown[3] == false, "599ptと600ptでは隠す: \(shown)")
        #expect(shown[9], "1000ptでは出す: \(shown)")
    }

    @Test(arguments: [false, true]) func 議事録の朱の点は抜きの縁までボタンの内側に収まる(titled: Bool) {
        let button = MinutesToggleButton(title: "議事録", target: nil, action: nil)
        button.image = NSImage(systemSymbolName: "sidebar.right", accessibilityDescription: "議事録")
        button.isBordered = false
        button.showsTitle = titled
        button.refresh(); button.sizeToFit()
        button.hasUnseen = true
        guard let dot = button.unseenDotFrame else { Issue.record("点の枠が無い"); return }
        let halo = dot.insetBy(dx: -MinutesToggleButton.unseenDotHalo, dy: -MinutesToggleButton.unseenDotHalo)
        #expect(button.bounds.insetBy(dx: -0.01, dy: -0.01).contains(halo), "\(halo) \(button.bounds)")
        button.hasUnseen = false
        #expect(button.unseenDotFrame == nil)
    }

    @Test func 画面のメニューはヘッダーのボタンの下へ開く() throws {
        let (controller, defaults, suite) = try window(width: 600)
        defer { defaults.removePersistentDomain(forName: suite); controller.window?.orderOut(nil) }
        controller.apply(state(ScreenControlState(display: .on(display), selected: display, paused: false)))
        let menu = controller.screenMenu()
        // メニューの左上の角を、非反転のボタンの下端より下に置く
        #expect(!controller.screenButton.isFlipped)
        #expect(controller.screenMenuPosition(menu).y < controller.screenButton.bounds.minY)
    }
}
}
