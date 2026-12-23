# 署名 (チーム・証明書・プロファイル)

2026-12-02 に Apple Developer Program (有料) へ登録した後の、署名の正の記録。証明書で困ったらまずここを見る。

## 使うチームと証明書

- チーム: `8MDSKG4HM9` (Shuya Izumi、Individual)。有料のチームで、Xcode のアカウントでは `isFreeProvisioningTeam = false` の方を選ぶ。個人チーム (Personal Team) の表示が残っていたら有料の方へ切り替える。個人チーム時代とチーム ID は同じなので、ID だけ見ても区別できない。
- 開発用証明書は全 Mac で同じ 1 枚だけを使う:
  - `Apple Development: izumisan2610@gmail.com (UZF24F3GLK)`
  - SHA-1: `5A08FE27AB374080C0F985BDF641365CDD87635C`、serial: `7EC304E6DEEE919178C939B95B01E5EF`
  - 期限: 2027-11-29 (2026-11-29 発行)
- `DEVELOPMENT_TEAM` は `Config/Local.xcconfig` (Git 管理外) で `8MDSKG4HM9` を指定する。両 Mac とも設定済み。

## なぜ 1 枚にそろえるか

Mac ごとに Xcode が証明書を作ると、古い証明書が失効し、失効した証明書で署名したアプリは起動しなくなる。個人チームでは有効な証明書が 1 枚しか持てなかったため互いに失効させ合い、2026-11-29 (署名できない) と 2026-12-02 (Host の署名が失効してマイクの許可が出ない) の障害になった。有料チームでも運用は変えず、1 枚を共有する。

## 共有の仕組み

- 正は nix-config の sops (`secrets/common.yaml` の `apple_development_p12` と `apple_development_password`)。PKCS#12 には発行元の中間証明書 (Apple Worldwide Developer Relations Certification Authority G3) も入れる。Xcode のない Mac には中間証明書が無く、入れないと取り込んだ ID が無効のままになる。
- `nix-darwin/modules/apple-development-signing.nix` の LaunchAgent (`org.nixos.apple-development-keychain`) が、ログイン時に専用キーチェーン `~/Library/Keychains/apple-development.keychain-db` へ取り込む。既にどこかのキーチェーンに同じ ID があれば取り込まない (m5 では Xcode が作った本人が login キーチェーンに居る)。
- 証明書を作り直したら、その Mac で秘密鍵ごと PKCS#12 で書き出し、`~/nix-config/secrets/README.md` の手順で sops の 2 値を差し替え、両ホストで nix-config を取り込んで `darwin-rebuild switch` する。

## 確認のしかた

- 署名するビルド (`just build-host`・`just build-pad`) は、Mac の画面にログインしたセッションのターミナルから実行する。ssh で入ったシェルからは証明書が 1 つも見えず (`0 valid identities found`)、証明書が正常でも `No signing certificate` で失敗する。
- 証明書は期限ではなく失効を見る。`security find-identity -v` は失効を見ず、失効した証明書も valid と出す (2026-12-02 に m1server で失効済みの 5 枚が valid と出た)。
- 失効は OCSP で見る: 証明書を PEM で書き出して `security verify-cert -c <pem> -p codeSign -R online`。`CSSMERR_TP_CERT_REVOKED` が失効。
- アプリ側は `spctl -a -vvv -t exec <app>` で同じ失効が出る。開発署名のアプリは公証されていないため `rejected` と出るのが通常で、失効とは別。
- 失効を確かめた証明書だけをキーチェーンから消す (`security delete-certificate -Z <SHA-1>`、秘密鍵ごと消すときは `security delete-identity -Z <SHA-1>`)。期限切れ・失効のどちらでもない証明書は消さない。

## プロファイル

- 有料チームでは開発プロファイルも 1 年になる (PadBridge の開発プロファイルは 2027-12-02 まで)。
- 個人チーム時代の 7 日プロファイルがローカルに残っていると、Xcode は期限内ならそれを使い続ける。`~/Library/Developer/Xcode/UserData/Provisioning Profiles/` から古いプロファイルを消し、`-allowProvisioningUpdates` 付きでビルドし直すと 1 年のプロファイルが作られる (2026-12-02 の実例)。

## 見張り

- `Scripts/check-signing.sh` が、キーチェーンの証明書と Host の署名の証明書の失効 (OCSP) と期限 (30 日前から)、PadBridge のプロファイルの期限を見て、問題があれば通知を出す。
- 両 Mac で、`Scripts/check-signing.sh` を `~/.local/share/padbridge/check-signing.sh` に、`Config/LaunchAgent.check-signing.plist` を `~/Library/LaunchAgents/dev.void2610.padbridge.check-signing.plist` に写し、毎日実行する。ログは `~/Library/Logs/padbridge-check-signing.log`。スクリプトを変えたら写し直す。
- リポジトリの中のスクリプトを直接は指さない。launchd から動かす bash は、Mac によっては「書類」フォルダを読めず、終了コード 126 (Operation not permitted) で毎回失敗する。

## してはいけないこと

- 各 Mac の Xcode で証明書を新規作成したままにしない。作ったら必ず共有の 1 枚を差し替え、古い証明書を消す。
- 秘密鍵や PKCS#12 のパスワードをリポジトリや会話に出さない。共有は sops の暗号化済みの値だけ。
