---
title: 設定リファレンス
description: config.toml に書ける設定と、画面で選ぶもの
---

保存先やAIエージェント(Claude Code か Codex のCLI)への頼み方を、`~/.config/kikigaki/config.toml` で決められます。
書けるすべてのキーと、既定値・設定例をまとめます。

## 設定ファイルの基本

- 書式はTOMLです
- どのキーも省略できます
    - 動き: 省略したキーは既定値になります
- ファイルが無くても起動します
- メニューバーのメニューの「設定ファイルを開く」で開きます
    - 動き: ファイルが無ければ、補完用の1行を先頭に入れた雛形を作ってから開きます。雛形の項目はすべてコメントで、そのままなら既定値と同じです
    - 例外: 設定ファイルがシンボリックリンクで、リンク先が無いときは作らずに知らせます
- 書き換えたら、メニューバーのメニューの「設定を再読込」で読み直します
    - 反映: AIエージェントの設定と共通の `autoSendPhrases`・`sendFinal` は会議の開始時に決まります。次の会議から効きます
- 書式や値が正しくないと、読み直しを止めて理由を表示します
- 開始シートや画面で決めた値は、設定ファイルへ書き戻しません
- 表のキー名の下の「v0.23.0 から」は、そのキーをこのページの書き方で使える最初のバージョンです
    - 例: `alwaysPrompt` は、v0.14.0 までは `prompt` という名前でした。v0.14.0 で `alwaysPrompt` と書いても効きません

## エディタでキーを補完する

1. エディタでTaploのTOML言語サーバーを有効にします
    - 例: VS Codeでは「Even Better TOML」拡張を入れます
2. `~/.config/kikigaki/config.toml` の先頭に次の1行を加えます

```toml
#:schema /Applications/KIKIGAKI.app/Contents/Resources/config.schema.json
```

- Homebrewで通常の場所に入れた場合は、このパスをそのまま使えます
- アプリを別の場所に置いた場合は、`KIKIGAKI.app` までの部分を実際の絶対パスへ書き換えます
- キーの補完と説明が表示されます
- 綴りの誤り・値の範囲外・廃止したキーを指摘します
    - 補足: 未知のキーはアプリでは無視されますが、エディタでは入力ミスとして指摘します
- 名前の重複など、設定全体の検証は「設定を再読込」で確認できます
- 次の条件も「設定を再読込」で検証します
    - CLIに応じた推論の強さ
    - 追加引数の許可リストと値の組合せ
    - アバターURLのスキームとホスト
    - 宛名が「へ」だけでないこと
    - 自動送信を開始するための初期プロンプト

## 設定例

```toml
#:schema /Applications/KIKIGAKI.app/Contents/Resources/config.schema.json
# Markdown (と録音WAV) の保存先。既定: ~/Documents/KIKIGAKI
outputDir = "~/Documents/KIKIGAKI"
# 録音WAVを Markdown と並べて残すか。既定: false
saveRecording = false
# 発話ごとの音量と除外候補を表示・保存する診断表示。既定: false
measureAudioLevels = false
# 話者名の候補に使う、議事録の先頭の参加者のキー。既定: participants
participantsKey = "participants"
# 録音停止時に最後の1回を送るか。既定: true
sendFinal = true
# 声で会議の手動宛先へ送信する合図。省略時も有効。[]で無効
autoSendPhrases = ["アバンティ", "アヴァンティ"]
# どのアプリを使っていても、会議の手動宛先へ送るキー。既定: 未割り当て
manualSendHotkey = "cmd+shift+space"
# どのアプリを使っていても、画面の記録を止める・始めるキー。既定: 未割り当て
screenCaptureHotkey = "ctrl+alt+cmd+s"
# どのアプリを使っていても、記録中の画面をいま撮るキー。既定: 未割り当て
screenCaptureNowHotkey = "ctrl+alt+cmd+p"
# どのアプリを使っていても、書き起こしウィンドウを最前面に固定・解除するキー。既定: 未割り当て
pinWindowHotkey = "ctrl+alt+cmd+t"
# 録音中にMarkdownへ途中の記録を書く間隔(秒)。既定: 60
autoSaveIntervalSeconds = 60

# 話者名の候補とアバター
[[speakers]]
name = "田中"
avatar = "~/Pictures/avatars/tanaka.png"

[[speakers]]
name = "迅雷"
avatar = "https://example.com/jinrai.webp"

# AIエージェントの参加を有効にする。書かなければ無効。1つ目が既定
[[ai]]
name = "議事録"           # 省略時は address から導く名前。重複は不可
cli = "codex"
address = "迅雷へ"
avatar = "~/Pictures/jinrai.png" # 省略時は紫のイニシャル。http/httpsのURLも使える
effort = "high"           # 推論の強さ
notifySound = false       # 返事が届いたときの通知音。省略時は人が待つ返事だけ鳴る
notifyBanner = false      # 返事が届いたときのOS通知。省略時は人が待つ返事だけ出る
cwd = "~/work/minutes"    # 起動時の作業ディレクトリ。省略時は固定の既定
autoStart = true          # 録音開始シートの自動送信の既定にする。全体で1つまで
# 手動・自動実行シートと録音開始シートのプロンプト初期値
initialPrompt = "会議の決定事項と担当・期限をMarkdown議事録へ更新してください"
autoIntervalMinutes = 3   # 1〜120分
autoSendPhrases = ["最新に更新してください"] # この手動宛先で使う合図

[[ai]]
name = "相談"
cli = "claude"
effort = "max"
address = "ネオへ"
autoSendPhrases = ["アバンティ", "アヴァンティ"]
```

## 共通のキー

| キー | 既定 | 説明 |
| --- | --- | --- |
| `outputDir`<span class="since">v0.1.0 から</span> | `~/Documents/KIKIGAKI` | Markdownと録音WAVの保存先。絶対パスか `~` から始まるパスで書く。相対パスと空文字は設定エラー。`/` で区切った要素がちょうど `..` のときも設定エラー。要素がちょうど `.` のときと、重なった `/`、末尾の `/` は取り除いて読む。`a..b` や `...` のように名前に含まれるドットはそのまま使える |
| `saveRecording`<span class="since">v0.1.0 から</span> | `false` | `true` で、録音WAVをMarkdownと同じ名前で並べて残す。停止後に発言ごとの音声を聞ける |
| `measureAudioLevels`<span class="since">v0.6.0 から</span> | `false` | `true` で、発話ごとの音量と小音量の候補を画面に出し、`.levels.json` とMarkdown末尾の表に残す。音量を調べるための表示。次の会議から効く |
| `participantsKey`<span class="since">v0.14.0 から</span> | `participants` | 話者名の候補に「参加者」として出す名前を、議事録の先頭のどのキーから読むか。`attendees` などに変えられる。空白・`:`・`#`・`,`・引用符・括弧を含む名前、空文字、`-` で始まる名前は設定エラー |
| `sendFinal`<span class="since">v0.28.0 から</span> | `true` | 自動送信の「録音停止時に最後の1回を送る」の共通の初期値。すべてのテーブルより前に書く |
| `autoSendPhrases`<span class="since">v0.15.0 から</span> | `["アバンティ", "アヴァンティ"]` | プロファイルで合図を指定しない場合に使う共通の合図。`[]` で無効。文字列の配列で最大20個、1個64文字まで。空白や記号を除き、かなを揃えた後の空と重複は設定エラー。次の会議から効く |
| `manualSendHotkey`<span class="since">v0.16.0 から</span> | 未割り当て | ほかのアプリを使っている間も、会議の手動宛先へ下書きを送るキー。`"cmd+shift+space"` のように `+` でつなぐ。修飾は `ctrl` `alt` `shift` `cmd`。`ctrl` `alt` `cmd` のどれかが要り、F1〜F20だけは単独で使える。キーは英数字・`space`・`enter`・`tab`・`escape`・`f1`〜`f20`。空文字は未割り当て。「設定を再読込」ですぐ効く。使い方は [グローバルキーで送る](../ai-participant/#グローバルキーで送る) |
| `screenCaptureHotkey`<span class="since">v0.23.0 から</span> | 未割り当て | ほかのアプリを使っている間も、録音中・一時停止中の画面の記録を止める・始めるキー。書き方は `manualSendHotkey` と同じ。ほかのグローバルキーと同じキーは設定エラー。「設定を再読込」ですぐ効く。使い方は [キーで止める・始める](../recording/#キーで止める始める) |
| `screenCaptureNowHotkey`<span class="since">v0.25.0 から</span> | 未割り当て | ほかのアプリを使っている間も、録音中に記録している画面を1枚撮るキー。ヘッダーの画面のアイコンのメニューの「いま撮る」と同じ。書き方は `manualSendHotkey` と同じ。ほかのグローバルキーと同じキーは設定エラー。「設定を再読込」ですぐ効く。使い方は [キーでいま撮る](../recording/#キーでいま撮る) |
| `pinWindowHotkey`<span class="since">v0.25.0 から</span> | 未割り当て | ほかのアプリを使っている間も、書き起こしウィンドウを最前面に固定・解除するキー。フッターのピンボタンと同じ。録音していなくても効く。書き方は `manualSendHotkey` と同じ。ほかのグローバルキーと同じキーは設定エラー。「設定を再読込」ですぐ効く。使い方は [最前面に固定する](../recording/#最前面に固定する) |
| `autoSaveIntervalSeconds`<span class="since">v0.18.0 から</span> | `60` | 録音中に、会議のMarkdownへ途中の記録を書く間隔 (秒)。10〜3600の整数で書く。範囲外は設定エラー。次の会議から効く。詳細は [録音中の途中保存](../recording/#録音中の途中保存) |

- `measureAudioLevels` は、小さな声を除外する設定とは別です
- `outputDir` は、AIエージェントの参加でCodexに書き込みを許可する場所でもあります
    - 詳細: [データの行き先](../data/)
- 保存されるファイルの名前と中身は [録音と書き起こし](../recording/) を参照してください

## 話者の候補 `[[speakers]]`

話者名をクリックしたときに出す候補とアバターです。
1人ごとに `[[speakers]]` を1つ書きます。

| キー | 既定 | 説明 |
| --- | --- | --- |
| `name`<span class="since">v0.1.0 から</span> | なし | 話者名。空と重複は設定エラー |
| `avatar`<span class="since">v0.1.0 から</span> | なし | 省略可。画像のローカルパスか、HTTP・HTTPSの画像URL。`~/` から始まるパスも使える |

```toml
[[speakers]]
name = "田中"
avatar = "~/Pictures/avatars/tanaka.png"
```

- 画像を読み込めないときは、話者の色の上に名前の頭文字が出ます
- URLの画像は `~/Library/Caches/kikigaki/avatars/` に保存します
- アバター画像は1枚10MiB、全フレーム合計4,000万画素までです
    - 対象: ローカルの画像とURLの画像に共通です
    - 失敗時: 読めない画像は保存せず、名前の頭文字を表示します
- URL画像の読み込み失敗の記録には、接続方法・サーバー名・画像のパスだけを残します
- 候補の変更も「設定を再読込」で反映します

## AIエージェントの参加 `[[ai]]`

`[[ai]]` を書くと、[herdr](https://herdr.dev/) の専用ペインでAIエージェントが会議に参加します。
書かなければAIエージェントの機能は無効です。
複数書くと、送信ごとに宛先を選べます。1つ目が既定です。

使い方は [AIエージェントを会議に参加させる](../ai-participant/) を参照してください。

### 宛先と起動

| キー | 既定 | 説明 |
| --- | --- | --- |
| `name`<span class="since">v0.4.0 から</span> | `address` から決まる名前 | 宛先の表示名。重複は設定エラー。自分で書く場合は64バイトまで |
| `cli`<span class="since">v0.4.0 から</span> | `codex` | `codex` か `claude` |
| `command`<span class="since">v0.4.0 から</span> | 自動で探す | CLIの絶対パス。見つからないときだけ書く |
| `herdrCommand`<span class="since">v0.4.0 から</span> | 自動で探す | herdrの絶対パス。全宛先で共通。2つ目以降は省略でき、先頭の値を引き継ぐ。先頭と違う値を書くと設定エラー |
| `model`<span class="since">v0.4.0 から</span> | CLIの既定 | モデル名 |
| `effort`<span class="since">v0.4.0 から</span> | CLIの既定 | 推論の強さ。値は下記 |
| `address`<span class="since">v0.4.0 から</span> | `迅雷へ` | 宛名。末尾の「へ」を除いた部分が会議でのAIエージェントの名前になる |
| `avatar`<span class="since">v0.4.0 から</span> | 紫のイニシャル | AIエージェントの返事の行と、アラートのパネルに出す画像。`[[speakers]]` と同じくローカルパスかHTTP・HTTPSのURL |
| `cwd`<span class="since">v0.4.0 から</span> | `~/Library/Application Support/KIKIGAKI/ai-work/` | AIエージェントを起動する作業ディレクトリ。絶対パスか `~/` から始まるパスで、存在するディレクトリを書く |
| `extraArgs`<span class="since">v0.4.0 から</span> | 空 | CLIへの追加の引数。使える指定は下記 |

### 送信

| キー | 既定 | 説明 |
| --- | --- | --- |
| `alwaysPrompt`<span class="since">v0.15.0 から</span> | 空 | すべての送信の末尾に「追加プロンプト」として付く補助指示。32 KiBまで |
| `allowWork`<span class="since">v0.4.0 から</span> | `true` | 送信シートの「作業を許可する」の初期値 |
| `identifySpeakers`<span class="since">v0.14.0 から</span> | `false` | `true` で、会話を送るときにAIへ話者名の割当も頼む。名乗りなどの根拠がある名前だけを付ける |
| `suggestReplacements`<span class="since">v0.27.0 から</span> | `false` | `true` で、会話を送るときにAIへ置換辞書の提案も頼む。提案はその会議にだけ効き、書き起こしウィンドウで「登録」したものだけを `dictionary.toml` へ書く |
| `notifySound`<span class="since">v0.4.0 から</span> | 人が待つ返事だけ | この宛先から返事が届いたときに通知音を鳴らす。省略時は、手動の依頼への返事と確認質問で鳴らし、自動送信への通常の返事では鳴らさない。`true` か `false` を書くと、手動・自動送信を問わずその値に従う。詳しくは [返事が届いたら音と通知で知らせる](../ai-participant/#返事が届いたら音と通知で知らせる)。[アラート](../ai-participant/#アラートを受け取る) のパネルが出たときの音もこの値に従い、省略時は鳴らす |
| `notifyBanner`<span class="since">v0.16.0 から</span> | 人が待つ返事だけ | この宛先から返事が届いたときにOSの通知を出す。本文は返事の冒頭。省略時と書いたときの効き方は `notifySound` と同じ |

### 送信キー `[aiSubmitKeys]`

Claude CodeやCodexの送信キーをEnter以外に変えているときだけ書きます。
宛先の `[[ai]]` ではなく、CLIごとに書きます。同じCLIの宛先すべてに効きます。

```toml
[aiSubmitKeys]
codex = ["ctrl+enter"]
claude = ["ctrl+x", "ctrl+s"]
```

| キー | 既定 | 説明 |
| --- | --- | --- |
| `codex`<span class="since">v0.23.0 から</span> | Enterだけで送信 | Codexの送信キー。KIKIGAKIは本文の後にEnterを送り、続けてこのキーを送る |
| `claude`<span class="since">v0.23.0 から</span> | Enterだけで送信 | Claude Codeの送信キー。効き方は `codex` と同じ |

- 1打鍵を1つの文字列で書き、2打鍵の組は `["ctrl+x", "ctrl+s"]` のように並べます。4打鍵まで
- 修飾キーは `ctrl` `shift` `alt` `cmd` を `+` でつなぎます。キーは `enter` `space` `tab` `esc` `backspace` `up` `down` `left` `right` `f1`〜`f20`、または英数字・記号の1文字です
- 空の配列と書き方の誤りは設定エラーになります。次の会議から効きます
- 本文の末尾には改行が1つ付いて届きます

:::caution
`cmd` を使う組は、多くの端末でAIエージェントまで届きません。Claude Codeでは、どの端末でも届く `ctrl+x ctrl+s` を使えます。
:::

### 自動送信

| キー | 既定 | 説明 |
| --- | --- | --- |
| `autoStart`<span class="since">v0.4.0 から</span> | `false` | `true` で、録音開始シートの自動送信の宛先の既定にする。全宛先で1つまで。`board` の無い宛先では `initialPrompt` が必要 |
| `initialPrompt`<span class="since">v0.15.0 から</span> | 空 | 手動・自動実行シートと録音開始シートのプロンプトの初期値。32 KiBまで |
| `autoIntervalMinutes`<span class="since">v0.4.0 から</span> | `3` | 自動送信の間隔。1〜120分。シートの選択肢に無い値も、その値で選べるようになる |
| `sendFinal`<span class="since">v0.28.0 から</span> | 共通の設定を使う | この宛先の「録音停止時に最後の1回を送る」の初期値。`false` で録音中だけ自動送信する。シートでの変更はその会議だけに効く |

### 声の合図

| キー | 既定 | 説明 |
| --- | --- | --- |
| `autoSendPhrases`<span class="since">v0.16.0 から</span> | 共通の合図を使う | このプロファイルが手動宛先の間に使う合図。指定すると共通の合図を置き換える。`[]` で無効。最大20個、1個64文字まで。文字列以外、かなや空白・記号を揃えた後の空と重複は設定エラー |

### ボード

| キー | 既定 | 説明 |
| --- | --- | --- |
| `board`<span class="since">v0.9.0 から</span> | なし | ボードとして自動送信で更新する見出し。`## ボード` のような1行のMarkdown見出し。複数の宛先で同じ見出しを使える |
| `boardPrompt`<span class="since">v0.9.0 から</span> | 内蔵 | ボードのプロンプトを全文差し替える。`board` があるときだけ書ける |
| `boardLocation`<span class="since">v0.9.0 から</span> | なし | 議事録のパスが無いときの書き先をAIエージェントに伝える。`board` があるときだけ書ける。`${...}` や `~` はAIエージェントが解釈する |

ボードの使い方は [議事録とボード](../minutes-and-board/) を参照してください。

`boardLocation` の変数は、KIKIGAKIでは展開しません。

### `effort` の値

| `cli` | 書ける値 | CLIへの渡し方 |
| --- | --- | --- |
| `codex` | `none` `minimal` `low` `medium` `high` `xhigh` `max` `ultra` | `-c model_reasoning_effort="<値>"` |
| `claude` | `low` `medium` `high` `xhigh` `max` | `--effort <値>` |

- 使える値はモデルによります
    - 例外: CLIが受け付けないと、起動に失敗したことを表示します
- 推論の強さは `effort` に書いてください
    - 制約: `extraArgs` に書くと設定エラーです

### `extraArgs` で使える指定

`extraArgs` は文字列の配列で書きます。シェルの文字列ではありません。

```toml
extraArgs = ["--search", "--add-dir", "/Users/you/work/shared"]
```

| `cli` | 値なしの指定 | 決まった値だけを受け付ける指定 | 絶対パスを1つ受け付ける指定 |
| --- | --- | --- | --- |
| `codex` | `--search` `--no-alt-screen` `--strict-config` | `--sandbox` / `-s`: `read-only` `workspace-write` `danger-full-access`<br />`--ask-for-approval` / `-a`: `on-request` `never` | `--add-dir` |
| `claude` | `--verbose` | `--permission-mode`: `default` `manual` `acceptEdits` `plan` `auto` `dontAsk` | `--add-dir` |

- `--key=value` の形でも書けます
- 表に無い指定は設定エラーです
    - 対象: 起動時のプロンプト、サブコマンド、短い指定の連結、Codexの `-c` と `--config` も受け付けません
- 権限モードは、自分で書いたときだけ渡します
    - 動き: KIKIGAKIが自分で足すことはありません

### CLIとherdrの探し方

`command` と `herdrCommand` を省略すると、PATHのほかに次の場所を順に探します。

1. `~/.local/bin`
2. `~/.local/share/mise/shims`
3. `/opt/homebrew/bin`
4. `/usr/local/bin`

Finderなどから起動したKIKIGAKIでは、普段のシェルのPATHが使えません。
見つからないときは、絶対パスを書いてください。
herdrが見つからない間も、「会話をコピー」は使えます。

## 廃止したキー

設定ファイルに残っていると、次のように扱います。

| キー | 扱い |
| --- | --- |
| 単数の `[ai]` | 設定エラー。`[[ai]]` と書き直す |
| `[[ai]]` の `prompt` | 設定エラー。値はそのまま、キー名を `alwaysPrompt` へ書き直す |
| `[[ai]]` の `autoPrompt` | 設定エラー。値はそのまま、キー名を `initialPrompt` へ書き直す |
| `[[ai]]` の `attach` と `displayAgent` | 設定エラー。起動中のherdrのペインへつなぐ機能は無くなった。KIKIGAKIが自分でAIエージェントを起動する |

「準備済みAIセッション」の機能も無くなりました。
以前の `~/Library/Application Support/KIKIGAKI/ai-prepared.json` と準備用の置き場は残ります。
KIKIGAKIは読みません。

不要なら、手で消してください。

単数の `[ai]` は、次のように `[[ai]]` へ書き直します。

```toml
# 以前の書き方。設定エラーになる
[ai]
cli = "codex"

# いまの書き方
[[ai]]
cli = "codex"
```

## 置換辞書 `dictionary.toml`

聞き違いを正しい語へ置き換える辞書は、設定ファイルと別のファイルです。
書き起こしウィンドウの「辞書に登録…」がこのファイルへ書き足すため、分けています。
使い方は [録音と書き起こし](../recording/#聞き違いを辞書で直す) を見てください。

```toml
[replacements]
"KIKIGAKI" = ["聞き書き", "聞書き", "キキガキ"]
"ハッシュマップ" = ["ハッシュアップ"]
"次期リリース" = ["時期リリース"]
```

- 置き場: 設定ファイルの隣です。既定では `~/.config/kikigaki/dictionary.toml` です
- 書き方: `[replacements]` の表に、`"正しい語" = ["聞き違い", …]` の形で書きます
    - 日本語の語は `"` で囲みます。TOMLでは囲まない日本語のキーを書けません
- 開く: メニューバーのメニューの「辞書ファイルを開く」で開きます
    - 動き: ファイルが無ければ、使い方のコメントと空の `[replacements]` だけの雛形を作ってから開きます
    - 例外: 辞書ファイルがシンボリックリンクで、リンク先が無いときは作らずに知らせます
- 読み直し: 手で書き換えたら、メニューバーのメニューの「設定を再読込」で読み直します。録音中の会議にもすぐ効きます
    - 「設定を再読込」は、設定ファイルが読めなくても辞書を読み直します
- 照合: 文字の並びがそのまま一致したところを置き換えます。大文字と小文字は区別します
    - 同じ文字を、1文字で表した形と組み合わせで表した形は一致します。たとえば「が」は、「か」と濁点を組み合わせた「が」にも一致します
    - 同じ場所で複数の聞き違いが一致したら、長い方を使います
    - 置き換えた結果を、さらに置き換えることはしません
- 読めないとき: 次のどれかに当たると、理由を表示して前の辞書のまま続けます
    - `[replacements]` の外に値や表がある
    - 正しい語か聞き違いが空、または改行・タブなどの制御文字を含む
    - 聞き違いが正しい語と同じ
    - 同じ聞き違いを2つの正しい語に書いた
    - 辞書ファイルがシンボリックリンクで、リンク先が無い
- 「辞書に登録…」の書き足し: 書いたコメントと並びは残し、その語の1行だけを変えます
    - 例外: 聞き違いの一覧を複数行に分けて書いた語には書き足せません。辞書ファイルを開いて手で足してください
    - シンボリックリンクなら、リンク先のファイルへ書きます

### プロジェクトの辞書

プロジェクトの用語や人の名前は、議事録と同じリポジトリに置いた辞書でチームと共有できます。

```
docs/                       ← ドキュメントのリポジトリ
├── .kikigaki/
│   └── dictionary.toml     ← プロジェクトの辞書
└── 定例/
    └── 2026-12-05.md       ← 会議の議事録
```

- 置き場: 議事録のあるディレクトリか、その親のディレクトリの `.kikigaki/dictionary.toml` です。書き方は上の辞書と同じです
- 見つけ方: 表示中の会議の議事録から親へたどり、最も近い1つだけを使います。設定は要りません
    - 議事録を決めていない会議では使いません
    - ホームディレクトリとルートの `.kikigaki/` は見ません
- 重ね方: 自分の辞書 `~/.config/kikigaki/dictionary.toml` に重ねて使います。同じ聞き違いは、プロジェクトの辞書の語で置き換えます
- 登録先: プロジェクトの辞書があるとき、「辞書に登録…」では「登録先」で「プロジェクト」か「個人」を選べます。既定は「プロジェクト」です。AIエージェントの提案の「登録」は、プロジェクトの辞書へ書きます
- 読み直し: 議事録が変わると探し直します。会議の途中で作ったり手で直したりしたら、「設定を再読込」で読み直します

:::note
「個人」を選んでも、プロジェクトの辞書に同じ聞き違いが別の語であると登録できません。プロジェクトの語が優先されて効かないためです。
プロジェクトの辞書が読めないときは、理由を表示します。
直前まで使っていた辞書を読み直して失敗したときは、前に読めた語のまま続けます。
別の辞書へ切り替えるときに読めなかったときは、そのプロジェクトの語は使わず、そのプロジェクトの辞書への登録もできません。議事録を変えたときも、「設定を再読込」で議事録により近い辞書が見つかったときも、前に使ったことのあるプロジェクトへ戻ったときも同じです。辞書を直して「設定を再読込」で読み直してください。
:::

## 設定ファイルで決めないもの

会議ごとに変える値や、画面で操作する値は、設定ファイルには書きません。

| 値 | 決める場所 |
| --- | --- |
| システム音声の取り込み | 録音開始シート |
| 話者判別の有効・無効 | 録音開始シート。前回の選択を覚える |
| 画面を記録するディスプレイ | 録音開始シート。前回選んだディスプレイを覚える |
| 小さな声の除外のオン・オフとしきい値 | 録音開始シートと、ウィンドウ上部の人型のボタン |
| 話者名の変更と話者の統合 | 書き起こしウィンドウ |
| 会議ごとの議事録と自動送信 | 録音開始シート |
| 置換辞書 | 別のファイル `dictionary.toml` と、書き起こしウィンドウの「辞書に登録…」 |
