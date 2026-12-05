import Foundation
import Testing
@testable import KikigakiCore

@Suite struct ReplacementDictionaryTests {
    private func dictionary(_ entries: [String: [String]]) throws -> ReplacementDictionary {
        try ReplacementDictionary(entries: entries.map { .init(word: $0.key, variants: $0.value) })
    }

    @Test func 依頼の文字起こしの聞き違いを正しい語へ置き換え範囲を置換後の文字で返す() throws {
        let value = try dictionary(["辞書": ["実書"], "ハッシュマップ": ["ハッシュアップ"], "次期リリース": ["時期リリース"]])
        let result = value.apply("実書機能とハッシュアップと時期リリース。この時期は")
        #expect(result.text == "辞書機能とハッシュマップと次期リリース。この時期は")
        #expect(result.replacements == [
            .init(location: 0, length: 2, original: "実書"),
            .init(location: 5, length: 7, original: "ハッシュアップ"),
            .init(location: 13, length: 6, original: "時期リリース"),
        ])
    }

    @Test func 同じ位置では長い置換元を取り置換した結果をさらに置換しない() throws {
        let value = try dictionary(["KIKIGAKI": ["聞き書き", "聞き書きアプリ"], "アプリ": ["KIKIGAKI"]])
        #expect(value.apply("聞き書きアプリと聞き書き").text == "KIKIGAKIとKIKIGAKI")
        #expect(value.apply("KIKIGAKI").text == "アプリ")
    }

    @Test func 声の行だけを置き換え当て直しても重ねがけにならない() throws {
        let first = try dictionary(["KIKIGAKI": ["聞き書き"]])
        let voice = Utterance(speaker: 0, start: 0, end: 1, text: "聞き書きの話")
        let typed = try Utterance(typedText: "聞き書き", at: 0, postedAt: Date(timeIntervalSince1970: 0))
        let replaced = first.apply(to: [voice, typed])
        #expect(replaced.map(\.text) == ["KIKIGAKIの話", "聞き書き"])
        #expect(replaced[0].originalText == "聞き書きの話")
        #expect(replaced[1].replacements.isEmpty)

        // 辞書を変えたら元の文字から当て直す。消した登録は元へ戻る
        let second = try dictionary(["キキガキ": ["聞き書きの"]])
        #expect(second.apply(to: replaced[0]).text == "キキガキ話")
        #expect(ReplacementDictionary.empty.apply(to: replaced).map(\.text) == ["聞き書きの話", "聞き書き"])
    }

    @Test func 絵文字や結合文字を含んでもUTF16の範囲で元へ戻せる() throws {
        let value = try dictionary(["ガ": ["か\u{3099}"], "犬": ["いぬ"]])
        let utterance = value.apply(to: Utterance(speaker: nil, start: 0, end: 1, text: "😀いぬとか\u{3099}"))
        #expect(utterance.text == "😀犬とガ")
        #expect(utterance.replacements.first?.location == 2)
        #expect(utterance.originalText == "😀いぬとか\u{3099}")
    }

    @Test func 正準等価で一致しても認識した文字のUTF16へ戻す() throws {
        // 辞書は合成済みの「が」、認識結果は「か」と濁点の2文字。Stringの==は等しいので、UTF-16で比べる
        let value = try dictionary(["ガ": ["が"]])
        let utterance = value.apply(to: Utterance(speaker: nil, start: 0, end: 1, text: "か\u{3099}です"))
        #expect(utterance.text == "ガです")
        #expect(Array(utterance.originalText.utf16) == Array("か\u{3099}です".utf16))
        #expect(Array(ReplacementDictionary.empty.apply(to: utterance).text.utf16) == Array("か\u{3099}です".utf16))
    }

    @Test func 使い回しは変わった行だけを照合し結果は毎回当てたときと同じ() throws {
        let value = try dictionary(["KIKIGAKI": ["聞き書き"], "ハッシュマップ": ["ハッシュアップ"]])
        let cache = ReplacementCache()
        var rows = [Utterance(speaker: 0, start: 0, end: 1, text: "聞き書きの話"),
                    try Utterance(typedText: "聞き書きは手入力", at: 1, postedAt: Date(timeIntervalSince1970: 0)),
                    Utterance(speaker: 1, start: 2, end: 3, text: "ハッシュ")]
        var result = cache.apply(to: rows, tentative: "ハッシュアップで", dictionary: value)
        #expect(result.utterances == value.apply(to: rows))
        #expect(result.tentative?.text == "ハッシュマップで")
        #expect(cache.lastMatchedCount == 3)

        // 末尾の行が伸びただけなら、照合し直すのはその行と暫定末尾だけ
        rows[2].text = "ハッシュアップです"
        result = cache.apply(to: rows, tentative: "次期", dictionary: value)
        #expect(result.utterances == value.apply(to: rows))
        #expect(cache.lastMatchedCount == 2)

        // 辞書が変わったら覚えた結果を捨てる。表記だけを変えた辞書も別とみなす
        let other = try dictionary(["キキガキ": ["聞き書き"]])
        result = cache.apply(to: rows, tentative: nil, dictionary: other)
        #expect(result.utterances == other.apply(to: rows))
        #expect(cache.lastMatchedCount == 2)

        // 正準等価でも表記の違う本文は取り違えない
        let composed = cache.apply(to: [Utterance(speaker: 0, start: 0, end: 1, text: "が")], tentative: nil, dictionary: value)
        let decomposed = cache.apply(to: [Utterance(speaker: 0, start: 0, end: 1, text: "か\u{3099}")], tentative: nil, dictionary: value)
        #expect(Array(composed.utterances[0].text.utf16) == Array("が".utf16))
        #expect(Array(decomposed.utterances[0].text.utf16) == Array("か\u{3099}".utf16))
    }

    @Test func 置き換えた箇所はarchiveに残りMarkdownには出ない() throws {
        let value = try dictionary(["KIKIGAKI": ["聞き書き"]])
        let utterance = value.apply(to: Utterance(speaker: 0, start: 0, end: 1, text: "聞き書きです"))
        let decoded = try JSONDecoder().decode(Utterance.self, from: JSONEncoder().encode(utterance))
        #expect(decoded == utterance)
        let plain = try JSONEncoder().encode(Utterance(speaker: 0, start: 0, end: 1, text: "そのまま"))
        #expect(!String(decoding: plain, as: UTF8.self).contains("replacements"))
        let markdown = MeetingMarkdown.render(.init(startedAt: Date(timeIntervalSince1970: 0), duration: 1,
                                                   utterances: [utterance], names: SpeakerNames(), pauses: []))
        #expect(markdown.contains("KIKIGAKIです"))
        #expect(!markdown.contains("聞き書き"))
    }

    @Test func 範囲が本文を外れた置換は読み込みで弾く() throws {
        let json = #"{"kind":"voice","start":0,"end":1,"text":"短い","replacements":[{"location":1,"length":5,"original":"x"}]}"#
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(Utterance.self, from: Data(json.utf8)) }
        // 加算が溢れる値でも落ちずに弾く
        let overflow = #"{"kind":"voice","start":0,"end":1,"text":"短い","replacements":[{"location":9223372036854775807,"length":1,"original":"x"}]}"#
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(Utterance.self, from: Data(overflow.utf8)) }
        // サロゲートペアの途中を指す範囲も弾く
        let surrogate = #"{"kind":"voice","start":0,"end":1,"text":"😀","replacements":[{"location":1,"length":1,"original":"x"}]}"#
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(Utterance.self, from: Data(surrogate.utf8)) }
    }

    @Test func 同じ聞き違いを2つの語に登録すると弾く() {
        #expect(throws: ReplacementDictionary.ValidationError.duplicateVariant(variant: "きき", words: ["A", "B"])) {
            try ReplacementDictionary(entries: [.init(word: "A", variants: ["きき"]), .init(word: "B", variants: ["きき"])])
        }
        #expect(throws: ReplacementDictionary.ValidationError.variantEqualsWord("A")) {
            try ReplacementDictionary(entries: [.init(word: "A", variants: ["A"])])
        }
        #expect(throws: ReplacementDictionary.ValidationError.self) {
            try ReplacementDictionary(entries: [.init(word: "A", variants: ["改\n行"])])
        }
    }
}

@Suite struct ReplacementDictionaryFileTests {
    @Test func 表の中の正しい語と聞き違いの一覧を読む() throws {
        let value = try ReplacementDictionaryFile.parse(toml: """
            [replacements]
            KIKIGAKI = ["聞き書き", "キキガキ"]
            "ハッシュマップ" = []
            """)
        #expect(value.entries == [.init(word: "KIKIGAKI", variants: ["聞き書き", "キキガキ"]), .init(word: "ハッシュマップ", variants: [])])
        #expect(try ReplacementDictionaryFile.parse(toml: "").isEmpty)
    }

    @Test func 表の外の値と知らない表は弾く() {
        #expect(throws: ReplacementDictionaryFile.FileError.self) { try ReplacementDictionaryFile.parse(toml: #""KIKIGAKI" = ["聞き書き"]"#) }
        #expect(throws: ReplacementDictionaryFile.FileError.self) { try ReplacementDictionaryFile.parse(toml: "[replacement]\nA = [\"a\"]") }
        #expect(throws: ReplacementDictionaryFile.FileError.self) { try ReplacementDictionaryFile.parse(toml: "[replacements]\nA = \"a\"") }
    }

    @Test func ファイルが無ければ雛形に1行足す() throws {
        let text = try ReplacementDictionaryFile.adding(variant: "聞き書き", to: "KIKIGAKI", in: nil)
        #expect(text.hasPrefix(ReplacementDictionaryFile.template))
        #expect(text.hasSuffix("\"KIKIGAKI\" = [\"聞き書き\"]\n"))
        #expect(try ReplacementDictionaryFile.parse(toml: text).word(for: "聞き書き") == "KIKIGAKI")
    }

    @Test func 登録済みの語の行へコメントを残して書き足す() throws {
        let source = """
            # 自分のメモ
            [replacements]
            "KIKIGAKI" = ["聞き書き"]  # 製品名 [重要]
            "Claude" = []
            """
        let text = try ReplacementDictionaryFile.adding(variant: "キキガキ", to: "KIKIGAKI", in: source)
        #expect(text == """
            # 自分のメモ
            [replacements]
            "KIKIGAKI" = ["聞き書き", "キキガキ"]  # 製品名 [重要]
            "Claude" = []
            """)
        let empty = try ReplacementDictionaryFile.adding(variant: "クロード", to: "Claude", in: source)
        #expect(empty.contains(#""Claude" = ["クロード"]"#))
        let added = try ReplacementDictionaryFile.adding(variant: "ハッシュアップ", to: "ハッシュマップ", in: source)
        #expect(added.hasSuffix("\"Claude\" = []\n\"ハッシュマップ\" = [\"ハッシュアップ\"]\n"))
    }

    @Test func 引用符と逆斜線を含む語も読み直せる形で書く() throws {
        let text = try ReplacementDictionaryFile.adding(variant: #"a\"b"#, to: #"C:\x"#, in: "[replacements]\n")
        #expect(try ReplacementDictionaryFile.parse(toml: text).word(for: #"a\"b"#) == #"C:\x"#)
    }

    @Test func 見出しの無いファイルには見出しごと足す() throws {
        let text = try ReplacementDictionaryFile.adding(variant: "聞き書き", to: "KIKIGAKI", in: "# メモだけ\n")
        #expect(try ReplacementDictionaryFile.parse(toml: text).word(for: "聞き書き") == "KIKIGAKI")
        #expect(text.hasPrefix("# メモだけ\n"))
    }

    @Test func 登録済みの聞き違いと複数行の配列には書き足さない() {
        #expect(throws: ReplacementDictionaryFile.FileError.alreadyRegistered(variant: "聞き書き", word: "KIKIGAKI")) {
            try ReplacementDictionaryFile.adding(variant: "聞き書き", to: "別の語", in: "[replacements]\nKIKIGAKI = [\"聞き書き\"]\n")
        }
        let multiline = "[replacements]\nKIKIGAKI = [\n  \"聞き書き\",\n]\n"
        #expect(throws: ReplacementDictionaryFile.FileError.cannotEdit(word: "KIKIGAKI")) {
            try ReplacementDictionaryFile.adding(variant: "キキガキ", to: "KIKIGAKI", in: multiline)
        }
    }

    @Test func 末尾カンマのある1行の配列にも書き足す() throws {
        let text = try ReplacementDictionaryFile.adding(variant: "キキガキ", to: "KIKIGAKI",
                                                       in: "[replacements]\nKIKIGAKI = [\"聞き書き\",] # 製品名\n")
        #expect(text == "[replacements]\nKIKIGAKI = [\"聞き書き\", \"キキガキ\",] # 製品名\n")
        // キーが括弧を含んでも、`=` の後ろの配列へ足す
        let bracket = try ReplacementDictionaryFile.adding(variant: "a", to: "[A]", in: "[replacements]\n\"[A]\" = []\n")
        #expect(bracket == "[replacements]\n\"[A]\" = [\"a\"]\n")
    }

    @Test func 正準等価な表記で打った語は辞書の表記のキーへ足す() throws {
        let text = try ReplacementDictionaryFile.adding(variant: "か", to: "か\u{3099}", in: "[replacements]\n\"が\" = [\"きゃ\"]\n")
        #expect(Array(text.utf16) == Array("[replacements]\n\"が\" = [\"きゃ\", \"か\"]\n".utf16))
    }

    @Test func 正しい語の表記を結合文字へ変えただけでも別の辞書とみなす() throws {
        let composed = try ReplacementDictionary(entries: [.init(word: "が", variants: ["か"])])
        let decomposed = try ReplacementDictionary(entries: [.init(word: "か\u{3099}", variants: ["か"])])
        #expect(composed != decomposed)
    }

    @Test func 登録はリンク先へ書きリンク切れは読み込みも登録も失敗にする() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("dotfiles.toml")
        let link = directory.appendingPathComponent(ReplacementDictionaryFile.fileName)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        #expect(throws: ReplacementDictionaryFile.FileError.brokenSymlink(path: link.path)) {
            try ReplacementDictionaryFile.load(from: link)
        }
        #expect(throws: ReplacementDictionaryFile.FileError.brokenSymlink(path: link.path)) {
            try ReplacementDictionaryFile.register(variant: "聞き書き", to: "KIKIGAKI", at: link)
        }

        try Data("[replacements]\n".utf8).write(to: target)
        let registered = try ReplacementDictionaryFile.register(variant: "聞き書き", to: "KIKIGAKI", at: link)
        #expect(registered.word(for: "聞き書き") == "KIKIGAKI")
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target.path)
        #expect(try String(contentsOf: target, encoding: .utf8) == "[replacements]\n\"KIKIGAKI\" = [\"聞き書き\"]\n")
        #expect(try ReplacementDictionaryFile.load(from: link) == registered)
    }

    @Test func 設定ファイルの隣に置く() {
        #expect(ReplacementDictionaryFile.url(nextTo: URL(fileURLWithPath: "/tmp/x/config.toml")).path == "/tmp/x/dictionary.toml")
    }
}
