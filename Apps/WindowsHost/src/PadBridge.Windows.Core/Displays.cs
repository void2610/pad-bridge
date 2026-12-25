namespace PadBridge.Windows.Core;

/// ディスプレイの範囲。物理ピクセル座標 (メインディスプレイの左上が原点、下が正)。
public readonly record struct DisplayRect(double X, double Y, double Width, double Height)
{
    public double MinX => X;
    public double MinY => Y;
    public double MaxX => X + Width;
    public double MaxY => Y + Height;
    public double MidX => X + Width / 2;
    public double MidY => Y + Height / 2;
    public bool IsEmpty => Width <= 0 || Height <= 0;

    public DisplayRect Intersection(DisplayRect other)
    {
        var x = Math.Max(MinX, other.MinX);
        var y = Math.Max(MinY, other.MinY);
        return new DisplayRect(x, y, Math.Min(MaxX, other.MaxX) - x, Math.Min(MaxY, other.MaxY) - y);
    }
}

/// ディスプレイ一覧の並べ方と配置の判定。PadBridgeKit の RemoteDisplay と同じ。
public static class RemoteDisplays
{
    /// ディスプレイ情報から読み取った値。
    public sealed record Source(uint Id, string Name, DisplayRect Bounds, bool IsMain, bool IsMirror);

    /// 表示できるディスプレイを、配置どおり左から並べる。ミラーリングの 2 台目以降は同じ内容なので除く。
    public static List<RemoteDisplay> List(IReadOnlyList<Source> sources)
    {
        var shown = sources.Where(source => !source.IsMirror).ToList();
        var main = shown.FirstOrDefault(source => source.IsMain) ?? shown.FirstOrDefault();
        if (main is null)
        {
            return [];
        }
        var displays = shown
            .OrderBy(source => source.Bounds.MinX)
            .ThenBy(source => source.Bounds.MinY)
            .Select(source => new RemoteDisplay(
                source.Id,
                string.IsNullOrEmpty(source.Name) ? RemoteDisplay.Unnamed : source.Name,
                source.Id == main.Id ? DisplayPlacement.Main : PlacementOf(source.Bounds, main.Bounds)))
            .ToList();
        // 同じ機種を同じ側に並べると名前も位置も同じになるので、左から番号を付けて見分ける
        var counts = displays.GroupBy(display => display.Label).ToDictionary(group => group.Key, group => group.Count());
        var numbers = new Dictionary<string, int>();
        return displays.Select(display =>
        {
            if (counts[display.Label] <= 1)
            {
                return display;
            }
            var number = numbers.GetValueOrDefault(display.Label) + 1;
            numbers[display.Label] = number;
            return display with { Name = $"{display.Name} {number}" };
        }).ToList();
    }

    /// 表示するディスプレイ。選択されたディスプレイが接続されていればそれを、なければメインディスプレイを表示する。
    public static uint? Shown(uint? preferred, IReadOnlyList<RemoteDisplay> displays)
    {
        if (preferred is { } id && displays.Any(display => display.Id == id))
        {
            return id;
        }
        return (displays.FirstOrDefault(display => display.Placement == DisplayPlacement.Main)
            ?? displays.FirstOrDefault())?.Id;
    }

    /// ウィンドウが載っているディスプレイ。複数にまたがっているときは、重なりが最大のディスプレイにする。
    public static uint? Showing(DisplayRect window, IReadOnlyDictionary<uint, DisplayRect> displays)
    {
        uint? best = null;
        var bestArea = 0.0;
        foreach (var (id, bounds) in displays)
        {
            var shared = window.Intersection(bounds);
            if (shared.Width <= 0 || shared.Height <= 0)
            {
                continue;
            }
            var area = shared.Width * shared.Height;
            if (area > bestArea || (area == bestArea && best is { } current && id < current))
            {
                best = id;
                bestArea = area;
            }
        }
        return best;
    }

    /// ウィンドウを別のディスプレイへ移すときの、新しい位置とサイズ。
    /// source と destination は、それぞれのディスプレイのタスクバーを除いた範囲。
    /// 元のディスプレイ内での相対位置 (左寄り・中央など) を保ち、移動先に収まらなければ縮小する。
    public static DisplayRect Moved(DisplayRect window, DisplayRect source, DisplayRect destination)
    {
        var size = (Width: Math.Min(window.Width, destination.Width), Height: Math.Min(window.Height, destination.Height));
        return new DisplayRect(
            Place(window.MinX, window.Width, source.MinX, source.Width, destination.MinX, destination.Width, size.Width),
            Place(window.MinY, window.Height, source.MinY, source.Height, destination.MinY, destination.Height, size.Height),
            size.Width, size.Height);

        static double Place(double origin, double length, double fromMin, double fromLength,
            double toMin, double toLength, double newLength)
        {
            var room = fromLength - length;
            var ratio = room > 0 ? Math.Clamp((origin - fromMin) / room, 0, 1) : 0.5;
            return toMin + ratio * (toLength - newLength);
        }
    }

    /// 中心どうしのずれが大きい向きで、上下か左右かを決める。
    private static DisplayPlacement PlacementOf(DisplayRect bounds, DisplayRect main)
    {
        var dx = bounds.MidX - main.MidX;
        var dy = bounds.MidY - main.MidY;
        if (Math.Abs(dx) >= Math.Abs(dy))
        {
            return dx < 0 ? DisplayPlacement.Left : DisplayPlacement.Right;
        }
        return dy < 0 ? DisplayPlacement.Above : DisplayPlacement.Below;
    }
}

/// Host が iPad に表示するディスプレイを決める。PadBridgeKit の DisplaySelection と同じ。
public sealed class DisplaySelection
{
    public IReadOnlyList<RemoteDisplay> Displays { get; private set; } = [];
    public uint? ShownId { get; private set; }

    public readonly record struct Update(bool IsShownChanged, bool NeedsAnnouncement);

    public enum Switch
    {
        Switched,
        AlreadyShown,
        /// 一覧にない (メニューを開いている間に外れた) ディスプレイ。現在の一覧を再通知する。
        Missing,
    }

    public bool HasMultipleDisplays => Displays.Count > 1;

    public bool Contains(uint id) => Displays.Any(display => display.Id == id);

    /// iPad に送る通知。表示するディスプレイが決まっていなければ null。
    public ControlMessage.Displays? Announcement =>
        ShownId is { } shownId ? new ControlMessage.Displays(Displays, shownId) : null;

    /// ディスプレイの一覧を再取得した。preferred は記憶しているディスプレイで、外れていてもよい。
    /// 外れている間はメインディスプレイを表示し、戻ればそのディスプレイに戻す。
    public Update UpdateList(IReadOnlyList<RemoteDisplay> newDisplays, uint? preferred)
    {
        var previousShown = ShownId;
        var previousDisplays = Displays;
        Displays = newDisplays;
        ShownId = RemoteDisplays.Shown(preferred, newDisplays);
        var needsAnnouncement = ShownId != previousShown || !newDisplays.SequenceEqual(previousDisplays);
        return new Update(ShownId != previousShown, needsAnnouncement);
    }

    public Switch SwitchTo(uint id)
    {
        if (!Contains(id))
        {
            return Switch.Missing;
        }
        if (id == ShownId)
        {
            return Switch.AlreadyShown;
        }
        ShownId = id;
        return Switch.Switched;
    }

    /// 表示中のディスプレイをキャプチャできないときに、メインディスプレイへ切り替える。変わったら true。
    public bool FallBackToMain()
    {
        var main = Displays.FirstOrDefault(display => display.Placement == DisplayPlacement.Main)?.Id;
        if (main is not { } id || id == ShownId)
        {
            return false;
        }
        ShownId = id;
        return true;
    }
}
