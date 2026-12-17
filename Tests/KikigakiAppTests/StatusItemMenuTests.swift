import AppKit
import Testing
@testable import Kikigaki

extension AppKitTests {
@Suite(.serialized) @MainActor struct StatusItemMenuTests {
    @Test func 更新確認の直下から待機中も録音中もドキュメントを開ける() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let status = StatusItem()
        var opened: [URL] = []
        status.openURL = { opened.append($0) }
        let menu = status.menu
        let index = try #require(menu.items.firstIndex { $0.title == "ドキュメントを開く" })
        try #require(index == 2 && menu.items.count > 3)
        #expect(menu.items[1].title == "アップデートを確認…")
        #expect(menu.items[3].isSeparatorItem)

        menu.performActionForItem(at: index)
        status.update(state: .recording, elapsed: 10)
        #expect(menu.items[index].isEnabled)
        menu.performActionForItem(at: index)
        let url = "https://tadashi-aikawa.github.io/kikigaki/docs/getting-started/"
        #expect(opened.map(\.absoluteString) == [url, url])
    }
}
}
