import Testing
@testable import KikigakiCore

@Suite struct ReplacementAlignmentTests {
    /// 聞き違いか正しい語の中の `picked` をドラッグして選んだときの、登録する組
    private func drag(_ misheard: String, _ correct: String, _ side: ReplacementAlignment.Side, _ picked: String) -> String? {
        let words = ReplacementAlignment(.init(misheard: misheard, correct: correct))
        let source = Array(side == .misheard ? misheard : correct), target = Array(picked)
        guard let start = (0...source.count - target.count).first(where: { Array(source[$0..<$0 + target.count]) == target }) else {
            Issue.record("\(picked) が無い"); return nil
        }
        return words.selection(dragging: side, over: start..<start + target.count).map { words.pair(for: $0).text }
    }

    @Test func どちらの行で選んでももう片方の同じ範囲になる() {
        let misheard = "私はミネルバというサイトを", correct = "私はミネルヴァというサイトを"
        #expect(drag(misheard, correct, .misheard, "ミネルバ") == "ミネルバ → ミネルヴァ")
        #expect(drag(misheard, correct, .correct, "ミネルヴァ") == "ミネルバ → ミネルヴァ")
        #expect(drag(misheard, correct, .misheard, "はミネルバという") == "はミネルバという → はミネルヴァという")
        // 共通する文字が無い語は、途中で切らずに全体になる
        #expect(drag("このキー書きをみんな", "このKIKIGAKIをみんな", .misheard, "書") == "キー書き → KIKIGAKI")
        #expect(drag("このキー書きをみんな", "このKIKIGAKIをみんな", .correct, "GAK") == "キー書き → KIKIGAKI")
    }

    @Test func 二つの聞き違いは片方だけも両方も選べる() {
        let misheard = "コードミラーでビムモード", correct = "CodeMirrorでVimモード"
        #expect(drag(misheard, correct, .misheard, "コードミラー") == "コードミラー → CodeMirror")
        #expect(drag(misheard, correct, .misheard, "ビム") == "ビム → Vim")
        #expect(drag(misheard, correct, .correct, "CodeMirrorでVim") == "コードミラーでビム → CodeMirrorでVim")
    }

    @Test func 共通する文字だけを選ぶと近い食い違いまで広げる() {
        #expect(drag("陣内さんの方には", "迅雷さんの方には", .misheard, "さん") == "陣内さん → 迅雷さん")
        #expect(drag("この携帯素解析", "この形態素解析", .misheard, "この") == "この携帯 → この形態")
        // 2つの間なら近い方
        #expect(drag("ビムでとてもキー書き", "Vimでとてもキキガキ", .misheard, "とても") == "とてもキー書き → とてもキキガキ")
        #expect(drag("ビムでとてもキー書き", "Vimでとてもキキガキ", .misheard, "で") == "ビムで → Vimで")
    }

    @Test func 片方だけにある文字は隣の文字を含めて選ぶ() {
        #expect(drag("このスクリンを", "このスクリーンを", .misheard, "スクリ") == "スクリ → スクリー")
        #expect(drag("このスクリンを", "このスクリーンを", .misheard, "ン") == "ン → ーン")
        #expect(drag("このスクリンを", "このスクリーンを", .correct, "ー") == "リ → リー")
        #expect(drag("ンを", "ーンを", .correct, "ー") == "ン → ーン")
    }

    @Test func 前後の空白は外し登録できない組にはしない() {
        #expect(drag("使うビム モード", "使うVim モード", .misheard, "ビム ") == "ビム → Vim")
        #expect(drag("ビムモード", "Vim モード", .misheard, "ビム") == "ビム → Vim")
        // 空白の有無だけの違いは、空白を挟む前後を選ばないと組にならない
        #expect(drag("Git Hub", "GitHub", .misheard, "Git") == nil)
        #expect(drag("Git Hub", "GitHub", .misheard, "Git Hub") == "Git Hub → GitHub")
        let words = ReplacementAlignment(.init(misheard: "時期", correct: "次期"))
        #expect(words.selection(dragging: .misheard, over: 1..<1) == nil)
        #expect(words.selection(dragging: .misheard, over: 0..<99) == words.whole)
    }

    @Test func どこを選んでも両方が空でなく異なる組になる() {
        let pairs = [("私はミネルバというサイトを", "私はミネルヴァというサイトを"), ("コードミラーでビムモード", "CodeMirrorでVimモード"),
                     ("スクリーーン", "スクリーン"), ("ああ", "あ"), ("あ", "ああ"), ("時時計の針", "時計の時針"),
                     ("か\u{3099}ぞう👍🏽と", "画像👍🏽を"), ("vimとvim", "VimとVim")]
        for (misheard, correct) in pairs {
            let words = ReplacementAlignment(.init(misheard: misheard, correct: correct))
            for (side, count) in [(ReplacementAlignment.Side.misheard, misheard.count), (.correct, correct.count)] {
                for lower in 0..<count {
                    for upper in lower + 1...count {
                        guard let selection = words.selection(dragging: side, over: lower..<upper) else {
                            Issue.record("\(misheard) \(lower)..<\(upper)"); continue
                        }
                        let pair = words.pair(for: selection)
                        #expect(!pair.misheard.isEmpty && !pair.correct.isEmpty && pair.misheard != pair.correct)
                        // 選んだ範囲は必ず含む
                        #expect(selection[side].lowerBound <= lower && selection[side].upperBound >= upper)
                        // 選んだ組だけを直しても、選んだ箇所は提案の正しい語と同じになる
                        #expect(misheard.contains(pair.misheard) && correct.contains(pair.correct))
                        // 選んだ組は、後から文字だけで照らしても同じ箇所の組と分かる
                        #expect(words.selection(for: pair) != nil)
                    }
                }
            }
        }
    }

    @Test func 空白を外した組も同じ箇所の組と分かる() {
        let words = ReplacementAlignment(.init(misheard: "時期はビム です", correct: "次期は Vimです"))
        #expect(words.selection(dragging: .misheard, over: 3..<6).map { words.pair(for: $0).text } == "ビム → Vim")
        #expect(words.selection(for: .init(misheard: "ビム", correct: "Vim")) != nil)
        #expect(words.selection(for: .init(misheard: "ビム", correct: "HashMap")) == nil)
        // 同じ語どうしには登録できる組が無い
        let same = ReplacementAlignment(.init(misheard: "AB", correct: "AB"))
        #expect(same.selection(dragging: .misheard, over: 0..<1) == nil && same.selection(for: .init(misheard: "A", correct: "B")) == nil)
    }

    @Test func 登録した部分と食い違いを残して前後の文字にだけ辞書を当てる() throws {
        func applied(_ misheard: String, _ correct: String, _ part: (String, String), _ entries: [String: String] = [:]) throws -> String {
            let words = ReplacementAlignment(.init(misheard: misheard, correct: correct))
            let pair = ReplacementPair(misheard: part.0, correct: part.1)
            // 登録した組は、必ず辞書にある
            let dictionary = try ReplacementDictionary(entries: entries.merging([part.0: part.1]) { $1 }.map { .init(word: $1, variants: [$0]) })
            return words.correct(keeping: try #require(words.selection(for: pair)), applying: dictionary)
        }
        let mirror = ["コードミラー": "CodeMirror"]
        #expect(try applied("ビムでコードミラーと👍🏽コードミラーを", "Vimでコードミラーと👍🏽コードミラーを", ("ビム", "Vim"), mirror)
            == "VimでCodeMirrorと👍🏽CodeMirrorを")
        // 文字を足すだけの提案で、登録した部分に辞書を重ねない
        #expect(try applied("このGitを", "このGitHubを", ("Git", "GitHub")) == "このGitHubを")
        #expect(try applied("このスクリンを", "このスクリーンを", ("スクリン", "スクリーン")) == "このスクリーンを")
        // 登録していない食い違いに接する文字は、語の途中かもしれないので残す
        #expect(try applied("GitでビムとGit", "GitHubでVimとGitHub", ("ビム", "Vim"), ["Git": "GitHub"]) == "GitHubでVimとGitHub")
        #expect(try applied("ハッシュアップでビム", "ハッシュマップでVim", ("ビム", "Vim"), ["ハッシュ": "Hash", "アップ": "Up"]) == "ハッシュマップでVim")
        // 登録した部分に接する語と、登録した部分をまたぐ長い語があっても、外側の語は置き換える
        #expect(try applied("ビムモードを使う", "Vimモードを使う", ("ビム", "Vim"), ["モード": "Mode", "ビムモード": "Vim Mode"]) == "VimModeを使う")
        #expect(try applied("時期リリース", "次期リリース", ("時期", "次期")) == "次期リリース")
    }

    @Test func AIが選んだ部分は二つの語の同じ箇所だけを受ける() throws {
        let words = ReplacementAlignment(.init(misheard: "私はミネルバというサイトを", correct: "私はミネルヴァというサイトを"))
        let selection = try #require(words.selection(for: .init(misheard: "ミネルバ", correct: "ミネルヴァ")))
        #expect(selection.misheard == 2..<6 && selection.correct == 2..<7)
        #expect(words.selection(for: .init(misheard: "ミネルバ", correct: "ミネル")) == nil)
        #expect(words.selection(for: .init(misheard: "ミネルバ", correct: "サイト")) == nil)
        #expect(words.selection(for: .init(misheard: "サイト", correct: "サイト")) == nil)
        #expect(words.selection(for: .init(misheard: "ノクターン", correct: "ミネルヴァ")) == nil)
        #expect(words.selection(for: .init(misheard: "", correct: "ミネルヴァ")) == nil)
        // 同じ文字が何度も出ても、食い違っている箇所を選ぶ
        let twice = ReplacementAlignment(.init(misheard: "ミネルヴァとミネルバ", correct: "ミネルヴァとミネルヴァ"))
        let second = try #require(twice.selection(for: .init(misheard: "ミネルバ", correct: "ミネルヴァ")))
        #expect(second.misheard == 6..<10 && second.correct == 6..<11)
        // 聞き違いが2つある提案は、片方だけでも受ける
        let two = ReplacementAlignment(.init(misheard: "コードミラーでビムモード", correct: "CodeMirrorでVimモード"))
        #expect(two.selection(for: .init(misheard: "ビムモード", correct: "Vimモード"))?.misheard == 7..<12)
    }
}
