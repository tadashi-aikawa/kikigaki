import Foundation
import Testing
import KikigakiCore
import KikigakiAIIO
@testable import KikigakiCLI

@Suite struct ReplacementCommandTests {
    private let evidence = "[12:00:00] A: ハッシュアップで持てば"

    @Test(arguments: [nil, 2] as [Int?]) func 作業許可なしでも返せて空いた番号へ書き同じ聞き違いの再実行は最初を返す(_ slot: Int?) throws {
        let f = try ReturnCommandTests.Fixture(slot: slot, workAllowed: false, replacements: .init())
        let command = try ReturnCommand(f.args("replacement", ["--misheard", "ハッシュアップ", "--correct", "ハッシュマップ"]))
        let id = try command.execute(input: { Data(evidence.utf8) }, environment: [:], now: Date(timeIntervalSince1970: 10))
        #expect(id == "\(f.request.id)/replacement/1")
        #expect(try command.execute(input: { Data(evidence.utf8) }, environment: [:]) == id)
        let second = try ReturnCommand(f.args("replacement", ["--misheard", "実書", "--correct", "辞書"]))
            .execute(input: { Data(evidence.utf8) }, environment: [:])
        #expect(second == "\(f.request.id)/replacement/2")
        let filename = AIReplacementEvent.filename(requestID: f.request.id, index: 1)
        let event = try AIInbox.decodeReplacement(f.files.read(f.base + ["inbox", filename]), filename: filename, for: f.request)
        #expect(event.misheard == "ハッシュアップ" && event.correct == "ハッシュマップ" && event.recordedAt == Date(timeIntervalSince1970: 10))
        // 同じ聞き違いを別の語や別の根拠で返し直すのは競合。最初の提案を残す
        #expect(throws: AIError.conflict) { try command.execute(input: { Data("別の根拠".utf8) }, environment: [:]) }
        #expect(throws: AIError.conflict) {
            try ReturnCommand(f.args("replacement", ["--misheard", "ハッシュアップ", "--correct", "ハッシュ"]))
                .execute(input: { Data(evidence.utf8) }, environment: [:])
        }
    }

    @Test func 表記だけ違う同じ聞き違いは別の番号を使わず競合にする() throws {
        let f = try ReturnCommandTests.Fixture(replacements: .init())
        _ = try ReturnCommand(f.args("replacement", ["--misheard", "が行", "--correct", "画像"]))
            .execute(input: { Data(evidence.utf8) }, environment: [:])
        #expect(throws: AIError.conflict) {
            try ReturnCommand(f.args("replacement", ["--misheard", "か\u{3099}行", "--correct", "画像"]))
                .execute(input: { Data(evidence.utf8) }, environment: [:])
        }
        #expect(!FileManager.default.fileExists(atPath: f.root.appendingPathComponent(
            (f.base + ["inbox", AIReplacementEvent.filename(requestID: f.request.id, index: 2)]).joined(separator: "/")).path))
    }

    @Test func 一つの依頼で書けるのは上限まで() throws {
        let f = try ReturnCommandTests.Fixture(replacements: .init())
        for index in 1...AIReplacementEvent.maxPerRequest {
            _ = try ReturnCommand(f.args("replacement", ["--misheard", "聞き違い\(index)", "--correct", "正しい語"]))
                .execute(input: { Data(evidence.utf8) }, environment: [:])
        }
        #expect(throws: AIError.tooLarge) {
            try ReturnCommand(f.args("replacement", ["--misheard", "あふれる", "--correct", "正しい語"]))
                .execute(input: { Data(evidence.utf8) }, environment: [:])
        }
    }

    @Test func 提案を頼んでいない依頼には返せない() throws {
        let f = try ReturnCommandTests.Fixture()
        #expect(throws: AIError.mismatch) {
            try ReturnCommand(f.args("replacement", ["--misheard", "ハッシュアップ", "--correct", "ハッシュマップ"]))
                .execute(input: { Data(evidence.utf8) }, environment: [:])
        }
    }

    @Test(arguments: [("", "語"), ("語", ""), ("同じ", "同じ"), (" 前の空白", "語"), ("改\n行", "語"), (String(repeating: "長", count: 65), "語")])
    func 語の形を検証する(_ pair: (String, String)) throws {
        let f = try ReturnCommandTests.Fixture(replacements: .init())
        #expect(throws: (any Error).self) {
            try ReturnCommand(f.args("replacement", ["--misheard", pair.0, "--correct", pair.1]))
                .execute(input: { Data(evidence.utf8) }, environment: [:])
        }
    }

    @Test func 根拠はバイト上限とNULとUTF8を検証し引数の不足を拒否する() throws {
        let f = try ReturnCommandTests.Fixture(replacements: .init())
        let command = try ReturnCommand(f.args("replacement", ["--misheard", "ハッシュアップ", "--correct", "ハッシュマップ"]))
        for data in [Data(repeating: 65, count: 2049), Data("根拠\0".utf8), Data([0xff]), Data()] {
            #expect(throws: (any Error).self) { try command.execute(input: { data }, environment: [:]) }
        }
        #expect(throws: (any Error).self) { try ReturnCommand(f.args("replacement", ["--misheard", "ハッシュアップ"])) }
        #expect(throws: (any Error).self) { try ReturnCommand(f.args("accept", ["--misheard", "ハッシュアップ"])) }
    }
}
