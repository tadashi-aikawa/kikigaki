import AppKit
import KikigakiCore

/// 提案ごとの、辞書へ登録する部分。返事の下の一覧と「要判断」の一覧が同じ範囲を出す。
/// 人がドラッグで直した範囲は、録音中の更新で初期値へ戻さない。会議の記録には残さない
@MainActor
final class AIReplacementSelections {
    struct Entry {
        let alignment: ReplacementAlignment
        var selection: ReplacementAlignment.Selection
        var pair: ReplacementPair { alignment.pair(for: selection) }
    }
    private var entries: [String: Entry] = [:]
    private let lists = NSHashTable<AIReplacementListView>.weakObjects()

    /// 初期値は提案したAIが選んだ部分。選んでいなければ提案の全体
    func entry(for event: AIReplacementEvent) -> Entry {
        if let entry = entries[event.eventID] { return entry }
        let alignment = ReplacementAlignment(event.pair)
        let entry = Entry(alignment: alignment, selection: event.part.flatMap(alignment.selection(for:)) ?? alignment.whole)
        entries[event.eventID] = entry
        return entry
    }
    func select(_ selection: ReplacementAlignment.Selection, for event: AIReplacementEvent) {
        var entry = entry(for: event)
        guard entry.selection != selection else { return }
        entry.selection = selection
        entries[event.eventID] = entry
        lists.allObjects.forEach { $0.refreshParts() }
    }
    func add(_ list: AIReplacementListView) { lists.add(list) }
    func remove(_ list: AIReplacementListView) { lists.remove(list) }
}

/// AIの行の下に並べる置換辞書の提案。仕様は docs/ai-participant.md の「置換辞書の提案」
///
/// 提案はその会議にだけ当たっている。「登録」で辞書ファイルへ書き、「この会議だけ」で辞書へ書かずにそのまま残し、
/// 「却下」でその会議でも元の文字へ戻す。
/// 会話の参加者がみんなで読む行なので、文字には表示中の倍率を掛ける。
/// 1件は変更前と変更後の2行で、語は省かずに折り返す。決める前に何へ置き換わるのかを必ず読めるようにするため
final class AIReplacementListView: NSView {
    override var isFlipped: Bool { true }
    /// イベントIDと決定と、提案のうち登録する部分
    var onDecide: ((String, AIReplacementSuggestion.Decision, ReplacementPair) -> Void)?
    /// 2行のクリック。フッターの一覧で、提案が付いた返事の行へ移るときだけ渡す
    var onSelect: ((AIReplacementSuggestion) -> Void)? {
        didSet { lines.forEach { $0.pair.jumpsToReply = onSelect != nil }; refreshParts() }
    }
    /// 2行の右クリックの「語を打ち直して登録…」。提案と、いま選んでいる部分を渡す
    var onRetype: ((AIReplacementSuggestion, ReplacementPair) -> Void)?
    /// 登録する部分。同じ会議を出すほかの一覧と共有する
    var selections = AIReplacementSelections() {
        didSet {
            guard oldValue !== selections else { return }
            oldValue.remove(self); selections.add(self); refreshParts()
        }
    }
    /// 検証用
    var headingTitle: String { heading.title }
    /// 見出しを一覧の中に出すか。フッターの一覧は見出しをスクロールの外へ固定するので出さない
    var showsHeading = true {
        didSet { heading.isHidden = !showsHeading; needsLayout = true }
    }
    private(set) var suggestions: [AIReplacementSuggestion] = []
    private var editable = false
    private var textScale: CGFloat = 1
    /// アイコンはフッターの「要判断」と同じ形にし、2か所が同じものだと分かるようにする
    private let heading = AIAttachmentHeading(symbol: "character.book.closed", title: "辞書の提案")
    private var lines: [Line] = []
    /// 件と件の間の罫の位置
    private var rules: [CGFloat] = []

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
        selections.add(self)
        addSubview(heading)
        // 提案の行は語だけを読むので、見出しは別の要素として読ませ、何の一覧かを分かるようにする
        heading.setAccessibilityElement(true)
        heading.setAccessibilityRole(.staticText)
        heading.setAccessibilityLabel(heading.title)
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
    /// 検証用。行ごとの変更前と変更後の2行
    var pairViews: [AIReplacementPair] { lines.prefix(suggestions.count).map(\.pair) }
    /// 検証用。行ごとの決定の文字
    var statusViews: [NSTextField] { lines.prefix(suggestions.count).map(\.status) }

    func update(_ suggestions: [AIReplacementSuggestion], editable: Bool) {
        self.suggestions = suggestions; self.editable = editable
        while lines.count < suggestions.count {
            let index = lines.count
            let line = Line(decide: { [weak self] in self?.decide(index, $0) }, select: { [weak self] in self?.select(index) })
            line.pair.jumpsToReply = onSelect != nil
            line.pair.onSelectPart = { [weak self] selection in
                guard let self, index < self.suggestions.count else { return }
                self.selections.select(selection, for: self.suggestions[index].event)
            }
            line.pair.onRetype = { [weak self] in
                guard let self, index < self.suggestions.count else { return }
                self.onRetype?(self.suggestions[index], self.selections.entry(for: self.suggestions[index].event).pair)
            }
            line.views.forEach(addSubview)
            lines.append(line)
            applyScale(to: line)
        }
        for (index, line) in lines.enumerated() {
            guard index < suggestions.count else { line.views.forEach { $0.isHidden = true }; continue }
            let suggestion = suggestions[index]
            let buttons = editable && suggestion.decision == .pending
            line.pair.set(suggestion.event.pair)
            line.pair.decided = suggestion.decision != .pending
            line.pair.choosesPart = buttons
            line.status.stringValue = suggestion.label
            line.pair.isHidden = false
            line.decisions.isHidden = !buttons
            line.status.isHidden = buttons
        }
        refreshParts()
        needsLayout = true
    }

    /// 登録する部分と、それを読むツールチップと読み上げを合わせる
    fileprivate func refreshParts() {
        for (line, suggestion) in zip(lines, suggestions) {
            let event = suggestion.event, entry = selections.entry(for: event)
            line.pair.setPart(entry.selection, of: entry.alignment)
            // 根拠の時刻と発言を読める。録音中の更新で同じ文を設定し直すと、ツールチップの表示待ちが振り出しに戻る。
            // 変わったときだけ設定する
            var tip = "\(suggestion.participant)の提案 · \(suggestion.evidenceLine)"
            var label = "\(event.misheard)を\(event.correct)へ"
            if line.pair.choosesPart {
                tip += "\nドラッグで登録する部分を選び直す" + (onSelect == nil ? "" : "。クリックで返事の行へ移る")
                label += "、登録する部分は\(entry.pair.misheard)を\(entry.pair.correct)へ"
            } else if let registered = suggestion.registeredPair {
                tip += "\n辞書に登録した組: \(registered.text)"
            }
            if line.pair.toolTip != tip { line.pair.toolTip = tip }
            line.pair.setAccessibilityLabel(label)
            let registerTip = AIDecisionCapsule.registerTip(entry.pair)
            if let register = line.decisions.segments.first, register.toolTip != registerTip { register.toolTip = registerTip }
        }
    }

    private func decide(_ index: Int, _ decision: AIReplacementSuggestion.Decision) {
        guard index < suggestions.count else { return }
        let event = suggestions[index].event
        onDecide?(event.eventID, decision, selections.entry(for: event).pair)
    }

    /// 検証用に公開する
    func select(_ index: Int) {
        guard index < suggestions.count else { return }
        onSelect?(suggestions[index])
    }

    func setTextScale(_ scale: CGFloat) {
        guard textScale != scale else { return }
        textScale = scale
        heading.textScale = scale
        lines.forEach(applyScale)
        needsLayout = true
    }

    private func applyScale(to line: Line) {
        line.pair.scale = textScale
        line.status.font = .systemFont(ofSize: 12 * textScale)
    }

    private var headingHeight: CGFloat { showsHeading ? 22 * textScale : 0 }
    /// 1件の上下の余白
    private var padding: CGFloat { 5 * textScale }
    /// 2行とカプセルの間
    private var gap: CGFloat { 12 * textScale }
    /// 2行の欄にこれだけ残せないときは、カプセルか決定を2行の下へ回す
    private var minimumTextWidth: CGFloat { 220 * textScale }

    /// カプセルに掛ける倍率。行の幅に収まらないときだけ、文字の倍率より小さくする。
    /// カプセルは押すための部品なので、読む文字より縮めてよい。議事録ペインと画像レーンを並べた狭い一覧では、
    /// 文字の倍率が100%でもはみ出すので、75%までは縮める
    private func capsuleScale(width: CGFloat) -> CGFloat {
        var scale = textScale
        while scale > 0.75, AIDecisionCapsule.width(at: scale) > width { scale = max(0.75, scale - 0.05) }
        return scale
    }

    /// 1件の置き方。カプセルか決定を、2行の右に置くか下に置くか
    private struct Placement {
        var below: Bool
        var textWidth: CGFloat
        var slotHeight: CGFloat
        var textHeight: CGFloat
        var height: CGFloat
    }

    /// 決められる一覧では、決めた後もカプセルを出していたときと同じ置き方にする。
    /// 決めるたびに2行の折り返しや行の高さが変わり、書き起こしがずれないため
    private func placement(_ line: Line, width: CGFloat, capsuleScale: CGFloat) -> Placement {
        let slotWidth = editable ? AIDecisionCapsule.width(at: capsuleScale)
            : ceil(line.status.intrinsicContentSize.width) + 4
        let slotHeight = editable ? 22 * capsuleScale : 18 * textScale
        let below = width - slotWidth - gap < minimumTextWidth
        let textWidth = below ? width : width - slotWidth - gap
        let textHeight = line.pair.height(for: textWidth)
        let content = below ? textHeight + 6 * textScale + slotHeight : max(textHeight, slotHeight)
        return Placement(below: below, textWidth: textWidth, slotHeight: slotHeight,
                         textHeight: textHeight, height: padding * 2 + content)
    }

    func height(for width: CGFloat) -> CGFloat {
        guard !suggestions.isEmpty else { return 0 }
        let capsuleScale = capsuleScale(width: width)
        return headingHeight + lines.prefix(suggestions.count).reduce(0) {
            $0 + placement($1, width: width, capsuleScale: capsuleScale).height
        }
    }

    override func layout() {
        super.layout()
        heading.frame = NSRect(x: 0, y: 0, width: bounds.width, height: AIAttachmentHeading.height * textScale)
        let width = bounds.width
        let capsuleScale = capsuleScale(width: width)
        var y = headingHeight
        rules = []
        for (index, line) in lines.enumerated() where index < suggestions.count {
            if index > 0 { rules.append(y) }
            line.decisions.scale = capsuleScale
            let place = placement(line, width: width, capsuleScale: capsuleScale)
            defer { y += place.height }
            let top = y + padding
            let statusHeight = 18 * textScale
            let statusWidth = min(ceil(line.status.intrinsicContentSize.width) + 4, width)
            let capsule = line.decisions.intrinsicContentSize
            if place.below {
                line.pair.frame = NSRect(x: 0, y: top, width: place.textWidth, height: place.textHeight)
                // 2行の下に、カプセルか決定を右寄せで置く
                let slotTop = top + place.textHeight + 6 * textScale
                line.decisions.frame = NSRect(x: width - capsule.width, y: slotTop, width: capsule.width, height: capsule.height)
                line.status.frame = NSRect(x: width - statusWidth, y: slotTop + (place.slotHeight - statusHeight) / 2,
                                           width: statusWidth, height: statusHeight)
                continue
            }
            // 2行の右に、カプセルか決定を上下の中央で置く
            let block = max(place.textHeight, place.slotHeight)
            line.pair.frame = NSRect(x: 0, y: top + (block - place.textHeight) / 2, width: place.textWidth, height: place.textHeight)
            line.decisions.frame = NSRect(x: width - capsule.width, y: top + (block - capsule.height) / 2,
                                          width: capsule.width, height: capsule.height)
            line.status.frame = NSRect(x: width - statusWidth, y: top + (block - statusHeight) / 2,
                                       width: statusWidth, height: statusHeight)
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        Washi.rule.setFill()
        for y in rules { NSRect(x: 0, y: y, width: bounds.width, height: 1).fill() }
    }
}

/// 提案の変更前と変更後を、diffのように「−」「+」の2行で出す。語は省かずに折り返す。
/// 未確定の間だけ、変更前を朱の、変更後を青緑のごく薄い背景にする。色の付いた行だけがまだ決めていない提案になる。
/// 決められる間は、辞書へ登録する部分だけを濃くし、ドラッグで選び直せる。片方の行で選ぶと、もう片方も同じ範囲になる。
/// 返事の行へ移れるときだけ、マウスを載せると陰を出す
final class AIReplacementPair: HoverButton {
    override var isFlipped: Bool { true }
    var text: String { pair.text }
    private var pair = ReplacementPair(misheard: "", correct: "")
    private var words: ReplacementAlignment?
    private(set) var selection: ReplacementAlignment.Selection?
    /// 登録する部分を選び直せるか。まだ決めていない提案を、決められる一覧に出しているとき
    var choosesPart = false {
        didSet {
            guard oldValue != choosesPart else { return }
            drag = nil; needsDisplay = true
            window?.invalidateCursorRects(for: self)
        }
    }
    var onSelectPart: ((ReplacementAlignment.Selection) -> Void)?
    var onRetype: (() -> Void)?
    private struct Drag {
        let side: ReplacementAlignment.Side
        let origin: NSPoint
        /// 押した位置に最も近い書記素の境目
        let anchor: Int
        var moved = false
    }
    private var drag: Drag?
    var scale: CGFloat = 1 { didSet { if oldValue != scale { needsDisplay = true } } }
    /// 決めた後は背景の色を外し、変更後の語も細字にする
    var decided = false { didSet { if oldValue != decided { needsDisplay = true } } }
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

    func set(_ pair: ReplacementPair) {
        guard pair != self.pair else { return }
        self.pair = pair
        // 行の部品は使い回す。別の提案に替わったら、前の提案の範囲とドラッグを持ち越さない
        words = nil; selection = nil; drag = nil
        needsDisplay = true
    }
    func setPart(_ part: ReplacementAlignment.Selection, of words: ReplacementAlignment) {
        self.words = words
        guard part != selection else { return }
        selection = part
        needsDisplay = true
    }

    /// 「−」「+」の欄の幅
    private var markWidth: CGFloat { 16 * scale }
    private var wordLeft: CGFloat { markWidth + 2 * scale }
    private var wordRight: CGFloat { 6 * scale }
    private var lineHeight: CGFloat { 20 * scale }
    /// 2行の間
    private static let gap: CGFloat = 1

    private func string(_ side: ReplacementAlignment.Side) -> String { side == .misheard ? pair.misheard : pair.correct }

    /// 押せない間も文字は薄くしない。読むための行なので。
    /// 選べる間は、登録する部分だけを墨にし、正しい語は太字にもする
    private func attributed(_ side: ReplacementAlignment.Side) -> NSMutableAttributedString {
        let string = string(side), after = side == .correct
        let regular = NSFont.systemFont(ofSize: 13 * scale), semibold = NSFont.systemFont(ofSize: 13 * scale, weight: .semibold)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byClipping
        paragraph.minimumLineHeight = lineHeight; paragraph.maximumLineHeight = lineHeight
        let part = partRange(side)
        let value = NSMutableAttributedString(string: string, attributes: [
            .font: after && !decided && part == nil ? semibold : regular,
            .foregroundColor: !after ? Washi.muted : part == nil ? Washi.ink : Washi.tentative, .paragraphStyle: paragraph])
        if let part { value.addAttributes([.font: after ? semibold : regular, .foregroundColor: Washi.ink], range: part) }
        return value
    }

    /// 折り返した各行の、UTF-16の範囲。語の境目で折り返し、1語が欄に収まらないときは語の途中でも折り返す。
    /// 正しい語は、いつも全体を太字にした幅で決める。登録する部分を選び直しても決めた後も、折り返しと行の高さを変えないため
    private func lines(_ side: ReplacementAlignment.Side, width: CGFloat) -> [NSRange] {
        let string = string(side) as NSString
        let font = NSFont.systemFont(ofSize: 13 * scale, weight: side == .correct ? .semibold : .regular)
        let setter = CTTypesetterCreateWithAttributedString(NSAttributedString(string: string as String, attributes: [.font: font]))
        let available = Double(max(1, width - wordLeft - wordRight))
        var lines: [NSRange] = []
        var start = 0
        while start < string.length {
            // 欄が1文字より狭くても、書記素の途中では切らずに進める
            let least = NSMaxRange(string.rangeOfComposedCharacterSequence(at: start)) - start
            let count = max(least, CTTypesetterSuggestLineBreak(setter, start, available))
            lines.append(NSRange(location: start, length: count))
            start += count
        }
        return lines.isEmpty ? [NSRange(location: 0, length: 0)] : lines
    }
    private func rects(for width: CGFloat) -> (before: NSRect, after: NSRect) {
        let before = NSRect(x: 0, y: 0, width: width, height: CGFloat(lines(.misheard, width: width).count) * lineHeight)
        return (before, NSRect(x: 0, y: before.maxY + Self.gap, width: width,
                               height: CGFloat(lines(.correct, width: width).count) * lineHeight))
    }
    func height(for width: CGFloat) -> CGFloat { rects(for: width).after.maxY }
    /// 検証用。変更前と変更後が、その幅で何行に折り返されるか
    func lineCounts(for width: CGFloat) -> (before: Int, after: Int) {
        (lines(.misheard, width: width).count, lines(.correct, width: width).count)
    }

    /// 登録する部分のUTF-16の範囲。選べない間はnil
    private func partRange(_ side: ReplacementAlignment.Side) -> NSRange? {
        guard choosesPart, let selection else { return nil }
        let offsets = Self.offsets(string(side)), range = selection[side]
        guard range.upperBound < offsets.count else { return nil }
        return NSRange(location: offsets[range.lowerBound], length: offsets[range.upperBound] - offsets[range.lowerBound])
    }
    /// 書記素の境目ごとのUTF-16の位置。先頭の0から末尾まで
    private static func offsets(_ string: String) -> [Int] {
        string.reduce(into: [0]) { $0.append($0[$0.count - 1] + $1.utf16.count) }
    }

    /// 折り返した各行のうち、登録する部分の矩形
    private func partRects(_ side: ReplacementAlignment.Side, in rect: NSRect) -> [NSRect] {
        guard let part = partRange(side) else { return [] }
        let text = attributed(side)
        return lines(side, width: rect.width).enumerated().compactMap { index, line in
            guard let range = part.intersection(line), range.length > 0 else { return nil }
            let typeset = CTLineCreateWithAttributedString(text.attributedSubstring(from: line))
            let left = CTLineGetOffsetForStringIndex(typeset, range.location - line.location, nil)
            let right = CTLineGetOffsetForStringIndex(typeset, NSMaxRange(range) - line.location, nil)
            return NSRect(x: wordLeft + left - scale, y: rect.minY + CGFloat(index) * lineHeight,
                          width: right - left + 2 * scale, height: lineHeight)
        }
    }
    /// 検証用。登録する部分の、変更前と変更後の矩形
    var partRects: (before: [NSRect], after: [NSRect]) {
        let rects = rects(for: bounds.width)
        return (partRects(.misheard, in: rects.before), partRects(.correct, in: rects.after))
    }

    /// 点に最も近い書記素の境目。行の外の点は、その側の端の行と端の文字に寄せる
    private func boundary(at point: NSPoint, _ side: ReplacementAlignment.Side) -> Int {
        let rects = rects(for: bounds.width), rect = side == .misheard ? rects.before : rects.after
        let lines = lines(side, width: bounds.width)
        let line = lines[min(max(Int(((point.y - rect.minY) / lineHeight).rounded(.down)), 0), lines.count - 1)]
        let typeset = CTLineCreateWithAttributedString(attributed(side).attributedSubstring(from: line))
        let found = CTLineGetStringIndexForPosition(typeset, CGPoint(x: point.x - wordLeft, y: 0))
        let position = line.location + min(max(found, 0), line.length)
        let offsets = Self.offsets(string(side))
        return offsets.indices.min { abs(offsets[$0] - position) < abs(offsets[$1] - position) } ?? 0
    }

    // 選べる間は、NSButtonの押下の追跡を使わない。ドラッグは登録する部分の選び直し、動かさずに離せばクリックとして扱う
    override func mouseDown(with event: NSEvent) {
        guard choosesPart else { return super.mouseDown(with: event) }
        if event.modifierFlags.contains(.control), let menu = menu(for: event) {
            return NSMenu.popUpContextMenu(menu, with: event, for: self)
        }
        let point = convert(event.locationInWindow, from: nil)
        let side: ReplacementAlignment.Side = point.y < rects(for: bounds.width).after.minY ? .misheard : .correct
        drag = Drag(side: side, origin: point, anchor: boundary(at: point, side))
    }
    override func mouseDragged(with event: NSEvent) {
        guard drag != nil else { return super.mouseDragged(with: event) }
        extendDrag(to: event)
    }
    private func extendDrag(to event: NSEvent) {
        guard let drag else { return }
        let point = convert(event.locationInWindow, from: nil)
        // クリックのつもりの手ぶれで選び直さない
        guard drag.moved || hypot(point.x - drag.origin.x, point.y - drag.origin.y) >= 4 else { return }
        self.drag?.moved = true
        let head = boundary(at: point, drag.side)
        guard let part = words?.selection(dragging: drag.side, over: min(head, drag.anchor)..<max(head, drag.anchor)),
              part != selection else { return }
        onSelectPart?(part)
    }
    override func mouseUp(with event: NSEvent) {
        guard drag != nil else { return super.mouseUp(with: event) }
        // 素早く動かすと、最後の移動は離した位置でしか届かない
        extendDrag(to: event)
        let moved = drag?.moved ?? true
        drag = nil
        if !moved, isEnabled { pressed() }
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        guard choosesPart else { return super.menu(for: event) }
        let menu = NSMenu()
        menu.addItem(withTitle: "語を打ち直して登録…", action: #selector(retypePressed), keyEquivalent: "").target = self
        return menu
    }
    @objc private func retypePressed() { onRetype?() }

    override var interactionCursor: NSCursor { choosesPart ? .iBeam : super.interactionCursor }
    override func resetCursorRects() {
        guard choosesPart else { return super.resetCursorRects() }
        // 返事の行へ移れない一覧では押せないが、ドラッグはできる
        discardCursorRects()
        let rect = bounds.intersection(visibleRect)
        if !rect.isEmpty && !rect.isNull { addCursorRect(rect, cursor: .iBeam) }
    }

    override func draw(_ dirtyRect: NSRect) {
        let (before, after) = rects(for: bounds.width)
        if isHovered {
            Washi.shade.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 3, yRadius: 3).fill()
        }
        if !decided {
            Washi.replacementBefore.setFill(); NSBezierPath(roundedRect: before, xRadius: 3, yRadius: 3).fill()
            Washi.replacementAfter.setFill(); NSBezierPath(roundedRect: after, xRadius: 3, yRadius: 3).fill()
        }
        for (side, rect, color) in [(ReplacementAlignment.Side.misheard, before, Washi.replacementBeforePart),
                                    (.correct, after, Washi.replacementAfterPart)] {
            color.setFill()
            partRects(side, in: rect).forEach { NSBezierPath(roundedRect: $0, xRadius: 2, yRadius: 2).fill() }
        }
        draw("−", .misheard, in: before, mark: decided ? Washi.muted : Washi.red)
        draw("+", .correct, in: after, mark: decided ? Washi.muted : Washi.replacementAfterMark)
    }
    private func draw(_ sign: String, _ side: ReplacementAlignment.Side, in rect: NSRect, mark: NSColor) {
        let attributes: [NSAttributedString.Key: Any] = [.font: Washi.monospacedFont(ofSize: 12 * scale),
                                                         .foregroundColor: mark]
        let size = (sign as NSString).size(withAttributes: attributes)
        (sign as NSString).draw(at: NSPoint(x: (markWidth - size.width) / 2, y: rect.minY + (lineHeight - size.height) / 2),
                                withAttributes: attributes)
        let text = attributed(side)
        // 行の高さを広げた分の余白は文字の上にだけ付く。濃い部分の中で文字が下へ寄って見えるので、半分を下へ回す
        let font = NSFont.systemFont(ofSize: 13 * scale)
        let lift = (lineHeight - (font.ascender - font.descender)) / 2
        for (index, line) in lines(side, width: rect.width).enumerated() {
            text.attributedSubstring(from: line).draw(
                with: NSRect(x: wordLeft, y: rect.minY + CGFloat(index) * lineHeight - lift, width: rect.width, height: lineHeight),
                options: [.usesLineFragmentOrigin])
        }
    }
}

/// 1つの提案への3つの決定を1本のカプセルにまとめる。押した瞬間に決まり、選ばれた状態は持たない。
/// 一覧の見出しの「すべてこの会議だけ」も、決める操作だと分かるよう同じ輪郭の1区画で出す
final class AIDecisionCapsule: NSView {
    static let titles = ["登録", "この会議だけ", "却下"]
    /// 決める前に本文への効き目を確かめられるよう、ツールチップで言い切る。
    /// 「登録」は、選んだ部分に合わせて一覧が `registerTip` へ差し替える
    static func registerTip(_ pair: ReplacementPair) -> String { "「\(pair.text)」を辞書へ書き、次の会議からも置き換える" }
    static let tips = ["辞書へ書き、次の会議からも置き換える",
                       "辞書へは書かず、この会議だけ置き換えたままにする",
                       "この会議でも元の文字へ戻し、AIに同じ提案をさせない"]
    static let decisions: [AIReplacementSuggestion.Decision] = [.registered, .meetingOnly, .rejected]
    private(set) var segments: [AIDecisionSegment] = []
    private let titles: [String]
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

    convenience init(decide: @escaping (AIReplacementSuggestion.Decision) -> Void) {
        self.init(Self.titles.indices.map { index in
            (Self.titles[index], Self.tips[index], { decide(Self.decisions[index]) })
        })
    }
    init(_ items: [(title: String, tip: String, action: () -> Void)]) {
        titles = items.map(\.title)
        super.init(frame: .zero)
        for (index, item) in items.enumerated() {
            let segment = AIDecisionSegment(item.title, first: index == 0, action: item.action)
            segment.toolTip = item.tip
            addSubview(segment); segments.append(segment)
        }
        addSubview(outline)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var intrinsicContentSize: NSSize {
        NSSize(width: Self.width(of: titles, at: scale), height: 22 * scale)
    }
    /// 3つの決定のカプセルの、倍率を掛けたときの幅
    static func width(at scale: CGFloat) -> CGFloat { width(of: titles, at: scale) }
    /// 区画の幅は文字の幅に左右の余白10ptずつを足したもの
    static func width(of titles: [String], at scale: CGFloat) -> CGFloat {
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
    var onDecide: ((String, AIReplacementSuggestion.Decision, ReplacementPair) -> Void)? {
        get { list.onDecide }
        set { list.onDecide = newValue }
    }
    /// 行の右クリックの「語を打ち直して登録…」。シートを出すので、一覧は閉じてから渡す
    var onRetype: ((AIReplacementSuggestion, ReplacementPair) -> Void)?
    /// 見出しの「すべてこの会議だけ」。クリックした時点で一覧に並んでいた提案のイベントIDを渡す。スクロールで隠れた行も含む。
    /// その後に届いた提案は巻き込まない。確認は挟まない。本文への当たり方は未確定と変わらないため
    var onDecideAll: (([String]) -> Void)?
    /// 行のクリック。提案が付いた返事の行の行ID
    var onSelect: ((String) -> Void)?
    let list = AIReplacementListView()
    /// 見出し。一覧のスクロールの外に固定し、件数が多くても「すべてこの会議だけ」を常に見せる
    let heading = Washi.label("辞書の提案", size: 12, color: Washi.muted)
    private(set) lazy var decideAll = AIDecisionCapsule([(Self.decideAllTitle, Self.decideAllTip, { [weak self] in
        self?.decideAllPressed()
    })])
    static let decideAllTitle = "すべてこの会議だけ"
    static let decideAllTip = "一覧の提案をすべて、辞書へは書かず、この会議だけ置き換えたままにする"
    private let popover = NSPopover()
    private let scroll = FittingScrollView()

    /// 開いている間にスクロールバーの形式が変わっても、一覧の幅と高さを合わせ直す。「却下」を右端で切らず、
    /// 狭まって増えた折り返しの分も末尾までスクロールできるようにするため
    private final class FittingScrollView: NSScrollView {
        var heightFor: ((CGFloat) -> CGFloat)?
        /// 一覧の大きさを合わせ直したとき。ポップオーバーの高さも合わせる
        var onDocumentResize: (() -> Void)?
        /// 一覧の幅。常に出すスクロールバーの設定では、スクロールバーが隠れている間もその幅を空ける。
        /// 提案が減ってスクロールバーが消えても、残りの行のカプセルが横へ動かないため
        var documentWidth: CGFloat {
            bounds.width - (scrollerStyle == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0)
        }
        override func tile() {
            super.tile()
            guard let document = documentView else { return }
            let width = documentWidth
            let size = NSSize(width: width, height: heightFor?(width) ?? document.frame.height)
            guard document.frame.size != size else { return }
            document.setFrameSize(size)
            onDocumentResize?()
        }
    }
    var isShown: Bool { popover.isShown }
    /// 幅は固定する。長い語は2行の中で折り返すので、広げなくても読める。決めた行が消えても幅が変わらず、
    /// 残りの行のカプセルが横へ動かない
    static let width: CGFloat = 480
    static let maxListHeight: CGFloat = 360
    private static let inset: CGFloat = 14
    /// 見出しの高さと、見出しと一覧の間
    private static let headingHeight: CGFloat = 22
    private static let headingGap: CGFloat = 4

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
        scroll.heightFor = { [weak list] in list?.height(for: $0) ?? 0 }
        scroll.onDocumentResize = { [weak self] in self?.fitHeight() }
        content.addSubview(scroll)
        list.showsHeading = false
        content.addSubview(heading)
        content.addSubview(decideAll)
        let controller = NSViewController()
        controller.view = content
        popover.contentViewController = controller
        list.onSelect = { [weak self] suggestion in
            self?.onSelect?(suggestion.event.requestID.uuidString + "/reply")
            self?.close()
        }
        list.onRetype = { [weak self] suggestion, pair in
            self?.close()
            self?.onRetype?(suggestion, pair)
        }
    }

    private var shown: (suggestions: [AIReplacementSuggestion], editable: Bool)?

    /// 提案と決めてよいかが変わったときだけ組み直す。録音中の更新のたびに組み直すと、ツールチップの表示待ちが戻る
    func update(_ suggestions: [AIReplacementSuggestion], editable: Bool) {
        if let shown, shown.suggestions == suggestions, shown.editable == editable { return }
        shown = (suggestions, editable)
        list.update(suggestions, editable: editable)
        decideAll.isHidden = !editable
        // 読み上げは押せる区画に付ける。VoiceOverがフォーカスするのは区画のボタン
        decideAll.segments.first?.setAccessibilityLabel("未確定の辞書の提案 \(suggestions.count)件をすべてこの会議だけにする")
        let width = Self.width - Self.inset * 2
        // 常に出すスクロールバーの設定では、その幅だけ一覧を狭めてから高さを測る。折り返しが変わるため
        scroll.frame = NSRect(x: Self.inset, y: Self.inset, width: width, height: Self.maxListHeight)
        let listWidth = scroll.documentWidth
        list.frame = NSRect(x: 0, y: 0, width: listWidth, height: list.height(for: listWidth))
        fitHeight()
        scroll.tile()
        list.layoutSubtreeIfNeeded()
        // 先頭の見出しから見せる。届いた順なので、新しい提案は下へ足される
        if !popover.isShown { list.scroll(.zero) }
    }

    /// 見える高さを一覧の高さに合わせる。360ptを超える分はスクロールにする。
    /// 開いている間にスクロールバーの形式が変わり、折り返しで一覧の高さが変わったときも合わせ直す
    private func fitHeight() {
        let visible = min(list.frame.height, Self.maxListHeight)
        let size = NSSize(width: Self.width, height: visible + Self.headingHeight + Self.headingGap + Self.inset * 2)
        let width = Self.width - Self.inset * 2
        // 見出しは一覧の上に固定する。内容のビューは下から積む座標
        let top = Self.inset + visible + Self.headingGap
        heading.frame = NSRect(x: Self.inset, y: top + (Self.headingHeight - 18) / 2, width: width / 2, height: 18)
        // 右端は行のカプセルの右端にそろえる。常に出すスクロールバーの設定では、その幅だけ一覧が狭い
        let button = decideAll.intrinsicContentSize
        let right = Self.inset + min(width, scroll.documentWidth)
        decideAll.frame = NSRect(x: right - button.width, y: top + (Self.headingHeight - button.height) / 2,
                                 width: button.width, height: button.height)
        guard scroll.frame.height != visible || popover.contentSize != size else { return }
        scroll.frame = NSRect(x: Self.inset, y: Self.inset, width: width, height: visible)
        popover.contentSize = size
        popover.contentViewController?.view.setFrameSize(size)
    }

    /// クリックした時点で一覧に並んでいる提案だけを渡す
    private func decideAllPressed() {
        let ids = list.suggestions.filter { $0.decision == .pending }.map(\.event.eventID)
        guard !ids.isEmpty else { return }
        onDecideAll?(ids)
    }

    func present(relativeTo rect: NSRect, of view: NSView) {
        popover.show(relativeTo: rect, of: view, preferredEdge: .maxY)
    }
    func close() { popover.close() }
}
