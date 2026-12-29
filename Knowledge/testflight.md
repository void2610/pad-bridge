# TestFlight の内部配信

PadBridge の iPad・iPhone 版は共通のアプリなので、同じビルドを 1 回アップロードする。PadBridge Host (Mac 版) は TestFlight の対象外。

## GitHub Actions で検証・配信する

1. 配信する変更をテストして main に取り込み、同じクリーンなコミットから `just build-host` で Host を作る。Host のビルド表示を確認する。配信時は `git describe --always --dirty` と一致し、未コミットの変更がないことが必要。
2. App Store Connect で PadBridge (`dev.void2610.padbridge.pad`) の最大ビルド番号を調べ、これより大きい未使用の `YYYYMMDDnn` を用意する。2026-12-29 に `0.1.0 (2026122901)` の内部配信を確認済み。
3. Actions → PadBridge TestFlight → Run workflow で main とビルド番号を選ぶ。`upload` がオフなら署名せずに Release アーカイブを検査する。プロジェクト定義か配信手順を変えた PR でも同じ検査が走る。
4. 内部配信する場合は `host-revision` に対応する Host のビルド表示を入れ、`upload` をオンにして一度だけ実行する。書庫の `PadBridgeCommit` と iPhone・iPad の両方が入った `UIDeviceFamily` を照合する。

[呼び出し元](../.github/workflows/testflight.yml) は [共通ワークフロー](https://github.com/void2610/unity-coding-standards/blob/59574cda0b8537ae287d6346d0bbec04f35523fe/.github/workflows/testflight.yml) をコミット指定で使う。アプリ固有の準備と検査は `.github/testflight/` に残している。

## 初回の配信設定

このリポジトリの Settings → Environments で `testflight` を作り、配信可能なブランチを main に制限する。次の環境 secrets を登録する。署名なしの検証では不要。

- `APPLE_TEAM_ID` と、配布専用の証明書を秘密鍵付きで書き出した `IOS_DISTRIBUTION_P12_BASE64`、そのパスワード `IOS_DISTRIBUTION_P12_PASSWORD`。
- 同じ証明書を含む PadBridge 専用の App Store Connect 配布プロファイル `IOS_APP_PROFILE_BASE64`。
- アップロード用の `ASC_KEY_ID`、`ASC_ISSUER_ID`、`ASC_KEY_P8_BASE64`。

[開発用の共有証明書](signing.md) は Mac に残す。秘密鍵やプロファイルの内容はログ・コミット・共有リポジトリに書かない。

## 配信できたことの確認

- Actions の送信成功は Apple が受理したことを示す。まだ端末からインストールできるとは限らない。再送する前に、App Store Connect の PadBridge → TestFlight で同じ番号の処理状況を確認する。
- 処理完了後、既存の内部テスターグループで対象ビルドが配信可能になっていることを確認する。iPad と iPhone の TestFlight で同じビルド番号が表示されればインストールできる。
- 接続プロトコルに変更があるときは、同じコミットの Mac 版も `just deploy-host` で更新する。接続中・音声入力中は通常のデプロイ手順が更新を止めるので、操作が終わってから実行する。
- 2026-12-15 の `42d1652` では Apple への内部テスト用アップロードを確認した。「別の端末が接続中です」の表示には、この変更以降の Mac 版と iPad・iPhone 版の両方が必要。

## 輸出コンプライアンスの申告

Apps/Pad/Info.plist の ITSAppUsesNonExemptEncryption = false は、独自の暗号や暗号ライブラリを使っていないことの申告。通信は NWParameters(tls: nil) の平文 TCP で、暗号化はしていない。この申告が無いと、アップロードに成功しても輸出コンプライアンスの回答待ちで止まり、TestFlight にビルドが出ないことがある。暗号を使うようになったら、この値をそのままにせず申告を見直す。
