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
        // ボタン全体の右端から矢印の24ptを除き、バッジの置き場を確保する。バッジどうしは6pt空ける。
        var right = controlView.bounds.maxX - 24
        var frames: [(String, NSRect)] = []
        for text in chips.reversed() {
            let size = SpeakerEstimationChip.size(text)
            let chip = NSRect(x: right - size.width, y: frame.midY - size.height / 2, width: size.width, height: size.height)
            frames.insert((text, chip), at: 0)
            right = chip.minX - 6
        }
        let textFrame = NSRect(x: frame.minX, y: frame.minY,
                               width: max(0, right - frame.minX), height: frame.height)
        let text = NSMutableAttributedString(attributedString: title)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
        // 標準セルは短い題を矩形の中央へ置くので、広げた文字枠では左揃えで直接描く。
        text.draw(with: textFrame, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        for (text, chip) in frames { SpeakerEstimationChip.draw(in: chip, text: text) }
        return frames.reduce(textFrame) { $0.union($1.1) }
    }
}

/// シートの操作部なので倍率を掛けない。ベクターの添付で一覧も同じ札を使う。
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
    static var size: NSSize { size(text) }
    static func size(_ text: String) -> NSSize {
        NSSize(width: ceil((text as NSString).size(withAttributes: [.font: font]).width) + 12, height: 18)
    }

    /// `color` は地の色に合わせて文字と輪郭を差し替えるとき。フッターの朱の塗りでは白にする。
    static func draw(in rect: NSRect, highlighted: Bool = false, color override: NSColor? = nil, text: String = text) {
        let color = override ?? (highlighted ? NSColor.selectedMenuItemTextColor : Washi.ai.background)
        let outline = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
        color.setStroke()
        outline.lineWidth = 1
        outline.stroke()
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let textSize = (text as NSString).size(withAttributes: attributes)
        (text as NSString).draw(in: NSRect(x: rect.midX - textSize.width / 2, y: rect.midY - textSize.height / 2,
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
