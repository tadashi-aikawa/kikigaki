import Foundation

/// AIが見逃させたくない短いアラート。返事とは独立した1 request・1件のイベント。
/// 仕様は [AI参加者の設計](docs/ai-participant.md) の「アラート」
public struct AIAlertEvent: Codable, Equatable, Sendable {
    /// パネルに収まる長さ。日本語でおよそ170文字。
    public static let bodyBytes = 512

    public let schemaVersion: Int
    public let eventID: String
    public let kind: String
    public let meetingID: UUID
    public let requestID: UUID
    public let sessionGeneration: Int
    public let snapshotID: UUID
    public let recordedAt: Date
    public let body: String
    public var filename: String { Self.filename(requestID: requestID) }
    public static func filename(requestID: UUID) -> String { "\(requestID.uuidString).alert.json" }

    /// 本文は前後の空白と改行を除いて保存する。
    public init(request: AIRequest, body: String, recordedAt: Date) throws {
        schemaVersion = 1; kind = "alert"
        eventID = "\(request.id.uuidString)/alert"; requestID = request.id
        meetingID = request.envelope.meetingID; snapshotID = request.envelope.snapshotID
        sessionGeneration = request.envelope.participant.sessionGeneration
        self.recordedAt = recordedAt
        // CRLFのファイルを渡されても通るよう、改行をLFへそろえてから前後の空白を除く。
        self.body = body.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        try validate(for: request)
    }

    public func validate(for request: AIRequest) throws {
        try request.validate()
        guard schemaVersion == 1, kind == "alert", meetingID == request.envelope.meetingID,
              requestID == request.id, snapshotID == request.envelope.snapshotID,
              sessionGeneration == request.envelope.participant.sessionGeneration,
              eventID == "\(requestID.uuidString)/alert", recordedAt.timeIntervalSince1970.isFinite else { throw AIError.mismatch }
        try Self.validate(body: body)
    }

    public static func validate(body: String) throws {
        try AIValidation.text(body, limit: bodyBytes, nonempty: true)
        // 改行とタブ以外の制御文字はパネルの表示を崩すので拒否する。
        guard body == body.trimmingCharacters(in: .whitespacesAndNewlines),
              !body.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) && $0 != "\n" && $0 != "\t"
              }) else { throw AIError.invalid("alert body") }
    }

    public func sameContent(as other: Self) -> Bool {
        schemaVersion == other.schemaVersion && kind == other.kind && eventID == other.eventID
            && meetingID == other.meetingID && requestID == other.requestID
            && snapshotID == other.snapshotID && sessionGeneration == other.sessionGeneration
            && body == other.body
    }

    /// 会話欄の注記とMarkdownに使う1行。
    public var oneLine: String { body.components(separatedBy: .newlines).joined(separator: " ") }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version", eventID = "event_id", kind, meetingID = "meeting_id", requestID = "request_id"
        case sessionGeneration = "session_generation", snapshotID = "snapshot_id", recordedAt = "recorded_at", body
    }
}

/// 取り込んだアラートと、人が確認した時刻。確認はAIへ送らず、会議の記録にだけ残す。
public struct AIAlertRecord: Codable, Equatable, Sendable {
    public let event: AIAlertEvent
    public let receivedAt: Date
    public fileprivate(set) var acknowledgedAt: Date?
    public init(event: AIAlertEvent, receivedAt: Date, acknowledgedAt: Date? = nil) {
        self.event = event; self.receivedAt = receivedAt; self.acknowledgedAt = acknowledgedAt
    }
    public var isAcknowledged: Bool { acknowledgedAt != nil }

    /// 送信の行の注記。本文の冒頭と確認の状態を1つにする。返事の行はアラートを注記にせず、本文の下へ別に出す。
    /// 注記どうしは「 · 」でつなぐので、この中では区切りに使わない。
    public func note(timeZone: TimeZone = .current) -> String {
        let line = event.oneLine
        let excerpt = line.count > 40 ? String(line.prefix(40)) + "…" : line
        return "アラート「\(excerpt)」\(status(timeZone: timeZone))"
    }

    /// 確認の状態。「未確認」か「確認 HH:MM:SS」
    public func status(timeZone: TimeZone = .current) -> String {
        acknowledgedAt.map { "確認 " + Self.time($0, timeZone: timeZone) } ?? "未確認"
    }

    public static func time(_ date: Date, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = timeZone
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: date)
    }

    func validate(for request: AIRequest) throws {
        try event.validate(for: request)
        guard receivedAt.timeIntervalSince1970.isFinite,
              acknowledgedAt?.timeIntervalSince1970.isFinite ?? true else { throw AIError.invalid("alert record") }
    }
}

extension AIQuestion {
    /// 同じアラートの再走査は何もしない。違う本文は先のアラートを保ったまま競合にする。
    mutating func receiveAlert(_ event: AIAlertEvent, at date: Date) throws -> Bool {
        try event.validate(for: request)
        guard sendAttemptedAt != nil else { throw AIError.invalidTransition }
        if let alert {
            guard alert.event.sameContent(as: event) else { throw AIError.conflict }
            return false
        }
        alert = AIAlertRecord(event: event, receivedAt: date)
        return true
    }

    mutating func acknowledgeAlert(at date: Date) throws -> Bool {
        guard var record = alert else { throw AIError.invalidTransition }
        guard record.acknowledgedAt == nil else { return false }
        record.acknowledgedAt = date
        alert = record
        return true
    }
}

/// パネルに並べる未確認のアラート。会議をまたいでアプリに1つ持つ。
/// 仕様は [AI参加者の設計](docs/ai-participant.md) の「パネル」
public struct AIAlertQueue: Equatable, Sendable {
    public struct Item: Equatable, Sendable {
        public let meetingID: UUID
        public let requestID: UUID
        public let participantName: String
        public let body: String
        public let receivedAt: Date
        /// 送信元の宛先の `avatar`。無ければ名前の頭文字で描く
        public let avatar: String?
        public init(meetingID: UUID, requestID: UUID, participantName: String, body: String, receivedAt: Date,
                    avatar: String? = nil) {
            self.meetingID = meetingID; self.requestID = requestID
            self.participantName = participantName; self.body = body; self.receivedAt = receivedAt
            self.avatar = avatar
        }
        public init(meetingID: UUID, record: AIAlertRecord, request: AIRequest, avatar: String? = nil) {
            self.init(meetingID: meetingID, requestID: request.id, participantName: request.envelope.participant.participantName,
                      body: record.event.body, receivedAt: record.receivedAt, avatar: avatar)
        }
        /// 送信元の枠のアバターを会議のプロファイルから引く。単一プロファイルの会議は枠を省くので、既定の枠で引く。
        /// 枠が会議の記録に無ければほかの枠へは戻さない。別のAIのアバターになるため。
        public init(meetingID: UUID, record: AIAlertRecord, request: AIRequest, profiles: [ResolvedAIConfig], defaultSlot: Int) {
            let slot = request.envelope.participant.profileSlot ?? defaultSlot
            self.init(meetingID: meetingID, record: record, request: request,
                      avatar: profiles.first { $0.slot == slot }?.avatar)
        }
    }

    public enum Display: Equatable, Sendable {
        case hidden
        /// 未確認の全件。新しい順で、先頭がいちばん上に出る。
        case panel([Item])
        /// 「あとで」で畳んだバッジ。未確認の件数。
        case badge(count: Int)
    }

    /// 未確認。届いた順に持つ。
    public private(set) var items: [Item] = []
    public private(set) var collapsed = false
    public init() {}

    public var display: Display {
        guard !items.isEmpty else { return .hidden }
        return collapsed ? .badge(count: items.count) : .panel(items.reversed())
    }

    /// 届いた順に積む。新しいアラートは畳んでいてもパネルへ戻す。同じ依頼の2回目は何もしない。
    @discardableResult
    public mutating func add(_ item: Item) -> Bool {
        guard !items.contains(where: { $0.requestID == item.requestID }) else { return false }
        let index = items.firstIndex { $0.receivedAt > item.receivedAt } ?? items.endIndex
        items.insert(item, at: index)
        collapsed = false
        return true
    }

    /// 「確認した」。クリックした1件を外して返す。畳んでいる間と、もう無い依頼では何もしない。
    public mutating func acknowledge(_ requestID: UUID) -> Item? {
        guard !collapsed, let index = items.firstIndex(where: { $0.requestID == requestID }) else { return nil }
        return items.remove(at: index)
    }

    /// 「あとで」。
    public mutating func collapse() { if !items.isEmpty { collapsed = true } }

    /// バッジのクリック。
    public mutating func expand() { collapsed = false }
}

extension AIConversation {
    /// 未確認のアラートを届いた順に返す。
    public var unacknowledgedAlerts: [AIAlertRecord] {
        questions.compactMap(\.alert).filter { !$0.isAcknowledged }
            .sorted { $0.receivedAt == $1.receivedAt ? $0.event.eventID < $1.event.eventID : $0.receivedAt < $1.receivedAt }
    }

    @discardableResult
    public mutating func receive(_ event: AIAlertEvent, at date: Date) throws -> Bool {
        guard meetingID == event.meetingID else { throw AIError.mismatch }
        var inserted = false
        try update(event.requestID) { inserted = try $0.receiveAlert(event, at: date) }
        return inserted
    }

    /// 確認済みにする。既に確認済みなら最初の時刻を保ち、falseを返す。
    @discardableResult
    public mutating func acknowledgeAlert(_ requestID: UUID, at date: Date) throws -> Bool {
        var changed = false
        try update(requestID) { changed = try $0.acknowledgeAlert(at: date) }
        return changed
    }
}
