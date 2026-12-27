namespace PadBridge.Windows.Core;

/// DXGI Desktop Duplication の作り直しと、届いたフレームを画面として写すかの判定。
///
/// デスクトップの切り替わり (UAC の出入り) 直後に作った複製は、前のデスクトップに
/// 結び付いたまま今のデスクトップのフレームを一切出さないことがある (w1 で実測)。
/// そのため、今のデスクトップで 1 枚写すまでは短い間隔で複製を作り直し、
/// 写したら作り直しを止める。確認画面のように動かない画面では、写したあと
/// フレームが来ないのが正常で、作り直し続けるとキーフレームの再送が繰り返される。
///
/// 作り直した直後の最初のフレームは画面全体が入っていても LastPresentTime が
/// 0 のことがあり、カーソルだけの更新と見分けが付かない。最初の 1 枚は
/// LastPresentTime によらず必ず写す。2 枚目からは LastPresentTime が 0 なら
/// カーソルだけの更新として扱う。
public sealed class DuplicationCapturePolicy
{
    /// 1 枚も写せていないときに複製を作り直すまでの秒数。
    /// 確認が出てから映るまで・消えてから戻るまでを 1 秒以内にするため短くする。
    public const double RecreateAfterSeconds = 0.25;

    private DesktopKind _desktopKind = DesktopKind.Blocked;
    private DesktopKind _createdKind = DesktopKind.Blocked;
    private double _createdAt;
    private bool _awaitingFirstFrame;
    private bool _capturedOnDesktop;

    /// 今のデスクトップで画面を 1 枚写せたか。写せていれば作り直しはしない。
    public bool CapturedOnDesktop => _capturedOnDesktop;

    /// 作り直した直後の最初のフレームを待っているか。
    public bool AwaitingFirstFrame => _awaitingFirstFrame;

    /// 複製を作った。kind は作った時点で付けていた入力デスクトップの種類。
    public void DuplicationCreated(DesktopKind kind, double now)
    {
        if (kind != _desktopKind)
        {
            _desktopKind = kind;
            _capturedOnDesktop = false;
        }
        _createdKind = kind;
        _createdAt = now;
        _awaitingFirstFrame = true;
    }

    /// フレーム取得が時間切れになった。複製を作り直すべきなら true。
    public bool ShouldRecreateOnTimeout(double now)
        => !_capturedOnDesktop
           && _desktopKind != DesktopKind.Blocked
           && now - _createdAt >= RecreateAfterSeconds;

    /// フレームが届いた。画面として写すべきなら true、カーソルだけの更新なら false。
    /// kind は届いた時点で付けていた入力デスクトップの種類。
    public bool FrameArrived(DesktopKind kind, long lastPresentTime)
    {
        if (kind != _desktopKind)
        {
            // 作ったときと違うデスクトップに切り替わっている。この 1 枚では
            // 今のデスクトップを写せたことにはしない (時間切れで作り直す)
            _desktopKind = kind;
            _capturedOnDesktop = false;
        }
        var first = _awaitingFirstFrame;
        _awaitingFirstFrame = false;
        if (!first && lastPresentTime == 0)
        {
            return false;
        }
        if (kind == _createdKind)
        {
            _capturedOnDesktop = true;
        }
        return true;
    }
}
