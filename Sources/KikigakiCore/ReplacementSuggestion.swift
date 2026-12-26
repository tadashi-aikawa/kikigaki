import Foundation

/// AIが置換辞書へ提案する聞き違い。仕様は docs/ai-participant.md の「置換辞書の提案」
///
/// 提案はその会議にだけすぐ当て、辞書ファイルへは人が「登録」したものだけを書く。
/// 辞書は以後の全ての会議に効くので、AIの誤った提案を確かめないまま広げない。

/// requestへ固定する提案の前提。人が却下した組を渡し、同じ聞き違いを提案し直させない。
/// 登録済みと提案中の語は、送る会話の本文で既に置き換わっているので渡さない。
public struct ReplacementSuggestionContext: Codable, Equatable, Sendable {
    public typealias Pair = ReplacementPair
    public let rejected: [Pair]
    public init(rejected: [Pair] = []) { self.rejected = rejected }
    public func validate() throws {
        guard rejected.allSatisfy({ AIReplacementEvent.validWord($0.misheard) && AIReplacementEvent.validWord($0.correct) }),
              Set(rejected.map(\.misheard)).count == rejected.count else { throw AIError.invalid("replacement suggestion") }
    }
}

public enum ReplacementSuggestionPrompt {
    public static let builtIn = """
    ## 置換辞書の提案
    participant.replacement_suggestion があるときだけ、通常の依頼に加えて、書き起こしの聞き違いを置換辞書へ提案してください。
    対象は、音声認識が音の似た別の語に聞き違えたと、会話の流れから判断できる箇所です。例は、技術用語・製品名・人名・社内の用語が別の語になっている箇所です。
    話し手自身の言い間違い、言い回しの好み、文法、句読点は対象にしません。確信が持てないものは提案しません。
    --misheard は会話の本文に書かれている文字のまま、--correct は正しい語を書きます。
    普通の語を含む聞き違いは、前後の文字ごと長めに書いてください。例は「時期→次期」でなく「時期リリース→次期リリース」です。辞書は以後の会議にも効くため、短いと普通の語まで置き換わります。
    人が登録したとき、辞書には --register-misheard と --register-correct の部分だけが入ります。--misheard と --correct のうち、固有名詞や用語の聞き違いにあたる文字だけを、そのまま抜き出して両方に書いてください。例は「私はミネルバというサイトを→私はミネルヴァというサイトを」に対する「ミネルバ→ミネルヴァ」です。
    抜き出した聞き違いが普通の語になるときは、--register-misheard と --register-correct を付けないでください。提案の全体が辞書に入ります。例は「時期リリース→次期リリース」です。抜き出した「時期」は普通の語です。
    抜き出した聞き違いがほかの人の姓になるときは、「神内さん→陣内さん」のように敬称まで含めてください。
    rejected にある組は、人が却下したものです。同じ聞き違いを提案しないでください。
    既に置き換わった語は、会話の本文に正しい語で出ています。提案し直す必要はありません。
    1回の依頼で提案するのは10件までです。
    accept の後、progress --replying と reply の前に、提案ごとに同梱CLIの replacement を呼んでください。作業許可が無効でも replacement は返せます。
    --session、--request、--token はこの依頼の固定値です。
    根拠は会話の行を [HH:MM:SS] 付きで引用し、聞き違いと判断した理由を1文添えて stdin へ渡してください。根拠はUTF-8で2 KiB以内です。
    提案した組は reply の本文に書かなくてかまいません。KIKIGAKIが返事の下に並べます。
    """
}

/// 内蔵節を問いの末尾へ付ける。話者名の割当と置換辞書の提案は、この順で並べる。
public enum AIBuiltInPrompts {
    public static func compose(question: String, identification: SpeakerIdentification?,
                               replacements: ReplacementSuggestionContext?) -> String {
        let sections = [identification.map { _ in SpeakerIdentificationPrompt.builtIn },
                        replacements.map { _ in ReplacementSuggestionPrompt.builtIn }].compactMap { $0 }
        return ([question].filter { !$0.isEmpty } + sections).joined(separator: "\n\n")
    }

    /// 内蔵節が問いへ足す大きさ。追記の送り直しで、分ける大きさから差し引く。
    public static func overhead(identification: SpeakerIdentification?, replacements: ReplacementSuggestionContext?) -> Int {
        guard identification != nil || replacements != nil else { return 0 }
        return compose(question: "_", identification: identification, replacements: replacements).utf8.count - 1
    }
}

/// 別イベント。返事・受領・進行・宛先ボタンの状態には数えない。
/// 1つの依頼に `maxPerRequest` 件まで。ファイル名の番号はCLIが空いている番号を選ぶので、AIは番号を指定しない。
public struct AIReplacementEvent: Codable, Equatable, Sendable {
    public static let evidenceBytes = 2048
    public static let maxPerRequest = 10
    public static let wordLimit = 64
    public let schemaVersion: Int
    public let eventID: String
    public let kind: String
    public let meetingID: UUID
    public let requestID: UUID
    public let sessionGeneration: Int
    public let snapshotID: UUID
    public let recordedAt: Date
    public let index: Int
    public let misheard: String
    public let correct: String
    public let evidence: String
    /// 辞書へ登録する部分として、提案したAIが選んだ組。欠損は提案の全体
    public let part: ReplacementPair?
    public var pair: ReplacementPair { .init(misheard: misheard, correct: correct) }
    public var filename: String { Self.filename(requestID: requestID, index: index) }
    public static func filename(requestID: UUID, index: Int) -> String { "\(requestID.uuidString).replacement.\(index).json" }

    /// `part` が提案の2つの語の同じ箇所を指していなければ、提案は捨てずに全体を登録する部分とする。人がドラッグで直せるため
    public init(request: AIRequest, index: Int, misheard: String, correct: String, part: ReplacementPair? = nil,
                evidence: String, recordedAt: Date) throws {
        // 文字の対応は、長さを確かめた異なる2つの語でだけ取る
        guard Self.validWord(misheard), Self.validWord(correct), misheard != correct else { throw AIError.mismatch }
        schemaVersion = 1; kind = "replacement"; self.index = index
        self.misheard = misheard; self.correct = correct; self.evidence = evidence; self.recordedAt = recordedAt
        let pair = ReplacementPair(misheard: misheard, correct: correct)
        self.part = part.flatMap { $0 != pair && ReplacementAlignment(pair).selection(for: $0) != nil ? $0 : nil }
        requestID = request.id; meetingID = request.envelope.meetingID; snapshotID = request.envelope.snapshotID
        sessionGeneration = request.envelope.participant.sessionGeneration
        eventID = "\(requestID.uuidString)/replacement/\(index)"
        try validate(for: request)
    }

    public func validate(for request: AIRequest) throws {
        try request.validate()
        guard schemaVersion == 1, kind == "replacement", meetingID == request.envelope.meetingID,
              requestID == request.id, snapshotID == request.envelope.snapshotID,
              sessionGeneration == request.envelope.participant.sessionGeneration,
              (1...Self.maxPerRequest).contains(index),
              eventID == "\(requestID.uuidString)/replacement/\(index)", recordedAt.timeIntervalSince1970.isFinite,
              request.envelope.participant.replacementSuggestion != nil,
              Self.validWord(misheard), Self.validWord(correct), misheard != correct else { throw AIError.mismatch }
        // 2つの語の同じ箇所かは見ない。対応の取り方を後で変えたときに、保存済みの会議を読めなくしないため。
        // 同じ箇所でない組は、使うときに全体へ読み替える
        if let part {
            guard Self.validWord(part.misheard), Self.validWord(part.correct), part.misheard != part.correct,
                  misheard.contains(part.misheard), correct.contains(part.correct) else { throw AIError.mismatch }
        }
        try AIValidation.text(evidence, limit: Self.evidenceBytes, nonempty: true)
    }

    /// 辞書に書ける1行の語。前後の空白は語の一部として残さないので、空白で始まる・終わる語も拒む。
    public static func validWord(_ word: String) -> Bool {
        AIValidation.singleLine(word) && word == word.trimmingCharacters(in: .whitespaces) && word.count <= wordLimit
    }

    /// 同じ番号への再実行で、同じ内容なら最初のイベントを保持する。時刻は同一性に含めない。
    public func sameContent(as other: Self) -> Bool {
        schemaVersion == other.schemaVersion && eventID == other.eventID && kind == other.kind
            && meetingID == other.meetingID && requestID == other.requestID && snapshotID == other.snapshotID
            && sessionGeneration == other.sessionGeneration && index == other.index
            && misheard.utf8.elementsEqual(other.misheard.utf8) && correct.utf8.elementsEqual(other.correct.utf8)
            && evidence == other.evidence && part == other.part
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version", eventID = "event_id", kind, meetingID = "meeting_id"
        case requestID = "request_id", snapshotID = "snapshot_id", sessionGeneration = "session_generation"
        case recordedAt = "recorded_at", index, misheard, correct, evidence, part
    }
}

/// 取り込んだ提案と、人の決定。
public struct AIReplacementSuggestion: Codable, Equatable, Sendable {
    public enum Decision: String, Codable, Sendable {
        /// まだ決めていない。その会議にだけ当てている
        case pending
        /// 辞書ファイルへ書いた
        case registered
        /// 却下した。その会議でも元の文字へ戻す
        case rejected
        /// 見たうえで、その会議にだけ当てると決めた。辞書ファイルへは書かない。
        /// まだ見ていない提案と見分けるため。当て方は未確定と同じ
        case meetingOnly = "meeting_only"
    }
    public let event: AIReplacementEvent
    /// 提案したAIの名前。requestの固定値
    public let participant: String
    public private(set) var decision: Decision
    public private(set) var decidedAt: Date?
    /// 辞書ファイルへ書いた組。提案の全体と違うときだけ持つ。旧データと、全体を登録したものは欠損
    public private(set) var registeredPair: ReplacementPair?
    /// `registeredPair` が提案の同じ箇所の組か。決めた時点で判定して残す。対応の取り方を後で変えても、会議の文字を変えないため
    public private(set) var registeredPart: Bool?

    public init(event: AIReplacementEvent, participant: String) {
        self.event = event; self.participant = participant; decision = .pending
    }

    /// `pair` は辞書ファイルへ書いた組。省けば提案の全体
    public mutating func decide(_ decision: Decision, registering pair: ReplacementPair? = nil, at date: Date) throws {
        guard self.decision == .pending, decision != .pending, date.timeIntervalSince1970.isFinite else {
            throw AIError.invalidTransition
        }
        var next = self
        next.decision = decision; next.decidedAt = date
        next.registeredPair = decision == .registered && pair != event.pair ? pair : nil
        next.registeredPart = next.registeredPair.map { ReplacementAlignment(event.pair).selection(for: $0) != nil }
        try next.validate()
        self = next
    }

    public func validate() throws {
        guard (decision == .pending) == (decidedAt == nil),
              decidedAt?.timeIntervalSince1970.isFinite ?? true,
              (registeredPair == nil) == (registeredPart == nil),
              registeredPair.map({ decision == .registered && AIValidation.singleLine($0.misheard)
                  && AIValidation.singleLine($0.correct) }) ?? true else { throw AIError.invalid("replacement decision") }
    }

    /// 根拠を1行にしたもの。行のツールチップに出す
    public var evidenceLine: String { event.evidence.components(separatedBy: .newlines).joined(separator: " ") }

    public var label: String {
        switch decision {
        case .pending: return "未確定"
        case .registered: return "辞書に登録"
        case .rejected: return "却下"
        case .meetingOnly: return "この会議だけ"
        }
    }

    /// その会議の本文に提案の全体を当てるか。未確定と「この会議だけ」と、一部だけを辞書へ登録したもの。
    /// 一部だけを登録したときに外すと、辞書に入れなかった食い違いが元の文字へ戻ってしまう。
    /// 語を打ち直して登録したものは、提案と別の置き換えなので外す
    public var appliesToMeeting: Bool {
        switch decision {
        case .pending, .meetingOnly: return true
        case .rejected: return false
        case .registered: return registeredPart ?? false
        }
    }
}

extension AIConversation {
    /// 会議に当てる提案。`appliesToMeeting` のうち、返事の行が出ている依頼のもの。
    /// 取り消した依頼や送達不明の依頼は返事の行が出ず「登録」「却下」を置けないので、その提案は当てない。後から返事が届けば当てる
    public var appliedReplacementSuggestions: [AIReplacementSuggestion] {
        visibleReplacementSuggestions.filter(\.appliesToMeeting)
    }
    /// フッターの「要判断」とその一覧に出す提案。書き起こしウィンドウに出す提案のうち、まだ決めていないもの。届いた順
    public var pendingReplacementSuggestions: [AIReplacementSuggestion] {
        visibleReplacementSuggestions.filter { $0.decision == .pending }
    }
    /// 書き起こしウィンドウに出す提案。返事の行が出ている依頼のもので、決めた後も返事の行の下に残す。届いた順
    public var visibleReplacementSuggestions: [AIReplacementSuggestion] {
        guard !replacementSuggestions.isEmpty else { return [] }
        let shown = Set(questions.filter(AITimeline.showsReply).map(\.request.id))
        return replacementSuggestions.filter { shown.contains($0.event.requestID) }
    }
}

public enum ReplacementSuggestions {
    /// 取り込む前の判定。AIの申告した文字が、今の会議の置き換える前の本文にあるか、引用した時刻の行があるか、
    /// 辞書と既存の提案に同じ聞き違いが無いかを見る。意味の正しさはAIに課した規則と人の確認に委ねる。
    public static func check(_ event: AIReplacementEvent, dictionary: ReplacementDictionary,
                             existing: [AIReplacementSuggestion], originals: [String], lines: [String]) throws {
        // 辞書に登録した語だけで同じ文字になる提案も取り込まない。語を登録する前の会話を読んだAIから遅れて届く
        guard dictionary.word(for: event.misheard) == nil, covering(event, by: dictionary).isEmpty else {
            throw AIError.invalid("already in dictionary")
        }
        guard !existing.contains(where: { $0.event.misheard == event.misheard }) else { throw AIError.invalid("already suggested") }
        guard originals.contains(where: { $0.contains(event.misheard) }) else { throw AIError.invalid("not in transcript") }
        guard SpeakerEvidence.exists(event.evidence, in: lines) else { throw AIError.invalid("evidence") }
    }

    /// 辞書だけで聞き違いが提案の正しい語になるときの、効いている組。同じ組が何度効いても1つにまとめる。ならなければ空
    public static func covering(_ event: AIReplacementEvent, by dictionary: ReplacementDictionary) -> [ReplacementPair] {
        let (text, replacements) = dictionary.apply(event.misheard)
        guard text == event.correct else { return [] }
        return replacements.reduce(into: []) { pairs, replacement in
            let range = NSRange(location: replacement.location, length: replacement.length)
            let pair = ReplacementPair(misheard: replacement.original, correct: (text as NSString).substring(with: range))
            if !pairs.contains(pair) { pairs.append(pair) }
        }
    }

    /// 会議にだけ当てる提案を辞書へ重ねる。辞書に同じ聞き違いがある提案は辞書を優先する。
    /// 提案の前後の文字に含まれる、別の登録済みの語も置き換える。同じ固有名詞は、ほかの提案の前後にもよく出る。
    /// 長い提案が先に一致するので、そのままではその箇所だけ登録した語が効かない
    public static func overlay(_ dictionary: ReplacementDictionary, with suggestions: [AIReplacementSuggestion]) -> ReplacementDictionary {
        var entries = dictionary.entries
        var known = Set(entries.flatMap(\.variants))
        for suggestion in suggestions where suggestion.appliesToMeeting {
            let event = suggestion.event
            guard known.insert(event.misheard).inserted else { continue }
            let alignment = ReplacementAlignment(event.pair)
            let part = (suggestion.registeredPair ?? event.part).flatMap(alignment.selection(for:))
            var word = alignment.correct(keeping: part, applying: dictionary)
            // 辞書だけで提案の正しい語になるなら、前後の文字だけに当て直して崩さない
            if word == event.misheard || !covering(event, by: dictionary).isEmpty { word = event.correct }
            if let index = entries.firstIndex(where: { $0.word == word }) {
                entries[index] = .init(word: entries[index].word, variants: entries[index].variants + [event.misheard])
            } else {
                entries.append(.init(word: word, variants: [event.misheard]))
            }
        }
        return (try? ReplacementDictionary(entries: entries)) ?? dictionary
    }

    /// 次の依頼へ渡す前提。却下した組だけを渡す
    public static func context(for suggestions: [AIReplacementSuggestion]) -> ReplacementSuggestionContext {
        var seen = Set<String>()
        return .init(rejected: suggestions.filter { $0.decision == .rejected && seen.insert($0.event.misheard).inserted }
            .map { .init(misheard: $0.event.misheard, correct: $0.event.correct) })
    }
}
