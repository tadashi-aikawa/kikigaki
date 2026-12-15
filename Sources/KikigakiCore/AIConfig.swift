import Foundation
import TOMLKit

public enum AIProvider: String, Codable, Equatable, Sendable { case codex, claude }

/// 利用者のCodex設定のうち、会議セッションの起動で引き継ぐ値だけを読む。設定ファイルは書き換えない。
public enum CodexUserConfig {
    private struct File: Decodable {
        struct Sandbox: Decodable { let writable_roots: [String]? }
        let sandbox_workspace_write: Sandbox?
    }
    /// `[sandbox_workspace_write].writable_roots`。読めない・無い場合は空。
    /// Codexの `-c` は同じキーを置き換えるため、会議用の受信箱を足すときは既存の許可先を先に写す。
    public static func writableRoots(at url: URL) -> [String] {
        guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8),
              let file = try? TOMLDecoder().decode(File.self, from: text) else { return [] }
        return (file.sandbox_workspace_write?.writable_roots ?? []).filter { $0.hasPrefix("/") && !$0.contains("\0") }
    }
}

/// nilと空の[[ai]]を区別する。環境のPATH探索・実行可能性・ディレクトリ存在確認はアプリ側。
public struct AIConfig: Codable, Equatable, Sendable {
    /// プロファイルの表示名。省略時は address から導く参加者名を使う
    public var name: String?
    public var cli: AIProvider?
    public var command: String?
    /// herdr CLIの絶対パス。GUI起動はシェルのPATHを持たないため、省略時はPATHと既知の置き場を探す
    public var herdrCommand: String?
    public var model: String?
    /// 推論の強さ。CLIごとの引数へ翻訳する。extraArgs との二重指定は拒否する
    public var effort: String?
    public var address: String?
    /// 話者と同じ画像ソース。省略・読込失敗時はイニシャルを使う。
    public var avatar: String?
    public var cwd: String?
    /// 取り下げた接続案のキー。書かれていたら設定エラーにして移行先を示す
    public var attach: Bool?
    /// 取り下げた接続案のキー。書かれていたら設定エラーにして移行先を示す
    public var displayAgent: String?
    public var extraArgs: [String]?
    /// すべての送信の末尾へ付く補助指示。
    public var alwaysPrompt: String?
    /// 返事の音とOS通知。nilは人が待つ返事だけ知らせる。判定は `AIReplyNotice.enabled`
    public var notifySound: Bool?
    public var notifyBanner: Bool?
    public var allowWork: Bool?
    public var identifySpeakers: Bool?
    /// 送信に置換辞書の提案を同梱する。仕様は docs/ai-participant.md の「置換辞書の提案」
    public var suggestReplacements: Bool?
    /// 手動・自動実行・録音開始シートの文面の初期値。
    public var initialPrompt: String?
    public var board: String?
    public var boardPrompt: String?
    public var boardLocation: String?
    public var autoIntervalMinutes: Int?
    /// 録音開始で自動送信を始める。配列全体で1つまで
    public var autoStart: Bool?
    /// nilならトップレベルの設定を引き継ぐ。
    public var sendFinal: Bool?
    /// 手動宛先の間に効く声の合図。nilは共通設定、空配列は無効。
    public var autoSendPhrases: [String]?

    public init(name: String? = nil, cli: AIProvider? = nil, command: String? = nil, herdrCommand: String? = nil, model: String? = nil,
                effort: String? = nil, address: String? = nil, avatar: String? = nil, cwd: String? = nil, attach: Bool? = nil,
                displayAgent: String? = nil,
                extraArgs: [String]? = nil, alwaysPrompt: String? = nil, notifySound: Bool? = nil,
                allowWork: Bool? = nil,
                initialPrompt: String? = nil, autoIntervalMinutes: Int? = nil, autoStart: Bool? = nil,
                board: String? = nil, boardPrompt: String? = nil, boardLocation: String? = nil,
                identifySpeakers: Bool? = nil, autoSendPhrases: [String]? = nil, notifyBanner: Bool? = nil,
                suggestReplacements: Bool? = nil, sendFinal: Bool? = nil) {
        self.sendFinal = sendFinal
        self.suggestReplacements = suggestReplacements
        self.autoSendPhrases = autoSendPhrases
        self.notifyBanner = notifyBanner
        self.identifySpeakers = identifySpeakers
        self.board = board; self.boardPrompt = boardPrompt; self.boardLocation = boardLocation
        self.name = name
        self.cli = cli; self.command = command; self.herdrCommand = herdrCommand; self.model = model; self.effort = effort
        self.address = address; self.avatar = avatar
        self.cwd = cwd; self.attach = attach; self.displayAgent = displayAgent
        self.extraArgs = extraArgs; self.alwaysPrompt = alwaysPrompt
        self.notifySound = notifySound
        self.allowWork = allowWork
        self.initialPrompt = initialPrompt; self.autoIntervalMinutes = autoIntervalMinutes; self.autoStart = autoStart
    }

    private enum RetiredKeys: String, CodingKey { case prompt, autoPrompt }

    public init(from decoder: Decoder) throws {
        let retired = try decoder.container(keyedBy: RetiredKeys.self)
        let migrations: [(RetiredKeys, String)] = [(.prompt, "alwaysPrompt"), (.autoPrompt, "initialPrompt")]
        let issues = migrations.filter { retired.contains($0.0) }.map { "\($0.0.rawValue) は \($0.1) に名前が変わりました" }
        guard issues.isEmpty else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: issues.joined(separator: "。")))
        }
        let values = try decoder.container(keyedBy: CodingKeys.self)
        name = try values.decodeIfPresent(String.self, forKey: .name)
        cli = try values.decodeIfPresent(AIProvider.self, forKey: .cli)
        command = try values.decodeIfPresent(String.self, forKey: .command)
        herdrCommand = try values.decodeIfPresent(String.self, forKey: .herdrCommand)
        model = try values.decodeIfPresent(String.self, forKey: .model)
        effort = try values.decodeIfPresent(String.self, forKey: .effort)
        address = try values.decodeIfPresent(String.self, forKey: .address)
        avatar = try values.decodeIfPresent(String.self, forKey: .avatar)
        cwd = try values.decodeIfPresent(String.self, forKey: .cwd)
        attach = try values.decodeIfPresent(Bool.self, forKey: .attach)
        displayAgent = try values.decodeIfPresent(String.self, forKey: .displayAgent)
        extraArgs = try values.decodeIfPresent([String].self, forKey: .extraArgs)
        alwaysPrompt = try values.decodeIfPresent(String.self, forKey: .alwaysPrompt)
        notifySound = try values.decodeIfPresent(Bool.self, forKey: .notifySound)
        notifyBanner = try values.decodeIfPresent(Bool.self, forKey: .notifyBanner)
        allowWork = try values.decodeIfPresent(Bool.self, forKey: .allowWork)
        identifySpeakers = try values.decodeIfPresent(Bool.self, forKey: .identifySpeakers)
        suggestReplacements = try values.decodeIfPresent(Bool.self, forKey: .suggestReplacements)
        initialPrompt = try values.decodeIfPresent(String.self, forKey: .initialPrompt)
        board = try values.decodeIfPresent(String.self, forKey: .board)
        boardPrompt = try values.decodeIfPresent(String.self, forKey: .boardPrompt)
        boardLocation = try values.decodeIfPresent(String.self, forKey: .boardLocation)
        autoIntervalMinutes = try values.decodeIfPresent(Int.self, forKey: .autoIntervalMinutes)
        autoStart = try values.decodeIfPresent(Bool.self, forKey: .autoStart)
        sendFinal = try values.decodeIfPresent(Bool.self, forKey: .sendFinal)
        autoSendPhrases = try values.decodeIfPresent([String].self, forKey: .autoSendPhrases)
    }

    /// address から導く既定のプロファイル名。設定の name を省略したときのキーにもなる
    public var resolvedName: String {
        if let name { return name.trimmingCharacters(in: .whitespaces) }
        let value = (address ?? "迅雷へ").trimmingCharacters(in: .whitespaces)
        return value.hasSuffix("へ") ? String(value.dropLast()) : value
    }

    public func validate(label: String = "ai") throws {
        func invalid(_ message: String) -> ConfigError { .invalid(description: label + ": " + message) }
        if let autoSendPhrases { try AutoSendPhrase.validate(autoSendPhrases, label: label + ".autoSendPhrases") }
        if let name, !AIValidation.singleLine(name) || name.trimmingCharacters(in: .whitespaces).isEmpty
            || name.utf8.count > AILimits.profileNameBytes {
            throw invalid("name must be non-empty, single-line and at most \(AILimits.profileNameBytes) bytes")
        }
        if let command, !AIValidation.absolutePath(command) { throw invalid("command must be absolute") }
        if let herdrCommand, !AIValidation.absolutePath(herdrCommand) { throw invalid("herdrCommand must be absolute") }
        if let cwd, !AIValidation.absolutePath(cwd), !(cwd.hasPrefix("~/") && !cwd.contains("\0")) {
            throw invalid("cwd must be absolute or start with ~/")
        }
        if let model, !AIValidation.singleLine(model) { throw invalid("model must be non-empty and single-line") }
        if let avatar {
            guard AIValidation.singleLine(avatar) else { throw invalid("avatar must be non-empty and single-line") }
            if avatar.contains("://") {
                guard let url = URL(string: avatar), ["http", "https"].contains(url.scheme?.lowercased()),
                      let host = url.host, !host.isEmpty else { throw invalid("avatar URL must use http or https and include a host") }
            }
        }
        if let address, !AIValidation.singleLine(address) || address.trimmingCharacters(in: .whitespaces) == "へ" {
            throw invalid("address must contain one non-empty participant name")
        }
        // 稼働中ペインへ接続する案は取り下げた。黙って無視すると、接続するつもりの設定で
        // 新規起動が始まってしまうため、書かれていたら止めて移行先を示す。
        if attach != nil {
            throw invalid("attach is no longer supported. KIKIGAKI launches its own session")
        }
        if displayAgent != nil {
            throw invalid("displayAgent is no longer supported. KIKIGAKI launches its own session")
        }
        if let effort, !AIEffort.values(for: cli ?? .codex).contains(effort) {
            throw invalid("effort must be one of " + AIEffort.values(for: cli ?? .codex).joined(separator: ", "))
        }
        if let alwaysPrompt, alwaysPrompt.utf8.count > AILimits.questionBytes || alwaysPrompt.contains("\0") {
            throw invalid("alwaysPrompt exceeds limit or contains NUL")
        }
        try AIExtraArguments.validate(extraArgs ?? [], provider: cli ?? .codex, label: label)
        if let initialPrompt, initialPrompt.utf8.count > AILimits.questionBytes || initialPrompt.contains("\0") {
            throw invalid("initialPrompt exceeds limit or contains NUL")
        }
        if let autoIntervalMinutes, !(1...120).contains(autoIntervalMinutes) {
            throw invalid("autoIntervalMinutes must be 1...120")
        }
        if let board { try BoardHeading.validate(board) }
        if let boardPrompt {
            guard board != nil else { throw invalid("boardPrompt requires board") }
            try AIValidation.text(boardPrompt, limit: AILimits.questionBytes, nonempty: true)
        }
        if let boardLocation {
            guard board != nil else { throw invalid("boardLocation requires board") }
            try AIValidation.text(boardLocation, limit: AILimits.questionBytes, nonempty: true)
            try AIValidation.text(BoardPrompt.compose(base: boardPrompt ?? BoardPrompt.builtIn, location: boardLocation),
                                  limit: AILimits.questionBytes, nonempty: true)
        }
        if autoStart == true, board == nil, (initialPrompt ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw invalid("autoStart requires a non-empty initialPrompt")
        }
    }
}

/// 配列の `[[ai]]` を読む。並び順が既定の優先順位になり、1つ目が既定。
public struct AIProfileList: Codable, Equatable, Sendable {
    public var profiles: [AIConfig]
    public var first: AIConfig? { profiles.first }

    public init(_ profiles: [AIConfig]) { self.profiles = profiles }

    public init(from decoder: any Decoder) throws {
        // 単数の `[ai]` は受け付けない。型の不一致のままだと直し方が伝わらないので書き方を示す。
        guard (try? decoder.unkeyedContainer()) != nil else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "ai must be written as [[ai]]"))
        }
        profiles = try decoder.singleValueContainer().decode([AIConfig].self)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(profiles)
    }

    public func validate() throws {
        func invalid(_ message: String) -> ConfigError { .invalid(description: "ai: " + message) }
        guard !profiles.isEmpty else { throw invalid("must contain at least one profile") }
        var names = Set<String>()
        for (index, profile) in profiles.enumerated() {
            try profile.validate(label: "ai[\(index)]")
            // boardの重複は許す。自動送信は会議に1つで、会議の見出しは初回の自動送信で固定し異なる見出しだけを拒否する。
            // 同じ見出しを複数の宛先に持たせれば、会議の途中で担当のAIを替えても同じボードを更新し続けられる。
            guard names.insert(profile.resolvedName).inserted else {
                throw invalid("name must be unique: \(profile.resolvedName)")
            }
            // herdr自体はプロファイルごとに分けない。1つのadapterで全チャネルを扱うので、
            // 2つ目以降に別の値を書いても効かない。**省略は先頭を引き継ぎ**、明示した値だけ突き合わせる。
            // 省略まで拒否すると、共通の絶対パスを全プロファイルへ書き写させることになる。
            guard index == 0 || profile.herdrCommand == nil || profile.herdrCommand == profiles[0].herdrCommand else {
                throw invalid("herdrCommand is shared. it must match the first profile or be omitted")
            }
        }
        guard profiles.filter({ $0.autoStart == true }).count <= 1 else {
            throw invalid("autoStart is allowed on at most one profile")
        }
    }
}

public struct ResolvedAIConfig: Codable, Equatable, Sendable {
    public static let defaultCWD = "~/Library/Application Support/KIKIGAKI/ai-work/"
    /// 会議開始時に割り当てる1始まりの通し番号。`ai/sessions/<slot>/` の枝名になる
    public let slot: Int
    public let name: String
    public let cli: AIProvider
    public let command: String?
    public let herdrCommand: String?
    public let model: String?
    public let effort: String?
    public let address: String
    public let avatar: String?
    public let cwd: URL
    public let extraArgs: [String]
    public let alwaysPrompt: String
    /// nilは未指定。人が待つ返事だけ知らせる。判定は `AIReplyNotice.enabled`
    public let notifySound: Bool?
    public let notifyBanner: Bool?
    public let allowWork: Bool
    public let identifySpeakers: Bool
    public let suggestReplacements: Bool
    public let initialPrompt: String
    public let board: String?
    public let boardPrompt: String?
    public let boardLocation: String?
    public var scheduledPrompt: String { board == nil ? initialPrompt : (boardPrompt ?? BoardPrompt.builtIn) }
    public func scheduledPrompt(minutesPath: String?) -> String {
        guard board != nil, minutesPath == nil, let boardLocation else { return scheduledPrompt }
        return BoardPrompt.compose(base: scheduledPrompt, location: boardLocation)
    }
    public func boardStartIssue(minutesPath: String?) -> String? {
        board != nil && minutesPath == nil && boardLocation == nil ? BoardPrompt.missingLocation : nil
    }
    public let autoIntervalMinutes: Int
    public let autoStart: Bool
    public let sendFinal: Bool
    public let autoSendPhrases: [String]?
    /// herdrの `agent prompt` が締めに送るEnterに続けて送るキー。空なら既定のEnterだけで確定する。
    /// 値は `[aiSubmitKeys]` のうち、この宛先のCLIの分
    public let submitKeys: [String]
    public var participantName: String { address.hasSuffix("へ") ? String(address.dropLast()) : address }
    /// 起動引数へ翻訳した effort
    public var effortArguments: [String] { AIEffort.arguments(effort, provider: cli) }

    public init(config: AIConfig, home: URL, slot: Int = 1, submitKeys: [String] = []) {
        self.slot = slot
        self.submitKeys = submitKeys
        name = config.resolvedName
        cli = config.cli ?? .codex; command = config.command; herdrCommand = config.herdrCommand; model = config.model
        effort = config.effort
        address = config.address?.trimmingCharacters(in: .whitespaces) ?? "迅雷へ"
        avatar = config.avatar.map {
            $0.lowercased().hasPrefix("http://") || $0.lowercased().hasPrefix("https://")
                ? $0 : ResolvedConfig.expand($0, home: home).path
        }
        cwd = ResolvedConfig.expand(config.cwd ?? Self.defaultCWD, home: home)
        extraArgs = config.extraArgs ?? []; alwaysPrompt = config.alwaysPrompt ?? ""
        notifySound = config.notifySound; notifyBanner = config.notifyBanner
        allowWork = config.allowWork ?? true
        identifySpeakers = config.identifySpeakers ?? false
        suggestReplacements = config.suggestReplacements ?? false
        initialPrompt = config.initialPrompt ?? ""; autoIntervalMinutes = config.autoIntervalMinutes ?? 3
        board = config.board; boardPrompt = config.boardPrompt; boardLocation = config.boardLocation
        autoStart = config.autoStart ?? false
        sendFinal = config.sendFinal ?? true
        autoSendPhrases = config.autoSendPhrases
    }

    private enum CodingKeys: String, CodingKey {
        // 保存済みmanifestのキーは改名せず、新旧アプリで同じ形式を読む。
        case cli, command, herdrCommand, model, address, cwd, extraArgs, notifySound, notifyBanner, allowWork
        case alwaysPrompt = "prompt"
        case autoIntervalMinutes, board, boardPrompt, boardLocation
        case initialPrompt = "autoPrompt"
        case slot, name, effort, autoStart, avatar, identifySpeakers, suggestReplacements
        case autoSendPhrases, submitKeys, sendFinal
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        cli = try values.decode(AIProvider.self, forKey: .cli)
        command = try values.decodeIfPresent(String.self, forKey: .command)
        herdrCommand = try values.decodeIfPresent(String.self, forKey: .herdrCommand)
        model = try values.decodeIfPresent(String.self, forKey: .model)
        address = try values.decode(String.self, forKey: .address)
        avatar = try values.decodeIfPresent(String.self, forKey: .avatar)
        cwd = try values.decode(URL.self, forKey: .cwd)
        extraArgs = try values.decode([String].self, forKey: .extraArgs)
        alwaysPrompt = try values.decode(String.self, forKey: .alwaysPrompt)
        // 未指定を区別する前の会議は `false` を書いており、明示のfalseとして読む。
        notifySound = try values.decodeIfPresent(Bool.self, forKey: .notifySound)
        notifyBanner = try values.decodeIfPresent(Bool.self, forKey: .notifyBanner)
        // 旧会議のmanifestにこのキーが無い場合だけ、以前の作業可能な契約を引き継ぐ。
        allowWork = try values.contains(.allowWork) ? values.decode(Bool.self, forKey: .allowWork) : true
        identifySpeakers = try values.contains(.identifySpeakers) ? values.decode(Bool.self, forKey: .identifySpeakers) : false
        suggestReplacements = try values.contains(.suggestReplacements) ? values.decode(Bool.self, forKey: .suggestReplacements) : false
        initialPrompt = try values.contains(.initialPrompt) ? values.decode(String.self, forKey: .initialPrompt) : ""
        board = try values.contains(.board) ? values.decode(String.self, forKey: .board) : nil
        boardPrompt = try values.contains(.boardPrompt) ? values.decode(String.self, forKey: .boardPrompt) : nil
        boardLocation = try values.contains(.boardLocation) ? values.decode(String.self, forKey: .boardLocation) : nil
        autoIntervalMinutes = try values.contains(.autoIntervalMinutes) ? values.decode(Int.self, forKey: .autoIntervalMinutes) : 3
        // 複数プロファイル以前のmanifestは1つ目の新規起動プロファイルとして読む。
        slot = try values.contains(.slot) ? values.decode(Int.self, forKey: .slot) : 1
        effort = try values.decodeIfPresent(String.self, forKey: .effort)
        autoStart = try values.contains(.autoStart) ? values.decode(Bool.self, forKey: .autoStart) : false
        sendFinal = try values.contains(.sendFinal) ? values.decode(Bool.self, forKey: .sendFinal) : true
        autoSendPhrases = try values.decodeIfPresent([String].self, forKey: .autoSendPhrases)
        // 送信キーより前の会議はEnterだけで送っていた
        submitKeys = try values.decodeIfPresent([String].self, forKey: .submitKeys) ?? []
        if !submitKeys.isEmpty { try AISubmitKeys.validate(submitKeys, label: "submitKeys") }
        let fallbackName = address.hasSuffix("へ") ? String(address.dropLast()) : address
        name = try values.contains(.name) ? values.decode(String.self, forKey: .name) : fallbackName
        guard slot > 0, !name.isEmpty else { throw AIError.invalid("profile slot/name") }
        // 宛名から補った名前には長さの制限を掛けない。旧manifestは `name` を持たず、
        // 長い宛名の会議が復号できなくなると未完了の回収まで止まる。
        // 明示された `name` は設定の解析時と同じ基準で検証する。
        try AIConfig(name: name == fallbackName ? nil : name, cli: cli, effort: effort, avatar: avatar,
                     initialPrompt: initialPrompt, autoIntervalMinutes: autoIntervalMinutes, board: board, boardPrompt: boardPrompt,
                     boardLocation: boardLocation, autoSendPhrases: autoSendPhrases).validate()
    }
}

/// `[aiSubmitKeys]`。利用者がCLIのキー設定で送信のキーを変えたときに書く。
/// 未知のCLI名は他の未知キーと同じくアプリでは無視し、スキーマでエディタに指摘させる。
public struct AISubmitKeysConfig: Codable, Equatable, Sendable {
    public var codex: [String]?
    public var claude: [String]?
    public init(codex: [String]? = nil, claude: [String]? = nil) { self.codex = codex; self.claude = claude }
    public func keys(for provider: AIProvider) -> [String]? { provider == .codex ? codex : claude }
    func validate() throws {
        for case let (cli, keys?) in [("codex", codex), ("claude", claude)] {
            try AISubmitKeys.validate(keys, label: "aiSubmitKeys.\(cli)")
        }
    }
}

/// 送信キーの書式。herdrの `agent send-keys` へそのまま渡すので、herdrが読める書き方の一部だけを受け付ける。
///
/// - herdrの `agent prompt` は本文の後に必ずEnterを送る。送信キーを変えた利用者ではそのEnterが改行になり、
///   続けてこのキーを送ると確定する(実測: herdr 0.9.5、Codex 0.167.2のCtrl+EnterとShift+Enter)
/// - 2打鍵以上の組 (例: Claude Codeの `ctrl+x ctrl+s`) は1要素に1打鍵ずつ書く
/// - 名前の範囲: herdrの `parse_key_combo` が読む名前のうち、送信に割り当てうるもの。先頭の `-` は
///   コマンドの引数として読まれるので拒む
public enum AISubmitKeys {
    public static let maxKeys = 4
    static let modifiers: Set<String> = ["ctrl", "control", "shift", "alt", "option", "meta", "cmd", "command", "super"]
    static let namedKeys: Set<String> = ["enter", "return", "space", "tab", "esc", "escape", "backspace",
                                         "up", "down", "left", "right",
                                         "plus", "minus", "comma", "period", "slash", "backslash", "quote",
                                         "double_quote", "double-quote", "semicolon", "colon", "percent", "ampersand", "backtick"]

    public static func valid(_ key: String) -> Bool {
        guard !key.hasPrefix("-"), key.unicodeScalars.allSatisfy({ (33...126).contains($0.value) }) else { return false }
        // herdrと同じく、`+` 単独と末尾の `++` は `+` のキーとして読む
        if key == "+" { return true }
        let literalPlus = key.hasSuffix("++")
        let tokens = (literalPlus ? String(key.dropLast(2)) : key)
            .split(separator: "+", omittingEmptySubsequences: false).map { $0.lowercased() }
        guard !tokens.contains(where: \.isEmpty), tokens.count == Set(tokens).count else { return false }
        let bodies = tokens.filter { !modifiers.contains($0) }
        if literalPlus { return bodies.isEmpty }
        guard bodies.count == 1, let body = bodies.first else { return false }
        if namedKeys.contains(body) || body.count == 1 { return true }
        guard body.hasPrefix("f"), let number = Int(body.dropFirst()), String(number) == body.dropFirst() else { return false }
        return (1...20).contains(number)
    }

    static func validate(_ keys: [String], label: String) throws {
        // 空配列は「Enterも送らない」と読めてしまう。既定へ戻すなら書かない
        guard (1...maxKeys).contains(keys.count) else {
            throw ConfigError.invalid(description: "\(label) must have 1...\(maxKeys) keys; omit it to submit with Enter")
        }
        if let key = keys.first(where: { !valid($0) }) {
            throw ConfigError.invalid(description:
                "\(label) must be keys like ctrl+enter, shift+enter or ctrl+x (got: \(key))")
        }
    }

    /// `agent prompt` の締めのEnterに続けて送るキー。Enterだけの指定は既定と同じで、重ねて送らない
    public static func afterPrompt(_ keys: [String]?) -> [String] {
        guard let keys, !(keys.count == 1 && ["enter", "return"].contains(keys[0].lowercased())) else { return [] }
        return keys
    }
}

/// 推論の強さ。CLIごとに渡し方も値域も違うので、設定は専用キーで受けて起動時に翻訳する。
///
/// codexの値域は `codex-rs/protocol/src/openai_models.rs` の `ReasoningEffort` から採る。
/// 同リポジトリの `core/config.schema.json` はこのキーを「モデルが提示する非空の文字列」として
/// 定義しており、実際に通る値はモデル依存になる。ここで先に弾き、CLIが拒否したら起動失敗として扱う。
/// claudeの値域は `claude --help` の実測(2.1.266)。
public enum AIEffort {
    public static func values(for provider: AIProvider) -> [String] {
        provider == .codex
            ? ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"]
            : ["low", "medium", "high", "xhigh", "max"]
    }
    /// codexの `-c` の値はTOMLとして解釈されるため、文字列はクォートを付けて渡す。
    public static func arguments(_ effort: String?, provider: AIProvider) -> [String] {
        guard let effort, !effort.isEmpty else { return [] }
        return provider == .codex ? ["-c", "model_reasoning_effort=\"\(effort)\""] : ["--effort", effort]
    }
    /// 翻訳結果と衝突する追加指定。受理すると順序依存でどちらが効くか読めなくなる
    static func conflicting(_ argument: String, provider: AIProvider) -> Bool {
        let key = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)[0]
        return provider == .codex ? key == "model_reasoning_effort" : key == "--effort"
    }
}

/// 未知の引数を通すと値と起動時promptを区別できないため、対応済みの追加指定だけを受け付ける。
/// 設定・接続先・hooksの自由上書きは受け付けない。権限モードの選択は利用者が明示した場合だけ。
public enum AIExtraArguments {
    public static func validate(_ arguments: [String], provider: AIProvider, label: String = "ai") throws {
        let flags: Set<String> = provider == .codex ? ["--search", "--no-alt-screen", "--strict-config"] : ["--verbose"]
        let options: [String: Set<String>?] = provider == .codex
            ? ["--sandbox": ["read-only", "workspace-write", "danger-full-access"],
               "-s": ["read-only", "workspace-write", "danger-full-access"],
               "--ask-for-approval": ["on-request", "never"], "-a": ["on-request", "never"], "--add-dir": nil]
            : ["--permission-mode": ["default", "manual", "acceptEdits", "plan", "auto", "dontAsk"], "--add-dir": nil]
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            guard !argument.contains("\0") else { throw ConfigError.invalid(description: "\(label).extraArgs contains NUL") }
            guard !AIEffort.conflicting(argument, provider: provider) else {
                throw ConfigError.invalid(description: "\(label).extraArgs must not set the reasoning effort. use \(label).effort instead")
            }
            if flags.contains(argument) { index += 1; continue }
            let pair = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            let key = pair[0]
            guard options.keys.contains(key) else { throw ConfigError.invalid(description: "unsupported \(label).extraArgs: \(key)") }
            let value: String
            if pair.count == 2 { value = pair[1] } else {
                index += 1
                guard index < arguments.count else { throw ConfigError.invalid(description: "missing value for \(key)") }
                value = arguments[index]
            }
            guard AIValidation.singleLine(value), !value.hasPrefix("-") else {
                throw ConfigError.invalid(description: "invalid value for \(key)")
            }
            if let allowed = options[key]!, !allowed.contains(value) {
                throw ConfigError.invalid(description: "invalid value for \(key)")
            }
            if key == "--add-dir", !AIValidation.absolutePath(value) {
                throw ConfigError.invalid(description: "--add-dir must be absolute")
            }
            index += 1
        }
    }
}
