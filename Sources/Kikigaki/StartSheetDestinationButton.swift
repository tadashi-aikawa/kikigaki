import AppKit

/// 開始シート専用。標準ポップアップの選択・キーボード操作を残し、文字の右へ札を描く。
final class StartSheetDestinationButton: NSPopUpButton {
    /// 左から並べるバッジの文字。`SpeakerEstimationChip.texts` で作る
    var chips: [String] = [] {
        didSet {
            (cell as? StartSheetDestinationCell)?.chips = chips
            needsDisplay = true
        }
    }
    var showsSpeakerEstimation: Bool { chips.contains(SpeakerEstimationChip.text) }
    var showsReplacementSuggestion: Bool { chips.contains(SpeakerEstimationChip.replacementText) }

    init() {
        super.init(frame: .zero, pullsDown: false)
        let popupCell = StartSheetDestinationCell(textCell: "", pullsDown: false)
        popupCell.usesItemFromMenu = false
        cell = popupCell
        font = .systemFont(ofSize: 13)
    }
    required init?(coder: NSCoder) { fatalError() }
}

private final class StartSheetDestinationCell: NSPopUpButtonCell {
    var chips: [String] = []

    override func drawTitle(_ title: NSAttributedString, withFrame frame: NSRect, in controlView: NSView) -> NSRect {
        guard !chips.isEmpty else { return super.drawTitle(title, withFrame: frame, in: controlView) }
        // AppKitから渡るframeは短い題では文字の自然幅しかない。
        // ボタン全体の右端から矢印の24ptを除き、アイコンの置き場を確保する。
        // 閉じたボタンは選び終えた宛先を確かめる所なので、宛先名に幅を残すよう文字を出さずアイコンだけにする
        var right = controlView.bounds.maxX - 24
        var frames: [(String, NSRect)] = []
        for text in chips.reversed() {
            let size = SpeakerEstimationChip.iconSize(text)
            let chip = NSRect(x: right - size.width, y: frame.midY - size.height / 2, width: size.width, height: size.height)
            frames.insert((text, chip), at: 0)
            right = chip.minX - SpeakerEstimationChip.iconGap
        }
        right -= 6 - SpeakerEstimationChip.iconGap
        let textFrame = NSRect(x: frame.minX, y: frame.minY,
                               width: max(0, right - frame.minX), height: frame.height)
        let text = NSMutableAttributedString(attributedString: title)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
        // 標準セルは短い題を矩形の中央へ置くので、広げた文字枠では左揃えで直接描く。
        text.draw(with: textFrame, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        for (text, chip) in frames { SpeakerEstimationChip.drawIcon(in: chip, text: text, color: Washi.ai.background) }
        return frames.reduce(textFrame) { $0.union($1.1) }
    }
}

/// シートの操作部なので倍率を掛けない。ベクターの添付で一覧も同じ札を使う。
///
/// 開いた一覧では、アイコンを頭に付けた文字のバッジにする。選ぶ所で意味を伝え、アイコンとの対応を覚えてもらう。
/// 閉じたボタンとフッターでは、宛先名に幅を残すようアイコンだけにする。仕様は docs/start-sheet.md
enum SpeakerEstimationChip {
    static let text = "話者を推定"
    /// `suggestReplacements = true` の宛先に添えるバッジ。「話者を推定」の後に並べる
    static let replacementText = "辞書を提案"
    /// 宛先に並べるバッジ。狭いときは後ろから省く
    static func texts(identifySpeakers: Bool, suggestReplacements: Bool) -> [String] {
        (identifySpeakers ? [text] : []) + (suggestReplacements ? [replacementText] : [])
    }
    /// 読み上げに足す文。バッジを省いたときも残す
    static func spoken(identifySpeakers: Bool, suggestReplacements: Bool) -> String {
        (identifySpeakers ? " 話者名を推定" : "") + (suggestReplacements ? " 置換辞書を提案" : "")
    }
    static let font = NSFont.systemFont(ofSize: 10, weight: .semibold)
    /// 「話者を推定」は声を出している人。「辞書を提案」はフッターの「要判断」と同じ本にし、提案とその入口のつながりを見せる
    static func symbol(_ text: String) -> String { text == replacementText ? "character.book.closed" : "person.wave.2" }
    /// 閉じたボタンとフッターのアイコンの大きさと間
    static let iconPointSize: CGFloat = 12
    static let iconGap: CGFloat = 4
    /// 一覧のバッジの頭に付けるアイコンの大きさと、文字との間
    private static let chipIconPointSize: CGFloat = 10
    private static let chipIconGap: CGFloat = 3

    static func icon(_ text: String, pointSize: CGFloat, color: NSColor) -> NSImage? {
        let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        return NSImage(systemSymbolName: symbol(text), accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
    }
    private static func iconSize(_ text: String, pointSize: CGFloat) -> NSSize {
        let size = icon(text, pointSize: pointSize, color: .black)?.size ?? NSSize(width: pointSize, height: pointSize)
        return NSSize(width: ceil(size.width), height: ceil(size.height))
    }
    /// 閉じたボタンとフッターに出すアイコンの大きさ
    static func iconSize(_ text: String) -> NSSize { iconSize(text, pointSize: iconPointSize) }
    /// 閉じたボタンとフッターのアイコン。枠を付けず、色だけで出す
    static func drawIcon(in rect: NSRect, text: String, color: NSColor) {
        guard let image = icon(text, pointSize: iconPointSize, color: color) else { return }
        let size = image.size
        image.draw(in: NSRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2, width: size.width, height: size.height))
    }

    static var size: NSSize { size(text) }
    /// 一覧のバッジの大きさ。アイコンと文字に、左右6ptずつの余白を足す
    static func size(_ text: String) -> NSSize {
        let textWidth = ceil((text as NSString).size(withAttributes: [.font: font]).width)
        return NSSize(width: iconSize(text, pointSize: chipIconPointSize).width + chipIconGap + textWidth + 12, height: 18)
    }

    /// 一覧のバッジ。輪郭の中に、アイコンと文字を並べる
    static func draw(in rect: NSRect, highlighted: Bool = false, text: String = text) {
        let color = highlighted ? NSColor.selectedMenuItemTextColor : Washi.ai.background
        let outline = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
        color.setStroke()
        outline.lineWidth = 1
        outline.stroke()
        var x = rect.minX + 6
        if let image = icon(text, pointSize: chipIconPointSize, color: color) {
            let size = image.size
            image.draw(in: NSRect(x: x, y: rect.midY - size.height / 2, width: size.width, height: size.height))
            x += ceil(size.width) + chipIconGap
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let textSize = (text as NSString).size(withAttributes: attributes)
        (text as NSString).draw(in: NSRect(x: x, y: rect.midY - textSize.height / 2,
                                         width: textSize.width, height: textSize.height), withAttributes: attributes)
    }

    static func attachment(for item: NSMenuItem, text: String = text) -> NSAttributedString {
        let attachment = NSTextAttachment()
        let size = size(text)
        let image = NSImage(size: size, flipped: false) { [weak item] rect in
            draw(in: rect, highlighted: item?.isHighlighted == true, text: text)
            return true
        }
        // 強調の切替で前の色の画像を再利用せず、行の状態から毎回描く。
        image.cacheMode = .never
        attachment.image = image
        attachment.bounds = NSRect(x: 0, y: -4, width: size.width, height: size.height)
        return NSAttributedString(attachment: attachment)
    }

    static func truncated(_ text: String, font: NSFont, width: CGFloat) -> String {
        guard (text as NSString).size(withAttributes: [.font: font]).width > width else { return text }
        var prefix = text
        while !prefix.isEmpty {
            prefix.removeLast()
            if ((prefix + "…") as NSString).size(withAttributes: [.font: font]).width <= width { break }
        }
        return prefix + "…"
    }
}
