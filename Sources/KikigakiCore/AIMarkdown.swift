import Foundation

public enum AIMarkdown {
    private struct Line {
        let date: Date
        let kind: Int // 同時刻は人間、送信印、返送印の順
        let order: Int
        let text: String
    }

    static func transcriptLines(_ meeting: MeetingMarkdown.Meeting, timeZone: TimeZone) -> [String] {
        // 既存の手動保存では発話順も含めて従来どおり。
        guard let ai = meeting.ai, !ai.questions.isEmpty else {
            return meeting.utterances.map { "- " + TranscriptRenderer.markdownLine($0, names: meeting.names, timeline: meeting.timeline, timeZone: timeZone) }
        }
        let lines = meeting.utterances.enumerated().map { index, utterance in
            Line(date: TranscriptRenderer.date(for: utterance, timeline: meeting.timeline), kind: 0, order: index,
                 text: "- " + TranscriptRenderer.markdownLine(utterance, names: meeting.names, timeline: meeting.timeline, timeZone: timeZone))
        }
        var marks: [Line] = []
        var attached: [Int: [Line]] = [:]
        for question in ai.questions {
            let number = question.request.number
            if let sent = question.sendAttemptedAt {
                let label = (question.state == .deliveryUnknown ? "AIへ・送達不明" : "AIへ")
                    + (question.request.trigger == .scheduled ? "(自動)" : "")
                let line = Line(date: sent, kind: 1, order: number,
                    text: "- [\(stamp(sent, relativeTo: meeting.startedAt, timeZone: timeZone))] \(label) #\(number) → AIとのやりとり")
                if let index = question.request.voiceAnchorIndex(in: meeting.utterances) { attached[index, default: []].append(line) }
                else { marks.append(line) }
            }
            if let result = question.result, let received = question.resultReceivedAt {
                let label = result.kind == .needsInput ? "AIからの確認" : result.kind == .failed ? "AI失敗" : "AIから"
                marks.append(Line(date: received, kind: 2, order: question.resultOrder ?? 0,
                    text: "- [\(stamp(received, relativeTo: meeting.startedAt, timeZone: timeZone))] \(label) #\(number) → AIとのやりとり"))
            }
        }
        marks.sort {
            if $0.date != $1.date { return $0.date < $1.date }
            if $0.kind != $1.kind { return $0.kind < $1.kind }
            return $0.order < $1.order
        }
        // 会話行は音声位置の順を崩さない。postedAtで全文をsortすると、replayや
        // 壁時計の変更時に手入力だけ末尾へ飛ぶため、AIの印だけ日時順で差し込む。
        var rendered: [String] = []
        var markIndex = 0
        for line in lines {
            while markIndex < marks.count, marks[markIndex].date < line.date {
                rendered.append(marks[markIndex].text)
                markIndex += 1
            }
            rendered.append(line.text)
            rendered += attached[line.order, default: []].sorted {
                $0.date == $1.date ? $0.order < $1.order : $0.date < $1.date
            }.map(\.text)
        }
        rendered += marks.dropFirst(markIndex).map(\.text)
        return rendered
    }

    public static func section(_ conversation: AIConversation, timeZone: TimeZone = .current) -> String {
        guard !conversation.questions.isEmpty else { return "" }
        // 世代は宛先ごとに進むので、枠ごとに最大を取る。全体の最大で見ると、
        // 片方の宛先を作り直しただけで、もう片方の返事まで旧接続扱いになる。
        var generations: [Int?: Int] = [:]
        for question in conversation.questions {
            let participant = question.request.envelope.participant
            generations[participant.profileSlot] = max(generations[participant.profileSlot] ?? 1, participant.sessionGeneration)
        }
        var lines = ["## AIとのやりとり"]
        let applied = conversation.replacementSuggestions.isEmpty
            ? [] : Set(conversation.appliedReplacementSuggestions.map(\.event.eventID))
        for question in conversation.questions {
            let request = question.request
            let envelope = request.envelope
            let participant = envelope.participant
            lines += ["", "### AI #\(request.number)", ""]
            if let sent = question.sendAttemptedAt {
                lines.append("- 送信: " + date(sent, timeZone: timeZone) + (request.trigger == .scheduled ? " (自動)" : ""))
            }
            lines.append("- 宛先: " + oneLine(participant.participantName))
            if request.trigger == .scheduled, let heading = participant.boardHeading {
                lines.append("- 送信文: 「" + oneLine(BoardPrompt.summary(heading: heading)) + "」")
                lines.append("- プロンプト: KIKIGAKI docs/board.md。差し替え時の全文は保存済みrequestを参照")
            } else {
                lines.append("- 送信文: 「" + oneLine(request.displayQuestion.isEmpty ? "会話末尾の送信文" : request.displayQuestion) + "」")
            }
            let range = envelope.readLineCount == 0 ? "読む行数0" : "\(envelope.readStartLine)〜\(envelope.totalLineCount)行"
            let times = request.timeRange.map { "(\($0.start)〜\($0.end))" } ?? ""
            lines.append("- 対象: \(range)\(times)" + (participant.tentativeTail == nil ? "" : "。暫定末尾を含む"))
            lines.append("- 作業許可: " + (participant.workAllowed ? "あり" : "なし"))
            for event in conversation.speakerAssignments where event.requestID == request.id {
                let confidence = event.isLowConfidence ? "確度: 低、" : ""
                lines.append("- 話者の割当: \(event.slot) → \(oneLine(event.name))(\(confidence)根拠: \(oneLine(event.evidence)))")
            }
            for suggestion in conversation.replacementSuggestions where suggestion.event.requestID == request.id {
                let event = suggestion.event
                // 返事の行が出ない依頼の提案は本文に当てていないので、「未確定」「この会議だけ」と書かない。
                // 「この会議だけ」と決めた後に依頼を取り消した場合も当てていない。
                // 未確定は本文に当てていることも書く。「この会議だけ」と決めた提案と見分ける
                // 提案の一部か打ち直した語を登録したときは、辞書に入れた組も書く
                let label = suggestion.decision == .registered
                    ? suggestion.label + (suggestion.registeredPair.map { "した組: \($0.text)" } ?? "")
                    : suggestion.appliesToMeeting && !applied.contains(event.eventID) ? "当てていない"
                    : suggestion.decision == .pending ? "未確定、この会議に当てた" : suggestion.label
                lines.append("- 辞書の提案: \(event.misheard) → \(event.correct)(\(label)、根拠: \(oneLine(event.evidence.trimmingCharacters(in: .whitespacesAndNewlines))))")
            }
            if let alert = question.alert {
                lines.append("- アラート: " + alert.event.oneLine)
                lines.append("- アラートの確認: " + (alert.acknowledgedAt.map { date($0, timeZone: timeZone) } ?? "未確認"))
            }
            if let accepted = question.acceptance { lines.append("- 受領: " + date(accepted.recordedAt, timeZone: timeZone)) }
            if let result = question.result {
                lines.append("- 返事: " + date(result.recordedAt, timeZone: timeZone))
                if question.cancelledAt != nil { lines.append("- 補足: 取消後の返事") }
                if participant.sessionGeneration < generations[participant.profileSlot] ?? 1 {
                    lines.append("- 補足: 旧接続からの返事")
                }
                if AIQuestion.isAnswered(question, in: conversation.questions) {
                    lines.append("- 確認: " + (question.resolution?.label ?? "返答済み"))
                }
                if result.kind == .needsInput, question.resolution == nil { lines.append("- 状態: 確認待ち") }
                if result.kind == .failed { lines.append("- 状態: 失敗") }
                lines += ["", "#### 返事", "", result.body ?? ""]
                if let evidence = question.resolution?.event?.evidence { lines += ["", evidence.answerLine] }
            } else {
                lines.append("- 状態: " + label(question.state))
                if let failure = question.failure { lines += ["", "#### 返事", "", failure] }
            }
            for appendix in question.appendices {
                let state: String
                if question.hasApplied(appendix) { state = "反映済み" }
                else if let id = appendix.forwardedRequestID,
                        let number = conversation.questions.first(where: { $0.request.id == id })?.request.number { state = "#\(number)へ送り直し" }
                else { state = question.result == nil ? "返事待ち" : "送り直し待ち" }
                var context = Array(appendix.snapshot.lines.dropFirst(appendix.snapshot.readStartLine - 1))
                if let tail = appendix.tentativeTail { context.append("暫定末尾: " + tail.text) }
                let text = ([appendix.question] + context).joined(separator: "\n")
                // 会話にフェンスが含まれていても内容を変えず保存する。
                let longest = text.split(whereSeparator: { $0 != "`" }).map(\.count).max() ?? 0
                let fence = String(repeating: "`", count: max(3, longest + 1))
                lines += ["", "#### 追記 \(appendix.number)", "", "- 送信: " + date(appendix.sentAt, timeZone: timeZone), "- 状態: " + state,
                          "", fence + "text", text, fence]
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func label(_ state: AIQuestionState) -> String {
        switch state {
        case .prepared: return "送信準備済み"
        case .submitted: return "受領未確認"
        case .accepted: return "返事待ち"
        case .needsInput: return "確認待ち"
        case .answered: return "返事済み"
        case .failed: return "失敗"
        case .deliveryUnknown: return "送達不明"
        case .cancelled: return "取消"
        }
    }

    private static func oneLine(_ text: String) -> String { text.components(separatedBy: .newlines).joined(separator: " ") }
    private static func date(_ value: Date, timeZone: TimeZone) -> String {
        formatted(value, format: "yyyy-MM-dd HH:mm:ss Z", timeZone: timeZone)
    }
    private static func stamp(_ value: Date, relativeTo start: Date, timeZone: TimeZone) -> String {
        let sameDay = formatted(value, format: "yyyy-MM-dd", timeZone: timeZone) == formatted(start, format: "yyyy-MM-dd", timeZone: timeZone)
        return formatted(value, format: sameDay ? "HH:mm:ss" : "yyyy-MM-dd HH:mm:ss", timeZone: timeZone)
    }
    private static func formatted(_ value: Date, format: String, timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = timeZone; formatter.dateFormat = format
        return formatter.string(from: value)
    }
}
