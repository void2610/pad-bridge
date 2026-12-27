# PadBridge Windows Host

iPad の PadBridge から Windows の画面を見て、クリックとキーボードで操作するための Host。
通信の決まりは Mac 版 Host と同じで、iPad アプリがそのままつながる。
マイク、Typeless、PC の音の再生は扱わない (iPad 側でも、Windows につないでいる間は
それらのボタンや設定を表示しない)。

使う人向けの手順は、ルートの README の「Windows PC で使う」にある。
exe を置いて起動し、初回は Windows のファイアウォールでプライベート ネットワークを
許可し、トレイに表示されるアドレスを iPad で選ぶか入力する。終わるときは
トレイメニューの「終了」。

## 構成

- `src/PadBridge.Windows.Core`: OS によらない部分。通信の JSON とフレーム、接続元の判定、
  受信確認によるフレーム破棄とビットレート調整、静止画の再送、ディスプレイの選択、
  キー変換、スクロール換算。
- `src/PadBridge.WindowsHost`: Windows 用 Host 本体。タスクトレイ常駐。
- `tools/PadBridge.TestClient`: iPad の代わりになるテスト用クライアント。
- `tools/PadBridge.TestWindow`: 全画面で表示し、届いた操作を記録するテスト用ウィンドウ。
- `scripts`: サービスの install / uninstall と、UAC の確認画面を出す確認用スクリプト。
- `tests/PadBridge.Windows.Tests`: 単体テスト。`golden-messages.json` は
  PadBridgeKit の `ControlMessage` を Swift の `JSONEncoder` で書き出した全メッセージで、
  JSON の形の正解データとして使う。

## 作り方の判断

- 言語は C# / .NET 10 (.NET 8 は 2026 年 11 月にサポートが終わった)。
  Windows.Graphics.Capture、Media Foundation、SendInput、DnsServiceRegister、
  トレイ常駐を同じ言語で扱えるため。対象は `net10.0-windows10.0.22621.0` (Windows 11)。
  SDK は PC にインストールせず、作業フォルダ (`Apps\WindowsHost\.dotnet`) に置く。
  配る exe は自己完結の単一ファイルにするので、実行する PC に .NET は要らない。
- 画面の取り込みは Windows.Graphics.Capture (カーソル表示あり、キャプチャ中の枠なし)。
  D3D11 VideoProcessor で拡大範囲の切り出しと NV12 変換をして、
  Media Foundation のエンコーダへ渡す。HEVC を優先し、作れなければ H.264 にする。
  低遅延のレート制御、フレームの並べ替えなし、キーフレーム要求に対応する。
- 入力は SendInput。座標は仮想デスクトップ全体に対する絶対座標で送るので、
  複数ディスプレイや拡大率が 100% でなくても物理座標の正しい位置に届く。
  修飾キーは Command を Win キー、Option を Alt キーに対応させる。
  iPad アプリは Windows につないでいる間、ハードウェアキーボードの ⌘ を Ctrl として
  送るので、⌘C などが Ctrl+C になり、⌘L が Win+L になってロックされることはない。
  Win キーはキーボード上部のバーの Win と「Windows のショートカット」から送る。
  ダブルクリックの位置合わせは押すときだけで、離すときは実際の位置のまま送る
  (短いドラッグを無かったことにしないため)。
  英数・かなは `VK_IME_OFF` / `VK_IME_ON` で IME を切・入する。英数ではキーボード配列を
  切り替えない。前面が日本語以外の配列のときだけ、かなで日本語配列への切り替えを依頼する
  (そうしないと `VK_IME_ON` が効かない)。変換中など切り替わらなければ、既定の IME
  ウィンドウへ `WM_IME_CONTROL` を時間切れ付きで送って直接入・切する。状態も同じ方法で読む。
  文字入力 (`insertText`) は Unicode のまま送り、改行だけ Enter キーで送る。
  キー入力の内容はログに残さない (確認用の `--input-log-only` を付けたときを除く)。
- 接続元は LAN と Tailscale の相手だけに絞る (Mac 版の `PeerAddressPolicy` と同じ判定)。
- 待ち受けポートは既定で 39610。OS に予約されていて開けない PC があるので、
  開けないときは決まった順 (29610、49610、…) の別のポートを試す。
  Bonjour は Windows 標準の `DnsServiceRegister` で `_padbridge._tcp` を、
  実際に開いたポートで、待ち受けに成功してから登録する。
  実際に待ち受けている LAN と Tailscale の IPv4 アドレスとポート、開けなかった理由は
  トレイのメニューに出る。アドレスはメニューから選んで「アドレス:ポート」の形で
  コピーできる。iPad 側は Bonjour で見つけた相手には知らされたポートでつなぎ、
  アドレスを手で入力するときも「アドレス:ポート」を受け付ける。
  登録に失敗しても待ち受けは続け、アドレスを直接指定すれば接続できる。
  IPv6 が無効な PC では IPv4 だけで待ち受ける。
- `HostStatus` には必須の項目を全部送り、`"platform": "windows"` を足す。
  この項目を知らない古い iPad アプリは読み飛ばし、新しい iPad アプリは
  項目が無い・null・未知の値を Mac として扱うので、古い Mac の Host との
  組み合わせも今までどおり動く。
- エンコーダの出力待ちが上限に達したまま 0.5 秒出力がなければ、待ちの記録を
  捨てて受け付けを再開し、次をキーフレームにする。数フレームためてから出力する
  型や、続けてフレームを捨てる型で映像が永久に止まらないようにするため。
  出力が続いている間は捨てない。
- 3 本指スワイプは、左右が仮想デスクトップの切り替え、上はタスクビュー、
  下はデスクトップの表示。Dock の表示はスタートメニューを開く。
- 自動起動、レジストリ、ファイアウォールの設定は変更しない。
  通常起動でファイアウォールの確認画面が出たら、許可するかどうかは利用者が決める。

## UAC の確認画面も操作できる形 (サービス)

単体起動の Host は普通の権限で動くので、管理者の確認 (UAC) がセキュア デスクトップに
出ている間は、画面を取り込めず、入力も届かない (SendInput が拒否される)。
離れた場所から iPad だけで操作していると、そこで何もできなくなる。

そのための形として、SYSTEM の Windows サービスとして入れる方法がある。
UAC やサインイン、ファイアウォールの設定は変えず、「はい」を自動で押す仕組みも無い。
押すかどうかは iPad を持つ人が決める。

### 方式

- サービス `PadBridgeHost` (自動開始、SYSTEM) は通信や取り込みを自分ではせず、
  サインイン中のコンソールのセッションの `winsta0` に SYSTEM の実行プロセスを
  1 つ起動する。落ちたら間隔を空けて起動し直し、再起動・サインイン・
  セッションの切り替わりのあとも自分で立ち上がる。実行プロセスは
  Job object (KILL_ON_JOB_CLOSE) に入れるので、サービスのプロセスだけが
  落ちても実行プロセスが残らず、起動し直した 1 組だけが立ち上がる。
- 実行プロセスが通信・取り込み・エンコード・入力を受け持つ。取り込みは
  DXGI Desktop Duplication で、セキュア デスクトップを取り込めるのは
  LOCAL_SYSTEM のアプリだけという Microsoft の文書に基づく。カーソルは
  位置と形を受け取って自分で合成する (色の反転も再現する)。
  変換とエンコードは複製とは別の D3D11 デバイスで行い、画面は共有テクスチャで
  渡す。同じデバイスで変換すると VideoProcessor が画面の合成と同期して待つため。
  画面が止まっていてカーソルだけが動くときも、カーソルを合成したフレームを
  フレームレートどおりに送る (静止画の再送の 0.1 秒間隔には回さない)。
- 入力デスクトップ (Default と UAC の Winlogon) の切り替わりに追従する。
  切り替わっても iPad との接続と映像は切らず、取り込みを作り直して次を
  キーフレームにする。切り替わり直後に作った取り込みは今のデスクトップの
  フレームを出さないことがあるので、今のデスクトップで 1 枚写すまでは
  0.25 秒間隔で作り直し、写したら止める (動かない確認画面で作り直し続けない)。
  作り直した直後の 1 枚は、画面全体が入っていても LastPresentTime が 0 の
  ことがあるため、カーソルだけの更新と扱わず必ず写す。
  取り込みが一時的に失敗しても (ACCESS_LOST など) 作り直す。
  管理者で動く窓が前面のときも操作できる。通常のデスクトップ (Default) に
  出る「Windows セキュリティ」の資格情報ダイアログ (CredentialUIBroker) も同じで、
  SYSTEM の実行プロセスが画面を取り込み、入力を送れる。IME の切り替え・状態の読み取り・
  表示ディスプレイの切り替えは今までどおり (IME は通常のデスクトップのときだけ)。
- ロック画面とサインイン画面は対象外。デスクトップの名前だけでは UAC と
  区別できない (どちらも Winlogon) ので、セッションのロック状態と前面の
  プロセス (`consent.exe` かどうか) と、そのデスクトップに見える窓で見分ける。
  前面の窓が切り替わりの瞬間に取れなくても、consent.exe の窓があれば UAC として
  続けるので、「ロック中」の表示が点滅しない。LogonUI の窓が見えるときと、
  分からないときはロック扱いにする。
  ロック中は今と同じくロック中と知らせ、画面も入力も渡さない。
- トレイの表示は付けない。状態はサービスの状態と
  `C:\Program Files\PadBridge\logs\` のログで見る。Bonjour にも登録しない
  (LAN には開かないため)。iPad からは Tailscale の名前かアドレスでつなぐ。
  既存の iPad / iPhone アプリのままで使える。
- 単体起動も今までどおり動く。単体起動では UAC の間はロックと同じ扱いになり、
  戻ると映像が再開する。

### だれが接続できるか

つながった相手は管理者の「はい」を押せるので、単体起動よりずっと狭くする。

- 待ち受けるのは Tailscale のアドレスだけで、LAN には開かない。
- 接続のたびに `tailscale whois` と `tailscale status` で tailscaled に問い合わせ、
  「この PC と同じ利用者」かつ「OS が iOS」の端末だけを通す。名前では決めない
  (同じ名前の端末が複数ありうる)。ほかの端末は、管理者だけが書ける設定ファイル
  (`C:\Program Files\PadBridge\service-config.json`) の `allowedStableIds` に
  変わらない識別子 (StableID) で書いたものだけを通す。
  確かめられない、時間切れ、Tailscale が止まっているときは断る。
- ループバックと、この PC 自身のアドレスからの接続は断る。この PC の普通の
  プログラムが Host につないで自分で UAC を許可する抜け道を作らないため。
  普通の権限のプロセスから SYSTEM 側へ、入力や設定を渡す口
  (パイプ、ファイル、ウィンドウメッセージなど) も無い。
- 実行ファイルは Program Files に置き、管理者だけが書けることをサービスの
  開始時と実行プロセスの起動時に確かめる。単一ファイル exe の展開先、DLL の
  検索、一時フォルダ、設定、ログも、普通の利用者が差し替えたりリンクで
  誘導したりできる場所を SYSTEM に使わせない。外部のコマンド
  (`tailscale.exe`) は絶対パスで呼ぶ。
- キーと文字の内容はログに残さない。届いたデータは種類ごとに長さの上限を付け、
  名乗る前の接続と接続元の確かめの同時数にも上限を付ける。

### 入れ方と戻し方

配る exe を作ってから、管理者の PowerShell で install スクリプトを実行する。

```powershell
dotnet publish Apps\WindowsHost\src\PadBridge.WindowsHost -c Release -r win-x64 --self-contained true `
  -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true `
  -p:PadBridgeCommit=<コミット> -o publish
.\Apps\WindowsHost\scripts\install-service.ps1 -ExePath .\publish\PadBridge.WindowsHost.exe -AddFirewallRule
```

install は、今の Host (`%LOCALAPPDATA%\Programs\PadBridge`) のうち
入れ替えるポート (既定 29610) を待ち受けている 1 つだけを止めて、
そのポートを引き継ぐ。同じ exe が別のポートで動いていても止めない。
実行プロセスが 60 秒以内に Tailscale のアドレスで
待ち受けなければ失敗として元に戻し、元の Host をサインイン中のセッションの
普通の権限で、今の起動の引数のまま起動し直して、待ち受けまで確かめる。
戻し方は一時的なスケジュール タスクでサインイン中の利用者として起動し、
タスクはすぐ消す。タスクの実行時間の制限は無し (PT0S) で優先度は普通にする。
戻し方が使えるかは、元の Host を止める前に、空いている別のポートで
元の Host を実際に起動し、セッション・整合性レベル・待ち受けまで見てから
終わらせて確かめる。確認だけを走らせるには `-CheckLegacyRestartOnly` を付ける
(止める対象の PID も表示する)。

途中で SSH が切れても最後まで進むよう、`-Detached` を付けると一時的な
スケジュール タスクで切り離して install を走らせ、経過を `-LogPath`、
結果を `-ResultPath` のファイルに残す (省略時は `%ProgramData%\PadBridge` の下)。
タスクは S4U (SYSTEM から実行したときは SYSTEM)・最高の権限でセッション 0 に
置くので、利用者の画面に窓は出ず、閉じられて途中で止まることもない。
起動用ファイルは管理者だけが書ける `%ProgramData%\PadBridge` の下に置き、
普通の権限で先に作られていたフォルダは権限を固め直し、親フォルダと
ファイル自体の権限を確かめてから起動する。
`-SimulateListeningFailure` は試験用で、待ち受けを確かめたあとにわざと
失敗させ、元の Host へ戻す道を通しで試すために使う。
更新に失敗したときは
前の版のサービスに戻し、その待ち受けまで確かめる。
スクリプトは `scripts` フォルダごと使う (`LegacyHost.ps1` が必要)。
ファイアウォールの規則は
`-AddFirewallRule` を明示したときだけ足す (受信・プライベート ネットワークだけ。
既存の規則が古い exe のパスに付いている場合に、新しい exe へ同じ範囲で足すため)。
ほかの端末を通したいときは `-AllowedStableId <StableID>` を足す
(StableID は `tailscale status --json` や `tailscale whois --json <アドレス>` で分かる)。

元の Host を止めずに横に入れて確かめることもできる。別のポートを使い、
ファイアウォールの規則は足さない。この PC 自身からの接続は断られる。

```powershell
.\Apps\WindowsHost\scripts\install-service.ps1 -ExePath .\publish\PadBridge.WindowsHost.exe -SideBySide -Port 29611
```

戻すときは管理者の PowerShell で uninstall スクリプトを実行する。
足したもの (サービス、足したファイアウォールの規則、Program Files の下の置き場所)
を全部消す。`-RestartLegacyHost` を付けると今までの Host を一時的な
スケジュール タスクでサインイン中のセッションの普通の権限で起動し直し、
待ち受けまで確かめる (すでに動いていれば起動し直さない。タスクはすぐ消す)。

```powershell
.\Apps\WindowsHost\scripts\uninstall-service.ps1 -RestartLegacyHost
```

### 確かめ方

- 単体テストには、接続元の判定 (同じ利用者の iOS、一覧の識別子、ループバック、
  自分のアドレス、確かめられない相手)、UAC とロックの見分け、デスクトップの
  切り替わり、設定の読み込み、受信の上限が入っている。
- 普通の権限の単体起動で DXGI の取り込みとカーソルの合成を試すには
  `--capture duplication` を付ける (通常のデスクトップが相手)。
- サービスを入れた後の UAC の確認は、`scripts\Test-UacPrompt.ps1` で無害な
  Windows 標準のプログラム (メモ帳) の確認画面を出し、iPad から画面が見えて
  押せるか、ロック中は画面も入力も渡らないか、再起動とサインインのあとに
  自分で立ち上がるかを見る。時間切れでもメモ帳と確認画面は片付く。

## ビルドと実行

.NET SDK 10 が要る。PC にインストールせず、作業フォルダの中に置く場合は
[dotnet-install スクリプト](https://learn.microsoft.com/ja-jp/dotnet/core/tools/dotnet-install-script) で
`Apps\WindowsHost\.dotnet` に入れる。

```powershell
Invoke-WebRequest https://dot.net/v1/dotnet-install.ps1 -OutFile dotnet-install.ps1
.\dotnet-install.ps1 -Channel 10.0 -InstallDir Apps\WindowsHost\.dotnet
$env:Path = "$PWD\Apps\WindowsHost\.dotnet;$env:Path"
```

NuGet のキャッシュを作業フォルダの中に置く場合は `NUGET_PACKAGES` をそのフォルダに向ける。

```powershell
dotnet build Apps\WindowsHost\src\PadBridge.WindowsHost -c Release
Apps\WindowsHost\src\PadBridge.WindowsHost\bin\Release\net10.0-windows10.0.22621.0\PadBridge.WindowsHost.exe
```

ビルドしたコミットを iPad と突き合わせる場合は、ビルド時に渡す。

```powershell
dotnet build Apps\WindowsHost\src\PadBridge.WindowsHost -c Release -p:PadBridgeCommit=<コミット>
```

### 配る exe (.NET の無い PC でもそのまま起動できる単一ファイル)

自己完結の単一 exe を作る。できた exe 1 つだけを置けば起動できる。

```powershell
dotnet publish Apps\WindowsHost\src\PadBridge.WindowsHost -c Release -r win-x64 --self-contained true `
  -p:PublishSingleFile=true -p:IncludeNativeLibrariesForSelfExtract=true `
  -p:PadBridgeCommit=<コミット> -o publish
publish\PadBridge.WindowsHost.exe
```

起動オプション:

- `--loopback`: ループバックだけ待ち受け、Bonjour に登録しない。動作確認用。
- `--port <番号>`: 待ち受けポート。既定は 39610。開けないときは決まった順の別のポートを試す。
- `--host-name <名前>`: iPad に表示する名前。既定はコンピュータ名。
- `--console`: コンソールで実行する (Ctrl+C で終了)。
- `--log <パス>`: ログの書き出し先。
- `--settings <パス>`: 設定ファイルの場所。既定はユーザープロファイル配下。
  選んだディスプレイはここに覚える。
- `--input-log-only`: 確認用。届いた操作を SendInput、PostMessage、WM_IME_CONTROL、
  SetWindowPos などに一切渡さず、送るはずだった内容 (ボタン、画面上の位置、仮想キー、
  スキャンコード、修飾キー、文字) をログに書くだけにする。
- `--input-only-process <プロセス ID>`: 確認用。前面のウィンドウがそのプロセスのもので、
  クリックやスクロールの位置がそのウィンドウの中にあり、かつその位置の一番上の
  ウィンドウもそのプロセスのものであるときだけ入力を渡す。1 回でも外れたら、その入力を
  捨て、押したままのキーとボタンを離し、以後の入力を全部止めてログに理由を書く
  (止まったあとは Host を起動し直すまで入力を渡さない)。Win キーや Alt+Tab、
  Alt+Space、Ctrl+Esc、Print Screen などシステム全体に効くキーは渡さずログだけにする。

- `--capture <graphics|duplication>`: 画面の取り込み方。既定は graphics
  (Windows.Graphics.Capture)。duplication は DXGI Desktop Duplication で、
  サービスの実行プロセスが使う。単体起動でも通常のデスクトップで試せる。
- `--service` / `--agent`: サービスとその実行プロセス用。手で起動するものではない
  (入れ方は上の「UAC の確認画面も操作できる形」)。

どちらも指定しない普段の起動の動作は変わらず、キー入力の内容はログに残らない。
知らない起動オプションがあると、読み違えたまま通常起動しないよう終了する。

単体テスト:

```powershell
dotnet run --project Apps\WindowsHost\tests\PadBridge.Windows.Tests -c Release
```

## 動作確認

テスト用ウィンドウを全画面で開き、Host をループバックだけ・入力はログのみで起動して、
テスト用クライアントや iPad シミュレータから映像の受信と操作の送信を行い、
操作が Host のログに「送るはずだった内容」として出ることで確かめる。
この形では PC に入力が一切届かない。実際に SendInput で届くことを確かめる場合は、
テスト用ウィンドウのプロセス ID を `--input-only-process` に指定し、
テスト用ウィンドウが前面で全画面に表示されていることを確かめてからつなぐ。

```powershell
dotnet build Apps\WindowsHost\tools\PadBridge.TestWindow -c Release
dotnet build Apps\WindowsHost\tools\PadBridge.TestClient -c Release
Apps\WindowsHost\tools\PadBridge.TestWindow\bin\Release\net10.0-windows10.0.22621.0\PadBridge.TestWindow.exe --log test-window.log
Apps\WindowsHost\src\PadBridge.WindowsHost\bin\Release\net10.0-windows10.0.22621.0\PadBridge.WindowsHost.exe --loopback --input-log-only --log host.log
Apps\WindowsHost\tools\PadBridge.TestClient\bin\Release\net10.0\PadBridge.TestClient.exe --host 127.0.0.1 --duration 18 --out out --actions actions.json
```

テスト用クライアントは受信した映像を Annex-B 形式で保存するので、
ffmpeg でデコードして画像として確かめられる。
操作の並びは `actions.json` に、映像開始からの遅延と ControlMessage の JSON で書く。
