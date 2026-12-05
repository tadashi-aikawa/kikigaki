# ロゴの管理

採用デザインは「会話フクロウ」。朱色の角丸タイルに、2つの吹き出しで作った生成りの顔と金のくちばしを合わせる。

## 元画像と配布用アイコン

- `Resources/kikigaki.png`: 1024×1024の透過PNG。READMEと派生画像の共通の元画像。
- `Resources/kikigaki.icns`: 16・32・128・256・512ポイントの各1倍・2倍画像を格納したアプリアイコン。

`bash scripts/make-icon.sh` でPNGからICNSを再生成する。通常のアプリビルドはコミット済みのICNSを同梱するため、画像生成ツールは不要。

アプリは [AppleのCFBundleIconFile](https://developer.apple.com/documentation/bundleresources/information-property-list/cfbundleiconfile) でICNSを参照する。

## メニューバーのアイコン

メニューバーのアイコンも同じICNSを18ポイントで表示する。どの状態でもフクロウを出し、動作中は右下に9ポイントのバッジを重ねて状態を示す。

| 状態 | バッジ |
| --- | --- |
| 待機中 | なし |
| 準備中・保存中 | 文字色の輪 |
| 録音中 | 赤い点 |
| 一時停止中 | 文字色の丸から2本の棒を抜いたもの |

- フクロウを記号に置き換えない
    - 理由: 録音中にKIKIGAKIのアイコンが消えたように見え、メニューバーで見つけられない
- バッジの周りは1.5ポイントだけフクロウを透明に抜く
    - 理由: メニューバーの背景の色は壁紙とライト・ダークで変わるので、色で縁取ると浮く
- 文字色はメニューバーのライト・ダークに合わせて替わる
- 画像を同梱しない `swift run` では、フクロウの代わりに状態を示すシンボルを使う。待機中は波形

## 制作

内蔵 `image_gen` で採用案Cを参照画像として背景を除去し、`sips` で1024×1024へ変換した。再生成のたびに外観が変わる可能性があるため、通常のビルドでは画像生成を行わない。

使用した背景除去プロンプト:

> Remove background from this approved red owl app icon. Return RGBA PNG with TRUE transparent alpha pixels outside the red rounded square. The background must be transparent using the actual alpha channel, NOT painted checkerboard squares, NOT white, NOT gray. DO NOT DRAW A CHECKERBOARD. Preserve the approved red rounded square, owl eyes, ivory speech bubbles and gold beak exactly. Only the area outside the red rounded square is to be transparent. This is production asset background extraction, not a preview of transparency.
