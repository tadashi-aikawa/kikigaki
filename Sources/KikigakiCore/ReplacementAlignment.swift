import Foundation

/// 聞き違いと正しい語の組
public struct ReplacementPair: Codable, Equatable, Sendable {
    public let misheard: String
    public let correct: String
    public init(misheard: String, correct: String) { self.misheard = misheard; self.correct = correct }

    /// 2行の表示とツールチップに出す「聞き違い → 正しい語」
    public var text: String { "\(misheard) → \(correct)" }
}

/// 提案の聞き違いと正しい語の、文字どうしの対応。辞書へ登録する部分を選ぶために使う。
/// 仕様は docs/replacement-dictionary.md の「登録する部分」
///
/// 提案は前後の文字ごと届くので、どこが語かは文字からは決められない。両方に共通する文字の並びを境目にして、
/// 片方で選んだ範囲を、もう片方の同じ範囲へ写す。位置は全て書記素の番号
public struct ReplacementAlignment: Equatable, Sendable {
    public enum Side: Sendable { case misheard, correct }

    /// 登録する部分。2つの語のそれぞれの範囲
    public struct Selection: Equatable, Sendable {
        public let misheard: Range<Int>
        public let correct: Range<Int>
        public subscript(side: Side) -> Range<Int> { side == .misheard ? misheard : correct }
    }

    /// 共通する並びか、食い違う並び。食い違いは片方が空のことがある。食い違いどうしは隣り合わない
    private struct Block: Equatable {
        var misheard: Range<Int>
        var correct: Range<Int>
        let common: Bool
        subscript(side: Side) -> Range<Int> { side == .misheard ? misheard : correct }
    }

    private let misheard: [Character]
    private let correct: [Character]
    private let blocks: [Block]
    public let whole: Selection

    /// 提案の検証を通った、空でなく互いに異なる2つの語を渡す
    public init(_ pair: ReplacementPair) {
        misheard = Array(pair.misheard); correct = Array(pair.correct)
        blocks = Self.blocks(misheard, correct)
        whole = Selection(misheard: 0..<misheard.count, correct: 0..<correct.count)
    }

    public func pair(for selection: Selection) -> ReplacementPair {
        ReplacementPair(misheard: String(misheard[selection.misheard]), correct: String(correct[selection.correct]))
    }

    /// 片方の範囲をドラッグしたときの、登録する部分。
    /// - 食い違う並びの途中では切らず、その並びの全体へ広げる。もう片方のどこまでに当たるかを決められないため
    /// - 共通する文字だけを選んだら、最も近い食い違いまで広げる。同じ語どうしは辞書に登録できないため
    /// - 前後の空白は外す。辞書の語の前後に空白を残さないため
    /// 登録できる組にならなければnil
    public func selection(dragging side: Side, over range: Range<Int>) -> Selection? {
        let count = side == .misheard ? misheard.count : correct.count
        let range = range.clamped(to: 0..<count)
        // 食い違いが無ければ、登録できる組は無い
        guard !range.isEmpty, blocks.contains(where: { !$0.common }),
              var first = blocks.firstIndex(where: { $0[side].contains(range.lowerBound) }),
              var last = blocks.firstIndex(where: { $0[side].contains(range.upperBound - 1) }) else { return nil }
        // 共通する並びの途中から始まる・終わるときに、外す文字数
        var head = blocks[first].common ? range.lowerBound - blocks[first][side].lowerBound : 0
        var tail = blocks[last].common ? blocks[last][side].upperBound - range.upperBound : 0
        // 選んだ端に接する、こちら側では0文字の食い違いも含める。「スクリ」を選べば「スクリー」になる
        if head == 0, first > 0, blocks[first - 1][side].isEmpty { first -= 1 }
        if tail == 0, last + 1 < blocks.count, blocks[last + 1][side].isEmpty { last += 1 }
        if first == last, blocks[first].common {
            // 前後の食い違いのうち近い方まで広げる。同じ近さなら後ろ
            if last + 1 < blocks.count, first == 0 || tail <= head { last += 1; tail = 0 } else { first -= 1; head = 0 }
        } else if first == last, blocks[first].misheard.isEmpty || blocks[first].correct.isEmpty {
            // 片方が0文字になる。隣の共通する文字を1つ含める
            if first > 0 { first -= 1; head = blocks[first][side].count - 1 } else { last += 1; tail = blocks[last][side].count - 1 }
        }
        return valid(Selection(misheard: blocks[first].misheard.lowerBound + head..<blocks[last].misheard.upperBound - tail,
                               correct: blocks[first].correct.lowerBound + head..<blocks[last].correct.upperBound - tail))
    }

    /// 組が指す範囲。2つの語の同じ箇所を指していなければnil。ドラッグで選べる組は必ず受ける
    public func selection(for part: ReplacementPair) -> Selection? {
        guard AIReplacementEvent.validWord(part.misheard), AIReplacementEvent.validWord(part.correct),
              part.misheard != part.correct else { return nil }
        let targets = Self.occurrences(of: Array(part.correct), in: correct)
        for source in Self.occurrences(of: Array(part.misheard), in: misheard) {
            for target in targets {
                let candidate = Selection(misheard: source, correct: target)
                // 残りの文字が前後とも同じなら、対応の取り方によらず同じ箇所
                let sameRest = misheard[..<source.lowerBound] == correct[..<target.lowerBound]
                    && misheard[source.upperBound...] == correct[target.upperBound...]
                if sameRest || selection(dragging: .misheard, over: source) == candidate
                    || selection(dragging: .correct, over: target) == candidate { return candidate }
            }
        }
        // 空白を外した組や隣の文字を含めた組は、組の範囲をドラッグし直しても同じ組にならないことがある。
        // 語は64文字までなので、ドラッグできる範囲を全て試す
        for (side, count) in [(Side.misheard, misheard.count), (.correct, correct.count)] {
            for lower in 0..<count {
                for upper in lower + 1...count {
                    if let candidate = selection(dragging: side, over: lower..<upper),
                       candidate.misheard.count == part.misheard.count, candidate.correct.count == part.correct.count,
                       pair(for: candidate) == part { return candidate }
                }
            }
        }
        return nil
    }

    /// 正しい語のうち、`part` の外にある、聞き違いと共通する文字にだけ辞書を当てたもの。
    /// `part` は登録した部分か、AIが選んだ部分。`part` と食い違いは、提案で既に直した文字なので、辞書を重ねない
    public func correct(keeping part: Selection?, applying dictionary: ReplacementDictionary) -> String {
        let part = part ?? Selection(misheard: 0..<0, correct: 0..<0)
        return blocks.enumerated().map { index, block in
            guard block.common else { return String(correct[block.correct]) }
            let kept = part.correct.clamped(to: block.correct)
            // `part` の外の食い違いに接する端。語の途中かもしれないので、端にかかる置き換えは使わない。
            // 「このGit→このGitHub」の「Git」だけを置き換えると「GitHubHub」になる
            let head = index > 0 && !(part.misheard.upperBound == block.misheard.lowerBound
                && part.correct.upperBound == block.correct.lowerBound)
            let tail = index + 1 < blocks.count && !(part.misheard.lowerBound == block.misheard.upperBound
                && part.correct.lowerBound == block.correct.upperBound)
            if kept.isEmpty { return applied(dictionary, to: block.correct, head: head, tail: tail) }
            return applied(dictionary, to: block.correct.lowerBound..<kept.lowerBound, head: head, tail: false)
                + String(correct[kept])
                + applied(dictionary, to: kept.upperBound..<block.correct.upperBound, head: false, tail: tail)
        }.joined()
    }

    /// 正しい語の範囲に辞書を当てる。`head` と `tail` の端にかかる置き換えは元の文字へ戻す
    private func applied(_ dictionary: ReplacementDictionary, to range: Range<Int>, head: Bool, tail: Bool) -> String {
        let (text, replacements) = dictionary.apply(String(correct[range]))
        let result = NSMutableString(string: text)
        // 位置がずれないよう、後ろから戻す
        for replacement in replacements.reversed()
        where (head && replacement.location == 0) || (tail && replacement.location + replacement.length == (text as NSString).length) {
            result.replaceCharacters(in: NSRange(location: replacement.location, length: replacement.length), with: replacement.original)
        }
        return result as String
    }

    private func valid(_ selection: Selection) -> Selection? {
        let result = Selection(misheard: Self.trimmed(selection.misheard, in: misheard),
                               correct: Self.trimmed(selection.correct, in: correct))
        guard !result.misheard.isEmpty, !result.correct.isEmpty,
              misheard[result.misheard] != correct[result.correct] else { return nil }
        return result
    }

    private static func trimmed(_ range: Range<Int>, in characters: [Character]) -> Range<Int> {
        var lower = range.lowerBound, upper = range.upperBound
        while lower < upper, characters[lower].isWhitespace { lower += 1 }
        while lower < upper, characters[upper - 1].isWhitespace { upper -= 1 }
        return lower..<upper
    }

    private static func occurrences(of word: [Character], in characters: [Character]) -> [Range<Int>] {
        guard !word.isEmpty, word.count <= characters.count else { return [] }
        return (0...characters.count - word.count).map { $0..<$0 + word.count }.filter { characters[$0] == word[...] }
    }

    /// 最長共通部分列で並びに分ける。語は64文字までなので、表を素直に埋める
    private static func blocks(_ a: [Character], _ b: [Character]) -> [Block] {
        var lengths = Array(repeating: Array(repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in a.indices.reversed() {
            for j in b.indices.reversed() {
                lengths[i][j] = a[i] == b[j] ? lengths[i + 1][j + 1] + 1 : max(lengths[i + 1][j], lengths[i][j + 1])
            }
        }
        var blocks: [Block] = []
        var i = 0, j = 0
        func append(_ di: Int, _ dj: Int, common: Bool) {
            if let last = blocks.last, last.common == common {
                blocks[blocks.count - 1].misheard = last.misheard.lowerBound..<i + di
                blocks[blocks.count - 1].correct = last.correct.lowerBound..<j + dj
            } else {
                blocks.append(Block(misheard: i..<i + di, correct: j..<j + dj, common: common))
            }
            i += di; j += dj
        }
        while i < a.count || j < b.count {
            if i < a.count, j < b.count, a[i] == b[j] { append(1, 1, common: true) }
            else if j == b.count || (i < a.count && lengths[i + 1][j] >= lengths[i][j + 1]) { append(1, 0, common: false) }
            else { append(0, 1, common: false) }
        }
        return blocks
    }
}
