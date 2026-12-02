import Foundation
import Testing
import KikigakiCore
import KikigakiAIIO
@testable import Kikigaki

/// 停止時の保存に失敗した会議を、「…」の「保存を再試行」で保存し直す。AIに依頼していない会議の経路
extension AppKitTests {
@Suite(.timeLimit(.minutes(1))) @MainActor struct SaveRetryAppTests {
    @Test func AIに依頼していない会議も保存先を直せば保存し直せる() async throws {
        let root = try testDirectory(); defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.appendingPathComponent("out").path)
            try? FileManager.default.removeItem(at: root)
        }
        let output = root.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let url = output.appendingPathComponent("meeting.md")
        try PrivateFileIO.write(Data(), to: url, replacing: false)
        let config = ResolvedConfig(config: try ConfigLoader.parse(toml: ""), home: root)
        let session = MeetingSession(testingRecordingAt: url, config: config,
                                     aiStore: AIRecordStore(directory: root), recordedSamples: 16_000)
        #expect(!session.snapshot.canRetrySave)

        // 保存先へ書けないまま停止する。
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: output.path)
        await session.stop()
        #expect(session.aiRecord == nil)
        #expect(!session.snapshot.saved && session.hasUnsavedMeeting && session.snapshot.canRetrySave)
        #expect(try Data(contentsOf: url).isEmpty)

        // 直さずに再試行しても失敗のまま、再試行の項目も残る。
        session.retrySave()
        #expect(!session.snapshot.saved && session.snapshot.canRetrySave)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: output.path)
        session.retrySave()
        #expect(session.snapshot.saved && !session.hasUnsavedMeeting && !session.snapshot.canRetrySave)
        #expect(session.snapshot.headerMessage.isError == false)
        let markdown = try String(contentsOf: url, encoding: .utf8)
        #expect(markdown.hasPrefix("# KIKIGAKI") && !markdown.contains("録音中の途中保存"))
    }

    /// 停止後の初回のAI送信が、会議データをAIの記録へ渡す前に失敗しても、「保存を再試行」を残す。
    /// 再試行はセッションの保存を通す
    @Test func 停止後の初回のAI送信が失敗しても保存し直せる() async throws {
        let root = try testDirectory(); defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }
        var config = ResolvedConfig(config: try ConfigLoader.parse(toml: ""), home: root)
        config.ai = ResolvedAIConfig(config: AIConfig(command: "/bin/echo", cwd: root.path), home: root)
        let fake = FakeHerdr()
        let store = AIRecordStore(directory: root, makeHerdr: { AIHerdr(run: { try await fake.run($0, $1) }) })
        let url = root.appendingPathComponent("meeting.md")
        let session = MeetingSession(testingRecordingAt: url, config: config, aiStore: store, recordedSamples: 16_000)
        session.setScheduleTranscriptForTesting("試行日は金曜日です")
        // 音声ファイルの仕上げ中は、停止後でもAIへ送れる。
        session.setAudioFileForTesting(AudioFile(url: root.appendingPathComponent("定例.m4a"), duration: 1, recordedAt: Date()))

        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: root.path)
        await session.stop()
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        #expect(!session.snapshot.saved && session.snapshot.canRetrySave)

        // 記録の会話の保存先だけを塞ぎ、記録を作った後、会議データを渡す前の話者名の保存で失敗させる。
        // 親は記録と同じ権限で作る。違う権限だと記録を作る段階で失敗する
        let ai = try AIFileStore(root: root).directory([".kikigaki-context", session.aiMeetingID.uuidString, "ai"])
        try FileManager.default.createDirectory(at: ai.appendingPathComponent("state.json/塞ぐ"), withIntermediateDirectories: true)
        session.submitAI(question: "確認してください", full: false, parent: nil, helper: URL(fileURLWithPath: "/bin/echo"))
        await session.submissionTaskForTesting?.value
        let record = try #require(session.aiRecord)
        #expect(record.archive == nil)
        #expect(session.hasUnsavedMeeting && session.snapshot.canRetrySave)

        session.retrySave()
        #expect(session.snapshot.saved && !session.hasUnsavedMeeting && !session.snapshot.canRetrySave)
        #expect(record.archive != nil)
        #expect(try String(contentsOf: url, encoding: .utf8).hasPrefix("# KIKIGAKI"))
    }
}
}
