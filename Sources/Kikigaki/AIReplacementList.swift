import AppKit
import KikigakiCore

/// AIの行の下に並べる置換辞書の提案。仕様は docs/ai-participant.md の「置換辞書の提案」
///
/// 提案はその会議にだけ当たっている。「登録」で辞書ファイルへ書き、「却下」でその会議でも元の文字へ戻す。
/// 会話の参加者がみんなで読む行なので、文字には表示中の倍率を掛ける。
final class AIReplacementListView: NSView {
    override var isFlipped: Bool { true }
    var onDecide: ((String, AIReplacementSuggestion.Decision) -> Void)?
    private(set) var suggestions: [AIReplacementSuggestion] = []
    private var editable = false
    private var textScale: CGFloat = 1
    private let heading = Washi.label("辞書の提案", size: 12, color: Washi.muted)
    private var lines: [Line] = []

    private final class Line {
        let pair = Washi.label(size: 13)
        let time = Washi.label(size: 12, color: Washi.muted)
        let status = Washi.label(size: 12, color: Washi.muted)
        let register: AIActionButton
        let reject: AIActionButton
        init(register: @escaping () -> Void, reject: @escaping () -> Void) {
            self.register = AIActionButton("登録", size: 12, action: register)
            self.reject = AIActionButton("却下", size: 12, action: reject)
            pair.lineBreakMode = .byTruncatingTail
            time.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        }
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
                            reject: { [weak self] in self?.decide(index, .rejected) })
            line.views.forEach(addSubview)
            lines.append(line)
            applyScale(to: line)
        }
        for (index, line) in lines.enumerated() {
            guard index < suggestions.count else { line.views.forEach { $0.isHidden = true }; continue }
            let suggestion = suggestions[index], event = suggestion.event
            line.pair.stringValue = "\(event.misheard) → \(event.correct)"
            line.pair.toolTip = "\(suggestion.participant)の提案 · \(suggestion.evidenceLine)"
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
