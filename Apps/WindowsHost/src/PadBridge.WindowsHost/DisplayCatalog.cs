using PadBridge.Windows.Core;

namespace PadBridge.WindowsHost;

/// 接続されているディスプレイ 1 台分。Bounds は物理ピクセル座標。
public sealed record DisplayInfo(
    uint Id,
    IntPtr Monitor,
    string Name,
    string DeviceName,
    DisplayRect Bounds,
    DisplayRect WorkArea,
    bool IsMain,
    bool IsMirror,
    double Scale)
{
    public int PixelWidth => (int)Bounds.Width;
    public int PixelHeight => (int)Bounds.Height;
}

/// ディスプレイの一覧を読み取る。Mac 版の DisplayCatalog に対応する。
public static class DisplayCatalog
{
    /// 一覧と、ID から引くための対応表。ID はモニターのデバイスパスから作るので、再接続しても同じになる。
    public static List<DisplayInfo> Read()
    {
        var names = ReadNames();
        var monitors = new List<(IntPtr Handle, MonitorInfoEx Info)>();
        NativeMethods.EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero,
            (IntPtr monitor, IntPtr _, ref Rect _, IntPtr _) =>
            {
                var info = new MonitorInfoEx { Size = System.Runtime.InteropServices.Marshal.SizeOf<MonitorInfoEx>() };
                if (NativeMethods.GetMonitorInfo(monitor, ref info))
                {
                    monitors.Add((monitor, info));
                }
                return true;
            }, IntPtr.Zero);

        var displays = new List<DisplayInfo>();
        var seenBounds = new List<Rect>();
        foreach (var (handle, info) in monitors)
        {
            var (friendlyName, devicePath) = names.GetValueOrDefault(info.DeviceName, ("", ""));
            // 同じ範囲の 2 台目はミラーリング (同じ内容) として扱う
            var isMirror = seenBounds.Any(rect =>
                rect.Left == info.Monitor.Left && rect.Top == info.Monitor.Top
                && rect.Width == info.Monitor.Width && rect.Height == info.Monitor.Height);
            seenBounds.Add(info.Monitor);
            displays.Add(new DisplayInfo(
                IdFor(devicePath.Length > 0 ? devicePath : info.DeviceName),
                handle,
                friendlyName,
                info.DeviceName,
                ToRect(info.Monitor),
                ToRect(info.Work),
                (info.Flags & NativeMethods.MonitorInfoPrimary) != 0,
                isMirror,
                ScaleOf(handle)));
        }
        return displays;
    }

    private static DisplayRect ToRect(Rect rect) => new(rect.Left, rect.Top, rect.Width, rect.Height);

    /// 表示の拡大率 (100% なら 1)。ダブルクリックの許容距離を pt 相当にするために使う。
    private static double ScaleOf(IntPtr monitor) =>
        NativeMethods.GetDpiForMonitor(monitor, 0, out var dpiX, out _) == 0 && dpiX > 0
            ? dpiX / 96.0
            : 1;

    /// GDI のデバイス名 (\\.\DISPLAY1) から、表示名とデバイスパスへの対応表。
    private static Dictionary<string, (string FriendlyName, string DevicePath)> ReadNames()
    {
        var result = new Dictionary<string, (string, string)>();
        try
        {
            if (NativeMethods.GetDisplayConfigBufferSizes(NativeMethods.QdcOnlyActivePaths,
                    out var pathCount, out var modeCount) != 0)
            {
                return result;
            }
            var paths = new NativeMethods.DisplayConfigPathInfo[pathCount];
            var modes = new NativeMethods.DisplayConfigModeInfo[modeCount];
            if (NativeMethods.QueryDisplayConfig(NativeMethods.QdcOnlyActivePaths,
                    ref pathCount, paths, ref modeCount, modes, IntPtr.Zero) != 0)
            {
                return result;
            }
            foreach (var path in paths.Take((int)pathCount))
            {
                var source = new NativeMethods.DisplayConfigSourceDeviceName
                {
                    Header = new NativeMethods.DisplayConfigDeviceInfoHeader
                    {
                        Type = NativeMethods.DisplayConfigDeviceInfoGetSourceName,
                        Size = (uint)System.Runtime.InteropServices.Marshal.SizeOf<NativeMethods.DisplayConfigSourceDeviceName>(),
                        AdapterId = path.SourceInfo.AdapterId,
                        Id = path.SourceInfo.Id,
                    },
                };
                var target = new NativeMethods.DisplayConfigTargetDeviceName
                {
                    Header = new NativeMethods.DisplayConfigDeviceInfoHeader
                    {
                        Type = NativeMethods.DisplayConfigDeviceInfoGetTargetName,
                        Size = (uint)System.Runtime.InteropServices.Marshal.SizeOf<NativeMethods.DisplayConfigTargetDeviceName>(),
                        AdapterId = path.TargetInfo.AdapterId,
                        Id = path.TargetInfo.Id,
                    },
                };
                if (NativeMethods.DisplayConfigGetDeviceInfo(ref source) == 0
                    && NativeMethods.DisplayConfigGetDeviceInfo(ref target) == 0)
                {
                    result[source.ViewGdiDeviceName] = (target.MonitorFriendlyDeviceName, target.MonitorDevicePath);
                }
            }
        }
        catch (Exception e)
        {
            Log.Write($"ディスプレイ名を読み取れませんでした: {e.Message}");
        }
        return result;
    }

    // デバイスパスから安定した ID を作る (FNV-1a)
    private static uint IdFor(string key)
    {
        var hash = 2166136261u;
        foreach (var c in key)
        {
            hash = (hash ^ c) * 16777619u;
        }
        return hash == 0 ? 1 : hash;
    }
}

public static class Log
{
    private static readonly object Gate = new();
    private static string? _path;
    private static bool _toConsole = true;
    // サービスとして常駐してもディスクを埋めないよう、大きくなったら 1 世代だけ残して回す
    private const long MaxLogBytes = 5 * 1024 * 1024;

    public static void SetPath(string? path, bool toConsole = true)
    {
        _path = path;
        _toConsole = toConsole;
    }

    // キー入力と文字入力の内容は残さない
    public static void Write(string message)
    {
        var line = $"{DateTime.Now:HH:mm:ss.fff} {message}";
        lock (Gate)
        {
            if (_toConsole)
            {
                Console.WriteLine(line);
            }
            if (_path is { } path)
            {
                try
                {
                    var info = new FileInfo(path);
                    if (info.Exists && info.Length > MaxLogBytes)
                    {
                        File.Move(path, path + ".1", overwrite: true);
                    }
                    File.AppendAllText(path, line + Environment.NewLine);
                }
                catch
                {
                    // ログが書けなくても Host は止めない
                }
            }
        }
    }
}
