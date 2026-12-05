import AppKit

/// 発言と手入力の行の本文。選択・コピー・リンクのクリックだけを受け、編集はさせない。
/// 置換辞書で置き換えた箇所の元の文字は `.toolTip` 属性で出す。NSTextFieldは範囲ごとのツールチップを出せない
final class TranscriptBodyText: NSTextView {
    /// 右クリックの「辞書に登録…」。選んでいる文字を渡す。nilの行には出さない。仕様は docs/replacement-dictionary.md
    var onRegisterReplacement: ((String) -> Void)?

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
    }
    required init?(coder: NSCoder) { fatalError() }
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
}
