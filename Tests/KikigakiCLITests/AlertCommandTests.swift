import Foundation
import Testing
import KikigakiCore
import KikigakiAIIO
@testable import KikigakiCLI

@Suite struct AlertCommandTests {
    typealias Fixture = ReturnCommandTests.Fixture

    private func read(_ f: Fixture) throws -> AIAlertEvent {
        let name = AIAlertEvent.filename(requestID: f.request.id)
        return try AIInbox.decodeAlert(f.files.read(f.base + ["inbox", name], limit: AILimits.eventBytes), filename: name, for: f.request)
    }

    @Test func stdinの本文をアラートとして保存し同じ本文の再実行は最初の結果を返す() throws {
        let f = try Fixture(), command = try ReturnCommand(f.args("alert"))
        let first = try command.execute(input: { Data("16時までに見積もりの件\n".utf8) }, environment: [:],
                                        now: Date(timeIntervalSince1970: 100))
        #expect(first == f.request.id.uuidString + "/alert")
        #expect(try command.execute(input: { Data("16時までに見積もりの件".utf8) }, environment: [:]) == first)
        let event = try read(f)
        #expect(event.body == "16時までに見積もりの件" && event.recordedAt == Date(timeIntervalSince1970: 100))
    }

    @Test func 違う本文は1件目を保って拒否する() throws {
        let f = try Fixture(), command = try ReturnCommand(f.args("alert"))
        _ = try command.execute(input: { Data("見積もりの件".utf8) }, environment: [:])
        #expect(throws: AIError.conflict) { try command.execute(input: { Data("別の件".utf8) }, environment: [:]) }
        #expect(try read(f).body == "見積もりの件")
    }

    @Test func 空と上限超と返送トークン違いと余計な指定を拒否する() throws {
        let f = try Fixture(), command = try ReturnCommand(f.args("alert"))
        #expect(throws: (any Error).self) { try command.execute(input: { Data("\n".utf8) }, environment: [:]) }
        #expect(throws: AIError.tooLarge) {
            try command.execute(input: { Data(String(repeating: "あ", count: 171).utf8) }, environment: [:])
        }
        var wrong = f.args("alert"); wrong[6] = "hook-secret"
        #expect(throws: AIError.mismatch) { try ReturnCommand(wrong).execute(input: { Data("件".utf8) }, environment: [:]) }
        #expect(throws: (any Error).self) { try ReturnCommand(f.args("alert", ["--kind", "answered"])) }
        #expect(throws: (any Error).self) { try ReturnCommand(["alert", "--session", f.path, "--token", "request-secret"]) }
        #expect(!FileManager.default.fileExists(atPath: f.root.appendingPathComponent(
            (f.base + ["inbox", AIAlertEvent.filename(requestID: f.request.id)]).joined(separator: "/")).path))
    }

    @Test func CRLFの本文はLFへそろえて保存する() throws {
        let f = try Fixture()
        _ = try ReturnCommand(f.args("alert")).execute(input: { Data("1行目\r\n2行目\r\n".utf8) }, environment: [:])
        #expect(try read(f).body == "1行目\n2行目")
    }

    @Test func replyの後は拒否し先に保存したアラートの再実行だけは最初の結果を返す() throws {
        let f = try Fixture(), alert = try ReturnCommand(f.args("alert"))
        let first = try alert.execute(input: { Data("見積もりの件".utf8) }, environment: [:])
        _ = try ReturnCommand(f.args("reply", ["--kind", "answered"])).execute(input: { Data("返事".utf8) }, environment: [:])
        #expect(try alert.execute(input: { Data("見積もりの件".utf8) }, environment: [:]) == first)
        #expect(throws: AIError.conflict) { try alert.execute(input: { Data("別の件".utf8) }, environment: [:]) }

        let late = try Fixture()
        _ = try ReturnCommand(late.args("reply", ["--kind", "answered"])).execute(input: { Data("返事".utf8) }, environment: [:])
        #expect(throws: AlertCommandError.afterReply) {
            try ReturnCommand(late.args("alert")).execute(input: { Data("遅れたアラート".utf8) }, environment: [:])
        }
    }
}
