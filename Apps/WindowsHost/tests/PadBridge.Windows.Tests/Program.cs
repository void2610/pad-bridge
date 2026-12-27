using System.Net;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using PadBridge.Windows.Core;

// PadBridgeKit の単体テストのうち、Windows 版でも同じ判断になるものを移したもの。
// 実行: dotnet run --project tests/PadBridge.Windows.Tests -c Release
// 失敗があれば終了コード 1。

var tests = new Tests();
tests.RunAll();
return tests.Failed == 0 ? 0 : 1;

sealed class Tests
{
    private int _passed;
    public int Failed { get; private set; }

    public void RunAll()
    {
        GoldenMessages();
        WireFraming();
        NalConversion();
        PeerAddresses();
        FlowControl();
        BitRate();
        StillRefresh();
        CursorFramePacing();
        CaptureSizes();
        Regions();
        DisplayLists();
        DisplaySelections();
        KeyMappings();
        ScrollWheels();
        ListenPortCandidates();
        SettingsRoundTrip();
        ClickSnapping();
        InsertTextSegments();
        InputSafetyGates();
        EncoderPendingWatchdogs();
        ReachableAddressSelection();
        ServicePeerDecisions();
        AccessMaskDecisions();
        DesktopClassifications();
        ServiceConfigs();
        SupervisorPolicies();
        InboundLimits();
        InputTelemetries();
        BuildCommitPolicies();
        Console.WriteLine($"passed={_passed} failed={Failed}");
    }

    private void Check(bool condition, string name)
    {
        if (condition)
        {
            _passed++;
        }
        else
        {
            Failed++;
            Console.WriteLine($"FAIL: {name}");
        }
    }

    private void Equal<T>(T expected, T actual, string name) =>
        Check(EqualityComparer<T>.Default.Equals(expected, actual), $"{name} (expected={expected} actual={actual})");

    // PadBridgeKit で実際に書き出した全メッセージ (golden-messages.json) と、書き出し・読み取りの両方を突き合わせる。
    // Swift の JSONEncoder はキーの順序が安定しないので、構造で比べる。
    private void GoldenMessages()
    {
        var path = Path.Combine(AppContext.BaseDirectory, "golden-messages.json");
        var golden = JsonNode.Parse(File.ReadAllText(path))!.AsObject();
        var status = new HostStatus(true, true, false, false, false, false);
        var statusNil = new HostStatus(false, false, true, false, false, null);
        var point = new NormalizedPoint(0.25, 0.75);
        var messages = new Dictionary<string, ControlMessage>
        {
            ["helloControl"] = new ControlMessage.Hello(ConnectionRole.Control, "iPad", 0, 0),
            ["helloVideo"] = new ControlMessage.Hello(ConnectionRole.Video, "", 2360, 1640),
            ["welcome"] = new ControlMessage.Welcome("PC", status),
            ["hostBusy"] = new ControlMessage.HostBusy(),
            ["hostBusyBy"] = new ControlMessage.HostBusyBy("iPhone"),
            ["takeOver"] = new ControlMessage.TakeOver("iPhone"),
            ["sessionIdleTimeout"] = new ControlMessage.SessionIdleTimeout(),
            ["hostStatus"] = new ControlMessage.HostStatusMessage(status),
            ["hostStatusNilOpus"] = new ControlMessage.HostStatusMessage(statusNil),
            ["mouseMove"] = new ControlMessage.MouseMove(point),
            ["mouseButtonLeftDown"] = new ControlMessage.MouseButtonMessage(MouseButton.Left, true, point),
            ["mouseButtonRightUp"] = new ControlMessage.MouseButtonMessage(MouseButton.Right, false, new NormalizedPoint(1, 0)),
            ["scroll"] = new ControlMessage.Scroll(0.01, -0.02),
            ["key"] = new ControlMessage.Key(40, true, KeyModifiers.Command | KeyModifiers.Shift),
            ["keyNoModifiers"] = new ControlMessage.Key(0x91, false, KeyModifiers.None),
            ["keyAllModifiers"] = new ControlMessage.Key(0xE0, true,
                KeyModifiers.Shift | KeyModifiers.Control | KeyModifiers.Option | KeyModifiers.Command),
            ["insertText"] = new ControlMessage.InsertText("こんにちは 👋"),
            ["voiceInput"] = new ControlMessage.VoiceInput(true),
            ["voiceInputState"] = new ControlMessage.VoiceInputState(false),
            ["desktopSwipeLeft"] = new ControlMessage.DesktopSwipe(SwipeDirection.Left),
            ["desktopSwipeUp"] = new ControlMessage.DesktopSwipe(SwipeDirection.Up),
            ["requestKeyFrame"] = new ControlMessage.RequestKeyFrame(),
            ["acknowledgeVideoFrames"] = new ControlMessage.AcknowledgeVideoFrames(),
            ["videoFrameReceived"] = new ControlMessage.VideoFrameReceived(1234567890123),
            ["videoQuality"] = new ControlMessage.VideoQuality(true),
            ["videoStats"] = new ControlMessage.VideoStatsMessage(
                new VideoStats(VideoCodec.Hevc, 1920, 1080, 8_000_000, 8_294_400, 42, 60)),
            ["videoStatsNil"] = new ControlMessage.VideoStatsMessage(
                new VideoStats(VideoCodec.H264, 1280, 720, 1_500_000, 8_000_000, null, null)),
            ["videoFrameRate"] = new ControlMessage.VideoFrameRate(30),
            ["videoRegion"] = new ControlMessage.VideoRegionMessage(new VideoRegion(0.25, 0.125, 0.5, 0.5)),
            ["videoRegionFull"] = new ControlMessage.VideoRegionMessage(VideoRegion.Full),
            ["macAudio"] = new ControlMessage.MacAudio(true),
            ["macAudioCodecOpus"] = new ControlMessage.MacAudioCodecMessage(MacAudioCodec.Opus),
            ["macAudioCodecPcm"] = new ControlMessage.MacAudioCodecMessage(MacAudioCodec.Pcm),
            ["displays"] = new ControlMessage.Displays(
            [
                new RemoteDisplay(1, "DELL U2720Q", DisplayPlacement.Main),
                new RemoteDisplay(2, "名称不明のディスプレイ", DisplayPlacement.Left),
            ], 1),
            ["selectDisplay"] = new ControlMessage.SelectDisplay(2),
            ["moveFrontWindow"] = new ControlMessage.MoveFrontWindow(2),
            ["showDock"] = new ControlMessage.ShowDock(),
            ["releaseHeldInput"] = new ControlMessage.ReleaseHeldInput(),
            ["macInputModeKana"] = new ControlMessage.MacInputMode(InputMode.Kana),
            ["macInputModeAlphanumeric"] = new ControlMessage.MacInputMode(InputMode.Alphanumeric),
            ["macInputModeOther"] = new ControlMessage.MacInputMode(InputMode.Other),
            ["buildCommit"] = new ControlMessage.BuildCommit("a90341a"),
            ["macScreenLocked"] = new ControlMessage.MacScreenLocked(true),
            ["microphoneRelayHello"] = new ControlMessage.MicrophoneRelayHello("t"),
            ["microphoneRelay"] = new ControlMessage.MicrophoneRelay(true),
            ["microphoneRelayReady"] = new ControlMessage.MicrophoneRelayReady(true),
            ["microphoneRelayStatus"] = new ControlMessage.MicrophoneRelayStatus(false),
            ["microphoneRelayFinish"] = new ControlMessage.MicrophoneRelayFinish(),
            ["microphoneRelayFinished"] = new ControlMessage.MicrophoneRelayFinished(),
        };
        Equal(golden.Count, messages.Count, "golden: 全メッセージを網羅している");
        foreach (var (name, message) in messages)
        {
            var expected = golden[name];
            var encoded = JsonNode.Parse(ControlMessageJson.Encode(message));
            Check(JsonNode.DeepEquals(expected, encoded), $"golden encode: {name}");
            var decoded = ControlMessageJson.Decode(Encoding.UTF8.GetBytes(expected!.ToJsonString()));
            // レコードの等しさで比べる (Displays の一覧は参照の等しさになるので、書き出し直して比べる)
            Check(decoded is not null
                  && JsonNode.DeepEquals(expected, JsonNode.Parse(ControlMessageJson.Encode(decoded))),
                $"golden decode: {name}");
        }

        // platform を足しても、必須の項目は全部あり、知らない項目として読み飛ばせる形になっている
        var withPlatform = new ControlMessage.Welcome("PC", status with { Platform = "windows" });
        var json = JsonNode.Parse(ControlMessageJson.Encode(withPlatform))!.AsObject();
        var statusJson = json["welcome"]!["status"]!.AsObject();
        Equal("windows", statusJson["platform"]!.GetValue<string>(), "platform が入る");
        foreach (var required in new[]
                 {
                     "canCaptureScreen", "canControlInput", "canRelayMicrophone",
                     "typelessCannotReadPadMicrophone", "typelessUsesOtherMicrophone", "acceptsOpusMicrophone",
                 })
        {
            Check(statusJson.ContainsKey(required), $"HostStatus の必須項目 {required}");
        }
        var decodedWithPlatform = ControlMessageJson.Decode(ControlMessageJson.Encode(withPlatform));
        Check(decodedWithPlatform is ControlMessage.Welcome { Status.Platform: "windows" }, "platform を読み取れる");

        // 未知のケースと壊れた JSON は読み飛ばす
        Check(ControlMessageJson.Decode(Encoding.UTF8.GetBytes("{\"futureFeature\":{}}")) is null, "未知のケースを読み飛ばす");
        Check(ControlMessageJson.Decode(Encoding.UTF8.GetBytes("not json")) is null, "壊れた JSON を読み飛ばす");
        Check(ControlMessageJson.Decode(Encoding.UTF8.GetBytes("{\"hello\":{\"role\":\"control\"}}")) is null,
            "必須の項目が欠けたものを読み飛ばす");
    }

    private void WireFraming()
    {
        var format = new VideoFormat(VideoCodec.Hevc, 1920, 1080,
            [[0x40, 0x01], [0x42, 0x01], [0x44, 0x01]]);
        var (kind, payload) = Wire.Encode(new WireMessage.VideoFormatMessage(format));
        Equal(Wire.KindVideoFormat, kind, "videoFormat の種類");
        var decoded = Wire.Decode(kind, payload);
        Check(decoded is WireMessage.VideoFormatMessage { Format.Width: 1920, Format.Height: 1080 }
              && ((WireMessage.VideoFormatMessage)decoded).Format.ParameterSets.Count == 3,
            "videoFormat の往復");

        var frame = new VideoFrame(true, 123_456_789, new VideoRegion(0.25, 0, 0.5, 1), [0, 0, 0, 2, 0x26, 0x01]);
        (kind, payload) = Wire.Encode(new WireMessage.VideoFrameMessage(frame));
        Equal(41 + frame.Data.Length, payload.Length, "videoFrame のヘッダ部は 41 バイト");
        decoded = Wire.Decode(kind, payload);
        Check(decoded is WireMessage.VideoFrameMessage { Frame.IsKeyFrame: true, Frame.PresentationTimeMicros: 123_456_789 }
              && ((WireMessage.VideoFrameMessage)decoded).Frame.Data.SequenceEqual(frame.Data),
            "videoFrame の往復");

        var framed = Wire.EncodeFramed(new WireMessage.Control(new ControlMessage.HostBusy()));
        Equal(8 + "{\"hostBusy\":{}}".Length, framed.Length, "フレームの長さ");
        Equal((byte)0, framed[0], "ヘッダはビッグエンディアン");
        Equal((byte)1, framed[3], "ヘッダの種類");
        Check(Wire.Decode(99, [1, 2, 3]) is null, "未知の種類を読み飛ばす");
        Check(Wire.Decode(Wire.KindVideoFrame, [1, 2]) is null, "短い videoFrame を読み飛ばす");
        Check(Wire.Decode(Wire.KindVideoFormat, [9, 0, 0, 0, 0, 0, 0, 0, 0, 0]) is null, "未知のコーデックを読み飛ばす");
    }

    private void NalConversion()
    {
        // SPS(7)・PPS(8)・AUD(9)・IDR(5) を含む Annex-B
        byte[] annexB =
        [
            0, 0, 0, 1, 0x67, 0x64, 0x00, 0x1F,
            0, 0, 1, 0x68, 0xEE, 0x3C,
            0, 0, 0, 1, 0x09, 0xF0,
            0, 0, 0, 1, 0x65, 0x88, 0x84,
        ];
        var (data, parameterSets) = NalUnits.FromAnnexB(annexB, VideoCodec.H264);
        Equal(2, parameterSets.Count, "H.264 のパラメータセット");
        Check(data.SequenceEqual(new byte[] { 0, 0, 0, 3, 0x65, 0x88, 0x84 }), "AUD を落として長プレフィクスにする");
        var back = NalUnits.ToAnnexB(parameterSets, data);
        Equal(3, NalUnits.SplitAnnexB(back).Count, "Annex-B に戻せる");

        // HEVC: VPS(32)・SPS(33)・PPS(34)・AUD(35)・IDR(19)
        byte[] hevc =
        [
            0, 0, 0, 1, 0x40, 0x01, 0x0C,
            0, 0, 1, 0x42, 0x01, 0x01,
            0, 0, 1, 0x44, 0x01, 0xC0,
            0, 0, 1, 0x46, 0x01, 0x50,
            0, 0, 0, 1, 0x26, 0x01, 0xAF,
        ];
        (data, parameterSets) = NalUnits.FromAnnexB(hevc, VideoCodec.Hevc);
        Equal(3, parameterSets.Count, "HEVC のパラメータセット");
        Check(data.SequenceEqual(new byte[] { 0, 0, 0, 3, 0x26, 0x01, 0xAF }), "HEVC の AUD を落とす");
    }

    private void PeerAddresses()
    {
        // Mac のテストと同じ構成: Wi-Fi 192.168.1.10/24、IPv6 の LAN 2400:1::10/64、Tailscale 100.115.169.55/32
        List<PeerAddressPolicy.LocalAddress> local =
        [
            new([192, 168, 1, 10], 24, false),
            new([0x24, 0x00, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x10], 64, false),
            new([100, 115, 169, 55], 32, true),
        ];
        foreach (var (address, allowed) in new[]
                 {
                     ("192.168.1.20", true), ("127.0.0.1", true), ("169.254.3.4", true),
                     ("100.114.84.56", true), ("192.168.2.20", false), ("10.0.0.5", false), ("8.8.8.8", false),
                     ("2400:1::abcd", true), ("::1", true), ("fe80::1234", true),
                     ("fd7a:115c:a1e0::1", true), ("::ffff:192.168.1.20", true),
                     ("::ffff:8.8.8.8", false), ("2400:2::abcd", false),
                 })
        {
            Equal(allowed, PeerAddressPolicy.IsAllowed(IPAddress.Parse(address), local), $"相手の判定 {address}");
        }
        // Tailscale に入っていない PC では、携帯回線の CGNAT と同じ範囲の相手を受け付けない
        Check(!PeerAddressPolicy.IsAllowed(IPAddress.Parse("100.114.84.56"), local.Take(2).ToList()),
            "Tailscale がなければその範囲を断る");
        // 他の VPN の 1 対 1 のインターフェースは、範囲が広くても LAN として扱わない
        Check(!PeerAddressPolicy.IsAllowed(IPAddress.Parse("10.1.2.3"),
                [new PeerAddressPolicy.LocalAddress([10, 8, 0, 2], 8, true)]),
            "point-to-point の範囲を使わない");
        // 仮想インターフェース (Wintun など、種類 53) の VPN は 1 対 1 として扱い、LAN とみなさない
        Check(PeerAddressPolicy.IsPointToPointInterface(53), "仮想インターフェースは 1 対 1");
        Check(PeerAddressPolicy.IsPointToPointInterface(23), "PPP は 1 対 1");
        Check(PeerAddressPolicy.IsPointToPointInterface(131), "トンネルは 1 対 1");
        Check(!PeerAddressPolicy.IsPointToPointInterface(6), "Ethernet は LAN");
        Check(!PeerAddressPolicy.IsPointToPointInterface(71), "Wi-Fi は LAN");
        Check(!PeerAddressPolicy.IsAllowed(IPAddress.Parse("10.1.2.3"),
                [new PeerAddressPolicy.LocalAddress([10, 8, 0, 2], 8,
                    PeerAddressPolicy.IsPointToPointInterface(53))]),
            "仮想インターフェースの VPN の範囲を使わない");
        // Tailscale も仮想インターフェースだが、その範囲の相手は今までどおり通る
        Check(PeerAddressPolicy.IsAllowed(IPAddress.Parse("100.114.84.56"),
                [new PeerAddressPolicy.LocalAddress([100, 115, 169, 55], 32,
                    PeerAddressPolicy.IsPointToPointInterface(53))]),
            "Tailscale は仮想インターフェースでも通る");
        Check(PeerAddressPolicy.IsSamePeer(IPAddress.Parse("192.0.2.10"), IPAddress.Parse("192.0.2.10")),
            "同じ相手");
        Check(!PeerAddressPolicy.IsSamePeer(IPAddress.Parse("192.0.2.10"), IPAddress.Parse("192.0.2.11")),
            "別の相手");
    }

    private void FlowControl()
    {
        var flow = new VideoFlowControl();
        // 最初の ACK が返るまでは 1 枚だけ送って待機し、InitialAckGrace 経過後は古い iPad 向けに開放する
        Check(flow.CanSend(0), "最初の 1 枚は送る");
        flow.Sent(0, true, 1000, 0);
        Check(flow.IsWaitingForInitialAck(0.016), "初回 ACK 待ちを判定できる");
        Check(!flow.CanSend(0.016), "最初の ACK 前は 2 枚目を流し込まない");
        Check(!flow.CanSend(1.9), "猶予内は待機する");
        Check(!flow.IsWaitingForInitialAck(VideoFlowControl.InitialAckGrace), "猶予後は初回 ACK 待ち解除");
        for (var i = 1; i < 10; i++)
        {
            var t = VideoFlowControl.InitialAckGrace + i * 0.016;
            Check(flow.CanSend(t), "ACK 未対応の古い iPad には猶予後に破棄せず送る");
            flow.Sent(i * 1000, false, 1000, t);
        }
        flow.Received(0, VideoFlowControl.InitialAckGrace + 0.2);
        Check(flow.IsAcknowledged, "ACK で判明する");

        // 低帯域で 1 枚だけ長い RTT の ACK が返っただけでは MaxInFlight を超えてバーストしない
        var singleSlowAck = new VideoFlowControl(isAcknowledged: true);
        singleSlowAck.Sent(1, false, 45_000, 0.0);
        singleSlowAck.Received(1, 1.4); // 1 枚だけ 1.4s の ACK
        for (var i = 2; i <= 4; i++)
        {
            Check(singleSlowAck.CanSend(1.4 + (i - 2) * 0.016), $"単発遅 ACK 後 {i - 1} 枚目は許可");
            singleSlowAck.Sent(i, false, 10_000, 1.4 + (i - 2) * 0.016);
        }
        Check(!singleSlowAck.CanSend(1.45), "直近 ACK が 1 枚だけでは MaxInFlight を超えてバーストしない");

        // ACK 待ちが 3 フレームに達したら止める (RTT の見積もりがない間)
        flow = new VideoFlowControl(isAcknowledged: true);
        for (var i = 0; i < 3; i++)
        {
            Check(flow.CanSend(0), "3 フレームまでは送る");
            flow.Sent(i, false, 100, 0);
        }
        Check(!flow.CanSend(0.01), "ACK 待ち 3 フレームで止める");
        // 2 秒 ACK が来なくても _inFlight を空にして追加送信しない (TCP バッファ滞留の防止)
        Check(!flow.CanSend(2.0), "2 秒たっても追加送信しない");
        Equal(3, flow.InFlightCount, "送信済み記録を捨てない");
        Check(!flow.ShouldResetConnection(3.9), "4 秒未満では接続リセットしない");
        Check(flow.ShouldResetConnection(4.0), "4 秒間 ACK が一切無ければ接続リセット対象");
        // 遅れて届いた古いフレームの ACK も捨てずに突き合わせられる
        var lateDelivery = flow.Received(0, 3.5);
        Equal(100, lateDelivery.Bytes, "遅れた ACK でも到達量を測れる");
        Equal(2, flow.InFlightCount, "遅れた ACK で先頭が消化される");
        Check(flow.AckWaitDuration(3.6) < 0.2, "ACK が届けば待機時間がリセットされる");
        Check(!flow.ShouldResetConnection(3.6), "ACK が届けばリセット対象から外れる");

        // ACK を返さない古い iPad アプリでは、長時間たっても接続リセットしない
        flow = new VideoFlowControl(isAcknowledged: false);
        flow.Sent(1, false, 1000, 0);
        Check(!flow.ShouldResetConnection(10.0), "ACK 未対応の相手はリセットしない");
        Equal(0.0, flow.AckWaitDuration(10.0), "ACK 未対応の待機時間は 0");

        // 遅い回線でも ACK が少しずつ届いていれば接続リセットにならず、深刻な滞留では 1 枚ずつに絞る
        flow = new VideoFlowControl(isAcknowledged: true);
        flow.Sent(10, false, 1000, 0.0);
        flow.Received(10, 0.02); // BaseRoundTrip = 20ms
        flow.Sent(20, false, 20_000, 1.0);
        Check(flow.CanSend(1.02), "滞留前なら 2 枚目も送れる");
        Check(!flow.CanSend(1.0 + 0.02 + VideoFlowControl.SevereQueueingDelay),
            "深刻な滞留 (基準 RTT + 0.25 秒以上) では 1 枚待ちでも追加送信しない");
        flow.Received(20, 1.6);
        Check(flow.CanSend(1.6), "1 枚目の ACK が届いて空になればすぐ次を送れる");
        Check(!flow.ShouldResetConnection(1.6), "遅い回線でも ACK が届いていればリセットしない");
        // 1.5 秒ごとに ACK が返る 300kbps 相当の回線で 10 秒続けてもリセットされず RTT が測れる
        var slowFlow = new VideoFlowControl(isAcknowledged: true);
        slowFlow.Sent(1, false, 1000, 0);
        slowFlow.Received(1, 0.01);
        var slowNow = 0.1;
        var slowPts = 2L;
        var resetTriggered = false;
        var matchedAcks = 0;
        for (var step = 0; step < 6; step++)
        {
            Check(slowFlow.CanSend(slowNow), $"遅い回線 step {step} 送信許可");
            slowFlow.Sent(slowPts, false, 40_000, slowNow);
            Check(!slowFlow.CanSend(slowNow + 0.5), $"遅い回線 step {step} 滞留中は追加しない");
            slowNow += 1.2;
            if (slowFlow.ShouldResetConnection(slowNow))
            {
                resetTriggered = true;
            }
            var d = slowFlow.Received(slowPts, slowNow);
            if (d.Bytes > 0 && d.RoundTrip is > 0)
            {
                matchedAcks++;
            }
            slowPts++;
        }
        Check(!resetTriggered, "遅いが生存している回線では接続リセットしない");
        Equal(6, matchedAcks, "すべての ACK が孤児にならず突き合わされる");

        // ACK は累積で、その時刻以下を到達扱いにする。回線が埋まっていた時間も返す
        flow = new VideoFlowControl(isAcknowledged: true);
        flow.Sent(1000, true, 5000, 0);
        flow.Sent(2000, false, 1000, 0.016);
        var delivery = flow.Received(1000, 0.05);
        Equal(5000, delivery.Bytes, "到達した量");
        Check(delivery.BusyDuration is null, "最初の ACK では速度を見積もらない");
        delivery = flow.Received(2000, 0.08);
        Equal(1000, delivery.Bytes, "次の到達量");
        Check(delivery.BusyDuration is { } busy && Math.Abs(busy - 0.03) < 1e-9, "回線が埋まっていた時間");
        Check(flow.BaseRoundTrip is { } baseRtt && Math.Abs(baseRtt - (0.08 - 0.016)) < 1e-9,
            "キーフレームの RTT をベースに混ぜない");

        // RTT が長いだけの回線では、ACK 待ちが増えても破棄しない
        flow = new VideoFlowControl(isAcknowledged: true);
        var time = 0.0;
        var pts = 0L;
        var dropped = 0;
        // 往復遅延 80ms、60fps で 3 秒。ACK は 80ms 遅れて届く
        var pending = new Queue<(long Pts, double AckAt)>();
        for (var frame = 0; frame < 180; frame++)
        {
            time = frame / 60.0;
            while (pending.Count > 0 && pending.Peek().AckAt <= time)
            {
                flow.Received(pending.Dequeue().Pts, time);
            }
            if (flow.CanSend(time))
            {
                flow.Sent(pts, false, 1000, time);
                pending.Enqueue((pts, time + 0.08));
            }
            else
            {
                dropped++;
            }
            pts += 16667;
        }
        Check(dropped <= 3, $"RTT 80ms でほぼ破棄しない (破棄 {dropped})");

        // キーフレームの ACK 待ちの判定 (初回 ACK 待ちとは別)
        var unackedKf = new VideoFlowControl();
        unackedKf.Sent(1000, true, 5000, 0);
        Check(!unackedKf.IsWaitingForKeyFrame, "ACK 未確認のうちは IsWaitingForKeyFrame は false");
        Check(unackedKf.IsWaitingForInitialAck(0.5), "初回 ACK 待ちは IsWaitingForInitialAck で判定する");

        flow = new VideoFlowControl(isAcknowledged: true);
        flow.Sent(1000, true, 5000, 0);
        Check(flow.IsWaitingForKeyFrame, "キーフレームの ACK 待ち");
        flow.Received(1000, 0.1);
        Check(!flow.IsWaitingForKeyFrame, "ACK が来たら待ち終わり");

        // 遅い回線で大きなキーフレームを転送中でも、TCP の BytesAcked が進んでいる間は切らない
        var slowKf = new VideoFlowControl(isAcknowledged: true);
        slowKf.Sent(1000, true, 250_000, 0.0);
        slowKf.ObserveTcpProgress(new VideoFlowControl.TcpSendProgress(0, 250_000, 0), 0.0);
        Check(!slowKf.ShouldResetConnection(2.0, new VideoFlowControl.TcpSendProgress(75_000, 175_000, 0)),
            "大きなキーフレーム転送中 (2 秒) は切らない");
        Check(!slowKf.ShouldResetConnection(4.0, new VideoFlowControl.TcpSendProgress(150_000, 100_000, 0)),
            "4 秒経過しても TCP 進捗があれば切らない");
        Check(!slowKf.ShouldResetConnection(6.0, new VideoFlowControl.TcpSendProgress(225_000, 25_000, 0)),
            "6 秒経過しても TCP 進捗があれば切らない");
        Check(slowKf.AckWaitDuration(6.0) >= 6.0 && slowKf.StallDuration(6.0) < 0.001,
            "ACK 待ち時間は伸びても TCP 進捗により無進捗時間は短い");
        slowKf.Received(1000, 6.7);
        Check(!slowKf.ShouldResetConnection(6.7), "到達完了でリセット対象にならない");

        // 途絶して BytesAcked が一切進まないときは、大きなキーフレームでも 4 秒で切る (再送や微小プローブは進捗とみなさない)
        var stalledKf = new VideoFlowControl(isAcknowledged: true);
        stalledKf.Sent(1000, true, 250_000, 0.0);
        stalledKf.ObserveTcpProgress(new VideoFlowControl.TcpSendProgress(10_000, 240_000, 0), 0.0);
        Check(!stalledKf.ShouldResetConnection(2.0, new VideoFlowControl.TcpSendProgress(11_024, 238_976, 14_600)),
            "2 秒の途絶 (SWS 1KB・再送あり) ではまだ切らない");
        Check(stalledKf.ShouldResetConnection(4.0, new VideoFlowControl.TcpSendProgress(11_026, 238_974, 43_800)),
            "4 秒間 4KB 以上の進捗がなければ再送やゼロウィンドウプローブがあっても切る");

        // SIO_TCP_INFO が取れない (null) ときは確かな根拠がないため、送信中バイト数から長い側に倒す
        var fallbackKf = new VideoFlowControl(isAcknowledged: true);
        fallbackKf.Sent(1000, true, 250_000, 0.0);
        Check(!fallbackKf.ShouldResetConnection(4.0, null),
            "TCP 進捗が取れない大きなキーフレームは 4 秒では切らない (長い側に倒す)");
        Check(!fallbackKf.ShouldResetConnection(10.0, null),
            "250KB 転送中 (300kbps 下限見積もり 6.7 秒×2+1=14.3 秒) は 10 秒でも切らない");
        Check(fallbackKf.ShouldResetConnection(15.0, null),
            "フォールバック待機時間を超えたら切る");

        // 初回の TCP 基準値サンプルだけでは比較根拠がないため、大きなキーフレームは長い側に倒す
        var singleSampleKf = new VideoFlowControl(isAcknowledged: true);
        singleSampleKf.Sent(1000, true, 250_000, 0.0);
        Check(!singleSampleKf.ShouldResetConnection(4.5, new VideoFlowControl.TcpSendProgress(100_000, 150_000, 0)),
            "初回サンプルだけでは比較根拠がなく長い側に倒す");

        // 同じ操作用の接続の間だけ ACK 対応・ビットレート・RTT を引き継ぎ、別の操作接続には引き継がない
        var carryover = new VideoSessionCarryover();
        carryover.BeginControlSession();
        var session1 = carryover.CurrentSessionId;
        Check(carryover.ForSession(session1) is null, "最初は引き継ぎなし");
        var saved = new VideoStreamState(IsAcknowledged: true, BitRate: 450_000, RoundTrip: 0.35);
        carryover.Save(session1, saved);
        Equal<VideoStreamState?>(saved, carryover.ForSession(session1),
            "同じ操作接続内の新しい映像接続へ引き継ぐ");
        carryover.EndControlSession();
        Check(carryover.ForSession(carryover.CurrentSessionId) is null,
            "操作接続が終わったら引き継ぎを消す");
        carryover.BeginControlSession();
        var session2 = carryover.CurrentSessionId;
        Check(carryover.ForSession(session2) is null,
            "新しい操作接続・別端末には引き継がない");
        carryover.Save(session1, saved);
        Check(carryover.ForSession(session2) is null,
            "古い操作接続の保存は新しい操作接続へ混ざらない");
    }

    private void BitRate()
    {
        var controller = new BitRateController(10_000_000);
        Equal(10_000_000, controller.Current, "上限から始める");
        Check(!controller.IsReduced, "最初は下げていない");

        // 2 秒の窓で 1 割以上破棄したら 0.6 倍に下げる
        int? changed = null;
        for (var i = 0; i < 240; i++)
        {
            changed = controller.Record(isDropped: i % 2 == 0, time: i / 60.0) ?? changed;
        }
        Equal(6_000_000, controller.Current, "破棄が多ければ下げる");
        Check(controller.IsReduced, "上限の 7 割より下げたら画質低下");

        // 破棄のない窓が 3 つ続いたら 1.25 倍に上げる
        var time = 4.0;
        for (var window = 0; window < 4; window++)
        {
            for (var i = 0; i < 120; i++)
            {
                controller.Record(isDropped: false, time: time + i / 60.0);
            }
            time += 2;
        }
        // 窓の切り替わりでもう 1 回下がってから、平穏な窓 3 つで上がる
        Check(controller.Current > 3_600_000, "平穏な窓が続いたら上げる");

        // 下限より下げない
        controller = new BitRateController(8_000_000);
        for (var window = 0; window < 10; window++)
        {
            for (var i = 0; i < 120; i++)
            {
                controller.Record(isDropped: true, time: window * 2 + i / 60.0);
            }
        }
        Equal(1_500_000, controller.Current, "下限で止まる");

        // 間が空いた窓では判定しない
        controller = new BitRateController(10_000_000);
        controller.Record(isDropped: true, time: 0);
        controller.Record(isDropped: true, time: 10);
        Equal(10_000_000, controller.Current, "間が空いたら数え直す");

        // 引き継いだビットレートから始める
        controller = new BitRateController(10_000_000, initial: 3_000_000);
        Equal(3_000_000, controller.Current, "引き継いだ値から始める");
        Check(controller.IsReduced, "引き継いだ値が低ければ画質低下");
    }

    private void StillRefresh()
    {
        var refresh = new StillFrameRefresh();
        refresh.Captured(isSent: true, time: 0);
        Check(!refresh.Fire(0.1, canSend: true, 1000), "止まってすぐは再送しない");
        Check(refresh.Fire(0.25, canSend: true, 1000), "0.25 秒後に再送する");
        refresh.Encoded(1000, 500);
        // 仕上がった (1000 バイト未満) ら打ち切る
        Check(!refresh.Fire(0.35, canSend: true, 2000), "仕上がったら再送しない");
        Equal<double?>(null, refresh.Deadline, "仕上がったら予定なし");
        // 要求されたら仕上がっていても 1 回送る
        refresh.Requested(1.0);
        Check(refresh.Fire(1.1, canSend: true, 3000), "要求されたら送る");
        refresh.Encoded(3000, 5000);
        // 輻輳している間は回数を消費せずに待つ
        refresh.Captured(isSent: false, time: 2.0);
        Check(!refresh.Fire(2.25, canSend: false, 4000), "輻輳中は再送しない");
        Check(refresh.Fire(2.35, canSend: true, 4000), "輻輳が解けたら再送する");
        // ACK 到達時は 0.25 秒待たずに即座に最新画面を再送できる
        refresh.Captured(isSent: false, time: 5.0);
        refresh.SendNow(5.02);
        Check(refresh.Fire(5.02, canSend: true, 5000), "SendNow で ACK 直後に即座に再送する");
    }

    private void CursorFramePacing()
    {
        // カーソルだけの更新は、静止画の再送 (0.1 秒間隔) ではなく
        // フレームレート (60fps) の間隔で送る
        var pacer = new CursorFramePacer(60);
        Check(pacer.Moved(time: 0, lastEncodedAt: -1), "最初のカーソル更新はすぐ送る");
        Check(!pacer.Fire(0), "すぐ送る分をタイマーでも送らない");
        pacer.Encoded(submitted: true, time: 0);
        Equal<double?>(null, pacer.Deadline, "送れたら予定なし");
        Check(!pacer.Moved(time: 0.008, lastEncodedAt: 0), "間隔より早い更新は待つ");
        Check(!pacer.Fire(0.014), "期限前は送らない");
        Check(pacer.Fire(0.015), "フレーム間隔で送る");
        pacer.Encoded(submitted: true, time: 0.015);

        // 渡せなかった分は次の間隔で送り直す (最後の位置を落とさない)
        Check(pacer.Moved(time: 0.04, lastEncodedAt: 0.015), "間隔が空けばすぐ送る");
        pacer.Encoded(submitted: false, time: 0.04);
        Check(!pacer.Fire(0.05), "渡せなかった直後は待つ");
        Check(pacer.Fire(0.057), "次の間隔で送り直す");
        pacer.Encoded(submitted: true, time: 0.057);

        // 60fps で動き続ければ 1 秒にほぼ 60 回送る
        pacer = new CursorFramePacer(60);
        var sent = 0;
        var lastEncodedAt = -1.0;
        for (var frame = 0; frame < 60; frame++)
        {
            var time = frame / 60.0;
            if (pacer.Moved(time, lastEncodedAt) || pacer.Fire(time))
            {
                sent++;
                lastEncodedAt = time;
                pacer.Encoded(submitted: true, time);
            }
        }
        Check(sent >= 58, $"60fps のカーソル更新はほぼ全部送る (sent={sent})");

        // フレームレートより速く動いても、送る回数はフレームレートまで
        pacer = new CursorFramePacer(60);
        sent = 0;
        lastEncodedAt = -1.0;
        for (var step = 0; step <= 1000; step++)
        {
            var time = step / 1000.0;
            if (pacer.Moved(time, lastEncodedAt) || pacer.Fire(time))
            {
                sent++;
                lastEncodedAt = time;
                pacer.Encoded(submitted: true, time);
            }
        }
        Check(sent is >= 55 and <= 70,
            $"速いカーソル更新もフレームレートまで (sent={sent})");

        // ACK 待ちで送れないときは 0.1 秒間隔へ退避し、ACK 到達時に WakeNow で即座に送る
        pacer = new CursorFramePacer(60);
        pacer.Deferred(time: 1.0);
        Check(pacer.IsDirty, "退避中は未送信状態");
        Check(!pacer.Fire(1.02), "1/60 秒後には再試行しない");
        Check(pacer.Fire(1.1), "RetryInterval 後に再確認する");
        pacer.Deferred(time: 2.0);
        pacer.WakeNow(time: 2.01);
        Check(pacer.Fire(2.01), "ACK 到達後は WakeNow で即座に送る");
    }

    private void CaptureSizes()
    {
        Equal((1920, 1080), CaptureSize.Fitting(1920, 1080, 2360, 1640), "iPad より小さければそのまま");
        Equal((2360, 1326), CaptureSize.Fitting(3840, 2160, 2360, 1640), "長辺に合わせて縮める");
        Equal((1080, 1920), CaptureSize.Fitting(1080, 1920, 2360, 1640), "縦置きは長辺どうしで比べる");
        Equal(8_294_400, CaptureSize.BitRate(1920, 1080), "ビットレート上限");
        Equal(8_000_000, CaptureSize.BitRate(640, 480), "ビットレートの下限");
        Equal(40_000_000, CaptureSize.BitRate(5120, 2880), "ビットレートの上限");
        Equal(15, PreferredFrameRate.Clamp(1), "フレームレートの下限");
        Equal(60, PreferredFrameRate.Clamp(120), "フレームレートの上限");
    }

    private void Regions()
    {
        Equal(VideoRegion.Full, new VideoRegion(double.NaN, 0, 1, 1), "NaN は全体");
        var region = new VideoRegion(0.9, 0.9, 0.5, 0.5);
        Equal(0.5, region.X, "範囲は内側に収める");
        region = new VideoRegion(0, 0, 0, 2);
        Equal(VideoRegion.Step, region.Width, "幅の下限は刻み");
        Equal(1.0, region.Height, "高さの上限は 1");
        var point = new NormalizedPoint(1.5, -0.5);
        Equal((1.0, 0.0), (point.X, point.Y), "位置は 0...1 に丸める");
    }

    private void DisplayLists()
    {
        var displays = RemoteDisplays.List(
        [
            new RemoteDisplays.Source(2, "", new DisplayRect(-1920, 0, 1920, 1080), false, false),
            new RemoteDisplays.Source(1, "DELL", new DisplayRect(0, 0, 1920, 1080), true, false),
            new RemoteDisplays.Source(3, "ミラー", new DisplayRect(0, 0, 1920, 1080), false, true),
        ]);
        Equal(2, displays.Count, "ミラーリングの 2 台目を除く");
        Equal(2u, displays[0].Id, "左から並べる");
        Equal(RemoteDisplay.Unnamed, displays[0].Name, "名前がなければ名称不明");
        Equal(DisplayPlacement.Left, displays[0].Placement, "配置は左");
        Equal(DisplayPlacement.Main, displays[1].Placement, "メイン");
        Equal(1u, RemoteDisplays.Shown(null, displays), "既定はメイン");
        Equal(2u, RemoteDisplays.Shown(2, displays), "選択を優先する");
        Equal(1u, RemoteDisplays.Shown(99, displays), "選択が外れていればメイン");

        // 同じ名前・同じ配置なら番号を付ける
        displays = RemoteDisplays.List(
        [
            new RemoteDisplays.Source(1, "DELL", new DisplayRect(0, 0, 1920, 1080), true, false),
            new RemoteDisplays.Source(2, "DELL", new DisplayRect(1920, 0, 1920, 1080), false, false),
            new RemoteDisplays.Source(3, "DELL", new DisplayRect(3840, 0, 1920, 1080), false, false),
        ]);
        Equal("DELL 1", displays[1].Name, "同名には番号");
        Equal("DELL 2", displays[2].Name, "同名には番号 2");

        var bounds = new Dictionary<uint, DisplayRect>
        {
            [1] = new(0, 0, 1920, 1080),
            [2] = new(-1920, 0, 1920, 1080),
        };
        Equal(2u, RemoteDisplays.Showing(new DisplayRect(-1000, 100, 800, 600), bounds), "ウィンドウのあるディスプレイ");
        Check(RemoteDisplays.Showing(new DisplayRect(5000, 0, 100, 100), bounds) is null, "どこにもなければ null");

        var moved = RemoteDisplays.Moved(
            new DisplayRect(100, 100, 800, 600), new DisplayRect(0, 0, 1920, 1040), new DisplayRect(-1920, 0, 1920, 1040));
        Equal(new DisplayRect(-1820, 100, 800, 600), moved, "相対位置を保って移動する");
        moved = RemoteDisplays.Moved(
            new DisplayRect(0, 0, 3000, 2000), new DisplayRect(0, 0, 3840, 2160), new DisplayRect(0, 0, 1920, 1040));
        Equal(new DisplayRect(0, 0, 1920, 1040), moved, "収まらなければ縮める");
    }

    private void DisplaySelections()
    {
        var selection = new DisplaySelection();
        var main = new RemoteDisplay(1, "A", DisplayPlacement.Main);
        var left = new RemoteDisplay(2, "B", DisplayPlacement.Left);
        var update = selection.UpdateList([main, left], preferred: null);
        Check(update.IsShownChanged && update.NeedsAnnouncement, "最初は通知する");
        Equal(1u, selection.ShownId, "メインを表示");
        update = selection.UpdateList([main, left], preferred: null);
        Check(!update.IsShownChanged && !update.NeedsAnnouncement, "変わらなければ通知しない");
        Equal(DisplaySelection.Switch.Switched, selection.SwitchTo(2), "切り替える");
        Equal(DisplaySelection.Switch.AlreadyShown, selection.SwitchTo(2), "すでに表示中");
        Equal(DisplaySelection.Switch.Missing, selection.SwitchTo(99), "一覧にない");
        // 選択したディスプレイが外れたらメインに戻り、戻ったら選択に戻る
        update = selection.UpdateList([main], preferred: 2);
        Equal(1u, selection.ShownId, "外れたらメイン");
        update = selection.UpdateList([main, left], preferred: 2);
        Equal(2u, selection.ShownId, "戻ったら選択に戻る");
        Check(selection.FallBackToMain(), "メインへフォールバック");
        Check(!selection.FallBackToMain(), "すでにメインなら変わらない");
    }

    private void KeyMappings()
    {
        // Mac 版の表にある usage は、テンキーの = (0x67) と英数・かなを除いて全部対応する
        var macUsages = new List<int>();
        macUsages.AddRange(Enumerable.Range(0x04, 0x1D - 0x04 + 1));
        macUsages.AddRange(Enumerable.Range(0x1E, 0x27 - 0x1E + 1));
        macUsages.AddRange(Enumerable.Range(0x28, 0x38 - 0x28 + 1));
        macUsages.Add(0x39);
        macUsages.AddRange(Enumerable.Range(0x3A, 0x45 - 0x3A + 1));
        macUsages.AddRange(Enumerable.Range(0x49, 0x52 - 0x49 + 1));
        macUsages.AddRange(Enumerable.Range(0x53, 0x63 - 0x53 + 1));
        macUsages.Add(0x64);
        macUsages.AddRange(Enumerable.Range(0x68, 0x6F - 0x68 + 1));
        macUsages.AddRange([0x87, 0x89]);
        macUsages.AddRange(Enumerable.Range(0xE0, 8));
        foreach (var usage in macUsages)
        {
            Check(KeyMapping.ForHidUsage(usage) is not null, $"usage 0x{usage:X2} に対応する");
        }
        Equal(0x41, KeyMapping.ForHidUsage(0x04)!.Value.VirtualKey, "A");
        Equal(0x5B, KeyMapping.ForHidUsage(0xE3)!.Value.VirtualKey, "Command は Win キー");
        Equal(0xA4, KeyMapping.ForHidUsage(0xE2)!.Value.VirtualKey, "Option は Alt キー");
        Check(KeyMapping.ForHidUsage(0xE0)!.Value.IsModifier, "Control は修飾キー");
        Check(KeyMapping.ForHidUsage(0xFF) is null, "知らない usage は無視する");

        var held = new HeldModifiers();
        held.Apply(0xE3, isDown: true);
        Equal(KeyModifiers.Command, held.Modifiers, "押されている修飾キー");
        // iPadOS が修飾キーを外して渡しても、保持中の分を効かせる
        Equal(KeyModifiers.Command, held.Effective(0x37, KeyModifiers.None), "保持中の修飾キーを足す");
        Equal(0, held.MissingUsages(KeyModifiers.Command).Count(), "押されている分は押し直さない");
        Equal(1, held.MissingUsages(KeyModifiers.Command | KeyModifiers.Shift).Count(), "足りない分だけ押す");
        held.Apply(0xE3, isDown: false);
        Equal(KeyModifiers.None, held.Modifiers, "離したら消える");
    }

    private void ScrollWheels()
    {
        var wheel = new ScrollWheel();
        // 指を下へ 100 ピクセル分動かすと、1 ノッチ (120) になる
        var deltas = wheel.Deltas(0, 100.0 / 1080, 1920, 1080);
        Equal((0, 120), deltas, "縦スクロール");
        // 指を右へ動かすと、横は負のデルタ
        deltas = wheel.Deltas(100.0 / 1920, 0, 1920, 1080);
        Equal((-120, 0), deltas, "横スクロール");
        // 小さい移動は端数を持ち越す
        wheel = new ScrollWheel();
        Check(wheel.Deltas(0, 0.4 / 1080, 1920, 1080) is null, "1 ピクセル未満は持ち越す");
        Check(wheel.Deltas(0, 0.4 / 1080, 1920, 1080) is null, "まだ持ち越す");
        Check(wheel.Deltas(0, 0.4 / 1080, 1920, 1080) is not null, "溜まったら送る");
        // 極端な値でも壊れない
        wheel = new ScrollWheel();
        deltas = wheel.Deltas(1e300, double.NaN, 1920, 1080);
        Check(deltas is null, "有限でない値は破棄する");
        deltas = wheel.Deltas(1e9, 0, 1920, 1080);
        Check(deltas is { DeltaX: > -20000 }, "量に上限がある");
    }

    private void ListenPortCandidates()
    {
        var candidates = ListenPorts.Candidates(Wire.Port);
        Equal(Wire.Port, candidates[0], "最初は既定のポート");
        // 予約範囲は数千ポート続くので、次は大きく離れたポートを試す
        Equal(29610, candidates[1], "次は 10000 下");
        Equal(49610, candidates[2], "次は 10000 上");
        Check(candidates.Distinct().Count() == candidates.Count, "候補に重なりがない");
        Check(candidates.All(port => port is >= 1024 and <= 65535), "候補は使える範囲");
        Check(ListenPorts.Candidates(31000).SequenceEqual(ListenPorts.Candidates(31000)),
            "候補の順は決まっている");
        Equal(31000, ListenPorts.Candidates(31000)[0], "指定したポートを最初に試す");
        Check(ListenPorts.Candidates(65535).All(port => port <= 65535), "上限を超えない");
        Check(ListenPorts.Candidates(1024).All(port => port >= 1024), "下限を下回らない");
    }

    private void SettingsRoundTrip()
    {
        var directory = Directory.CreateDirectory(
            Path.Combine(Path.GetTempPath(), $"padbridge-settings-test-{Guid.NewGuid():N}"));
        try
        {
            var path = Path.Combine(directory.FullName, "windows-host.json");
            // ファイルがなければ既定値
            var settings = HostSettings.Load(path);
            Equal<uint?>(null, settings.PreferredDisplayId, "設定がなければ未選択");
            // 選んだディスプレイを保存して、読み直しても覚えている
            settings.PreferredDisplayId = 12345678;
            settings.Save();
            Equal<uint?>(12345678, HostSettings.Load(path).PreferredDisplayId,
                "選んだディスプレイを再起動後も覚えている");
            // 壊れたファイルでは既定値に戻り、エラーが伝わる
            File.WriteAllText(path, "not json");
            string? error = null;
            settings = HostSettings.Load(path, message => error = message);
            Equal<uint?>(null, settings.PreferredDisplayId, "壊れた設定は既定値");
            Check(error is not null, "壊れた設定のエラーを伝える");
        }
        finally
        {
            directory.Delete(recursive: true);
        }
    }

    private void ClickSnapping()
    {
        var snapper = new ClickSnapper();
        // 1 回目はそのままの位置
        Equal((480.0, 270.0), snapper.RegisterDown(MouseButton.Left, 480, 270, 0, 0.5, 16),
            "1 回目はそのまま");
        // 時間内・16px 以内の 2 回目は 1 回目と同じ位置 (指のずれを吸収する)
        Equal((480.0, 270.0), snapper.RegisterDown(MouseButton.Left, 489, 277, 0.3, 0.5, 16),
            "ずれた 2 回目を 1 回目に合わせる");
        // 3 回目も同じ位置
        Equal((480.0, 270.0), snapper.RegisterDown(MouseButton.Left, 472, 264, 0.55, 0.5, 16),
            "3 回目も合わせる");
        // 時間が過ぎたら合わせない
        Equal((489.0, 277.0), snapper.RegisterDown(MouseButton.Left, 489, 277, 1.2, 0.5, 16),
            "時間が過ぎたらそのまま");
        // 遠い位置は合わせない
        snapper = new ClickSnapper();
        snapper.RegisterDown(MouseButton.Left, 480, 270, 0, 0.5, 16);
        Equal((520.0, 270.0), snapper.RegisterDown(MouseButton.Left, 520, 270, 0.2, 0.5, 16),
            "遠い 2 回目はそのまま");
        // 別のボタンは合わせない
        snapper = new ClickSnapper();
        snapper.RegisterDown(MouseButton.Left, 480, 270, 0, 0.5, 16);
        Equal((483.0, 272.0), snapper.RegisterDown(MouseButton.Right, 483, 272, 0.2, 0.5, 16),
            "別のボタンはそのまま");
        // 拡大率 200% では 16pt 相当が 32px になる
        snapper = new ClickSnapper();
        snapper.RegisterDown(MouseButton.Left, 480, 270, 0, 0.5, 32);
        Equal((480.0, 270.0), snapper.RegisterDown(MouseButton.Left, 504, 270, 0.2, 0.5, 32),
            "拡大率を反映した距離で合わせる");
        // 見込みは記録しない (判定で止めた押下を次の合わせ先にしない)
        snapper = new ClickSnapper();
        snapper.RegisterDown(MouseButton.Left, 480, 270, 0, 0.5, 16);
        Equal((480.0, 270.0), snapper.PreviewDown(MouseButton.Left, 489, 277, 0.3, 0.5, 16),
            "見込みでは合わせる");
        Equal((489.0, 277.0), snapper.PreviewDown(MouseButton.Left, 489, 277, 0.8, 0.5, 16),
            "見込みでは時刻を更新しない");
    }

    private void InputSafetyGates()
    {
        // 対象プロセスを限らなければ、今までどおり全部通る (Win キーも含む)
        var gate = new InputGate(null);
        Equal(InputGateVerdict.Allow,
            gate.Evaluate(isSystemKey: true, needsPoint: true, new InputGateContext(1, false, 2)),
            "制限なしでは全部通る");

        // 前面も位置も対象プロセスなら通る
        gate = new InputGate(100);
        Equal(InputGateVerdict.Allow,
            gate.Evaluate(false, true, new InputGateContext(100, true, 100)),
            "対象ウィンドウの中のクリックは通る");
        Equal(InputGateVerdict.Allow,
            gate.Evaluate(false, false, new InputGateContext(100, null, null)),
            "対象が前面ならキーは通る");

        // システム全体に効くキーは渡さないが、確認は止めない
        Equal(InputGateVerdict.SuppressSystemKey,
            gate.Evaluate(true, false, new InputGateContext(100, null, null)),
            "システム全体に効くキーは渡さない");
        Check(!gate.IsStopped, "システム全体に効くキーでは止めない");
        Check(SystemKeys.IsSystemKey(0xE3, KeyModifiers.Command), "Win キー自体");
        Check(SystemKeys.IsSystemKey(0x0F, KeyModifiers.Command), "Win+L");
        Check(SystemKeys.IsSystemKey(0x2B, KeyModifiers.Option), "Alt+Tab");
        Check(SystemKeys.IsSystemKey(0x29, KeyModifiers.Control), "Ctrl+Esc");
        Check(SystemKeys.IsSystemKey(0x46, KeyModifiers.None), "Print Screen");
        Check(SystemKeys.IsSystemKey(0x46, KeyModifiers.Option), "Alt+Print Screen");
        Check(SystemKeys.IsSystemKey(0x2C, KeyModifiers.Option), "Alt+Space");
        Check(!SystemKeys.IsSystemKey(0x2C, KeyModifiers.None), "Space 自体は通常のキー");
        Check(!SystemKeys.IsSystemKey(0x2C, KeyModifiers.Control), "Ctrl+Space は通常のキー");
        Check(!SystemKeys.IsSystemKey(0x06, KeyModifiers.Control), "Ctrl+C は通常のキー");
        Check(!SystemKeys.IsSystemKey(0xE2, KeyModifiers.Option), "Alt 自体は通常のキー");
        Check(!SystemKeys.IsSystemKey(0x2B, KeyModifiers.None), "Tab 自体は通常のキー");

        // 前面が対象でなければ止めて、以後は全部止める
        gate = new InputGate(100);
        Equal(InputGateVerdict.Stop,
            gate.Evaluate(false, false, new InputGateContext(200, null, null)),
            "前面が対象でなければ止める");
        Check(gate.IsStopped && gate.StopReason is not null, "止めた理由が残る");
        Equal(InputGateVerdict.Stop,
            gate.Evaluate(false, true, new InputGateContext(100, true, 100)),
            "止めたあとは条件を満たしても通さない");

        // 位置が対象ウィンドウの外なら止める
        gate = new InputGate(100);
        Equal(InputGateVerdict.Stop,
            gate.Evaluate(false, true, new InputGateContext(100, false, 100)),
            "ウィンドウの外のクリックで止める");

        // 位置の一番上のウィンドウが別のプロセスなら止める (重なった通知など)
        gate = new InputGate(100);
        Equal(InputGateVerdict.Stop,
            gate.Evaluate(false, true, new InputGateContext(100, true, 200)),
            "一番上が別のプロセスなら止める");

        // IME の配列切り替えを待ったあとの再判定: 前面が変わっていたら止める
        gate = new InputGate(100);
        Equal(InputGateVerdict.Allow,
            gate.Evaluate(false, false, new InputGateContext(100, null, null)),
            "待つ前は対象が前面");
        Equal(InputGateVerdict.Stop,
            gate.Evaluate(false, false, new InputGateContext(200, null, null)),
            "待つ間に前面が変わったら止める");

        // ダブルクリックの位置合わせ後の再判定: 合わせた位置が外なら止める
        gate = new InputGate(100);
        Equal(InputGateVerdict.Allow,
            gate.Evaluate(false, true, new InputGateContext(100, true, 100)),
            "合わせる前の位置は対象の中");
        Equal(InputGateVerdict.Stop,
            gate.Evaluate(false, true, new InputGateContext(100, false, 100)),
            "合わせた後の位置が外なら止める");

        // ログの整形: ボタン・位置・仮想キー・スキャンコード・修飾キーが分かる
        var keyLog = InputLog.Key(0x06, isDown: true, KeyModifiers.Control);
        Check(keyLog.Contains("仮想キー=0x43") && keyLog.Contains("スキャンコード=0x2E")
              && keyLog.Contains("修飾キー=Ctrl"), $"キー入力のログ ({keyLog})");
        Check(InputLog.MouseButtonPress(MouseButton.Left, true, 480, 270).Contains("左ボタン 押下 位置=(480,270)"),
            "クリックのログ");
        Check(InputLog.Ime(open: true).Contains("VK_IME_ON"), "かなのログ");
        Check(InputLog.Ime(open: false).Contains("VK_IME_OFF"), "英数のログ");
    }

    private void EncoderPendingWatchdogs()
    {
        // 上限に達したまま 0.5 秒出力がなければ、記録を捨てる判定になる
        var watchdog = new EncoderPendingWatchdog(maxPendingFrames: 2);
        Check(!watchdog.ShouldReset(2, 0), "上限に達した直後は捨てない");
        Check(!watchdog.ShouldReset(2, 0.4), "0.5 秒未満は捨てない");
        Check(watchdog.ShouldReset(2, 0.5), "0.5 秒出力がなければ捨てる");

        // ためてから出力する型でも、出力が続いていれば捨てない
        watchdog = new EncoderPendingWatchdog(maxPendingFrames: 2);
        watchdog.ShouldReset(2, 0);
        for (var i = 1; i <= 10; i++)
        {
            watchdog.Output(i * 0.4);
            Check(!watchdog.ShouldReset(2, i * 0.4 + 0.1), "出力が続く間は捨てない");
        }
        Check(watchdog.ShouldReset(2, 10 * 0.4 + 0.6), "出力が止まれば捨てる");

        // 上限未満では捨てない。間が空いてから急にたまっても、たまった時点から数える
        watchdog = new EncoderPendingWatchdog(maxPendingFrames: 2);
        watchdog.Output(0);
        Check(!watchdog.ShouldReset(1, 10), "上限未満では捨てない");
        Check(!watchdog.ShouldReset(2, 10), "急にたまってもすぐには捨てない");
        Check(watchdog.ShouldReset(2, 10.5), "たまったまま 0.5 秒で捨てる");

        // 捨てたあとは数え直す
        watchdog.Reset(10.5);
        Check(!watchdog.ShouldReset(2, 10.9), "捨てた直後は捨てない");
        Check(watchdog.ShouldReset(2, 11.5), "再び止まれば捨てる");
    }

    private void ReachableAddressSelection()
    {
        ReachableAddresses.Candidate Candidate(
            string address, bool pointToPoint = false, bool loopback = false, bool linkLocal = false) =>
            new(address, IPAddress.Parse(address).GetAddressBytes(),
                IsIPv4: !address.Contains(':'), pointToPoint, loopback, linkLocal);

        var selected = ReachableAddresses.Select(
        [
            Candidate("192.0.2.10"),
            Candidate("100.64.0.10", pointToPoint: true),
            Candidate("198.51.100.20"),
            Candidate("192.0.2.10"),
            Candidate("10.0.0.2", pointToPoint: true),
            Candidate("127.0.0.1", loopback: true),
            Candidate("169.254.1.2", linkLocal: true),
            Candidate("fd7a:115c:a1e0::1", pointToPoint: true),
        ]);
        // LAN を先に、Tailscale を後に。重なり・VPN・ループバック・リンクローカル・IPv6 は出さない
        Check(selected.SequenceEqual(["192.0.2.10", "198.51.100.20", "100.64.0.10"]),
            $"出すアドレスの選択 ({string.Join(",", selected)})");
        Check(ReachableAddresses.Endpoints(selected, 29610)
                .SequenceEqual(["192.0.2.10:29610", "198.51.100.20:29610", "100.64.0.10:29610"]),
            "アドレスとポートの形");
    }

    private void InsertTextSegments()
    {
        string Describe(string text) => string.Join("|", InsertTextPlan.Segments(text)
            .Select(segment => segment.Kind == InsertTextPlan.SegmentKind.Enter
                ? "<Enter>"
                : segment.Text));
        Equal("こんにちは", Describe("こんにちは"), "改行なしはそのまま");
        Equal("一行目|<Enter>|二行目", Describe("一行目\n二行目"), "\\n は Enter");
        Equal("一行目|<Enter>|二行目", Describe("一行目\r\n二行目"), "\\r\\n は Enter 1 回");
        Equal("一行目|<Enter>|二行目", Describe("一行目\r二行目"), "\\r は Enter");
        Equal("<Enter>|<Enter>", Describe("\n\n"), "改行だけ");
        Equal("末尾|<Enter>", Describe("末尾\n"), "末尾の改行");
        Equal("", Describe(""), "空文字");
        Equal("👋|<Enter>|a", Describe("👋\na"), "サロゲートペアを壊さない");
    }

    private void ServicePeerDecisions()
    {
        var self = new TailscaleSelf("nSelf", 42, ["100.64.0.1"]);
        var own = new List<IPAddress>
        {
            IPAddress.Parse("100.64.0.1"), IPAddress.Parse("192.168.1.10"),
            IPAddress.Parse("fd7a:115c:a1e0::1"),
        };
        var ios = new TailscalePeer("nIos", 42, "iOS");
        var remote = IPAddress.Parse("100.64.0.2");
        Equal(ServicePeerPolicy.Decision.AllowedSameUserIos,
            ServicePeerPolicy.Decide(remote, own, ios, self, []), "同じ利用者の iOS は通す");
        Equal(ServicePeerPolicy.Decision.DeniedNotAllowed,
            ServicePeerPolicy.Decide(remote, own, ios with { UserId = 7 }, self, []),
            "別の利用者の iOS は断る");
        Equal(ServicePeerPolicy.Decision.DeniedNotAllowed,
            ServicePeerPolicy.Decide(remote, own, ios with { Os = "macOS" }, self, []),
            "同じ利用者でも iOS 以外は断る");
        Equal(ServicePeerPolicy.Decision.DeniedNotAllowed,
            ServicePeerPolicy.Decide(remote, own, ios with { Os = null }, self, []),
            "OS が分からなければ断る");
        Equal(ServicePeerPolicy.Decision.AllowedListed,
            ServicePeerPolicy.Decide(remote, own, new TailscalePeer("nMac", 7, "macOS"), self, ["nMac"]),
            "管理者が識別子で足した端末は通す");
        Equal(ServicePeerPolicy.Decision.DeniedNotAllowed,
            ServicePeerPolicy.Decide(remote, own, new TailscalePeer("nOther", 7, "macOS"), self, ["nMac"]),
            "名前ではなく識別子で決める");
        Equal(ServicePeerPolicy.Decision.DeniedLoopback,
            ServicePeerPolicy.Decide(IPAddress.Parse("127.0.0.1"), own, ios, self, ["nIos"]),
            "ループバックは一覧にあっても断る");
        Equal(ServicePeerPolicy.Decision.DeniedLoopback,
            ServicePeerPolicy.Decide(IPAddress.Parse("::1"), own, ios, self, []), "IPv6 ループバックも断る");
        Equal(ServicePeerPolicy.Decision.DeniedOwnAddress,
            ServicePeerPolicy.Decide(IPAddress.Parse("192.168.1.10"), own, ios, self, ["nIos"]),
            "自分の LAN アドレスは断る");
        Equal(ServicePeerPolicy.Decision.DeniedOwnAddress,
            ServicePeerPolicy.Decide(IPAddress.Parse("::ffff:100.64.0.1"), own, ios, self, []),
            "IPv4 対応の形の自分のアドレスも断る");
        Equal(ServicePeerPolicy.Decision.DeniedOwnAddress,
            ServicePeerPolicy.Decide(remote, own, ios with { StableId = "nSelf" }, self, ["nSelf"]),
            "自分自身の識別子は断る");
        Equal(ServicePeerPolicy.Decision.DeniedUnverified,
            ServicePeerPolicy.Decide(remote, own, null, self, []), "whois が取れなければ断る");
        Equal(ServicePeerPolicy.Decision.DeniedUnverified,
            ServicePeerPolicy.Decide(remote, own, ios, null, []), "自分を特定できなければ断る");

        var whois = TailscaleJson.ParseWhois(Encoding.UTF8.GetBytes(
            """{"Node":{"StableID":"nIos","User":42,"Hostinfo":{"Hostname":"localhost","OS":"iOS"}},"UserProfile":{"ID":42}}"""));
        Check(whois is { StableId: "nIos", UserId: 42, Os: "iOS" }, "whois を読める");
        Check(TailscaleJson.ParseWhois(Encoding.UTF8.GetBytes(
            """{"Node":{"StableID":"nIos","User":42},"UserProfile":{"ID":7}}""")) is null,
            "whois の利用者が食い違えば信用しない");
        Check(TailscaleJson.ParseWhois(Encoding.UTF8.GetBytes("not json")) is null, "壊れた whois は null");
        Check(TailscaleJson.ParseWhois(Encoding.UTF8.GetBytes("""{"Node":{"User":42}}""")) is null,
            "識別子のない whois は null");
        foreach (var broken in new[]
                 {
                     """{"Node":null}""", """{"Node":"x"}""", """{"Node":[]}""", """{"Node":42}""",
                     "null", "\"x\"", "[]", "42",
                     """{"Node":{"StableID":"nIos","User":42},"UserProfile":"x"}""",
                     """{"Node":{"StableID":"nIos","User":"42"}}""",
                 })
        {
            Check(TailscaleJson.ParseWhois(Encoding.UTF8.GetBytes(broken)) is null,
                $"形の違う whois は null ({broken})");
        }
        Check(TailscaleJson.ParseWhois(Encoding.UTF8.GetBytes(
                """{"Node":{"StableID":"nIos","User":42,"Hostinfo":"x"}}""")) is { Os: null },
            "Hostinfo の形が違えば OS は分からない扱い");
        var status = TailscaleJson.ParseStatusSelf(Encoding.UTF8.GetBytes(
            """{"BackendState":"Running","Self":{"ID":"nSelf","UserID":42,"TailscaleIPs":["100.64.0.1"]}}"""));
        Check(status is { StableId: "nSelf", UserId: 42 }, "status の自分を読める");
        Check(TailscaleJson.ParseStatusSelf(Encoding.UTF8.GetBytes(
            """{"BackendState":"Stopped","Self":{"ID":"nSelf","UserID":42}}""")) is null,
            "Tailscale が止まっていれば自分を特定しない");
        foreach (var broken in new[]
                 {
                     """{"Self":null}""", """{"Self":"x"}""", """{"Self":[]}""",
                     "null", "\"x\"", "[]",
                     """{"BackendState":42,"Self":{"ID":"nSelf","UserID":"42"}}""",
                 })
        {
            Check(TailscaleJson.ParseStatusSelf(Encoding.UTF8.GetBytes(broken)) is null,
                $"形の違う status は null ({broken})");
        }
    }

    private void AccessMaskDecisions()
    {
        // FileSystemRights の値そのまま。Modify / FullControl は読み取りも含むので、
        // それらと重なるかで見ると ReadAndExecute まで書ける扱いになってしまう
        const uint readAndExecute = 131241;
        const uint read = 131209;
        const uint write = 278;
        const uint modify = 197055;
        const uint fullControl = 2032127;
        Check(!AccessMaskPolicy.HasWriteAccess(readAndExecute, isDirectory: true, inheritOnly: false),
            "読み取りと実行だけの許可は書けない (フォルダ)");
        Check(!AccessMaskPolicy.HasWriteAccess(readAndExecute, isDirectory: false, inheritOnly: false),
            "読み取りと実行だけの許可は書けない (ファイル)");
        Check(!AccessMaskPolicy.HasWriteAccess(read, isDirectory: false, inheritOnly: false),
            "読み取りだけの許可は書けない");
        Check(!AccessMaskPolicy.HasWriteAccess(0x80000000, isDirectory: false, inheritOnly: false),
            "GENERIC_READ は書けない");
        Check(!AccessMaskPolicy.HasWriteAccess(0x20000000, isDirectory: false, inheritOnly: false),
            "GENERIC_EXECUTE は書けない");
        Check(AccessMaskPolicy.HasWriteAccess(write, isDirectory: false, inheritOnly: false),
            "書き込みの許可は書ける");
        Check(AccessMaskPolicy.HasWriteAccess(modify, isDirectory: false, inheritOnly: false),
            "Modify は書ける");
        Check(AccessMaskPolicy.HasWriteAccess(fullControl, isDirectory: true, inheritOnly: false),
            "FullControl は書ける");
        Check(AccessMaskPolicy.HasWriteAccess(0x40000000, isDirectory: false, inheritOnly: false),
            "GENERIC_WRITE は書ける");
        Check(AccessMaskPolicy.HasWriteAccess(0x10000000, isDirectory: false, inheritOnly: false),
            "GENERIC_ALL は書ける");
        Check(AccessMaskPolicy.HasWriteAccess(AccessMaskPolicy.Delete, isDirectory: false, inheritOnly: false),
            "削除だけの許可も書ける扱い");
        Check(AccessMaskPolicy.HasWriteAccess(
                AccessMaskPolicy.ChangePermissions, isDirectory: false, inheritOnly: false),
            "許可を変えられる相手は書ける扱い");
        Check(AccessMaskPolicy.HasWriteAccess(
                AccessMaskPolicy.TakeOwnership, isDirectory: false, inheritOnly: false),
            "所有者になれる相手は書ける扱い");
        Check(AccessMaskPolicy.HasWriteAccess(
                AccessMaskPolicy.DeleteSubdirectoriesAndFiles, isDirectory: true, inheritOnly: false),
            "中の物を消せる許可は書ける扱い");
        Check(!AccessMaskPolicy.HasWriteAccess(write, isDirectory: false, inheritOnly: true),
            "継承専用の書き込みはファイル自体には効かない");
        Check(AccessMaskPolicy.HasWriteAccess(write, isDirectory: true, inheritOnly: true),
            "継承専用の書き込みはフォルダの中の物に効くので書ける扱い");
        Check(!AccessMaskPolicy.HasWriteAccess(readAndExecute, isDirectory: true, inheritOnly: true),
            "継承専用の読み取りと実行は書けない");
    }

    private void DesktopClassifications()
    {
        Equal(DesktopKind.Default,
            DesktopClassifier.Classify("Default", false, "explorer.exe", true), "通常のデスクトップ");
        Equal(DesktopKind.Blocked,
            DesktopClassifier.Classify("Default", true, "explorer.exe", true), "ロック中は Default でも渡さない");
        Equal(DesktopKind.Blocked,
            DesktopClassifier.Classify("Default", null, "explorer.exe", true), "ロック状態不明は渡さない");
        Equal(DesktopKind.SecureConsent,
            DesktopClassifier.Classify("Winlogon", false, "consent.exe", true), "UAC の確認画面");
        Equal(DesktopKind.Blocked,
            DesktopClassifier.Classify("Winlogon", true, "consent.exe", true), "ロック中は UAC でも渡さない");
        Equal(DesktopKind.Blocked,
            DesktopClassifier.Classify("Winlogon", null, "consent.exe", true), "分からなければロック扱い");
        Equal(DesktopKind.Blocked,
            DesktopClassifier.Classify("Winlogon", false, "LogonUI.exe", true),
            "サインイン画面・Ctrl+Alt+Del の画面には渡さない");
        Equal(DesktopKind.Blocked,
            DesktopClassifier.Classify("Winlogon", false, null, true), "前面が分からなければ渡さない");
        Equal(DesktopKind.SecureConsent,
            DesktopClassifier.Classify("Winlogon", false, null, true, consentWindowPresent: true),
            "前面が一瞬取れなくても consent の窓があれば UAC として続ける");
        Equal(DesktopKind.SecureConsent,
            DesktopClassifier.Classify("Winlogon", false, "dwm.exe", true, consentWindowPresent: true),
            "前面が別の窓でも consent の窓があれば UAC として続ける");
        Equal(DesktopKind.Blocked,
            DesktopClassifier.Classify("Winlogon", false, null, true,
                consentWindowPresent: true, logonUiWindowPresent: true),
            "LogonUI の窓が見えれば consent があっても渡さない");
        Equal(DesktopKind.Blocked,
            DesktopClassifier.Classify("Winlogon", false, "consent.exe", true,
                consentWindowPresent: true, logonUiWindowPresent: true),
            "LogonUI の窓が見えれば前面が consent でも渡さない");
        Equal(DesktopKind.Blocked,
            DesktopClassifier.Classify("Winlogon", false, "LogonUI.exe", true,
                consentWindowPresent: true),
            "前面が LogonUI なら渡さない");
        Equal(DesktopKind.Blocked,
            DesktopClassifier.Classify("Winlogon", true, null, true, consentWindowPresent: true),
            "ロック中は consent の窓があっても渡さない");
        Equal(DesktopKind.Blocked,
            DesktopClassifier.Classify("Winlogon", false, "consent.exe", false),
            "SYSTEM でなければセキュア デスクトップは扱わない");
        Equal(DesktopKind.Blocked,
            DesktopClassifier.Classify("Screen-saver", false, null, true), "知らないデスクトップには渡さない");
        Equal(DesktopKind.Blocked,
            DesktopClassifier.Classify(null, false, null, true), "名前が取れなければ渡さない");

        var tracker = new DesktopTransitionTracker(DesktopKind.Default);
        Equal(DesktopTransitionTracker.Action.RecaptureWithKeyFrame,
            tracker.Observe(DesktopKind.SecureConsent), "UAC へ切り替わったら取り直してキーフレーム");
        Equal(DesktopTransitionTracker.Action.None,
            tracker.Observe(DesktopKind.SecureConsent), "変わらなければ何もしない");
        Equal(DesktopTransitionTracker.Action.RecaptureWithKeyFrame,
            tracker.Observe(DesktopKind.Default), "UAC から戻っても取り直す");
        Equal(DesktopTransitionTracker.Action.SuspendForLock,
            tracker.Observe(DesktopKind.Blocked), "ロックに入ったら止める");
        Equal(DesktopTransitionTracker.Action.ResumeFromLock,
            tracker.Observe(DesktopKind.Default), "ロックから戻ったら再開する");

        // DXGI 複製の作り直し判定。UAC の出入りで映るまでの遅れをなくす要
        var policy = new DuplicationCapturePolicy();
        policy.DuplicationCreated(DesktopKind.SecureConsent, 100);
        Check(!policy.ShouldRecreateOnTimeout(100.24), "作ってすぐは作り直さない");
        Check(policy.ShouldRecreateOnTimeout(100.25), "1 枚も写せなければ 0.25 秒で作り直す");
        policy.DuplicationCreated(DesktopKind.SecureConsent, 100.25);
        Check(policy.FrameArrived(DesktopKind.SecureConsent, 0),
            "作り直した直後の 1 枚は LastPresentTime が 0 でも写す");
        Check(policy.CapturedOnDesktop, "写せたら今のデスクトップを写せたことにする");
        Check(!policy.ShouldRecreateOnTimeout(110),
            "動かない確認画面でフレームが来なくても作り直し続けない");
        Check(!policy.FrameArrived(DesktopKind.SecureConsent, 0),
            "2 枚目からは LastPresentTime が 0 ならカーソルだけの更新");
        Check(policy.FrameArrived(DesktopKind.SecureConsent, 12345),
            "画面が変わったフレームは写す");

        // UAC から Default へ戻るときも同じ。戻った画面を 1 枚写すまでは作り直す
        policy.DuplicationCreated(DesktopKind.Default, 200);
        Check(!policy.CapturedOnDesktop, "デスクトップが変わったら写せたことにしない");
        Check(policy.ShouldRecreateOnTimeout(200.25), "戻った画面が来なければ 0.25 秒で作り直す");
        policy.DuplicationCreated(DesktopKind.Default, 200.25);
        Check(policy.FrameArrived(DesktopKind.Default, 0),
            "戻った直後の 1 枚も LastPresentTime が 0 でも写す");
        Check(!policy.ShouldRecreateOnTimeout(210), "戻った画面を写したら作り直しを止める");

        // 作ったときと違うデスクトップで届いた 1 枚では、写せたことにしない
        var switched = new DuplicationCapturePolicy();
        switched.DuplicationCreated(DesktopKind.Default, 300);
        Check(switched.FrameArrived(DesktopKind.SecureConsent, 0),
            "切り替わり直後の 1 枚自体は写す");
        Check(!switched.CapturedOnDesktop,
            "作ったときと違うデスクトップの 1 枚では作り直しを止めない");
        Check(switched.ShouldRecreateOnTimeout(300.25),
            "今のデスクトップを写すまで作り直し続ける");
        switched.DuplicationCreated(DesktopKind.SecureConsent, 300.25);
        Check(switched.FrameArrived(DesktopKind.SecureConsent, 0)
              && switched.CapturedOnDesktop,
            "今のデスクトップで作り直して写せたら止める");

        // ロック中は複製を作らないので、時間切れでも作り直しを要求しない
        var blocked = new DuplicationCapturePolicy();
        blocked.DuplicationCreated(DesktopKind.Blocked, 400);
        Check(!blocked.ShouldRecreateOnTimeout(410), "ロック中は作り直さない");
    }

    private void ServiceConfigs()
    {
        var config = ServiceConfig.Parse(
            """{"port":29610,"hostName":"PC","allowedStableIds":["nMac","nMac"],"tailscalePath":"C:\\Program Files\\Tailscale\\tailscale.exe"}""",
            "fallback", out var error);
        Check(config is { Port: 29610, HostName: "PC" } && config.AllowedStableIds.Count == 1 && error is null,
            "設定を読める (重なった識別子は 1 つに)");
        var defaults = ServiceConfig.Parse("{}", "fallback", out _);
        Check(defaults is { Port: ServiceConfig.DefaultPort, HostName: "fallback" }
              && defaults.AllowedStableIds.Count == 0, "空の設定は既定値");
        Check(ServiceConfig.Parse("""{"port":80}""", "x", out error) is null && error is not null,
            "小さいポートは断る");
        Check(ServiceConfig.Parse("""{"allowedStableIds":["has space"]}""", "x", out _) is null,
            "空白入りの識別子は断る");
        Check(ServiceConfig.Parse("""{"allowedStableIds":[42]}""", "x", out _) is null,
            "文字列でない識別子は断る");
        Check(ServiceConfig.Parse("""{"tailscalePath":"tailscale.exe"}""", "x", out _) is null,
            "相対パスの tailscale は断る");
        Check(ServiceConfig.Parse("""{"tailscalePath":"C:\\Windows\\System32\\cmd.exe"}""", "x", out _) is null,
            "tailscale.exe 以外は断る");
        Check(ServiceConfig.Parse("not json", "x", out _) is null, "壊れた設定は断る");
    }

    private void SupervisorPolicies()
    {
        Equal(AgentSupervisorPolicy.Action.Launch, AgentSupervisorPolicy.Decide(1, null), "セッションがあれば起動");
        Equal(AgentSupervisorPolicy.Action.Keep, AgentSupervisorPolicy.Decide(1, 1), "同じセッションならそのまま");
        Equal(AgentSupervisorPolicy.Action.RelaunchInNewSession,
            AgentSupervisorPolicy.Decide(2, 1), "セッションが変わったら起動し直す");
        Equal(AgentSupervisorPolicy.Action.StopAndWait,
            AgentSupervisorPolicy.Decide(null, 1), "サインインがなければ止めて待つ");
        Equal(AgentSupervisorPolicy.Action.Keep, AgentSupervisorPolicy.Decide(null, null), "どちらもなければ待つ");
        Check(AgentSupervisorPolicy.RestartDelay(1) < AgentSupervisorPolicy.RestartDelay(3)
              && AgentSupervisorPolicy.RestartDelay(99) == TimeSpan.FromSeconds(30),
            "起動し直しの間隔は空けて上限がある");

        var gate = new ConnectionGate(maxPending: 2, maxVerifying: 1);
        Check(gate.TryEnterPending() && gate.TryEnterPending() && !gate.TryEnterPending(),
            "名乗る前の接続に上限がある");
        gate.ExitPending();
        Check(gate.TryEnterPending(), "空けば受け付ける");
        Check(gate.TryEnterVerifying() && !gate.TryEnterVerifying(), "確かめの同時数に上限がある");
        gate.ExitVerifying();
        Check(gate.TryEnterVerifying(), "確かめが終われば次を受ける");

        var placed = CursorPlacement.InOutput(100, 50, 32, 32, 1920, 1080, VideoRegion.Full, 960, 540);
        Check(placed == (50, 25, 16, 16), $"カーソルを出力座標へ移す ({placed})");
        Check(CursorPlacement.InOutput(-40, 0, 32, 32, 1920, 1080, VideoRegion.Full, 1920, 1080) is null,
            "画面の外のカーソルは出さない");
        var clipped = CursorPlacement.InOutput(-10, 0, 32, 32, 1920, 1080, VideoRegion.Full, 1920, 1080);
        Check(clipped == (0, 0, 22, 32), $"端のカーソルは切り取る ({clipped})");
        var withSource = CursorPlacement.InOutputWithSource(
            -10, 0, 32, 32, 1920, 1080, VideoRegion.Full, 1920, 1080);
        Check(withSource == ((0, 0, 22, 32), (10, 0, 22, 32)),
            $"切り取った分だけ形の読み取り位置をずらす ({withSource})");

        var color = CursorShapeConverter.ToBgra(CursorShapeKind.Color, 2, 1, 8,
            [10, 20, 30, 128, 40, 50, 60, 255]);
        Check(color is { Width: 2, Height: 1, HasInvert: false }
            && color.Bgra.SequenceEqual(new byte[] { 10, 20, 30, 128, 40, 50, 60, 255 }),
            "色のカーソルはそのまま BGRA にする");
        var masked = CursorShapeConverter.ToBgra(CursorShapeKind.MaskedColor, 2, 1, 8,
            [10, 20, 30, 0, 0, 0, 0, 255]);
        Check(masked is { HasInvert: true } && masked.Bgra[3] == 255 && masked.Bgra[7] == 0,
            "マスク付きの反転画素を見分ける");
        // AND=1010..., XOR=1100...: 反転 / 白 / 透明 / 黒
        var mono = CursorShapeConverter.ToBgra(CursorShapeKind.Monochrome, 4, 2, 1,
            [0b1010_0000, 0b1100_0000]);
        Check(mono is { Width: 4, Height: 1, HasInvert: true }
            && mono.Bgra[3] == 0
            && mono.Bgra[4] == 255 && mono.Bgra[7] == 255
            && mono.Bgra[11] == 0
            && mono.Bgra[12] == 0 && mono.Bgra[15] == 255,
            "モノクロのマスクを BGRA にする");
        Check(CursorShapeConverter.ToBgra(CursorShapeKind.Color, 2, 2, 8, [1, 2, 3]) is null,
            "短いカーソルの形は受け付けない");
    }

    private void InboundLimits()
    {
        Equal(64u * 1024, Wire.MaxInboundPayloadLength(Wire.KindControl), "操作の上限");
        Equal(1024u * 1024, Wire.MaxInboundPayloadLength(Wire.KindAudio), "音声の上限");
        Equal(64u * 1024, Wire.MaxInboundPayloadLength(99), "知らない種類の上限");
        var longName = "{\"hello\":{\"role\":\"control\",\"deviceName\":\""
            + new string('a', 1000) + "\",\"maxVideoWidth\":0,\"maxVideoHeight\":0}}";
        Check(ControlMessageJson.Decode(Encoding.UTF8.GetBytes(longName)) is null,
            "長すぎる端末名を読み飛ばす");
        var longText = "{\"insertText\":{\"_0\":\"" + new string('a', 9000) + "\"}}";
        Check(ControlMessageJson.Decode(Encoding.UTF8.GetBytes(longText)) is null,
            "長すぎる文字入力を読み飛ばす");
    }

    private void InputTelemetries()
    {
        var telemetry = new InputTelemetry();
        Equal("入力受信 0 入力破棄 0", telemetry.FormatSummary(), "初期状態");
        Equal<InputKind?>(InputKind.MouseMove,
            InputTelemetry.KindOf(new ControlMessage.MouseMove(new NormalizedPoint(0.5, 0.5))), "マウス移動の分類");
        Equal<InputKind?>(InputKind.InsertText,
            InputTelemetry.KindOf(new ControlMessage.InsertText("secret-text")), "文字入力の分類");
        Equal<InputKind?>(null, InputTelemetry.KindOf(new ControlMessage.RequestKeyFrame()), "入力以外は null");

        telemetry.RecordReceived(InputKind.MouseMove);
        telemetry.RecordReceived(InputKind.MouseMove);
        telemetry.RecordReceived(InputKind.MouseButton);
        telemetry.RecordReceived(InputKind.Key);
        telemetry.RecordReceived(InputKind.InsertText);
        telemetry.RecordDropped(InputDropReason.ScreenLocked);
        telemetry.RecordDropped(InputDropReason.SendFailed);

        Equal(5L, telemetry.TotalReceived(), "受信合計");
        Equal(2L, telemetry.TotalDropped(), "破棄合計");
        var summary = telemetry.FormatSummary();
        Check(summary.Contains("入力受信 5(移動2 ボタン1 キー1 文字1)"), $"受信集計の書式 ({summary})");
        Check(summary.Contains("入力破棄 2(ロック中1 送信失敗1)"), $"破棄集計の書式 ({summary})");
        Check(!summary.Contains("secret"), "入力の中身を含めない");

        telemetry.Reset();
        Equal(0L, telemetry.TotalReceived(), "リセット後の受信");
        Equal(0L, telemetry.TotalDropped(), "リセット後の破棄");

        // 省電力待機で消えた画面を起こす判定
        Check(DisplayWakePolicy.ShouldWake(DesktopKind.Default, null),
            "通常デスクトップの実取り込みでは画面を起こす");
        Check(DisplayWakePolicy.ShouldWake(DesktopKind.SecureConsent, InputSafetyOptions.None),
            "UAC 確認画面では画面を起こす");
        Check(!DisplayWakePolicy.ShouldWake(DesktopKind.Blocked, null),
            "ロック画面・サインイン画面では画面を起こさない");
        Check(!DisplayWakePolicy.ShouldWake(DesktopKind.Default, new InputSafetyOptions(true, null)),
            "LogOnly の安全装置では画面を起こさない");
        Check(!DisplayWakePolicy.ShouldWake(DesktopKind.Default, new InputSafetyOptions(false, 1234)),
            "OnlyProcessId の安全装置では画面を起こさない");
        Check(!DisplayWakePolicy.ShouldWake(DesktopKind.Default, null, isRealCapture: false),
            "合成取り込みでは画面を起こさない");
    }

    private void BuildCommitPolicies()
    {
        Equal<string?>("4ebe335", BuildCommitPolicy.Known("4ebe335"), "通常のコミットは有効");
        Equal<string?>(null, BuildCommitPolicy.Known(null), "null は未知");
        Equal<string?>(null, BuildCommitPolicy.Known(""), "空文字は未知");
        Equal<string?>(null, BuildCommitPolicy.Known("   "), "空白だけは未知");
        Equal<string?>(null, BuildCommitPolicy.Known("unknown"), "unknown は未知");
        Equal<string?>(null, BuildCommitPolicy.Known("$(PadBridgeCommit)"), "未展開変数は未知");

        Check(BuildCommitPolicy.ShouldSendReply("4ebe335", "4ebe335"),
            "同じコミットが届いたときだけ送り返す");
        Check(!BuildCommitPolicy.ShouldSendReply("4ebe335", "2a44d40"),
            "違うコミットには送り返さない");
        Check(!BuildCommitPolicy.ShouldSendReply("4ebe335", "4ebe335-dirty"),
            "dirty の違いでも送り返さない");
        Check(!BuildCommitPolicy.ShouldSendReply("4ebe335", "4EBE335"),
            "大文字小文字が違えば送り返さない");
        Check(!BuildCommitPolicy.ShouldSendReply("4ebe335", null),
            "BuildCommit を送らない古いアプリには送らない");
        Check(!BuildCommitPolicy.ShouldSendReply("4ebe335", ""),
            "空文字の相手には送らない");
        Check(!BuildCommitPolicy.ShouldSendReply("4ebe335", "unknown"),
            "unknown の相手には送らない");
        Check(!BuildCommitPolicy.ShouldSendReply("4ebe335", "$(PADBRIDGE_COMMIT)"),
            "未展開変数の相手には送らない");
        Check(!BuildCommitPolicy.ShouldSendReply(null, "4ebe335"),
            "自分のコミットが null なら送らない");
        Check(!BuildCommitPolicy.ShouldSendReply("unknown", "unknown"),
            "双方が unknown でも送らない");
        Check(!BuildCommitPolicy.ShouldSendReply(null, null),
            "双方が null なら送らない");
    }
}
