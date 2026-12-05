import AppKit
import QuartzCore
import KikigakiCore

/// 画像もイニシャルも同じ吹き出し形にする。
final class AvatarView: NSView {
#if DEBUG
    private(set) var drawCount = 0
#endif
    override var isFlipped: Bool { true }
    var initial = "?"
    var slot: Int?
    var tentative = false
    var typed = false
    var undiarized = false
    /// 話者枡の代わりに使う色。AI参加者だけが指定する。
    var accent: Washi.SpeakerColor?
    /// typedのとき、鉛筆の代わりに描く記号。
    var glyph: NSImage?
    private let pencil = NSImage(systemSymbolName: "pencil", accessibilityDescription: "手入力")?
        .withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [Washi.paper]))
    var image: NSImage? { didSet { if image !== oldValue { needsDisplay = true } } }
    override func draw(_ dirtyRect: NSRect) {
#if DEBUG
        drawCount += 1
#endif
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let transform = NSAffineTransform()
        transform.scale(by: min(bounds.width / 25, bounds.height / 26))
        transform.concat()
        if tentative {
            Washi.muted.setStroke()
            let dashed = NSBezierPath(ovalIn: NSRect(x: 0.875, y: 0.875, width: 22.25, height: 22.25))
            dashed.lineWidth = 1.75
            dashed.setLineDash([3, 2], count: 2, phase: 0)
            dashed.stroke()
            return
        }
        let color = accent ?? Washi.speakerColor(for: slot)
        (typed ? Washi.ink : color.background).setFill()
        let shape = NSBezierPath(ovalIn: NSRect(x: 0, y: 0, width: 24, height: 24))
        let tail = NSBezierPath()
        tail.move(to: NSPoint(x: 3, y: 18))
        tail.line(to: NSPoint(x: 8, y: 22))
        tail.line(to: NSPoint(x: 1, y: 25))
        tail.close()
        if !typed { shape.append(tail) }
        shape.windingRule = .nonZero
        shape.fill()
        if typed {
            (glyph ?? pencil)?.draw(in: NSRect(x: 5, y: 5, width: 14, height: 14), from: .zero,
                                    operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            return
        }
        if undiarized {
            NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "発言")?
                .withSymbolConfiguration(.init(paletteColors: [color.foreground]))?
                .draw(in: NSRect(x: 5, y: 4, width: 14, height: 16), from: .zero,
                      operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            return
        }
        if let image {
            shape.addClip()
            let scale = max(25 / image.size.width, 26 / image.size.height)
            let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
            image.draw(in: NSRect(x: (25 - size.width) / 2, y: (26 - size.height) / 2, width: size.width, height: size.height),
                       from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            return
        }
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: color.foreground]
        let size = (initial as NSString).size(withAttributes: attributes)
        (initial as NSString).draw(at: NSPoint(x: 12 - size.width / 2, y: 12 - size.height / 2), withAttributes: attributes)
    }
}

final class SpeakerButton: HoverButton {
    override var drawsHoverBackground: Bool { false }
}

/// 名前の由来だけを示す。時間による消去は置かず、人の確認状態をそのまま描く。
/// 確度の低い推定は、点の代わりに紫の丸に白抜きの「?」を描く。人が先に確かめる名前を見つけやすくするため。
final class SpeakerAttributionDot: NSView {
    private(set) var lowConfidence = false
    /// 点は5pt。「?」の札は名前の文字に合わせて倍率を掛ける
    static func side(for attribution: SpeakerAttribution?, scale: CGFloat = 1) -> CGFloat {
        attribution?.event.isLowConfidence == true ? 14 * scale : 5
    }
    override var intrinsicContentSize: NSSize {
        let side = lowConfidence ? 14 : 5
        return NSSize(width: side, height: side)
    }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isHidden = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }
    required init?(coder: NSCoder) { fatalError() }
    func update(_ attribution: SpeakerAttribution?) {
        isHidden = attribution == nil
        toolTip = attribution?.tooltip
        setAccessibilityLabel(attribution?.tooltip)
        if lowConfidence != (attribution?.event.isLowConfidence == true) {
            lowConfidence.toggle()
            invalidateIntrinsicContentSize()
        }
        needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        Washi.ai.background.setFill()
        // 枠が札の大きさでも、点は5ptで中央に描く。
        let side = lowConfidence ? min(bounds.width, bounds.height) : min(5, bounds.width, bounds.height)
        NSBezierPath(ovalIn: NSRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)).fill()
        guard lowConfidence else { return }
        let mark = NSAttributedString(string: "?", attributes: [
            .font: NSFont.systemFont(ofSize: bounds.height * 0.72, weight: .heavy), .foregroundColor: Washi.paper])
        let size = mark.size()
        mark.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2))
    }
}

final class TranscriptContentView: NSView {
    override var isFlipped: Bool { true }
}

final class TranscriptRow: NSView, DocumentRow {
    /// 未確定の行はアバター・名前・時刻・本文をまとめて薄くする。
    static let unconfirmedOpacity: Float = 0.6
    /// 小音量の除外はこれだけで薄くし、未確定の薄化と掛け合わせない。
    static let excludedOpacity: Float = 0.4
    override var isFlipped: Bool { true }
    /// 行の薄化は出現・点灯のアニメーションと分け、この合成レイヤーだけに適用する。
    let content = TranscriptContentView()
    private let flash = NSView()
    private let avatar = AvatarView()
    private let nameLabel = Washi.label(size: 12, weight: .semibold)
    /// 確度の低い推定の名前が紫になっているかを確かめるため
    var displayedNameColor: NSColor? { nameLabel.textColor }
    private let previousNameLabel = Washi.label(size: 12, weight: .semibold)
    let speakerRevealCoin = SpeakerRevealCoin()
    private var speakerRevealTimer: Timer?
    private(set) var activeSpeakerRevealID: String?
    private var previousAvatar: (initial: String, image: NSImage?)?
#if DEBUG
    private(set) var layoutCount = 0
    private(set) var drawCount = 0
    var avatarDrawCount: Int { avatar.drawCount }
    override func draw(_ dirtyRect: NSRect) { drawCount += 1; super.draw(dirtyRect) }
#endif
    private let timeLabel = Washi.label(color: Washi.muted)
    let attributionDot = SpeakerAttributionDot()
    private let levelLabel = Washi.label(size: 11, color: Washi.muted)
    private var audioLevel: AudioLevelAssessment?
    private var excluded = false
    private(set) var unconfirmed: Bool
    private var hasLevelNote: Bool { audioLevel != nil || excluded }
    /// 声と手入力で共通の本文。置換した箇所の印と元の文字、右クリックの「辞書に登録…」を持つ
    private let body = TranscriptBodyText()
    private var displayedReplacements: [Utterance.Replacement] = []
    /// 声の行の右クリックの「辞書に登録…」。選んでいる文字を渡す
    var onRegisterReplacement: ((String) -> Void)? {
        didSet { refreshRegisterMenu() }
    }
    private let imageStrip = TypedImageStrip()
    private var displayedImagePaths: [String] = []
    private var imagesHeight: CGFloat { displayedImagePaths.isEmpty ? 0 : imageStrip.contentHeight + 6 }
    private var bodyX: CGFloat { 20 + 34 * textScale }
    private func bodyWidth(_ width: CGFloat) -> CGFloat { max(44, width - laneWidth - bodyX - 20) }
    /// 右端の画像レーン。行の枠はレーンまで含め、発言の文字はレーンの手前で折り返す。
    /// 行の不透明度の外に置くため、`content` ではなく行へ直接載せる。仕様は docs/screen-capture.md の「表示」
    let lane = ScreenLaneView()
    private(set) var laneWidth: CGFloat = 0
    var spansLane: Bool { true }
    /// 発言の文字の部分の高さ。レーンで行が伸びても、本文と音量の注記はこの高さで上から詰める。
    private var measuredTextHeight: CGFloat = 0
    private let speakerButton = SpeakerButton()
    var onRename: ((Int, NSView) -> Void)?
    /// 元の音声のこの行の区間を流す・止める。仕様は docs/utterance-playback.md
    let playButton = HoverButton()
    var onPlay: (() -> Void)?
    private(set) var playbackAvailable = false
    private(set) var playing = false
    /// ▶はマウスを載せた行と再生中の行だけに出す。全行に出すと1画面に数十個並んで騒がしい
    private(set) var pointerInside = false
    private var rowTrackingArea: NSTrackingArea?
    private(set) var utterance: Utterance?
    private var displayedName = ""
    private var displayedTimeline: MeetingTimeline?
    private var measuredWidth: CGFloat = -1
    private var measuredHeight: CGFloat = 0
    private var searchStyle: SearchStyle?
    private struct SearchStyle: Equatable {
        let name: String; let text: String
        let nameRanges: [NSRange]; let textRanges: [NSRange]
        let currentName: NSRange?; let currentText: NSRange?
    }
    let tentative: Bool
    private(set) var textScale: CGFloat = 1

    func setTextScale(_ scale: CGFloat) {
        guard textScale != scale else { return }
        textScale = scale
        nameLabel.font = .systemFont(ofSize: 12 * scale, weight: tentative ? .regular : .semibold)
        previousNameLabel.font = nameLabel.font
        // 検索で属性付き文字列になった名前は、fontプロパティだけでは更新されない。
        nameLabel.attributedStringValue = TranscriptTypography.withFont(nameLabel.attributedStringValue, nameLabel.font!)
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 12 * scale, weight: .regular)
        levelLabel.font = .systemFont(ofSize: 11 * scale)
        let selection = body.selectedRanges
        if let storage = body.textStorage {
            storage.setAttributedString(TranscriptTypography.withFont(storage, .systemFont(ofSize: 15 * scale)))
        }
        body.selectedRanges = selection
        imageStrip.setTextScale(scale)
        lane.setTextScale(scale)
        refreshPlayButton()
        measuredWidth = -1
        needsLayout = true
    }

    init(tentative: Bool = false) {
        self.tentative = tentative
        // 暫定末尾は常に未確定。文字色では薄くせず、確定前の行と同じ不透明度だけで示す。
        unconfirmed = tentative
        super.init(frame: .zero)
        wantsLayer = true
        content.wantsLayer = true
        addSubview(content)
        Washi.surface(flash)
        flash.layer?.cornerRadius = 5
        content.addSubview(flash)
        flash.layer?.opacity = 0
        avatar.tentative = tentative
        previousNameLabel.isHidden = true
        nameLabel.wantsLayer = true
        previousNameLabel.wantsLayer = true
        previousNameLabel.setAccessibilityElement(false)
        previousNameLabel.lineBreakMode = .byTruncatingTail
        timeLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        nameLabel.lineBreakMode = .byTruncatingTail
        if tentative { nameLabel.font = .systemFont(ofSize: 12) }
        levelLabel.isHidden = true
        levelLabel.lineBreakMode = .byTruncatingTail
        for view in [avatar, nameLabel, previousNameLabel, timeLabel, levelLabel, body, imageStrip, attributionDot] { content.addSubview(view) }
        content.addSubview(speakerRevealCoin)
        speakerButton.isBordered = false
        speakerButton.title = ""
        speakerButton.target = self
        speakerButton.action = #selector(renamePressed)
        speakerButton.isHidden = true
        content.addSubview(speakerButton)
        playButton.isBordered = false
        playButton.title = ""
        playButton.imagePosition = .imageOnly
        playButton.imageScaling = .scaleProportionallyDown
        playButton.target = self
        playButton.action = #selector(playPressed)
        playButton.isHidden = true
        content.addSubview(playButton)
        addSubview(lane)
        lane.onContentHeightChange = { [weak self] in self?.laneHeightChanged() }
        applyOpacity()
    }
    /// 画像レーンの幅と中身。どちらも変わらなければ再計測しない。
    /// - animated: 「+N枚」「畳む」を押した並べ直しだけ真。レーンの中の枠を伸び縮みさせる
    func updateLane(_ items: [ScreenLaneView.Item], width: CGFloat, animated: Bool = false) {
        guard items != lane.items || width != laneWidth else { return }
        if width > 0 { lane.setLaneWidth(width) }
        lane.update(items, animated: animated)
        laneWidth = width
        measuredWidth = -1
        needsLayout = true
    }
    /// 伸び縮みでレーンの高さだけが変わった。本文は測り直さず、行の高さだけを決め直す。1コマごとに呼ばれるため。
    private func laneHeightChanged() {
        guard measuredWidth >= 0 else { return }
        measuredHeight = max(measuredTextHeight, lane.isEmpty || laneWidth == 0 ? 0 : 8 + lane.contentHeight + 8)
        needsLayout = true
    }
    required init?(coder: NSCoder) { fatalError() }
    /// 本文の更新と分離し、確定状態だけの変更では点灯も再計測も起こさない。手入力と画面の行は常に確定として扱う。
    func updateConfirmation(unconfirmed value: Bool) {
        let next = tentative || (value && utterance?.isEntry != true)
        guard unconfirmed != next else { return }
        unconfirmed = next
        applyOpacity()
    }
    private func applyOpacity() {
        content.layer?.opacity = excluded ? Self.excludedOpacity : unconfirmed ? Self.unconfirmedOpacity : 1
        // 薄さだけに頼らず、読み上げでも確定前後を区別できるようにする。手入力は常に確定なので付けない
        body.setAccessibilityHelp(utterance?.isEntry == true ? nil
            : unconfirmed ? "未確定の発言。確定するまで内容や話者が変わることがあります" : "確定した発言")
    }
    private func refreshRegisterMenu() {
        // 声の行だけ。暫定末尾は文字が刻々と変わるので出さない
        let voice = !tentative && utterance?.kind == .voice
        body.onRegisterReplacement = voice ? onRegisterReplacement : nil
    }
    @objc private func renamePressed() {
        if let slot = utterance?.speaker { onRename?(slot, speakerButton) }
    }
    @objc private func playPressed() { onPlay?() }
    /// `available` は元の音声があり、この行が声の行であること。再生中は載せたマウスが離れても■を残す
    func updatePlayback(available: Bool, playing: Bool) {
        guard playbackAvailable != available || self.playing != playing else { return }
        playbackAvailable = available
        self.playing = playing
        refreshPlayButton()
    }
    private func refreshPlayButton() {
        let shown = !tentative && playbackAvailable && (playing || pointerInside)
        playButton.isHidden = !shown
        guard shown else { return }
        let label = playing ? "再生を止める" : "この発言の音声を再生"
        playButton.image = NSImage(systemSymbolName: playing ? "stop.fill" : "play.fill", accessibilityDescription: label)?
            .withSymbolConfiguration(.init(pointSize: 9 * textScale, weight: .semibold))
        playButton.contentTintColor = playing ? Washi.ink : Washi.muted
        playButton.toolTip = label
        playButton.setAccessibilityLabel(label)
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let rowTrackingArea { removeTrackingArea(rowTrackingArea) }
        // .inVisibleRectは使わない。clipsToBoundsが既定でfalseのため、visibleRectが行の外まで広がり、
        // 隣の行にいても入ったと届く。HoverButtonと同じく行の矩形で絞る
        let area = NSTrackingArea(rect: bounds.intersection(visibleRect),
                                  options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        addTrackingArea(area)
        rowTrackingArea = area
        syncPointer()
    }
    // 子のビューが処理しなかった出入りは応答チェーンでここへ上がってくる。行の出入りでなければ位置から取り直す
    override func mouseEntered(with event: NSEvent) {
        if event.trackingArea === rowTrackingArea { setPointerInside(true) } else { syncPointer() }
    }
    override func mouseExited(with event: NSEvent) {
        if event.trackingArea === rowTrackingArea { setPointerInside(false) } else { syncPointer() }
    }
    /// スクロールや再配置で行がマウスの下へ来た場合も、次のマウス移動を待たず揃える
    private func syncPointer() {
        guard let window else { return setPointerInside(false) }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        setPointerInside(window.isKeyWindow && bounds.intersection(visibleRect).contains(point))
    }
    private func setPointerInside(_ value: Bool) {
        guard pointerInside != value else { return }
        pointerInside = value
        refreshPlayButton()
    }
    func updateAvatar(speakers: [KikigakiConfig.Speaker], store: AvatarStore, editable: Bool) {
        let source = utterance?.isEntry == true || utterance?.speaker == nil ? nil : speakers.first { $0.name == displayedName }?.avatar
        avatar.image = store.image(for: source)
        speakerRevealCoin.updateBack(from: avatar)
        speakerButton.isHidden = tentative || utterance?.isEntry == true || utterance?.speaker == nil
        speakerButton.isEnabled = editable
        speakerButton.toolTip = "\(displayedName)の名前を変更"
        speakerButton.setAccessibilityLabel(speakerButton.toolTip)
    }

    /// 本文・話者変更だけを点灯対象とする。時刻や話者固定待ちの変化では点灯しない。
    @discardableResult
    func update(_ value: Utterance, names: SpeakerNames, timeline: MeetingTimeline) -> Bool {
        // 同じ名前での確認は本文も名前も変わらない。早期returnより前に由来を更新する。
        attributionDot.update(value.kind == .voice ? value.speaker.flatMap { names.attributions[$0] } : nil)
        needsLayout = true
        // 確度の低い推定の名前は札と同じ紫にする。人が確かめると名前は変わらず色だけ戻るので、早期returnより前に当てる。
        let nameColor = value.kind == .voice && !names.diarizationEnabled ? Washi.muted
            : value.kind == .voice && value.speaker.map(names.isTentative) == true ? Washi.ai.background : Washi.ink
        let oldNameColor = nameLabel.textColor
        if nameLabel.textColor != nameColor { nameLabel.textColor = nameColor }
        let name = names.displayName(for: value)
        if displayedName != name || utterance?.speaker != value.speaker {
            stopSpeakerReveal()
            previousAvatar = (avatar.initial, avatar.image)
            // 確度の低い推定から推定し直すと、回転中に見せる旧名も紫のまま出す。
            previousNameLabel.textColor = oldNameColor ?? Washi.ink
        }
        guard utterance != value || displayedName != name || displayedTimeline != timeline else { return false }
        let changed = utterance != nil && (utterance?.text != value.text || utterance?.speaker != value.speaker || displayedName != name)
        utterance = value
        displayedName = name
        displayedTimeline = timeline
        searchStyle = nil
        nameLabel.stringValue = name
        nameLabel.textColor = nameColor
        timeLabel.stringValue = TranscriptRenderer.clock(for: value, timeline: timeline)
        timeLabel.toolTip = value.isEntry
            ? "会話の位置 \(TranscriptRenderer.elapsed(value.start)) · \(value.kind == .screen ? "観測" : "投稿") \(TranscriptRenderer.clock(for: value, timeline: timeline, seconds: true))"
            : TranscriptRenderer.elapsed(value.start)
        avatar.slot = value.speaker
        avatar.typed = value.isEntry
        avatar.undiarized = value.kind == .voice && !names.diarizationEnabled
        avatar.initial = value.speaker.map { names.customName(for: $0) == nil ? SpeakerNames.letter(for: $0) : String(name.prefix(1)) } ?? "?"
        avatar.setAccessibilityLabel(name)
        avatar.needsDisplay = true
        if displayedImagePaths != value.imagePaths {
            displayedImagePaths = value.imagePaths
            imageStrip.update(previews: value.imagePaths.map { TypedImageDraft.preview(at: $0) }, paths: value.imagePaths)
            measuredWidth = -1
        }
        setBody(value.text, replacements: value.replacements)
        refreshRegisterMenu()
        applyOpacity()
        return changed
    }
    func updateTentative(_ text: String, replacements: [Utterance.Replacement] = []) {
        // 同じビューを保ち、確定行のフェードや点灯は適用しない。
        nameLabel.stringValue = "聞き取り中…"
        timeLabel.stringValue = ""
        setBody(text, replacements: replacements)
    }
    func updateAudioLevel(_ value: AudioLevelAssessment?) {
        guard audioLevel != value else { return }
        audioLevel = value
        refreshLevelNote()
    }
    func updateExclusion(_ value: Bool) {
        guard excluded != value else { return }
        excluded = value
        stopAnimations()
        refreshLevelNote()
    }
    private func refreshLevelNote() {
        let value = audioLevel
        levelLabel.isHidden = !hasLevelNote
        levelLabel.stringValue = [value?.label, excluded ? "小音量のため除外" : nil].compactMap { $0 }.joined(separator: " · ")
        levelLabel.toolTip = value?.detail
        levelLabel.textColor = value?.isCandidate == true ? Washi.goldInk : Washi.muted
        measuredWidth = -1
        needsLayout = true
    }
    func markSearch(nameRanges: [NSRange], textRanges: [NSRange], currentName: NSRange?, currentText: NSRange?) {
        let style = SearchStyle(name: nameLabel.stringValue, text: utterance?.text ?? body.string, nameRanges: nameRanges,
                                textRanges: textRanges, currentName: currentName, currentText: currentText)
        guard searchStyle != style else { return }
        searchStyle = style
        func highlighted(_ source: NSAttributedString, _ ranges: [NSRange], _ current: NSRange?) -> NSAttributedString {
            let value = NSMutableAttributedString(attributedString: source)
            value.removeAttribute(.backgroundColor, range: NSRange(location: 0, length: value.length))
            for range in ranges { value.addAttribute(.backgroundColor, value: Washi.searchMatch, range: range) }
            if let current { value.addAttribute(.backgroundColor, value: Washi.searchCurrent, range: current) }
            return value
        }
        nameLabel.attributedStringValue = highlighted(nameLabel.attributedStringValue, nameRanges, currentName)
        let selection = body.selectedRanges
        body.textStorage?.setAttributedString(highlighted(body.attributedString(), textRanges, currentText))
        body.selectedRanges = selection
    }
    private func setBody(_ text: String, replacements: [Utterance.Replacement] = []) {
        // 画面の行は画像レーンに出し、この行ビューでは描かない。ここへ来る声以外の行は手入力だけ。
        guard body.string != text || displayedReplacements != replacements else { return }
        displayedReplacements = replacements
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        let attributed = NSMutableAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 15 * textScale), .foregroundColor: Washi.ink,
            .paragraphStyle: paragraph
        ])
        // 置換辞書で置き換えた箇所は点線の下線で示し、マウスを載せると元の文字を出す。誤置換に気づけるように
        for (index, replacement) in replacements.enumerated()
        where NSMaxRange(NSRange(location: replacement.location, length: replacement.length)) <= attributed.length {
            attributed.addAttributes([
                .underlineStyle: NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue,
                .underlineColor: Washi.muted,
                TranscriptBodyText.hoverNoteKey: TranscriptBodyText.HoverNote(text: "元の文字: \(replacement.original)", index: index),
            ], range: NSRange(location: replacement.location, length: replacement.length))
        }
        if utterance?.kind == .typed, let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) {
            for match in detector.matches(in: text, range: NSRange(location: 0, length: attributed.length)) {
                guard let url = match.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { continue }
                attributed.addAttributes([.link: url, .foregroundColor: Washi.red,
                                          .underlineStyle: NSUnderlineStyle.single.rawValue], range: match.range)
            }
        }
        body.textStorage?.setAttributedString(attributed)
        body.setAccessibilityLabel(utterance?.isEntry == true ? "手入力の本文" : "発言の本文")
        measuredWidth = -1
    }
    func height(for width: CGFloat) -> CGFloat {
        if measuredWidth != width {
            // 描画するレイアウトマネージャ自身に測らせる。文字列だけのboundingRectでは折り返し境界の数pt差で最終行が切れる
            measuredTextHeight = max(20 * textScale, body.height(for: bodyWidth(width))) + 31 * textScale + 5 + (hasLevelNote ? 20 * textScale : 0) + imagesHeight
            // 画像がレーンに収まらなければ行を伸ばす。最初と最後の2枚までに畳むので、伸びるのは短い発言だけ。
            measuredHeight = max(measuredTextHeight, lane.isEmpty || laneWidth == 0 ? 0 : 8 + lane.contentHeight + 8)
            measuredWidth = width
        }
        return measuredHeight
    }
    override func layout() {
        super.layout()
#if DEBUG
        layoutCount += 1
#endif
        content.frame = bounds
        _ = height(for: bounds.width)
        let textHeight = min(bounds.height, measuredTextHeight)
        // 更新の点灯は発言の文字の部分だけ。画像は声の本文や話者の変化と関係しない。
        flash.frame = NSRect(x: 12, y: 2, width: max(0, bounds.width - laneWidth - 24), height: textHeight - 4)
        lane.isHidden = laneWidth == 0 || lane.isEmpty
        lane.frame = lane.frame(in: bounds)
        // アバター内のイニシャルも同じ倍率で描く。外側の紙の余白は固定する。
        avatar.frame = NSRect(x: 20, y: 8, width: 25 * textScale, height: 26 * textScale)
        // 太字の字形が計測幅の右端へ届くため、端数の丸めと描画の余白を確保する。
        let oldWidth = previousNameLabel.isHidden ? 0 : previousNameLabel.intrinsicContentSize.width
        let nameWidth = min(ceil(max(nameLabel.intrinsicContentSize.width, oldWidth)) + 4,
                            max(70 * textScale, bounds.width - laneWidth - bodyX - 104 - 62 * textScale))
        nameLabel.frame = NSRect(x: bodyX, y: 8, width: nameWidth, height: 18 * textScale)
        previousNameLabel.frame = nameLabel.frame
        speakerRevealCoin.frame = avatar.frame
        speakerButton.frame = NSRect(x: 18, y: 5, width: nameWidth + bodyX - 14, height: max(29, 29 * textScale))
        // 点は5pt、確度の低い推定の「?」は名前の行の高さに合わせた札。どちらも名前の行の中心にそろえる。
        let mark: CGFloat = attributionDot.lowConfidence ? 14 * textScale : 5
        attributionDot.frame = NSRect(x: bodyX + nameWidth + 5, y: 8 + 9 * textScale - mark / 2, width: mark, height: mark)
        timeLabel.frame = NSRect(x: bodyX + nameWidth + (attributionDot.isHidden ? 12 : 13 + mark), y: 8, width: 62 * textScale, height: 18 * textScale)
        // 時刻の文字の直後に置く。時刻の枠は文字より広いので、枠の右端では離れて見える
        let timeWidth = min(timeLabel.frame.width, ceil(timeLabel.intrinsicContentSize.width))
        let playSide = 18 * textScale
        playButton.frame = NSRect(x: timeLabel.frame.minX + timeWidth + 4, y: 8 + 9 * textScale - playSide / 2,
                                  width: playSide, height: playSide)
        syncPointer()
        let levelHeight: CGFloat = hasLevelNote ? 20 * textScale : 0
        body.frame = NSRect(x: bodyX, y: 31 * textScale, width: bodyWidth(bounds.width), height: max(20 * textScale, textHeight - 31 * textScale - 5 - levelHeight - imagesHeight))
        imageStrip.frame = NSRect(x: bodyX, y: body.frame.maxY + 4, width: bodyWidth(bounds.width), height: imageStrip.contentHeight)
        levelLabel.frame = NSRect(x: bodyX, y: textHeight - 5 - 18 * textScale, width: bodyWidth(bounds.width), height: 18 * textScale)
    }
    func appear(animated: Bool) {
        guard animated else { stopAnimations(); return }
        animateOpacity(layer, from: 0, to: 1, duration: 0.25)
    }
    func highlight(animated: Bool) {
        guard animated else { stopAnimations(); return }
        animateOpacity(flash.layer, from: 1, to: 0, duration: 1.25)
    }
    private func animateOpacity(_ layer: CALayer?, from: Float, to: Float, duration: TimeInterval) {
        guard let layer else { return }
        // 新規ビューを追加した同じ描画周期でも開始値を失わないよう、明示的なfrom/toを使う。
        layer.removeAnimation(forKey: "transcriptOpacity")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = to
        CATransaction.commit()
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(animation, forKey: "transcriptOpacity")
    }
    func stopAnimations() {
        stopSpeakerReveal()
        layer?.removeAllAnimations()
        flash.layer?.removeAllAnimations()
        layer?.opacity = 1
        applyOpacity()
        flash.layer?.opacity = 0
    }

    func revealSpeaker(_ reveal: SpeakerReveal, animated: Bool) {
        stopSpeakerReveal()
        guard animated, displayedName == reveal.name else { return }
        activeSpeakerRevealID = reveal.id
        previousNameLabel.stringValue = reveal.oldName
        previousNameLabel.isHidden = false
        nameLabel.layer?.opacity = 0
        previousNameLabel.layer?.opacity = 1
        needsLayout = true
        layoutSubtreeIfNeeded()
        let oldAvatar = AvatarView(frame: avatar.bounds)
        oldAvatar.slot = reveal.slot
        oldAvatar.initial = previousAvatar?.initial ?? String(reveal.oldName.prefix(1))
        oldAvatar.image = previousAvatar?.image
        content.addSubview(oldAvatar)
        speakerRevealCoin.start(front: oldAvatar, back: avatar)
        oldAvatar.removeFromSuperview()
        avatar.isHidden = true
        // 名前と帯の確定はウィンドウの共通タイマーで揃える。回転中は旧名を保つ。
    }
    func finishSpeakerReveal() {
        guard activeSpeakerRevealID != nil else { return }
        stopSpeakerReveal()
        previousNameLabel.isHidden = false
        animateOpacity(nameLabel.layer, from: 0, to: 1, duration: 0.55)
        animateOpacity(previousNameLabel.layer, from: 1, to: 0, duration: 0.55)
        speakerRevealTimer = Timer(timeInterval: 0.55, repeats: false) { [weak self] _ in
            self?.stopSpeakerReveal()
        }
        RunLoop.main.add(speakerRevealTimer!, forMode: .common)
    }
    func stopSpeakerReveal() {
        activeSpeakerRevealID = nil
        speakerRevealTimer?.invalidate(); speakerRevealTimer = nil
        speakerRevealCoin.stop()
        avatar.isHidden = false
        previousNameLabel.isHidden = true
        nameLabel.layer?.removeAllAnimations()
        previousNameLabel.layer?.removeAllAnimations()
        nameLabel.layer?.opacity = 1
        needsLayout = true
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stopSpeakerReveal() }
    }
#if DEBUG
    /// 実際のCAアニメーションの時刻を止め、描画サーバーが合成した画面を撮る。
    func freezeSpeakerRevealForCapture(at elapsed: TimeInterval) {
        speakerRevealTimer?.invalidate(); speakerRevealTimer = nil
        speakerRevealCoin.freezeForCapture(at: elapsed)
    }
#endif
    deinit { speakerRevealTimer?.invalidate() }
}
