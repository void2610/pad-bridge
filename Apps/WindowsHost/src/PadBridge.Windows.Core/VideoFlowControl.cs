namespace PadBridge.Windows.Core;

// PadBridgeKit の VideoFlowControl / BitRateController を基にしているが、Windows 版では
// 遅い回線や途絶時に古い絵が TCP 送信バッファへ積み上がる問題を防ぐため、次の 3 点を変えている:
// 1. StallTimeout (2 秒) で _inFlight を空にして追加送信しない (TCP は順送りのため、
//    空にして 3 枚ずつ足すと古い絵の ACK が無視され続け、遅延が際限なく膨らむ)。
// 2. 深刻な滞留 (ベースの往復遅延 + 0.25 秒以上) では 1 枚ずつ送り、送信バッファの滞留を抑える。
// 3. ACK を返す相手に対して一定時間 (StallResetTimeout = 4 秒) 送信が進まないときは、
//    映像用の接続をリセットして古い送信バッファを捨て、最新の絵から再開する。
//    ただし遅いが生存している回線で大きなキーフレームを転送中に誤切断しないよう、
//    SIO_TCP_INFO の送信進捗 (BytesAcked) で「進んでいる」と「途絶」を分ける。

/// 映像のフレームを送ってよいかを、iPad から受信確認 (ACK) が届いていないフレームの数で決める。
/// 送信完了の通知は OS の送信バッファに入った時点で届く。バッファは何秒分も吸い込むので、
/// それで数えると、回線が遅いときに遅延が秒単位で積み上がる。
public sealed class VideoFlowControl
{
    /// ACK を待つフレームがこの数に達したら、ACK が遅れていないかを見る。RTT の見積もりがないうちは、この数で止める。
    public const int MaxInFlight = 3;
    /// ベースの往復遅延を超えて、ACK の遅れをここまで許す (60fps で 3 フレーム分)。輻輳したときの遅延は、およそこの時間に収まる。
    public const double QueueingAllowance = 0.05;
    /// ベースの往復遅延を超えてこの秒数以上滞留していたら、1 枚ずつに絞って遅延の積み上がりを抑える。
    public const double SevereQueueingDelay = 0.25;
    /// RTT が長い回線でも、ACK を待つフレームはこれより増やさない。
    public const int MaxInFlightOnSlowRoundTrip = 30;
    // ベースの往復遅延は、最近の RTT の最小値。経路が変わって長くなったときに追従できるよう、この秒数ごとに測り直す
    private const double RoundTripWindow = 30;
    /// 互換用に残す定数。Mac 版では 2 秒で _inFlight を空にしていたが、Windows 版では空にせず待機し、
    /// StallResetTimeout を超えたら映像接続のリセットで古い送信バッファを捨てる。
    public const double StallTimeout = 2;
    /// ACK を返す相手に対して、送信済みフレームがあるのにこの秒数 ACK も TCP の送信進捗も
    /// 一切進まなければ接続リセット対象とする。
    public const double StallResetTimeout = 4;
    /// TCP 進捗とみなす最小バイト増分 (4 KB)。
    /// Windows の TCP は受信側停止中 (SndWnd=0) でも Silly Window Syndrome 末尾の 1KB 程度の送信や
    /// 1 バイトのゼロウィンドウプローブで BytesOut が増えることがある (実測で確認)。
    /// 4 KB (2 MSS 超) 以上の増加のみを進捗とみなすことで、プローブ誤認を防ぎつつ、
    /// 300 kbps (37.5 KB/s) でも約 0.11 秒、100 kbps でも約 0.33 秒で進捗を検知できる。
    public const ulong MinTcpProgressBytes = 4096;
    /// TCP の進み具合 (SIO_TCP_INFO) が取れないときのフォールバック計算に使う下限速度 (300 kbps)。
    /// 確かな根拠が取れないときは、遅い回線で大きなキーフレームを切らないよう長い側に倒す。
    public const double FallbackMinimumBitsPerSecond = 300_000;
    /// フォールバック待機時間の上限 (秒)。TCP 情報が取れないまま無限に待ち続けないため。
    public const double MaxFallbackResetTimeout = 30;
    /// 接続直後に最初の ACK が返るのを待つ猶予。遅い回線で初期キーフレームの ACK 前に
    /// 大量フレームを OS 送信バッファへ流し込むのを防ぎつつ、ACK 未対応の古い iPad にもフォールバックする。
    public const double InitialAckGrace = 2;
    // ACK を返さない古い iPad アプリのときに、記憶しておくフレーム数の上限
    private const int MaxRemembered = 120;
    // 直近の RTT の窓。60fps で 9 フレームほど
    private const double RecentWindow = 0.15;
    // ACK がこれだけ来なければ、途絶したとみなす
    private const double AcknowledgementGap = 0.3;

    /// ACK で到達が確認できた分。
    public readonly record struct Delivery(int Bytes, double? BusyDuration, double? RoundTrip = null);

    /// TCP ソケット (SIO_TCP_INFO) から読み取った送信進捗。
    /// BytesAcked は相手 TCP スタックに到達確認された累積バイト数 (BytesOut - BytesRetrans - BytesInFlight)。
    /// 再送で BytesOut が増えても BytesRetrans を差し引くため、途絶中の再送を進捗と誤認しない。
    public readonly record struct TcpSendProgress(ulong BytesAcked, uint BytesInFlight, uint BytesRetrans);

    private readonly List<(long PresentationTimeMicros, bool IsKeyFrame, int Bytes, double SentAt)> _inFlight = [];
    private double? _lastAcknowledgedAt;
    private ulong? _lastTcpBytesAcked;
    private int _tcpSampleCount;
    private double? _lastTcpProgressAt;
    private double? _estimatedBitsPerSecond;
    private (double Since, double Value)? _roundTripMinimum;
    private double? _previousRoundTripMinimum;
    // 直近の RTT。Wi-Fi のジッターなら一部だけが遅れ、回線が輻輳するとどれも遅れるので、この中の最小値で見分ける
    private readonly List<(double Time, double Value)> _recentRoundTrips = [];

    /// iPad が ACK を返すと判明したか。ACK を返さない古い iPad アプリには、送信待ちの数で破棄する。
    public bool IsAcknowledged { get; private set; }

    /// 最後に届いた ACK の往復時間。まだなければ null。
    public double? LastRoundTrip { get; private set; }

    /// isAcknowledged は、同じ iPad へのキャプチャを作り直したときに引き継ぐ。
    public VideoFlowControl(bool isAcknowledged = false) => IsAcknowledged = isAcknowledged;

    public int InFlightCount => _inFlight.Count;

    /// ACK 待ちフレームの合計バイト数。
    public long InFlightBytes
    {
        get
        {
            long total = 0;
            foreach (var frame in _inFlight)
            {
                total += frame.Bytes;
            }
            return total;
        }
    }

    /// キーフレームの ACK を待っているか。キーフレームは大きく、遅い回線では送信に何フレーム分もかかるので、
    /// その間に破棄したフレームでビットレートを下げない。
    /// 接続直後の最初の ACK 待ち猶予 (InitialAckGrace) は IsWaitingForInitialAck で別に判定する。
    public bool IsWaitingForKeyFrame => IsAcknowledged && _inFlight.Any(frame => frame.IsKeyFrame);

    /// 初回 ACK の到着を待って送信を控えている間か。この間のスキップは輻輳による破棄に数えない。
    public bool IsWaitingForInitialAck(double time) =>
        !IsAcknowledged && _inFlight.Count > 0 && time - _inFlight[0].SentAt < InitialAckGrace;

    /// 一番古い ACK 待ちフレームを送ってからの経過時間。ACK 待ちが無ければ null。
    public double? OldestInFlightAge(double time) =>
        _inFlight.Count > 0 ? Math.Max(0, time - _inFlight[0].SentAt) : null;

    /// 送信済みフレームがある状態で、最後に ACK を受け取ってから (または先頭送信から) 何秒待っているか。
    /// 遅い回線でも ACK が少しずつ届いていれば短く保たれ、途絶したときだけ伸び続ける。
    public double AckWaitDuration(double time)
    {
        if (!IsAcknowledged || _inFlight.Count == 0)
        {
            return 0;
        }
        var waitSince = _lastAcknowledgedAt is { } lastAck
            ? Math.Max(_inFlight[0].SentAt, lastAck)
            : _inFlight[0].SentAt;
        return Math.Max(0, time - waitSince);
    }

    /// SIO_TCP_INFO で読み取った TCP の送信進捗を記録する。
    /// 判定方法に SIO_TCP_INFO を選んだ理由:
    /// 送信中バイト数と過去の計測速度から待ち時間を見積もる方式だけでは、
    /// 回線が急に遅くなった直後のキーフレームを誤切断したり、逆に高速回線での途絶検知が
    /// キーフレームサイズに引っ張られて長引いたりする。TCP の BytesAcked が増えている間は
    /// 相手へ実データが確実に届いているため、遅い回線でも転送完了まで切らず、
    /// 本当の途絶・受信停止では BytesAcked が止まるため StallResetTimeout (4 秒) で切れる。
    public void ObserveTcpProgress(TcpSendProgress progress, double time)
    {
        if (_lastTcpBytesAcked is not { } previous)
        {
            // 初回サンプルは基準値のみ記録し、進捗ありとはみなさない
            _lastTcpBytesAcked = progress.BytesAcked;
            _tcpSampleCount = 1;
            return;
        }
        _tcpSampleCount++;
        if (progress.BytesAcked > previous && progress.BytesAcked - previous >= MinTcpProgressBytes)
        {
            _lastTcpBytesAcked = progress.BytesAcked;
            _lastTcpProgressAt = time;
        }
    }

    /// 送信済みフレームがある状態で、ACK も TCP の送信進捗も一切進んでいない秒数。
    public double StallDuration(double time)
    {
        if (!IsAcknowledged || _inFlight.Count == 0)
        {
            return 0;
        }
        var waitSince = _inFlight[0].SentAt;
        if (_lastAcknowledgedAt is { } lastAck)
        {
            waitSince = Math.Max(waitSince, lastAck);
        }
        if (_lastTcpProgressAt is { } lastTcp)
        {
            waitSince = Math.Max(waitSince, lastTcp);
        }
        return Math.Max(0, time - waitSince);
    }

    /// 接続リセットまでの待ち時間。
    /// TCP 進捗の比較根拠があるときは StallResetTimeout (4 秒) で切る。
    /// TCP 進捗が取れない (または初回基準値のみで比較できない) ときは確かな根拠がないため、
    /// 送信中バイト数と保守的な回線速度から長い側に倒した待ち時間を使う。
    public double ResetTimeoutSeconds(bool hasTcpProgressEvidence)
    {
        if (hasTcpProgressEvidence)
        {
            return StallResetTimeout;
        }
        var conservativeBps = _estimatedBitsPerSecond is { } est
            ? Math.Clamp(Math.Min(est, FallbackMinimumBitsPerSecond), 100_000, FallbackMinimumBitsPerSecond)
            : FallbackMinimumBitsPerSecond;
        var transferSeconds = InFlightBytes * 8.0 / conservativeBps;
        var dynamicTimeout = Math.Max(StallResetTimeout, transferSeconds * 2.0 + 1.0);
        return Math.Min(dynamicTimeout, MaxFallbackResetTimeout);
    }

    /// 途絶して ACK も送信進捗も長時間一切進まないか。true なら映像用の接続をリセットして古い送信バッファを捨てる。
    public bool ShouldResetConnection(double time)
    {
        if (!IsAcknowledged || _inFlight.Count == 0)
        {
            return false;
        }
        var hasTcpEvidence = _tcpSampleCount >= 2;
        return StallDuration(time) >= ResetTimeoutSeconds(hasTcpEvidence);
    }

    /// 現在の TCP 送信進捗を反映したうえで、映像用の接続をリセットすべきかを判定する。
    /// tcpProgress が null (SIO_TCP_INFO 取得失敗など) のときは確かな根拠がないため、長い側に倒す。
    public bool ShouldResetConnection(double time, TcpSendProgress? tcpProgress)
    {
        if (!IsAcknowledged || _inFlight.Count == 0)
        {
            return false;
        }
        var hasTcpEvidence = false;
        if (tcpProgress is { } progress)
        {
            ObserveTcpProgress(progress, time);
            hasTcpEvidence = _tcpSampleCount >= 2;
        }
        return StallDuration(time) >= ResetTimeoutSeconds(hasTcpEvidence);
    }

    /// ベースの往復遅延 (最近の ACK の RTT の最小値)。ACK がまだなければ null。
    public double? BaseRoundTrip
    {
        get
        {
            double? result = null;
            if (_roundTripMinimum is { } current)
            {
                result = current.Value;
            }
            if (_previousRoundTripMinimum is { } previous)
            {
                result = result is { } value ? Math.Min(value, previous) : previous;
            }
            return result;
        }
    }

    /// 次のフレームをエンコードして送ってよいか。
    public bool CanSend(double time)
    {
        if (_inFlight.Count == 0)
        {
            return true;
        }
        var oldest = _inFlight[0];
        var oldestAge = time - oldest.SentAt;
        if (!IsAcknowledged)
        {
            // 最初の ACK が届くまで (最大 InitialAckGrace 秒) は 1 枚だけ送って待機する。
            // 遅い回線で初期バーストが OS 送信バッファへ溜まり、BaseRoundTrip が汚染されるのを防ぐ (Mac 版との差分)。
            // InitialAckGrace を過ぎても ACK が来ない古い iPad アプリでは制限を外して従来どおり送る。
            return oldestAge >= InitialAckGrace;
        }
        // 深刻な帯域不足で先頭フレームが大きく滞留しているとき、または直近の RTT が基準より
        // 大きく膨らんでいるときは、MaxInFlight (3 枚) まで積まずに 1 枚ずつへ絞る (Mac 版との差分)
        if (BaseRoundTrip is { } knownBase)
        {
            var recentMin = _recentRoundTrips.Count > 0 ? _recentRoundTrips.Min(r => r.Value) : (double?)null;
            var isSevere = oldestAge >= knownBase + SevereQueueingDelay
                || (recentMin is { } r && r - knownBase >= SevereQueueingDelay);
            if (isSevere)
            {
                return false;
            }
        }
        if (_inFlight.Count < MaxInFlight)
        {
            return true;
        }
        // RTT が長いだけの回線では、ACK を待つフレームが増えても遅延は積み上がらない。フレーム数で止めると、
        // 帯域に余裕があっても 3 フレーム ÷ RTT しか送れず、破棄した分でビットレートを下限まで下げていた。
        // 直近の RTT の最小値がベースの往復遅延に近い間は、ジッターで遅れても破棄しない。
        // 輻輳中 (isQueueing) は MaxInFlight を超えて追加送信しない (Mac 版との差分)。
        if (BaseRoundTrip is { } baseRoundTrip && _inFlight.Count < MaxInFlightOnSlowRoundTrip)
        {
            // ACK が途絶したら、途絶する前の小さな RTT で輻輳していないとみなさない。
            // また、直近の窓 (0.15 秒) に ACK が 2 枚以上届いていないときは、高 RTT 広帯域ではなく
            // 低帯域で 1 枚ずつ遅く届いている可能性があるため MaxInFlight を超えて広げない (Mac 版との差分)。
            var isFresh = _recentRoundTrips.Count >= 2
                && time - _recentRoundTrips[^1].Time <= AcknowledgementGap;
            var recent = _recentRoundTrips.Count > 0 ? _recentRoundTrips.Min(r => r.Value) : (double?)null;
            var isQueueing = !isFresh || (recent is not { } recentValue || recentValue - baseRoundTrip >= QueueingAllowance);
            if (!isQueueing)
            {
                return true;
            }
        }
        // Mac 版と違い、StallTimeout で _inFlight を空にして追加送信しない。
        // 途絶が長引いたときは ShouldResetConnection で映像用の接続をリセットして追いつく。
        return false;
    }

    public void Sent(long presentationTimeMicros, bool isKeyFrame, int bytes, double time)
    {
        _inFlight.Add((presentationTimeMicros, isKeyFrame, bytes, time));
        if (_inFlight.Count > MaxRemembered)
        {
            _inFlight.RemoveRange(0, _inFlight.Count - MaxRemembered);
        }
    }

    /// ACK は到着順に届くので、そのフレームまでを到達したものとする。
    public Delivery Received(long presentationTimeMicros, double time)
    {
        IsAcknowledged = true;
        var count = 0;
        while (count < _inFlight.Count && _inFlight[count].PresentationTimeMicros <= presentationTimeMicros)
        {
            count++;
        }
        var delivered = _inFlight.Take(count).ToList();
        var previousAcknowledgedAt = _lastAcknowledgedAt;
        _inFlight.RemoveRange(0, count);
        _lastAcknowledgedAt = time;
        if (delivered.Count == 0)
        {
            return new Delivery(0, null);
        }
        var first = delivered[0];
        var last = delivered[^1];
        var bytes = delivered.Sum(frame => frame.Bytes);
        var roundTrip = time - last.SentAt;
        if (roundTrip >= 0)
        {
            LastRoundTrip = roundTrip;
        }
        // キーフレームは送信だけで時間がかかるので、その RTT をベースの往復遅延に混ぜない
        if (!last.IsKeyFrame)
        {
            RecordRoundTrip(roundTrip, time);
        }
        if (previousAcknowledgedAt is not { } previous || first.SentAt > previous || time <= previous)
        {
            return new Delivery(bytes, null, roundTrip);
        }
        var busyDuration = time - previous;
        if (bytes > 0 && busyDuration >= 0.05)
        {
            var measuredBps = bytes * 8.0 / busyDuration;
            _estimatedBitsPerSecond = _estimatedBitsPerSecond is { } prevBps
                ? prevBps * 0.7 + measuredBps * 0.3
                : measuredBps;
        }
        return new Delivery(bytes, busyDuration, roundTrip);
    }

    private void RecordRoundTrip(double roundTrip, double time)
    {
        if (roundTrip < 0)
        {
            return;
        }
        _recentRoundTrips.Add((time, roundTrip));
        _recentRoundTrips.RemoveAll(r => time - r.Time > RecentWindow);
        if (_roundTripMinimum is { } current && time - current.Since < RoundTripWindow)
        {
            _roundTripMinimum = (current.Since, Math.Min(current.Value, roundTrip));
        }
        else
        {
            _previousRoundTripMinimum = _roundTripMinimum?.Value;
            _roundTripMinimum = (time, roundTrip);
        }
    }
}

/// 輻輳してフレームを破棄した割合から、映像の平均ビットレートを決める。
/// 輻輳したまま同じサイズのフレームを送ると、破棄されて動きがカクつくので、1 フレームを小さくしてフレーム数を保つ。
/// ただし回線の転送速度より下げない。
public sealed class BitRateController
{
    /// 2 秒ごとに見直す。
    public const double Window = 2;
    private const double DropRatioToLower = 0.1;
    private const double LowerFactor = 0.6;
    private const double RaiseFactor = 1.25;
    private const double ProbeFactor = 1.1;
    private const int CalmWindowsToProbe = 6;
    private const double CeilingShare = 0.95;
    // 上限のこの割合より下げたら「画質低下」、この割合まで戻したら「復帰」とする
    private const double ReducedBelow = 0.7;
    private const double RestoredAtOrAbove = 0.85;
    // 見積もった回線速度のうち、映像に使う割合
    private const double CapacityShare = 0.85;
    // 回線が埋まっていた時間がこれより短いと、速度を見積もらない
    private const double MinimumBusyDuration = 0.2;
    private const int CalmWindowsToRaise = 3;
    // ディスプレイがほとんど動かない間の数フレームでは、割合を判定しない
    private const int MinimumFramesToJudge = 20;

    public int Maximum { get; }
    public int Minimum { get; }
    public int Current { get; private set; }
    /// 回線に合わせて、上限より大きく下げているか。iPad に画質低下を通知するのに使う。
    public bool IsReduced { get; private set; }

    private double? _windowStart;
    private int _offered;
    private int _dropped;
    private int _busyBytes;
    private double _busyDuration;
    private int _calmWindows;
    // 下げたときに見積もった回線速度から決めた回線容量の上限
    private int? _ceiling;

    /// initial は、同じ iPad へのキャプチャを作り直す前のビットレート。
    public BitRateController(int maximum, int minimum = 1_500_000, int? initial = null)
    {
        Maximum = maximum;
        Minimum = Math.Min(minimum, maximum);
        Current = Math.Clamp(initial ?? maximum, Minimum, maximum);
        UpdateReduced();
    }

    /// ACK が届くたびに呼ぶ。回線が埋まっていた間に届いた量から、回線速度を見積もる。
    public void Delivered(VideoFlowControl.Delivery delivery)
    {
        if (delivery.BusyDuration is not { } duration)
        {
            return;
        }
        _busyBytes += delivery.Bytes;
        _busyDuration += duration;
    }

    /// キャプチャしたフレームごとに呼ぶ。ビットレートを変えるときだけ新しい値を返す。
    public int? Record(bool isDropped, double time)
    {
        if (_windowStart is not { } start)
        {
            Begin(time, isDropped);
            return null;
        }
        if (time - start < Window)
        {
            _offered++;
            _dropped += isDropped ? 1 : 0;
            return null;
        }
        // ディスプレイが止まっていて間が空いたときは、直前の数フレームで判定せず数え直す
        var isStale = time - start >= Window * 2;
        var previous = Current;
        if (!isStale && _offered >= MinimumFramesToJudge)
        {
            Judge();
            UpdateReduced();
        }
        Begin(time, isDropped);
        return Current == previous ? null : Current;
    }

    private void Begin(double time, bool isDropped)
    {
        _windowStart = time;
        _offered = 1;
        _dropped = isDropped ? 1 : 0;
        _busyBytes = 0;
        _busyDuration = 0;
    }

    private void Judge()
    {
        if ((double)_dropped / _offered >= DropRatioToLower)
        {
            var target = Current * LowerFactor;
            if (_busyDuration >= MinimumBusyDuration)
            {
                var capacity = _busyBytes * 8.0 / _busyDuration;
                target = Math.Max(target, capacity * CapacityShare);
                _ceiling = (int)(capacity * CeilingShare);
            }
            Current = Math.Clamp((int)target, Minimum, Current);
            _calmWindows = 0;
        }
        else if (_dropped == 0)
        {
            _calmWindows++;
            RaiseIfCalm();
        }
        else
        {
            _calmWindows = 0;
        }
    }

    private void UpdateReduced()
    {
        if (!IsReduced && Current < Maximum * ReducedBelow)
        {
            IsReduced = true;
        }
        else if (IsReduced && Current >= Maximum * RestoredAtOrAbove)
        {
            IsReduced = false;
        }
    }

    private void RaiseIfCalm()
    {
        if (Current >= Maximum)
        {
            return;
        }
        if (_ceiling is { } ceiling && Current >= ceiling)
        {
            // 回線が速くなったかを確かめるときだけ、上限を少し超えてみる
            if (_calmWindows < CalmWindowsToProbe)
            {
                return;
            }
            Current = Math.Min((int)(Current * ProbeFactor), Maximum);
            _ceiling = null;
        }
        else
        {
            if (_calmWindows < CalmWindowsToRaise)
            {
                return;
            }
            var raised = Math.Min((int)(Current * RaiseFactor), Maximum);
            Current = _ceiling is { } limit ? Math.Min(raised, limit) : raised;
        }
        _calmWindows = 0;
    }
}

/// 同じ操作用の接続の間で、新しい映像の接続へ引き継ぐ状態。
/// 映像接続を途絶リセットや画面ロックで作り直したとき、ACK 対応の事実・ビットレート・RTT を引き継ぐ。
/// 別の端末や新しい操作用の接続には引き継がないよう、操作セッションの世代番号で紐付ける。
public readonly record struct VideoStreamState(bool IsAcknowledged, int BitRate, double? RoundTrip);

public sealed class VideoSessionCarryover
{
    private long _sessionId;
    private VideoStreamState? _state;

    public long CurrentSessionId => _sessionId;

    public void BeginControlSession()
    {
        _sessionId++;
        _state = null;
    }

    public void EndControlSession()
    {
        _sessionId++;
        _state = null;
    }

    public void Save(long sessionId, VideoStreamState state)
    {
        if (sessionId == _sessionId)
        {
            _state = state;
        }
    }

    public VideoStreamState? ForSession(long sessionId) =>
        sessionId == _sessionId ? _state : null;
}
