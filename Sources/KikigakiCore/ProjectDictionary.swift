import Foundation

/// プロジェクトで共有する置換辞書。仕様は docs/replacement-dictionary.md の「プロジェクトの辞書」
///
/// 議事録のあるディレクトリから上へたどり、最も近い `.kikigaki/dictionary.toml` を使う。
/// 議事録はドキュメントのリポジトリに置くことが多いので、設定を書かずにリポジトリの辞書が効き、gitで共有できる。
public enum ProjectDictionary {
    public static let directoryName = ".kikigaki"

    /// 最も近いプロジェクトの辞書ファイル。見つからなければnil。
    ///
    /// - 議事録のあるディレクトリから順に親へ上がる。ホームディレクトリとルートは見ない。個人の辞書と取り違えないため
    /// - 複数あっても近い1つだけを使う。どの辞書が効いて、どこへ登録するかを1つに決めるため
    /// - リンク切れも見つかったものとして返す。読み込みで失敗させ、黙って上の辞書へ切り替えない
    public static func url(minutes: URL, home: URL, exists: (URL) -> Bool = Self.exists) -> URL? {
        let home = home.standardizedFileURL
        let homeID = Self.fileID(home)
        var directory = minutes.standardizedFileURL.deletingLastPathComponent()
        while directory.path != "/" && !directory.path.isEmpty && !Self.same(directory, home, homeID) {
            let candidate = directory.appendingPathComponent(directoryName).appendingPathComponent(ReplacementDictionaryFile.fileName)
            if exists(candidate) { return candidate }
            directory = directory.deletingLastPathComponent()
        }
        return nil
    }

    /// ホームディレクトリか。綴りの違うパスでも同じディレクトリを指すことがあるので、ファイルの同一性でも比べる。
    /// 例: 大文字と小文字を区別しないボリューム、`/System/Volumes/Data/Users/<名前>`、ホームディレクトリへのシンボリックリンク
    private static func same(_ directory: URL, _ home: URL, _ homeID: FileID?) -> Bool {
        if directory.path.utf8.elementsEqual(home.path.utf8) { return true }
        guard let homeID, let id = fileID(directory) else { return false }
        return id == homeID
    }

    /// リンク先をたどったファイルの同一性。ボリュームとiノードで見る
    struct FileID: Equatable { let device: Int64; let inode: UInt64 }

    static func fileID(_ url: URL) -> FileID? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return FileID(device: Int64(info.st_dev), inode: UInt64(info.st_ino))
    }

    /// 無いと確かめられたときだけfalse。リンク切れと、権限が無いなどで確かめられないときは見つかったものとする。
    /// 確かめられないまま親へ進むと、上のプロジェクトの辞書か個人の辞書へ黙って登録してしまう
    public static func exists(_ url: URL) -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        if errno != ENOENT && errno != ENOTDIR { return true }
        // 途中のリンク切れ。`.kikigaki` やその上のディレクトリのリンク先が見えなくなったとき
        return brokenLink(on: url) != nil
    }

    /// パスの途中にあるリンク切れのシンボリックリンク。ルートから順に見て、普通に無いところまで来たら止める
    static func brokenLink(on url: URL) -> String? {
        var path = ""
        var info = stat()
        for component in url.standardizedFileURL.pathComponents.dropFirst() {
            path += "/" + component
            guard lstat(path, &info) == 0 else { return nil }
            if (info.st_mode & S_IFMT) == S_IFLNK, stat(path, &info) != 0 { return path }
        }
        return nil
    }

    /// 辞書を読む。置き場までのパスのリンク切れと、権限が無く確かめられないファイルは、空の辞書にせず失敗にする。
    /// プロジェクトの `.kikigaki` も、個人の辞書の置き場も同じ扱い。アプリと `--smoke` は両方をこれで読む
    public static func load(from url: URL) throws -> ReplacementDictionary {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno != ENOENT && errno != ENOTDIR { throw ReplacementDictionaryFile.FileError.unreadable(path: url.path) }
            if let broken = brokenLink(on: url) { throw ReplacementDictionaryFile.FileError.brokenSymlink(path: broken) }
        }
        return try ReplacementDictionaryFile.load(from: url)
    }

    /// 個人の辞書にプロジェクトの辞書を重ねる。同じ聞き違いはプロジェクトの語を使う。
    /// 誰が書き起こしても同じ表記にそろえるため。個人の辞書は、プロジェクトに無い聞き違いを補う
    public static func layered(personal: ReplacementDictionary, project: ReplacementDictionary) -> ReplacementDictionary {
        guard !project.isEmpty else { return personal }
        guard !personal.isEmpty else { return project }
        // 語ごとにまとめない。Stringの等価は正準等価なので、まとめると個人の語の表記がプロジェクトの表記に変わる。
        // 同じ語の項目が2つ並んでも、検証は聞き違いの重なりだけを見る
        var entries = project.entries
        for entry in personal.entries {
            let rest = entry.variants.filter { project.word(for: $0) == nil }
            if !rest.isEmpty { entries.append(.init(word: entry.word, variants: rest)) }
        }
        // 個人とプロジェクトはそれぞれ検証済みで、重なる聞き違いは除いた。通らなければプロジェクトだけを当てる
        return (try? ReplacementDictionary(entries: entries)) ?? project
    }
}

/// 辞書の登録先
public enum ReplacementDictionaryTarget: Equatable, Sendable {
    case personal, project
}

/// 個人の辞書と、表示中の会議のプロジェクトの辞書。会議に当てる辞書と登録先を決める。
/// 仕様は docs/replacement-dictionary.md の「プロジェクトの辞書」
public struct ReplacementDictionarySources {
    public let personalURL: URL
    public private(set) var personal = ReplacementDictionary.empty
    public private(set) var project: (url: URL, dictionary: ReplacementDictionary)?
    /// 最後にプロジェクトの辞書を探した議事録。`.none` はまだ探していない
    private var searched: String??
    private let home: URL
    private let find: (URL, URL) -> URL?
    private let load: (URL) throws -> ReplacementDictionary

    public init(personalURL: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser,
                find: @escaping (URL, URL) -> URL? = { ProjectDictionary.url(minutes: $0, home: $1) },
                load: @escaping (URL) throws -> ReplacementDictionary = ProjectDictionary.load(from:)) {
        self.personalURL = personalURL; self.home = home; self.find = find; self.load = load
    }

    /// 会議に当てる辞書。同じ聞き違いはプロジェクトの語を使う
    public var dictionary: ReplacementDictionary {
        project.map { ProjectDictionary.layered(personal: personal, project: $0.dictionary) } ?? personal
    }

    public var projectURL: URL? { project?.url }

    /// 個人の辞書を読み直す。読めなければ前の辞書のまま投げる
    public mutating func reloadPersonal() throws {
        personal = try load(personalURL)
    }

    public mutating func setPersonal(_ dictionary: ReplacementDictionary) { personal = dictionary }

    public enum ProjectChange: Equatable {
        case unchanged, changed
        /// 読めなかった。同じファイルなら前の辞書のまま。別のファイルなら語は当てず、登録先としてだけ持つ
        case failed(URL, String)
    }

    /// 議事録が変わったらプロジェクトの辞書を探し直す。`force` は同じ議事録でも探し直して読み直す
    public mutating func refreshProject(minutesPath: String?, force: Bool = false) -> ProjectChange {
        // バイト列で比べる。正規化の形を区別するボリュームでは、正準等価なパスが別のディレクトリになる
        if !force, case .some(let path) = searched, Self.samePath(path, minutesPath) { return .unchanged }
        // 前に探した議事録と同じディレクトリか。リンク切れで辞書を読めないとき、前の辞書を残してよいかに使う
        let previousDirectory: String?? = searched.map { $0.map { URL(fileURLWithPath: $0).deletingLastPathComponent().path } }
        let sameDirectory = previousDirectory.map { Self.samePath($0, minutesPath.map { URL(fileURLWithPath: $0).deletingLastPathComponent().path }) } ?? false
        searched = .some(minutesPath)
        let before = project.map { ($0.url, $0.dictionary) }
        // 個人の辞書と同じファイルなら、プロジェクトの辞書として別に持たない。片方だけ更新して食い違わないため
        guard let url = minutesPath.flatMap({ find(URL(fileURLWithPath: $0), home) }), !Self.sameFile(url, personalURL) else {
            project = nil
            return before == nil ? .unchanged : .changed
        }
        do {
            let dictionary = try load(url)
            project = (url, dictionary)
            return before.map { $0.0 == url && $0.1 == dictionary } == true ? .unchanged : .changed
        } catch {
            // 前のプロジェクトの語を別のプロジェクトの会議へ当てない。
            // 見つけたファイルは登録先として残す。外すとAIの「登録」がプロジェクト用の語を個人の辞書へ書き、ほかの会議にも効いてしまう
            // 次のときは前に読めた語と登録先を残す。表示中の会議を置換の外れた本文で保存し直さない
            // - 別名のパスから同じファイルを読み直した
            // - 前と同じディレクトリの議事録で、前の辞書と同じリンク切れで失敗した。共有ディレクトリのリンクが切れると、
            //   探索がリンク切れの手前で止まり別のファイルに見えるため。読み直しと、議事録のファイル名だけの変更が当たる。
            //   リンクの先が見えない間は、別のディレクトリの議事録がどのプロジェクトか分からないので残さない
            let keeps = project.map { previous in
                if Self.sameFile(previous.url, url) { return true }
                guard sameDirectory, let broken = ProjectDictionary.brokenLink(on: previous.url) else { return false }
                return ProjectDictionary.brokenLink(on: url) == broken
            } ?? false
            if !keeps { project = (url, .empty) }
            return .failed(url, String(describing: error))
        }
    }

    private static func samePath(_ a: String?, _ b: String?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (x?, y?): return x.utf8.elementsEqual(y.utf8)
        default: return false
        }
    }

    /// パスはバイト列が同じときだけ同じとみなす。正規化の形を区別するファイルシステムでは、正準等価なパスが別のファイルになる
    static func sameFile(_ a: URL, _ b: URL) -> Bool {
        if a.standardizedFileURL.path.utf8.elementsEqual(b.standardizedFileURL.path.utf8) { return true }
        guard let x = ProjectDictionary.fileID(a), let y = ProjectDictionary.fileID(b) else { return false }
        return x == y
    }

    /// 登録したファイルの辞書を差し替える
    public mutating func replace(_ target: ReplacementDictionaryTarget, with dictionary: ReplacementDictionary) {
        switch target {
        case .personal: personal = dictionary
        case .project: if let url = project?.url { project = (url, dictionary) }
        }
    }

    /// 登録先のファイル。プロジェクトの辞書が無ければ個人の辞書
    public func url(for target: ReplacementDictionaryTarget) -> URL {
        target == .project ? project?.url ?? personalURL : personalURL
    }

    public func resolved(_ target: ReplacementDictionaryTarget) -> ReplacementDictionaryTarget {
        target == .project && project != nil ? .project : .personal
    }

    /// 個人の辞書へ登録しても、プロジェクトの辞書の別の語が勝って効かない聞き違い。プロジェクトの語を返す。
    /// 同じ組は返さない。プロジェクトの外の会議でも使うために、個人の辞書へも登録できる。
    /// 同じかは正準等価で比べる。個人の辞書へ書くときは既にある正準等価な語へ足すので、入力のバイト列では保存する表記が決まらない
    public func shadowingWord(for variant: String, word: String, target: ReplacementDictionaryTarget) -> String? {
        guard resolved(target) == .personal, let project, let projectWord = project.dictionary.word(for: variant),
              projectWord != word else { return nil }
        return projectWord
    }
}
