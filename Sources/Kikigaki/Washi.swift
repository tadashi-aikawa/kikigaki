import AppKit

/// 和紙の帳面。配色はここだけに定義する。
enum Washi {
    static func color(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: 1)
    }
    static let paper = color(0xF5EAD9)
    static let aiProgressPending = color(0x8C8274)
    static let aiProgressBlocked = color(0x7E5C22)
    static let shade = color(0xEDE0CD)
    static let rule = color(0xD5C6B1)
    static let ink = color(0x221F1C)
    static let muted = color(0x6B6157)
    static let tentative = color(0x4A443D)
    static let red = color(0xAA1405)
    static let brightRed = color(0xCF321F)
    static let pressedRed = color(0x8B1004)
    static let activeRedInk = color(0x881004)
    static let white = NSColor.white
    static let gold = color(0xC4801F)
    // 金の面に使うgoldとは分け、和紙の上の文字と輪郭を読める濃さにする。
    static let goldInk = color(0x8A5A12)
    // ホバー・押下の地が重なっても文字のコントラストを保つ。
    static let activeGoldInk = color(0x6E480E)
    // 辞書の提案の差分の2行。変更前は朱、変更後は青緑のごく薄い背景にする。
    // 青緑は話者の1枡目と同じ系統だが、薄く敷くだけなので話者の色とは読み違えない。
    static let replacementBefore = red.withAlphaComponent(0.07)
    static let replacementAfterMark = color(0x3E706C)
    static let replacementAfter = replacementAfterMark.withAlphaComponent(0.10)
    // 2行のうち辞書へ登録する部分。行の背景に同じ色を重ねて濃くする。
    static let replacementBeforePart = red.withAlphaComponent(0.20)
    static let replacementAfterPart = replacementAfterMark.withAlphaComponent(0.30)
    static let searchMatch = color(0xE09C3C).withAlphaComponent(0.25)
    static let searchCurrent = color(0xE09C3C).withAlphaComponent(0.6)
    struct SpeakerColor { let background: NSColor; let foreground: NSColor }
    /// AI参加者の色。話者枡の4色とは別に固定し、4人喋る会議で人と同色にならないようにする。
    /// 宛先が複数あってもこの1色のままにし、名前で区別する。
    /// 紺(0x2F4A7A)は1枡目の青緑と色相差が44°しかなく紛らわしいので紫へ寄せた。
    static let ai = SpeakerColor(background: color(0x5B3E7A), foreground: paper)
    // 朱は録音中の印と主ボタンのために残し、最もよく話す1枡目には使わない。
    // 墨系も1枡目にすると不明話者(muted)・手入力(ink)と並んで見分けにくいので、青緑から始める。
    static let slots = [SpeakerColor(background: color(0x3E706C), foreground: paper),
                        SpeakerColor(background: color(0xC4801F), foreground: ink),
                        SpeakerColor(background: color(0x514A43), foreground: paper),
                        SpeakerColor(background: red, foreground: paper)]
    static func speakerColor(for slot: Int?) -> SpeakerColor {
        guard let slot, slot >= 0 else { return SpeakerColor(background: muted, foreground: paper) }
        // パレットはエンジンの枡数とは独立。E〜Hは A〜Dの色を循環し、記号と名前で見分ける。
        // 未定義の枡も、黙って不明話者の色にせず既存の色を循環させる。
        return slots[slot % slots.count]
    }
    static let logo: NSImage? = {
        if let url = Bundle.main.url(forResource: "kikigaki", withExtension: "icns") { return NSImage(contentsOf: url) }
        // swift run用。配布アプリはmake-app.sh同梱の同じロゴを使う。
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return NSImage(contentsOf: root.appendingPathComponent("Resources/kikigaki.png"))
    }()
    static func logoView(size: CGFloat) -> NSImageView {
        let view = NSImageView()
        view.image = logo
        view.imageScaling = .scaleProportionallyUpOrDown
        view.setAccessibilityLabel("KIKIGAKI")
        view.widthAnchor.constraint(equalToConstant: size).isActive = true
        view.heightAnchor.constraint(equalToConstant: size).isActive = true
        return view
    }
    static func surface(_ view: NSView, color: NSColor = shade) {
        view.wantsLayer = true
        view.layer?.backgroundColor = color.cgColor
    }
    static func label(_ text: String = "", size: CGFloat = 12, color: NSColor = ink,
                      weight: NSFont.Weight = .regular) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        return label
    }
    /// 等幅のシステムフォント。`NSFont.monospacedSystemFont(ofSize:weight:)` は使わない。
    /// そのAPIは、描き直しを繰り返すとまれにnilを返す。macOS 26.7.3で、辞書の提案30件の一覧を描き直し続けると、
    /// 約9千回目の呼び出しでnilが返り、属性辞書の測定がCoreTextの例外で落ちた。v0.27.1のクラッシュと同じスタック。
    /// 1つのスレッドで取得だけを繰り返しても再現せず、nilになる条件は分かっていない。
    /// 戻り値は非Optionalとして受けるので、nilが返っても検査されずに属性辞書へ入る。
    /// 記述子からならOptionalで受け取れるので、得られないときは同じ大きさと太さのシステムフォントで代える。
    /// 記述子からの取得もまれに失敗する。同じ描き直しの約108万回で35回あった。
    /// 代えたときは等幅でなくなり、コードの字揃えとタブ幅は崩れる。落ちるよりはよい
    static func monospacedFont(ofSize size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        let system = NSFont.systemFont(ofSize: size, weight: weight)
        guard let descriptor = system.fontDescriptor.withDesign(.monospaced),
              let font = NSFont(descriptor: descriptor, size: size) else { return system }
        return font
    }
}
