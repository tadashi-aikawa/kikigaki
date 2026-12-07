import Foundation
import KikigakiCore
import KikigakiAIIO

/// 会議開始時に固定したAI設定。版2でプロファイルの配列になった。
struct AIMeetingManifest: Codable {
    static let currentSchemaVersion = 2
    let schemaVersion: Int
    let meetingID: UUID
    let markdownURL: URL
    let profiles: [ResolvedAIConfig]
    var automaticSlot: Int?
    /// 既定のプロファイル。版1のmanifestは1つ目の新規起動プロファイルとして読む。
    /// 復号も生成も空の配列を作らないので、添字で参照してよい
    var config: ResolvedAIConfig { profiles[0] }

    init(schemaVersion: Int = AIMeetingManifest.currentSchemaVersion, meetingID: UUID, markdownURL: URL, profiles: [ResolvedAIConfig]) {
        self.schemaVersion = schemaVersion; self.meetingID = meetingID
        self.markdownURL = markdownURL; self.profiles = profiles
    }

    private enum CodingKeys: String, CodingKey { case schemaVersion, meetingID, markdownURL, profiles, config, automaticSlot }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
        meetingID = try values.decode(UUID.self, forKey: .meetingID)
        markdownURL = try values.decode(URL.self, forKey: .markdownURL)
        automaticSlot = try values.decodeIfPresent(Int.self, forKey: .automaticSlot)
        switch schemaVersion {
        case 1: profiles = [try values.decode(ResolvedAIConfig.self, forKey: .config)]
        case 2: profiles = try values.decode([ResolvedAIConfig].self, forKey: .profiles)
        default: throw AIError.invalid("manifest version")
        }
        guard !profiles.isEmpty, Set(profiles.map(\.slot)).count == profiles.count else { throw AIError.invalid("manifest profiles") }
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(schemaVersion, forKey: .schemaVersion)
        try values.encode(meetingID, forKey: .meetingID)
        try values.encode(markdownURL, forKey: .markdownURL)
        try values.encode(profiles, forKey: .profiles)
        try values.encodeIfPresent(automaticSlot, forKey: .automaticSlot)
    }
}
struct AIRegistration: Codable, Equatable {
    let meetingID: UUID
    let outputDirectory: URL
}

/// アプリ寿命の会議登録簿。過去会議の回収は既知の基点だけを読み、外部CLIを再起動しない。
@MainActor
final class AIRecordStore {
    @MainActor final class Record {
        fileprivate(set) var manifest: AIMeetingManifest
        let controller: AIConversationController
        let recovered: Bool
        var archive: MeetingArchive?
        var savedConversation: AIConversation?
        var saveResult: MeetingArchive.SaveResult?
        var saveWarning: String?
        var automaticSlotNeedsSave = false
        var hasUnpersistedChanges = true
        init(manifest: AIMeetingManifest, controller: AIConversationController, recovered: Bool) {
            self.manifest = manifest; self.controller = controller; self.recovered = recovered
        }
        /// 会議を終えたか。終えた会議は受信箱を監視せず、届いていない返事をもう取り込まない
        fileprivate(set) var ended = false
        /// 再起動で回収する対象か。保存の失敗は終えた後も残す。返事待ちは会議を終えるまで待つ。
        /// 取り消した依頼の返事と、人が答えていない確認質問は待たない(後片付けと同じ線引き)
        var needsRecovery: Bool {
            hasUnpersistedChanges || controller.minutes.needsRecovery || controller.hasUnsavedIngestion
                || (!ended && controller.conversation.questions.contains(where: \.isAwaitingResult))
        }
    }
    private(set) var records: [UUID: Record] = [:]
    /// AI未利用時の人の指定もここから取得し、後のcontrollerへ同じ参照を渡す。
    let minutesStores = MinutesStores()
    private(set) var warnings: [String] = []
    var onChange: (() -> Void)?
    /// 会議IDと、新しく取り込んだ返事。再起動で回収した会議では呼ばない
    var onNewResult: ((UUID, AIReplyNotice) -> Void)?
    /// 会議IDと、新しく取り込んだアラート。再起動で回収した会議では呼ばない
    var onNewAlert: ((UUID, AIAlertRecord, AIRequest) -> Void)?
    private let registry: AIFileStore
    private let makeHerdr: () throws -> AIHerdr
    private var unresolved: [AIRegistration] = []
    private var registryHealthy = true
    private var recovering = false
    init(directory: URL, makeHerdr: @escaping () throws -> AIHerdr = { AIHerdr(executable: try AIProcessRunner.executable("herdr")) }) {
        registry = AIFileStore(root: directory); self.makeHerdr = makeHerdr
    }
    func recover() {
        guard !recovering, records.isEmpty else { return }
        recovering = true
        defer { recovering = false }
        do {
            let entries = try AIJSON.decode([AIRegistration].self, from: registry.read(["ai-roots.json"]))
            guard Set(entries.map(\.meetingID)).count == entries.count else { throw AIError.conflict }
            for entry in entries {
                do {
                    let files = AIFileStore(root: entry.outputDirectory, allowsMissingParents: true), base = Self.base(entry.meetingID)
                    let manifestData: Data
                    do { manifestData = try files.read(base + ["manifest.json"]) }
                    catch AIFileError.missing {
                        // 削除済み・一時保存先の登録は復元に備えて保持するが、対処不能な警告は出さない。
                        unresolved.append(entry)
                        continue
                    }
                    let manifest = try AIJSON.decode(AIMeetingManifest.self, from: manifestData)
                    try validate(manifest, registration: entry)
                    let conversation = try AIJSON.decode(AIConversation.self, from: files.read(base + ["state.json"]))
                    // 回収用には実行できないadapterを渡す。herdr未導入でも記録を読める。
                    let controller = try AIConversationController(meetingID: entry.meetingID, outputDirectory: entry.outputDirectory,
                        herdr: AIHerdr(run: { _, _ in throw AIHerdrError.notReady }), recovered: conversation,
                        minutes: minutesStores.store(meetingID: entry.meetingID, markdownURL: manifest.markdownURL))
                    let record = Record(manifest: manifest, controller: controller, recovered: true)
                    records[entry.meetingID] = record
                    do {
                        let archive = try AIJSON.decode(MeetingArchive.self, from: files.read(base + ["archive.json"]))
                        try validate(archive, manifest: manifest)
                        record.archive = archive
                    } catch { record.saveWarning = "保存用の会議データを読めません。返事は受信箱に保持します" }
                    bind(record)
                    try controller.watch()
                    changed(record)
                    endWhenSettled(entry.meetingID)
                } catch { records[entry.meetingID] = nil; unresolved.append(entry); warnings.append("会議 \(entry.meetingID) の保存先を回収できません") }
            }
            recovering = false
            try persistRegistry()
        } catch AIFileError.missing { }
        catch { registryHealthy = false; warnings.append("AI会議の登録簿を読めません") }
        onChange?()
    }
    /// 会議を終える。受信箱の監視をやめ、保存の失敗が無ければ登録簿から外す。戻せない。
    /// 録音を止めた会議は後片付けの終わりに、起動時に回収した会議は返事待ちが片付くか上限を過ぎたときに呼ぶ
    func end(meetingID: UUID) {
        guard let record = records[meetingID], !record.ended else { return }
        record.controller.finish()
        record.ended = true
        changed(record)
    }
    /// 起動時に回収した会議を終えるまでの上限。録音を止めた会議の後片付けと同じ10分
    var recoveryTimeout: TimeInterval = 600
    var recoveryPollInterval: TimeInterval = 2
    /// 回収した会議の外部CLIは、アプリの終了で閉じないので返事を書き続けられる。返事待ちの間だけ待ってから終える
    private func endWhenSettled(_ meetingID: UUID) {
        let deadline = Date().addingTimeInterval(max(0, recoveryTimeout))
        let interval = max(0.05, recoveryPollInterval)
        Task { [weak self] in
            while let self, Date() < deadline,
                  self.records[meetingID]?.controller.conversation.questions.contains(where: \.isAwaitingResult) == true {
                try? await Task.sleep(for: .seconds(interval))
            }
            self?.end(meetingID: meetingID)
        }
    }
    func begin(meetingID: UUID, markdownURL: URL, config: ResolvedAIConfig) throws -> Record {
        try begin(meetingID: meetingID, markdownURL: markdownURL, profiles: [config])
    }
    func begin(meetingID: UUID, markdownURL: URL, profiles: [ResolvedAIConfig]) throws -> Record {
        guard registryHealthy, !profiles.isEmpty else { throw AIError.invalid("registry unavailable") }
        if let existing = records[meetingID] { return existing }
        let root = markdownURL.deletingLastPathComponent()
        let manifest = AIMeetingManifest(meetingID: meetingID, markdownURL: markdownURL, profiles: profiles)
        let controller = try AIConversationController(meetingID: meetingID, outputDirectory: root, herdr: makeHerdr(),
            minutes: minutesStores.store(meetingID: meetingID, markdownURL: markdownURL))
        let record = Record(manifest: manifest, controller: controller, recovered: false)
        try AIFileStore(root: root).write(AIJSON.encode(manifest), to: Self.base(meetingID) + ["manifest.json"], replacing: false)
        // 登録簿が保存できなければ、起動・送信へ進めない。
        records[meetingID] = record
        do { try persistRegistry() } catch { records[meetingID] = nil; throw error }
        bind(record); try controller.watch()
        return record
    }
    /// プロファイルの定義を固定値の記録へ足す。requestが参照する定義を残すため、
    /// 既存のプロファイルは書き換えず、新しいslotの追加だけを許す。
    func register(_ profile: ResolvedAIConfig, for record: Record) throws {
        guard !record.recovered, !record.manifest.profiles.contains(where: { $0.slot == profile.slot }) else { return }
        var updated = AIMeetingManifest(meetingID: record.manifest.meetingID, markdownURL: record.manifest.markdownURL,
            profiles: record.manifest.profiles + [profile])
        updated.automaticSlot = record.manifest.automaticSlot
        try AIFileStore(root: record.manifest.markdownURL.deletingLastPathComponent())
            .write(AIJSON.encode(updated), to: Self.base(record.manifest.meetingID) + ["manifest.json"])
        record.manifest = updated
    }

    func save(_ archive: inout MeetingArchive, for meetingID: UUID) -> MeetingArchive.SaveResult {
        guard let record = records[meetingID] else { return archive.save() }
        record.archive = archive; record.hasUnpersistedChanges = true
        persistArchive(record)
        if let updated = record.archive { archive = updated }
        do { try persistRegistry() } catch { warnings.append("AI会議の登録簿を保存できません") }
        return record.saveResult ?? .init(utterances: archive.original.utterances, message: record.saveWarning ?? "保存できません", succeeded: false)
    }

    /// 範囲表示の付随情報。保存失敗は本来の送信・紐づけを妨げない。
    func setAutomaticSlot(_ slot: Int, for record: Record) {
        guard !record.recovered, record.manifest.automaticSlot != slot || record.automaticSlotNeedsSave else { return }
        var manifest = record.manifest
        manifest.automaticSlot = slot
        record.manifest = manifest
        do {
            try AIFileStore(root: record.controller.outputDirectory)
                .write(AIJSON.encode(manifest), to: Self.base(manifest.meetingID) + ["manifest.json"])
            record.automaticSlotNeedsSave = false
        } catch {
            record.automaticSlotNeedsSave = true
            let warning = "自動送信の宛先を保存できません。再起動後の範囲表示に反映されないことがあります"
            if !warnings.contains(warning) { warnings.append(warning) }
        }
    }
    func retrySaves() {
        for record in records.values {
            record.controller.minutes.retrySelection()
            // 終えた会議は新しい返事を取り込まない。保存の失敗で回収に残る会議だけ、保存し直すために走査する
            if !record.ended || record.needsRecovery { record.controller.scan() }
        }
        for record in records.values where record.hasUnpersistedChanges {
            if record.archive == nil {
                do {
                    let archive = try AIJSON.decode(MeetingArchive.self, from: AIFileStore(root: record.controller.outputDirectory)
                        .read(Self.base(record.manifest.meetingID) + ["archive.json"]))
                    try validate(archive, manifest: record.manifest); record.archive = archive
                } catch { record.saveWarning = "保存用の会議データを読めません。返事は受信箱に保持します" }
            }
            persistArchive(record)
        }
        do { try persistRegistry() } catch { warnings.append("AI会議の登録簿を保存できません") }
        warnings = Array(Set(warnings)).sorted()
        onChange?()
    }
    private func bind(_ record: Record) {
        record.controller.minutes.onChange = { [weak self, weak record] in
            guard let self, let record else { return }; changed(record)
        }
        record.controller.onChange = { [weak self, weak record] in
            guard let self, let record else { return }; changed(record)
        }
        record.controller.onResult = { [weak self, weak record] notice in
            guard let self, let record, !record.recovered else { return }
            onNewResult?(record.manifest.meetingID, notice)
        }
        record.controller.onAlert = { [weak self, weak record] alert, request in
            guard let self, let record, !record.recovered else { return }
            onNewAlert?(record.manifest.meetingID, alert, request)
        }
    }
    /// パネルの「確認した」。会議の記録が無い・保存できないときは警告に残し、パネルからは外す。
    /// 保存できたか、保存先の会議がもう無いときにtrue。falseならパネルはアラートを出したままにする。
    /// 警告は、確認を保存できていないアラートが1件も無くなったときに消す。
    /// パネルは未確認を全件出すので、別のアラートの確認の成功で、残った失敗の警告を消さない。
    @discardableResult
    func acknowledgeAlert(meetingID: UUID, requestID: UUID) -> Bool {
        let warning = "アラートの確認を保存できません"
        guard let record = records[meetingID] else {
            unsavedAlertAcknowledgements.remove(requestID)
            if unsavedAlertAcknowledgements.isEmpty, warnings.contains(warning) {
                warnings.removeAll { $0 == warning }; onChange?()
            }
            return true
        }
        do {
            try record.controller.acknowledgeAlert(requestID)
            unsavedAlertAcknowledgements.remove(requestID)
            if unsavedAlertAcknowledgements.isEmpty, warnings.contains(warning) {
                warnings.removeAll { $0 == warning }; onChange?()
            }
            return true
        } catch {
            unsavedAlertAcknowledgements.insert(requestID)
            if !warnings.contains(warning) { warnings.append(warning) }
            onChange?()
            return false
        }
    }
    /// 「確認した」を保存できなかったアラートの依頼
    private var unsavedAlertAcknowledgements = Set<UUID>()
    private func changed(_ record: Record) {
        if record.savedConversation != record.controller.conversation {
            record.hasUnpersistedChanges = true
            if record.archive != nil { persistArchive(record) }
        }
        do { try persistRegistry() } catch { warnings.append("AI会議の登録簿を保存できません") }
        warnings = Array(Set(warnings)).sorted()
        onChange?()
    }
    private func persistArchive(_ record: Record) {
        guard var archive = record.archive else { return }
        do {
            try validate(archive, manifest: record.manifest)
            archive.original.ai = record.controller.conversation
            if let names = record.controller.conversation.speakerNames { archive.original.names = names }
            let files = AIFileStore(root: archive.markdownURL.deletingLastPathComponent())
            let path = Self.base(record.manifest.meetingID) + ["archive.json"]
            // Markdownの前に原データ。失敗時は既存Markdownへ手を付けない。
            try files.write(AIJSON.encode(archive), to: path)
            let result = archive.save()
            record.archive = archive; record.saveResult = result
            try files.write(AIJSON.encode(archive), to: path)
            record.hasUnpersistedChanges = !result.succeeded || !result.levelsSucceeded
            record.saveWarning = record.hasUnpersistedChanges ? result.message : nil
            // 音量だけの失敗で、会話が変わらないポーリングのたびに全文を保存し直さない。
            // 警告と明示的な再試行対象は上のフラグで維持する。
            if result.succeeded { record.savedConversation = record.controller.conversation }
        } catch { record.hasUnpersistedChanges = true; record.saveResult = nil; record.saveWarning = "会議データの保存に失敗。返事は受信箱に保持します" }
    }
    private func persistRegistry() throws {
        guard registryHealthy else { throw AIError.invalid("registry unavailable") }
        guard !recovering else { return }
        let active = records.values.filter(\.needsRecovery).map {
            AIRegistration(meetingID: $0.manifest.meetingID, outputDirectory: $0.controller.outputDirectory)
        }
        let entries = (unresolved + active).sorted { $0.meetingID.uuidString < $1.meetingID.uuidString }
        try registry.write(AIJSON.encode(entries), to: ["ai-roots.json"])
    }
    private func validate(_ manifest: AIMeetingManifest, registration: AIRegistration) throws {
        guard (1...AIMeetingManifest.currentSchemaVersion).contains(manifest.schemaVersion),
              manifest.meetingID == registration.meetingID,
              manifest.markdownURL.isFileURL, manifest.markdownURL.pathExtension == "md",
              manifest.markdownURL.deletingLastPathComponent().path == registration.outputDirectory.path else { throw AIError.mismatch }
    }
    private func validate(_ archive: MeetingArchive, manifest: AIMeetingManifest) throws {
        guard archive.markdownURL == manifest.markdownURL, archive.original.duration.isFinite, archive.original.duration >= 0,
              archive.original.utterances.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end >= $0.start }),
              archive.original.pauses.allSatisfy({ $0.audioTime.isFinite && $0.duration.isFinite && $0.audioTime >= 0 && $0.duration >= 0 }) else { throw AIError.invalid("archive") }
    }
    private static func base(_ id: UUID) -> [String] { [".kikigaki-context", id.uuidString, "ai"] }
}
