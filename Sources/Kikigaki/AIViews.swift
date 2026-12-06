import AppKit
import KikigakiCore

enum AINoticeTone {
    case normal, warning
    var color: NSColor { self == .warning ? Washi.gold : Washi.muted }
}

enum AIBadgeKind: String, CaseIterable {
    case confirmation = "要返答", waiting = "返事待ち", unknown = "送達不明", failed = "失敗"
    /// 確認待ちの判定に会話全体が要る。失敗・取消で終わった返答は返答済みと数えないため。
    func matches(_ question: AIQuestion, in questions: [AIQuestion]) -> Bool {
        switch self {
        case .confirmation: return question.state == .needsInput && !AIQuestion.isAnswered(question, in: questions)
        case .waiting: return question.isAwaitingResult && question.state != .deliveryUnknown
        case .unknown: return question.state == .deliveryUnknown
        case .failed: return question.state == .failed
        }
    }
    /// 移動先の行ID。送達不明は送信の行の注記なので送信側、それ以外はAIの行を指す。
    func rowID(_ question: AIQuestion) -> String {
        question.request.id.uuidString + (self == .unknown ? "/send" : "/reply")
    }
}

final class AIBadgeButton: HoverButton {
    let kind: AIBadgeKind?
    var callback: (() -> Void)?
    init(_ title: String, kind: AIBadgeKind? = nil, action: @escaping () -> Void) {
        self.kind = kind; callback = action
        super.init(frame: .zero); self.title = title
        isBordered = false; font = .systemFont(ofSize: 11, weight: .bold)
        target = self; self.action = #selector(pressed)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        heightAnchor.constraint(equalToConstant: 24).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil((title as NSString).size(withAttributes: [.font: font!]).width) + 16, height: 24)
    }
    override func draw(_ dirtyRect: NSRect) {
        drawHoverBackground()
        let color = kind == .confirmation || kind == .failed ? Washi.red : Washi.muted
        let filled = kind == .confirmation || kind == nil
        let pill = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 1), xRadius: 6, yRadius: 6)
        if filled { (kind == nil ? Washi.rule : color).setFill(); pill.fill() }
        else { color.setStroke(); pill.lineWidth = 1; pill.stroke() }
        // 朱の塗りには白文字を使う。
        let text = filled && kind != nil ? NSColor.white : color
        let attributes: [NSAttributedString.Key: Any] = [.font: font!, .foregroundColor: text]
        let size = (title as NSString).size(withAttributes: attributes)
        (title as NSString).draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2), withAttributes: attributes)
    }
    @objc private func pressed() { callback?() }
}

final class AIBadgeBar: NSStackView {
    var onSelect: ((String) -> Void)?
    private var buttons: [AIBadgeKind: AIBadgeButton] = [:]
    init() {
        super.init(frame: .zero); orientation = .horizontal; alignment = .centerY; spacing = 6
        for kind in AIBadgeKind.allCases {
            let button = AIBadgeButton(kind.rawValue, kind: kind, action: {})
            buttons[kind] = button; addArrangedSubview(button); button.isHidden = true
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    func update(_ state: AIViewState?) {
        let questions = state?.conversation?.questions ?? []
        for kind in AIBadgeKind.allCases {
            let matching = questions.filter { kind.matches($0, in: questions) }, button = buttons[kind]!
            button.isHidden = matching.isEmpty
            button.title = "\(kind.rawValue) \(matching.count)"; button.invalidateIntrinsicContentSize(); button.needsDisplay = true
            button.setAccessibilityLabel(button.title + "、最初の行へ移動")
            // 到着順ではなくrequest番号順の最初へ移す。同じ操作で必ず同じ行へ着く。
            let first = matching.first.map { kind.rowID($0) }
            button.callback = { [weak self] in if let first { self?.onSelect?(first) } }
        }
        isHidden = buttons.values.allSatisfy { $0.isHidden }
    }
}

struct AIViewState {
    var rangeBoundaries = AIRangeBoundaries()
    var conversation: AIConversation?
    var participant = "迅雷"
    var connection: AIConnectionStatus = .unknown
    var warning: String?
    var progress: String?
    /// 確定待ち・起動・接続からCLI入力試行直前まで。
    var isPreparing = false
    /// 送信経路ごとの準備状態。宛先を選び直しても自動と手動の表示を混ぜない。
    var automaticPreparing = false
    var manualPreparing = false
    var unconfirmed: Set<UUID> = []
    /// 編集・返答へ入ったと確認できた依頼。自己申告とフック観測をまとめた結果だけを持つ
    var progressReports: [UUID: AIProgressReport] = [:]
    /// 議事録の強調の基準を置き直した回数。増えたときだけプレビューの基準を置き直す
    var minutesHighlightRevision = 0
    var canSubmit = true
    var submissionID: UUID?
    var draft = ""
    var readOnly = false
    /// 新しい依頼・確認への返答・再送を出せるか。録音停止後はペインを閉じるので出せない
    var canAsk = true
    var canOpenPane = true
    var canRecreate = false
    var generation = 1
    /// 会議で使えるプロファイル。宛先ポップアップの並び
    var profiles: [(slot: Int, name: String)] = []
    var selectedSlot = 1
    /// プロファイル未指定の旧requestが属する枠
    var defaultSlot = 1
    /// 枠ごとの接続状態と現世代。行は自分を送った枠のものを見る
    var connections: [Int: AIConnectionStatus] = [:]
    var generations: [Int: Int] = [:]
    /// 枠ごとの送信可否と進捗。確認への返答シートは親の枠のものを見る
    var canSubmits: [Int: Bool] = [:]
    var progresses: [Int: String] = [:]
    var participants: [Int: String] = [:]
    var openablePanes: Set<Int> = []
    var avatarSources: [Int: String] = [:]
    /// 枠ごとのモデル・エフォート・末端ディレクトリ。会議開始時に固定した値だけを持つ
    var modelLabels: [Int: AIModelLabel] = [:]
    /// アラートのパネルに残っている依頼。「あとで」で畳んだバッジの分も含む。バッジから開き直して確認できるため。
    /// 会話欄の「未確認」は、パネルで確認できる間だけ金にする。
    /// 再起動で回収した会議のアラートはパネルに出ないので、確認できない注意として残さない
    var alertsInPanel: Set<UUID> = []
    func avatarSource(for requestID: UUID) -> String? {
        guard let request = conversation?.questions.first(where: { $0.request.id == requestID })?.request else { return nil }
        return avatarSources[slot(of: request)]
    }
    func modelLabel(for requestID: UUID) -> AIModelLabel? {
        guard let request = conversation?.questions.first(where: { $0.request.id == requestID })?.request else { return nil }
        return modelLabels[slot(of: request)]
    }
    func canSubmit(slot: Int) -> Bool { canSubmits[slot] ?? canSubmit }
    var appendingSlots: Set<Int> = []
    func appendingWorkAllowed(slot: Int) -> Bool? {
        conversation?.questions.first { self.slot(of: $0.request) == slot && $0.isAwaitingResult }?.request.envelope.participant.workAllowed
    }
    func progress(slot: Int) -> String? { progresses[slot] ?? (slot == selectedSlot ? progress : nil) }
    func participant(slot: Int) -> String { participants[slot] ?? participant }
    func canOpenPane(slot: Int) -> Bool { participants[slot] == nil ? canOpenPane : openablePanes.contains(slot) }
    func slot(of request: AIRequest) -> Int { request.envelope.participant.profileSlot ?? defaultSlot }
    func connection(for request: AIRequest) -> AIConnectionStatus {
        let slot = slot(of: request)
        return connections[slot] ?? (slot == selectedSlot ? connection : .unknown)
    }
    func generation(for request: AIRequest) -> Int? {
        let slot = slot(of: request)
        return generations[slot] ?? (slot == selectedSlot ? generation : nil)
    }
    var noticeTone: AINoticeTone { warning == nil ? .normal : .warning }
    var badges: String {
        let questions = conversation?.questions ?? []
        let counts = AIBadgeKind.allCases.map { kind in
            (kind.rawValue, questions.filter { kind.matches($0, in: questions) }.count)
        }
        return counts.filter { $0.1 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: " · ")
    }
}

/// フッターの操作。行の中の操作と同じ枠のピルで描き、同じ「押すもの」が
/// 2種類の見え方をしないようにする。無効な場面ではビューごと隠す。
final class AIActionButton: HoverButton {
    var callback: (() -> Void)?
    init(_ title: String, size: CGFloat = 11, action: @escaping () -> Void) {
        callback = action; super.init(frame: .zero); self.title = title
        isBordered = false; font = .systemFont(ofSize: size)
        target = self; self.action = #selector(pressed)
    }
    required init?(coder: NSCoder) { fatalError() }
    var measuredWidth: CGFloat { intrinsicContentSize.width }
    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil((title as NSString).size(withAttributes: [.font: font!]).width) + 24, height: 24)
    }
    override func draw(_ dirtyRect: NSRect) {
        let pill = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 12, yRadius: 12)
        if isHovered || (isEnabled && isHighlighted) { Washi.rule.withAlphaComponent(0.45).setFill(); pill.fill() }
        (isEnabled ? Washi.muted : Washi.rule).setStroke(); pill.lineWidth = 1; pill.stroke()
        let attributes: [NSAttributedString.Key: Any] = [.font: font!, .foregroundColor: isEnabled ? Washi.ink : Washi.muted]
        let size = (title as NSString).size(withAttributes: attributes)
        (title as NSString).draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2),
                                 withAttributes: attributes)
    }
    @objc private func pressed() { callback?() }
}
