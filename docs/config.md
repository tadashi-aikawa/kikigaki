# 設定リファレンス

`~/.config/kikigaki/config.toml` (TOML) の全キーを1か所で引けるようにする。トップレベルのキーはすべて省略可で、省略時は既定値。ファイルが無くても起動する。

- 開く: メニューバーのフクロウの「設定ファイルを開く」。「設定を再読込」の直上に置く。JINRAIの `openInEditor()` と同じ挙動
    - 開くパス: いま読んでいる設定ファイル。起動引数 `--config <path>` で差し替えていればそのパス
    - 無ければ親ディレクトリを作り、雛形を書き出す。雛形は下の「エディタでの補完と検証」のスキーマの行を先頭に置き、項目はすべてコメントアウトする。そのまま読むとファイルが無いときと同じ既定の設定になる。`KikigakiCore/ConfigTemplate.swift`
        - 書き出しは上書きを禁じる。確かめてから書くまでに別のプロセスがファイルを作っていたら、それをそのまま開く
        - 同じディレクトリの一時ファイルへ書き切ってから、`PrivateFileIO.write(..., replacing: false)` の link で置く。途中までの雛形を残さず、失敗しても一時ファイルを消す。権限は0600
    - 例外: 設定ファイルがシンボリックリンクでリンク先が無いときは作らず、`設定ファイルのシンボリックリンクのリンク先がありません: <path>` を出す
    - `.toml` を開ける既定のアプリがあればそれで開き、無いか開けなければテキストエディットで開く
    - 失敗したら警告の `設定ファイルを開けません` に、エラーの内容かパスを出す
- 変更の反映: メニューバーのフクロウの「設定を再読込」で読み直す。
    - 範囲: AIの設定と共通の `autoSendPhrases`・`sendFinal` は会議開始時に固定する。進行中の会議には効かず、次の会議から反映する。
- 読み込めないとき: 構文や検証に失敗すると再読込は止まり、理由を表示する
- 画面から決める値は設定ファイルへ書き戻さない。下の「設定ファイルで決めないもの」を参照する

## エディタでの補完と検証

`config.toml` の先頭に次の1行を書く。

```toml
#:schema /Applications/KIKIGAKI.app/Contents/Resources/config.schema.json
```

- TaploのLSPでキーの補完・説明・値の検証が効く
- 各キーの説明末尾には空行を挟んで「必須」か「任意 · 既定: 値」を1行で示す。JSONで書ける既定値はバッククォートで囲む
- スキーマのソースは `Resources/config.schema.json`
- アプリの署名前に `Contents/Resources/config.schema.json` へ同梱する
    - 理由: 手元のアプリの版と設定定義を一致させる
- 補完には現行のキーだけを出す
- スキーマには合成キーワードを使わない
    - 理由: Taploで表の中の補完が消えたり候補が重複したりする
- 未知のキーと廃止したキーはスキーマ検証で指摘する
    - 差異: アプリのパーサーは未知のキーを無視する。Taploでは入力ミスの検出のためエラーとして指摘する
- 次の条件はアプリで検証する
    - 正規化後の重複
    - UTF-8のバイト数
        - 範囲: スキーマの文字数上限はバイト数上限の必要条件だけを検証する
    - 合図の64文字制限
        - 理由: Swiftの文字単位とJSON Schemaの単位が異なるためスキーマでは制限しない
    - 宛先間の制約
    - CLIごとの `effort` の値域
        - 補完: 両CLIの値の和集合を候補にする
    - 追加引数のCLIごとの許可リストと引数・値の組合せ
        - 範囲: スキーマは文字列の配列とNUL禁止を検証する
    - AIの `avatar` のURLスキームとホスト
    - AIの `address` が「へ」だけでないこと
    - `board` が無いときの `autoStart = true` に空でない `initialPrompt` が必要なこと

## 設定例

```toml
#:schema /Applications/KIKIGAKI.app/Contents/Resources/config.schema.json
# Markdown (と録音WAV) の保存先。既定: ~/Documents/KIKIGAKI
outputDir = "~/Documents/KIKIGAKI"
# 録音WAVを Markdown と並べて残すか。既定: false (通常利用では不要でディスクを食うだけ)
saveRecording = false
# 診断表示: 発話ごとの音量と候補を表示・別途保存する。除外設定とは独立。既定: false
measureAudioLevels = false
# 話者名の候補の「参加者」を読む、議事録のfrontmatterのキー。既定: participants
participantsKey = "participants"
# 録音停止時に最後の1回を送るか。[[ai]] ごとに上書きできる。既定: true
sendFinal = true
# 声の合図で会議の手動宛先へ送信する。省略時もこの既定で有効、[]で無効
autoSendPhrases = ["アバンティ", "アヴァンティ"]
# どのアプリが前面でも、会議の手動宛先へ下書きを送るキー。既定: 未割り当て
manualSendHotkey = "cmd+shift+space"
# どのアプリが前面でも、録音中の画面の記録を止める・入れ直すキー。既定: 未割り当て
screenCaptureHotkey = "ctrl+alt+cmd+s"
# どのアプリが前面でも、録音中の画面の記録で「いま撮る」と同じ1枚を撮るキー。既定: 未割り当て
screenCaptureNowHotkey = "ctrl+alt+cmd+p"
# どのアプリが前面でも、書き起こしウィンドウの最前面固定を切り替えるキー。既定: 未割り当て
pinWindowHotkey = "ctrl+alt+cmd+t"
# 録音中に会議Markdownへ途中の記録を書く間隔(秒)。10〜3600。既定: 60
autoSaveIntervalSeconds = 60
# AIエージェントの送信キーをCLIのキー設定で変えたときだけ書く。既定: Enterだけで送信
# [aiSubmitKeys]
# claude = ["ctrl+x", "ctrl+s"]

# 話者候補とアバター。省略可
[[speakers]]
name = "田中"
avatar = "~/Pictures/avatars/tanaka.png"

[[speakers]]
name = "迅雷"
avatar = "https://example.com/jinrai.webp"

# AI参加を有効にする。省略するとAI機能は無効。1つ目が既定
[[ai]]
name = "議事録"           # 省略時は address から導く参加者名。重複は不可
cli = "codex"
address = "迅雷へ"
avatar = "~/Pictures/jinrai.png" # 省略時は紫のイニシャル。http/httpsのURLも使える
effort = "high"           # 推論の強さ。CLIごとの引数へ翻訳する。extraArgs との二重指定は不可
notifySound = false       # 省略時は人が待つ返事と確認質問だけ鳴らす。書けば手動・自動とも従う
notifyBanner = false      # notifySoundと同じ判定でOSの通知を出す
cwd = "~/work/minutes"    # 起動時の作業ディレクトリ。省略時は固定の既定
autoStart = true          # 録音開始シートの宛先の既定になる。配列で1つまで
# 手動・自動実行シートと録音開始シートのプロンプト初期値
initialPrompt = "会議の決定事項と担当・期限をMarkdown議事録へ更新してください" # 省略時は空欄
# alwaysPrompt = "結論を先に短く答えてください" # すべての送信の末尾へ付く補助指示
# board = "## ボード"          # 自動はこの見出しだけ更新。initialPromptは手動の初期値
# boardLocation = "~/Documents/minutes/${yyyyMMdd_HHmmss}.md として作成し、変数は現在日時" # パス未指定時の作成指示
# boardPrompt = "独自のボードのプロンプト全文" # board指定時のみ。省略時は内蔵
autoIntervalMinutes = 3 # 1〜120分、省略時は3分
autoSendPhrases = ["最新に更新してください"] # この手動宛先では共通の合図を置き換える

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
| `outputDir` | `~/Documents/KIKIGAKI` | Markdown (と録音WAV) の保存先。絶対パスか `~` 始まりだけを受け付ける。相対パスと空文字は設定エラー。`/` で区切った要素がちょうど `..` のときは設定エラーで、`..` を使わない絶対パスか `~` 始まりで書く(仮決め)。読み込み時に、要素がちょうど `.` のものと、重なったスラッシュ、末尾のスラッシュを字句上で畳む。`a..b` や `...` のように名前に含まれるドットは対象外。理由と範囲は [AIへの受け渡し](ai-handoff.md) の「画像の参照」 |
| `saveRecording` | `false` | 録音WAVを Markdown と並べて残す。停止後に発言ごとの再生の音源になる。音声ファイルの書き起こしには効かない。詳細は [音声ファイルの書き起こし](audio-file.md)、[発言ごとの音声再生](utterance-playback.md) |
| `measureAudioLevels` | `false` | 発話ごとの音量と小音量候補の診断表示と保存。除外の設定とは独立。次の会議から効く。詳細は [小音量発話の計測](audio-levels.md) |
| `participantsKey` | `participants` | 話者名の候補の「参加者」を読む、議事録のfrontmatterのキー。空白・`:`・`#`・引用符・`[]{},` を含む値、空文字、`-` 始まりは設定エラー。読み方は [書き起こしウィンドウ](transcript-window.md) の「候補の出どころ」 |
| `sendFinal` | `true` | 自動送信の「録音停止時に最後の1回を送る」の共通の初期値。次の会議から効く |
| `autoSendPhrases` | `["アバンティ", "アヴァンティ"]` | プロファイルで未指定の場合に使う共通の声の合図。空配列は無効。最大20要素、各64文字まで。文字列以外、正規化後の空要素・重複は設定エラー。次の会議から効く。詳細は [声の合図](ai-scheduled.md#声の合図) |
| `manualSendHotkey` | 未割り当て | どのアプリが前面でも、会議の手動宛先へ下書きを送るキー。`modifier+key` 形式で、修飾は `ctrl` `alt` `shift` `cmd` と別名の `control` `option` `command` `meta`。ctrl・alt・cmdのどれかが要る。F1〜F20だけは単独可。キー本体は英数字・`space`・`enter`・`tab`・`escape`・`f1`〜`f20`。空文字は未割り当て。書式違いは設定エラー。再読込ですぐ効く。詳細は [グローバルキー](ai-scheduled.md#グローバルキー) |
| `screenCaptureHotkey` | 未割り当て | どのアプリが前面でも、録音中・一時停止中の画面の記録を止める・入れ直すキー。書式・空文字・再読込は `manualSendHotkey` と同じ。ほかのグローバルキーと同じキーは設定エラー。詳細は [画面の記録](screen-capture.md) の「グローバルキー」 |
| `screenCaptureNowHotkey` | 未割り当て | どのアプリが前面でも、録音中の画面の記録で「いま撮る」と同じ1枚を撮るキー。書式・空文字・再読込は `manualSendHotkey` と同じ。ほかのグローバルキーと同じキーは設定エラー。詳細は [画面の記録](screen-capture.md) の「グローバルキー」 |
| `pinWindowHotkey` | 未割り当て | どのアプリが前面でも、書き起こしウィンドウの最前面固定を切り替えるキー。録音していなくても効く。書式・空文字・再読込は `manualSendHotkey` と同じ。ほかのグローバルキーと同じキーは設定エラー。詳細は [書き起こしウィンドウ](transcript-window.md) の「最前面への固定」 |
| `aiSubmitKeys` | Enterだけで送信 | AIエージェントの送信キーをCLIのキー設定で変えたときに、`codex` `claude` ごとに `["ctrl+enter"]` のような打鍵の配列で書く。本文の後のEnterに続けてこのキーを送る。1〜4打鍵。空配列と書式違いは設定エラー。次の会議から効く。詳細は [AI参加者の設計](ai-participant.md) の「送信キー」 |
| `autoSaveIntervalSeconds` | `60` | 録音中に会議Markdownへ途中の記録を書く間隔 (秒)。10〜3600の整数。範囲外と整数以外は設定エラー。次の会議から効く。詳細は下の「録音中の途中保存」 |

`outputDir` は Codex の書き込み許可にも追加する。議事録を書けるようにするためで、許可の範囲と受け入れたリスクは [議事録プレビューの設計](minutes-preview.md) の「Skillの規則と書き込み許可」を参照する。

### 保存されるファイル

保存先には 1会議1ファイルで `2026-09-05_1240.md` の形の名前を書く。

- `.wav`: `saveRecording = true` のとき、同名で並べる。音声ファイルの書き起こしでは書かない
- 音声ファイルの書き起こしは、会議名を録音した日時で付ける。詳細は [音声ファイルの書き起こし](audio-file.md)
- `.levels.json`: `measureAudioLevels = true` のとき、音量の記録を同名で残す
- `<会議名>.attachments/`: 手入力へ貼り付けた画像。詳細は [手入力の設計](typed-entry.md)
- `<会議名>.captures/`: 画面の記録の画像。開始シートか録音中のヘッダーでディスプレイを選んだ録音で、1枚目を撮ったときに作る。ファイル名と権限は [画面の記録](screen-capture.md) の「撮影と保存」
- 同じ分に録音を始め直した場合は、既存の保存物があれば `_2`、`_3` と連番を付ける

### 録音中の途中保存

録音中も会議Markdownへ途中の記録を書く。アプリが不意に落ちても、最後に書けた分をMarkdownとして読める。停止時の保存が同じファイルを最終版で上書きする。

- 契機: 録音開始から `autoSaveIntervalSeconds` ごとと、一時停止した時点
    - 省略: 前回書いた本文から長さ以外が変わっていなければ書かない。一時停止中の周期も同じ判定になる
    - 停止: 停止の操作で周期を止める。停止後は途中保存を書かない
- 範囲: 「会話をコピー」と同じ。半透明の行もその時点の話者で含め、暫定末尾は含めない
    - 含める: 手入力と画面の記録の行、AIとのやりとり、一時停止、小音量の除外と音量の計測表
    - 含めない: `.levels.json`。停止時だけ書く
- 表記: メタ行の長さの次に `- 状態: 録音中の途中保存 (HH:mm:ss)` を足す。時刻は書いた時点
    - 理由: 異常終了で残った記録だと、開いた人に分かるようにする
    - 停止後: 停止時の保存と、その後の書き直しでは出さない
- 失敗: ヘッダーに赤で `途中保存に失敗: <理由>。<間隔>後に再試行します` を出し、次の周期で書き直す
    - 消える時点: 次の途中保存の成功か、停止
    - 成功: ヘッダーに何も出さない
- 実装: `InterimSave` が書くかを決め、`MeetingSession` が周期と一時停止で呼ぶ。録音中は `MeetingArchive` を作らない
    - 理由: archiveの有無は、停止後の改名・統合・除外で保存し直すかの判定に使っている

### 保存物の権限

- 新規の会議Markdown・WAV・`.levels.json`・添付画像は0600で作る。
    - 保存: `PrivateFileIO`は一時ファイルを作成時から0600にし、fsync後にrenameまたは排他的linkで公開する。原子的な更新後も0600になる。
    - 録音: WAVは0600の空ファイルを排他予約してから`AVAudioFile`で開く。
- アプリが新規作成する保存先の欠けた階層と添付ディレクトリは0700で作る。
- 既存の`outputDir`、既存ディレクトリ、既存ファイルにはchmodしない。
    - 更新: 会議Markdownと所有する音量記録は新しい0600のinodeへ置換する。置換前のinodeの権限は変更しない。
    - 境界: 同じユーザーのプロセスと、同期・共有サービスからの隔離は保証しない。

## 話者台帳 `[[speakers]]`

話者名の候補とアバターの台帳。名前をクリックして選ぶ操作と、台帳以外の候補の出どころは [書き起こしウィンドウ](transcript-window.md) の「話者台帳とクリック改名」を参照する。候補のためにアプリが設定ファイルへ書き戻すことはない。

| キー | 説明 |
| --- | --- |
| `name` | 必須の話者名。省略・空・重複は設定エラー |
| `avatar` | 省略可。ローカルパス (`~/` 始まりも可) か HTTP・HTTPS の画像URL |

- 取得できない画像は、枡の色の地にイニシャルを出す
- URL画像は `~/Library/Caches/kikigaki/avatars/` へキャッシュする。AIのアバターと共通
- アバターは1枚10MiB、全フレーム合計4,000万画素までとする。
    - 検証: URLはストリーム取得中にバイト上限で打ち切る。ローカル指定とキャッシュは開いたfdで通常ファイルとサイズを確認する。
    - 保存: 画像寸法と`NSImage`の検証後だけキャッシュへ書く。不正な既存キャッシュは削除して取得し直す。
- URLアバターの取得失敗ログはscheme・host・pathだけを残す。
    - 秘密: userinfo・query・fragmentとポートを除く。解析できないURLは元の文字列を出さない。
    - エラー: URLを含み得る説明文は出さず、エラーのdomainとcodeを記録する。
- 台帳の変更は「設定を再読込」で反映する

## AI参加 `[[ai]]`

`[[ai]]` を書くと、herdr の専用ペインで動く Codex・Claude Code を会議へ参加させられる。書かなければAI機能は無効。配列の1つ目が既定で、送信ごとに宛先を選べる。

キーの既定値・検証・振る舞いの単一情報源は [AI設定の複数プロファイル](ai-profiles.md)。ここには一覧と1行の説明だけを置く。

| キー | 既定 | 説明 |
| --- | --- | --- |
| `name` | `address` から導く参加者名 | プロファイルの表示名。重複は設定エラー |
| `cli` | `codex` | `codex` か `claude` |
| `command` | PATH と既知の置き場から探す | CLIの絶対パス。見つからないときだけ指定する |
| `herdrCommand` | PATH と既知の置き場から探す | herdr の絶対パス。全プロファイル共通で、2つ目以降は省略でき先頭の値を引き継ぐ。先頭と違う値を明示すると設定エラー |
| `model` | CLIの既定 | モデル名 |
| `effort` | CLIの既定 | 推論の強さ。CLIごとの引数へ翻訳する。値域は下記 |
| `address` | `迅雷へ` | 宛名。末尾の「へ」を除いた部分が参加者名になる |
| `avatar` | 紫のイニシャル | AIの返事行とアラートのパネルの画像。話者台帳と同じローカルパスか HTTP・HTTPS のURL |
| `cwd` | 固定の既定 | 起動時の作業ディレクトリ。絶対パスか `~/` 始まり |
| `extraArgs` | 空 | CLIへの追加引数。対応済みの指定だけを受け付ける |
| `alwaysPrompt` | 空 | 全送信の末尾に「追加プロンプト」として付く補助指示。32 KiBまで |
| `notifySound` | 人が待つ返事だけ | 返事が届いたときの通知音。返答元の設定で鳴らす。省略時は手動の依頼への返事と確認質問で鳴らし、自動送信の返事では鳴らさない。書けば手動・自動とも従う。詳細は [返事の知らせ](ai-participant.md#返事の知らせ)。アラートのパネルの音もこの値に従い、省略時は鳴らす。[アラート](ai-participant.md#アラート) |
| `notifyBanner` | 人が待つ返事だけ | 返事が届いたときのOSの通知。本文は返事の冒頭。判定は `notifySound` と同じ |
| `allowWork` | `true` | 送信シートの「作業を許可する」の初期値 |
| `identifySpeakers` | `false` | 送信に話者名の割当を同梱する。詳細は [AI参加者の設計](ai-participant.md#話者名の割当) |
| `suggestReplacements` | `false` | 送信に置換辞書の提案の依頼を同梱する。詳細は [AI参加者の設計](ai-participant.md#置換辞書の提案) |
| `autoStart` | `false` | 録音開始シートの自動送信の宛先の既定にする。配列全体で1つまで。`board` を指定しない宛先は `initialPrompt` が必要 |
| `initialPrompt` | 空 | 手動・自動実行シートと録音開始シートのプロンプト初期値 |
| `autoIntervalMinutes` | `3` | 自動送信の間隔。1〜120分 |
| `sendFinal` | トップレベルを使う | この宛先の「録音停止時に最後の1回を送る」の初期値。録音開始シート・録音中の自動実行シート・シートを通さない `autoStart` に適用する。シートでの変更はその会議だけに効く |
| `autoSendPhrases` | トップレベルを使う | 手動宛先の間に効く声の合図。指定すると共通の合図を置き換え、`[]` で無効。詳細は [声の合図](ai-scheduled.md#声の合図) |
| `board` | ボードなし | ボードとして自動更新する見出し。1行のMarkdown見出し。宛先間で同じ見出しを使える |
| `boardPrompt` | 内蔵 | ボードのプロンプト全文の差し替え。`board` があるときだけ指定できる |
| `boardLocation` | なし | 議事録のパスが無いときの作成指示。`board` があるときだけ指定できる。変数はAIが解釈し、アプリでは展開しない |

- `effort` の値域: Codex は `none` / `minimal` / `low` / `medium` / `high` / `xhigh` / `max` / `ultra` を `-c model_reasoning_effort` へ渡す。Claude は `low` / `medium` / `high` / `xhigh` / `max` を `--effort` へ渡す
    - 注意: 実際に通る値はモデルによる
    - 注意: `extraArgs` での effort 指定は二重指定になるため設定エラー
- CLIとherdrの探し方: PATH のほか `~/.local/bin`・mise の shims・Homebrew を探す。見つからないときは `command` / `herdrCommand` の絶対パスで指定する。詳細は [AI設定の複数プロファイル](ai-profiles.md) の「CLIとherdrの実行ファイルの探し方」
- 宛先の選び方: 手動実行シート・自動実行シート・録音開始シートで選ぶ。詳細は [AI設定の複数プロファイル](ai-profiles.md)
- 自動送信の始まり方: 詳細は [AIへの定期自動送信](ai-scheduled.md) と [録音開始シート](start-sheet.md)
- ボード: `board` の設定・内蔵文面・限界は [議論のボード](board.md)
- 手動コピーだけで使う場合は `[[ai]]` を書かなくてよい。手順は [会議中の会話をAIへ渡す](ai-handoff.md)

## 廃止したキー

設定ファイルに残っていると、次のように扱う。

- 単数の `[ai]`: 設定エラーにする。`[[ai]]` と書く
- `[[ai]]` の `prompt`: 設定エラーにする。`alwaysPrompt` に書き直す。
    - 案内: `prompt は alwaysPrompt に名前が変わりました`。新旧両方を書いても拒否する。
- `[[ai]]` の `autoPrompt`: 設定エラーにする。`initialPrompt` に書き直す。
    - 案内: `autoPrompt は initialPrompt に名前が変わりました`。新旧両方を書いても拒否する。
- `attach` と `displayAgent`: 稼働中のherdrペインへ接続する案の取り下げに伴い、書くと設定エラーにする。KIKIGAKI が自分でセッションを起こす。経緯は [AI設定の複数プロファイル](ai-profiles.md) の「取り下げた案(経緯)」
- 会議に紐づかない「準備済みAIセッション」: 実装ごと撤去した。利用者の台帳 `~/Library/Application Support/KIKIGAKI/ai-prepared.json` と準備用の置き場は読まず、消さない

## 設定ファイルで決めないもの

会議ごとに変える値や、画面で操作する値は設定ファイルへ書かない。

- 小音量の除外のON/OFFとしきい値: 「話者」ポップアップと録音開始シートで決める。詳細は [小音量発話の除外](audio-exclusion.md)
- 話者判別の有効・無効: 録音開始シートで決める。初期値は有効で、選択は記憶する。詳細は [話者判別の切替](diarization-toggle.md)
- 画面の記録の対象: 録音開始シートで決める。初期値は撮らないで、選んだディスプレイ名は記憶する。撮る契機のしきい値は設定キーを持たない。詳細は [画面の記録](screen-capture.md)
- 話者名の変更と話者の統合: ウィンドウ上で操作する。詳細は [書き起こしウィンドウ](transcript-window.md) と [話者の手動統合](speaker-mapping.md)
- 会議ごとの議事録・自動送信の指定: 録音開始シートで決める。詳細は [録音開始シート](start-sheet.md)
- 置換辞書: 設定ファイルの隣の `dictionary.toml` に書く。書き起こしウィンドウから登録するとアプリが書き足すので、設定ファイルと分ける。「設定を再読込」で設定と一緒に読み直す。議事録のリポジトリの `.kikigaki/dictionary.toml` もプロジェクトの辞書として重ねる。詳細は [置換辞書](replacement-dictionary.md)
