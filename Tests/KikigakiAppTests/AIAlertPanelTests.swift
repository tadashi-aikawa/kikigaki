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

    @Test func 未確認を全件新しい順に上から積みクリックしたカードだけを記録へ渡して外す() {
        let controller = AIAlertPanelController()
        controller.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        defer { controller.panel.orderOut(nil) }
        var acknowledged: [AIAlertQueue.Item] = []
        controller.onAcknowledge = { acknowledged.append($0); return true }
        let (first, second, third) = (item(55 * 60, body: "最初の件"), item(56 * 60, body: "次の件"), item(57 * 60, body: "最後の件"))
        for value in [first, second, third] { controller.add(value, screen: NSScreen.screens.first) }
        #expect(controller.panel.isVisible && controller.panel.contentView === controller.stack)
        #expect(controller.cards.map(\.bodyLabel.stringValue) == ["最後の件", "次の件", "最初の件"])
        #expect(controller.cards.map(\.timeLabel.stringValue) == ["09:57:00", "09:56:00", "09:55:00"])
        controller.stack.layoutSubtreeIfNeeded()
        let tops = controller.cards.map(\.frame.minY)
        #expect(tops == tops.sorted() && tops[1] - controller.cards[0].frame.maxY == AIAlertStackView.gap)
        #expect(controller.panel.frame.height == controller.cards[2].frame.maxY)
        // 見出しは名前と時刻だけ。種類の語は置かない。カードの直下の文字は名前・時刻・保存の失敗の3つ
        let card = controller.cards[0]
        let fields = card.subviews.compactMap { $0 as? NSTextField }
        let expected = [card.nameLabel, card.timeLabel, card.failureLabel]
        #expect(fields.count == expected.count && fields.allSatisfy { field in expected.contains { $0 === field } })
        #expect(card.nameLabel.stringValue == "迅雷")
        #expect(controller.panel.frame.width == AIAlertPanelController.width)
        // 真ん中のカードの「確認した」は、そのアラートだけを外す。
        let height = controller.panel.frame.height
        controller.cards[1].acknowledgeButton.onClick?()
        #expect(acknowledged == [second])
        #expect(controller.cards.map(\.bodyLabel.stringValue) == ["最後の件", "最初の件"])
        #expect(controller.panel.frame.height < height)
        controller.cards[0].acknowledgeButton.onClick?()
        controller.cards[0].acknowledgeButton.onClick?()
        #expect(acknowledged == [second, third, first] && !controller.panel.isVisible)
    }

    @Test func 積んだ高さが使える領域を超えたらスクロールさせ新しいアラートで先頭へ戻す() throws {
        let controller = AIAlertPanelController()
        defer { controller.panel.orderOut(nil) }
        let screen = try #require(NSScreen.screens.first)
        let body = (1...12).map { "\($0)行目" }.joined(separator: "\n")
        for index in 0..<10 { controller.add(item(Double(index), body: body), screen: screen) }
        #expect(screen.visibleFrame.contains(controller.panel.frame))
        let stack = controller.stack
        stack.layoutSubtreeIfNeeded()
        let document = try #require(stack.scroll.documentView)
        #expect(document.frame.height > stack.scroll.frame.height)
        // 表示中に読んだ順を、新着の後も見た目の上からの順にそろえる。
        _ = stack.scroll.accessibilityChildrenInNavigationOrder()
        stack.scroll.contentView.scroll(to: NSPoint(x: 0, y: 300))
        controller.add(item(100, body: "新しい件"), screen: screen)
        stack.layoutSubtreeIfNeeded()
        #expect(stack.scroll.contentView.bounds.origin.y == 0)
        #expect(controller.cards[0].bodyLabel.stringValue == "新しい件")
        #expect(document.subviews.elementsEqual(controller.cards, by: ===))
        let order = try #require(stack.scroll.accessibilityChildrenInNavigationOrder())
        #expect(order.compactMap { $0 as? AIAlertCardView }.elementsEqual(controller.cards, by: ===))
        // スクロールバーは読む順から外さない。
        let scroller = try #require(stack.scroll.verticalScroller)
        #expect(order.contains { ($0 as AnyObject) === scroller })
        // 届いた時刻の順で先頭に入らなくても、届いたら先頭へ戻す。
        stack.scroll.contentView.scroll(to: NSPoint(x: 0, y: 300))
        controller.add(item(50, body: "時刻の古い新着"), screen: screen)
        stack.layoutSubtreeIfNeeded()
        #expect(stack.scroll.contentView.bounds.origin.y == 0)
        // 確認の保存に失敗したら、そのカードのボタンが見える位置までスクロールする。
        controller.onAcknowledge = { _ in false }
        let last = try #require(controller.cards.last)
        last.acknowledgeButton.onClick?()
        stack.layoutSubtreeIfNeeded()
        let visible = stack.scroll.contentView.bounds
        #expect(!last.failureLabel.isHidden)
        #expect(visible.contains(last.convert(last.acknowledgeButton.frame, to: document)))
        // 失敗の直後、レイアウトの前に新着が届いたら新着を見せる。
        controller.cards.last?.acknowledgeButton.onClick?()
        controller.add(item(200, body: "失敗の直後の新着"), screen: screen)
        stack.layoutSubtreeIfNeeded()
        #expect(stack.scroll.contentView.bounds.origin.y == 0)
    }

    @Test func 読む順はカードの増減でスクロールの要否が変わってもその時点の要素で組み立てる() throws {
        let controller = AIAlertPanelController()
        controller.onAcknowledge = { _ in true }
        defer { controller.panel.orderOut(nil) }
        let screen = try #require(NSScreen.screens.first)
        let stack = controller.stack
        func check() {
            stack.layoutSubtreeIfNeeded()
            let order = stack.scroll.accessibilityChildrenInNavigationOrder() ?? []
            let others = (stack.scroll.accessibilityChildren() ?? []).filter { !($0 is AIAlertCardView) }
            #expect(order.compactMap { $0 as? AIAlertCardView }.elementsEqual(controller.cards, by: ===))
            #expect(order.filter { !($0 is AIAlertCardView) }.elementsEqual(others) { ($0 as AnyObject) === ($1 as AnyObject) })
        }
        controller.add(item(0, body: "短い"), screen: screen)
        check()
        let body = (1...12).map { "\($0)行目" }.joined(separator: "\n")
        for index in 1..<10 { controller.add(item(Double(index), body: body), screen: screen) }
        check()
        while controller.cards.count > 1 { controller.cards[0].acknowledgeButton.onClick?() }
        check()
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
        controller.add(.init(meetingID: UUID(), requestID: UUID(), participantName: "ネオ", body: "画像あり",
                             receivedAt: Date(timeIntervalSince1970: 20), avatar: "/tmp/neo.png"),
                       screen: NSScreen.screens.first)
        let (withImage, initialOnly) = (controller.cards[0], controller.cards[1])
        for _ in 0..<100 where withImage.avatar.image == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(withImage.avatar.image != nil)
        // 画像の到着で、avatarの無いカードに画像が付かない。
        #expect(initialOnly.avatar.image == nil && initialOnly.avatar.initial == "迅")
        #expect(initialOnly.avatar.accent?.background == Washi.ai.background)
    }

    @Test func あとでで件数のバッジへ畳みクリックと新しいアラートでパネルへ戻す() {
        let controller = AIAlertPanelController()
        defer { controller.panel.orderOut(nil) }
        controller.add(item(10), screen: NSScreen.screens.first)
        controller.add(item(15), screen: NSScreen.screens.first)
        controller.cards[1].laterButton.onClick?()
        #expect(controller.panel.isVisible && controller.panel.contentView === controller.badge)
        #expect(controller.badge.text == "アラート 2" && controller.panel.frame.height == AIAlertPanelController.badgeHeight)
        // 畳んでいる間の「確認した」は効かない。
        controller.acknowledge(controller.queue.items[0].requestID)
        #expect(controller.queue.items.count == 2)
        controller.badge.onClick?()
        #expect(controller.panel.contentView === controller.stack && controller.cards.count == 2)
        controller.cards[0].laterButton.onClick?()
        controller.add(item(20), screen: NSScreen.screens.first)
        #expect(controller.panel.contentView === controller.stack && controller.cards.count == 3)
    }

    @Test func 長い本文は折り返してパネルを伸ばし共有から外す() {
        let controller = AIAlertPanelController()
        defer { controller.panel.orderOut(nil) }
        controller.add(item(10, body: "短い"), screen: NSScreen.screens.first)
        let short = controller.panel.frame.height
        controller.cards[0].acknowledgeButton.onClick?()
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
        controller.stack.layoutSubtreeIfNeeded()
        let card = controller.cards[0]
        card.layoutSubtreeIfNeeded()
        #expect(card.acknowledgeButton.frame.maxY <= card.bounds.height)
        #expect(card.frame.maxY <= controller.stack.bounds.height)
        #expect(card.bodyScroll.frame.height < card.bodyLabel.frame.height)
    }

    /// `KIKIGAKI_UI_CAPTURE=<出力先>` のときだけ、1件・3件・長い本文・保存の失敗・畳んだバッジを撮る。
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
        controller.add(item(59 * 60, body: "リマインド: 明日、麦茶を買う。"), screen: NSScreen.screens.first)
        try shoot("three")
        while !controller.cards.isEmpty { controller.cards[0].acknowledgeButton.onClick?() }
        controller.add(item(60 * 60, body: (1...30).map { "\($0). 確認する項目の\($0)行目" }.joined(separator: "\n")), screen: NSScreen.screens.first)
        try shoot("long")
        controller.onAcknowledge = { _ in false }
        controller.cards[0].acknowledgeButton.onClick?()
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
            for _ in 0..<200 where other.cards.first?.avatar.image == nil { try await Task.sleep(for: .milliseconds(10)) }
            // URLの認証情報をログへ出さない。取得の失敗の詳細はAvatarStoreのログに任せる。
            try #require(other.cards.first?.avatar.image != nil, "KIKIGAKI_DEBUG_AI_AVATAR の画像を読み込めない")
            try shoot("avatar", other)
        }
    }

    @Test func 確認を保存できなければそのカードを出したまま失敗を示す() {
        let controller = AIAlertPanelController()
        defer { controller.panel.orderOut(nil) }
        var succeeds = false
        controller.onAcknowledge = { _ in succeeds }
        let (first, second) = (item(10, body: "見積もりの件"), item(20, body: "別の件"))
        controller.add(first, screen: NSScreen.screens.first)
        controller.add(second, screen: NSScreen.screens.first)
        controller.cards[1].acknowledgeButton.onClick?()
        #expect(controller.queue.items == [first, second] && controller.cards[1].bodyLabel.stringValue == "見積もりの件")
        // 失敗は押したカードにだけ出す。
        #expect(!controller.cards[1].failureLabel.isHidden && controller.cards[0].failureLabel.isHidden)
        succeeds = true
        controller.cards[1].acknowledgeButton.onClick?()
        #expect(controller.queue.items == [second] && controller.cards.count == 1)
        controller.cards[0].acknowledgeButton.onClick?()
        #expect(controller.queue.items.isEmpty && !controller.panel.isVisible)
    }
}
