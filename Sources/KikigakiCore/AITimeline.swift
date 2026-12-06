import Foundation

/// AIの送信と返事を、人の発話と同じ列へ並べるための位置と表示値を決める。
/// AIはUtteranceにしないので `TranscriptEntries.merge` へは混ぜず、ここで位置だけを解決する。
/// AppKit型・色・フォント・時刻の書式は持たない。時刻はDateのまま返す。
public enum AITimeline {
    /// 置き場所。afterUtteranceは声の送信だけが使い、解決できなければ日時順へ落とす。
    public enum Anchor: Equatable, Sendable {
        case afterUtterance(Int)
        case at(Date)
        /// 返事待ち。送信時刻の位置ではなく常に末尾側へ置く。上へ跳ねさせないための規則。
        case tail
    }

    public enum ReplyState: Equatable, Sendable { case waiting, answered, needsInput }

    public enum Kind: Equatable, Sendable {
        /// 細い1行。automatic は定期自動送信。
        case sendLine(automatic: Bool)
        /// 人側の送信行。問い欄へ入力した手動送信と、確認への返答だけが使う。
        case sendRow
        case reply(ReplyState)
        /// returned はモデルが返した失敗報告。送信そのものができなかった失敗と区別する。
        case failure(reason: String, returned: Bool)
    }

    public struct Item: Equatable, Sendable {
        public let requestID: UUID
        public let number: Int
        public let participantName: String
        public let automatic: Bool
        public let kind: Kind
        public let anchor: Anchor
        /// 直前に置く発話の添字。-1は全ての発話より前。
        public let slot: Int
        /// 送信は送信時刻、返事と失敗は到着時刻。到着が無ければ送信時刻。返事待ちだけnil。
        public let date: Date?
        /// 送信試行から結果到着までの秒数。表示専用で、失敗・取消・時刻欠損ではnil。
        public let durationSeconds: Int?
        /// 送信の行では送信文そのもの。返事の行では上へ添える1行引用で、手動typedのときだけ非空。
        /// 送信の行と返事の行が隣り合うときは、同じ文が2回続くので引用を空にする。
        public fileprivate(set) var question: String
        public let parentNumber: Int?
        public let body: String
        public let notes: [String]
        /// 送信の対象範囲。tooltipへ出す。
        public let timeRange: AIContextTimeRange?
        public let needsAnswer: Bool
        /// 送信の行に取消を出すか。送達不明は返事の行を作らないので、ここでしか取り消せない。
        public let canCancel: Bool
        public var resolution: AIQuestionResolution? = nil
        /// 返事の行に付いたアラート。注記には混ぜず、本文の下へ付随物として出す。
        /// 返事の行が無い送達不明・取消の依頼は、送信の行の注記に出すのでここはnil。
        public var alert: AIAlertRecord? = nil

        public var isSend: Bool {
            switch kind {
            case .sendLine, .sendRow: return true
            case .reply, .failure: return false
            }
        }
        /// 行ビューの再利用キー。返事待ちと返事、失敗の帯は同じ `/reply` を使い、
        /// 到着で行が生まれ直して高さが跳ねることを防ぐ。
        public var rowID: String { requestID.uuidString + (isSend ? "/send" : "/reply") }
    }

    /// 表示順に並べた要素を返す。`slot` の昇順で、同じslotの中もこの順で置ける。
    /// - generation: そのrequestを送った宛先の現在の世代。旧接続からの返事の注記に使う。
    /// - endedAt: 録音を停止した日時。これ以後に届いた返事は末尾へ置く。
    /// 返事待ちの接続状態はAIProgressへ一本化する。世代はrequestの宛先ごとに引く。
    public static func items(conversation: AIConversation?, utterances: [Utterance], timeline: MeetingTimeline,
                             generation: (AIRequest) -> Int? = { _ in 1 }, endedAt: Date? = nil) -> [Item] {
        guard let conversation else { return [] }
        let dates = utterances.map { TranscriptRenderer.date(for: $0, timeline: timeline) }
        var built: [(item: Item, rank: Int, sortDate: Date, side: Int, order: Int)] = []
        for question in conversation.questions {
            let request = question.request
            let participant = request.envelope.participant
            let automatic = request.trigger == .scheduled
            let sendDate = question.sendAttemptedAt ?? participant.capturedAt
            let parentNumber = participant.inReplyToRequestID.flatMap { id in
                conversation.questions.first { $0.request.id == id }?.request.number
            }

            // 送信の形は question_source だけでは決まらない。自動送信はtypedだが細い1行にする。
            let sendKind: Kind = automatic ? .sendLine(automatic: true)
                : participant.questionSource == .voice ? .sendLine(automatic: false) : .sendRow
            let voiceIndex = request.voiceAnchorIndex(in: utterances)
            let sendAnchor: Anchor = voiceIndex.map { .afterUtterance($0) } ?? .at(sendDate)
            var sendNotes = ["\(request.envelope.readLineCount)発言"]
            if !participant.workAllowed { sendNotes.append("作業許可なし") }
            if participant.tentativeTail != nil { sendNotes.append("暫定末尾を含む") }
            switch question.state {
            case .deliveryUnknown where question.sendAttemptedAt != nil: sendNotes.append("送達不明")
            case .prepared: sendNotes.append("送信準備中")
            case .cancelled where question.result == nil: sendNotes.append("取消")
            default: break
            }
            let replyRow = replyKind(question)
            // 返事の行が無い送達不明・取消の依頼でも、アラートは送信の行で見えるようにする。
            if replyRow == nil, let alert = question.alert { sendNotes.append(alert.note()) }
            built.append((Item(requestID: request.id, number: request.number, participantName: participant.participantName,
                               automatic: automatic, kind: sendKind, anchor: sendAnchor,
                               slot: slot(for: sendAnchor, dates: dates, endedAt: endedAt), date: sendDate, durationSeconds: nil,
                               question: request.displayQuestion, parentNumber: parentNumber, body: "",
                               notes: sendNotes, timeRange: request.timeRange, needsAnswer: false,
                               // 送達不明は「考え中…」を出さないので、取消はこの行に置くしかない。
                               canCancel: question.state == .deliveryUnknown && question.isAwaitingResult),
                          rank: rank(sendAnchor), sortDate: sendDate, side: 0, order: request.number))

            guard let reply = replyRow else { continue }
            let waiting = reply == .reply(.waiting)
            let arrival = question.resultReceivedAt ?? sendDate
            let anchor: Anchor = waiting ? .tail : .at(arrival)
            var notes: [String] = []
            if waiting { notes.append("追記 \(question.appendices.count)件") }
            else {
                for appendix in question.appendices {
                    if question.hasApplied(appendix) { notes.append("追記 \(appendix.number): 反映済み") }
                    else if let id = appendix.forwardedRequestID,
                            let number = conversation.questions.first(where: { $0.request.id == id })?.request.number {
                        notes.append("追記 \(appendix.number): #\(number)へ送り直し")
                    } else { notes.append("追記 \(appendix.number): 送り直し待ち") }
                }
            }
            if question.cancelledAt != nil { notes.append("取消後の返事") }
            if !waiting, let generation = generation(request), participant.sessionGeneration < generation {
                notes.append("旧接続からの返事")
            }
            // どの依頼で返したかを番号で結ぶ。「返答済み」だけでは往復を追えない。
            // 失敗・取消で終わった返答は返答済みと数えないので注記も出さない。
            if AIQuestion.isAnswered(question, in: conversation.questions), let child = question.answeredByRequestID,
               let number = conversation.questions.first(where: { $0.request.id == child })?.request.number {
                notes.append("#\(number)で返答")
            }
            // 引用は手動typedの送信だけに添える。声は発話そのものが送信文で、自動は毎回同じ定型文になる。
            let quote = sendKind == .sendRow ? request.displayQuestion : ""
            built.append((Item(requestID: request.id, number: request.number, participantName: participant.participantName,
                               automatic: automatic, kind: reply, anchor: anchor,
                               slot: slot(for: anchor, dates: dates, endedAt: endedAt),
                               date: waiting ? nil : arrival, durationSeconds: durationSeconds(for: question),
                               question: quote, parentNumber: parentNumber, body: question.result?.body ?? "",
                               notes: notes, timeRange: request.timeRange,
                               needsAnswer: question.state == .needsInput
                                 && !AIQuestion.isAnswered(question, in: conversation.questions),
                               canCancel: false, resolution: question.resolution, alert: question.alert),
                          rank: rank(anchor), sortDate: arrival, side: 1,
                          // 返事同士は記録順。記録の無い送信前失敗は同着の先頭へ置く。
                          order: question.resultOrder ?? -1))
        }
        // 同じslotの中は afterUtterance → 日時順 → 末尾。同着は送信を先にし、
        // 送信はrequest番号、返事は記録順で決める。最後は生成順で必ず全順序にする。
        var ordered = built.enumerated().sorted { left, right in
            let (a, b) = (left.element, right.element)
            if a.item.slot != b.item.slot { return a.item.slot < b.item.slot }
            if a.rank != b.rank { return a.rank < b.rank }
            if a.rank != 0, a.sortDate != b.sortDate { return a.sortDate < b.sortDate }
            if a.rank != 2, a.side != b.side { return a.side < b.side }
            if a.order != b.order { return a.order < b.order }
            if a.item.number != b.item.number { return a.item.number < b.item.number }
            return left.offset < right.offset
        }.map(\.element.item)
        // 引用は「間に発話が入っても何への返事か読める」ための添え物なので、
        // 送信の行のすぐ下に返事が来るときは同じ文が2回続くだけになる。落とす。
        for index in ordered.indices.dropFirst() where !ordered[index].question.isEmpty && !ordered[index].isSend {
            let previous = ordered[index - 1]
            // 同じslotで隣り合うときだけ。slotが違えば間に発話が入る。
            if previous.isSend, previous.requestID == ordered[index].requestID, previous.slot == ordered[index].slot {
                ordered[index].question = ""
            }
        }
        return ordered
    }

    private static func durationSeconds(for question: AIQuestion) -> Int? {
        guard question.state == .answered || question.state == .needsInput,
              let sent = question.sendAttemptedAt, let arrived = question.resultReceivedAt else { return nil }
        let interval = arrived.timeIntervalSince(sent)
        guard interval.isFinite, interval < Double(Int.max) else { return nil }
        // 進行文の経過と同じく小数秒を切り捨て、時計の巻き戻りは0秒にする。
        return Int(max(0, interval))
    }

    /// 返事の行を出す依頼か。置換辞書の提案はこの行の下に並ぶので、行の出ない依頼の提案は会議に当てない
    public static func showsReply(_ question: AIQuestion) -> Bool { replyKind(question) != nil }

    private static func replyKind(_ question: AIQuestion) -> Kind? {
        // 取消後に届いた失敗は状態がcancelledのまま残るので、結果の種類も見る。
        if question.state == .failed || question.result?.kind == .failed {
            let returned = question.result?.kind == .failed
            let text = question.failure ?? question.result?.body ?? question.result?.reason ?? ""
            let line = text.components(separatedBy: .newlines).first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            return .failure(reason: line ?? "原因不明", returned: returned)
        }
        if let result = question.result { return .reply(result.kind == .needsInput ? .needsInput : .answered) }
        // 送達不明は成否が分からないので「考え中…」を出さない。送信の行の注記に留める。
        guard question.isAwaitingResult, question.state != .deliveryUnknown else { return nil }
        return .reply(.waiting)
    }

    private static func rank(_ anchor: Anchor) -> Int {
        switch anchor {
        case .afterUtterance: return 0
        case .at: return 1
        case .tail: return 2
        }
    }

    private static func slot(for anchor: Anchor, dates: [Date], endedAt: Date?) -> Int {
        switch anchor {
        case let .afterUtterance(index): return index
        case let .at(date):
            // 停止後に届いたものは、時計が巻き戻っていても末尾へ置く。
            if let endedAt, date >= endedAt { return dates.count - 1 }
            // 「最初にdateより新しい発話の手前」。発話の日時は音声位置と投稿順で並ぶので
            // 単調とは限らず、最後の一致で探すと間の発話を飛び越えてしまう。
            // 同時刻は人が先で、AIはその後ろへ付く。
            return (dates.firstIndex { $0 > date } ?? dates.count) - 1
        case .tail: return dates.count - 1
        }
    }
}
