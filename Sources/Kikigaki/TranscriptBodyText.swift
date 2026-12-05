import AppKit

/// 発言と手入力の行の本文。選択・コピー・リンクのクリックだけを受け、編集はさせない。
/// 置換辞書で置き換えた箇所の元の文字は、マウスを載せると自前の吹き出しで出す。仕様は docs/replacement-dictionary.md
final class TranscriptBodyText: NSTextView {
    /// 右クリックの「辞書に登録…」。選んでいる文字を渡す。nilの行には出さない。仕様は docs/replacement-dictionary.md
    var onRegisterReplacement: ((String) -> Void)?
    /// この属性の付いた範囲にマウスを載せると、値の文字を吹き出しで出す。
    ///
    /// 標準のツールチップは使わない。出るまで2〜3秒かかり、録音中は書き起こしの更新で出る前か直後に消える。
    /// 会議アプリを前面にしたまま横目で確かめるので、すぐ出て、マウスを離すまで消えない表示にする
    static let hoverNoteKey = NSAttributedString.Key("KikigakiBodyHoverNote")
    /// `hoverNoteKey` の値。行の中の何番目の置き換えかを持たせ、隣り合う同じ聞き違いを1つの範囲にまとめさせず、
    /// 同じ聞き違いの別の箇所へ移ったことを見分ける。録音中に本文が伸びても番号は変わらない
    final class HoverNote: NSObject {
        let text: String
        let index: Int
        init(text: String, index: Int) { self.text = text; self.index = index }
        override func isEqual(_ object: Any?) -> Bool {
            guard let other = object as? HoverNote else { return false }
            return text == other.text && index == other.index
        }
        override var hash: Int { text.hashValue ^ index }
    }
    private(set) var hasHoverNotes = false
    private var storageObserver: NSObjectProtocol?

    init() {
        let storage = NSTextStorage(), manager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 1, height: CGFloat.greatestFiniteMagnitude))
        storage.addLayoutManager(manager); manager.addTextContainer(container)
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false; container.heightTracksTextView = false
        super.init(frame: .zero, textContainer: container)
        isEditable = false; isSelectable = true; isRichText = true
        allowsUndo = false; drawsBackground = false
        isHorizontallyResizable = false; isVerticallyResizable = false
        textContainerInset = NSSize(width: 2, height: 0)
        linkTextAttributes = [.foregroundColor: Washi.red, .underlineStyle: NSUnderlineStyle.single.rawValue]
        // 本文・倍率・検索の強調のどれで中身を差し替えても、置き換えの有無を数え直す
        storageObserver = NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification,
                                                                 object: storage, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.countHoverNotes() }
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let storageObserver { NotificationCenter.default.removeObserver(storageObserver) } }

    func height(for width: CGFloat) -> CGFloat {
        guard let container = textContainer, let manager = layoutManager else { return 20 }
        container.containerSize = NSSize(width: max(1, width - 4), height: CGFloat.greatestFiniteMagnitude)
        manager.ensureLayout(for: container)
        return ceil(manager.usedRect(for: container).maxY)
    }

    var selectedText: String {
        let range = selectedRange()
        guard range.location != NSNotFound, range.length > 0, NSMaxRange(range) <= (string as NSString).length else { return "" }
        return (string as NSString).substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        guard onRegisterReplacement != nil else { return menu }
        let item = NSMenuItem(title: "辞書に登録…", action: #selector(registerReplacement), keyEquivalent: "")
        item.target = self
        menu.insertItem(item, at: 0)
        menu.insertItem(.separator(), at: 1)
        return menu
    }

    @objc private func registerReplacement() { onRegisterReplacement?(selectedText) }

    // MARK: - 元の文字の吹き出し。出し入れは HoverNotePanel が1か所で持つ

    private func countHoverNotes() {
        guard let storage = textStorage else { return }
        var found = false
        storage.enumerateAttribute(Self.hoverNoteKey, in: NSRange(location: 0, length: storage.length)) { value, _, stop in
            if value != nil { found = true; stop.pointee = true }
        }
        hasHoverNotes = found
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas where area.owner === self && area.userInfo?["hoverNote"] != nil { removeTrackingArea(area) }
        // 会議アプリが前面でも追う。置き換えの無い行でも張るが、動きで調べるのは置き換えのある行だけ
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: ["hoverNote": true]))
    }
    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        if hasHoverNotes || HoverNotePanel.shared.isTracking(self) { HoverNotePanel.shared.track(self) }
    }
    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        HoverNotePanel.shared.leave(self)
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { HoverNotePanel.shared.detach(self) }
    }

    /// 本文の座標の点にある置き換えの元の文字・番号・矩形。置き換えの外か、見えていない所なら nil
    func hoverNote(at point: NSPoint) -> (text: String, index: Int, rect: NSRect)? {
        guard hasHoverNotes, visibleRect.contains(point), let storage = textStorage, storage.length > 0,
              let manager = layoutManager, let container = textContainer else { return nil }
        let origin = textContainerOrigin
        let local = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        let glyph = manager.glyphIndex(for: local, in: container, fractionOfDistanceThroughGlyph: nil)
        guard glyph < manager.numberOfGlyphs,
              manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container).contains(local) else { return nil }
        var range = NSRange()
        // 検索の強調で属性の区切りが増えても、置き換え全体の範囲を取る
        guard let note = storage.attribute(Self.hoverNoteKey, at: manager.characterIndexForGlyph(at: glyph),
                                           longestEffectiveRange: &range,
                                           in: NSRange(location: 0, length: storage.length)) as? HoverNote else { return nil }
        let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        return (note.text, note.index, manager.boundingRect(forGlyphRange: glyphs, in: container).offsetBy(dx: origin.x, dy: origin.y))
    }
}

/// 元の文字の吹き出しの出し入れ。出すのは同時に1つなので、全行で1枚を使い回し、マウスの下の本文を1つだけ追う。
///
/// 置き換えのある本文にマウスが載ったら、マウスが書き起こしウィンドウの中にある間だけ、短い間隔でマウスの下の文字を確かめ直す。
/// 録音中は行の伸び・再配置・末尾追従のスクロールで、マウスを動かさなくても語がマウスの下から外れる。
/// 行ごとに通知を受けると行数に比例して重くなるので、マウスの下の本文だけを見る。
/// 書き起こしウィンドウの子ウィンドウにして、ウィンドウと一緒に動かす。マウスもフォーカスも取らない
@MainActor final class HoverNotePanel {
    static let shared = HoverNotePanel()
    /// 載せてから出すまでの待ち。横切っただけのマウスで出さない
    static let delay: TimeInterval = 0.3
    /// マウスの下を確かめ直す間隔。本文の上にある間だけ回す
    static let recheckInterval: TimeInterval = 0.15

    private let panel: NSPanel
    private let label = NSTextField(labelWithString: "")
    /// 追っている書き起こしウィンドウ。マウスがこの中にある間だけ確かめ直す
    private weak var window: NSWindow?
    /// いまマウスの下にある、置き換えのある本文
    private weak var body: TranscriptBodyText?
    /// 待っているか出している語。元の文字と、行の中で何番目の置き換えか
    private var target: (text: String, index: Int)?
    private var targetSince: Date?
    private var shownAnchor: NSRect?
    private var timer: Timer?
    private var delayTimer: Timer?
    private var windowObservers: [NSObjectProtocol] = []
#if DEBUG
    /// 検証でマウスの位置を差し替える。ウィンドウの座標
    var mouseLocationForTesting: NSPoint?
#endif

    private init() {
        panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        let box = NSView()
        box.wantsLayer = true
        box.layer?.backgroundColor = Washi.paper.cgColor
        box.layer?.borderColor = Washi.rule.cgColor
        box.layer?.borderWidth = 1
        box.layer?.cornerRadius = 6
        label.font = .systemFont(ofSize: 12)
        label.textColor = Washi.ink
        box.addSubview(label)
        panel.contentView = box
    }

    /// いま画面に出している文字。出していなければ nil
    var shownText: String? { panel.isVisible ? target?.text : nil }

    func isTracking(_ body: TranscriptBodyText) -> Bool { self.body === body }

    /// マウスが本文の上で動いた。別のウィンドウを追っていたら、そちらを片付けてから追い始める
    func track(_ body: TranscriptBodyText) {
        guard let window = body.window else { return }
        if self.window !== window {
            clear()
            self.window = window
            observe(window)
            timer = Timer(timeInterval: Self.recheckInterval, repeats: true) { _ in
                MainActor.assumeIsolated { HoverNotePanel.shared.recheck() }
            }
            RunLoop.main.add(timer!, forMode: .common)
        }
        recheck()
    }

    /// マウスが本文から出た。ほかの行やボタンの上へ移ったかを確かめ直す
    func leave(_ body: TranscriptBodyText) {
        guard self.body === body else { return }
        recheck()
    }

    /// 本文がウィンドウから外れた。追うウィンドウはそのままにし、次の確かめ直しで入れ替わった行を拾う
    func detach(_ body: TranscriptBodyText) {
        guard self.body === body else { return }
        self.body = nil
        hide()
    }

    /// マウスの下の文字を確かめ、吹き出しを出す・動かす・消す
    func recheck() {
        guard let window, window.isVisible, !window.isMiniaturized, let content = window.contentView else { clear(); return }
        var mouse = window.mouseLocationOutsideOfEventStream
#if DEBUG
        if let mouseLocationForTesting { mouse = mouseLocationForTesting }
#endif
        // 書き起こしウィンドウの外へ出たら、追うのをやめる
        guard content.bounds.contains(content.convert(mouse, from: nil)) else { clear(); return }
        // 会議アプリなど別のウィンドウに覆われた所では出さない。吹き出しはマウスを受けないので数えられない
        if !Self.isFrontmost(window) { body = nil; hide(); return }
        // マウスの下の本文を毎回引き直す。行の再配置やスクロールで別の行が来たら、マウスを動かさなくてもその行で出す。
        // ボタンなどに隠れた語では出さない
        guard let under = Self.body(at: mouse, in: window), under.hasHoverNotes else { body = nil; hide(); return }
        if under !== body {
            // 別の行へ移った。元の文字が同じでも、前の表示と待ちは引き継がない
            hide()
            body = under
        }
        guard let note = under.hoverNote(at: under.convert(mouse, from: nil)) else { hide(); return }
        // 同じ行の同じ番号の置き換えなら同じ語とみなす。録音中に本文が伸びて位置がずれても、出したまま位置だけ追う
        if target?.text != note.text || target?.index != note.index {
            // 別の置き換えへ移った。前の吹き出しはすぐ消し、新しい語の待ちから始める
            hide()
            target = (note.text, note.index)
            targetSince = Date()
            // 待ちが明けた瞬間に出す。確かめ直しの間隔まで遅らせない
            delayTimer = Timer.scheduledTimer(withTimeInterval: Self.delay, repeats: false) { _ in
                MainActor.assumeIsolated { HoverNotePanel.shared.recheck() }
            }
            return
        }
        let body = under
        guard let since = targetSince, Date().timeIntervalSince(since) >= Self.delay - 0.01 else { return }
        let anchor = window.convertToScreen(body.convert(note.rect, to: nil))
        // 同じ語の上で止まっている間は、位置が変わったときだけ動かす
        guard !panel.isVisible || shownAnchor != anchor else { return }
        show(note.text, below: anchor, in: window)
    }

    /// マウスの位置で一番手前にあるのがこのウィンドウか
    private static func isFrontmost(_ window: NSWindow) -> Bool {
#if DEBUG
        // 検証は画面の外に置いたウィンドウで行う
        if shared.mouseLocationForTesting != nil { return true }
#endif
        return NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0) == window.windowNumber
    }

    /// ウィンドウの座標の点の下にある本文
    private static func body(at point: NSPoint, in window: NSWindow) -> TranscriptBodyText? {
        guard let content = window.contentView, let frame = content.superview else { return nil }
        var view = content.hitTest(frame.convert(point, from: nil))
        while let current = view, !(current is TranscriptBodyText) { view = current.superview }
        return view as? TranscriptBodyText
    }

    private func show(_ text: String, below anchor: NSRect, in parent: NSWindow) {
        if label.stringValue != text {
            label.stringValue = text
            let size = label.fittingSize
            label.frame = NSRect(x: 8, y: 4, width: ceil(size.width), height: ceil(size.height))
        }
        let frameSize = NSSize(width: label.frame.width + 16, height: label.frame.height + 8)
        // 置き換えた語のすぐ下に出す。画面の下へはみ出すなら語の上に出す
        let screen = (parent.screen ?? NSScreen.main)?.visibleFrame ?? .infinite
        var origin = NSPoint(x: anchor.minX, y: anchor.minY - frameSize.height - 4)
        if origin.y < screen.minY { origin.y = anchor.maxY + 4 }
        origin.x = min(max(origin.x, screen.minX), screen.maxX - frameSize.width)
        panel.setFrame(NSRect(origin: origin, size: frameSize), display: true)
        shownAnchor = anchor
        if panel.parent !== parent {
            panel.parent?.removeChildWindow(panel)
            parent.addChildWindow(panel, ordered: .above)
        }
        panel.orderFront(nil)
    }

    /// 吹き出しと待ちを消す。本文は追い続ける
    private func hide() {
        target = nil
        targetSince = nil
        shownAnchor = nil
        delayTimer?.invalidate(); delayTimer = nil
        guard panel.isVisible || panel.parent != nil else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    /// 追うのもやめる
    func clear() {
        hide()
        timer?.invalidate(); timer = nil
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers = []
        body = nil
        window = nil
    }

    /// 閉じる・最小化するときは、待ちも表示も解く
    private func observe(_ window: NSWindow?) {
        guard let window else { return }
        windowObservers = [NSWindow.willCloseNotification, NSWindow.willMiniaturizeNotification].map {
            NotificationCenter.default.addObserver(forName: $0, object: window, queue: nil) { _ in
                MainActor.assumeIsolated { HoverNotePanel.shared.clear() }
            }
        }
    }
}
