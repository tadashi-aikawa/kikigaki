import AppKit
import KikigakiCore

/// AIのアラートを、マウスのあるディスプレイの上端の中央へ最前面で出すパネル。
/// 仕様は [AI参加者の設計](docs/ai-participant.md) の「アラート」
///
/// - 会議をまたいでアプリに1つ。録音の停止や新しい会議では消さない
/// - 未確認は全件をカードにして、新しい順に上から積む。高さが足りなければ積んだカードをスクロールさせる
/// - KIKIGAKIを前面に出さず、キーボードのフォーカスも取らない。ボタンは最初のクリックで効かせる
/// - 文字の倍率は掛けない。利用者ひとりへのアラートで、参加者がみんなで読むものではない
@MainActor
final class AIAlertPanelController {
    static let width: CGFloat = 380
    static let topMargin: CGFloat = 12
    static let badgeHeight: CGFloat = 26

    private(set) var queue = AIAlertQueue()
    let panel = AIAlertWindow()
    /// 出しているディスプレイ。届いた時点でマウスのある画面に決め、確認・畳むでは動かさない
    private var screen: NSScreen?
    /// 「確認した」のアラートを会議の記録へ渡す。保存できたときだけtrueを返し、パネルから外す。
    /// 保存できなければ同じアラートを出したままにして、もう一度確認できるようにする。
    var onAcknowledge: ((AIAlertQueue.Item) -> Bool)?
    /// 時刻の表記。テストで固定する
    var timeZone: TimeZone = .current
    let stack = AIAlertStackView()
    /// 出しているカード。新しい順で、先頭がいちばん上
    var cards: [AIAlertCardView] { stack.cards }
    private var cardsByRequest: [UUID: AIAlertCardView] = [:]
    let badge = AIAlertBadgeView()
    /// カードで共有する。画像が届いたら出しているカードを描き直す
    private let avatars: AvatarStore

    init(avatars: AvatarStore? = nil) {
        self.avatars = avatars ?? AvatarStore()
        self.avatars.onChange = { [weak self] in self?.cards.forEach { $0.refreshAvatar() } }
        badge.onClick = { [weak self] in self?.expand() }
    }

    func add(_ item: AIAlertQueue.Item, screen: NSScreen? = nil) {
        guard queue.add(item) else { return }
        self.screen = screen ?? Self.screenWithMouse()
        // 新着を見せるのを、保存に失敗したカードへのスクロールより優先する。
        stack.scrollsToTop = true
        stack.revealing = nil
        render()
        let others = queue.items.count - 1
        NSAccessibility.post(element: panel, notification: .announcementRequested, userInfo: [
            .announcement: "\(item.participantName)からのアラート。\(item.body)" + (others > 0 ? "。ほか\(others)件" : ""),
            .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    /// カードの「確認した」。保存できたときだけそのカードを外す。
    func acknowledge(_ requestID: UUID) {
        guard !queue.collapsed, let item = queue.items.first(where: { $0.requestID == requestID }) else { return }
        guard onAcknowledge?(item) ?? true else {
            failedRequestIDs.insert(requestID)
            stack.revealing = cardsByRequest[requestID]
            render()
            return
        }
        failedRequestIDs.remove(requestID)
        _ = queue.acknowledge(requestID)
        render()
    }

    /// 確認を保存できなかったアラート。そのカードにその旨を出す
    private var failedRequestIDs = Set<UUID>()

    func collapse() { queue.collapse(); render() }
    func expand() { queue.expand(); render() }

    static func screenWithMouse() -> NSScreen? {
        let point = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) } ?? NSScreen.main
    }

    /// パネルとバッジの置き場。使える領域の上端から12pt下げ、左右の中央に置く。
    static func frame(size: NSSize, in visible: NSRect) -> NSRect {
        NSRect(x: (visible.midX - size.width / 2).rounded(), y: (visible.maxY - topMargin - size.height).rounded(),
               width: size.width, height: size.height)
    }

    private func render() {
        switch queue.display {
        case .hidden:
            panel.orderOut(nil)
            panel.contentView = nil
            stack.set([])
            cardsByRequest = [:]
        case let .panel(items):
            let limit = visibleFrame.height - Self.topMargin * 2
            let shown = items.map { item in
                let card = cardsByRequest[item.requestID] ?? makeCard(item.requestID)
                card.show(item, timeZone: timeZone, failed: failedRequestIDs.contains(item.requestID))
                // 改行の多い本文でもボタンが使える領域の外へ出ないよう、1枚の高さを抑えて本文をスクロールさせる。
                card.maxHeight = limit
                return card
            }
            let ids = Set(items.map(\.requestID))
            cardsByRequest = cardsByRequest.filter { ids.contains($0.key) }
            failedRequestIDs.formIntersection(ids)
            stack.set(shown)
            place(stack, size: stack.fittingSize(width: Self.width, maxHeight: limit))
        case let .badge(count):
            badge.count = count
            place(badge, size: badge.fittingSize)
        }
    }

    private func makeCard(_ requestID: UUID) -> AIAlertCardView {
        let card = AIAlertCardView(avatars: avatars)
        card.onLater = { [weak self] in self?.collapse() }
        card.onAcknowledge = { [weak self] in self?.acknowledge(requestID) }
        cardsByRequest[requestID] = card
        return card
    }

    private var visibleFrame: NSRect {
        (screen ?? NSScreen.main)?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private func place(_ view: NSView, size: NSSize) {
        if panel.contentView !== view { panel.contentView = view }
        panel.setFrame(Self.frame(size: size, in: visibleFrame), display: true)
        view.needsLayout = true
        panel.orderFrontRegardless()
        panel.invalidateShadow()
    }
}

/// 最前面の透明なパネル。中身のビューが角丸の面を描く。
final class AIAlertWindow: NSPanel {
    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .utilityWindow
        // メニューバーと同じ層に置き、全画面のアプリの上にも、どのデスクトップにも出す。
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        // 画面共有の相手から隠す。効くかはOSと共有するアプリによる。
        sharingType = .none
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// アラート1件の面。上にAIの名前と時刻、中に本文、下に「あとで」「確認した」。
/// 見出しに種類の語は置かない。パネルの出方とボタンで分かることを重ねて言わないため。
final class AIAlertCardView: NSView {
    static let padding = NSEdgeInsets(top: 14, left: 16, bottom: 12, right: 16)
    /// 会話欄のAIの行と同じアバター。送信元の `avatar` の画像、無ければ紫の頭文字
    let avatar = AvatarView(frame: NSRect(x: 0, y: 0, width: 24, height: 25))
    private let avatars: AvatarStore
    private var avatarSource: String?
    let nameLabel = NSTextField(labelWithString: "")
    let timeLabel = NSTextField(labelWithString: "")
    let bodyLabel = NSTextField(wrappingLabelWithString: "")
    /// 本文が高さの上限を超えたときだけスクロールさせる
    let bodyScroll = NSScrollView()
    private let bodyDocument = AIAlertFlippedView()
    let failureLabel = NSTextField(labelWithString: "確認を保存できませんでした。もう一度クリックしてください")
    let laterButton = AIAlertButton(title: "あとで", primary: false)
    let acknowledgeButton = AIAlertButton(title: "確認した", primary: true)
    var onLater: (() -> Void)?
    var onAcknowledge: (() -> Void)?

    init(frame: NSRect = .zero, avatars: AvatarStore? = nil) {
        self.avatars = avatars ?? AvatarStore()
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = Washi.paper.cgColor
        layer?.cornerRadius = 12
        layer?.borderWidth = 1
        layer?.borderColor = Washi.rule.cgColor
        avatar.accent = Washi.ai
        nameLabel.font = .systemFont(ofSize: 14, weight: .bold)
        nameLabel.textColor = Washi.ink
        nameLabel.lineBreakMode = .byTruncatingTail
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        timeLabel.textColor = Washi.muted
        timeLabel.alignment = .right
        bodyLabel.font = .systemFont(ofSize: 15)
        bodyLabel.textColor = Washi.ink
        bodyLabel.isSelectable = true
        bodyLabel.maximumNumberOfLines = 0
        bodyDocument.addSubview(bodyLabel)
        bodyScroll.documentView = bodyDocument
        bodyScroll.drawsBackground = false
        bodyScroll.hasVerticalScroller = true
        bodyScroll.autohidesScrollers = true
        // 重ねて出すスクローラにして、本文の幅を変えない。幅が変わると測った高さとずれる。
        bodyScroll.scrollerStyle = .overlay
        failureLabel.font = .systemFont(ofSize: 12)
        failureLabel.textColor = Washi.red
        failureLabel.isHidden = true
        laterButton.onClick = { [weak self] in self?.onLater?() }
        acknowledgeButton.onClick = { [weak self] in self?.onAcknowledge?() }
        for view in [avatar, nameLabel, timeLabel, bodyScroll, failureLabel, laterButton, acknowledgeButton] as [NSView] {
            addSubview(view)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
    }
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func show(_ item: AIAlertQueue.Item, timeZone: TimeZone, failed: Bool = false) {
        avatar.initial = item.participantName.first.map(String.init) ?? "?"
        avatarSource = item.avatar
        refreshAvatar()
        nameLabel.stringValue = item.participantName
        timeLabel.stringValue = AIAlertRecord.time(item.receivedAt, timeZone: timeZone)
        bodyLabel.stringValue = item.body
        // 同じ本文のアラートが続いても、次のアラートは先頭から読ませる。
        if shownRequestID != item.requestID {
            shownRequestID = item.requestID
            bodyScroll.contentView.scroll(to: .zero)
        }
        failureLabel.isHidden = !failed
        setAccessibilityLabel("\(item.participantName)からのアラート")
        needsLayout = true
    }

    private var shownRequestID: UUID?

    /// 画像は読み込みを待たずに出し、届いたら差し替える。届くまでは頭文字。
    func refreshAvatar() {
        avatar.image = avatars.image(for: avatarSource)
        avatar.needsDisplay = true
    }

    /// パネル全体の高さの上限。超える分は本文をスクロールさせる
    var maxHeight: CGFloat = .greatestFiniteMagnitude

    private var contentWidth: CGFloat { bounds.width - Self.padding.left - Self.padding.right }

    private func bodyHeight(width: CGFloat) -> CGFloat {
        bodyLabel.preferredMaxLayoutWidth = width
        return ceil(bodyLabel.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: .greatestFiniteMagnitude)).height ?? 20)
    }

    /// 本文以外の高さ。見出し・余白・ボタン、確認を保存できなかったときはその一文
    private var chromeHeight: CGFloat {
        Self.padding.top + 24 + 8 + 12 + laterButton.fittingSize.height + Self.padding.bottom
            + (failureLabel.isHidden ? 0 : 8 + 17)
    }

    private var visibleBodyLimit: CGFloat { max(40, maxHeight - chromeHeight) }

    func fittingSize(width: CGFloat) -> NSSize {
        let body = min(bodyHeight(width: width - Self.padding.left - Self.padding.right), visibleBodyLimit)
        return NSSize(width: width, height: ceil(chromeHeight + body))
    }

    override func layout() {
        super.layout()
        let left = Self.padding.left, top = Self.padding.top
        avatar.frame = NSRect(x: left, y: top, width: 24, height: 25)
        timeLabel.sizeToFit()
        let timeWidth = timeLabel.frame.width
        timeLabel.frame = NSRect(x: bounds.width - Self.padding.right - timeWidth, y: top + 4, width: timeWidth, height: 17)
        let nameX = left + 24 + 8
        let available = timeLabel.frame.minX - 8 - nameX
        nameLabel.sizeToFit()
        nameLabel.frame = NSRect(x: nameX, y: top + 2, width: min(nameLabel.frame.width, max(0, available)), height: 20)
        let fullHeight = bodyHeight(width: contentWidth)
        bodyLabel.frame = NSRect(x: 0, y: 0, width: contentWidth, height: fullHeight)
        bodyDocument.frame = bodyLabel.frame
        bodyScroll.frame = NSRect(x: left, y: top + 24 + 8, width: contentWidth, height: min(fullHeight, visibleBodyLimit))
        var nextY = bodyScroll.frame.maxY
        if !failureLabel.isHidden {
            failureLabel.frame = NSRect(x: left, y: nextY + 8, width: contentWidth, height: 17)
            nextY = failureLabel.frame.maxY
        }
        let acknowledge = acknowledgeButton.fittingSize, later = laterButton.fittingSize
        let buttonY = nextY + 12
        acknowledgeButton.frame = NSRect(x: bounds.width - Self.padding.right - acknowledge.width, y: buttonY,
                                         width: acknowledge.width, height: acknowledge.height)
        laterButton.frame = NSRect(x: acknowledgeButton.frame.minX - 8 - later.width, y: buttonY,
                                   width: later.width, height: later.height)
    }
}

/// 本文のスクロールの中身。上から並べる。
final class AIAlertFlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// 積んだカードのスクロール領域。VoiceOverの読む順を、読まれるたびに見た目の上からの順で組み立てる。
/// 既定の読む順は一度読んだ順を覚えていて、新着の後も古いカードが先に残るため。
/// スクロールバーなどカード以外の要素は、その時点の子要素からカードの後ろに元の順で足す。
final class AIAlertStackScrollView: NSScrollView {
    var cardsInOrder: () -> [AIAlertCardView] = { [] }
    override func accessibilityChildrenInNavigationOrder() -> [any NSAccessibilityElementProtocol]? {
        let others = (accessibilityChildren() ?? []).filter { !($0 is AIAlertCardView) }
            .compactMap { $0 as? NSAccessibilityElementProtocol }
        return cardsInOrder().map { $0 as NSAccessibilityElementProtocol } + others
    }
}

/// 未確認のカードを、新しい順に上から間を空けて積む。
/// 合計が高さの上限を超えたら、積んだカードをまとめてスクロールさせる。カードの間は透明で、パネルの影はカードごとに付く。
final class AIAlertStackView: NSView {
    static let gap: CGFloat = 8
    private(set) var cards: [AIAlertCardView] = []
    let scroll = AIAlertStackScrollView()
    private let document = AIAlertFlippedView()
    /// 新しいアラートが届いたら、次のレイアウトで先頭まで戻す。届いた時刻の順で先頭に入らなくても戻す
    var scrollsToTop = false
    /// 確認の保存に失敗したカード。失敗の表示でボタンが下がるので、次のレイアウトで見える位置までスクロールする
    var revealing: AIAlertCardView?

    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.cardsInOrder = { [weak self] in self?.cards ?? [] }
        scroll.documentView = document
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        addSubview(scroll)
    }
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func set(_ cards: [AIAlertCardView]) {
        // 外したカードを除き、VoiceOverの読む順を見た目の上からの順にそろえる。
        // スクロール領域の読む順は `AIAlertStackScrollView` が読まれるたびに組み立てる。
        document.subviews = cards
        document.setAccessibilityChildrenInNavigationOrder(cards)
        self.cards = cards
        needsLayout = true
    }

    /// 積んだ高さと上限の小さいほう。
    func fittingSize(width: CGFloat, maxHeight: CGFloat) -> NSSize {
        NSSize(width: width, height: min(contentHeight(width: width), maxHeight))
    }

    private func contentHeight(width: CGFloat) -> CGFloat {
        cards.map { $0.fittingSize(width: width).height }.reduce(0, +) + Self.gap * CGFloat(max(0, cards.count - 1))
    }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        var y: CGFloat = 0
        for card in cards {
            let height = card.fittingSize(width: bounds.width).height
            card.frame = NSRect(x: 0, y: y, width: bounds.width, height: height)
            card.needsLayout = true
            y += height + Self.gap
        }
        document.frame = NSRect(x: 0, y: 0, width: bounds.width, height: max(bounds.height, y - Self.gap))
        if scrollsToTop {
            scrollsToTop = false
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        if let card = revealing {
            revealing = nil
            if card.superview === document { document.scrollToVisible(card.frame) }
        }
    }
}

/// 「あとで」で畳んだバッジ「アラート N」。クリックでパネルへ戻す。
final class AIAlertBadgeView: NSView {
    var count = 0 { didSet { label.stringValue = "アラート \(count)"; setAccessibilityLabel("未確認のアラート \(count)件") } }
    var onClick: (() -> Void)?
    private let label = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = Washi.paper.cgColor
        layer?.cornerRadius = AIAlertPanelController.badgeHeight / 2
        layer?.borderWidth = 1.5
        layer?.borderColor = Washi.red.cgColor
        label.font = .systemFont(ofSize: 12, weight: .bold)
        label.textColor = Washi.red
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }
    required init?(coder: NSCoder) { nil }

    var text: String { label.stringValue }
    override var fittingSize: NSSize {
        label.sizeToFit()
        return NSSize(width: ceil(label.frame.width) + 24, height: AIAlertPanelController.badgeHeight)
    }
    override func layout() {
        super.layout()
        label.sizeToFit()
        label.frame.origin = NSPoint(x: ((bounds.width - label.frame.width) / 2).rounded(),
                                     y: ((bounds.height - label.frame.height) / 2).rounded())
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func accessibilityPerformPress() -> Bool { onClick?(); return true }
}

/// パネルのボタン。主の「確認した」は墨の塗り、「あとで」は和紙の面に罫の輪郭。
/// 朱の塗りは録音の開始のために残す。
final class AIAlertButton: NSView {
    let title: String
    let primary: Bool
    var onClick: (() -> Void)?
    private var pressed = false { didSet { needsDisplay = true } }

    init(title: String, primary: Bool) {
        self.title = title; self.primary = primary
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
    }
    required init?(coder: NSCoder) { nil }

    private var attributes: [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: 13, weight: primary ? .semibold : .regular),
         .foregroundColor: primary ? Washi.paper : Washi.ink]
    }
    override var fittingSize: NSSize {
        let size = (title as NSString).size(withAttributes: attributes)
        return NSSize(width: ceil(size.width) + 24, height: 26)
    }
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 6, yRadius: 6)
        if primary {
            (pressed ? Washi.tentative : Washi.ink).setFill(); path.fill()
        } else {
            (pressed ? Washi.shade : Washi.paper).setFill(); path.fill()
            Washi.rule.setStroke(); path.lineWidth = 1; path.stroke()
        }
        let size = (title as NSString).size(withAttributes: attributes)
        (title as NSString).draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2),
                                 withAttributes: attributes)
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { pressed = true }
    override func mouseUp(with event: NSEvent) {
        pressed = false
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    override func accessibilityPerformPress() -> Bool { onClick?(); return true }
}
