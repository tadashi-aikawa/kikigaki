import AppKit
import KikigakiCore

/// AIの行の下に並べる置換辞書の提案。仕様は docs/ai-participant.md の「置換辞書の提案」
///
/// 提案はその会議にだけ当たっている。「登録」で辞書ファイルへ書き、「却下」でその会議でも元の文字へ戻す。
/// 会話の参加者がみんなで読む行なので、文字には表示中の倍率を掛ける。
final class AIReplacementListView: NSView {
    override var isFlipped: Bool { true }
    var onDecide: ((String, AIReplacementSuggestion.Decision) -> Void)?
    /// 行の「聞き違い → 正しい語」と時刻のクリック。フッターの一覧で、提案が付いた返事の行へ移るときだけ渡す
    var onSelect: ((AIReplacementSuggestion) -> Void)?
    var headingText: String {
        get { heading.stringValue }
        set { heading.stringValue = newValue }
    }
    private(set) var suggestions: [AIReplacementSuggestion] = []
    private var editable = false
    private var textScale: CGFloat = 1
    private let heading = Washi.label("辞書の提案", size: 12, color: Washi.muted)
    private var lines: [Line] = []

    private final class Line: NSObject {
        let pair = Washi.label(size: 13)
        let time = Washi.label(size: 12, color: Washi.muted)
        let status = Washi.label(size: 12, color: Washi.muted)
        let register: AIActionButton
        let reject: AIActionButton
        private let select: () -> Void
        init(register: @escaping () -> Void, reject: @escaping () -> Void, select: @escaping () -> Void) {
            self.register = AIActionButton("登録", size: 12, action: register)
            self.reject = AIActionButton("却下", size: 12, action: reject)
            self.select = select
            super.init()
            pair.lineBreakMode = .byTruncatingTail
            time.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
            for view in [pair, time] {
                view.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(clicked)))
            }
        }
        @objc private func clicked() { select() }
        var views: [NSView] { [pair, time, status, register, reject] }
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
            line.pair.stringValue + (line.status.isHidden ? " [登録][却下]" : " · " + line.status.stringValue)
        }
    }

    func update(_ suggestions: [AIReplacementSuggestion], editable: Bool) {
        self.suggestions = suggestions; self.editable = editable
        while lines.count < suggestions.count {
            let index = lines.count
            let line = Line(register: { [weak self] in self?.decide(index, .registered) },
                            reject: { [weak self] in self?.decide(index, .rejected) },
                            select: { [weak self] in self?.select(index) })
            line.views.forEach(addSubview)
            lines.append(line)
            applyScale(to: line)
        }
        for (index, line) in lines.enumerated() {
            guard index < suggestions.count else { line.views.forEach { $0.isHidden = true }; continue }
            let suggestion = suggestions[index], event = suggestion.event
            line.pair.stringValue = "\(event.misheard) → \(event.correct)"
            // 長い語で末尾が省かれても、「登録」の前に正しい語まで確かめられるよう全文を先頭に置く
            // 録音中の更新で同じ文を設定し直すと、ツールチップの表示待ちが振り出しに戻る。変わったときだけ設定する
            let tip = "\(event.misheard) → \(event.correct)\n\(suggestion.participant)の提案 · \(suggestion.evidenceLine)"
            if line.pair.toolTip != tip { line.pair.toolTip = tip }
            line.pair.setAccessibilityLabel("\(event.misheard)を\(event.correct)へ")
            line.time.stringValue = suggestion.evidenceTime
            line.status.stringValue = suggestion.label
            let buttons = editable && suggestion.decision == .pending
            line.pair.isHidden = false
            line.time.isHidden = line.time.stringValue.isEmpty
            line.register.isHidden = !buttons; line.reject.isHidden = !buttons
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
        line.pair.font = .systemFont(ofSize: 13 * textScale)
        line.time.font = .monospacedDigitSystemFont(ofSize: 12 * textScale, weight: .regular)
        line.status.font = .systemFont(ofSize: 12 * textScale)
        line.register.font = .systemFont(ofSize: 12 * textScale)
        line.reject.font = .systemFont(ofSize: 12 * textScale)
    }

    private var headingHeight: CGFloat { 20 * textScale }
    private var lineHeight: CGFloat { 28 * textScale }
    func height() -> CGFloat { suggestions.isEmpty ? 0 : headingHeight + lineHeight * CGFloat(suggestions.count) }

    override func layout() {
        super.layout()
        heading.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 18 * textScale)
        for (index, line) in lines.enumerated() where index < suggestions.count {
            let y = headingHeight + lineHeight * CGFloat(index)
            var right = bounds.width
            if !line.reject.isHidden {
                let width = line.reject.measuredWidth
                line.reject.frame = NSRect(x: right - width, y: y + 1, width: width, height: 24 * textScale)
                right -= width + 6
                let registerWidth = line.register.measuredWidth
                line.register.frame = NSRect(x: right - registerWidth, y: y + 1, width: registerWidth, height: 24 * textScale)
                right -= registerWidth + 10
            } else {
                let width = min(ceil(line.status.intrinsicContentSize.width) + 4, bounds.width / 3)
                line.status.frame = NSRect(x: right - width, y: y + 5, width: width, height: 18 * textScale)
                right -= width + 10
            }
            if !line.time.isHidden {
                let width = ceil(line.time.intrinsicContentSize.width) + 4
                line.time.frame = NSRect(x: right - width, y: y + 5, width: width, height: 18 * textScale)
                right -= width + 8
            }
            line.pair.frame = NSRect(x: 0, y: y + 4, width: max(0, right), height: 20 * textScale)
        }
    }
}

/// フッターの「辞書」から開く、表示中の会議の提案の一覧。仕様は docs/replacement-dictionary.md の「提案の一覧」
///
/// 操作部なので文字の倍率を掛けない。行は返事の下の一覧と同じ部品で、決めると返事の下も同じに変わる。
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
    /// カタカナの長い語の組でも「聞き違い → 正しい語」を省かずに読める幅
    static let width: CGFloat = 460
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
        let registered = suggestions.filter { $0.decision == .registered }.count
        list.headingText = "辞書の提案 \(suggestions.count)件" + (registered == 0 ? "" : " · 辞書に登録 \(registered)件")
        list.update(suggestions, editable: editable)
        let width = Self.width - Self.inset * 2
        let height = list.height()
        let visible = min(height, Self.maxListHeight)
        scroll.frame = NSRect(x: Self.inset, y: Self.inset, width: width, height: visible)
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
