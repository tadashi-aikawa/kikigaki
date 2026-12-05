import Foundation
import Testing
@testable import KikigakiCore

@Suite struct ProjectDictionaryTests {
    private let home = URL(fileURLWithPath: "/Users/tadashi")
    private func dictionary(_ pairs: [String: [String]]) throws -> ReplacementDictionary {
        try ReplacementDictionary(entries: pairs.map { .init(word: $0.key, variants: $0.value) })
    }

    @Test func 議事録から上へたどり最も近い辞書を使う() {
        let minutes = URL(fileURLWithPath: "/Users/tadashi/work/docs/projects/定例/2026-12-05.md")
        let found: Set<String> = ["/Users/tadashi/work/docs/.kikigaki/dictionary.toml",
                                  "/Users/tadashi/work/docs/projects/.kikigaki/dictionary.toml"]
        #expect(ProjectDictionary.url(minutes: minutes, home: home, exists: { found.contains($0.path) })?.path
                == "/Users/tadashi/work/docs/projects/.kikigaki/dictionary.toml")
        // 議事録と同じディレクトリも見る
        #expect(ProjectDictionary.url(minutes: minutes, home: home,
            exists: { $0.path == "/Users/tadashi/work/docs/projects/定例/.kikigaki/dictionary.toml" }) != nil)
    }

    @Test func ホームディレクトリとルートは見ない() {
        var visited: [String] = []
        let minutes = URL(fileURLWithPath: "/Users/tadashi/work/a.md")
        #expect(ProjectDictionary.url(minutes: minutes, home: home, exists: { visited.append($0.path); return true })?.path
                == "/Users/tadashi/work/.kikigaki/dictionary.toml")
        visited = []
        _ = ProjectDictionary.url(minutes: minutes, home: home, exists: { visited.append($0.path); return false })
        #expect(visited == ["/Users/tadashi/work/.kikigaki/dictionary.toml"])
        visited = []
        _ = ProjectDictionary.url(minutes: URL(fileURLWithPath: "/Volumes/share/docs/a.md"), home: home,
                                  exists: { visited.append($0.path); return false })
        #expect(visited == ["/Volumes/share/docs/.kikigaki/dictionary.toml", "/Volumes/share/.kikigaki/dictionary.toml",
                            "/Volumes/.kikigaki/dictionary.toml"])
        #expect(ProjectDictionary.url(minutes: URL(fileURLWithPath: "/Users/tadashi/a.md"), home: home, exists: { _ in true }) == nil)
    }

    @Test func 同じ聞き違いはプロジェクトの語を使い個人の辞書は無い聞き違いを補う() throws {
        let personal = try dictionary(["ジンライ": ["陣内"], "次期リリース": ["時期リリース"], "KIKIGAKI": ["聞き書き"]])
        let project = try dictionary(["陣内さん": ["陣内"], "KIKIGAKI": ["キキガキ"]])
        let layered = ProjectDictionary.layered(personal: personal, project: project)
        #expect(layered.word(for: "陣内") == "陣内さん")
        #expect(layered.word(for: "時期リリース") == "次期リリース")
        #expect(layered.entries.filter { $0.word == "KIKIGAKI" }.map(\.variants) == [["キキガキ"], ["聞き書き"]])
        #expect(layered.word(for: "聞き書き") == "KIKIGAKI" && layered.word(for: "キキガキ") == "KIKIGAKI")
        #expect(!layered.entries.contains { $0.word == "ジンライ" })
        #expect(layered.apply("陣内の時期リリース").text == "陣内さんの次期リリース")
        #expect(ProjectDictionary.layered(personal: personal, project: .empty) == personal)
        #expect(ProjectDictionary.layered(personal: .empty, project: project) == project)
    }

    @Test func 議事録が変わったときだけ探し直し読めなければ別のプロジェクトの辞書を外す() throws {
        let personalURL = URL(fileURLWithPath: "/Users/tadashi/.config/kikigaki/dictionary.toml")
        let a = URL(fileURLWithPath: "/w/a/.kikigaki/dictionary.toml"), b = URL(fileURLWithPath: "/w/b/.kikigaki/dictionary.toml")
        var files: [URL: ReplacementDictionary] = [
            personalURL: try dictionary(["次期リリース": ["時期リリース"], "個人": ["陣内"]]),
            a: try dictionary(["陣内さん": ["陣内"]]),
        ]
        var searches = 0
        var sources = ReplacementDictionarySources(
            personalURL: personalURL, home: home,
            find: { minutes, _ in searches += 1; return minutes.path.hasPrefix("/w/a/") ? a : minutes.path.hasPrefix("/w/b/") ? b : nil },
            load: { url in
                guard let dictionary = files[url] else { throw ReplacementDictionaryFile.FileError.unreadable(path: url.path) }
                return dictionary
            })
        try sources.reloadPersonal()
        #expect(sources.refreshProject(minutesPath: nil) == .unchanged)
        #expect(sources.dictionary.word(for: "陣内") == "個人")
        #expect(sources.url(for: .project) == personalURL && sources.resolved(.project) == .personal)

        #expect(sources.refreshProject(minutesPath: "/w/a/定例.md") == .changed)
        #expect(sources.dictionary.word(for: "陣内") == "陣内さん")
        #expect(sources.dictionary.word(for: "時期リリース") == "次期リリース")
        #expect(sources.url(for: .project) == a && sources.url(for: .personal) == personalURL)
        #expect(sources.shadowingWord(for: "陣内", word: "迅雷", target: .personal) == "陣内さん")
        // 同じ組は、プロジェクトの外でも使うために個人の辞書へ登録できる
        #expect(sources.shadowingWord(for: "陣内", word: "陣内さん", target: .personal) == nil)
        #expect(sources.shadowingWord(for: "陣内", word: "迅雷", target: .project) == nil)
        // 同じ議事録では探し直さない
        let count = searches
        #expect(sources.refreshProject(minutesPath: "/w/a/定例.md") == .unchanged)
        #expect(searches == count)

        // 同じファイルが読めなくなったら前の辞書のまま
        files[a] = nil
        guard case .failed(a, _) = sources.refreshProject(minutesPath: "/w/a/定例.md", force: true) else { Issue.record("failed"); return }
        #expect(sources.projectURL == a)
        // 別のプロジェクトの辞書が読めなければ、前のプロジェクトの語を外す。見つけたファイルは登録先として残す
        guard case .failed(b, _) = sources.refreshProject(minutesPath: "/w/b/定例.md") else { Issue.record("failed"); return }
        #expect(sources.projectURL == b && sources.url(for: .project) == b)
        #expect(sources.dictionary.word(for: "陣内") == "個人")

        files[a] = try dictionary(["陣内さん": ["陣内"]])
        _ = sources.refreshProject(minutesPath: "/w/a/定例.md")
        sources.replace(.project, with: try dictionary(["陣内さん": ["陣内", "仁内"]]))
        #expect(sources.dictionary.word(for: "仁内") == "陣内さん")
        #expect(sources.refreshProject(minutesPath: "/w/a/定例.md", force: true) == .changed)
        #expect(sources.dictionary.word(for: "仁内") == nil)
        #expect(sources.refreshProject(minutesPath: "/w/c.md") == .changed)
        #expect(sources.projectURL == nil)
    }

    @Test func 個人の語の表記はプロジェクトの正準等価な語にまとめない() throws {
        let personal = try dictionary(["か\u{3099}いこう": ["外交"]])
        let project = try dictionary(["がいこう": ["凱航"]])
        let layered = ProjectDictionary.layered(personal: personal, project: project)
        #expect(layered.word(for: "外交").map { Array($0.utf8) } == Array("か\u{3099}いこう".utf8))
        #expect(layered.word(for: "凱航").map { Array($0.utf8) } == Array("がいこう".utf8))
    }

    @Test func 大文字と小文字だけ違うホームディレクトリも見ない() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kikigaki-home-\(UUID().uuidString)")
        let home = root.appendingPathComponent("Home")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("work"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // 大文字と小文字を区別するボリュームでは別のディレクトリなので、この確かめは要らない
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("home").path) else { return }
        var visited: [String] = []
        _ = ProjectDictionary.url(minutes: home.appendingPathComponent("work/a.md"),
                                  home: root.appendingPathComponent("home"),
                                  exists: { visited.append($0.path); return false })
        #expect(visited == [home.appendingPathComponent("work/.kikigaki/dictionary.toml").path])
    }

    @Test func 別名のパスで指したホームディレクトリも見ない() {
        let realHome = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL
        let alias = URL(fileURLWithPath: "/System/Volumes/Data" + realHome.path)
        guard FileManager.default.fileExists(atPath: alias.path) else { return }
        var visited: [String] = []
        _ = ProjectDictionary.url(minutes: alias.appendingPathComponent("kikigaki-not-exist/a.md"), home: realHome,
                                  exists: { visited.append($0.path); return false })
        #expect(visited == [alias.appendingPathComponent("kikigaki-not-exist/.kikigaki/dictionary.toml").path])
    }

    @Test func 権限が無く確かめられない辞書は見つかったものとして親へ進まない() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kikigaki-perm-\(UUID().uuidString)")
        let locked = root.appendingPathComponent("repo/.kikigaki")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("repo/定例"), withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
            try? FileManager.default.removeItem(at: root)
        }
        #expect(!ProjectDictionary.exists(root.appendingPathComponent("repo/定例/.kikigaki/dictionary.toml")))
        #expect(ProjectDictionary.url(minutes: root.appendingPathComponent("repo/定例/a.md"), home: home)?.path
                == locked.appendingPathComponent("dictionary.toml").path)
    }

    @Test func 正準等価な同じ組は個人の辞書へも登録できる() throws {
        let personalURL = URL(fileURLWithPath: "/p/dictionary.toml"), projectURL = URL(fileURLWithPath: "/w/.kikigaki/dictionary.toml")
        let project = try dictionary(["がいこう": ["凱航"]])
        var sources = ReplacementDictionarySources(personalURL: personalURL, home: home, find: { _, _ in projectURL },
                                                   load: { $0 == projectURL ? project : .empty })
        _ = sources.refreshProject(minutesPath: "/w/a.md")
        let decomposed = "か\u{3099}いこう"
        #expect(!Array(decomposed.utf8).elementsEqual(Array("がいこう".utf8)))
        #expect(sources.shadowingWord(for: "凱航", word: decomposed, target: .personal) == nil)
        #expect(sources.shadowingWord(for: "凱航", word: "外交", target: .personal) == "がいこう")
    }

    @Test func ホームディレクトリへのシンボリックリンクから指しても見ない() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kikigaki-link-\(UUID().uuidString)")
        let realHome = root.appendingPathComponent("home")
        try FileManager.default.createDirectory(at: realHome.appendingPathComponent("work"), withIntermediateDirectories: true)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: realHome)
        defer { try? FileManager.default.removeItem(at: root) }
        var visited: [String] = []
        _ = ProjectDictionary.url(minutes: link.appendingPathComponent("work/a.md"), home: realHome,
                                  exists: { visited.append($0.path); return false })
        #expect(visited == [link.appendingPathComponent("work/.kikigaki/dictionary.toml").path])
    }

    @Test func kikigakiのリンク切れは見つかったものとして読み込みに失敗する() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kikigaki-broken-\(UUID().uuidString)")
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("定例"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: repo.appendingPathComponent(".kikigaki"),
                                                   withDestinationURL: root.appendingPathComponent("消えた共有"))
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try #require(ProjectDictionary.url(minutes: repo.appendingPathComponent("定例/a.md"), home: home))
        #expect(url.path == repo.appendingPathComponent(".kikigaki/dictionary.toml").path)
        #expect(throws: ReplacementDictionaryFile.FileError.self) { try ProjectDictionary.load(from: url) }
        // さらに上のディレクトリのリンク切れも同じ。dotfilesへのリンクの先が消えたとき
        let config = root.appendingPathComponent("config")
        try FileManager.default.createSymbolicLink(at: config, withDestinationURL: root.appendingPathComponent("消えたdotfiles"))
        let personal = config.appendingPathComponent("kikigaki/dictionary.toml")
        #expect(ProjectDictionary.exists(personal))
        #expect(throws: ReplacementDictionaryFile.FileError.brokenSymlink(path: config.path)) { try ProjectDictionary.load(from: personal) }
        // 置き場があってファイルが無いだけなら空の辞書
        let plain = root.appendingPathComponent("plain/.kikigaki")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        #expect(try ProjectDictionary.load(from: plain.appendingPathComponent("dictionary.toml")).isEmpty)
    }

    @Test func 正準等価でもバイト列の違う議事録パスへ移ったら探し直す() throws {
        let composed = "/w/がいこう/定例.md", decomposed = "/w/か\u{3099}いこう/定例.md"
        var searched: [String] = []
        let a = URL(fileURLWithPath: "/w/a/.kikigaki/dictionary.toml"), b = URL(fileURLWithPath: "/w/b/.kikigaki/dictionary.toml")
        var sources = ReplacementDictionarySources(
            personalURL: URL(fileURLWithPath: "/p/dictionary.toml"), home: home,
            // URLはパスの正規化の形を変えることがあるので、探した回数で見分ける
            find: { minutes, _ in
                searched.append(minutes.path)
                return searched.count == 1 ? a : b
            },
            load: { $0 == a ? try self.dictionary(["A": ["あ"]]) : $0 == b ? try self.dictionary(["B": ["あ"]]) : .empty })
        _ = sources.refreshProject(minutesPath: composed)
        #expect(sources.dictionary.word(for: "あ") == "A")
        #expect(sources.refreshProject(minutesPath: decomposed) == .changed)
        #expect(searched.count == 2)
        #expect(sources.dictionary.word(for: "あ") == "B" && sources.projectURL == b)
    }

    @Test func 同じファイルを別名のパスから読めなかったときは前の語を残す() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kikigaki-alias-\(UUID().uuidString)")
        let dictionaryURL = root.appendingPathComponent("repo/.kikigaki/dictionary.toml")
        try FileManager.default.createDirectory(at: dictionaryURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "[replacements]\n\"KIKIGAKI\" = [\"聞き書き\"]\n".write(to: dictionaryURL, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alias"), withDestinationURL: root.appendingPathComponent("repo"))
        defer { try? FileManager.default.removeItem(at: root) }
        var sources = ReplacementDictionarySources(personalURL: root.appendingPathComponent("personal.toml"), home: home)
        #expect(sources.refreshProject(minutesPath: root.appendingPathComponent("repo/a.md").path) == .changed)
        // 編集中で壊れたTOML
        try "[replacements\n".write(to: dictionaryURL, atomically: true, encoding: .utf8)
        guard case .failed = sources.refreshProject(minutesPath: root.appendingPathComponent("alias/a.md").path) else {
            Issue.record("failed"); return
        }
        #expect(sources.dictionary.word(for: "聞き書き") == "KIKIGAKI")
    }

    @Test func 共有ディレクトリのリンクが切れても前の語を残す() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kikigaki-share-\(UUID().uuidString)")
        let target = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target.appendingPathComponent(".kikigaki"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target.appendingPathComponent("定例"), withIntermediateDirectories: true)
        try "[replacements]\n\"KIKIGAKI\" = [\"聞き書き\"]\n".write(to: target.appendingPathComponent(".kikigaki/dictionary.toml"),
                                                               atomically: true, encoding: .utf8)
        let share = root.appendingPathComponent("共有")
        try FileManager.default.createSymbolicLink(at: share, withDestinationURL: target)
        defer { try? FileManager.default.removeItem(at: root) }
        let minutes = share.appendingPathComponent("定例/会議.md").path
        var sources = ReplacementDictionarySources(personalURL: root.appendingPathComponent("personal.toml"), home: home)
        #expect(sources.refreshProject(minutesPath: minutes) == .changed)
        let used = try #require(sources.projectURL)
        // リンク先が一時的に見えなくなり、同じ議事録のまま「設定を再読込」する
        try FileManager.default.moveItem(at: target, to: root.appendingPathComponent("moved"))
        guard case .failed = sources.refreshProject(minutesPath: minutes, force: true) else { Issue.record("failed"); return }
        #expect(sources.projectURL == used)
        #expect(sources.dictionary.word(for: "聞き書き") == "KIKIGAKI")
        // リンクが切れている間に、同じディレクトリで議事録のファイル名だけ変えても残す
        guard case .failed = sources.refreshProject(minutesPath: share.appendingPathComponent("定例/確定.md").path) else {
            Issue.record("failed"); return
        }
        #expect(sources.projectURL == used)
        #expect(sources.dictionary.word(for: "聞き書き") == "KIKIGAKI")
        // 同じリンクの下でも、別のディレクトリの議事録へ移ったら、どのプロジェクトか分からないので残さない
        guard case .failed = sources.refreshProject(minutesPath: share.appendingPathComponent("B/定例.md").path) else {
            Issue.record("failed"); return
        }
        #expect(sources.projectURL != used)
        #expect(sources.dictionary.word(for: "聞き書き") == nil)

        // リンクが切れたまま、辞書が壊れた別のプロジェクトの議事録へ移ったら、前の語も登録先も残さない
        let other = root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other.appendingPathComponent(".kikigaki"), withIntermediateDirectories: true)
        let broken = other.appendingPathComponent(".kikigaki/dictionary.toml")
        try "[replacements\n".write(to: broken, atomically: true, encoding: .utf8)
        guard case .failed = sources.refreshProject(minutesPath: other.appendingPathComponent("a.md").path) else {
            Issue.record("failed"); return
        }
        #expect(sources.projectURL?.path == broken.path)
        #expect(sources.dictionary.word(for: "聞き書き") == nil)
    }

    @Test func 個人の辞書と同じファイルはプロジェクトの辞書として持たない() throws {
        let personalURL = URL(fileURLWithPath: "/w/a/.kikigaki/dictionary.toml")
        var sources = ReplacementDictionarySources(personalURL: personalURL, home: home,
                                                   find: { _, _ in personalURL }, load: { _ in .empty })
        #expect(sources.refreshProject(minutesPath: "/w/a/定例.md") == .unchanged)
        #expect(sources.projectURL == nil)
    }

    @Test func 正準等価な聞き違いもプロジェクトを優先する() throws {
        let personal = try dictionary(["個人": ["か\u{3099}いこう"]])
        let project = try dictionary(["プロジェクト": ["がいこう"]])
        let layered = ProjectDictionary.layered(personal: personal, project: project)
        #expect(layered.word(for: "がいこう") == "プロジェクト")
        #expect(layered.entries.count == 1)
    }
}
