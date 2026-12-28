namespace PadBridge.Windows.Core;

/// 入力デスクトップの種類。画面と入力を渡してよいのは Default と UAC の確認画面だけで、
/// ロック画面・サインイン画面・分からないものには渡さない。
public enum DesktopKind
{
    /// 通常のデスクトップ。
    Default,
    /// UAC の確認画面 (セキュア デスクトップ)。SYSTEM の実行プロセスだけが扱える。
    SecureConsent,
    /// ロック画面・サインイン画面・その他。画面も入力も渡さない。
    Blocked,
}

/// 入力デスクトップの名前だけでは UAC とロックを区別できない (どちらも Winlogon) ので、
/// セッションのロック状態と、前面のプロセスを合わせて見分ける。
public static class DesktopClassifier
{
    /// desktopName は入力デスクトップの名前 (取れなければ null)、
    /// sessionLocked はセッションのロック状態 (分からなければ null)、
    /// foregroundProcessName は入力デスクトップで前面にあるプロセスの名前 (分からなければ null)、
    /// canUseSecureDesktop は SYSTEM で動いていてセキュア デスクトップを扱えるかどうか、
    /// consentWindowPresent はそのデスクトップに見える consent.exe の窓があるかどうか、
    /// logonUiWindowPresent はそのデスクトップに見える LogonUI.exe の窓があるかどうか。
    public static DesktopKind Classify(
        string? desktopName,
        bool? sessionLocked,
        string? foregroundProcessName,
        bool canUseSecureDesktop,
        bool consentWindowPresent = false,
        bool logonUiWindowPresent = false)
    {
        if (sessionLocked == true)
        {
            return DesktopKind.Blocked;
        }
        if (string.Equals(desktopName, "Default", StringComparison.OrdinalIgnoreCase))
        {
            // ロック中なのに Default という矛盾した読み取りは、ロック扱いに倒す
            return sessionLocked == false ? DesktopKind.Default : DesktopKind.Blocked;
        }
        if (!string.Equals(desktopName, "Winlogon", StringComparison.OrdinalIgnoreCase))
        {
            // Screen-saver や Disconnect など、知らないデスクトップには渡さない
            return DesktopKind.Blocked;
        }
        // Winlogon: ロック状態が分からなければロック扱いにする
        if (sessionLocked != false || !canUseSecureDesktop)
        {
            return DesktopKind.Blocked;
        }
        // LogonUI の窓が見えるときは、ロック・サインイン・Ctrl+Alt+Del の画面なので必ず止める
        if (logonUiWindowPresent
            || string.Equals(foregroundProcessName, "LogonUI.exe", StringComparison.OrdinalIgnoreCase))
        {
            return DesktopKind.Blocked;
        }
        // ロックされていない Winlogon でも、UAC の確認 (consent.exe) があるときだけ通す。
        // 前面の窓は切り替わりの瞬間に取れないことがあり、そのたびにロック中と知らせると
        // iPad の表示が点滅するので、前面だけでなくデスクトップ上の consent.exe の窓も見る
        return string.Equals(foregroundProcessName, "consent.exe", StringComparison.OrdinalIgnoreCase)
               || consentWindowPresent
            ? DesktopKind.SecureConsent
            : DesktopKind.Blocked;
    }

    public static bool CanShowAndInject(DesktopKind kind) => kind != DesktopKind.Blocked;
}

/// デスクトップの切り替わりで何をするかの判定。接続は切らずに追従する。
public sealed class DesktopTransitionTracker
{
    public enum Action
    {
        None,
        /// Default と UAC の切り替わり。取り込みを作り直し、次をキーフレームにする。
        RecaptureWithKeyFrame,
        /// ロック・サインインに入った。映像を止め、入力を捨て、ロック中と知らせる。
        SuspendForLock,
        /// ロック・サインインから戻った。映像を再開し、キーフレームから送る。
        ResumeFromLock,
    }

    private DesktopKind _current;

    public DesktopTransitionTracker(DesktopKind initial = DesktopKind.Blocked) => _current = initial;

    public DesktopKind Current => _current;

    public Action Observe(DesktopKind next)
    {
        var previous = _current;
        _current = next;
        if (previous == next)
        {
            return Action.None;
        }
        if (next == DesktopKind.Blocked)
        {
            return Action.SuspendForLock;
        }
        if (previous == DesktopKind.Blocked)
        {
            return Action.ResumeFromLock;
        }
        return Action.RecaptureWithKeyFrame;
    }
}

/// 省電力で消えている画面を、映像の開始時に起こすかどうかの判定。
/// PowerSetRequest(DisplayRequired) は画面が消えないようにするだけで、
/// すでに消えた画面は点けないことがある。消えたままだと DXGI の取り込みにフレームが来ないため、
/// 0 移動の相対マウス入力で起こす。
/// ロック画面・サインイン画面 (Blocked)、確認用の安全装置 (LogOnly / OnlyProcessId)、
/// 合成キャプチャでは何もしない。
public static class DisplayWakePolicy
{
    public static bool ShouldWake(DesktopKind kind, InputSafetyOptions? safety, bool isRealCapture = true)
    {
        if (!isRealCapture || kind == DesktopKind.Blocked)
        {
            return false;
        }
        if (safety is { LogOnly: true } or { OnlyProcessId: not null })
        {
            return false;
        }
        return true;
    }
}
