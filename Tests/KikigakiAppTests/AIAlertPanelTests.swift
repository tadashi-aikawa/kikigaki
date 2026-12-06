import AppKit
import Foundation
import Testing
import KikigakiCore
@testable import Kikigaki

@MainActor @Suite struct AIAlertPanelTests {
    private func item(_ seconds: TimeInterval, body: String = "16時までに、見積もりの件を佐藤さんへ返すと言っていました。") -> AIAlertQueue.Item {
        .init(meetingID: UUID(), requestID: UUID(), participantName: "迅雷", body: body,
              receivedAt: Date(timeIntervalSince1970: seconds))
    }

    @Test func 上端から12pt下げて左右の中央に置く() {
        let visible = NSRect(x: 100, y: 0, width: 1000, height: 800)
        let frame = AIAlertPanelController.frame(size: NSSize(width: 380, height: 120), in: visible)
        #expect(frame == NSRect(x: 410, y: 668, width: 380, height: 120))
    }

    @Test func 確認するまで出し続け確認した1件を記録へ渡して次を出す() {
        let controller = AIAlertPanelController()
        controller.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        defer { controller.panel.orderOut(nil) }
        var acknowledged: [AIAlertQueue.Item] = []
        controller.onAcknowledge = { acknowledged.append($0); return true }
        let (first, second) = (item(55 * 60), item(56 * 60, body: "次の件"))
        controller.add(first, screen: NSScreen.screens.first)
        controller.add(second, screen: NSScreen.screens.first)
        #expect(controller.panel.isVisible && controller.panel.contentView === controller.card)
        #expect(controller.card.bodyLabel.stringValue == first.body)
        #expect(controller.card.timeLabel.stringValue == "09:55:00  ほか1件")
        // 見出しは名前と時刻だけ。種類の語は置かない。カードの直下の文字は名前・時刻・保存の失敗の3つ
        let card = controller.card
        let fields = card.subviews.compactMap { $0 as? NSTextField }
        let expected = [card.nameLabel, card.timeLabel, card.failureLabel]
        #expect(fields.count == expected.count && fields.allSatisfy { field in expected.contains { $0 === field } })
        #expect(card.nameLabel.stringValue == "迅雷")
        #expect(controller.panel.frame.width == AIAlertPanelController.width)
        controller.card.acknowledgeButton.onClick?()
        #expect(acknowledged == [first])
        #expect(controller.card.bodyLabel.stringValue == "次の件" && controller.card.timeLabel.stringValue == "09:56:00")
        controller.card.acknowledgeButton.onClick?()
        #expect(acknowledged == [first, second] && !controller.panel.isVisible)
    }

    @Test func 送信元のavatarの画像をアバターに出し無ければ名前の頭文字にする() async throws {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8,
                                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        let store = AvatarStore(cacheDirectory: FileManager.default.temporaryDirectory, log: { _ in },
                                loadImageData: { _, _ in png })
        let controller = AIAlertPanelController(avatars: store)
        defer { controller.panel.orderOut(nil) }
        controller.add(.init(meetingID: UUID(), requestID: UUID(), participantName: "迅雷", body: "画像なし",
                             receivedAt: Date(timeIntervalSince1970: 10)), screen: NSScreen.screens.first)
        #expect(controller.card.avatar.image == nil && controller.card.avatar.initial == "迅")
        #expect(controller.card.avatar.accent?.background == Washi.ai.background)
        controller.acknowledgeCurrent()
        controller.add(.init(meetingID: UUID(), requestID: UUID(), participantName: "迅雷", body: "画像あり",
                             receivedAt: Date(timeIntervalSince1970: 20), avatar: "/tmp/jinrai.png"),
                       screen: NSScreen.screens.first)
        for _ in 0..<100 where controller.card.avatar.image == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(controller.card.avatar.image != nil)
    }

    @Test func あとでで件数のバッジへ畳みクリックと新しいアラートでパネルへ戻す() {
        let controller = AIAlertPanelController()
        defer { controller.panel.orderOut(nil) }
        controller.add(item(10), screen: NSScreen.screens.first)
        controller.card.laterButton.onClick?()
        #expect(controller.panel.isVisible && controller.panel.contentView === controller.badge)
        #expect(controller.badge.text == "アラート 1" && controller.panel.frame.height == AIAlertPanelController.badgeHeight)
        controller.badge.onClick?()
        #expect(controller.panel.contentView === controller.card)
        controller.card.laterButton.onClick?()
        controller.add(item(20), screen: NSScreen.screens.first)
        #expect(controller.panel.contentView === controller.card)
    }

    @Test func 長い本文は折り返してパネルを伸ばし共有から外す() {
        let controller = AIAlertPanelController()
        defer { controller.panel.orderOut(nil) }
        controller.add(item(10, body: "短い"), screen: NSScreen.screens.first)
        let short = controller.panel.frame.height
        _ = controller.card.acknowledgeButton.onClick?()
        controller.add(item(20, body: String(repeating: "長い本文です。", count: 20)), screen: NSScreen.screens.first)
        #expect(controller.panel.frame.height > short + 40)
        #expect(controller.panel.sharingType == .none)
        #expect(controller.panel.level == .statusBar)
        #expect(!controller.panel.canBecomeKey)
    }

    @Test func 改行の多い本文でもボタンを使える領域の中に収めて本文をスクロールさせる() {
        let controller = AIAlertPanelController()
        defer { controller.panel.orderOut(nil) }
        guard let screen = NSScreen.screens.first else { return }
        controller.add(item(10, body: Array(repeating: "行", count: 200).joined(separator: "\n")), screen: screen)
        #expect(screen.visibleFrame.contains(controller.panel.frame))
        controller.card.layoutSubtreeIfNeeded()
        #expect(controller.card.acknowledgeButton.frame.maxY <= controller.card.bounds.height)
        #expect(controller.card.bodyScroll.frame.height < controller.card.bodyLabel.frame.height)
    }

    /// `KIKIGAKI_UI_CAPTURE=<出力先>` のときだけ、1件・2件・長い本文・保存の失敗・畳んだバッジを撮る。
    @Test func パネルとバッジを撮る() async throws {
        guard let path = ProcessInfo.processInfo.environment["KIKIGAKI_UI_CAPTURE"] else { return }
        let controller = AIAlertPanelController()
        controller.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        defer { controller.panel.orderOut(nil) }
        func shoot(_ name: String, _ target: AIAlertPanelController? = nil) throws {
            let view = try #require((target ?? controller).panel.contentView)
            view.layoutSubtreeIfNeeded()
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try #require(bitmap.representation(using: .png, properties: [:]))
                .write(to: URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("alert-" + name + ".png"))
        }
        controller.onAcknowledge = { _ in true }
        controller.add(item(57 * 60), screen: NSScreen.screens.first)
        try shoot("one")
        controller.add(item(58 * 60, body: "次回の定例までに、デモ環境のアカウントを3つ用意する担当を決めてください。"), screen: NSScreen.screens.first)
        try shoot("two")
        controller.acknowledgeCurrent(); controller.acknowledgeCurrent()
        controller.add(item(59 * 60, body: (1...30).map { "\($0). 確認する項目の\($0)行目" }.joined(separator: "\n")), screen: NSScreen.screens.first)
        try shoot("long")
        controller.onAcknowledge = { _ in false }
        controller.acknowledgeCurrent()
        try shoot("failed")
        controller.collapse()
        try shoot("badge")
        // `KIKIGAKI_DEBUG_AI_AVATAR` があれば、その画像のアバターの1件を別のパネルで撮る。
        // ほかの撮影の条件を変えず、読み込めなくても先の撮影は済んでいるよう最後に撮る。
        if let avatar = ProcessInfo.processInfo.environment["KIKIGAKI_DEBUG_AI_AVATAR"] {
            let other = AIAlertPanelController()
            other.timeZone = controller.timeZone
            defer { other.panel.orderOut(nil) }
            other.add(.init(meetingID: UUID(), requestID: UUID(), participantName: "迅雷", body: item(0).body,
                            receivedAt: Date(timeIntervalSince1970: 57 * 60), avatar: avatar), screen: NSScreen.screens.first)
            for _ in 0..<200 where other.card.avatar.image == nil { try await Task.sleep(for: .milliseconds(10)) }
            // URLの認証情報をログへ出さない。取得の失敗の詳細はAvatarStoreのログに任せる。
            try #require(other.card.avatar.image != nil, "KIKIGAKI_DEBUG_AI_AVATAR の画像を読み込めない")
            try shoot("avatar", other)
        }
    }

    @Test func 確認を保存できなければ同じアラートを出したまま失敗を示す() {
        let controller = AIAlertPanelController()
        defer { controller.panel.orderOut(nil) }
        var succeeds = false
        controller.onAcknowledge = { _ in succeeds }
        let first = item(10, body: "見積もりの件")
        controller.add(first, screen: NSScreen.screens.first)
        controller.card.acknowledgeButton.onClick?()
        #expect(controller.queue.items == [first] && controller.card.bodyLabel.stringValue == "見積もりの件")
        #expect(!controller.card.failureLabel.isHidden)
        succeeds = true
        controller.card.acknowledgeButton.onClick?()
        #expect(controller.queue.items.isEmpty && !controller.panel.isVisible)
    }
}
