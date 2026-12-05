import AppKit
import KikigakiCore

/// AIの行の下に並べる置換辞書の提案。仕様は docs/ai-participant.md の「置換辞書の提案」
///
/// 提案はその会議にだけ当たっている。「登録」で辞書ファイルへ書き、「この会議だけ」で辞書へ書かずにそのまま残し、
/// 「却下」でその会議でも元の文字へ戻す。
/// 会話の参加者がみんなで読む行なので、文字には表示中の倍率を掛ける。
final class AIReplacementListView: NSView {
    override var isFlipped: Bool { true }
    var onDecide: ((String, AIReplacementSuggestion.Decision) -> Void)?
    /// 行の「聞き違い → 正しい語」のクリック。フッターの一覧で、提案が付いた返事の行へ移るときだけ渡す
    var onSelect: ((AIReplacementSuggestion) -> Void)? {
        didSet { lines.forEach { $0.pair.jumpsToReply = onSelect != nil }; needsLayout = true }
    }
    var headingText: String {
        get { heading.stringValue }
        set { heading.stringValue = newValue }
    }
    private(set) var suggestions: [AIReplacementSuggestion] = []
    private var editable = false
    private var textScale: CGFloat = 1
    private let heading = Washi.label("辞書の提案", size: 12, color: Washi.muted)
    private var lines: [Line] = []

    private final class Line {
        let pair: AIReplacementPair
        let status = Washi.label(size: 12, color: Washi.muted)
        let decisions: AIDecisionCapsule
        init(decide: @escaping (AIReplacementSuggestion.Decision) -> Void, select: @escaping () -> Void) {
            pair = AIReplacementPair(action: select)
            decisions = AIDecisionCapsule(decide: decide)
            status.alignment = .right
        }
        var views: [NSView] { [pair, status, decisions] }
    }

    init() {
        super.init(frame: .zero)
        addSubview(heading)
    }
    required init?(coder: NSCoder) { fatalError() }

    var isEmpty: Bool { suggestions.isEmpty }
    /// 検証用。行ごとの「聞き違い → 正しい語」と状態
    var displayedLines: [String] {
        lines.prefix(suggestions.count).map { line in
            line.pair.text + (line.status.isHidden ? " [" + AIDecisionCapsule.titles.joined(separator: "][") + "]" : " · " + line.status.stringValue)
        }
    }
    /// 検証用。行ごとの決定のカプセル
    var decisionCapsules: [AIDecisionCapsule] { lines.prefix(suggestions.count).map(\.decisions) }
    /// 検証用。行ごとの「聞き違い → 正しい語」
    var pairViews: [AIReplacementPair] { lines.prefix(suggestions.count).map(\.pair) }

    /// 行の文字の左端。返事の行へ移れる一覧では、ホバーの陰を文字の外へ広げる分だけ下げる
    private var leading: CGFloat { onSelect == nil ? 0 : AIReplacementPair.inset * textScale }

    func update(_ suggestions: [AIReplacementSuggestion], editable: Bool) {
        self.suggestions = suggestions; self.editable = editable
        while lines.count < suggestions.count {
            let index = lines.count
            let line = Line(decide: { [weak self] in self?.decide(index, $0) }, select: { [weak self] in self?.select(index) })
            line.pair.jumpsToReply = onSelect != nil
            line.views.forEach(addSubview)
            lines.append(line)
            applyScale(to: line)
        }
        for (index, line) in lines.enumerated() {
            guard index < suggestions.count else { line.views.forEach { $0.isHidden = true }; continue }
            let suggestion = suggestions[index], event = suggestion.event
            line.pair.set(misheard: event.misheard, correct: event.correct)
            // 長い語で末尾が省かれても、決める前に正しい語まで確かめられるよう全文を先頭に置く。根拠の時刻と発言も読める
            // 録音中の更新で同じ文を設定し直すと、ツールチップの表示待ちが振り出しに戻る。変わったときだけ設定する
            let tip = "\(event.misheard) → \(event.correct)\n\(suggestion.participant)の提案 · \(suggestion.evidenceLine)"
            if line.pair.toolTip != tip { line.pair.toolTip = tip }
            line.pair.setAccessibilityLabel("\(event.misheard)を\(event.correct)へ")
            line.status.stringValue = suggestion.label
            let buttons = editable && suggestion.decision == .pending
            line.pair.isHidden = false
            line.decisions.isHidden = !buttons
            line.status.isHidden = buttons
        }
        needsLayout = true
    }

    private func decide(_ index: Int, _ decision: AIReplacementSuggestion.Decision) {
        guard index < suggestions.count else { return }
        onDecide?(suggestions[index].event.eventID, decision)
    }

    /// 検証用に公開する
    func select(_ index: Int) {
        guard index < suggestions.count else { return }
        onSelect?(suggestions[index])
    }

    func setTextScale(_ scale: CGFloat) {
        guard textScale != scale else { return }
        textScale = scale
        heading.font = .systemFont(ofSize: 12 * scale)
        lines.forEach(applyScale)
        needsLayout = true
    }

    private func applyScale(to line: Line) {
        line.pair.scale = textScale
        line.status.font = .systemFont(ofSize: 12 * textScale)
    }

    private var headingHeight: CGFloat { 20 * textScale }
    private var lineHeight: CGFloat { 28 * textScale }
    /// カプセルを語の組の下へ回した行の高さ
    private var stackedLineHeight: CGFloat { 52 * textScale }
    /// 語の組に残す最小の幅。これより狭くなる行は、カプセルを語の組の下へ回す
    private var minimumPairWidth: CGFloat { 120 * textScale }

    /// カプセルに掛ける倍率。行の幅に収まらないときだけ、文字の倍率より小さくする。
    /// カプセルは押すための部品なので、読む文字より縮めてよい。議事録ペインと画像レーンを並べた狭い一覧では、
    /// 文字の倍率が100%でもはみ出すので、75%までは縮める
    private func capsuleScale(width: CGFloat) -> CGFloat {
        let available = width - leading
        var scale = textScale
        while scale > 0.75, AIDecisionCapsule.width(at: scale) > available { scale = max(0.75, scale - 0.05) }
        return scale
    }

    /// 狭いウィンドウで文字を拡大すると、カプセルと並べた語の組に幅が残らない。そのときはカプセルを下の行へ回す。
    /// 決めた後もカプセルを出していたときと同じに判定する。決めるたびに行の高さが変わり、書き起こしがずれないため
    private func stacks(_ line: Line, width: CGFloat) -> Bool {
        guard editable else { return false }
        let room = width - AIDecisionCapsule.width(at: capsuleScale(width: width)) - 12 * textScale - leading
        return room < min(line.pair.intrinsicContentSize.width - AIReplacementPair.inset * textScale * 2, minimumPairWidth)
    }
    func height(for width: CGFloat) -> CGFloat {
        guard !suggestions.isEmpty else { return 0 }
        return headingHeight + lines.prefix(suggestions.count).reduce(0) { $0 + (stacks($1, width: width) ? stackedLineHeight : lineHeight) }
    }

    override func layout() {
        super.layout()
        heading.frame = NSRect(x: leading, y: 0, width: max(0, bounds.width - leading), height: 18 * textScale)
        let capsuleScale = capsuleScale(width: bounds.width)
        var y = headingHeight
        for (index, line) in lines.enumerated() where index < suggestions.count {
            line.decisions.scale = capsuleScale
            defer { y += stacks(line, width: bounds.width) ? stackedLineHeight : lineHeight }
            var right = bounds.width
            let inset = AIReplacementPair.inset * textScale
            if stacks(line, width: bounds.width) {
                let pairX = leading - inset
                let width = min(max(0, bounds.width - pairX), line.pair.intrinsicContentSize.width)
                line.pair.frame = NSRect(x: pairX, y: y + 3 * textScale, width: width, height: 22 * textScale)
                // 語の組の下の行に、カプセルか決定を左寄せで置く
                let size = line.decisions.intrinsicContentSize
                line.decisions.frame = NSRect(x: leading, y: y + 27 * textScale, width: size.width, height: size.height)
                let statusWidth = min(ceil(line.status.intrinsicContentSize.width) + 4, max(0, bounds.width - leading))
                line.status.alignment = .left
                line.status.frame = NSRect(x: leading, y: y + 29 * textScale, width: statusWidth, height: 18 * textScale)
                continue
            }
            line.status.alignment = .right
            if !line.decisions.isHidden {
                let size = line.decisions.intrinsicContentSize
                line.decisions.frame = NSRect(x: right - size.width, y: y + (lineHeight - size.height) / 2,
                                              width: size.width, height: size.height)
                right -= size.width + 12 * textScale
            } else {
                let width = min(ceil(line.status.intrinsicContentSize.width) + 4, bounds.width / 3)
                line.status.frame = NSRect(x: right - width, y: y + 5 * textScale, width: width, height: 18 * textScale)
                right -= width + 12 * textScale
            }
            // 文字は見出しと同じ左端にそろえ、ホバーの陰はその外まで広げる
            let pairX = leading - inset
            let width = min(max(0, right - pairX), line.pair.intrinsicContentSize.width)
            line.pair.frame = NSRect(x: pairX, y: y + 3 * textScale, width: width, height: 22 * textScale)
        }
    }
}

/// 提案の「聞き違い → 正しい語」。2つの語を目立たせ、「→」は細字の薄墨にする。
/// 返事の行へ移れるときだけ、マウスを載せると陰と下線を出し、カーソルを手の形にする
final class AIReplacementPair: HoverButton {
    /// 陰を文字の外へ広げる幅
    static let inset: CGFloat = 6
    private(set) var text = ""
    private var misheard = "", correct = ""
    var scale: CGFloat = 1 { didSet { if oldValue != scale { invalidateIntrinsicContentSize(); needsDisplay = true } } }
    private let onClick: () -> Void
    /// 返事の行へ移れるか。移れない返事の下では、読むための文字として扱う
    var jumpsToReply = true {
        didSet {
            isEnabled = jumpsToReply
            setAccessibilityRole(jumpsToReply ? .button : .staticText)
        }
    }
    init(action: @escaping () -> Void) {
        onClick = action
        super.init(frame: .zero)
        title = ""; isBordered = false; target = self; self.action = #selector(pressed)
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func pressed() { onClick() }

    func set(misheard: String, correct: String) {
        guard misheard != self.misheard || correct != self.correct else { return }
        self.misheard = misheard; self.correct = correct
        text = "\(misheard) → \(correct)"
        invalidateIntrinsicContentSize(); needsDisplay = true
    }
    /// 押せない間も文字は薄くしない。読むための行なので
    func attributed(underline: Bool) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle(); paragraph.lineBreakMode = .byTruncatingTail
        var word: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13 * scale, weight: .semibold),
                                                   .foregroundColor: Washi.ink, .paragraphStyle: paragraph]
        if underline { word[.underlineStyle] = NSUnderlineStyle.single.rawValue; word[.underlineColor] = Washi.muted }
        let arrow: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13 * scale),
                                                    .foregroundColor: Washi.muted, .paragraphStyle: paragraph]
        let result = NSMutableAttributedString(string: misheard, attributes: word)
        result.append(NSAttributedString(string: " → ", attributes: arrow))
        result.append(NSAttributedString(string: correct, attributes: word))
        return result
    }
    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil(attributed(underline: false).size().width) + Self.inset * scale * 2, height: 22 * scale)
    }
    override func draw(_ dirtyRect: NSRect) {
        if isHovered {
            Washi.shade.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 4 * scale, yRadius: 4 * scale).fill()
        }
        let string = attributed(underline: isHovered)
        let height = ceil(string.size().height)
        let rect = NSRect(x: Self.inset * scale, y: (bounds.height - height) / 2,
                          width: max(0, bounds.width - Self.inset * scale * 2), height: height)
        string.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}

/// 1つの提案への3つの決定を1本のカプセルにまとめる。押した瞬間に決まり、選ばれた状態は持たない
final class AIDecisionCapsule: NSView {
    static let titles = ["登録", "この会議だけ", "却下"]
    /// 決める前に本文への効き目を確かめられるよう、ツールチップで言い切る
    static let tips = ["辞書へ書き、次の会議からも置き換える",
                       "辞書へは書かず、この会議だけ置き換えたままにする",
                       "この会議でも元の文字へ戻し、AIに同じ提案をさせない"]
    static let decisions: [AIReplacementSuggestion.Decision] = [.registered, .meetingOnly, .rejected]
    private(set) var segments: [AIDecisionSegment] = []
    /// 輪郭は区画の上に重ねて描く。区画のホバーの背景が輪郭を隠さないため
    private let outline = Outline()
    var scale: CGFloat = 1 {
        didSet {
            guard oldValue != scale else { return }
            segments.forEach { $0.font = .systemFont(ofSize: 12 * scale); $0.scale = scale }
            invalidateIntrinsicContentSize(); needsLayout = true
        }
    }
    override var isFlipped: Bool { true }

    private final class Outline: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func draw(_ dirtyRect: NSRect) {
            let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
            let path = NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2)
            Washi.muted.setStroke(); path.lineWidth = 1; path.stroke()
        }
    }

    init(decide: @escaping (AIReplacementSuggestion.Decision) -> Void) {
        super.init(frame: .zero)
        for (index, title) in Self.titles.enumerated() {
            let decision = Self.decisions[index]
            let segment = AIDecisionSegment(title, first: index == 0) { decide(decision) }
            segment.toolTip = Self.tips[index]
            addSubview(segment); segments.append(segment)
        }
        addSubview(outline)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var intrinsicContentSize: NSSize {
        NSSize(width: Self.width(at: scale), height: 22 * scale)
    }
    /// 倍率を掛けたときの幅。区画の幅は文字の幅に左右の余白10ptずつを足したもの
    static func width(at scale: CGFloat) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 12 * scale)
        return titles.reduce(0) { $0 + ceil(($1 as NSString).size(withAttributes: [.font: font]).width) + 20 * scale }
    }
    override func layout() {
        super.layout()
        var x: CGFloat = 0
        for segment in segments {
            segment.frame = NSRect(x: x, y: 0, width: segment.measuredWidth, height: bounds.height)
            x += segment.measuredWidth
        }
        outline.frame = bounds
    }
}

final class AIDecisionSegment: HoverButton {
    var callback: (() -> Void)?
    var scale: CGFloat = 1
    private let first: Bool
    init(_ title: String, first: Bool, action: @escaping () -> Void) {
        callback = action; self.first = first
        super.init(frame: .zero); self.title = title
        isBordered = false; font = .systemFont(ofSize: 12)
        target = self; self.action = #selector(pressed)
        // 決めると行が消え、次の提案が同じ位置へ詰まる。ダブルクリックの2回目で次の提案まで決めないよう、
        // 連続クリックの2回目以降を受けない。決定は取り消せない
        ignoresMultiClick = true
    }
    required init?(coder: NSCoder) { fatalError() }
    @objc private func pressed() { callback?() }
    override func mouseDown(with event: NSEvent) {
        guard event.clickCount <= 1 else { return }
        super.mouseDown(with: event)
    }
    var measuredWidth: CGFloat { ceil((title as NSString).size(withAttributes: [.font: font!]).width) + 20 * scale }
    override func draw(_ dirtyRect: NSRect) {
        // 両端の区画のホバーの背景を、カプセルの丸みの内側へ収める
        if let capsule = superview {
            let rect = convert(capsule.bounds, from: capsule).insetBy(dx: 0.5, dy: 0.5)
            NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).addClip()
        }
        if isHovered || (isEnabled && isHighlighted) { Washi.rule.withAlphaComponent(0.45).setFill(); bounds.fill() }
        if !first { Washi.rule.setFill(); NSRect(x: 0, y: 0, width: 1, height: bounds.height).fill() }
        let attributes: [NSAttributedString.Key: Any] = [.font: font!, .foregroundColor: Washi.ink]
        let size = (title as NSString).size(withAttributes: attributes)
        (title as NSString).draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2),
                                 withAttributes: attributes)
    }
}

/// フッターの「要判断」から開く、表示中の会議の未確定の提案の一覧。仕様は docs/replacement-dictionary.md の「提案の一覧」
///
/// 操作部なので文字の倍率を掛けない。行は返事の下の一覧と同じ部品で、決めると返事の下も同じに変わる。
/// 決めた提案は一覧から消える。0件になったら呼び出し側が閉じる。
@MainActor
final class AIReplacementPopover: NSObject {
    var onDecide: ((String, AIReplacementSuggestion.Decision) -> Void)? {
        get { list.onDecide }
        set { list.onDecide = newValue }
    }
    /// 行のクリック。提案が付いた返事の行の行ID
    var onSelect: ((String) -> Void)?
    let list = AIReplacementListView()
    private let popover = NSPopover()
    private let scroll = FittingScrollView()

    /// 開いている間にスクロールバーの形式が変わっても、一覧の幅を見える幅へ合わせ直す。「却下」を右端で切らないため
    private final class FittingScrollView: NSScrollView {
        override func tile() {
            super.tile()
            guard let document = documentView, document.frame.width != contentSize.width else { return }
            document.setFrameSize(NSSize(width: contentSize.width, height: document.frame.height))
        }
    }
    var isShown: Bool { popover.isShown }
    /// 「ハッシュアップ → ハッシュマップ」くらいの語の組を、決定のカプセルと並べて省かずに出せる幅
    static let width: CGFloat = 440
    static let maxListHeight: CGFloat = 360
    private static let inset: CGFloat = 14

    override init() {
        super.init()
        popover.behavior = .transient
        popover.animates = false
        let content = NSView(frame: NSRect(x: 0, y: 0, width: Self.width, height: 200))
        content.appearance = NSAppearance(named: .aqua)
        Washi.surface(content, color: Washi.paper)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = list
        content.addSubview(scroll)
        let controller = NSViewController()
        controller.view = content
        popover.contentViewController = controller
        list.onSelect = { [weak self] suggestion in
            self?.onSelect?(suggestion.event.requestID.uuidString + "/reply")
            self?.close()
        }
    }

    private var shown: (suggestions: [AIReplacementSuggestion], editable: Bool)?

    /// 提案と決めてよいかが変わったときだけ組み直す。録音中の更新のたびに組み直すと、ツールチップの表示待ちが戻る
    func update(_ suggestions: [AIReplacementSuggestion], editable: Bool) {
        if let shown, shown.suggestions == suggestions, shown.editable == editable { return }
        shown = (suggestions, editable)
        list.update(suggestions, editable: editable)
        // 語の組のホバーの陰は文字の左へはみ出すので、その分だけ一覧を左へ広げ、文字の左端を余白14ptにそろえる
        let outset = AIReplacementPair.inset
        let width = Self.width - Self.inset * 2 + outset
        let height = list.height(for: width)
        let visible = min(height, Self.maxListHeight)
        scroll.frame = NSRect(x: Self.inset - outset, y: Self.inset, width: width, height: visible)
        list.frame = NSRect(x: 0, y: 0, width: width, height: height)
        scroll.tile()
        // 常に出すスクロールバーの設定では、その幅だけ一覧を狭め、「却下」を右端で切らない
        list.setFrameSize(NSSize(width: scroll.contentSize.width, height: height))
        list.layoutSubtreeIfNeeded()
        let size = NSSize(width: Self.width, height: visible + Self.inset * 2)
        popover.contentSize = size
        popover.contentViewController?.view.setFrameSize(size)
        // 先頭の見出しから見せる。届いた順なので、新しい提案は下へ足される
        if !popover.isShown { list.scroll(.zero) }
    }

    func present(relativeTo rect: NSRect, of view: NSView) {
        popover.show(relativeTo: rect, of: view, preferredEdge: .maxY)
    }
    func close() { popover.close() }
}
