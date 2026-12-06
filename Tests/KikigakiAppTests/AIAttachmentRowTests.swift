import AppKit
import Testing
import KikigakiCore
@testable import Kikigaki

/// AIの返事の行の付随物。アラートと辞書の提案を本文のすぐ下へ置き、モデル表記と経緯の注記を末尾へ回す。
extension AppKitTests {
@Suite @MainActor struct AIAttachmentRowTests {
    private final class CaptureCanvas: NSView {
        override var isFlipped: Bool { true }
        override func draw(_ dirtyRect: NSRect) { Washi.paper.setFill(); dirtyRect.fill() }
    }
    private let started = Date(timeIntervalSince1970: 1_788_759_600)
    private let label = AIModelLabel(model: "gpt-6-astra", effort: "high", directory: "minutes")
    private let body = "16時までに見積もりの件を佐藤さんへ返す"

    private func request(history: inout AIStreamHistory, root: URL) throws -> AIRequest {
        let snapshot = try history.prepare(lines: ["[14:05:20] 田中: 社内で体験会を開きます。"], outputDirectory: root)
        let participant = AIParticipantContext(streamID: history.streamID, requestID: UUID(), sessionGeneration: 1,
            participantName: "迅雷", cliPath: root.appendingPathComponent("helper").path,
            sessionPath: root.appendingPathComponent(".kikigaki-context/\(snapshot.meetingID.uuidString)/"
                + AIEnvelope.sessionPath(slot: 1, generation: 1)).path, requestToken: UUID().uuidString,
            question: "抜けている観点はありますか", capturedAt: started.addingTimeInterval(320), audioCutoffSeconds: 330,
            profile: "宛先1", profileSlot: 1, replacementSuggestion: .init(rejected: []))
        return try AIRequest(envelope: AIEnvelope(snapshot: snapshot, participant: participant), number: 1,
            voiceQuestion: "ありがとう。", snapshot: snapshot)
    }

    private struct Built {
        let row: AIReplyRow
        let requestID: UUID
    }

    /// アラートと、必要なら辞書の提案を1件持つ返事の行。`failed` なら失敗の報告にする。
    private func build(root: URL, alert: Bool = true, replacement: Bool = false, inPanel: Bool = false,
                       acknowledged: Bool = false, failed: Bool = false, waiting: Bool = false,
                       width: CGFloat = 600) throws -> Built {
        let meeting = UUID(); var history = try AIStreamHistory(meetingID: meeting)
        let value = try request(history: &history, root: root)
        var conversation = AIConversation(meetingID: meeting)
        try conversation.append(value)
        try conversation.update(value.id) { try $0.beginSending(at: started); try $0.submitted() }
        if alert {
            try conversation.receive(AIAlertEvent(request: value, body: body, recordedAt: started), at: started.addingTimeInterval(60))
        }
        if replacement {
            try conversation.recordReplacement(AIReplacementEvent(request: value, index: 1, misheard: "あらっと", correct: "アラート",
                evidence: "[14:05:20] 田中: あらっとお願い", recordedAt: started), accepted: true)
        }
        let result = try failed
            ? AIReceiveEvent(request: value, kind: .failed, recordedAt: started, body: "更新済み: A / 未更新: B", reason: "write denied")
            : AIReceiveEvent(request: value, kind: .answered, recordedAt: started, body: "確認しました。")
        if !waiting { try conversation.receive(result, at: started.addingTimeInterval(95)) }
        if acknowledged { try conversation.acknowledgeAlert(value.id, at: started.addingTimeInterval(120)) }
        var state = AIViewState(conversation: conversation)
        state.modelLabels = [1: label]
        if inPanel { state.alertsInPanel = [value.id] }
        let item = try #require(AITimeline.items(conversation: conversation, utterances: [],
                                                 timeline: .init(startedAt: started)).first { !$0.isSend })
        let row = AIReplyRow(item: item, state: state)
        row.frame = NSRect(x: 0, y: 0, width: width, height: row.height(for: width))
        row.layoutSubtreeIfNeeded()
        return Built(row: row, requestID: value.id)
    }

    @Test func アラートと辞書の提案を本文の下へ置きモデル表記を末尾へ回す() throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let row = try build(root: root, replacement: true).row
        let alert = row.alertLine, replacements = row.replacements, footer = row.modelFooter
        #expect(!alert.isHidden && !replacements.isHidden && !footer.isHidden)
        #expect(alert.headingTitle == "アラート" && replacements.headingTitle == "辞書の提案")
        // 本文 → アラート → 辞書の提案 → モデル表記。どれも本文の左端に揃える
        #expect(alert.frame.maxY <= replacements.frame.minY && replacements.frame.maxY <= footer.frame.minY)
        #expect(footer.frame.maxY <= row.frame.height)
        #expect([alert.frame.minX, replacements.frame.minX, footer.frame.minX].allSatisfy { $0 == AIRowMetrics.bodyX })
        // アラートは経緯の注記へ混ぜない
        #expect(!row.noteText.contains("アラート"))
        #expect(alert.bodyText == body && alert.statusText == "未確認" && alert.toolTip == body)
        #expect(alert.accessibilityLabel() == "アラート、未確認、\(body)")
    }

    @Test func 付随物の無い行はモデル表記を本文の直下に置き高さを足さない() throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let plain = try build(root: root, alert: false).row
        let alerted = try build(root: root).row
        #expect(plain.alertLine.isHidden && plain.replacements.isHidden)
        // 付随物が付くと、その高さと前後の余白の分だけ伸びる
        let added = alerted.alertLine.height(for: alerted.alertLine.frame.width) + 20
        #expect(abs(alerted.frame.height - plain.frame.height - added) < 0.5)
        #expect(plain.modelFooter.frame.minY < alerted.modelFooter.frame.minY)
    }

    @Test func 未確認はパネルで確認できる間だけ金にする() throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        #expect(try build(root: root, inPanel: true).row.alertLine.statusColor == Washi.goldInk)
        // 再起動で回収した会議のアラートはパネルに出ないので、確認できない注意として残さない
        #expect(try build(root: root, inPanel: false).row.alertLine.statusColor == Washi.muted)
        let acknowledged = try build(root: root, inPanel: true, acknowledged: true).row.alertLine
        #expect(acknowledged.statusText.hasPrefix("確認 ") && acknowledged.statusColor == Washi.muted)
    }

    @Test(arguments: [CGFloat(1), 2])
    func 返事待ちでも付随物とモデル表記を行の下端より上に収める(_ scale: CGFloat) throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let row = try build(root: root, replacement: true, waiting: true).row
        row.setTextScale(scale)
        for width: CGFloat in [400, 600] {
            row.frame = NSRect(x: 0, y: 0, width: width, height: row.height(for: width))
            row.layoutSubtreeIfNeeded()
            #expect(row.isWaiting)
            #expect(row.alertLine.frame.minY >= row.progressView.frame.maxY)
            // 行の下端と最後の要素の間に9ptを残す
            let notes = try #require(row.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == row.noteText })
            #expect(row.noteText == "追記 0件" && notes.frame.minY >= row.modelFooter.frame.maxY)
            #expect(abs(row.frame.height - notes.frame.maxY - 9) < 0.5)
        }
    }

    @Test func 辞書の提案の見出しは何の一覧かを読み上げる() throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let list = try build(root: root, replacement: true).row.replacements
        let heading = try #require(list.subviews.first { $0 is AIAttachmentHeading })
        #expect(heading.isAccessibilityElement() && heading.accessibilityLabel() == "辞書の提案")
    }

    @Test func 失敗の行ではバーの1行へ連ねずバーの下へ出す() throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let row = try build(root: root, failed: true).row
        #expect(row.isFailure && !row.failureText.contains("アラート"))
        #expect(!row.alertLine.isHidden && row.alertLine.frame.minY >= 34)
        #expect(row.alertLine.frame.maxY <= row.frame.height)
    }

    /// `KIKIGAKI_UI_CAPTURE=<出力先>` のときだけ、付随物のある行を幅と倍率を変えて撮る。
    @Test func 付随物のある行を撮る() throws {
        guard let path = ProcessInfo.processInfo.environment["KIKIGAKI_UI_CAPTURE"] else { return }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        guard url.path.hasPrefix("/tmp/") || url.path.hasPrefix("/private/tmp/") else { throw AIError.unsafeFile }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let cases: [(String, CGFloat, CGFloat, Bool)] = [("attachments-600-100", 600, 1, false), ("attachments-400-100", 400, 1, false),
                                                         ("attachments-600-200", 600, 2, false), ("attachments-failure", 600, 1, true)]
        for (name, width, scale, failed) in cases {
            let row = try build(root: root, replacement: true, inPanel: true, failed: failed).row
            row.setTextScale(scale)
            row.frame = NSRect(x: 0, y: 0, width: width, height: row.height(for: width))
            row.layoutSubtreeIfNeeded()
            let canvas = CaptureCanvas(frame: row.bounds)
            canvas.appearance = NSAppearance(named: .aqua)
            canvas.addSubview(row)
            let bitmap = try #require(canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds))
            canvas.cacheDisplay(in: canvas.bounds, to: bitmap)
            // 描画キャッシュの中間物。確認用はcwebpで非可逆WebPへ変換する。
            try #require(bitmap.representation(using: .png, properties: [:])).write(to: url.appendingPathComponent("\(name).png"))
        }
    }

    @Test func 狭い幅と倍率では状態を本文の下へ回し本文は1行のまま省略する() throws {
        let root = try testDirectory(); defer { try? FileManager.default.removeItem(at: root) }
        let line = AIAlertLine()
        let record = try #require(try build(root: root).row.item.alert)
        line.update(record, inPanel: true)
        line.setTextScale(2)
        let wide = line.height(for: 900), narrow = line.height(for: 300)
        #expect(narrow > wide)
        line.frame = NSRect(x: 0, y: 0, width: 300, height: narrow)
        line.layoutSubtreeIfNeeded()
        let fields = line.subviews.compactMap { $0 as? NSTextField }
        let text = try #require(fields.first { $0.stringValue == body })
        let status = try #require(fields.first { $0.stringValue == "未確認" })
        #expect(status.frame.minY >= text.frame.maxY && status.frame.maxX <= 300)
        #expect(text.maximumNumberOfLines == 1 && text.lineBreakMode == .byTruncatingTail)
    }
}
}
