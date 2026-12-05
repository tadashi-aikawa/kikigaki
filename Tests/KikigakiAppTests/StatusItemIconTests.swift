import AppKit
import Testing
import KikigakiCore
@testable import Kikigaki

extension AppKitTests {
@Suite(.serialized) @MainActor struct StatusItemIconTests {
    /// 色で見分けられる単色のフクロウの代わり
    private func owl() -> NSImage {
        NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1).setFill()
            rect.fill()
            return true
        }
    }

    private func render(_ image: NSImage, appearance: NSAppearance.Name) throws -> NSBitmapImageRep {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: Int(image.size.width * 2), pixelsHigh: Int(image.size.height * 2),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = image.size
        let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
        try #require(NSAppearance(named: appearance)).performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            image.draw(in: NSRect(origin: .zero, size: image.size))
            NSGraphicsContext.restoreGraphicsState()
        }
        return bitmap
    }

    /// ポイントの座標 (左下原点) の色
    private func color(_ bitmap: NSBitmapImageRep, _ x: CGFloat, _ y: CGFloat) throws -> NSColor {
        let px = Int(x * 2), py = bitmap.pixelsHigh - 1 - Int(y * 2)
        return try #require(bitmap.colorAt(x: px, y: py)?.usingColorSpace(.deviceRGB))
    }

    private func isOwl(_ c: NSColor) -> Bool { c.alphaComponent > 0.9 && c.blueComponent > 0.9 && c.redComponent < 0.1 }
    private func isClear(_ c: NSColor) -> Bool { c.alphaComponent < 0.1 }
    private func isRed(_ c: NSColor) -> Bool { c.alphaComponent > 0.9 && c.redComponent > 0.8 && c.greenComponent < 0.4 && c.blueComponent < 0.4 }
    private func brightness(_ c: NSColor) -> CGFloat { (c.redComponent + c.greenComponent + c.blueComponent) / 3 }

    @Test func 待機中はフクロウだけで動作中も同じ位置にフクロウを残す() throws {
        for state in [RecordingState.idle, .preparing, .recording, .paused, .finishing] {
            let image = StatusItem.owlStatusIcon(owl: owl(), state: state)
            #expect(image.size == StatusItem.canvasSize && !image.isTemplate)
            #expect(image.accessibilityDescription == "KIKIGAKI \(state.statusLabel)")
            let bitmap = try render(image, appearance: .aqua)
            // 左上と中央はバッジに掛からない
            #expect(isOwl(try color(bitmap, 4, 18)))
            #expect(isOwl(try color(bitmap, 11, 11)))
            // キャンバスの縁の2ptはフクロウの外
            #expect(isClear(try color(bitmap, 0.5, 11)))
            let badge = try color(bitmap, StatusItem.badgeRect.midX, StatusItem.badgeRect.midY)
            #expect(state == .idle ? isOwl(badge) : !isOwl(badge))
        }
    }

    @Test func 録音中は右下に赤い点を置きフクロウとの間を透明に抜く() throws {
        let image = StatusItem.owlStatusIcon(owl: owl(), state: .recording)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let bitmap = try render(image, appearance: appearance)
            let badge = StatusItem.badgeRect
            #expect(isRed(try color(bitmap, badge.midX, badge.midY)))
            // バッジの左の縁とフクロウの間
            #expect(isClear(try color(bitmap, badge.minX - StatusItem.badgeGap / 2, badge.midY)))
            #expect(isOwl(try color(bitmap, badge.minX - StatusItem.badgeGap - 1, badge.midY)))
        }
    }

    @Test func 一時停止中は文字色の丸から2本の棒を抜きライトとダークで色が替わる() throws {
        let image = StatusItem.owlStatusIcon(owl: owl(), state: .paused)
        let badge = StatusItem.badgeRect
        var brightnesses: [CGFloat] = []
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let bitmap = try render(image, appearance: appearance)
            // 棒の位置は透明、棒の間と外は文字色
            #expect(isClear(try color(bitmap, badge.midX - 1.45, badge.midY)))
            #expect(isClear(try color(bitmap, badge.midX + 1.45, badge.midY)))
            let gap = try color(bitmap, badge.midX, badge.midY)
            let edge = try color(bitmap, badge.minX + 1.2, badge.midY)
            #expect(gap.alphaComponent > 0.5 && edge.alphaComponent > 0.5 && !isRed(gap))
            brightnesses.append(brightness(edge))
        }
        // ライトでは暗く、ダークでは明るい
        #expect(brightnesses[0] < 0.4 && brightnesses[1] > 0.6)
    }

    @Test func 書き起こし中と仕上げ中はボタンの読み上げもツールチップと同じ状態にする() throws {
        // メニューバーへ登録しないボタンで確かめる。ディスプレイの無い環境でも走らせるため
        let button = NSStatusBarButton(frame: NSRect(origin: .zero, size: StatusItem.canvasSize))
        for (state, transcribing, reviewing, label) in [
            (RecordingState.recording, true, false, "書き起こし中"),
            (.idle, false, true, "仕上げ中"),
            (.paused, false, false, "一時停止"),
        ] {
            #expect(state.statusLabel(transcribingFile: transcribing, reviewingFile: reviewing) == label)
            StatusItem.describe(button, label: label)
            #expect(button.accessibilityLabel() == "KIKIGAKI \(label)")
            #expect(button.toolTip == "KIKIGAKI \(label)")
        }
    }

    @Test func 準備中と保存中は中を抜いた輪で示す() throws {
        for state in [RecordingState.preparing, .finishing] {
            let bitmap = try render(StatusItem.owlStatusIcon(owl: owl(), state: state), appearance: .aqua)
            let badge = StatusItem.badgeRect
            #expect(isClear(try color(bitmap, badge.midX, badge.midY)))
            let ring = try color(bitmap, badge.minX + 1.4, badge.midY)
            #expect(ring.alphaComponent > 0.5 && brightness(ring) < 0.4)
        }
    }
}
}
