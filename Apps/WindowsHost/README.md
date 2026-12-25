# PadBridge Windows Host

iPad の PadBridge から Windows の画面を見て、クリックとキーボードで操作するための Host。
通信の決まりは Mac 版 Host と同じで、今の iPad アプリがそのままつながる。
マイク、Typeless、PC の音の再生は扱わない。

## 構成

- `src/PadBridge.Windows.Core`: OS によらない部分。通信の JSON とフレーム、接続元の判定、
  受信確認によるフレーム破棄とビットレート調整、静止画の再送、ディスプレイの選択、
  キー変換、スクロール換算。
- `src/PadBridge.WindowsHost`: Windows 用 Host 本体。タスクトレイ常駐。
- `tools/PadBridge.TestClient`: iPad の代わりになるテスト用クライアント。
- `tools/PadBridge.TestWindow`: 全画面で表示し、届いた操作を記録するテスト用ウィンドウ。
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
  英数・かなは `VK_IME_OFF` / `VK_IME_ON` で IME を切・入する。英数ではキーボード配列を
  切り替えない。前面が日本語以外の配列のときだけ、かなで日本語配列への切り替えを依頼する
  (そうしないと `VK_IME_ON` が効かない)。変換中など切り替わらなければ、既定の IME
  ウィンドウへ `WM_IME_CONTROL` を時間切れ付きで送って直接入・切する。状態も同じ方法で読む。
  文字入力 (`insertText`) は Unicode のまま送り、改行だけ Enter キーで送る。
  ダブルクリックは、時間内・16pt 相当以内の 2 回目を 1 回目と同じ位置で押す。
  キー入力の内容はログに残さない。
- 接続元は LAN と Tailscale の相手だけに絞る (Mac 版の `PeerAddressPolicy` と同じ判定)。
- 待ち受けポートは既定で 39610。OS に予約されていて開けない PC があるので、
  開けないときは決まった順 (29610、49610、…) の別のポートを試す。
  Bonjour は Windows 標準の `DnsServiceRegister` で `_padbridge._tcp` を、
  実際に開いたポートで、待ち受けに成功してから登録する。
  実際のアドレスとポート、開けなかった理由はトレイのメニューに出る。
  登録に失敗しても待ち受けは続け、アドレスを直接指定すれば接続できる。
  IPv6 が無効な PC では IPv4 だけで待ち受ける。
- `HostStatus` には必須の項目を全部送り、`"platform": "windows"` を足す。
  今の iPad は読み飛ばす。
- 3 本指スワイプは、左右が仮想デスクトップの切り替え、上はタスクビュー、
  下はデスクトップの表示。Dock の表示はスタートメニューを開く。
- 自動起動、レジストリ、ファイアウォールの設定は変更しない。
  通常起動でファイアウォールの確認画面が出たら、許可するかどうかは利用者が決める。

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

単体テスト:

```powershell
dotnet run --project Apps\WindowsHost\tests\PadBridge.Windows.Tests -c Release
```

## 動作確認

テスト用ウィンドウを全画面で開き、Host をループバックだけで起動して、
テスト用クライアントから映像の受信と操作の送信を行う。

```powershell
dotnet build Apps\WindowsHost\tools\PadBridge.TestWindow -c Release
dotnet build Apps\WindowsHost\tools\PadBridge.TestClient -c Release
Apps\WindowsHost\tools\PadBridge.TestWindow\bin\Release\net10.0-windows10.0.22621.0\PadBridge.TestWindow.exe --log test-window.log
Apps\WindowsHost\src\PadBridge.WindowsHost\bin\Release\net10.0-windows10.0.22621.0\PadBridge.WindowsHost.exe --loopback --log host.log
Apps\WindowsHost\tools\PadBridge.TestClient\bin\Release\net10.0\PadBridge.TestClient.exe --host 127.0.0.1 --duration 18 --out out --actions actions.json
```

テスト用クライアントは受信した映像を Annex-B 形式で保存するので、
ffmpeg でデコードして画像として確かめられる。
操作の並びは `actions.json` に、映像開始からの遅延と ControlMessage の JSON で書く。
