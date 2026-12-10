import AppKit
import Testing
import KikigakiCore
@testable import Kikigaki

extension AppKitTests {
@Suite @MainActor struct WashiFontTests {
    /// 記述子から等幅フォントを得られる環境では、替えても文字の倍率の全段階で見た目を変えない。
    /// 比べる元の `monospacedSystemFont` がnilを返す環境では、落ちずに失敗として報告する
    @Test(arguments: TranscriptTextScale.percentages)
    func 等幅フォントは文字の倍率の全段階でシステムの等幅フォントと同じ字形と幅になる(percent: Int) throws {
        let scale = CGFloat(percent) / 100
        for size in [12 * scale, 13, 15 * scale, max(13, 15 * scale * 0.85)] {
            for weight: NSFont.Weight in [.regular, .semibold, .bold] {
                let font = Washi.monospacedFont(ofSize: size, weight: weight)
                let returned: NSFont? = NSFont.monospacedSystemFont(ofSize: size, weight: weight)
                let system = try #require(returned)
                #expect(font.fontName == system.fontName)
                #expect(font.pointSize == system.pointSize)
                for sign in ["−", "+", "    "] {
                    #expect((sign as NSString).size(withAttributes: [.font: font])
                            == (sign as NSString).size(withAttributes: [.font: system]))
                }
            }
        }
    }
}
}
