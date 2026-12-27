# 開発用のフラグと環境変数

動作確認と検証のための起動フラグと環境変数の一覧。通常起動では無視するものが多く、DEBUGビルドだけで読むものもある。ビルドとテストの基本は `CLAUDE.md` の「テスト実行」を参照する。

動作確認は `./scripts/make-app.sh` で組んだ `.build/KIKIGAKI.app` で行う。マイクの TCC 許可は Info.plist の説明文が要るためバンドル実行が前提で、日常利用も `.app` 起動を標準とする。

## 起動フラグ

マイク無しでパイプラインの端から端までを確認するには、音声ファイルをマイクの代わりに流す開発用フラグを使う。流し終えると保存して終了する。replayは録音開始シートを出さず、前回の値と下記の環境変数の指定で同じ開始経路を通す。

```bash
swift run Kikigaki --config /path/to/config.toml --replay /path/to/audio.wav
```

- `--config <path>`: 設定ファイルを差し替える (保存先を作業用ディレクトリにするため)
- `--replay <wav>`: マイクの代わりに音声ファイルを実時間より速く流す
- `--show-window`: 起動直後に書き起こしウィンドウを表示する (見た目の確認用)
- `--smoke`: UI を起動せず設定の読み込みだけ確認して終了する (CI 用)

## replayの速度と終了

- DEBUGビルドの `KIKIGAKI_DEBUG_REPLAY_REALTIME=1` はreplayを等倍で入力する。省略時は従来の約10倍速。
- 環境変数 `KIKIGAKI_DEBUG_REPLAY_FILE=1`: replayを録音の模擬ではなく、音声ファイルの書き起こしの経路で流す。`0` か `1` だけを受け付け、通常起動では無視する。
    - 流し方: 速報を止め、間を置かずに流す。`KIKIGAKI_DEBUG_REPLAY_REALTIME` は効かない。
    - 会議: 録音日時はファイルのメタデータか作成日時。自動送信は始めない。
    - AIへの依頼: `KIKIGAKI_DEBUG_AI_ASK` の問いを、書き起こしの後の仕上げ中に指定の順で送る。送るのは `KIKIGAKI_DEBUG_REPLAY_HOLD` で終了を遅らせている間だけで、HOLDが無ければ送らずに終了する。秒の指定は音声の長さ以下なら効く。
    - 詳細: [音声ファイルの書き起こし](audio-file.md)
- 環境変数 `KIKIGAKI_DEBUG_REPLAY_HOLD=180`: replayの停止・保存後に指定秒だけ終了を遅らせる。0〜86400秒、既定0。到達済みの送信待ちと回答回収を継続する。停止後にペインを閉じるところまで見るときも、返事が届くまでの時間をここで確保する
- 環境変数 `KIKIGAKI_DEBUG_DIARIZATION=off` または `on`: replayで話者判別を指定する。通常起動では無視し、replayではUserDefaultsを読み書きしない。LIVE_TRACE併用時は、無効会議のASR確定受信と表示反映の単調時計を同じトークン数で照合できる。

## システム音声の混合replay

- `KIKIGAKI_DEBUG_REPLAY_SYSTEM=<wav>`: `--replay` のファイルをマイクの役、指定したファイルをシステム音声の役として、本番と同じ加算とピーク保護へ渡す。
  - 入力: 2本を16kHzへ変換し、先頭を同時刻として扱う。短い方の末尾は無音で延長する。
  - 起動: `--replay` がある場合だけ読む。通常起動では不正な値も無視する。マイクとプロセスタップは開かない。
  - 形式: 空欄、空白だけ、NUL、改行を拒否する。`~` は展開する。
  - smoke: `--smoke --replay <wav>` は値の形式だけを検証する。ファイルの存在や音声の形式は実際のreplayで確認する。
  - 診断: stderrへ混合後のフレーム数とピークを出す。`saveRecording = true` で混合後のWAVを保存できる。

```bash
KIKIGAKI_DEBUG_REPLAY_SYSTEM=<システム音声.wav> \
KIKIGAKI_DEBUG_DIARIZATION=on KIKIGAKI_DEBUG_REPLAY_REALTIME=1 \
.build/KIKIGAKI.app/Contents/MacOS/KIKIGAKI \
  --config <検証用config.toml> --replay <マイク音声.wav>
```

混ぜ方の設計は [システム音声の取り込み](system-audio.md) を参照する。

## replayでのAI送信

- 声の合図の確認: `KIKIGAKI_DEBUG_REPLAY_REALTIME=1 .build/KIKIGAKI.app/Contents/MacOS/KIKIGAKI --config <検証用config.toml> --replay <アバンティを含む.wav>` で、stderrの `[auto-send-phrase fire] phrase=あばんてぃ ...` と手動requestを確認する。
    - 宛先: シートを通さないreplayは設定の1つ目を使う。文面はその宛先の `initialPrompt`。自動送信を開始する環境変数は不要。
- 環境変数 `KIKIGAKI_DEBUG_AI_ASK="40:;100:問い"`: replayの音声経過秒に達したら本番のsubmitAIで送信する。空の問いは声の末尾を使い、返事待ちは順番を保つ。前問がfailed/cancelledで接続が送信不可なら次問のために新世代へ作り直す。期限に達していない問いや失敗した問いの再送は行わない
- 環境変数 `KIKIGAKI_DEBUG_AI_ASK_PROFILE="相談"`: `KIKIGAKI_DEBUG_AI_ASK` の送信先プロファイルを名前で固定する。`autoStart` と別のプロファイルを指定すると、手動と自動が同時に別のAIへ飛ぶことを確かめられる。設定に無い名前なら起動時に止まる
- 環境変数 `KIKIGAKI_DEBUG_AI_AUTO="3:議事録を更新してください"`: replay開始時に本番の自動送信を開始し、直後に1回判定する。変更があれば即送信、空会話を含む変更なしなら開始から1間隔待つ。間隔は有限の正の秒数、プロンプトは必須。最初のコロンだけで分割し、以後のコロン・改行を保持する。作業許可は設定値、停止時の最後の1回はON。返事待ちをスキップし、自動で世代を再作成しない。判定時の効果・接続可否・変更の有無・request数をstderrへ出す。ASKと併用でき、停止後の最終待機と返送回収にはHOLDを設定する。通常起動では無視し、`--smoke --replay <wav>` は形式だけを検証する
- 環境変数 `KIKIGAKI_DEBUG_AI_AUTO_SECONDS=20`: 設定の `autoStart` の送信間隔を秒へ上書きする。0より大きく3600秒以下。分単位の設定値ではreplayの実行時間に収まらないため。開始そのものは本番の経路を通る
- 環境変数 `KIKIGAKI_DEBUG_AI_AUTO_PROFILE="ボード"`: replayの自動送信先を固定し、宛先の内蔵ボードプロンプトまたは設定のプロンプトを本番の開始経路から送る。間隔は `KIKIGAKI_DEBUG_AI_AUTO_SECONDS` で上書きできる。AI登録先もoutputDir内へ隔離する。
    - この指定と設定の `autoStart` では、録音停止時の最後の1回は宛先の [`sendFinal`](config.md) に従う。間隔を秒で上書きしても変わらない。
- 環境変数 `KIKIGAKI_DEBUG_MINUTES_PATH="/absolute/minutes.md"`: replay開始前に議事録パスを渡す。ボードのプロファイルではこれかboardLocationが必要。通常起動では無視する。
- 環境変数 `KIKIGAKI_DEBUG_AI_RENAME="0=田中"`: HOLD中に結果が届いた時点で0始まりの枡を一度改名する。結果がなければHOLD終了直前に行う。この3変数は通常起動では無視し、`--smoke --replay <wav>` で入力形式だけ検証できる

## 手入力の検証

- 環境変数 `KIKIGAKI_DEBUG_TYPED_ENTRIES='[{"seconds":20,"text":"https://example.com:8080/a;b"}]'`: replayの処理済み音声秒が指定位置に達したら本番のsubmitTypedで投稿する。startは実際の受付時点の収録位置で、処理が遅れていれば指定秒より後になる。JSON配列なのでURL中のコロン・セミコロンを保持し、同じ指定秒では配列順を保つ
    - 投稿に `"pauseSeconds":2` を足すと、その位置で一時停止し、実時間2秒後に投稿して再開する。0秒超・60秒以下だけを受け付ける。一時停止中の音声は通常の録音と同じく取り込まない。検証フラグ併用時は一時停止中・再開直後の会話、timelineと実ウィンドウも保存する
- 環境変数 `KIKIGAKI_DEBUG_TYPED_VERIFY=1`: replay中の投稿直後と停止後に本番の全体コピーを通し、保存先の `typed-verification/` に行JSON・コピープロンプト・Markdownを残す。停止後は改名、先頭2話者の統合、統合解除も通す。名前はAI_RENAMEの指定、なければ「改名確認」。クリップボードは変えず、AI登録簿も保存先の `.typed-test-support/` に隔離する。この2変数も通常起動では無視し、`--smoke --replay <wav>` で形式だけ検証できる
    - AI_ASKを併用する場合も、問いは録音中の指定秒で送る。停止後は手動の依頼を受け付けずペインも閉じるため、HOLD中には送らない。停止後の送信と返送回収を見るときは `KIKIGAKI_DEBUG_AI_AUTO` の最後の1回を使う

## 議事録とボードの検証

- DEBUGの `--preview-minutes <path>` に `KIKIGAKI_DEBUG_BOARD_HEADING="## ボード"` と `KIKIGAKI_DEBUG_BOARD_CAPTURE=<出力先>` を添えると、両タブをPNGへ撮影して終了する。
    - `--preview-warning` を添えると、AIセッションを復元できなかった旨の検証用の警告をヘッダーに出す
    - 環境変数 `KIKIGAKI_DEBUG_BOARD_ANCHOR=<見出し>`: BOARD_CAPTUREと併用する。ボードタブ内の `#` リンクのうち、リンク先が指定した見出しと一致するものをクリックし、ボード内のその見出しへ移動して見えることを確かめる。撮影に `board-link.png` が加わる。リンク行が無い、または移動できなければ失敗する。見出しは詳細図の見出しの文字列を渡す
- DEBUGの `--minutes-history-ui <出力先>` は専用UserDefaultsで議事録履歴の実操作と600pt・1800ptの撮影を行います。同じ引数に `--history-restart` を足して別プロセスで復元と再表示を検証し、専用設定を消します。通常の `--preview-minutes` も既存の隔離設定を使います。
- 環境変数 `KIKIGAKI_DEBUG_MINUTES_VERIFY=main` または `outside`: replayで議事録の実UIと、AIの `minutes` 通知の回収を検証する。`--replay` があるときだけ読み、通常起動では無視する。`main` と `outside` 以外を指定すると起動時にエラーで止まる。実AI(Codex)とherdrを使うため、同梱CLIのある `.app` から起動する
    - 証跡: `<outputDir>/minutes-verification/` へ場面ごとのPNGと `evidence.json` を書く。AI登録簿は保存先の `.typed-test-support/` へ隔離する
    - `main`: `KIKIGAKI_DEBUG_AI_ASK` に3件の問いを並べて使う。人の指定・AIの通知・古い通知の回収の順序を検証する。2件目は前の場面が済むまで、3件目はその次の場面が済むまで、ハーネスが送信を止める。指定秒は下限で、実際の送信はハーネスの進行に従う
    - `outside`: `KIKIGAKI_DEBUG_AI_AUTO` の1回目で送る。ハーネスが `~/Documents/kikigaki-minutes-denied-<会議ID>.md` をパス欄へ確定し、書き込みが拒否されて `work_failed` で返り、envelopeの `minutes_path` が人の指定と一致し、ファイルが作られていないことを確かめる。パスは `outputDir` の外にあり、Codexの既定の許可にも含まれないため、拒否はCodex側の権限境界で起こる
    - 実行例: `KIKIGAKI_DEBUG_MINUTES_VERIFY=outside KIKIGAKI_DEBUG_REPLAY_HOLD=300 KIKIGAKI_DEBUG_AI_AUTO='5:指定されたparticipant.minutes_pathへ議事録を作成してください' .build/KIKIGAKI.app/Contents/MacOS/KIKIGAKI --show-window --replay <wav> --config <設定ファイル>`。`KIKIGAKI_DEBUG_TYPED_ENTRIES` で会話の中身を足せる

## AI依頼の進行表示の検証

- DEBUGビルドで `KIKIGAKI_DEBUG_AI_PROGRESS_REPLAY=/path/to/evidence` を指定すると、replayの本番画面更新直後にAI進行の変化をPNGと `evidence.json` へ記録する。AI登録簿は保存先の `.typed-test-support/` へ隔離し、request・受信箱・保存形式は変更しない。実herdrを使うため同梱CLIのある `.app` から起動する
- DEBUGの `--show-window` と `KIKIGAKI_DEBUG_AI_PROGRESS_CAPTURE=<出力先>` の併用は、マイク・モデル・herdrを起動せず、進行表示のfixtureを本番のウィンドウへ流してPNGを撮って終了する。実際のrequest操作から状態を流し、保存はしない。ステージごと(送信・読込・編集・返答)、返答の到着、接続の切断、読み取り専用snapshotの静止表示、3宛先の混雑、420ptの狭い幅を撮る
    - 環境変数 `KIKIGAKI_DEBUG_AI_FEEDBACK=<値>`: 撮る場面を切り替える。`model` は本文の下のモデル表記を、`labels` は状態ごとのラベルを撮る。`before` は `before-working.png` の1枚だけを撮る。それ以外の値は、状態の推移と返事の種類(回答・確認質問)を撮る。`model` 以外では、先頭の宛先のアバター画像の読み込みを待ち、読み込めなければ失敗する
    - 環境変数 `KIKIGAKI_DEBUG_AI_AVATAR=<ローカルパスまたは画像URL>`: fixtureの先頭の宛先のアバター画像を差し替える
- DEBUGの `--show-window` と `KIKIGAKI_DEBUG_AI_PROGRESS_VERIFY=1` の併用は、実際のAppKitイベントループで返事待ち行の更新タイマーを検証する。表示・スクロールで外れる・他のウィンドウで隠れる・最小化・閉じる・開き直し・返事の到着で、タイマーの動作と停止が期待どおりかを確かめ、成功なら終了コード0、失敗なら1で終了する
    - 前提: WindowServerへ接続した、ログイン済みでロックされていない画面が必要
    - 表示: 検証窓と専用の覆いを `.statusBar` レベルで全Spaceへ一時表示する
        - 目的: 通常窓やフローティング窓の操作中も実際の遮蔽通知を検証する
        - 制限: 画面ロック・Mission Control・それ以上のレベルの窓による遮蔽は対象外
    - 操作への影響: 焦点を移さず、検証窓を前面へ表示する
    - 配置: 進行表示自体をスクロール範囲の中央へ置く
    - 操作: 420ptへの窓幅変更も通す
        - 確認: 操作列が折り返した後も検証対象が見えること
    - 待ち: 条件が成り立つまで期限付きで待つ
        - 状態変化: 5秒
        - プロセス終了: 60秒
    - 失敗ログ: 実際の可視性・時計・表示範囲を出す
- DEBUGの `--utterance-confirmation <出力先>` は、発話の確定前後の表示をPNGへ撮る。詳細は [発話の確定表示](utterance-progress.md) を参照する

## 診断ログ

- 環境変数 `KIKIGAKI_DEBUG_LIVE=1`: 停止直前の録音中表示を stderr に出す (録音中と最終結果の差を調べる用)
- 環境変数 `KIKIGAKI_DEBUG_LIVE_TRACE=1`: 録音中の表示更新時に、音声経過秒と全文を stderr に出す。診断ログに会話本文を含む
- 環境変数 `KIKIGAKI_DEBUG_PHRASES=1`: 停止時のフレーズごとに、トークンの時刻と窓判定から補正後への話者の変化を stderr に出す
    - `[segment]` は窓集計前の音声側の話者区間。発話が重なる場合は複数話者の区間も重なる

## 話者補正の再比較

- DEBUGの `KIKIGAKI_TRIAL_DUMP` でreplayやマイクの入力を書き出し、`--align-compare` で本番の判定とフレーズ固定を当て直す。別のビルドとの差は出力の全文を `diff` で比べる。試験用 `.app` は `KIKIGAKI_TRIAL=1 ./scripts/make-app.sh` で別の場所・別の識別子に組む。手順は [話者判定の再比較手順](speaker-compare.md)
- 補正を外した条件の比較は、廃止した試験変数を持つコミット `11d8733` のビルドで行う。結果は [話者補正の除外比較とフレーズ固定の試験](records/speaker-correction-trial.md)
- 被りの島の補正の段階 `off|cut|phrase|cross` の比較は、試験変数 `KIKIGAKI_TRIAL_ISLAND` を持つコミット `66be821` のビルドで行う。採用は `cross` で、試験変数は廃止した。条件・凍結との整合・比較結果は [被りの島の補正を段階的に強める試験](records/speaker-overlap-islands.md)
- 廃止した `KIKIGAKI_TRIAL_ALIGNER` ・ `KIKIGAKI_TRIAL_FREEZE` ・ `KIKIGAKI_TRIAL_ISLAND` は、指定すると録音を始めずに止まる

## テスト

- CIは `swift test` の終了コードに加え、Swift Testingの成功集計と期待件数を検査する。
    - 件数: `swift test list` のJSONイベントからテスト関数を毎回数える。suiteと引数ごとのケースは数えない。スキップ・既知問題も1関数として含める。
    - ローカルのログ検査: `bash scripts/check-swift-test-summary.sh /tmp/swift-test.log <期待件数>`。
    - 理由: AppKitの入れ子のRunLoopが外側のメインループを止めると、集計前に終了コード0で抜けうる。
    - 一覧の取得: 標準出力も欠けることがあるため、`--event-stream-output-path` で直接保存されたJSONを使う。空の一覧・不正なJSONもCIを失敗にする。
- `KIKIGAKI_UI_CAPTURE=<出力先> swift test --filter TranscriptTextScaleAppTests`: 書き起こしとAIの行、議事録・ボードを420pt・600ptの全8倍率で検証し、PNGへ撮影する。
    - 通常実行: 100%と200%で、対象の拡大・対象外の固定サイズ・検索強調・閲読位置・保存幅を確認する。全段階の撮影と周辺画面の巡回は行わない。
    - 出力: AIの行を含む画像は出力先直下、書き起こし本体と議事録・ボードの画像は `review/` に置く。
    - 比較用の入力: `KIKIGAKI_UI_FIXTURE=<使い捨てディレクトリ>` を添えると、同じパスの議事録で別ビルドと比較できる。ディレクトリは事前に用意する。
- `KIKIGAKI_MERMAID_CAPTURE=<出力先> swift test --filter MermaidScaleTests`: flowchart・mindmap・timeline・sequenceを100%・125%・150%・200%で検証する。
- `KIKIGAKI_PROMPT_HINT_CAPTURE=<出力先> swift test --filter PromptHintSheetTests`: 手動実行・自動実行・録音開始シートを、毎回付く指示のある宛先とない宛先で撮影する。
    - 録音開始: 自動送信と手動送信の宛先をそれぞれ切り替えて撮る。
    - 出力: `/tmp` 配下だけにPNGを置く。環境変数がない通常のテストでは撮影しない。
- `KIKIGAKI_DIAGRAM_CAPTURE=<出力先> swift test --filter DiagramInteractionTests`: 議事録と旧ボード本文のMermaid図を文字100%・200%で撮る。
    - 撮影: 選択前、図200%、図50%、ドラッグ後。通常のテストでは撮らない。
    - 続きの表示: 右へ伸びる図、下へ伸びる図、両方へ伸びる図、小さい図の選択前・「全体」後・ドラッグ後を文字100%・200%で撮る。`/tmp` 配下へだけ保存する。
    - 更新の撮影: 縦に伸びるボードの更新前、更新後、選択中、Esc後も撮る。未選択・選択中・選択解除後の更新を含む。
    - 目次との配置: 議事録・ボードの両タブで、図をペイン上端に置き、目次の開閉を100%・200%で撮る。狭いペインも含む。
    - 保存: 使い捨て議事録、倍率変更後と再描画後のPNG、SVGの計測値。
    - 理由: 100%の画素一致を比較するため、撮影は非可逆圧縮しない。
- `KIKIGAKI_BOARD_CANVAS_CAPTURE=/tmp/kikigaki-board-canvas swift test --filter BoardCanvasTests`: 30・60ノードの状態色付きボードとミニマップを文字100%・200%で撮る。30ノードの初期表示・フォーカス・ズーム中の更新前後、5状態のカード本体、旧ボードの複数図と本文も撮る。
- `KIKIGAKI_BOARD_SEARCH_CAPTURE=/tmp/kikigaki-board-search swift test --filter BoardSearchTests`: 30ノードの検索前・1件目・2件目を文字100%・200%で撮る。保存先は `/tmp` 配下だけ。
- `KIKIGAKI_BOARD_FOCUS_CAPTURE=/tmp/kikigaki-board-focus swift test --filter BoardFocusTests`: 通常・now・done・holdの四隅ブラケットを等倍と全体表示で撮る。保存先は `/tmp` 配下だけ。
- `KIKIGAKI_BOARD_PERF_CAPTURE=/tmp/kikigaki-board-performance/before.json swift web/minutes/measure-canvas.swift`: 30・60ノードの入力中のフレーム間隔と処理時間を使い捨てJSONへ記録する。保存先は `/tmp` 配下だけ。
    - 計測資産の切替: `KIKIGAKI_BOARD_PERF_ASSETS=<絶対パス>`。`measure-variants.mjs`で生成した `/tmp` 配下の資産だけ指定できる。
    - 保存: `/tmp` 配下だけへ使い捨てMarkdownと画素比較用のPNGを書き出す。通常のテストでは撮影しない。
- `KIKIGAKI_BOARD_APPKIT_PERF=/tmp/kikigaki-board-appkit .build/debug/Kikigaki`: DEBUGの本物の書き起こしウィンドウで、AppKitの入力配送を通してキャンバスを比較計測する。
    - 詳細: [議事録の描画と検索](minutes-rendering.md#appkitの入力配送を通したキャンバス計測)。秒数・反復・配送確認・60Hz制限の診断用フラグも同節を参照する。
- `KIKIGAKI_TEST_SPEECH=1 swift test --filter DiarizationTests`: 通常はスキップする実Apple Speechの結合テストも実行できます。マイクを使わず無音を入力し、話者モデルの呼出ゼロ・会議ごとの切替を確認します。
- `KIKIGAKI_TEST_AUDIO_OUTPUT=1 swift test --filter UtterancePlaybackAppTests`: 通常はスキップする発言の再生の結合テストも実行する。音声の出力装置が要り、無音のWAVを実際に流して、切替・自動停止・古い完了通知の破棄を確かめる。仕様は [発言ごとの音声再生](utterance-playback.md)
- 環境変数 `KIKIGAKI_TEST_DIARIZATION=1 swift test --filter SpeakerDiarizerTests`: 実モデルで短い入力とchunk境界の末尾処理を確かめる。初回はモデルを取得する
- `KIKIGAKI_TEST_SCREEN_PREVIEW=1 swift test --filter StartSheetTests`: 通常はスキップする、実機のディスプレイを撮る開始シートのプレビューの確認も実行する。実行する端末に画面収録の許可が要る。`KIKIGAKI_START_SHEET_CAPTURE` を添えると、実際の画面が写ったシートも撮るので、画像を外へ出さない
- 開始シートの見た目は `KIKIGAKI_START_SHEET_CAPTURE=<出力先> swift test --filter StartSheetTests` でPNGへ撮り、モックと突き合わせます。
- 手動宛先とフッターは `KIKIGAKI_VOICE_CAPTURE=<出力先> swift test --filter DestinationFooterTests` で撮ります。
    - 解像度: 1ptあたり1pxと2pxで撮る。2xの画像名には `-2x` を付ける。
    - 幅: 親窓を420pt・600ptにする。開始シート自体は仕様どおり640pt固定。
    - 内容: 自動の返事待ち、要返答・警告あり、手動の返事待ち、両方未指定、停止後の2段フッター。準備中と両方の返事待ちも撮る。開始シートは予約と手動宛先ありを撮る。
- 利用者向けサイトの画像は `KIKIGAKI_SITE_CAPTURE=<出力先> swift test --filter SiteCaptureTests` で撮る。開始シート・フッター・画像レーン・画面の記録のメニュー・AIエージェントとのやりとり・録音と書き起こしの操作を2倍の画素のPNGへ書き出す。
    - 入力: `KIKIGAKI_SITE_AVATARS=<フォルダ>` に宛先のアバター `相談.webp` `議事録.webp`、`KIKIGAKI_SITE_SLIDES=<フォルダ>` に画像レーンへ写す画面の `.webp` を名前順に6枚置く。写す画面は公開してよいものだけにする
        - 画面の素材: 公開しているスライド `tadashi-aikawa/open-slide-slides` の `kikigaki-intro` の2・4・6・7・8・10枚目。クリックで出す要素を全部出した形を1920×1080で書き出す。名前順で読むので、`02.webp` `04.webp` のようにページ番号を2桁で付ける。ウィンドウ名の「KIKIGAKI — 声をすべてドキュメントに」はこのデッキの題
        - 開始シートのディスプレイの画像: `KIKIGAKI_SITE_SLIDES` の名前順で最初の1枚を、全画面のスライドのように上下を黒くして使う
    - ディスプレイ名: 内蔵ディスプレイの `Built-in Retina Display` に固定する。実機の外付けディスプレイの型番を写さない
    - 開始シートのラジオとチェックは、アプリを前面に出さずに操作中の青で描く。撮影の指定があるときだけ、開始シートのウィンドウのクラスでキーの判定を差し替える
    - 画像レーンは同じ会議を3つの形で撮る。畳んだ形 `screen-lane`、「+2枚」を開いた形 `screen-lane-expanded`、レーンを広げた形 `screen-lane-wide`
    - 画面の記録のメニュー `screen-menu` は、`KIKIGAKI_SITE_MENU=1` を添えたときだけ撮る。本物のメニューを画面に一瞬出して `screencapture -l` で撮るので、撮る間はMacへ触らない
        - 理由: メニューは画面に出さないと描けない。操作が入るとメニューが閉じる
        - 実行する端末に画面収録の許可が要る
    - AIエージェントとのやりとり: 宛先「相談」との会話
        - `ai-question`: 確認質問の「要返答」の行。書き起こしウィンドウごと撮る
        - `ai-replacements`: 返事の下の辞書の提案2件と、フッターの「要判断」。書き起こしウィンドウごと撮る。依頼と手動の宛先は、どちらも辞書の提案を有効にした形にそろえる
        - `replacement-review`: 「要判断」から開いた提案の一覧。ポップオーバーの中身だけを撮る
        - `alert-panel`: 2件を積んだアラートのパネル。パネルの中身だけを撮る
            - 撮る間、本物のパネルがディスプレイの上に一瞬出る
    - 録音と書き起こしの操作
        - `dictionary-register`: 「辞書に登録…」のシート。登録先はプロジェクトの辞書。シートの中身だけを撮る
            - シートの背景は透けるので、変換の前に書き起こしウィンドウの背景色 `#F5EAD9` へ重ねる。透けたままだと、サイトで拡大したときに暗い背景へ黒い文字が乗る
        - `speaker-filter`: 森で絞り込んだ書き起こしウィンドウ
        - `next-meeting`: 次の会議の予約が1件ある開始シート
    - 切り出し: 開始シートは四辺を32px切る。`earphones.webp` はその上端から486px。フッターは幅479ptで撮り、左12px・上2pxから934×100px。`next-meeting` は左32px・上28pxから760×228px。`screen-lane` とメニュー、AIエージェントとのやりとり、`dictionary-register` と `speaker-filter` は切らない
        - `screen-lane-expanded`: 上350pxから1318×1082px。森の発言から、開いたトレイの次の画像まで
        - `screen-lane-wide`: 上端から2080×1178px。「+2枚」のトレイまでで、下の「最新の発言へ」を写さない
        - `teaser-replacements`: `ai-replacements` の上130pxから1200×860px。サイトのトップで使う
    - 変換: `cwebp -q 92 -m 6 -sharp_yuv`。`site/public/captures/` へ置く
        - メニューは `-exact` を足し、角の透明な所を保つ
- `KIKIGAKI_PROMPT_HINT_HOVER=1 swift test --filter PromptHintHoverTests`: 本物の書き起こし窓へシートを付け、実カーソルを移動して毎回付く指示の標準ツールチップを確かめる。
    - 対象: 開始シートの自動送信と手動送信、手動実行シート、自動実行シート。非アクティブ・非キーの窓で修正前の非表示、修正後の長文表示と画面内配置を検査する。
    - 実行: 修正前後の条件をDEBUG版の別プロセスで確認する。
        - データ: 内部の `KIKIGAKI_PROMPT_HINT_HOVER_OUTPUT` には `/tmp` 配下の使い捨てデータ置き場を渡す。
        - 比較: 内部の `KIKIGAKI_PROMPT_HINT_HOVER_BASELINE=1` では、非アクティブ時の許可を付けない窓を表示する。
    - 操作: マウスを一時的に動かし、終了時に元へ戻す。他のUIテストと同時には実行しない。
    - 撮影: `KIKIGAKI_PROMPT_HINT_CAPTURE=/tmp/kikigaki-prompt-hint` を添えるとツールチップを撮る。PNGは描画キャッシュの中間物とし、確認用に非可逆WebPへ変換する。
- 撮影用の環境変数: 次の変数は、値に出力先を渡したときだけ、該当のテストがPNGを書き出す。指定しなければ何も書かない
    - `KIKIGAKI_UI_CAPTURE`: `HoverButtonTests` ・ `NarrowWindowTests` ・ `TranscriptTextScaleAppTests` ・ `TranscriptFilterWindowTests` ・ `ScreenLaneAppTests`
        - `ScreenLaneAppTests`: 画像レーンの1枚・2枚・畳んだ状態と開いた状態・イベントの行・文字200%・絞り込み・画面の行の無い会議を撮る
        - `KIKIGAKI_SCREEN_LANE_IMAGES=<画像のフォルダ>`: 生成した仮の画像の代わりに、そのフォルダの `.webp` と `.png` を名前順に9枚使う。試用の会議の `.captures/` を読むだけで、書き換えない
    - `KIKIGAKI_UI_CAPTURE`: `ScreenTargetHeaderTests`。ヘッダーの画面の記録の操作を、記録中・撮らない・一時停止中・撮れなくなった状態・長い名前で、820ptと600ptと420ptの幅で撮る。撮れなくなった状態はウィンドウ全体も撮る。メニューは撮らない
        - PNGは描画キャッシュの中間物とし、確認用に非可逆WebPへ変換する
    - `KIKIGAKI_UI_CAPTURE`: `ScreenIndicatorOverlayTests`。撮っている画面の印の、バッジと3通りの知らせを撮る。画面の上の位置は撮らない
        - 理由: テストの実行では、パネルは実際の画面に出ない。位置は枠の値で確かめる
    - `KIKIGAKI_UI_CAPTURE`: `AIAlertPanelTests`。AIのアラートのパネルを、1件・3件を積んだ形・長い本文・確認の保存の失敗と、畳んだバッジで撮る。画面の上の位置は撮らない
        - `KIKIGAKI_DEBUG_AI_AVATAR=<ローカルパスまたは画像URL>` を一緒に付けると、その画像のアバターの1件も撮る
    - `KIKIGAKI_TYPED_CAPTURE`: `TypedImageTests` ・ `TypedEntryTests`
    - `KIKIGAKI_MINUTES_CAPTURE`: `MinutesUpdateTests` ・ `MinutesPreviewTests` ・ `MinutesWebTests`。`KIKIGAKI_MINUTES_SAMPLE` を添えると `MinutesWebTests` が指定の議事録を撮る
    - `KIKIGAKI_EXCLUSION_CAPTURE`: `AudioExclusionAppTests`
    - `KIKIGAKI_LEVEL_CAPTURE`: `AudioLevelAppTests`
    - `KIKIGAKI_PATH_CAPTURE`: `MinutesWindowRevisionTests`
    - `KIKIGAKI_STATE_CAPTURE`: `DestinationFooterTests`。2段の宛先ボタンの状態を撮る
    - `KIKIGAKI_VOICE_RESOLVE_CAPTURE`: `AIResolutionRowTests`。`/tmp` 配下だけへ、要返答・声で返答済み・返答済みの行を100%と200%で撮る。PNGは描画キャッシュの中間物とし、確認用に非可逆WebPへ変換する
    - `KIKIGAKI_APPENDIX_CAPTURE`: `AIAppendixRowTests`。`/tmp` 配下だけへ、追記0件・1件・2件と返事到着後の行を100%と200%で撮る。PNGは描画キャッシュの中間物とし、確認用に非可逆WebPへ変換する
    - `KIKIGAKI_DIARIZATION_CAPTURE`: `DiarizationTests`
    - `KIKIGAKI_MICROPHONE_CAPTURE`: `MicrophoneSwitchUITests`。開始シートのマイク行と、切替の区切り行を撮る。実機のマイクは開かない
    - `KIKIGAKI_SPEAKER_CAPTURE`: `SpeakerPopoverTests` と `SpeakerIdentificationAppTests`。話者名の候補と、AIが付けた名前の点・話者一覧・根拠の行を撮る
        - 割当の演出: `SpeakerIdentificationAppTests` がコインの表・真横付近・裏・停止後と、複数枠の帯・画面外の話者・視差効果を減らす設定を撮る。回転は実際のCore Animationの時刻を止め、画面上の合成結果を撮る。PNGは撮影の中間物とし、確認用に非可逆WebPへ変換する。
    - `KIKIGAKI_UI_MENU_CAPTURE=1`: `AIViewTests` が宛先のメニューを撮る。`KIKIGAKI_UI_MENU_WIDTH` でウィンドウ幅を指定する。既定は600
    - `KIKIGAKI_UI_AVATAR=<画像>`: `AIProfileReviewTests` が宛先のメニューを画像付きで撮る
    - `KIKIGAKI_SCHEDULE_REVIEW_AI=<入力>`: `AIScheduleReviewTests` が、実herdrの保存済み会議を土台に自動送信のUIを撮る
- `KIKIGAKI_MINUTES_PERF=1`: `MinutesPerformanceTests` が4MiBの議事録の描画更新と検索を測る
- `KIKIGAKI_CLI_TEST_BINARY=<パス>`: `ReturnCommandTests` が別プロセスで起動する同梱CLIを差し替える。既定は `.build/debug/kikigaki-cli`
