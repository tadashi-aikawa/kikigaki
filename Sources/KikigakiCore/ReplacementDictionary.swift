import Foundation
import TOMLKit

/// 聞き違いと表記ゆれを正しい語へ置き換える辞書。仕様は docs/replacement-dictionary.md
///
/// - 照合は文字列の一致だけで、正規表現は持たない。普通の語まで変える誤置換は、置換元を長めに書く運用で避ける
/// - 置換は1回だけ。置換した結果をさらに置換しない。同じ位置で複数の置換元が一致したら長い方を取る
public struct ReplacementDictionary: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        /// 置換先の正しい語
        public let word: String
        /// 置換元の聞き違い。辞書の中で重複しない
        public let variants: [String]
        public init(word: String, variants: [String]) { self.word = word; self.variants = variants }
    }

    public enum ValidationError: Error, Equatable, CustomStringConvertible {
        case emptyWord
        case emptyVariant(word: String)
        case invalidCharacter(String)
        case variantEqualsWord(String)
        case duplicateVariant(variant: String, words: [String])

        public var description: String {
            switch self {
            case .emptyWord: return "正しい語が空です"
            case let .emptyVariant(word): return "「\(word)」の聞き違いに空の文字列があります"
            case let .invalidCharacter(text): return "改行や制御文字は登録できません: \(text.debugDescription)"
            case let .variantEqualsWord(word): return "「\(word)」の聞き違いに同じ語があります"
            case let .duplicateVariant(variant, words):
                return "聞き違い「\(variant)」が複数の語にあります: \(words.joined(separator: "、"))"
            }
        }
    }

    /// 正しい語の昇順。表示の候補と照合の結果が辞書ファイルの行の順に左右されないようにする
    public let entries: [Entry]
    /// 置換元を長い順に並べたもの。同じ長さは文字列の順にして、照合の結果を決定的にする
    private let candidates: [(variant: String, word: String)]
    private let candidatesByFirst: [Character: [(variant: String, word: String)]]

    public static let empty = ReplacementDictionary(validated: [])

    public init(entries: [Entry]) throws {
        var owners: [String: [String]] = [:]
        for entry in entries {
            guard !entry.word.isEmpty else { throw ValidationError.emptyWord }
            try Self.validateText(entry.word)
            for variant in entry.variants {
                guard !variant.isEmpty else { throw ValidationError.emptyVariant(word: entry.word) }
                try Self.validateText(variant)
                guard variant != entry.word else { throw ValidationError.variantEqualsWord(entry.word) }
                owners[variant, default: []].append(entry.word)
            }
        }
        if let (variant, words) = owners.filter({ $0.value.count > 1 }).min(by: { $0.key < $1.key }) {
            throw ValidationError.duplicateVariant(variant: variant, words: words)
        }
        self.init(validated: entries)
    }

    private init(validated entries: [Entry]) {
        self.entries = entries.sorted { $0.word < $1.word }
        candidates = entries.flatMap { entry in entry.variants.map { ($0, entry.word) } }
            .sorted { $0.variant.count != $1.variant.count ? $0.variant.count > $1.variant.count : $0.variant < $1.variant }
        // 先頭の書記素で絞る。長い会議を更新のたびに全候補と照合しない。Characterの等価は正準等価なので、絞っても一致を落とさない
        candidatesByFirst = Dictionary(grouping: candidates) { $0.variant.first! }
    }

    /// UTF-8のバイト列で比べる。正しい語の表記を合成済みから結合文字へ変えただけの再読込も、変更として当て直す
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.entries.count == rhs.entries.count && zip(lhs.entries, rhs.entries).allSatisfy { l, r in
            l.word.utf8.elementsEqual(r.word.utf8) && l.variants.count == r.variants.count
                && zip(l.variants, r.variants).allSatisfy { $0.utf8.elementsEqual($1.utf8) }
        }
    }

    public var isEmpty: Bool { candidates.isEmpty }

    /// 既に登録された聞き違いなら、その置換先の正しい語
    public func word(for variant: String) -> String? {
        candidates.first { $0.variant == variant }?.word
    }

    private static func validateText(_ text: String) throws {
        guard !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) })
        else { throw ValidationError.invalidCharacter(text) }
    }

    /// 文字列を左から読み、各位置で一致する最も長い置換元を置き換える。置換した範囲は置換後の文字列のUTF-16で返す
    public func apply(_ text: String) -> (text: String, replacements: [Utterance.Replacement]) {
        guard !candidates.isEmpty, !text.isEmpty else { return (text, []) }
        var output = ""
        var replacements: [Utterance.Replacement] = []
        var index = text.startIndex
        var outputLength = 0
        while index < text.endIndex {
            let rest = text[index...]
            if let match = candidatesByFirst[text[index]]?.first(where: { rest.hasPrefix($0.variant) }) {
                let length = match.word.utf16.count
                let end = text.index(index, offsetBy: match.variant.count)
                // 元の文字は辞書の表記でなく、認識した文字をそのまま持つ。正準等価で一致しても元のUTF-16へ戻せるように
                replacements.append(.init(location: outputLength, length: length, original: String(text[index..<end])))
                output += match.word
                outputLength += length
                index = end
            } else {
                let character = text[index]
                output.append(character)
                outputLength += character.utf16.count
                index = text.index(after: index)
            }
        }
        return (output, replacements)
    }

    /// 声の行だけを置き換える。既に置き換えた行は元の文字へ戻してから当て直すので、辞書を変えても重ねがけにならない
    public func apply(to utterance: Utterance) -> Utterance {
        guard utterance.kind == .voice else { return utterance }
        var value = utterance
        let (text, replacements) = apply(utterance.originalText)
        value.text = text
        value.replacements = replacements
        return value
    }

    public func apply(to utterances: [Utterance]) -> [Utterance] {
        guard !isEmpty || utterances.contains(where: { !$0.replacements.isEmpty }) else { return utterances }
        return utterances.map(apply(to:))
    }
}

/// 録音中の当て直しで、置換前の本文が前回と同じ行は前回の結果を使い回す。
///
/// 書き起こしは更新のたびに会議の最初の行から組み直す。全行を辞書と照合すると、会議が長いほど1回の更新が重くなる。
/// 1回の更新で変わるのは末尾の数行なので、変わった行だけを照合する。辞書が変わったら覚えた結果を捨てる。
/// 覚えるのは直前の更新に出た本文だけ。消えた行の結果は次の更新で捨てる
public final class ReplacementCache {
    /// 本文をUTF-8のバイト列で見分ける。Stringの等価は正準等価なので、表記の違う本文を取り違える
    private struct Key: Hashable {
        let text: String
        static func == (lhs: Key, rhs: Key) -> Bool { lhs.text.utf8.elementsEqual(rhs.text.utf8) }
        func hash(into hasher: inout Hasher) {
            var text = text
            text.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
        }
    }
    public typealias Result = (text: String, replacements: [Utterance.Replacement])
    private var dictionary = ReplacementDictionary.empty
    private var results: [Key: Result] = [:]
    /// 直前の呼び出しで辞書と照合した本文の数。検証用
    public private(set) var lastMatchedCount = 0

    public init() {}

    /// 声の行と暫定末尾へ辞書を当てる。結果は `ReplacementDictionary.apply` と同じ
    public func apply(to utterances: [Utterance], tentative: String?, dictionary: ReplacementDictionary) -> (utterances: [Utterance], tentative: Result?) {
        if self.dictionary != dictionary {
            self.dictionary = dictionary
            results = [:]
        }
        var next: [Key: Result] = [:]
        var matched = 0
        func replaced(_ text: String) -> Result {
            let key = Key(text: text)
            if let result = next[key] ?? results[key] { next[key] = result; return result }
            matched += 1
            let result = dictionary.apply(text)
            next[key] = result
            return result
        }
        let rows = dictionary.isEmpty && !utterances.contains(where: { !$0.replacements.isEmpty }) ? utterances : utterances.map { row in
            guard row.kind == .voice else { return row }
            var value = row
            (value.text, value.replacements) = replaced(row.originalText)
            return value
        }
        let tail = tentative.map(replaced)
        results = next
        lastMatchedCount = matched
        return (rows, tail)
    }
}

/// 辞書ファイル `dictionary.toml` の読み書き。設定ファイルと同じ場所に置き、アプリの「辞書に登録」が書き足す。
/// 設定ファイルへは書き戻さない決まりがあるため、アプリが書く辞書は別のファイルに分ける。
public enum ReplacementDictionaryFile {
    public static let fileName = "dictionary.toml"
    static let tableName = "replacements"

    public enum FileError: Error, Equatable, CustomStringConvertible {
        case unreadable(path: String)
        case brokenSymlink(path: String)
        case invalid(description: String)
        case alreadyRegistered(variant: String, word: String)
        case cannotEdit(word: String)
        case changedWhileWriting(path: String)

        public var description: String {
            switch self {
            case let .unreadable(path): return "辞書ファイルを読めません: \(path)"
            case let .brokenSymlink(path): return "辞書ファイルのシンボリックリンクのリンク先がありません: \(path)"
            case let .invalid(description): return description
            case let .alreadyRegistered(variant, word): return "「\(variant)」は「\(word)」の聞き違いとして登録済みです"
            case let .cannotEdit(word):
                return "辞書ファイルの「\(word)」の行に書き足せませんでした。辞書ファイルを開いて手で足してください"
            case let .changedWhileWriting(path):
                return "書き足している間に辞書ファイルが変わり続けました。もう一度登録してください: \(path)"
            }
        }
    }

    /// 設定ファイルの隣。`--config` で別の設定を指したときも、その隣の辞書を使う
    public static func url(nextTo configURL: URL) -> URL {
        configURL.deletingLastPathComponent().appendingPathComponent(fileName)
    }

    /// 辞書ファイルが無ければ空の辞書を返す。リンク切れは無いとみなさず失敗にする。前の辞書のまま続けるため
    public static func load(from url: URL) throws -> ReplacementDictionary {
        if ConfigLoader.isBrokenSymlink(url) { throw FileError.brokenSymlink(path: url.path) }
        guard let bytes = try read(url) else { return .empty }
        return try parse(toml: try decode(bytes, path: url.path))
    }

    public static func parse(toml: String) throws -> ReplacementDictionary {
        let file: [String: [String: [String]]]
        do {
            file = try TOMLDecoder().decode([String: [String: [String]]].self, from: toml)
        } catch {
            throw FileError.invalid(description:
                "辞書ファイルは [\(tableName)] の表に「\"正しい語\" = [\"聞き違い\", …]」の形で書きます: \(error)")
        }
        if let unknown = file.keys.sorted().first(where: { $0 != tableName }) {
            throw FileError.invalid(description: "辞書ファイルに知らない表があります: [\(unknown)]")
        }
        let entries = (file[tableName] ?? [:]).map { ReplacementDictionary.Entry(word: $0.key, variants: $0.value) }
        do { return try ReplacementDictionary(entries: entries) }
        catch let error as ReplacementDictionary.ValidationError { throw FileError.invalid(description: error.description) }
    }

    /// ファイルが無いときに「辞書に登録」が作る中身
    public static let template = """
        # KIKIGAKIの置換辞書。書き起こしの聞き違いを、左の正しい語へ置き換えます。
        # 書き起こしウィンドウで文字を選び、右クリックの「辞書に登録…」からも足せます。
        # 手で直したら、メニューバーの「設定を再読込」で読み直します。
        # 普通の語まで置き換わらないよう、聞き違いは前後の文字ごと長めに書きます。
        #
        # 例: "KIKIGAKI" = ["聞き書き", "キキガキ"]

        [\(tableName)]

        """

    /// 聞き違いを1つ書き足した辞書ファイルの中身を返す。
    ///
    /// 利用者が書いたコメントと並びを残すため、ファイル全体を書き直さず、該当する行だけを変える。
    /// - 正しい語が未登録なら、末尾に1行足す
    /// - 登録済みなら、その語の1行の配列の閉じ括弧の前に足す。1行で書かれていなければ書き足さずに断る
    /// 書き足した結果を読み直し、狙いどおりの辞書にならなければ書かずに断る
    public static func adding(variant: String, to input: String, in source: String?) throws -> String {
        let current = try source.map(parse(toml:)) ?? .empty
        if let owner = current.word(for: variant) { throw FileError.alreadyRegistered(variant: variant, word: owner) }
        // 正準等価な表記で打った語は、辞書に書いてある表記のキーへ足す
        let word = current.entries.first { $0.word == input }?.word ?? input
        var expectedEntries = current.entries
        if let index = expectedEntries.firstIndex(where: { $0.word == word }) {
            expectedEntries[index] = .init(word: word, variants: expectedEntries[index].variants + [variant])
        } else {
            expectedEntries.append(.init(word: word, variants: [variant]))
        }
        let expected: ReplacementDictionary
        do { expected = try ReplacementDictionary(entries: expectedEntries) }
        catch let error as ReplacementDictionary.ValidationError { throw FileError.invalid(description: error.description) }

        let base = source ?? template
        let candidates: [String]
        if current.entries.contains(where: { $0.word == word }) {
            candidates = insertingIntoExistingLine(variant: variant, word: word, in: base)
        } else {
            let separator = base.isEmpty || base.hasSuffix("\n") ? "" : "\n"
            let line = "\(quoted(word)) = [\(quoted(variant))]\n"
            // 表の見出しが無いファイル(空やコメントだけ)には見出しごと足す。読み直しでどちらかに決まる
            candidates = [base + separator + line, base + separator + "\n[\(tableName)]\n" + line]
        }
        for candidate in candidates where (try? parse(toml: candidate)) == expected { return candidate }
        throw FileError.cannotEdit(word: word)
    }

    /// 聞き違いを辞書ファイルへ書き足し、書き足した後の辞書を返す。
    /// シンボリックリンクはリンク先へ書く。dotfilesで管理するリンクを実体で潰さない
    public static func register(variant: String, to word: String, at url: URL) throws -> ReplacementDictionary {
        // 読んでから書くまでにエディタが保存したら、その中身を読み直して足し直す。利用者の変更を古い中身で消さない
        // リンクの付け替えにも追従するため、試すたびにリンクを解決し直す
        for _ in 0..<3 {
            if ConfigLoader.isBrokenSymlink(url) { throw FileError.brokenSymlink(path: url.path) }
            let target = url.resolvingSymlinksInPath()
            let bytes = try read(target)
            let text = try adding(variant: variant, to: word, in: try bytes.map { try decode($0, path: target.path) })
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            // 書く直前に、リンク先が読んだときのままかを確かめる。付け替わっていたら新しいリンク先で足し直す
            guard url.resolvingSymlinksInPath() == target else { continue }
            if bytes == nil {
                // 初回は上書きを禁じて作る。間に別のプロセスが作っていたら読み直す
                do { try PrivateFileIO.write(Data(text.utf8), to: target, replacing: false) }
                catch CocoaError.fileWriteFileExists { continue }
            } else {
                // 中身もバイト列で比べる。文字列で比べると、正準等価な表記へ直した編集を見逃す
                guard try read(target) == bytes else { continue }
                try PrivateFileIO.write(Data(text.utf8), to: target)
            }
            return try parse(toml: text)
        }
        throw FileError.changedWhileWriting(path: url.path)
    }

    /// 無いときだけnil。権限が無いなどで読めないときは、空の辞書へ切り替えず失敗にする
    private static func read(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return nil }
        catch { throw FileError.unreadable(path: url.path) }
    }

    private static func decode(_ bytes: Data, path: String) throws -> String {
        guard let text = String(data: bytes, encoding: .utf8) else { throw FileError.unreadable(path: path) }
        return text
    }

    /// 「辞書ファイルを開く」の前に、無ければ雛形を置く。既にあるファイルとリンクは置き換えない
    public static func ensureFileExists(at url: URL) throws {
        if ConfigLoader.isBrokenSymlink(url) { throw FileError.brokenSymlink(path: url.path) }
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        do { try PrivateFileIO.write(Data(template.utf8), to: url, replacing: false) }
        catch CocoaError.fileWriteFileExists {}
    }

    /// 正しい語の行の候補ごとに、閉じ括弧の前へ聞き違いを足した中身を返す。読み直しで正しいものを選ぶ
    private static func insertingIntoExistingLine(variant: String, word: String, in source: String) -> [String] {
        var lines = source.components(separatedBy: "\n")
        var results: [String] = []
        let keys = [quoted(word), "'\(word)'", word]
        for (index, line) in lines.enumerated() {
            let trimmed = line.drop { $0 == " " || $0 == "\t" }
            guard let key = keys.first(where: { trimmed.hasPrefix($0) }) else { continue }
            let value = trimmed.dropFirst(key.count).drop { $0 == " " || $0 == "\t" }
            // 配列の開きは `=` の後ろから探す。`"[A]"` のようにキーが括弧を含んでも取り違えない
            guard value.hasPrefix("="), let open = line[value.startIndex...].firstIndex(of: "[") else { continue }
            // 閉じ括弧は後ろから試す。コメントや文字列の中の括弧は読み直しで落ちる
            var search = line.endIndex
            while let close = line[..<search].lastIndex(of: "]"), close > open {
                let head = line[..<close]
                let trimmedInside = head[head.index(after: open)...].reversed().drop { $0 == " " || $0 == "\t" }
                // 末尾カンマのある配列 `["a",]` は、足した後も末尾カンマで閉じる
                let addition = trimmedInside.isEmpty ? quoted(variant)
                    : trimmedInside.first == "," ? " " + quoted(variant) + "," : ", " + quoted(variant)
                let original = lines[index]
                lines[index] = String(head) + addition + String(line[close...])
                results.append(lines.joined(separator: "\n"))
                lines[index] = original
                search = close
            }
        }
        return results
    }

    /// TOMLの基本文字列。辞書の検証で改行と制御文字は弾いてあるので、引用符と逆斜線だけを逃がす
    static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
