using System.Text.Json;

namespace PadBridge.Windows.Core;

/// Host の設定。レジストリは使わず、ユーザープロファイル配下の JSON に置く。
public sealed class HostSettings
{
    /// 前回選んだディスプレイ。次に起動したときも同じディスプレイを表示する。
    public uint? PreferredDisplayId { get; set; }

    private readonly string _path;
    private readonly Action<string>? _onError;

    private HostSettings(string path, Action<string>? onError)
    {
        _path = path;
        _onError = onError;
    }

    // 読み書きする形。HostSettings 自体は引数付きのコンストラクタしかないので、
    // そのままでは JSON から作れない。項目だけを持つ型を介して読み書きする。
    private sealed class Data
    {
        public uint? PreferredDisplayId { get; set; }
    }

    public static HostSettings Load(string? path, Action<string>? onError = null)
    {
        var settingsPath = path ?? Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "PadBridge", "windows-host.json");
        var settings = new HostSettings(settingsPath, onError);
        try
        {
            if (File.Exists(settingsPath))
            {
                var data = JsonSerializer.Deserialize<Data>(File.ReadAllText(settingsPath));
                settings.PreferredDisplayId = data?.PreferredDisplayId;
            }
        }
        catch (Exception e)
        {
            onError?.Invoke($"設定を読み取れませんでした: {e.Message}");
        }
        return settings;
    }

    public void Save()
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(_path)!);
            File.WriteAllText(_path,
                JsonSerializer.Serialize(new Data { PreferredDisplayId = PreferredDisplayId }));
        }
        catch (Exception e)
        {
            _onError?.Invoke($"設定を保存できませんでした: {e.Message}");
        }
    }
}
