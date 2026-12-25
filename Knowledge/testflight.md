# TestFlight の内部配信

PadBridge の iPad・iPhone 版は共通のアプリなので、同じビルドを 1 回アップロードする。PadBridge Host (Mac 版) は TestFlight の対象外。

## ビルドからアップロードまで

リポジトリのルートで実行する。Xcode に App Store Connect の権限がある Apple Account でサインインしておく。対象は App Store Connect の PadBridge (`dev.void2610.padbridge.pad`)。署名には既存の [チーム設定](signing.md) を使い、認証情報はコマンドやリポジトリに書かない。

1. 配信する差分をテストし、コミットする。作業ツリーに配信対象外の変更がないことを確認する。
2. App Store Connect に登録済みの番号を確認して、未使用で前回より大きいビルド番号を指定する。以下は実際にアップロードに成功した `0.1.0 (2026121501)` の例。次回は番号を置き換える。

```sh
set -eu
build_number=2026121501
rev=$(git rev-parse --short HEAD)
out="$PWD/build/TestFlight-$build_number"
test -z "$(git status --porcelain)"
mkdir -p "$out"

xcodebuild -project PadBridge.xcodeproj -scheme PadBridge \
  -configuration Release -destination 'generic/platform=iOS' \
  -archivePath "$out/PadBridge.xcarchive" -derivedDataPath "$out/DerivedData" \
  CURRENT_PROJECT_VERSION="$build_number" PADBRIDGE_COMMIT="$rev" \
  -allowProvisioningUpdates archive >"$out/archive.log" 2>&1

/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' -c 'Print :UIDeviceFamily' \
  "$out/PadBridge.xcarchive/Products/Applications/PadBridge.app/Info.plist"
```

アーカイブ内のビルド番号が指定と一致し、`UIDeviceFamily` に `1` (iPhone) と `2` (iPad) の両方があることを確認する。プロジェクト設定を変更した場合は、アーカイブ前に `just generate` で Xcode プロジェクトを更新する。

3. 同じシェルで次を実行する。内部テスト専用なので外部テスターや App Store には公開しない。

```sh
cat >"$out/InternalTestFlight.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>upload</string>
  <key>signingStyle</key><string>automatic</string>
  <key>manageAppVersionAndBuildNumber</key><false/>
  <key>testFlightInternalTestingOnly</key><true/>
</dict>
</plist>
PLIST

xcodebuild -exportArchive -archivePath "$out/PadBridge.xcarchive" \
  -exportPath "$out/Upload" -exportOptionsPlist "$out/InternalTestFlight.plist" \
  -allowProvisioningUpdates >"$out/upload.log" 2>&1
```

## 配信できたことの確認

- `upload.log` の `Upload succeeded.` と `EXPORT SUCCEEDED` は Apple に受理された証拠で、まだ端末からインストールできるとは限らない。再送する前に、App Store Connect の PadBridge → TestFlight で同じ番号の処理状況を確認する。
- 処理完了後、既存の内部テスターグループで対象ビルドが配信可能になっていることを確認する。iPad と iPhone の TestFlight で同じビルド番号が表示されればインストールできる。
- 接続プロトコルに変更があるときは、同じコミットの Mac 版も `just deploy-host` で更新する。接続中・音声入力中は通常のデプロイ手順が更新を止めるので、操作が終わってから実行する。
- 2026-12-15 の `42d1652` では Apple への内部テスト用アップロードを確認した。「別の端末が接続中です」の表示には、この変更以降の Mac 版と iPad・iPhone 版の両方が必要。

## 輸出コンプライアンスの申告

Apps/Pad/Info.plist の ITSAppUsesNonExemptEncryption = false は、独自の暗号や暗号ライブラリを使っていないことの申告。通信は NWParameters(tls: nil) の平文 TCP で、暗号化はしていない。この申告が無いと、アップロードに成功しても輸出コンプライアンスの回答待ちで止まり、TestFlight にビルドが出ないことがある。暗号を使うようになったら、この値をそのままにせず申告を見直す。
