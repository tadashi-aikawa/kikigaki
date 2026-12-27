import AppKit
import ScreenCaptureKit

/// 開始シートの「画面」に並べる、開いた時点の各ディスプレイの粗い画像。
/// 名前だけではどのディスプレイか分からないので、映っているもので見分けてもらう。メモリーに持つだけで、ファイルへは残さない。
/// 仕様は [録音開始シート](docs/start-sheet.md) の「ディスプレイのプレビュー」
@MainActor
enum ScreenPreview {
    typealias Loader = @MainActor (_ displays: [ScreenDisplay], _ show: @escaping @MainActor (CGDirectDisplayID, CGImage) -> Void) async -> Void

    /// このプロセスで、画面の記録がディスプレイの一覧を取れた。`ScreenRecorder.start` が立て、取れなければ下ろす。
    /// 許可した直後の同じプロセスでは `CGPreflightScreenCaptureAccess` が古い値を返すので、合わせて見る。
    static var hasCaptured = false

    /// 確認のダイアログを出さずに撮れるか。撮らない人が開始シートを開いただけで、許可を求めないため。
    static var isPermitted: Bool { hasCaptured || CGPreflightScreenCaptureAccess() }

    /// 縮めないときの、画像の大きさ(pt)。macOSの「ディスプレイ」設定と同じく、縦置きを高く、ノートを少し低くする。
    static func size(for display: ScreenDisplay) -> CGSize {
        let points = display.points
        guard points.width > 0, points.height > 0 else { return CGSize(width: 74, height: 46) }
        let height: CGFloat = points.width < points.height ? 62 : display.isLaptop ? 42 : 46
        return CGSize(width: max(1, (height * points.width / points.height).rounded()), height: height)
    }

    /// 1台ずつ撮れた順に渡す。撮れなかったディスプレイは渡さない。
    static func load(_ displays: [ScreenDisplay], show: @escaping @MainActor (CGDirectDisplayID, CGImage) -> Void) async {
        guard !Task.isCancelled else { return }
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else {
            // 起動中に許可を取り消された。次に開いたときは名前だけに戻す。閉じた後の失敗では、新しい判定を上書きしない。
            if !Task.isCancelled { hasCaptured = false }
            return
        }
        // 一覧を待つ間にシートを閉じていたら、1台も撮らない。
        guard !Task.isCancelled else { return }
        // 画面の記録と同じく、KIKIGAKI自身は写さない。
        let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        await withTaskGroup(of: Void.self) { group in
            for display in displays {
                guard let target = content.displays.first(where: { $0.displayID == display.id }) else { continue }
                let filter = SCContentFilter(display: target, excludingApplications: own, exceptingWindows: [])
                let config = SCStreamConfiguration()
                let size = size(for: display)
                config.width = Int(size.width) * 2
                config.height = Int(size.height) * 2
                config.captureResolution = .nominal
                config.scalesToFit = true
                config.showsCursor = false
                config.colorSpaceName = CGColorSpace.sRGB
                group.addTask { @MainActor in
                    guard !Task.isCancelled, let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config),
                          !Task.isCancelled else { return }
                    show(display.id, image)
                }
            }
        }
    }
}

/// 札に描く機器の寸法(pt)。ノートは台座、外付けはスタンドを画面の下に付ける。
struct ScreenDevice: Equatable {
    /// 枠を含まない画面。
    let screen: CGSize
    let isLaptop: Bool
    static let bezel: CGFloat = 2
    static let foot: CGFloat = 5
    /// ノートの台座が、画面の左右へ出る幅。
    static let deckOverhang: CGFloat = 7

    var width: CGFloat { screen.width + Self.bezel * 2 + (isLaptop ? Self.deckOverhang * 2 : 0) }
    var height: CGFloat { screen.height + Self.bezel * 2 + Self.foot }

    /// 「撮らない」はnilで、中身の無い外付けの形にする。
    @MainActor init(_ display: ScreenDisplay?) {
        screen = display.map(ScreenPreview.size) ?? CGSize(width: 71, height: 46)
        isLaptop = display?.isLaptop ?? false
    }
}

/// 標準のラジオのセルは、丸と文字の周りのクリックしか受けない。札の全体で受ける。
private final class ScreenTileCell: NSButtonCell {
    override func hitTest(for event: NSEvent, in cellFrame: NSRect, of controlView: NSView) -> NSCell.HitResult {
        cellFrame.contains(controlView.convert(event.locationInWindow, from: nil)) ? [.contentArea, .trackableArea] : []
    }
}

/// 開始シートの「画面」の選択肢1つ分の札。macOSの「ディスプレイ」設定に寄せ、機器の絵の中に画像を映し、下に名前を置く。
/// 中身は標準のラジオで、描画とクリックの範囲だけを差し替える。キー操作と読み上げはラジオのまま使える。
@MainActor
final class ScreenTile: HoverButton {
    /// 隣の札の絵との間隔。
    static let spacing: CGFloat = 18
    private static let nameHeight: CGFloat = 18
    private static let nameGap: CGFloat = 6
    private static let namePadding: CGFloat = 6
    private static let minWidth: CGFloat = 56
    /// 名前を絵より少し長く出せるよう、隣との間隔へ左右にはみ出す幅。並べる位置は絵の縁で決める。
    private static let overhang: CGFloat = 6

    /// 「撮らない」の札ではnil。
    let display: ScreenDisplay?
    /// 読み込み中と、撮れなかったディスプレイではnil。
    var preview: CGImage? { didSet { needsDisplay = true } }
    private let device: ScreenDevice
    private let scale: CGFloat
    private var keyObservers: [NSObjectProtocol] = []

    /// 「撮らない」と全部のディスプレイの札。`width` の1行に収まるまで、絵を同じ比率で縮める。
    static func tiles(for displays: [ScreenDisplay], within width: CGFloat) -> [ScreenTile] {
        let choices = [nil] + displays.map(Optional.some)
        let devices = choices.map(ScreenDevice.init)
        let free = width - spacing * CGFloat(devices.count - 1)
        let narrowest = max(1, min(minWidth, floor(free / CGFloat(devices.count))))
        func widths(_ scale: CGFloat) -> [CGFloat] { devices.map { max(narrowest, ceil($0.width * scale)) } }
        let common = stride(from: 1.0, through: 0.5, by: -0.02).first { widths($0).reduce(0, +) <= free }
        // 半分に縮めても収まらない台数。同じ幅に割り、絵は札ごとに幅へ収める。
        let fitted = common.map(widths) ?? devices.map { _ in narrowest }
        let scales = zip(devices, fitted).map { min(common ?? 0.5, $1 / $0.width) }
        let height = ceil(zip(devices, scales).map { $0.height * $1 }.max() ?? 0) + nameGap + nameHeight
        return choices.indices.map {
            ScreenTile(display: choices[$0], device: devices[$0], scale: scales[$0], size: CGSize(width: fitted[$0], height: height))
        }
    }

    private init(display: ScreenDisplay?, device: ScreenDevice, scale: CGFloat, size: CGSize) {
        self.display = display
        self.device = device
        self.scale = scale
        super.init(frame: NSRect(x: 0, y: 0, width: size.width + Self.overhang * 2, height: size.height))
        setButtonType(.radio)
        isBordered = false
        title = display?.name ?? "撮らない"
        font = .systemFont(ofSize: 12)
        toolTip = display?.name
        widthAnchor.constraint(equalToConstant: size.width).isActive = true
        heightAnchor.constraint(equalToConstant: size.height).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { keyObservers.forEach(NotificationCenter.default.removeObserver) }

    override class var cellClass: AnyClass? { get { ScreenTileCell.self } set {} }
    override var isFlipped: Bool { false }
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets(top: 0, left: Self.overhang, bottom: 0, right: Self.overhang) }

    /// 選択の色は標準のラジオに揃える。ウィンドウが操作中でない間は、ラジオと同じく色を抜く。
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        keyObservers.forEach(NotificationCenter.default.removeObserver)
        keyObservers = []
        guard let window else { return }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            keyObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.needsDisplay = true }
            })
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        drawDevice()
        drawName()
    }

    private func drawDevice() {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        // 絵の下端の中央を原点にし、縮めない寸法で描く。下端は全部の札で揃える。
        let transform = NSAffineTransform()
        transform.translateX(by: bounds.midX, yBy: Self.nameHeight + Self.nameGap)
        transform.scale(by: scale)
        transform.concat()

        let bezel = ScreenDevice.bezel, foot = ScreenDevice.foot
        let screen = NSRect(x: -device.screen.width / 2, y: foot + bezel, width: device.screen.width, height: device.screen.height)
        let body = screen.insetBy(dx: -bezel, dy: -bezel)
        guard let display else {
            // 「撮らない」。中身の無い機器の輪郭に、禁止の印を置く。
            Washi.muted.set()
            Self.stand(under: body, neck: Washi.muted, base: Washi.muted)
            let outline = NSBezierPath(roundedRect: body.insetBy(dx: 0.75, dy: 0.75), xRadius: 3, yRadius: 3)
            outline.lineWidth = 1.5
            Washi.muted.setStroke()
            outline.stroke()
            let ring = NSRect(x: screen.midX - 8, y: screen.midY - 8, width: 16, height: 16)
            let mark = NSBezierPath(ovalIn: ring)
            mark.move(to: NSPoint(x: ring.minX + 2.5, y: ring.minY + 2.5))
            mark.line(to: NSPoint(x: ring.maxX - 2.5, y: ring.maxY - 2.5))
            mark.lineWidth = 1.75
            mark.stroke()
            return
        }
        if display.isLaptop {
            let deck = NSRect(x: body.minX - ScreenDevice.deckOverhang, y: 1, width: body.width + ScreenDevice.deckOverhang * 2, height: foot - 1)
            NSGradient(starting: Self.frame, ending: Self.metal)?
                .draw(in: NSBezierPath(roundedRect: deck, xRadius: 2, yRadius: 2), angle: 90)
        } else {
            Self.stand(under: body, neck: Self.lightMetal, base: Self.metal)
        }
        Self.frame.setFill()
        NSBezierPath(roundedRect: body, xRadius: 3, yRadius: 3).fill()
        // 読み込み中と、撮れなかったディスプレイは、画面を無地にする。
        Washi.shade.setFill()
        screen.fill()
        if let preview {
            NSGraphicsContext.current?.imageInterpolation = .high
            NSImage(cgImage: preview, size: screen.size).draw(in: screen)
        }
    }

    private static let frame = Washi.color(0x1B1B1D)
    private static let metal = Washi.color(0x5F5F64)
    private static let lightMetal = Washi.color(0x8D8D92)

    /// 外付けのディスプレイのスタンド。
    private static func stand(under body: NSRect, neck: NSColor, base: NSColor) {
        let width = min(body.width * 0.55, 40)
        neck.setFill()
        NSRect(x: body.midX - width * 0.3, y: 2, width: width * 0.6, height: ScreenDevice.foot - 2).fill()
        base.setFill()
        NSBezierPath(roundedRect: NSRect(x: body.midX - width / 2, y: 0, width: width, height: 2), xRadius: 1, yRadius: 1).fill()
    }

    private func drawName() {
        let selected = state == .on
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        // 同じ機種を並べると末尾の番号で見分けるので、中央を省く。
        paragraph.lineBreakMode = .byTruncatingMiddle
        let name = NSAttributedString(string: title, attributes: [
            .font: font ?? .systemFont(ofSize: 12), .foregroundColor: selected ? Washi.white : Washi.ink, .paragraphStyle: paragraph])
        let size = name.size()
        let width = min(ceil(size.width) + Self.namePadding * 2, bounds.width)
        let pill = NSRect(x: bounds.midX - width / 2, y: 0, width: width, height: Self.nameHeight)
        let fill: NSColor? = selected ? (window?.isKeyWindow == true ? .controlAccentColor : Washi.muted)
            : isHovered || isHighlighted ? Washi.rule : nil
        if let fill {
            fill.setFill()
            NSBezierPath(roundedRect: pill, xRadius: 5, yRadius: 5).fill()
        }
        let height = ceil(size.height)
        name.draw(with: NSRect(x: pill.minX + Self.namePadding, y: ((pill.height - height) / 2).rounded(),
                               width: pill.width - Self.namePadding * 2, height: height),
                  options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
    }
}
