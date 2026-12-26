import AppKit
import KikigakiCore

/// 書き起こしウィンドウの「辞書に登録…」。選んだ文字を聞き違いに入れ、正しい語を打って辞書ファイルへ足す。
/// 仕様は docs/replacement-dictionary.md
extension TranscriptWindowController {
    func showReplacementRegistration(variant: String) {
        showReplacementRegistration(.init(misheard: variant, correct: "")) { [weak self] pair, target, projectURL in
            try self?.onRegisterReplacement?(pair.misheard, pair.correct, target, projectURL)
        }
    }

    /// AIの提案の「語を打ち直して登録…」。選んでいる部分を入れて開き、登録したら提案も登録として決める
    func showReplacementRegistration(retyping pair: ReplacementPair, of suggestion: AIReplacementSuggestion) {
        let eventID = suggestion.event.eventID
        showReplacementRegistration(pair) { [weak self] pair, target, projectURL in
            try self?.onRegisterSuggestion?(eventID, pair, target, projectURL)
        }
    }

    private func showReplacementRegistration(_ initial: ReplacementPair,
                                             register: @escaping (ReplacementPair, ReplacementDictionaryTarget, URL?) throws -> Void) {
        guard let window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "辞書に登録"
        alert.informativeText = "書き起こしの「聞き違い」を「正しい語」へ置き換えます。普通の語まで置き換わらないよう、聞き違いは前後の文字ごと長めに選びます。"
        let form = ReplacementRegistrationForm(variant: initial.misheard, word: initial.correct,
                                               words: dictionaryWords, projectURL: projectDictionaryURL)
        alert.accessoryView = form.grid
        alert.addButton(withTitle: "登録")
        alert.addButton(withTitle: "キャンセル")
        alert.window.initialFirstResponder = initial.misheard.isEmpty ? form.variantField : form.wordField
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            let variant = form.variantField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let word = form.wordField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !variant.isEmpty, !word.isEmpty else {
                self?.showRegistrationError("聞き違いと正しい語の両方を入れてください")
                return
            }
            do { try register(.init(misheard: variant, correct: word), form.target, form.projectURL) }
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

/// 「辞書に登録…」のシートの入力欄。
/// 表示中の会議にプロジェクトの辞書があるときだけ「登録先」を出し、プロジェクトの辞書を既定にする。
/// 仕様は docs/replacement-dictionary.md の「プロジェクトの辞書」
final class ReplacementRegistrationForm {
    let variantField: NSTextField
    let wordField = NSComboBox()
    let targetPopup: NSPopUpButton?
    let grid: NSGridView
    /// シートを開いたときのプロジェクトの辞書
    let projectURL: URL?

    init(variant: String, word: String = "", words: [String], projectURL: URL?) {
        self.projectURL = projectURL
        variantField = NSTextField(string: variant)
        wordField.stringValue = word
        variantField.placeholderString = "聞き違い"
        wordField.addItems(withObjectValues: words)
        wordField.completes = true
        wordField.placeholderString = "正しい語"
        wordField.numberOfVisibleItems = 8
        var rows: [[NSView]] = [
            [Washi.label("聞き違い", size: 13), variantField],
            [Washi.label("正しい語", size: 13), wordField],
        ]
        if let projectURL {
            let popup = NSPopUpButton(frame: .zero, pullsDown: false)
            popup.addItems(withTitles: ["プロジェクト(\(Self.projectName(projectURL)))", "個人"])
            popup.item(at: 0)?.toolTip = projectURL.path
            popup.selectItem(at: 0)
            popup.setAccessibilityLabel("登録先")
            rows.append([Washi.label("登録先", size: 13), popup])
            targetPopup = popup
        } else {
            targetPopup = nil
        }
        grid = NSGridView(views: rows)
        grid.rowSpacing = 8
        grid.columnSpacing = 8
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.frame = NSRect(x: 0, y: 0, width: 320, height: rows.count == 3 ? 88 : 56)
        variantField.widthAnchor.constraint(equalToConstant: 240).isActive = true
        wordField.widthAnchor.constraint(equalToConstant: 240).isActive = true
    }

    var target: ReplacementDictionaryTarget {
        guard let targetPopup else { return .personal }
        return targetPopup.indexOfSelectedItem == 1 ? .personal : .project
    }

    /// `.kikigaki` を置いたディレクトリの名前。どのプロジェクトの辞書へ書くかを見分ける
    static func projectName(_ url: URL) -> String {
        url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
    }
}

enum ReplacementRegistrationError: Error, CustomStringConvertible {
    case shadowedByProject(variant: String, word: String)
    case projectChanged
    case suggestionUnavailable

    var description: String {
        switch self {
        case .suggestionUnavailable:
            return "シートを開いた後に、この提案は決定済みになったか、表示中の会議から外れました。辞書には書いていません"
        case .projectChanged:
            return "シートを開いた後に議事録が変わり、登録先のプロジェクトの辞書が変わりました。もう一度「辞書に登録…」を開いてください"
        case let .shadowedByProject(variant, word):
            return "「\(variant)」はプロジェクトの辞書で「\(word)」の聞き違いとして登録済みです。プロジェクトの辞書が優先されるので、個人の辞書に足しても置き換わりません"
        }
    }
}
