import Foundation
import KikigakiCore
import KikigakiAIIO

/// 1会議の直列トランザクション。外部起動と送信の前に意図を保存し、
/// 保存が成功するまで公開状態を変えない。回収用インスタンスには送信権限を与えない。
///
/// 会話・受信箱・保存は会議に1つのまま持ち、接続とstream履歴だけをプロファイルごとの
/// チャネルへ分ける。`AIConversation` が `request.number == index + 1` を復号時に検証しており、
/// 保存用archiveも1つの会話を前提にしているため、会話まで分けると通し番号・Markdown生成・
/// 登録簿の再設計が連鎖する。受信箱はrequest ID単位なので、そもそも分ける必要がない。
@MainActor
final class AIConversationController {
    /// プロファイル1つぶんの接続と配信履歴。世代と受領基準はここに閉じる。
    final class Channel {
        let slot: Int
        var history: AIStreamHistory
        var session: AISessionRecord?
        var connection: AIHerdrConnection?
        var connectionStatus: AIConnectionStatus = .unknown
        var configuration: ResolvedAIConfig?
        var snapshots: Set<UUID> = []
        var connecting = false
        var launchingAttempted = false
        var inputAttempted = false
        var isSending = false
        var idleSince: Date?
        /// 最後の観測で、Claudeがidleなのにagent_sessionが無かったか。状態は `unknown` へ丸めるので別に持つ
        var idleWithoutClaudeSession = false
        var hookBackgroundRunning = false
        /// 最後に観測した編集系ツールの呼び出し時刻。補助の観測で、受領・返答の根拠にしない
        var hookEditingAt: Date?
        var warning: String?
        var generation: Int { history.sessionGeneration }
        init(slot: Int, meetingID: UUID) throws {
            self.slot = slot
            history = try AIStreamHistory(meetingID: meetingID)
        }
    }

    let meetingID: UUID
    let outputDirectory: URL
    let minutes: MinutesStore
    private(set) var conversation: AIConversation
    private var recoveredRangeHistories: [Int: AIStreamHistory] = [:]
    private(set) var invalidInboxFiles: [String] = []
    /// 編集・返答へ入ったと確認できた依頼。AIの自己申告が正で、Claudeのフック観測が補助
    private(set) var progressReports: [UUID: AIProgressReport] = [:]
    private var lastScanReturnStatus: [UUID: Bool] = [:]
    var onChange: (() -> Void)?
    /// 現在表示している会議だけが返す。旧会議・再起動回収では割当を適用しない。
    var speakerContext: (() -> (names: SpeakerNames, detected: [Int], mapping: [Int: Int], lines: [String], texts: [String])?)?
    /// 追記の送り直しに同梱する話者名の割当。現在表示している会議だけが返す。
    var speakerIdentification: (() -> SpeakerIdentification?)?
    /// 保存に成功した新しい割当だけを渡す。再起動回収のcontrollerでは呼ばない。
    var onSpeakersIdentified: ((SpeakerNames, SpeakerNames) -> Void)?
    var speakerDiagnostic: (String) -> Void = { NSLog("%@", $0) }
    /// 置換辞書の提案の取り込みに使う、辞書ファイルの辞書と、置き換える前の声の本文と、整形した会話の行。
    /// 現在表示している会議だけが返す。旧会議・再起動回収では提案を取り込まない
    var replacementContext: (() -> (dictionary: ReplacementDictionary, originals: [String], lines: [String])?)?
    /// 明示的なreplay検証だけで、受信直前に人のパス指定を再現する。
    var beforeMinutesScanForReplay: (() -> Void)?
    /// 新しく取り込んだ返事。知らせるかは返答元のプロファイルの設定で決める
    var onResult: ((AIReplyNotice) -> Void)?
    /// 新しく取り込んだアラート。保存に成功したものだけを渡す
    var onAlert: ((AIAlertRecord, AIRequest) -> Void)?
    private var channels: [Int: Channel] = [:]
    private var profiles: [Int: ResolvedAIConfig] = [:]
    private let files: AIFileStore
    private let herdr: AIHerdr
    private let allowsSending: Bool
    private var monitor: AIInboxMonitor?
    private var polling: Set<Int> = []
    /// 受信箱の走査で起きた失敗。プロファイルに属さないので会議単位で持つ
    private var scanWarning: String?
    /// 後片付けで閉じたherdrのペインを持つ枠。閉じた先へは送らず、開き直さない
    private var closedSlots: Set<Int> = []
    /// 結果を取り込んだ依頼の、読み終えた進行の申告。nilは申告が無かったこと。再起動後は一度だけ読み直す
    private var settledProgress: [UUID: AIProgressReport?] = [:]
    /// 読み終えたフック観測。ファイル名ごとに1回だけ読む。どの枠のものかは毎回の走査で決め直す
    private var hookObservations: [String: AIHookObservation] = [:]
    /// 走査の頭で1回だけ一覧した受信箱のファイル名。無いファイルを1つずつ開いて確かめないために使う。
    /// 一覧の後に保存されたファイルは次の走査で拾う。一覧できなかった走査と走査の外ではnilで、1つずつ開く
    private var inboxNames: Set<String>?
    private func inInbox(_ name: String) -> Bool { inboxNames?.contains(name) ?? true }
    /// 受信箱から読んだのに取り込みを保存できなかったイベント。会議の記録に入るまで覚える
    private enum UnsavedEvent: Hashable { case result(UUID), alert(UUID), resolution(UUID) }
    private var unsavedEvents: Set<UnsavedEvent> = []
    /// 受信箱から読んだ返事・アラート・確認の返答の取り込みを保存できていないか。
    /// 会議を終えた後も、保存し直すまで再起動での回収に残す。読み直せたかではなく、会議の記録に入ったかで消す
    var hasUnsavedIngestion: Bool { !unsavedEvents.isEmpty }
    /// 会議の記録に入ったイベントを忘れる
    private func forgetSavedEvents() {
        unsavedEvents = unsavedEvents.filter { event in
            switch event {
            case .result(let id): conversation.questions.first { $0.request.id == id }?.result == nil
            case .alert(let id): conversation.questions.first { $0.request.id == id }?.alert == nil
            // 手で返答済みにした確認質問は、声の返答をもう取り込まないので忘れる
            case .resolution(let id): conversation.questions.first { $0.request.id == id }?.resolution == nil
            }
        }
    }
    /// 既定のチャネル。プロファイル未指定の呼び出しと旧requestの帰属先
    private(set) var defaultSlot = 1

    private var base: [String] { [".kikigaki-context", meetingID.uuidString, "ai"] }

    init(meetingID: UUID, outputDirectory: URL, herdr: AIHerdr, recovered: AIConversation? = nil,
         minutes: MinutesStore) throws {
        self.meetingID = meetingID; self.outputDirectory = outputDirectory; self.herdr = herdr
        self.minutes = minutes
        guard self.minutes.meetingID == meetingID else { throw AIError.mismatch }
        files = AIFileStore(root: outputDirectory); allowsSending = recovered == nil
        conversation = recovered ?? AIConversation(meetingID: meetingID)
        guard conversation.meetingID == meetingID else { throw AIError.mismatch }
        // Codableの公開入口を通し、呼び手が作った値も復元と同じ整合検証を受ける。
        _ = try AIJSON.decode(AIConversation.self, from: AIJSON.encode(conversation))
        for q in conversation.questions { try q.request.envelope.validatePaths(outputDirectory: outputDirectory) }
        // 会議Markdownが分かるので、回収したrequestの画像の置き場はこの会議のものとの完全一致で確かめる。
        // 形だけの検証では、同じ保存先の別会議の置き場への差し替えを拒めない。
        if let markdown = minutes.markdownURL {
            for q in conversation.questions {
                if let directories = q.request.envelope.imageDirectories {
                    try AIImageDirectories.validate(directories, markdownURL: markdown)
                }
            }
        }
        channels[defaultSlot] = try Channel(slot: defaultSlot, meetingID: meetingID)
        if recovered != nil {
            let perSlot = Dictionary(grouping: conversation.questions) { $0.request.envelope.participant.profileSlot ?? defaultSlot }
            for question in perSlot.values.compactMap({ $0.last }) {
                let participant = question.request.envelope.participant
                let slot = participant.profileSlot ?? defaultSlot
                let savedGeneration = try? AIJSON.decode(Int.self, from: files.read(base + ["sessions", "\(slot)", "generation.json"]))
                // 作り直したあと一度も送っていない場合、旧requestの範囲を復活させない。
                guard (savedGeneration ?? participant.sessionGeneration) <= participant.sessionGeneration else { continue }
                recoveredRangeHistories[slot] = try AIStreamHistory(meetingID: meetingID,
                    streamID: participant.streamID, sessionGeneration: participant.sessionGeneration)
            }
        }
    }

    // MARK: - チャネル

    func rangeBoundaries(slot: Int?, utterances: [Utterance]) -> AIRangeBoundaries {
        guard let slot else { return AIRangeBoundaries() }
        let questions = conversation.questions.filter { self.slot(of: $0.request) == slot }
        // 回収時は送信用historyを復元しない。保存済みrequestの現stream識別子だけを使う。
        let history: AIStreamHistory?
        if allowsSending { history = channels[slot]?.history }
        else { history = recoveredRangeHistories[slot] }
        guard let history else { return AIRangeBoundaries() }
        return AIRangeBoundaries.resolve(history: history, questions: questions, utterances: utterances)
    }

    private func channel(_ slot: Int) throws -> Channel {
        if let existing = channels[slot] { return existing }
        let created = try Channel(slot: slot, meetingID: meetingID)
        channels[slot] = created
        return created
    }
    /// 会議で使うプロファイルを登録する。送信のたびに同じ値であることを検証する。
    func register(_ profiles: [ResolvedAIConfig]) throws {
        for profile in profiles {
            if let known = self.profiles[profile.slot], known != profile { throw AIError.mismatch }
            self.profiles[profile.slot] = profile
            _ = try channel(profile.slot)
        }
        if let first = profiles.first, self.profiles[defaultSlot] == nil { defaultSlot = first.slot }
    }
    private func slot(of request: AIRequest) -> Int { request.envelope.participant.profileSlot ?? defaultSlot }
    private func questions(inSlot target: Int, generation: Int) -> [AIQuestion] {
        conversation.questions.filter {
            slot(of: $0.request) == target && $0.request.envelope.participant.sessionGeneration == generation
        }
    }

    // MARK: - 既定チャネルの読み出し(単一プロファイルの呼び出し口)

    var generation: Int { (try? channel(defaultSlot).generation) ?? 1 }
    var connection: AIHerdrConnection? { channels[defaultSlot]?.connection }
    var connectionStatus: AIConnectionStatus { connectionStatus(slot: defaultSlot) }
    var canSend: Bool { canSend(slot: defaultSlot) }
    var isSending: Bool { channels.values.contains { $0.isSending } }
    var sessionURL: URL { sessionURL(slot: defaultSlot) }
    var sessionToken: String? { channels[defaultSlot]?.session?.token }
    /// 会議のどこかで起きた警告。複数プロファイルではどのプロファイルかを添える
    var warning: String? {
        if let scanWarning { return scanWarning }
        for slot in channels.keys.sorted() {
            guard let message = channels[slot]?.warning else { continue }
            guard profiles.count > 1, let name = profiles[slot]?.name else { return message }
            return name + ": " + message
        }
        return nil
    }

    func generation(slot: Int) -> Int { channels[slot]?.generation ?? 1 }
    func connection(slot: Int) -> AIHerdrConnection? { channels[slot]?.connection }
    func connectionStatus(slot: Int) -> AIConnectionStatus { channels[slot]?.connectionStatus ?? .unknown }
    func sessionToken(slot: Int) -> String? { channels[slot]?.session?.token }
    func sessionURL(slot: Int) -> URL {
        path(AIEnvelope.sessionPath(slot: storedSlot(slot), generation: generation(slot: slot))
            .split(separator: "/").dropFirst().map(String.init))
    }
    /// 保存パスとenvelopeへ書く番号。単一プロファイルの会議は従来どおり平置きにして、
    /// 旧requestと同じ形を保つ。プロファイルを増やした会議だけ枝を切る。
    private func storedSlot(_ slot: Int) -> Int? { profiles.count > 1 || slot != defaultSlot ? slot : nil }
    /// 開ける状態のペインがある枠。閉じた後は「ペインを開く」を出さない
    func canOpenPane(slot: Int) -> Bool { channels[slot]?.connection != nil && !closedSlots.contains(slot) }
    var hasOpenPanes: Bool { channels.keys.contains { canOpenPane(slot: $0) } }
    func isPaneClosed(slot: Int) -> Bool { closedSlots.contains(slot) }
    func canSend(slot: Int) -> Bool {
        guard allowsSending, !discarded, !closedSlots.contains(slot), let channel = channels[slot] else { return false }
        if preparingAppendixRetry != slot, conversation.questions.contains(where: {
            self.slot(of: $0.request) == slot && !$0.unreflectedAppendices.isEmpty
        }) { return false }
        return !channel.isSending && !channel.connecting
            && (channel.connection == nil ? !channel.launchingAttempted : channel.connectionStatus == .idle)
            && !questions(inSlot: slot, generation: channel.generation).contains { $0.isAwaitingResult || $0.state == .prepared }
    }

    func awaitingRequest(slot: Int) -> AIQuestion? {
        guard let channel = channels[slot] else { return nil }
        return questions(inSlot: slot, generation: channel.generation).first { $0.isAwaitingResult }
    }

    func canAppend(slot: Int) -> Bool {
        guard allowsSending, !discarded, !closedSlots.contains(slot), let channel = channels[slot],
              !channel.isSending, !channel.connecting, channel.inputAttempted, channel.connection != nil,
              awaitingRequest(slot: slot) != nil else { return false }
        return channel.connectionStatus == .working || channel.connectionStatus == .idle
    }

    /// 依頼を増やさず、元の依頼で最後に送ったsnapshotを基準に追記する。
    func append(to id: UUID, lines: [String], question: String, capturedAt: Date, cutoff: Double,
                tail: AITentativeTail?, config: ResolvedAIConfig) async throws {
        let channel = try channel(config.slot)
        guard allowsSending, !discarded, !closedSlots.contains(config.slot), !channel.isSending, !channel.connecting,
              channel.inputAttempted, channel.configuration == config,
              let original = conversation.questions.first(where: { $0.request.id == id }),
              original.sendAttemptedAt != nil, slot(of: original.request) == config.slot,
              original.request.envelope.participant.sessionGeneration == channel.generation else { throw AIHerdrError.notReady }
        channel.isSending = true
        defer { channel.isSending = false; resendAppendices(); onChange?() }
        try await refreshConnection(slot: config.slot)
        guard channel.connectionStatus == .working || channel.connectionStatus == .idle,
              let target = channel.connection else { throw AIHerdrError.notReady }
        let fixed = try appendixSnapshot(lines: lines, for: original, channel: channel)
        // 返送イベントと同じミリ秒精度で比較し、保存前後の丸めで反映判定を変えない。
        let sentAt = try AIJSON.decode(Date.self, from: AIJSON.encode(Date()))
        let appendix = AIAppendix(number: original.appendices.count + 1, requestID: id, snapshot: fixed,
            question: question, capturedAt: capturedAt, audioCutoffSeconds: cutoff, tentativeTail: tail, sentAt: sentAt)
        try appendix.validate(for: original.request)
        try files.write(fixed.contents, to: [".kikigaki-context", meetingID.uuidString, fixed.id.uuidString + ".md"], replacing: false)
        let bytes = try AIJSON.encode(appendix)
        guard bytes.count <= AILimits.eventBytes else { throw AIError.tooLarge }
        try files.write(bytes, to: base + ["requests", "\(id.uuidString).appendix.\(appendix.number).json"], replacing: false)
        try change(id) { try $0.addAppendix(appendix) }
        if conversation.questions.first(where: { $0.request.id == id })?.result != nil { return }
        do { try await herdr.prompt(target, text: appendix.prompt(for: original.request), submitKeys: config.submitKeys, allowsWorking: true) }
        catch { channel.warning = "追記の送達を確認できません。返事の後に送り直します"; throw error }
    }

    private func appendixSnapshot(lines: [String], for original: AIQuestion, channel: Channel) throws -> AIContextSnapshot {
        let previous: [String]
        if let last = original.appendices.last { previous = last.snapshot.lines }
        else {
            let bytes = try files.read([".kikigaki-context", meetingID.uuidString, original.request.envelope.snapshotID.uuidString + ".md"])
            previous = String(decoding: bytes, as: UTF8.self).split(separator: "\n").map(String.init)
        }
        var common = 0
        while common < min(previous.count, lines.count), previous[common] == lines[common] { common += 1 }
        let snapshotID = UUID()
        return AIContextSnapshot(id: snapshotID, meetingID: meetingID, streamID: channel.history.streamID,
            sessionGeneration: channel.generation, sequence: original.appendices.count + 1,
            previousSnapshotID: original.appendices.last?.snapshot.id ?? original.request.envelope.snapshotID,
            kind: .update, fileURL: outputDirectory.appendingPathComponent(".kikigaki-context").appendingPathComponent(meetingID.uuidString).appendingPathComponent(snapshotID.uuidString + ".md"),
            readStartLine: common + 1, lines: lines)
    }

    private var appendixRetries: Set<Int> = []
    private var preparingAppendixRetry: Int?
    var hasPendingAppendices: Bool {
        !appendixRetries.isEmpty || conversation.questions.contains { !$0.unreflectedAppendices.isEmpty }
    }
    /// 追記の送り直しで入力準備を待つ上限。テストだけが縮める
    var appendixReadinessTimeout: TimeInterval = 30
    /// resultとpromptのawaitが前後しても、送信終了後に保存済みの未反映一覧を確認する。
    private func resendAppendices() {
        // 終えた会議からは送らない。送っても、その返事を監視も回収もしない
        guard allowsSending, !discarded, !finished else { return }
        for question in conversation.questions where !question.unreflectedAppendices.isEmpty {
            let slot = slot(of: question.request)
            guard let channel = channels[slot], !closedSlots.contains(slot), !channel.isSending,
                  !channel.connecting, !appendixRetries.contains(slot), let config = channel.configuration else { continue }
            appendixRetries.insert(slot)
            Task { [weak self] in
                guard let self else { return }
                defer { appendixRetries.remove(slot); onChange?() }
                do {
                    if channel.connection != nil { try await waitUntilReady(channel, timeout: appendixReadinessTimeout) }
                    preparingAppendixRetry = slot
                    defer { preparingAppendixRetry = nil }
                    // 入力準備を待つ間に会議を終えたら送らない
                    guard !discarded, !finished, !closedSlots.contains(slot), canSend(slot: slot),
                          let latest = conversation.questions.first(where: { $0.request.id == question.request.id }) else { return }
                    // 話者名の割当を同梱すると内蔵節が問いの末尾に付く。分ける大きさはその分を差し引いて決める。
                    let identification = config.identifySpeakers ? speakerIdentification?() : nil
                    let replacements = config.suggestReplacements
                        ? ReplacementSuggestions.context(for: conversation.replacementSuggestions) : nil
                    let limit = AILimits.questionBytes - AIBuiltInPrompts.overhead(identification: identification,
                                                                                   replacements: replacements)
                    var pending: [AIAppendix] = [], text = ""
                    for appendix in latest.unreflectedAppendices {
                        let body = appendix.question.isEmpty ? "会話末尾の指示を反映してください" : appendix.question
                        let added = "追記 \(appendix.number):\n" + body
                        let combined = text.isEmpty ? added : text + "\n\n" + added
                        if combined.utf8.count > limit {
                            // 単独の文面が上限ちょうどなら、番号の前置きを省いて本文を保つ。
                            if pending.isEmpty { pending = [appendix]; text = body }
                            break
                        }
                        pending.append(appendix); text = combined
                    }
                    guard let last = pending.last else { return }
                    let p = latest.request.envelope.participant
                    let request = try prepare(lines: last.snapshot.lines, question: text, voiceQuestion: "",
                        capturedAt: last.capturedAt, cutoff: last.audioCutoffSeconds, tail: last.tentativeTail,
                        config: config, helper: URL(fileURLWithPath: p.cliPath), full: true, workAllowed: p.workAllowed,
                        trigger: p.trigger, minutesPath: p.minutesPath, boardHeading: p.boardHeading,
                        // 単独で上限近くの追記は、割当と提案を外して本文を届ける。どちらも次の送信で渡せる。
                        speakerIdentification: text.utf8.count <= limit ? identification : nil,
                        replacementSuggestion: text.utf8.count <= limit ? replacements : nil)
                    // 送信開始の保存と一緒に引継先を記録し、再走査で二重送信しない。
                    do {
                        // 明示的に接続を作り直した後も、保存済みの追記を新しい世代へ引き継ぐ。
                        if channel.connection == nil {
                            let settings = try AILaunchConfiguration(config: config, helper: URL(fileURLWithPath: p.cliPath), controller: self)
                            try await connect(config: config, label: "KIKIGAKI \(config.participantName)",
                                executable: settings.executable, arguments: settings.arguments, readinessTimeout: appendixReadinessTimeout)
                        }
                        try await send(request, config: config, forwarding: (latest.request.id, pending.map(\.number)))
                    }
                    catch {
                        if conversation.questions.first(where: { $0.request.id == request.id })?.state == .prepared {
                            try fail(request.id, reason: error as? AIHerdrError == .claudeIntegrationMissing
                                ? "追記の送り直しを開始できません。herdrのClaude連携を確認してください"
                                : "追記の送り直しを開始できません")
                        }
                        throw error
                    }
                }
                // 連携の案内は準備待ちが警告へ書いてある。汎用の文言で上書きしない。
                catch AIHerdrError.claudeIntegrationMissing {}
                catch { channel.warning = "未反映の追記を送り直せません。ペインを確認してください" }
            }
        }
    }

    func watch() throws {
        guard monitor == nil else { return }
        let inbox = try files.directory(base + ["inbox"])
        monitor = AIInboxMonitor(directory: inbox) { [weak self] in self?.scan(); self?.pollAll() }
    }

    func preview(lines: [String], full: Bool, slot: Int? = nil) throws -> AIContextSnapshot {
        let target = slot ?? defaultSlot, channel = try channel(target)
        if let original = awaitingRequest(slot: target) { return try appendixSnapshot(lines: lines, for: original, channel: channel) }
        var copy = channel.history
        return try copy.prepare(lines: lines, outputDirectory: outputDirectory, full: full)
    }

    func hasChanges(lines: [String], slot: Int? = nil) -> Bool {
        (try? channel(slot ?? defaultSlot).history.hasChanges(lines: lines)) ?? !lines.isEmpty
    }

    // MARK: - 送信

    func prepare(lines: [String], question: String, voiceQuestion: String, capturedAt: Date, cutoff: Double,
                 tail: AITentativeTail?, config: ResolvedAIConfig, helper: URL, parent: UUID? = nil,
                 full: Bool = false, workAllowed: Bool? = nil, voiceUtteranceStart: Double? = nil,
                 trigger: AIParticipantContext.Trigger? = nil, minutesPath: String? = nil,
                 boardHeading: String? = nil, speakerIdentification: SpeakerIdentification? = nil,
                 replacementSuggestion: ReplacementSuggestionContext? = nil) throws -> AIRequest {
        if let minutesPath { try minutes.validateTarget(minutesPath) }
        try register([config])
        let channel = try channel(config.slot)
        guard canSend(slot: config.slot) else { throw AIHerdrError.notReady }
        // 確認への返答は元質問と同じチャネルへ返す。呼び手が宛先を変えていても、ここで止める。
        if let parent, let original = conversation.questions.first(where: { $0.request.id == parent }),
           slot(of: original.request) != config.slot { throw AIError.mismatch }
        if let configuration = channel.configuration, configuration != config { throw AIError.mismatch }
        let snapshot = try channel.history.prepare(lines: lines, outputDirectory: outputDirectory, full: full)
        let slot = storedSlot(config.slot)
        let sessionPath = sessionURL(slot: config.slot).path
        let participant = AIParticipantContext(streamID: channel.history.streamID, requestID: UUID(),
            sessionGeneration: channel.generation,
            participantName: config.participantName, cliPath: helper.path, sessionPath: sessionPath,
            requestToken: UUID().uuidString + UUID().uuidString,
            question: question, capturedAt: capturedAt,
            audioCutoffSeconds: cutoff, tentativeTail: tail, inReplyToRequestID: parent,
            inReplyToEventID: parent.map { "\($0.uuidString)/result" }, workAllowed: workAllowed ?? config.allowWork,
            trigger: trigger, profile: slot == nil ? nil : config.name, profileSlot: slot,
            minutesPath: minutesPath, boardHeading: boardHeading, speakerIdentification: speakerIdentification,
            unansweredQuestions: conversation.unansweredQuestions, replacementSuggestion: replacementSuggestion)
        // 画像の置き場は会議の議事録の状態が持つ会議Markdownから導く。手動・自動・確認への返答・再送で同じ値になる。
        let images = minutes.markdownURL.map(MeetingFiles.imageDirectories(for:))
        let request = try AIRequest(envelope: AIEnvelope(snapshot: snapshot, participant: participant, imageDirectories: images),
            number: conversation.questions.count + 1, voiceQuestion: voiceQuestion, snapshot: snapshot, voiceUtteranceStart: voiceUtteranceStart)
        var next = conversation
        try next.append(request)
        if channel.session == nil {
            channel.session = AISessionRecord(schemaVersion: 1, meetingID: meetingID, generation: channel.generation,
                provider: config.cli, token: UUID().uuidString + UUID().uuidString)
            channel.configuration = config
        }
        if !channel.snapshots.contains(snapshot.id) {
            try files.write(snapshot.contents, to: [".kikigaki-context", meetingID.uuidString, snapshot.id.uuidString + ".md"], replacing: false)
            channel.snapshots.insert(snapshot.id)
        }
        try files.write(AIJSON.encode(request), to: base + ["requests", request.id.uuidString + ".json"], replacing: false)
        try commit(next)
        onChange?()
        return request
    }

    /// 取り止めた会議。置き場を消した後は、遅れて返ってきた観測でも何も書かない
    private(set) var discarded = false

    /// 監視を止め、この会議への書き込みを一切やめる。**戻せない。**
    /// 監視元を止めるだけでは、既に走っているpollがawaitから戻って消した場所へ書き直せる。
    func stopWatching() {
        discarded = true
        monitor?.stop(); monitor = nil
    }

    /// 会議を終えた。追記の送り直しをしない
    private(set) var finished = false
    /// 会議を終える。最後に1回走査してから受信箱の監視をやめる。改名やアラートの確認など、記録への書き込みは続けられる。戻せない。
    /// 最後の走査は、前の走査の後に監視の通知より先に保存された返事を拾う。走査の最中に届いた返事は、取り込むとは限らない
    func finish() {
        finished = true
        scan()
        monitor?.stop(); monitor = nil
    }
    var isMonitoring: Bool { monitor != nil }

    func connect(config: ResolvedAIConfig, label: String, executable: URL, arguments: [String], readinessTimeout: TimeInterval = 30) async throws {
        guard readinessTimeout.isFinite, readinessTimeout > 0 else { throw AIProcessError.invalidInput }
        let channel = try channel(config.slot)
        guard allowsSending, !channel.connecting, channel.configuration == config, channel.session != nil else { throw AIHerdrError.notReady }
        if channel.connection != nil { try await waitUntilReady(channel, timeout: readinessTimeout); return }
        guard !channel.launchingAttempted else { throw AIHerdrError.notReady }
        channel.connecting = true
        defer { channel.connecting = false; onChange?() }
        try files.write(AIJSON.encode(Date()), to: launchPath(channel), replacing: false)
        channel.launchingAttempted = true
        try await launch(channel, config: config, label: label, executable: executable, arguments: arguments)
        // pane run で起こした直後は herdr がまだagentを検知しておらず `agent get` が agent_not_found を返す
        // (実測: 初回の質問だけ「送信を完了できません」になった)。起動直後の待ちに限り、未検知は切断ではなく待ちとして扱う。
        try await waitUntilReady(channel, timeout: readinessTimeout, tolerateMissing: true)
    }

    private func launch(_ channel: Channel, config: ResolvedAIConfig, label: String, executable: URL, arguments: [String]) async throws {
        let created = try await herdr.create(cwd: config.cwd, label: label, provider: config.cli)
        try saveConnection(channel, created, replacing: false)
        do { try await herdr.label(created, participant: config.participantName, meetingID: meetingID) }
        catch { channel.warning = "herdrの表示名を設定できません" }
        try Task.checkCancellation()
        channel.inputAttempted = true
        do { try await herdr.start(created, executable: executable, arguments: arguments, customCommand: config.command != nil, generation: channel.generation) }
        catch AIHerdrError.server("agent_not_ready") { channel.warning = "初回設定をherdrで確認してください" }
        catch { channel.warning = "起動を確認できません。ペインを確認してください"; throw error }
    }

    private func waitUntilReady(_ channel: Channel, timeout: TimeInterval, tolerateMissing: Bool = false) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        repeat {
            try Task.checkCancellation()
            do { try await refreshConnection(slot: channel.slot) }
            catch AIHerdrError.missing where tolerateMissing { channel.connectionStatus = .unknown }
            if channel.connectionStatus == .idle { return }
            if channel.connectionStatus == .blocked { throw AIHerdrError.notReady }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 {
                // 判定は待ちの最後の観測だけで行う。途中で一度idleだっただけでは連携が無いと言わない。
                if channel.idleWithoutClaudeSession {
                    channel.warning = "Claudeの準備を確認できません。herdrのClaude連携を確認してください"
                    throw AIHerdrError.claudeIntegrationMissing
                }
                channel.warning = "入力準備を確認できません。herdrで確認してください"; throw AIProcessError.timeout
            }
            try await Task.sleep(for: .seconds(min(0.1, remaining)))
        } while true
    }

    func refreshConnection() async throws { try await refreshConnection(slot: defaultSlot) }
    func refreshConnection(slot: Int) async throws {
        guard let channel = channels[slot], let target = channel.connection, channel.inputAttempted else { throw AIHerdrError.notReady }
        let revision = channel.generation
        do {
            let observed = try await herdr.observe(target)
            // 取り止めた会議へは書かない。置き場は既に消えている。
            guard !discarded, revision == channel.generation, target.paneID == channel.connection?.paneID else { return }
            try apply(channel, observed)
        } catch {
            guard !discarded, revision == channel.generation, target.paneID == channel.connection?.paneID else { return }
            channel.idleSince = nil; channel.idleWithoutClaudeSession = false
            if error as? AIHerdrError == .replaced || error as? AIHerdrError == .missing { channel.connectionStatus = .disconnected }
            else { channel.connectionStatus = .unknown }
            throw error
        }
    }

    func send(_ supplied: AIRequest, config: ResolvedAIConfig, forwarding: (UUID, [Int])? = nil,
              willBeginSending: (() throws -> Void)? = nil, didBeginSending: ((Date) -> Void)? = nil) async throws {
        let channel = try channel(config.slot)
        guard allowsSending, !finished, !channel.isSending, !channel.connecting, channel.inputAttempted, channel.configuration == config,
              let stored = conversation.questions.first(where: { $0.request.id == supplied.id }), stored.request == supplied,
              stored.state == .prepared, supplied.envelope.participant.sessionGeneration == channel.generation,
              slot(of: supplied) == config.slot else { throw AIHerdrError.notReady }
        channel.isSending = true
        defer { channel.isSending = false; onChange?() }
        let text = try stored.request.envelope.prompt(address: config.address, alwaysPrompt: config.alwaysPrompt)
        try await refreshConnection(slot: config.slot)
        try Task.checkCancellation()
        guard channel.connectionStatus == .idle, let target = channel.connection else { throw AIHerdrError.notReady }
        do {
            try await herdr.prompt(target, text: text, submitKeys: config.submitKeys) { @MainActor [self] in
                // 最後の生存確認中の取消まで反映し、prompt直前に送信試行を保存する。
                // 接続の確認を待つ間に会議を終えたら送らない。その返事は監視も回収もしない
                guard !finished else { throw AIHerdrError.notReady }
                try willBeginSending?()
                let sentAt = Date()
                var next = conversation
                try next.update(stored.request.id) { try $0.beginSending(at: sentAt) }
                if let (id, numbers) = forwarding {
                    try next.update(id) { try $0.forwardAppendices(numbers, to: stored.request.id) }
                }
                try commit(next)
                didBeginSending?(sentAt)
                onChange?()
            }
            var next = conversation
            try next.update(stored.request.id) { try $0.submitted() }
            try commit(next)
        } catch { channel.warning = "送達を確認できません。ペインを確認してください"; throw error }
    }

    func cancel(_ id: UUID) throws { try change(id) { try $0.cancel(at: Date()) } }
    func fail(_ id: UUID, reason: String) throws { try change(id) { try $0.failBeforeSending(reason) } }
    private func change(_ id: UUID, body: (inout AIQuestion) throws -> Void) throws {
        var next = conversation; try next.update(id, body); try commit(next); onChange?()
    }
    func showPane(slot: Int? = nil) async throws {
        let target = slot ?? defaultSlot
        guard !closedSlots.contains(target), let connection = channels[target]?.connection else { throw AIHerdrError.notReady }
        try await herdr.show(connection)
    }

    /// 会議の後片付けでherdrのペインを閉じる。**返事待ちが片付いてから呼ぶ。**
    /// 閉じた枠へは送れなくなり、「ペインを開く」も出さない。閉じられなかった枠は
    /// 開いたまま残して警告だけを置く。保存の成否には混ぜない。
    @discardableResult
    func closePanes() async -> Bool {
        var allClosed = true
        for slot in channels.keys.sorted() {
            guard let channel = channels[slot], let target = channel.connection, !closedSlots.contains(slot) else { continue }
            do {
                try await herdr.close(target)
                closedSlots.insert(slot)
                channel.connectionStatus = .disconnected; channel.idleSince = nil
            } catch {
                allClosed = false
                channel.warning = "herdrのペインを閉じられません。手で閉じてください"
            }
        }
        onChange?()
        return allClosed
    }

    /// 利用者の明示操作からだけ呼ぶ。旧質問は残し、新しいstreamを発行する。
    func newGeneration(slot: Int? = nil) throws {
        let target = slot ?? defaultSlot
        guard let channel = channels[target], allowsSending, !channel.isSending, !channel.connecting,
              channel.generation < Int.max else { throw AIHerdrError.notReady }
        let next = try AIStreamHistory(meetingID: meetingID, sessionGeneration: channel.generation + 1)
        try files.write(AIJSON.encode(next.sessionGeneration), to: base + ["sessions", "\(target)", "generation.json"])
        channel.history = next; channel.connection = nil; channel.session = nil; channel.snapshots = []
        channel.launchingAttempted = false; channel.inputAttempted = false
        channel.connectionStatus = .unknown; channel.idleSince = nil; channel.idleWithoutClaudeSession = false; channel.warning = nil
        channel.hookBackgroundRunning = false
        resendAppendices()
        onChange?()
    }

    // MARK: - 受信

    func setSpeakerNames(_ names: SpeakerNames) throws {
        guard conversation.speakerNames != names else { return }
        var next = conversation
        next.setSpeakerNames(names)
        try commit(next)
        onChange?()
    }

    /// 先にstateへ保存し、その通知からUIとarchiveへ反映する。保存失敗時に名前だけを変えない。
    private func scanSpeakers() {
        var events: [AISpeakerEvent] = []
        for q in conversation.questions where q.sendAttemptedAt != nil && q.request.envelope.participant.speakerIdentification != nil {
            for letter in SpeakerNames.letters {
                // 取り込み済みの割当は読み直さない。ファイルは新規作成でしか書かれない
                guard !conversation.processedSpeakerIDs.contains("\(q.request.id.uuidString)/speaker/\(letter)") else { continue }
                let filename = "\(q.request.id.uuidString).speaker.\(letter).json"
                guard inInbox(filename) else { continue }
                do {
                    let bytes = try files.read(base + ["inbox", filename], limit: AILimits.eventBytes)
                    let event = try AIInbox.decodeSpeaker(bytes, filename: filename, for: q.request)
                    if !conversation.processedSpeakerIDs.contains(event.eventID) { events.append(event) }
                } catch AIFileError.missing { continue }
                catch { speakerDiagnostic("話者の割当を破棄: \(filename): \(error)") }
            }
        }
        guard !events.isEmpty else { return }
        events.sort { $0.recordedAt == $1.recordedAt ? $0.eventID < $1.eventID : $0.recordedAt < $1.recordedAt }
        var next = conversation
        let context = speakerContext?()
        var names = context?.names
        for event in events {
            var accepted: SpeakerNames?
            do {
                guard let context, var current = names,
                      let request = conversation.questions.first(where: { $0.request.id == event.requestID })?.request else {
                    throw AIError.invalid("not the current meeting")
                }
                try current.identify(event, participant: request.envelope.participant.participantName,
                                     fixed: request.envelope.participant.speakerIdentification,
                                     detected: context.detected, mapping: context.mapping, lines: context.lines, texts: context.texts)
                accepted = current; names = current
            } catch { speakerDiagnostic("話者の割当を破棄: \(event.eventID): \(error)") }
            do { try next.recordSpeaker(event, names: accepted) }
            catch { speakerDiagnostic("話者の割当を記録できません: \(event.eventID): \(error)") }
        }
        do {
            try commit(next)
            if allowsSending, let previous = context?.names, let current = conversation.speakerNames, current != previous {
                onSpeakersIdentified?(previous, current)
            }
            onChange?()
        }
        catch { speakerDiagnostic("話者の割当の保存に失敗: \(error)") }
    }

    /// 置換辞書の提案を取り込む。取り込んだ提案はその会議にだけ当て、辞書ファイルへは人の「登録」で書く。
    /// 弾いた提案も読み終えた印を付け、再走査で読み直さない。語は会議の本文から来るので診断に出さない
    private func scanReplacements() {
        var events: [AIReplacementEvent] = []
        for q in conversation.questions where q.sendAttemptedAt != nil && q.request.envelope.participant.replacementSuggestion != nil {
            for index in 1...AIReplacementEvent.maxPerRequest {
                // 読み終えた番号は読み直さない。依頼が増えても再走査の読み込みを増やさない
                guard !conversation.processedReplacementIDs.contains("\(q.request.id.uuidString)/replacement/\(index)") else { continue }
                let filename = AIReplacementEvent.filename(requestID: q.request.id, index: index)
                guard inInbox(filename) else { continue }
                do {
                    let bytes = try files.read(base + ["inbox", filename], limit: AILimits.eventBytes)
                    events.append(try AIInbox.decodeReplacement(bytes, filename: filename, for: q.request))
                } catch AIFileError.missing { continue }
                catch { speakerDiagnostic("辞書の提案を破棄: \(filename): \(error)") }
            }
        }
        guard !events.isEmpty else { return }
        events.sort { $0.recordedAt == $1.recordedAt ? $0.eventID < $1.eventID : $0.recordedAt < $1.recordedAt }
        var next = conversation
        let context = replacementContext?()
        for event in events {
            var accepted = false
            do {
                guard let context else { throw AIError.invalid("not the current meeting") }
                try ReplacementSuggestions.check(event, dictionary: context.dictionary, existing: next.replacementSuggestions,
                                                 originals: context.originals, lines: context.lines)
                accepted = true
            } catch { speakerDiagnostic("辞書の提案を破棄: \(event.eventID): \(error)") }
            do { try next.recordReplacement(event, accepted: accepted) }
            catch { speakerDiagnostic("辞書の提案を記録できません: \(event.eventID): \(error)") }
        }
        do { try commit(next); onChange?() }
        catch { speakerDiagnostic("辞書の提案の保存に失敗: \(error)") }
    }

    /// 人の決定。提案中のものだけを決められる。辞書ファイルへ書くのは呼び手で、書けた後に書いた組を渡して呼ぶ
    func decideReplacement(_ eventID: String, _ decision: AIReplacementSuggestion.Decision,
                           registering pair: ReplacementPair? = nil) throws {
        guard !discarded else { throw AIError.invalidTransition }
        var next = conversation
        try next.decideReplacement(eventID, decision, registering: pair, at: Date())
        try commit(next)
        onChange?()
    }

    /// 一覧の「すべてこの会議だけ」。まとめて1回で保存する
    func decideMeetingOnly(_ eventIDs: [String]) throws {
        guard !discarded else { throw AIError.invalidTransition }
        var next = conversation
        guard try !next.decideMeetingOnly(eventIDs, at: Date()).isEmpty else { return }
        try commit(next)
        onChange?()
    }

    func scan() {
        guard !discarded else { return }
        let oldWarning = warning, oldInvalid = invalidInboxFiles
        let oldBackground = channels.mapValues { $0.hookBackgroundRunning }
        invalidInboxFiles = []
        scanWarning = nil
        let oldUnsaved = hasUnsavedIngestion
        inboxNames = (try? files.directory(base + ["inbox"], create: false))
            .flatMap { try? FileManager.default.contentsOfDirectory(atPath: $0.path) }.map(Set.init)
        defer { inboxNames = nil }
        scanHooks()
        beforeMinutesScanForReplay?()
        // resultのcommit/onChangeより先に議事録の保存失敗を確定し、登録簿から脱落させない。
        minutes.scan(questions: conversation.questions, inbox: inboxNames)
        scanSpeakers()
        scanReplacements()
        var events: [AIReceiveEvent] = []
        for q in conversation.questions where q.sendAttemptedAt != nil {
            // 取り込み済みの返事は読み直さない。CLIは受信箱へ新規作成でしか書かないので、取り込んだ後に中身は変わらない。
            // 読み直すと依頼が増えるほど走査が重くなる。取り込み後の書き換えは検出しない(受け入れたリスクの範囲)
            for (suffix, received) in [("accept", q.acceptance != nil), ("result", q.result != nil)] where !received {
                let name = q.request.id.uuidString + "." + suffix + ".json"
                guard inInbox(name) else { continue }
                do {
                    let bytes = try files.read(base + ["inbox", name], limit: AILimits.eventBytes)
                    events.append(try AIInbox.decode(bytes, filename: name, for: q.request))
                } catch AIFileError.missing { continue }
                catch { invalidInboxFiles.append(name); scanWarning = "受信箱のイベントを検証できません" }
            }
        }
        // 返事を読んだ後、返事の取り込みより先にアラートを取り込む。CLIはアラートをreplyより前に保存するので、
        // 読めた返事より前のアラートは必ずここで拾える。返事の保存で会議が回収の登録簿から外れても取りこぼさない。
        // アラートの取り込みを保存できなかった依頼の返事は、この走査では取り込まない。返事だけ保存すると会議が回収の登録簿から外れ、
        // 終了するとアラートを再起動で拾えなくなる。次の走査で両方を取り込み直す。受領は返事待ちを解かないので止めない。
        let held = scanAlerts()
        events.removeAll { $0.kind != .accept && held.contains($0.requestID) }
        events.sort { $0.recordedAt == $1.recordedAt ? $0.eventID < $1.eventID : $0.recordedAt < $1.recordedAt }
        var next = conversation
        var changed = false
        var acknowledged: [Int: AIStreamHistory] = [:]
        /// 返事が届いたチャネル。警告を消してよいのはここに入った枠だけ
        var resolved = Set<Int>()
        var notify: [AIReplyNotice] = []
        let now = Date()
        for event in events {
            do {
                if try next.receive(event, at: now) {
                    changed = true
                    let question = next.questions.first { $0.request.id == event.requestID }
                    guard let request = question?.request else { continue }
                    let target = slot(of: request)
                    // 追記できるのは手動の入口だけなので、追記のある自動送信の依頼は人が待っている。
                    let awaited = request.trigger != .scheduled || question?.appendices.isEmpty == false
                    if event.kind != .accept {
                        notify.append(AIReplyNotice(slot: target, kind: event.kind, awaited: awaited, body: event.body ?? ""))
                    }
                    guard let channel = channels[target] else { continue }
                    // 別チャネルの結果でこの枠の送達不明が晴れることはない。世代も合っていなければ、
                    // その警告は今届いた結果では解消できない。
                    if event.kind != .accept, event.sessionGeneration == channel.generation { resolved.insert(target) }
                    var received = acknowledged[target] ?? channel.history
                    if event.contextReceived, channel.snapshots.contains(event.snapshotID), event.sessionGeneration == channel.generation {
                        try received.acknowledge(snapshotID: event.snapshotID, streamID: channel.history.streamID,
                                                 sessionGeneration: channel.generation)
                        acknowledged[target] = received
                    }
                }
            } catch { scanWarning = "受信箱の返事が既存記録と競合しています" }
        }
        if changed {
            do {
                try commit(next)
                for (slot, history) in acknowledged { channels[slot]?.history = history }
                for slot in resolved { channels[slot]?.warning = nil }
                for notice in notify { onResult?(notice) }
            } catch {
                scanWarning = "返事の取り込み状態を保存できません"
                for event in events where event.kind != .accept { unsavedEvents.insert(.result(event.requestID)) }
            }
        }
        let oldReports = progressReports
        scanResolutions()
        scanEditing()
        forgetSavedEvents()
        let returns = Dictionary(uniqueKeysWithValues: conversation.questions.map { ($0.request.id, isReturnUnconfirmed($0)) })
        let returnChanged = returns != lastScanReturnStatus
        lastScanReturnStatus = returns
        // 保存の失敗を覚えた・忘れたときも知らせ、登録簿の回収の条件を書き直させる
        if changed || returnChanged || oldReports != progressReports || oldWarning != warning || oldInvalid != invalidInboxFiles
            || oldBackground != channels.mapValues({ $0.hookBackgroundRunning }) || oldUnsaved != hasUnsavedIngestion {
            onChange?()
        }
        resendAppendices()
    }

    func resolveManually(_ id: UUID) throws {
        var next = conversation
        try next.resolveManually(id, at: Date())
        try commit(next)
        onChange?()
    }

    private func scanResolutions() {
        var next = conversation
        var changed = false
        var received: [UUID] = []
        // 声の返答を取り込み済みの確認質問は読み直さない。手で返答済みの問いは、届いた返答の食い違いを従来どおり警告する
        for target in conversation.questions where target.result?.kind == .needsInput && target.resolution?.source != .voice {
            let name = "\(target.request.id.uuidString).resolve.json"
            guard inInbox(name) else { continue }
            do {
                let bytes = try files.read(base + ["inbox", name], limit: AILimits.eventBytes)
                let raw = try AIJSON.decode(AIResolutionEvent.self, from: bytes)
                guard let sender = conversation.questions.first(where: { $0.request.id == raw.requestID }) else { throw AIError.mismatch }
                let event = try AIInbox.decodeResolution(bytes, filename: name, for: sender.request)
                if try next.receive(event) { changed = true; received.append(target.request.id) }
            } catch AIFileError.missing { continue }
            catch { invalidInboxFiles.append(name); scanWarning = "確認の返答済みイベントを検証できません" }
        }
        if changed {
            do { try commit(next); onChange?() }
            catch {
                scanWarning = "確認の返答済み状態を保存できません"
                for id in received { unsavedEvents.insert(.resolution(id)) }
            }
        }
    }

    /// アラートを取り込む。1 requestに1件なので、取り込み済みの依頼は読まない。
    /// 返事の取り込みを待たせる依頼を返す。取り込みを保存できなかった依頼だけ。
    /// 読めない・検証できないアラートは壊れた受信箱ファイルとして扱い、返事は止めない。
    /// 受信箱の読み取りエラーはサイズ・種別・権限の検証で、再走査しても直らないため。
    private func scanAlerts() -> Set<UUID> {
        var next = conversation
        var received: [UUID] = []
        let now = Date()
        for q in conversation.questions where q.sendAttemptedAt != nil && q.alert == nil {
            let name = AIAlertEvent.filename(requestID: q.request.id)
            // この走査で返事を取り込む依頼は、一覧に頼らず直接読む。一覧の途中で保存されたアラートを取りこぼして返事だけ取り込むと、
            // 「返事より前に保存されたアラートは返事と同じ走査で拾う」順序が崩れる。返事が一覧に無い依頼は、次の走査で返事と一緒に読む
            let replying = q.result == nil && inInbox(q.request.id.uuidString + ".result.json")
            guard replying || inInbox(name) else { continue }
            do {
                let bytes = try files.read(base + ["inbox", name], limit: AILimits.eventBytes)
                let event = try AIInbox.decodeAlert(bytes, filename: name, for: q.request)
                if try next.receive(event, at: now) { received.append(q.request.id) }
            } catch AIFileError.missing { continue }
            catch { invalidInboxFiles.append(name); scanWarning = "アラートのイベントを検証できません" }
        }
        guard !received.isEmpty else { return [] }
        do {
            try commit(next)
            onChange?()
            // 同じ走査で拾ったアラートは受け取った時刻がそろうので、AIが保存した順に渡す。
            var alerts: [(alert: AIAlertRecord, request: AIRequest)] = []
            for q in conversation.questions where received.contains(q.request.id) {
                if let alert = q.alert { alerts.append((alert, q.request)) }
            }
            alerts.sort { lhs, rhs in
                let (l, r) = (lhs.alert.event, rhs.alert.event)
                return l.recordedAt == r.recordedAt ? l.eventID < r.eventID : l.recordedAt < r.recordedAt
            }
            for (alert, request) in alerts { onAlert?(alert, request) }
            return []
        } catch {
            scanWarning = "アラートの取り込み状態を保存できません"
            for id in received { unsavedEvents.insert(.alert(id)) }
            return Set(received)
        }
    }

    /// 人が「確認した」をクリックしたアラートを確認済みにする。停止後の会議でも記録とMarkdownへ残す。
    func acknowledgeAlert(_ requestID: UUID, at date: Date = Date()) throws {
        guard !discarded else { return }
        var next = conversation
        guard try next.acknowledgeAlert(requestID, at: date) else { return }
        try commit(next)
        onChange?()
    }

    /// 自己申告を正、フック観測を補助にして編集・返答の到達だけを集める。
    /// 作業の完了・正しさは意味せず、保存する状態にもしない。
    private func scanEditing() {
        var reports: [UUID: AIProgressReport] = [:]
        for q in conversation.questions where q.sendAttemptedAt != nil {
            // 結果を取り込んだ依頼の到達は、一度読めば変わらない。申告は新規作成でしか書かれず、
            // 結果より後の申告は数えないため。読み直さず、前に読んだ到達を使う
            if let settled = settledProgress[q.request.id] {
                if let settled { reports[q.request.id] = settled }
                continue
            }
            var isEditing = false, total: Int?, isReplying = false, unreadable = false
            // ステージごとに1ファイル。片方が壊れていても、もう片方の申告は読める。
            for phase in AIProgressEvent.Phase.allCases {
                let name = AIProgressEvent.filename(requestID: q.request.id, phase: phase)
                // 返事を取り込んだ依頼は、到達を固定する前に一覧に頼らず直接読む。一覧の途中で保存された申告を取りこぼしたまま固定しない
                guard q.result != nil || inInbox(name) else { continue }
                do {
                    let bytes = try files.read(base + ["inbox", name], limit: AILimits.eventBytes)
                    let event = try AIInbox.decodeProgress(bytes, filename: name, for: q.request)
                    // 結果到着より後の申告は無視する。読み取り専用snapshotでも同じ順序で再現できる。
                    if let result = q.result, event.recordedAt > result.recordedAt { continue }
                    switch event.phase {
                    case .editing: isEditing = true; total = event.total
                    case .replying: isReplying = true
                    }
                } catch AIFileError.missing { continue }
                catch { unreadable = true; invalidInboxFiles.append(name); scanWarning = "受信箱のイベントを検証できません" }
            }
            let report = isEditing || isReplying
                ? AIProgressReport(isEditing: isEditing, editingTotal: total, isReplying: isReplying) : nil
            if let report { reports[q.request.id] = report }
            // 読めない申告は毎回警告に出すので、固定しない
            if q.result != nil, !unreadable { settledProgress[q.request.id] = .some(report) }
        }
        // フックは総数を出せず、どのrequestのものかも名乗らない。返事待ちの依頼へだけ、
        // 送信より後の観測を補助として付ける。自己申告のある依頼は上書きしない。
        // 返答のステージはフックでは観測しない(自己申告だけ)。
        for q in conversation.questions where q.result == nil && reports[q.request.id] == nil {
            guard let sent = q.sendAttemptedAt, q.state != .cancelled, q.state != .failed,
                  let channel = channels[slot(of: q.request)],
                  q.request.envelope.participant.sessionGeneration == channel.generation,
                  let observed = channel.hookEditingAt, observed >= sent else { continue }
            reports[q.request.id] = .editing()
        }
        progressReports = reports
    }

    func isReturnUnconfirmed(_ q: AIQuestion, now: Date = Date(), backgroundRunning: Bool = false) -> Bool {
        let target = slot(of: q.request)
        guard let channel = channels[target], q.request.envelope.participant.sessionGeneration == channel.generation else { return false }
        return AIReturnStatus.isUnconfirmed(question: q, connection: channel.connectionStatus, idleSince: channel.idleSince,
            now: now, hasRunningBackgroundTasks: backgroundRunning || channel.hookBackgroundRunning)
    }

    /// 受信箱は会議で1つなので、フックの観測も全チャネル分が混ざって置かれる。
    /// **どのチャネルのものかを先に決めてから検証する。** チャネルごとに走査して自分のproviderで
    /// 検証すると、相手側CLIの正常なフックが不正イベントに化ける(世代番号が並ぶと必ず起きる)。
    private func scanHooks() {
        for channel in channels.values { channel.hookBackgroundRunning = false; channel.hookEditingAt = nil }
        let owners = channels.values.compactMap { channel in channel.session.map { (channel, $0) } }
        guard !owners.isEmpty else { return }
        let store = AIFileStore(root: outputDirectory)
        let base = [".kikigaki-context", meetingID.uuidString, "ai"]
        do {
            let inbox = try store.directory(base + ["inbox"], create: false)
            let names = try inboxNames.map { $0.sorted() } ?? FileManager.default.contentsOfDirectory(atPath: inbox.path)
            var identities: [Int: String] = [:]
            for (channel, _) in owners {
                if let identity = channel.connection?.sessionID ?? (try? AIJSON.decode(String.self,
                    from: store.read(base + ["sessions", "\(channel.generation).identity.json"], limit: 2048))) {
                    identities[channel.slot] = identity
                }
            }
            // 完了フックと編集フックは別に束ねる。編集の観測で背景処理の有無を塗り替えない。
            var latest: [Int: AIHookObservation] = [:], latestEdit: [Int: AIHookObservation] = [:]
            for name in names where name.hasPrefix("notify-") && name.hasSuffix(".json") {
                do {
                    // 観測は新規作成でしか書かれないので、読み終えたファイルは読み直さない
                    let event: AIHookObservation
                    if let known = hookObservations[name] { event = known } else {
                        event = try AIJSON.decode(AIHookObservation.self,
                            from: store.read(base + ["inbox", name], limit: AILimits.eventBytes))
                        guard event.filename == name, event.meetingID == meetingID else { throw AIError.mismatch }
                        hookObservations[name] = event
                    }
                    // 持ち主は identity まで見て決める。`validate` は会議・世代・CLI種別しか比べないので、
                    // 同じCLIで世代が並ぶ2枠があると、Bのイベントで先にAを選び、その後の
                    // identity不一致で捨ててしまう(Claudeの背景処理中フラグが落ちる)。
                    // 現世代のどのチャネルにも属さないものは、旧世代の診断か未接続チャネル宛て。
                    // 壊れているとは限らないので不正には数えない。
                    guard let owner = owners.first(where: { channel, session in
                        (try? event.validate(session: session)) != nil
                            && identities[channel.slot] == event.sessionID
                    })?.0 else { continue }
                    if event.observesEditing {
                        if latestEdit[owner.slot] == nil || event.recordedAt > latestEdit[owner.slot]!.recordedAt {
                            latestEdit[owner.slot] = event
                        }
                    } else if latest[owner.slot] == nil || event.recordedAt > latest[owner.slot]!.recordedAt {
                        latest[owner.slot] = event
                    }
                } catch { invalidInboxFiles.append(name) }
            }
            for (slot, event) in latest { channels[slot]?.hookBackgroundRunning = event.runningBackgroundTasks }
            for (slot, event) in latestEdit { channels[slot]?.hookEditingAt = event.recordedAt }
        } catch { for (channel, _) in owners { channel.warning = "フック観測を確認できません" } }
    }

    private func pollAll() { for slot in channels.keys { poll(slot) } }
    private func poll(_ slot: Int) {
        // 閉じたペインは観測しない。無いagentを問い合わせ続けても切断が分かるだけ。
        guard !discarded, !closedSlots.contains(slot), let channel = channels[slot], !polling.contains(slot),
              channel.connection != nil, channel.inputAttempted else { return }
        polling.insert(slot)
        Task { [weak self] in
            guard let self else { return }
            defer { polling.remove(slot); resendAppendices(); onChange?() }
            do { try await refreshConnection(slot: slot) } catch { /* 状態分類はrefreshConnectionで行う */ }
        }
    }

    private func apply(_ channel: Channel, _ observed: AIHerdrObservation) throws {
        guard var target = channel.connection else { return }
        if let expected = target.sessionID, let actual = observed.sessionID, expected != actual { throw AIHerdrError.replaced }
        if let expected = target.terminalID, let actual = observed.terminalID, expected != actual { throw AIHerdrError.replaced }
        target.sessionID = target.sessionID ?? observed.sessionID
        target.terminalID = target.terminalID ?? observed.terminalID
        if target != channel.connection { try saveConnection(channel, target) }
        channel.connectionStatus = observed.ready || observed.status != .idle ? observed.status : .unknown
        channel.idleWithoutClaudeSession = target.provider == .claude && observed.status == .idle && !observed.ready
            && (observed.sessionID ?? "").isEmpty
        channel.idleSince = channel.connectionStatus == .idle ? (channel.idleSince ?? Date()) : nil
    }

    private func saveConnection(_ channel: Channel, _ target: AIHerdrConnection, replacing: Bool = true) throws {
        guard !discarded else { throw AIHerdrError.notReady }
        guard var record = channel.session else { throw AIHerdrError.notReady }
        record.connection = target
        try files.write(AIJSON.encode(record), to: sessionParts(channel), replacing: replacing)
        channel.session = record; channel.connection = target
    }

    private func commit(_ next: AIConversation) throws {
        try files.write(AIJSON.encode(next), to: base + ["state.json"])
        conversation = next
    }
    private func sessionParts(_ channel: Channel) -> [String] {
        base + AIEnvelope.sessionPath(slot: storedSlot(channel.slot), generation: channel.generation)
            .split(separator: "/").dropFirst().map(String.init)
    }
    private func launchPath(_ channel: Channel) -> [String] {
        var parts = sessionParts(channel)
        parts[parts.count - 1] = "\(channel.generation).launch.json"
        return parts
    }
    private func path(_ parts: [String]) -> URL { (base + parts).reduce(outputDirectory) { $0.appendingPathComponent($1) } }
}
