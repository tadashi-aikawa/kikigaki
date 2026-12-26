import Foundation
import KikigakiCore
import KikigakiAIIO

enum MinutesCommandError: Error { case invalidPath }
/// アラートは返事より前に返す。理由は `alert` の処理の先頭に書いた。
enum AlertCommandError: Error { case afterReply }

struct ReturnCommand: Sendable {
    let action: String
    let options: [String: String]
    let payload: String?
    init(_ arguments: [String]) throws {
        guard let action = arguments.first, ["accept", "reply", "notify", "minutes", "progress", "speaker", "resolve", "replacement", "alert"].contains(action) else { throw AIError.invalid("command") }
        self.action = action
        var options: [String: String] = [:], payload: String?, index = 1
        while index < arguments.count {
            let name = arguments[index]
            // 値を取らない指定。ステージの申告先を増やさないため progress だけで認める。
            if name == "--editing" || name == "--replying" {
                guard action == "progress", options[name] == nil else { throw AIError.invalid("arguments") }
                options[name] = "true"; index += 1
            } else if name.hasPrefix("--") {
                guard ["--session", "--request", "--token", "--kind", "--reason", "--provider", "--path", "--total", "--slot", "--name", "--confidence", "--question", "--speaker", "--time", "--appendices", "--misheard", "--correct", "--register-misheard", "--register-correct"].contains(name),
                      options[name] == nil, index + 1 < arguments.count else { throw AIError.invalid("arguments") }
                options[name] = arguments[index + 1]; index += 2
            } else {
                guard action == "notify", payload == nil, index == arguments.count - 1 else { throw AIError.invalid("arguments") }
                payload = name; index += 1
            }
        }
        var required: Set<String> = action == "notify" ? ["--session", "--token", "--provider"] : ["--session", "--token", "--request"]
        if action == "minutes" { required.insert("--path") }
        if action == "speaker" { required.formUnion(["--slot", "--name"]) }
        if action == "resolve" { required.formUnion(["--question", "--speaker", "--time"]) }
        if action == "replacement" { required.formUnion(["--misheard", "--correct"]) }
        let allowed = action == "reply" ? required.union(["--kind", "--reason", "--appendices"])
            : action == "progress" ? required.union(["--editing", "--replying", "--total"])
            : action == "speaker" ? required.union(["--confidence"])
            : action == "replacement" ? required.union(["--register-misheard", "--register-correct"]) : required
        // ステージはどちらか1つ必須。総数は編集にしか添えられない。
        let editing = options["--editing"] != nil, replying = options["--replying"] != nil
        guard required.isSubset(of: Set(options.keys)), Set(options.keys).isSubset(of: allowed),
              options.values.allSatisfy({ !$0.isEmpty && !$0.contains("\0") }),
              action != "progress" || (editing != replying && (options["--total"] == nil || editing)),
              action != "reply" || options["--kind"] != nil,
              // 登録する部分は組で決まる。片方だけでは決められない
              (options["--register-misheard"] == nil) == (options["--register-correct"] == nil),
              payload == nil || options["--provider"] == "codex" else { throw AIError.invalid("arguments") }
        self.options = options; self.payload = payload
    }

    func execute(input: () throws -> Data, environment: [String: String] = ProcessInfo.processInfo.environment, now: Date = Date(),
                 makeFileStore: (URL) -> AIFileStore = { AIFileStore(root: $0) }) throws -> String {
        let path = options["--session"]!
        guard path.hasPrefix("/"), !path.contains("\0"), !path.contains("//"),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { throw AIError.unsafeFile }
        let url = URL(fileURLWithPath: path), pieces = url.pathComponents
        guard url.pathExtension == "json", let generation = Int(url.deletingPathExtension().lastPathComponent), generation > 0,
              url.lastPathComponent == "\(generation).json" else { throw AIError.unsafeFile }
        // 複数プロファイルの会議は `sessions/<slot>/<generation>.json`、単一の会議は従来の平置き。
        let slot: Int?
        if pieces.count >= 6, pieces[pieces.count - 2] == "sessions" { slot = nil }
        else if pieces.count >= 7, pieces[pieces.count - 3] == "sessions",
                let parsed = Int(pieces[pieces.count - 2]), parsed > 0,
                pieces[pieces.count - 2] == "\(parsed)" { slot = parsed }
        else { throw AIError.unsafeFile }
        let depth = slot == nil ? 5 : 6
        guard pieces.count >= depth + 1, pieces[pieces.count - depth] == ".kikigaki-context",
              let meeting = UUID(uuidString: pieces[pieces.count - depth + 1]),
              pieces[pieces.count - depth + 1] == meeting.uuidString,
              pieces[pieces.count - depth + 2] == "ai" else { throw AIError.unsafeFile }
        let root = (0..<depth).reduce(url) { value, _ in value.deletingLastPathComponent() }
        let files = makeFileStore(root), base = [".kikigaki-context", meeting.uuidString, "ai"]
        let sessions = base + ["sessions"] + (slot.map { ["\($0)"] } ?? [])
        let session = try AIJSON.decode(AISessionRecord.self, from: files.read(sessions + ["\(generation).json"], limit: AILimits.eventBytes))
        guard session.schemaVersion == 1, session.meetingID == meeting, session.generation == generation,
              !session.token.isEmpty, session.connection?.provider == session.provider else { throw AIError.mismatch }
        if action == "notify" {
            guard options["--token"] == session.token, options["--provider"] == session.provider.rawValue else { throw AIError.mismatch }
            guard (session.provider == .codex) == (payload != nil) else { throw AIError.invalid("hook input") }
            let bytes = try payload.map { Data($0.utf8) } ?? input()
            let event = try AIHookObservation(payload: bytes, session: session, now: now)
            let target = base + ["inbox", event.filename]
            do { try files.write(AIJSON.encode(event), to: target, replacing: false) }
            catch AIError.conflict {
                let previous = try AIJSON.decode(AIHookObservation.self, from: files.read(target, limit: AILimits.eventBytes))
                try previous.validate(session: session)
                guard previous.sameContent(as: event) else { throw AIError.conflict }
                try files.syncDirectory(Array(target.dropLast()))
            }
            return event.eventID
        }
        guard let id = UUID(uuidString: options["--request"]!) else { throw AIError.invalid("request") }
        let request = try AIJSON.decode(AIRequest.self, from: files.read(base + ["requests", id.uuidString + ".json"], limit: AILimits.eventBytes))
        try request.validate(); try request.envelope.validatePaths(outputDirectory: root)
        guard request.id == id, request.envelope.meetingID == meeting,
              request.envelope.participant.sessionGeneration == generation,
              request.envelope.participant.sessionPath == path,
              options["--token"] == request.envelope.participant.requestToken else { throw AIError.mismatch }
        if action == "resolve" {
            guard let questionID = UUID(uuidString: options["--question"]!),
                  request.envelope.participant.unansweredQuestions.contains(where: { $0.requestID == questionID }) else { throw AIError.mismatch }
            let target = base + ["inbox", "\(questionID.uuidString).resolve.json"]
            _ = try files.directory(base + ["inbox"])
            // 同じ確認への再実行は、返答済みになった後も最初のイベントを返す。
            func previousID() throws -> String {
                let bytes = try files.read(target, limit: AILimits.eventBytes)
                let raw = try AIJSON.decode(AIResolutionEvent.self, from: bytes)
                let sender = try AIJSON.decode(AIRequest.self, from: files.read(base + ["requests", raw.requestID.uuidString + ".json"], limit: AILimits.eventBytes))
                try sender.envelope.validatePaths(outputDirectory: root)
                let previous = try AIInbox.decodeResolution(bytes, filename: target.last!, for: sender)
                guard previous.meetingID == meeting, previous.questionRequestID == questionID else { throw AIError.mismatch }
                try files.syncDirectory(Array(target.dropLast()))
                return previous.eventID
            }
            do { return try previousID() } catch AIFileError.missing { }
            let bytes = try input()
            guard bytes.count <= 4096 else { throw AIError.tooLarge }
            guard let quote = String(data: bytes, encoding: .utf8) else { throw AIError.invalid("UTF-8") }
            let evidence = try AIAnswerEvidence(speaker: options["--speaker"]!, time: options["--time"]!,
                                               quote: quote.trimmingCharacters(in: .whitespacesAndNewlines))
            let event = try AIResolutionEvent(request: request, questionRequestID: questionID, evidence: evidence, recordedAt: now)
            var state = try AIJSON.decode(AIConversation.self, from: files.read(base + ["state.json"]))
            guard state.meetingID == meeting else { throw AIError.mismatch }
            _ = try state.receive(event)
            try saveIdentity(session: session, environment: environment, files: files, sessions: sessions, generation: generation)
            do { try files.write(AIJSON.encode(event), to: target, replacing: false) }
            catch AIError.conflict { return try previousID() }
            return event.eventID
        }
        if action == "speaker" {
            let bytes = try input()
            guard bytes.count <= AISpeakerEvent.evidenceBytes else { throw AIError.tooLarge }
            guard let evidence = String(data: bytes, encoding: .utf8) else { throw AIError.invalid("UTF-8") }
            // 確度は low と high だけ。省略は確かな推定。
            let confidence = try options["--confidence"].map {
                guard let value = AISpeakerEvent.Confidence(rawValue: $0) else { throw AIError.invalid("confidence") }
                return value
            }
            let event = try AISpeakerEvent(request: request, slot: options["--slot"]!, name: options["--name"]!,
                                           evidence: evidence, recordedAt: now, confidence: confidence)
            let encoded = try AIJSON.encode(event)
            guard encoded.count <= AILimits.eventBytes else { throw AIError.tooLarge }
            try saveIdentity(session: session, environment: environment, files: files, sessions: sessions, generation: generation)
            let target = base + ["inbox", event.filename]
            do { try files.write(encoded, to: target, replacing: false) }
            catch AIError.conflict {
                let previous = try AIInbox.decodeSpeaker(files.read(target, limit: AILimits.eventBytes), filename: event.filename, for: request)
                guard previous.sameContent(as: event) else { throw AIError.conflict }
                try files.syncDirectory(Array(target.dropLast()))
            }
            return event.eventID
        }
        if action == "replacement" {
            let bytes = try input()
            guard bytes.count <= AIReplacementEvent.evidenceBytes else { throw AIError.tooLarge }
            guard let evidence = String(data: bytes, encoding: .utf8) else { throw AIError.invalid("UTF-8") }
            let misheard = options["--misheard"]!, correct = options["--correct"]!
            let part = options["--register-misheard"].map { ReplacementPair(misheard: $0, correct: options["--register-correct"]!) }
            _ = try files.directory(base + ["inbox"])
            // 別のCLIが公開した直後は、一時名を消すまでリンクが2本ある。その間は安全でないファイルとして読めないので、少し待って読み直す。
            func published(_ target: [String], _ filename: String) throws -> AIReplacementEvent {
                for attempt in 0..<20 {
                    do { return try AIInbox.decodeReplacement(files.read(target, limit: AILimits.eventBytes), filename: filename, for: request) }
                    catch AIError.unsafeFile where attempt < 19 { usleep(10_000) }
                }
                throw AIError.unsafeFile
            }
            // 番号はAIに選ばせず、空いている番号へ排他で書く。同じ聞き違いの再実行は最初のイベントを返す。
            for index in 1...AIReplacementEvent.maxPerRequest {
                let event = try AIReplacementEvent(request: request, index: index, misheard: misheard, correct: correct, part: part,
                                                   evidence: evidence, recordedAt: now)
                let encoded = try AIJSON.encode(event)
                guard encoded.count <= AILimits.eventBytes else { throw AIError.tooLarge }
                let target = base + ["inbox", event.filename]
                let previous: AIReplacementEvent
                do {
                    previous = try published(target, event.filename)
                } catch AIFileError.missing {
                    try saveIdentity(session: session, environment: environment, files: files, sessions: sessions, generation: generation)
                    do { try files.write(encoded, to: target, replacing: false); return event.eventID }
                    catch AIError.conflict { previous = try published(target, event.filename) }
                }
                // 同じ聞き違いかはアプリの取り込みと同じく正準等価で見る。表記だけ違う同じ語に別の番号を使わない
                guard previous.misheard == misheard else { continue }
                guard previous.sameContent(as: event) else { throw AIError.conflict }
                try files.syncDirectory(Array(target.dropLast()))
                return previous.eventID
            }
            throw AIError.tooLarge
        }
        if action == "minutes" {
            do { try MinutesPath.validate(options["--path"]!) }
            catch { throw MinutesCommandError.invalidPath }
            let event = try AIMinutesEvent(request: request, path: options["--path"]!, recordedAt: now)
            let encoded = try AIJSON.encode(event)
            guard encoded.count <= AILimits.eventBytes else { throw AIError.tooLarge }
            try saveIdentity(session: session, environment: environment, files: files, sessions: sessions, generation: generation)
            let target = base + ["inbox", event.filename]
            do { try files.write(encoded, to: target, replacing: false) }
            catch AIError.conflict {
                let previous = try AIInbox.decodeMinutes(files.read(target, limit: AILimits.eventBytes), filename: event.filename, for: request)
                guard previous.sameContent(as: event) else { throw AIError.conflict }
                try files.syncDirectory(Array(target.dropLast()))
            }
            return event.eventID
        }
        if action == "alert" {
            let target = base + ["inbox", AIAlertEvent.filename(requestID: request.id)]
            // replyの後は受け付けない。返事を取り込むと会議は回収の登録簿から外れ、停止後はペインも閉じるので、
            // 後から届いたアラートは再起動や後片付けで読まれないことがある。同じ本文の再実行だけは先の結果を返す。
            let bytes = try input()
            // 末尾の改行を除いた後の長さで判定する。読み込みの上限はそれより緩くしてある。
            guard bytes.count <= AIAlertEvent.bodyBytes * 2 else { throw AIError.tooLarge }
            guard let text = String(data: bytes, encoding: .utf8) else { throw AIError.invalid("UTF-8") }
            let event = try AIAlertEvent(request: request, body: text, recordedAt: now)
            let encoded = try AIJSON.encode(event)
            guard encoded.count <= AILimits.eventBytes else { throw AIError.tooLarge }
            func previousID() throws -> String {
                let previous = try AIInbox.decodeAlert(files.read(target, limit: AILimits.eventBytes), filename: event.filename, for: request)
                guard previous.sameContent(as: event) else { throw AIError.conflict }
                try files.syncDirectory(Array(target.dropLast()))
                return previous.eventID
            }
            // 受信箱がまだ無いと読み取りは安全でない階層として拒否されるので、書き込みと同じ検証で先に作る。
            // replyの有無はstdinを読み終えてから、公開の直前に確かめる。同時に呼ばれたときの隙間を狭めるため。
            // 同時実行を完全には直列化しない。Skillで「alertの完了を待ってからreply」と指示する。
            _ = try files.directory(base + ["inbox"])
            // 再実行・競合・reply後の拒否では何も保存しないので、Codexのスレッドは照合だけする。
            func verified<T>(_ body: () throws -> T) throws -> T {
                try verifyIdentity(session: session, environment: environment, files: files, sessions: sessions, generation: generation)
                return try body()
            }
            do {
                _ = try files.read(target, limit: AILimits.eventBytes)
                return try verified(previousID)
            } catch AIFileError.missing {}
            do {
                _ = try files.read(base + ["inbox", "\(request.id.uuidString).result.json"], limit: AILimits.eventBytes)
                return try verified { throw AlertCommandError.afterReply }
            } catch AIFileError.missing {}
            try saveIdentity(session: session, environment: environment, files: files, sessions: sessions, generation: generation)
            do { try files.write(encoded, to: target, replacing: false) }
            // 1つの依頼に1件。同じ本文の再実行だけを成功にし、違う本文は先のアラートを保って拒否する。
            catch AIError.conflict { return try previousID() }
            return event.eventID
        }
        if action == "progress" {
            let phase: AIProgressEvent.Phase = options["--editing"] != nil ? .editing : .replying
            var total: Int?
            if let raw = options["--total"] {
                guard let value = Int(raw), raw == "\(value)", AIProgressEvent.totalRange.contains(value) else {
                    throw AIError.invalid("progress total")
                }
                total = value
            }
            let event = try AIProgressEvent(request: request, phase: phase, recordedAt: now, total: total)
            let encoded = try AIJSON.encode(event)
            guard encoded.count <= AILimits.eventBytes else { throw AIError.tooLarge }
            try saveIdentity(session: session, environment: environment, files: files, sessions: sessions, generation: generation)
            let target = base + ["inbox", event.filename]
            do { try files.write(encoded, to: target, replacing: false) }
            catch AIError.conflict {
                // ステージごとに有効なのは最初の1回だけ。総数が違う2回目以降も失敗にせず、先の申告を残す。
                let previous = try AIInbox.decodeProgress(files.read(target, limit: AILimits.eventBytes),
                                                          filename: event.filename, for: request)
                try files.syncDirectory(Array(target.dropLast()))
                return previous.eventID
            }
            return event.eventID
        }
        let kind: AIReceiveEvent.Kind
        if action == "accept" { kind = .accept }
        else {
            guard let parsed = AIReceiveEvent.Kind(rawValue: options["--kind"]!), parsed != .accept else { throw AIError.invalid("kind") }
            kind = parsed
        }
        var body: String?
        if action == "reply" {
            let bytes = try input()
            guard bytes.count <= AILimits.bodyBytes else { throw AIError.tooLarge }
            guard let text = String(data: bytes, encoding: .utf8) else { throw AIError.invalid("UTF-8") }
            body = text
        }
        var appendices: [Int]?
        if let raw = options["--appendices"] {
            let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
            let numbers = try parts.map { part -> Int in
                guard let number = Int(part), number > 0, part == String(number) else { throw AIError.invalid("appendices") }
                return number
            }
            guard numbers == Array(Set(numbers)).sorted(), !numbers.isEmpty else { throw AIError.invalid("appendices") }
            for number in numbers {
                let appendix = try AIJSON.decode(AIAppendix.self, from: files.read(base + ["requests", "\(id.uuidString).appendix.\(number).json"], limit: AILimits.eventBytes))
                try appendix.validate(for: request)
                guard appendix.number == number, appendix.sentAt <= now else { throw AIError.mismatch }
            }
            appendices = numbers
        }
        let event = try AIReceiveEvent(request: request, kind: kind, recordedAt: now, body: body, reason: options["--reason"], appliedAppendices: appendices)
        let encoded = try AIJSON.encode(event)
        guard encoded.count <= AILimits.eventBytes else { throw AIError.tooLarge }
        try saveIdentity(session: session, environment: environment, files: files, sessions: sessions, generation: generation)
        let target = base + ["inbox", event.filename]
        do { try files.write(encoded, to: target, replacing: false) }
        catch AIError.conflict {
            let previous = try AIInbox.decode(files.read(target, limit: AILimits.eventBytes), filename: event.filename, for: request)
            guard previous.sameContent(as: event) else { throw AIError.conflict }
            try files.syncDirectory(Array(target.dropLast()))
        }
        return event.eventID
    }

    /// `saveIdentity` と同じ照合を、保存せずに行う。保存済みのthreadがあれば、それとも突き合わせる。
    private func verifyIdentity(session: AISessionRecord, environment: [String: String], files: AIFileStore,
                                sessions: [String], generation: Int) throws {
        guard session.provider == .codex, let thread = environment["CODEX_THREAD_ID"], !thread.isEmpty else { return }
        guard thread.utf8.count <= 512, !thread.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              session.connection?.sessionID == nil || session.connection?.sessionID == thread else { throw AIError.mismatch }
        do {
            guard try AIJSON.decode(String.self, from: files.read(sessions + ["\(generation).identity.json"], limit: 2048)) == thread
            else { throw AIError.mismatch }
        } catch AIFileError.missing {}
    }

    private func saveIdentity(session: AISessionRecord, environment: [String: String], files: AIFileStore,
                              sessions: [String], generation: Int) throws {
        // 実行環境のthreadだけを保存する。質問トークンでsession本体は変更できない。
        if session.provider == .codex, let thread = environment["CODEX_THREAD_ID"], !thread.isEmpty {
            guard thread.utf8.count <= 512, !thread.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  session.connection?.sessionID == nil || session.connection?.sessionID == thread else { throw AIError.mismatch }
            let target = sessions + ["\(generation).identity.json"]
            let data = try AIJSON.encode(thread)
            do { try files.write(data, to: target, replacing: false) }
            catch AIError.conflict {
                guard try AIJSON.decode(String.self, from: files.read(target, limit: 2048)) == thread else { throw AIError.mismatch }
                try files.syncDirectory(Array(target.dropLast()))
            }
        }
    }
}
