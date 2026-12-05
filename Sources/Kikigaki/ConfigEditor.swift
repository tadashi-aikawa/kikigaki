import AppKit
import KikigakiCore

/// メニューの「設定ファイルを開く」。JINRAIの `ConfigLoader.openInEditor()` と同じ挙動
@MainActor
enum ConfigEditor {
    /// 設定ファイルをエディタで開く。無ければ雛形を作る。
    /// .toml を開くアプリが無いか開けなければテキストエディットで開く
    static func open(_ url: URL) {
        open(url, title: "設定ファイルを開けません", ensure: ConfigLoader.ensureFileExists(at:))
    }

    /// 「辞書ファイルを開く」。無ければ辞書の雛形を作る。仕様は docs/replacement-dictionary.md
    static func openDictionary(_ url: URL) {
        open(url, title: "辞書ファイルを開けません", ensure: ReplacementDictionaryFile.ensureFileExists(at:))
    }

    private static func open(_ url: URL, title: String, ensure: (URL) throws -> Void) {
        do {
            try ensure(url)
        } catch {
            showOpenError(title, error.localizedDescription)
            return
        }
        if NSWorkspace.shared.urlForApplication(toOpen: url) != nil, NSWorkspace.shared.open(url) {
            return
        }
        guard
            let textEdit = NSWorkspace.shared.urlForApplication(
                withBundleIdentifier: "com.apple.TextEdit")
        else {
            showOpenError(title, url.path)
            return
        }
        NSWorkspace.shared.open(
            [url], withApplicationAt: textEdit, configuration: NSWorkspace.OpenConfiguration()
        ) { _, error in
            guard let error else { return }
            Task { @MainActor in showOpenError(title, "\(error.localizedDescription)\n\n\(url.path)") }
        }
    }

    private static func showOpenError(_ title: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.alertStyle = .warning
        alert.runModal()
    }
}
