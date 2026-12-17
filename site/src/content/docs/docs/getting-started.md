---
title: はじめに・インストール
description: KIKIGAKIのインストールから初めての録音まで
---

KIKIGAKIをインストールして、会議での会話や自分の声を録音してみましょう。
ここでは、書き起こしをMarkdownファイルに保存するまでの手順を紹介します。

## 動作環境

- macOS 26以降
- インターネット接続（初回に話者判別と文字起こしのモデルをダウンロードするため）

## インストール

ターミナルで次のコマンドを実行します。

```bash
brew install --cask tadashi-aikawa/tap/kikigaki
```

AIエージェントを会議に参加させるための `kikigaki-cli` も一緒にインストールされます[^cli]。

## 更新

1. メニューバーのKIKIGAKIのロゴから「アップデートを確認…」を選びます
2. 新しいバージョンがあれば「コマンドをコピーして終了」をクリックします。更新コマンドがクリップボードにコピーされ、KIKIGAKIが終了します
3. ターミナルにコマンドを貼り付けて実行します。更新が終わるとKIKIGAKIが起動します

```bash
brew update && brew upgrade --cask kikigaki && open -a KIKIGAKI
```

コマンドを直接実行する場合は、録音や書き起こしの結果が保存されたことを確認し、KIKIGAKIを終了してから実行してください。

Homebrewを使わずにインストールした場合は、「アップデートを確認…」の「リリースページを開く」から新しいバージョンを入手します。

1. 録音や書き起こしの結果が保存されたことを確認し、KIKIGAKIを終了します
2. ダウンロードした `KIKIGAKI.app` で、今の `KIKIGAKI.app` を置き換えます
3. KIKIGAKIを起動します

:::note
録音中や書き起こし中、または未保存の会議があるときは、ボタンに「コマンドをコピー」と表示されます。クリックしてもKIKIGAKIは終了しません。会議の記録を保存してからKIKIGAKIを終了し、コマンドを実行してください。
:::

## 初回起動

KIKIGAKIを起動すると、メニューバーにロゴが表示されます。Dockには表示されません。
ロゴをクリックして「ドキュメントを開く」を選ぶと、既定のブラウザでこのページを開けます。

初回は、話者判別と文字起こしのモデルをダウンロードします[^model]。
ダウンロードが終わる前に録音を開始すると、完了するまで「準備中」と表示されます。

## 最初の録音

1. メニューバーのKIKIGAKIのロゴをクリックして「開く」を選びます
2. 「録音を開始」をクリックします。録音開始シートで設定を確認し、「開始」をクリックします
3. 初回は、macOSの確認ダイアログでマイクの使用を許可します
4. マイクに向かって話します。発言が話者名とともに順次表示されます
5. 録音を停止します。書き起こしが `~/Documents/KIKIGAKI` にMarkdownファイルとして保存されます

<video src="/kikigaki/demos/transcription.mp4" aria-label="対面の会議を録音中の画面。左に書き起こし、右にAIエージェントが更新するボード" autoplay loop muted playsinline controls preload="metadata"></video>

書き起こしの読み方や話者名の修正方法は [録音と書き起こし](../recording/) で説明します。

## 設定ファイル

設定は `~/.config/kikigaki/config.toml` に書きます。
ファイルが無くても既定値で動くので、最初は作らなくてかまいません。
メニューバーのKIKIGAKIのロゴから「設定ファイルを開く」を選びます。ファイルがない場合は、KIKIGAKIがひな形を作成して開きます。

```toml
outputDir = "~/Documents/KIKIGAKI"
saveRecording = false # trueで録音WAVも残す
```

変更を保存したら、メニューバーのKIKIGAKIのロゴから「設定を再読込」を選びます。
設定項目の一覧は [設定リファレンス](../configuration/) を参照してください。

## 困ったとき

### 初回起動がブロックされる

KIKIGAKIは自己署名のアプリです。
システム設定 → プライバシーとセキュリティ → 「このまま開く」で許可してください。

### マイクを許可しなかった

システム設定 → プライバシーとセキュリティ → マイク で、KIKIGAKIを許可してください。

[^cli]: 使い方は [AIエージェントを会議に参加させる](../ai-participant/) で説明します。
[^model]: 話者判別は [Nemotron 3 Diarization](https://huggingface.co/FluidInference/nemotron-3-diarization-coreml) をHugging Faceから、文字起こしはApple Speechの日本語アセットをAppleから取得します。以降はMacに保存したモデルを使います。ダウンロード時に音声や書き起こしを送信することはありません。話者判別のモデルは `~/Library/Application Support/FluidAudio/Models/nemotron-3-diarization` に置きます。
