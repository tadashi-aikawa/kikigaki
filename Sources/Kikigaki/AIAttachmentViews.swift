import AppKit
import KikigakiCore

/// AIの行の本文の下に並べる付随物の見出し。アイコンと11ptの薄墨の語。
/// 付随物は読み手が気づく・決めるもので、本文の後ろのモデル表記や経緯の注記とは並びと見出しで分ける。
/// 仕様は docs/ai-timeline.md の「AIの行の中身」
final class AIAttachmentHeading: NSView {
    override var isFlipped: Bool { true }
    /// 見出しの行の高さ。倍率を掛ける前の値
    static let height: CGFloat = 18
    private static let iconGap: CGFloat = 4
    let title: String
    private let glyph: NSImage?
    var textScale: CGFloat = 1 { didSet { if oldValue != textScale { needsDisplay = true } } }

    /// アイコンは付随物の種類を、フッターの同じ種類の操作と結び付ける。辞書の提案はフッターの「要判断」と同じ形にする
    init(symbol: String, title: String) {
        self.title = title
        glyph = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
                .applying(NSImage.SymbolConfiguration(paletteColors: [Washi.muted])))
        super.init(frame: .zero)
        // 既定では読み上げない。アラートは本文と状態とまとめて読ませ、辞書の提案は一覧の側で要素にする
        setAccessibilityElement(false)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11 * textScale),
                                                         .foregroundColor: Washi.muted]
        var x: CGFloat = 0
        if let glyph {
            let size = NSSize(width: glyph.size.width * textScale, height: glyph.size.height * textScale)
            glyph.draw(in: NSRect(x: 0, y: (bounds.height - size.height) / 2, width: size.width, height: size.height))
            x = ceil(glyph.size.width) * textScale + Self.iconGap * textScale
        }
        let size = (title as NSString).size(withAttributes: attributes)
        (title as NSString).draw(at: NSPoint(x: x, y: (bounds.height - size.height) / 2), withAttributes: attributes)
    }
}

/// AIの行の本文の下に出すアラート。見出しの下に、本文を1行と、右端に確認の状態を置く。
/// 仕様は docs/ai-participant.md の「会話欄と会議Markdown」
///
/// - 本文は文字数で切らず、幅で末尾を省略する。全文はツールチップ・パネル・会議Markdownで読む
/// - 「未確認」は、パネルかその畳んだバッジに残って確認できる間だけ金にする。回収した会議のアラートは確認できないので薄墨のまま
/// - 会話の参加者がみんなで読む行なので、文字には表示中の倍率を掛ける
final class AIAlertLine: NSView {
    override var isFlipped: Bool { true }
    private let heading = AIAttachmentHeading(symbol: "bell", title: "アラート")
    private let text = Washi.label(size: 13)
    private let status = Washi.label(size: 12, color: Washi.muted)
    private var textScale: CGFloat = 1
    private(set) var record: AIAlertRecord?
    /// 本文と状態の間
    private var gap: CGFloat { 12 * textScale }
    /// 本文の欄にこれだけ残せないときは、状態を本文の下へ回す。辞書の提案と同じ判定にする
    private var minimumTextWidth: CGFloat { 220 * textScale }
    /// 本文の行の上下の余白
    private var padding: CGFloat { 3 * textScale }

    var isEmpty: Bool { record == nil }
    /// 検証用
    var bodyText: String { text.stringValue }
    var statusText: String { status.stringValue }
    var statusColor: NSColor? { status.textColor }
    var headingTitle: String { heading.title }

    init() {
        super.init(frame: .zero)
        text.lineBreakMode = .byTruncatingTail
        text.maximumNumberOfLines = 1
        text.cell?.truncatesLastVisibleLine = true
        status.alignment = .right
        for view in [heading, text, status] as [NSView] { addSubview(view) }
        // 見出し・本文・状態を1つの要素にまとめて「アラート、未確認、本文」と読ませる
        text.setAccessibilityElement(false); status.setAccessibilityElement(false)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }
    required init?(coder: NSCoder) { fatalError() }

    func update(_ record: AIAlertRecord?, inPanel: Bool, timeZone: TimeZone = .current) {
        self.record = record
        guard let record else { return }
        let body = record.event.oneLine
        if text.stringValue != body { text.stringValue = body }
        status.stringValue = record.status(timeZone: timeZone)
        status.textColor = !record.isAcknowledged && inPanel ? Washi.goldInk : Washi.muted
        // 録音中の更新で同じ文を設定し直すと、ツールチップの表示待ちが振り出しに戻る。変わったときだけ設定する
        if toolTip != record.event.body { toolTip = record.event.body }
        setAccessibilityLabel("アラート、\(status.stringValue)、\(body)")
        needsLayout = true
    }

    func setTextScale(_ scale: CGFloat) {
        guard textScale != scale else { return }
        textScale = scale
        heading.textScale = scale
        text.font = .systemFont(ofSize: 13 * scale)
        status.font = .systemFont(ofSize: 12 * scale)
        needsLayout = true
    }

    private var statusWidth: CGFloat { ceil(status.intrinsicContentSize.width) + 4 }
    private func statusBelow(_ width: CGFloat) -> Bool { width - statusWidth - gap < minimumTextWidth }

    func height(for width: CGFloat) -> CGFloat {
        guard !isEmpty else { return 0 }
        let line = 20 * textScale
        let content = statusBelow(width) ? line + 18 * textScale : line
        return AIAttachmentHeading.height * textScale + padding * 2 + content
    }

    override func layout() {
        super.layout()
        let width = bounds.width
        heading.frame = NSRect(x: 0, y: 0, width: width, height: AIAttachmentHeading.height * textScale)
        let top = heading.frame.maxY + padding
        let line = 20 * textScale, statusHeight = 18 * textScale
        if statusBelow(width) {
            text.frame = NSRect(x: 0, y: top, width: width, height: line)
            let statusWidth = min(statusWidth, width)
            status.frame = NSRect(x: width - statusWidth, y: top + line, width: statusWidth, height: statusHeight)
            return
        }
        text.frame = NSRect(x: 0, y: top, width: width - statusWidth - gap, height: line)
        status.frame = NSRect(x: width - statusWidth, y: top + (line - statusHeight) / 2, width: statusWidth, height: statusHeight)
    }
}
