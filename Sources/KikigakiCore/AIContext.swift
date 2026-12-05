import Foundation

public enum AILimits {
    public static let eventBytes = 1_048_576
    public static let bodyBytes = 262_144
    public static let questionBytes = 32_768
    public static let profileNameBytes = 64
}

public enum AIError: Error, Equatable {
    case invalid(String)
    case mismatch
    case conflict
    case invalidTransition
    case unsafeFile
    case tooLarge
}

enum AIValidation {
    static func singleLine(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) })
    }
    static func absolutePath(_ value: String) -> Bool { value.hasPrefix("/") && !value.contains("\0") }
    static func text(_ value: String, limit: Int, nonempty: Bool = false) throws {
        guard value.utf8.count <= limit else { throw AIError.tooLarge }
        guard !value.contains("\0"), !nonempty || !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AIError.invalid("text")
        }
    }
}

/// `image_dirs` の検証。AIが会話の行の画像参照を読んでよい置き場で、アプリが会議ごとに明示する。
/// 仕様は docs/ai-handoff.md の「画像の参照」
///
/// 保証は2段で、照合できる範囲が違う。
/// - `validate(_:markdownURL:)`: 会議Markdownのパスが分かる所(送信の準備、「会話をコピー」、AI記録の回収)で、
///   そこから導いた期待値との完全一致を求める。同じ保存先の別会議の置き場への差し替えもここで拒む
/// - `validate(_:outputDirectory:)`: 会議Markdownを知らない所(envelopeの復号、返送CLI、受信箱)の形だけの検証。
///   同じ会議の添付と画面の記録の組で、保存先の直下にあることまでしか確かめない。別会議の組への差し替えは拒めない
public enum AIImageDirectories {
    public static func validate(_ directories: [String], markdownURL: URL) throws {
        guard directories == MeetingFiles.imageDirectories(for: markdownURL) else { throw AIError.invalid("image directories") }
    }

    /// パスは文字列のまま比べる。`.` と `..` を拒んだ後なので正規化は要らない。
    /// `standardizedFileURL` は `/private` をファイルが在るときだけ外し、同じ場所でも値が揺れるので使わない。
    public static func validate(_ directories: [String], outputDirectory: String) throws {
        let root = URL(fileURLWithPath: outputDirectory).path
        guard directories.count == 2, directories.allSatisfy({ directory in
                  AIValidation.absolutePath(directory) && AIValidation.singleLine(directory)
                      && directory.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
                          .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
                      && URL(fileURLWithPath: directory).deletingLastPathComponent().path == root
              }) else { throw AIError.invalid("image directories") }
        // 同じ会議の添付・画面の記録の順の組。別会議の添付と画面の記録を混ぜた値を拒む。
        let names = directories.map { URL(fileURLWithPath: $0).lastPathComponent }
        let attachments = ".attachments", captures = ".captures"
        guard names[0].hasSuffix(attachments), names[1].hasSuffix(captures),
              names[0].dropLast(attachments.count) == names[1].dropLast(captures.count),
              !names[0].dropLast(attachments.count).isEmpty else { throw AIError.invalid("image directories") }
    }
}

/// wire JSONの日時はISO8601。フックの生JSONはadapterで別に解釈する。
public enum AIJSON {
    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        return try encoder.encode(value)
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: text) { return date }
            formatter.formatOptions = [.withInternetDateTime]
            guard let date = formatter.date(from: text) else { throw AIError.invalid("date") }
            return date
        }
        return try decoder.decode(type, from: data)
    }
}

public struct AITentativeTail: Codable, Equatable, Sendable {
    public let text: String
    public let startSeconds: Double
    public let endSeconds: Double
    public let status: String
    public init(text: String, startSeconds: Double, endSeconds: Double) {
        self.text = text; self.startSeconds = startSeconds; self.endSeconds = endSeconds; status = "tentative"
    }
    enum CodingKeys: String, CodingKey {
        case text, status
        case startSeconds = "start_seconds", endSeconds = "end_seconds"
    }
}

public struct AIParticipantContext: Codable, Equatable, Sendable {
    public enum Trigger: String, Codable, Sendable { case scheduled }
    public let trigger: Trigger?
    public enum QuestionSource: String, Codable, Sendable { case voice, typed }
    public let schemaVersion: Int
    public let mode: String
    public let streamID: UUID
    public let requestID: UUID
    public let sessionGeneration: Int
    public let participantName: String
    public let cliPath: String
    public let sessionPath: String
    public let requestToken: String
    public let question: String
    public let questionSource: QuestionSource
    public let workAllowed: Bool
    public let capturedAt: Date
    public let audioCutoffSeconds: Double
    public let tentativeTail: AITentativeTail?
    public let inReplyToRequestID: UUID?
    public let inReplyToEventID: String?
    /// 送信先プロファイルの表示名。単一プロファイルの旧requestには無い
    public let profile: String?
    /// 送信先プロファイルの通し番号。session recordの枝名になる。旧requestには無い
    public let profileSlot: Int?
    /// 議事録の書き先。ボードの会議では人の指定が無い場合にAI通知のパスを引き継ぐ。
    public let minutesPath: String?
    public let boardHeading: String?
    public let speakerIdentification: SpeakerIdentification?
    /// 置換辞書の提案の前提。あるときだけ内蔵節を付ける。仕様は docs/ai-participant.md の「置換辞書の提案」
    public let replacementSuggestion: ReplacementSuggestionContext?
    /// 文面の改訂後も過去requestを読めるよう、内蔵節の切り取りで元の問いを復元しない。
    /// 声の問いと送信印の位置・表示は、送信時に固定した元の問いで決める。
    public let originalQuestion: String?
    public let unansweredQuestions: [AIUnansweredQuestion]
    public var userQuestion: String { originalQuestion ?? question }

    public init(streamID: UUID, requestID: UUID, sessionGeneration: Int, participantName: String,
                cliPath: String, sessionPath: String, requestToken: String, question: String,
                capturedAt: Date, audioCutoffSeconds: Double, tentativeTail: AITentativeTail? = nil,
                inReplyToRequestID: UUID? = nil, inReplyToEventID: String? = nil, workAllowed: Bool = true,
                trigger: Trigger? = nil, profile: String? = nil, profileSlot: Int? = nil,
                minutesPath: String? = nil, boardHeading: String? = nil,
                speakerIdentification: SpeakerIdentification? = nil, unansweredQuestions: [AIUnansweredQuestion] = [],
                replacementSuggestion: ReplacementSuggestionContext? = nil) {
        self.unansweredQuestions = unansweredQuestions
        self.speakerIdentification = speakerIdentification
        self.replacementSuggestion = replacementSuggestion
        originalQuestion = speakerIdentification == nil && replacementSuggestion == nil ? nil : question
        self.boardHeading = boardHeading
        self.minutesPath = minutesPath
        self.trigger = trigger; self.profile = profile; self.profileSlot = profileSlot
        schemaVersion = 1; mode = "meeting"; self.streamID = streamID; self.requestID = requestID
        self.sessionGeneration = sessionGeneration; self.participantName = participantName
        self.cliPath = cliPath; self.sessionPath = sessionPath; self.requestToken = requestToken
        self.question = AIBuiltInPrompts.compose(question: question, identification: speakerIdentification,
                                                 replacements: replacementSuggestion)
        questionSource = question.isEmpty ? .voice : .typed
        self.workAllowed = workAllowed
        self.capturedAt = capturedAt; self.audioCutoffSeconds = audioCutoffSeconds
        self.tentativeTail = tentativeTail; self.inReplyToRequestID = inReplyToRequestID
        self.inReplyToEventID = inReplyToEventID
    }

    public func validate() throws {
        for question in unansweredQuestions { try question.validate() }
        guard Set(unansweredQuestions.map(\.requestID)).count == unansweredQuestions.count else { throw AIError.mismatch }
        try speakerIdentification?.validate()
        try replacementSuggestion?.validate()
        if let minutesPath { try MinutesPath.validate(minutesPath) }
        if let boardHeading { try BoardHeading.validate(boardHeading) }
        guard schemaVersion == 1, mode == "meeting", sessionGeneration > 0,
              AIValidation.singleLine(participantName), AIValidation.absolutePath(cliPath),
              AIValidation.absolutePath(sessionPath), AIValidation.singleLine(requestToken),
              requestToken.utf8.count <= 256, audioCutoffSeconds.isFinite, audioCutoffSeconds >= 0,
              capturedAt.timeIntervalSince1970.isFinite,
              (speakerIdentification == nil && replacementSuggestion == nil) == (originalQuestion == nil),
              questionSource == (userQuestion.isEmpty ? .voice : .typed),
              (inReplyToRequestID == nil) == (inReplyToEventID == nil),
              // 片方だけのプロファイル指定は、パス検証も表示も決められないので拒否する。
              (profile == nil) == (profileSlot == nil) else { throw AIError.invalid("participant") }
        if let profile, let profileSlot {
            // 長さは設定の解析側でだけ見る。`name` を省くと宛名から補うので、
            // 長い宛名の設定は解析を通るのに送信準備で落ちる、という食い違いになる。
            // 宛名の長さは単数設定の頃から制限していない。`participant_name` と同じ基準にする。
            guard profileSlot > 0, AIValidation.singleLine(profile),
                  !profile.trimmingCharacters(in: .whitespaces).isEmpty else { throw AIError.invalid("profile") }
        }
        try AIValidation.text(question, limit: AILimits.questionBytes)
        if let originalQuestion { try AIValidation.text(originalQuestion, limit: AILimits.questionBytes) }
        if trigger == .scheduled {
            try AIValidation.text(question, limit: AILimits.questionBytes, nonempty: true)
            guard inReplyToRequestID == nil else { throw AIError.invalid("scheduled parent") }
        }
        if let id = inReplyToRequestID, inReplyToEventID != "\(id.uuidString)/result" {
            throw AIError.invalid("in_reply_to_event_id")
        }
        if let tail = tentativeTail {
            guard tail.status == "tentative", tail.startSeconds.isFinite, tail.endSeconds.isFinite,
                  tail.startSeconds >= 0, tail.endSeconds >= tail.startSeconds,
                  tail.endSeconds <= audioCutoffSeconds else { throw AIError.invalid("tentative_tail") }
            try AIValidation.text(tail.text, limit: AILimits.questionBytes, nonempty: true)
        }
    }

    enum CodingKeys: String, CodingKey {
        case trigger, profile
        case minutesPath = "minutes_path"
        case boardHeading = "board_heading"
        case speakerIdentification = "speaker_identification"
        case replacementSuggestion = "replacement_suggestion"
        case originalQuestion = "original_question"
        case unansweredQuestions = "unanswered_questions"
        case profileSlot = "profile_slot"
        case schemaVersion = "schema_version", mode, streamID = "stream_id", requestID = "request_id"
        case sessionGeneration = "session_generation", participantName = "participant_name"
        case cliPath = "cli_path", sessionPath = "session_path", requestToken = "request_token"
        case question, questionSource = "question_source", capturedAt = "captured_at", workAllowed = "work_allowed"
        case audioCutoffSeconds = "audio_cutoff_seconds", tentativeTail = "tentative_tail"
        case inReplyToRequestID = "in_reply_to_request_id", inReplyToEventID = "in_reply_to_event_id"
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        unansweredQuestions = try values.contains(.unansweredQuestions)
            ? values.decode([AIUnansweredQuestion].self, forKey: .unansweredQuestions) : []
        trigger = try values.contains(.trigger) ? values.decode(Trigger.self, forKey: .trigger) : nil
        minutesPath = try values.contains(.minutesPath) ? values.decode(String.self, forKey: .minutesPath) : nil
        boardHeading = try values.contains(.boardHeading) ? values.decode(String.self, forKey: .boardHeading) : nil
        speakerIdentification = try values.contains(.speakerIdentification)
            ? values.decode(SpeakerIdentification.self, forKey: .speakerIdentification) : nil
        replacementSuggestion = try values.contains(.replacementSuggestion)
            ? values.decode(ReplacementSuggestionContext.self, forKey: .replacementSuggestion) : nil
        originalQuestion = try values.contains(.originalQuestion)
            ? values.decode(String.self, forKey: .originalQuestion) : nil
        // 複数プロファイル以前のrequestはこのキーを持たない。欠損は既定プロファイルとして読む。
        profile = try values.decodeIfPresent(String.self, forKey: .profile)
        profileSlot = try values.decodeIfPresent(Int.self, forKey: .profileSlot)
        schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
        mode = try values.decode(String.self, forKey: .mode)
        streamID = try values.decode(UUID.self, forKey: .streamID)
        requestID = try values.decode(UUID.self, forKey: .requestID)
        sessionGeneration = try values.decode(Int.self, forKey: .sessionGeneration)
        participantName = try values.decode(String.self, forKey: .participantName)
        cliPath = try values.decode(String.self, forKey: .cliPath)
        sessionPath = try values.decode(String.self, forKey: .sessionPath)
        requestToken = try values.decode(String.self, forKey: .requestToken)
        question = try values.decode(String.self, forKey: .question)
        questionSource = try values.decode(QuestionSource.self, forKey: .questionSource)
        capturedAt = try values.decode(Date.self, forKey: .capturedAt)
        audioCutoffSeconds = try values.decode(Double.self, forKey: .audioCutoffSeconds)
        tentativeTail = try values.decodeIfPresent(AITentativeTail.self, forKey: .tentativeTail)
        inReplyToRequestID = try values.decodeIfPresent(UUID.self, forKey: .inReplyToRequestID)
        inReplyToEventID = try values.decodeIfPresent(String.self, forKey: .inReplyToEventID)
        // 未指定だけ旧契約のtrue。null・文字列・数値を作業許可へ読み替えない。
        workAllowed = try values.contains(.workAllowed) ? values.decode(Bool.self, forKey: .workAllowed) : true
        try validate()
    }
}

public struct AIEnvelope: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let meetingID: UUID
    public let snapshotID: UUID
    public let sequence: Int
    public let previousSnapshotID: UUID?
    public let kind: AIContextSnapshot.Kind
    public let transcriptPath: String
    public let readStartLine: Int
    public let readLineCount: Int
    public let totalLineCount: Int
    /// 会話の行の画像参照を読んでよい置き場。手動コピーと同じトップレベルの `image_dirs` に載せ、Skillの読み方を1つに保つ。
    /// 旧requestでは欠損し、そのときAIは画像を読まない。仕様は docs/ai-handoff.md の「画像の参照」
    public let imageDirectories: [String]?
    public let participant: AIParticipantContext

    public init(snapshot: AIContextSnapshot, participant: AIParticipantContext, imageDirectories: [String]? = nil) throws {
        guard snapshot.readStartLine >= 1, snapshot.readStartLine <= snapshot.lines.count + 1,
              !snapshot.lines.contains(where: { $0.contains("\n") || $0.contains("\r") || $0.contains("\0") }) else {
            throw AIError.invalid("snapshot range")
        }
        guard snapshot.streamID == participant.streamID, snapshot.sessionGeneration == participant.sessionGeneration else {
            throw AIError.mismatch
        }
        schemaVersion = 1; meetingID = snapshot.meetingID; snapshotID = snapshot.id
        sequence = snapshot.sequence; previousSnapshotID = snapshot.previousSnapshotID; kind = snapshot.kind
        transcriptPath = snapshot.fileURL.path; readStartLine = snapshot.readStartLine
        readLineCount = snapshot.readLineCount; totalLineCount = snapshot.lines.count; self.participant = participant
        self.imageDirectories = imageDirectories
        try validate()
    }

    public func validate() throws {
        try participant.validate()
        guard schemaVersion == 1, sequence > 0, AIValidation.absolutePath(transcriptPath),
              totalLineCount >= 0, totalLineCount < Int.max, readStartLine >= 1,
              readStartLine <= totalLineCount + 1, readLineCount >= 0,
              readLineCount == totalLineCount - (readStartLine - 1),
              kind != .full || (readStartLine == 1 && previousSnapshotID == nil),
              kind != .update || (previousSnapshotID != nil && previousSnapshotID != snapshotID) else {
            throw AIError.invalid("envelope")
        }
        guard totalLineCount > 0 || participant.questionSource == .typed || participant.tentativeTail != nil else {
            throw AIError.invalid("empty question and context")
        }
        let snapshotURL = URL(fileURLWithPath: transcriptPath)
        let meetingURL = snapshotURL.deletingLastPathComponent()
        guard snapshotURL.lastPathComponent == snapshotID.uuidString + ".md",
              meetingURL.lastPathComponent == meetingID.uuidString,
              meetingURL.deletingLastPathComponent().lastPathComponent == ".kikigaki-context",
              transcriptPath.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
                .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              participant.sessionPath == meetingURL.appendingPathComponent(Self.sessionPath(for: participant)).path else {
            throw AIError.invalid("context paths")
        }
        if let imageDirectories {
            try AIImageDirectories.validate(imageDirectories, outputDirectory: meetingURL.deletingLastPathComponent().deletingLastPathComponent().path)
        }
    }

    /// プロファイルの通し番号があれば枝を切る。旧requestは従来の平置きのまま検証する。
    public static func sessionPath(for participant: AIParticipantContext) -> String {
        sessionPath(slot: participant.profileSlot, generation: participant.sessionGeneration)
    }
    public static func sessionPath(slot: Int?, generation: Int) -> String {
        guard let slot else { return "ai/sessions/\(generation).json" }
        return "ai/sessions/\(slot)/\(generation).json"
    }

    public func validatePaths(outputDirectory: URL) throws {
        try validate()
        guard outputDirectory.isFileURL,
              transcriptPath == outputDirectory.appendingPathComponent(".kikigaki-context")
                .appendingPathComponent(meetingID.uuidString).appendingPathComponent(snapshotID.uuidString + ".md").path else {
            throw AIError.mismatch
        }
    }

    public func prompt(address: String = "迅雷へ", alwaysPrompt: String = "") throws -> String {
        try validate()
        guard AIValidation.singleLine(address) else { throw AIError.invalid("address") }
        try AIValidation.text(alwaysPrompt, limit: AILimits.questionBytes)
        let json = String(decoding: try AIJSON.encode(self), as: UTF8.self).replacingOccurrences(of: "`", with: "\\u0060")
        return "$kikigaki\n\(address)\n\nKIKIGAKI_CONTEXT\n```json\n\(json)\n```"
            + (alwaysPrompt.isEmpty ? "" : "\n\n追加プロンプト:\n\(alwaysPrompt)")
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version", meetingID = "meeting_id", snapshotID = "snapshot_id", sequence
        case previousSnapshotID = "previous_snapshot_id", kind, transcriptPath = "transcript_path"
        case readStartLine = "read_start_line", readLineCount = "read_line_count", totalLineCount = "total_line_count", participant
        case imageDirectories = "image_dirs"
    }
}

public struct AIContextSnapshot: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case full, update }
    public let id: UUID
    public let meetingID: UUID
    public let streamID: UUID
    public let sessionGeneration: Int
    public let sequence: Int
    public let previousSnapshotID: UUID?
    public let kind: Kind
    public let fileURL: URL
    public let readStartLine: Int
    public let lines: [String]
    public init(id: UUID, meetingID: UUID, streamID: UUID, sessionGeneration: Int, sequence: Int,
                previousSnapshotID: UUID?, kind: Kind, fileURL: URL, readStartLine: Int, lines: [String]) {
        self.id = id; self.meetingID = meetingID; self.streamID = streamID
        self.sessionGeneration = sessionGeneration; self.sequence = sequence
        self.previousSnapshotID = previousSnapshotID; self.kind = kind; self.fileURL = fileURL
        self.readStartLine = readStartLine; self.lines = lines
    }
    public var readLineCount: Int {
        guard readStartLine >= 1, readStartLine <= lines.count + 1 else { return 0 }
        return lines.count - (readStartLine - 1)
    }
    public var contents: Data { Data((lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n").utf8) }

    /// 指定範囲の端の時刻だけを採る。欠損時に範囲内の別の行で補わない。
    public var timeRange: AIContextTimeRange? {
        guard readLineCount > 0,
              let first = AIContextTimeRange.timestamp(lines[readStartLine - 1]),
              let last = AIContextTimeRange.timestamp(lines[lines.count - 1]) else { return nil }
        return AIContextTimeRange(start: first, end: last)
    }
}

public struct AIContextTimeRange: Codable, Equatable, Sendable {
    public let start: String
    public let end: String

    static func timestamp(_ line: String) -> String? {
        let bytes = Array(line.utf8.prefix(10))
        guard bytes.count == 10, bytes[0] == 91, bytes[9] == 93,
              bytes[3] == 58, bytes[6] == 58,
              [1, 2, 4, 5, 7, 8].allSatisfy({ (48...57).contains(bytes[$0]) }) else { return nil }
        let numbers: [Int] = [1, 4, 7].map { index in
            let tens = Int(bytes[index]) - 48
            let units = Int(bytes[index + 1]) - 48
            return tens * 10 + units
        }
        guard numbers[0] < 24, numbers[1] < 60, numbers[2] < 60 else { return nil }
        return String(decoding: bytes[1...8], as: UTF8.self)
    }

    func validate() throws {
        guard start.utf8.count == 8, end.utf8.count == 8,
              Self.timestamp("[\(start)]") != nil, Self.timestamp("[\(end)]") != nil else {
            throw AIError.invalid("context time range")
        }
    }
}

/// 手動HandoffHistoryとは独立。prepareは番号を予約し、acknowledgeだけが受領基準を進める。
/// ファイル保存・送信に失敗しても予約番号を再利用しない。新世代は新しい値として作る。
public struct AIStreamHistory: Sendable {
    public let meetingID: UUID
    public let streamID: UUID
    public let sessionGeneration: Int
    public private(set) var received: AIContextSnapshot?
    public private(set) var lastPrepared: AIContextSnapshot?
    private var issued: [UUID: AIContextSnapshot] = [:]

    public init(meetingID: UUID, streamID: UUID = UUID(), sessionGeneration: Int = 1) throws {
        guard sessionGeneration > 0 else { throw AIError.invalid("generation") }
        self.meetingID = meetingID; self.streamID = streamID; self.sessionGeneration = sessionGeneration
    }

    public mutating func prepare(lines: [String], outputDirectory: URL, snapshotID: UUID = UUID(), full: Bool = false) throws -> AIContextSnapshot {
        guard outputDirectory.isFileURL, !lines.contains(where: { $0.contains("\n") || $0.contains("\r") || $0.contains("\0") }) else {
            throw AIError.invalid("snapshot")
        }
        if !full, let received, lastPrepared?.id == received.id, lines == received.lines { return received }
        guard issued[snapshotID] == nil, (lastPrepared?.sequence ?? 0) < Int.max else { throw AIError.conflict }
        let isFull = full || received == nil || lastPrepared?.id != received?.id
        var common = 0
        if !isFull, let received {
            while common < min(lines.count, received.lines.count), lines[common] == received.lines[common] { common += 1 }
        }
        let snapshot = AIContextSnapshot(id: snapshotID, meetingID: meetingID, streamID: streamID,
            sessionGeneration: sessionGeneration, sequence: (lastPrepared?.sequence ?? 0) + 1,
            previousSnapshotID: isFull ? nil : received?.id, kind: isFull ? .full : .update,
            fileURL: outputDirectory.appendingPathComponent(".kikigaki-context").appendingPathComponent(meetingID.uuidString)
                .appendingPathComponent(snapshotID.uuidString + ".md"), readStartLine: common + 1, lines: lines)
        issued[snapshotID] = snapshot; lastPrepared = snapshot
        return snapshot
    }

    /// 受領基準との比較だけを行う。snapshot再利用時のreadLineCountや未受領のprepareに依存しない。
    /// 末尾を削除して読む行数が0になる訂正も変更として数える。
    public func hasChanges(lines: [String]) -> Bool {
        lines != (received?.lines ?? [])
    }

    public mutating func acknowledge(snapshotID: UUID, streamID: UUID, sessionGeneration: Int) throws {
        guard streamID == self.streamID, sessionGeneration == self.sessionGeneration,
              let snapshot = issued[snapshotID] else { throw AIError.mismatch }
        if snapshot.sequence > (received?.sequence ?? 0) { received = snapshot }
    }
}
