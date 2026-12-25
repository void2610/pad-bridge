using System.Text.Json;

namespace PadBridge.WindowsHost;

/// Host の設定。レジストリは使わず、ユーザープロファイル配下の JSON に置く。
public sealed class Settings
{
    public uint? PreferredDisplayId { get; set; }

    private readonly string _path;

    private Settings(string path) => _path = path;

    public static Settings Load(string? path)
    {
        var settingsPath = path ?? Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "PadBridge", "windows-host.json");
        try
        {
            if (File.Exists(settingsPath))
            {
                var loaded = JsonSerializer.Deserialize<Settings>(File.ReadAllText(settingsPath));
                if (loaded is not null)
                {
                    return new Settings(settingsPath) { PreferredDisplayId = loaded.PreferredDisplayId };
                }
            }
        }
        catch (Exception e)
        {
            Log.Write($"設定を読み取れませんでした: {e.Message}");
        }
        return new Settings(settingsPath);
    }

    public void Save()
    {
        try
        {
            Directory.CreateDirectory(Path.GetDirectoryName(_path)!);
            File.WriteAllText(_path, JsonSerializer.Serialize(this));
        }
        catch (Exception e)
        {
            Log.Write($"設定を保存できませんでした: {e.Message}");
        }
    }
}
