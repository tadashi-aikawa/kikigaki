import AppKit
import KikigakiCore

/// 書き起こしウィンドウの「辞書に登録…」。選んだ文字を聞き違いに入れ、正しい語を打って辞書ファイルへ足す。
/// 仕様は docs/replacement-dictionary.md
extension TranscriptWindowController {
    func showReplacementRegistration(variant: String) {
        guard let window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "辞書に登録"
        alert.informativeText = "書き起こしの「聞き違い」を「正しい語」へ置き換えます。普通の語まで置き換わらないよう、聞き違いは前後の文字ごと長めに選びます。"
        let variantField = NSTextField(string: variant)
        variantField.placeholderString = "聞き違い"
        let wordField = NSComboBox()
        wordField.addItems(withObjectValues: dictionaryWords)
        wordField.completes = true
        wordField.placeholderString = "正しい語"
        wordField.numberOfVisibleItems = 8
        let grid = NSGridView(views: [
            [Washi.label("聞き違い", size: 13), variantField],
            [Washi.label("正しい語", size: 13), wordField],
        ])
        grid.rowSpacing = 8
        grid.columnSpacing = 8
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.frame = NSRect(x: 0, y: 0, width: 320, height: 56)
        variantField.widthAnchor.constraint(equalToConstant: 240).isActive = true
        wordField.widthAnchor.constraint(equalToConstant: 240).isActive = true
        alert.accessoryView = grid
        alert.addButton(withTitle: "登録")
        alert.addButton(withTitle: "キャンセル")
        alert.window.initialFirstResponder = variant.isEmpty ? variantField : wordField
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            let variant = variantField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let word = wordField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !variant.isEmpty, !word.isEmpty else {
                self?.showRegistrationError("聞き違いと正しい語の両方を入れてください")
                return
            }
            do { try self?.onRegisterReplacement?(variant, word) }
            catch { self?.showRegistrationError(String(describing: error)) }
        }
    }

    private func showRegistrationError(_ detail: String) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "辞書に登録できません"
        alert.informativeText = detail
        alert.alertStyle = .warning
        // 前のシートが閉じ切ってから出す。閉じる途中のシートには重ねられない
        DispatchQueue.main.async { alert.beginSheetModal(for: window) }
    }
}
