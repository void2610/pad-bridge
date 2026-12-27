using System.Security.AccessControl;
using System.Security.Principal;

namespace PadBridge.WindowsHost;

/// SYSTEM で動くときの置き場所の確認。普通の利用者が差し替えたり、
/// リンクで誘導したりできる場所にある exe・設定・展開先・一時フォルダは使わない。
public static class ServiceSecurity
{
    // 書き換えてよい相手: SYSTEM、Administrators、TrustedInstaller
    private static readonly HashSet<string> TrustedWriterSids =
    [
        "S-1-5-18",
        "S-1-5-32-544",
        "S-1-5-80-956008885-3418522649-1831038044-1853292631-2271478464",
    ];

    private const FileSystemRights WriteRights =
        FileSystemRights.WriteData | FileSystemRights.AppendData
        | FileSystemRights.WriteExtendedAttributes | FileSystemRights.WriteAttributes
        | FileSystemRights.Delete | FileSystemRights.DeleteSubdirectoriesAndFiles
        | FileSystemRights.ChangePermissions | FileSystemRights.TakeOwnership
        | FileSystemRights.Modify | FileSystemRights.FullControl;

    public static bool IsSystem =>
        WindowsIdentity.GetCurrent().User?.Value == "S-1-5-18";

    public static string ExePath =>
        Environment.ProcessPath ?? throw new InvalidOperationException("exe の場所が分かりません");

    public static string InstallDirectory => Path.GetDirectoryName(ExePath)!;

    /// exe が Program Files の下にあり、exe と置き場所と設定が管理者だけ書けることを確かめる。
    /// 問題があれば理由を返し、呼び出し側は起動しない。
    public static string? VerifyInstall(string configPath)
    {
        var programFiles = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
        if (!IsUnderDirectory(ExePath, programFiles))
        {
            return $"exe が Program Files の下にありません: {ExePath}";
        }
        foreach (var path in new[] { InstallDirectory, ExePath, configPath })
        {
            if (VerifyAdminOnlyWritable(path) is { } problem)
            {
                return problem;
            }
        }
        foreach (var name in new[] { "extract", "temp", "logs" })
        {
            var directory = Path.Combine(InstallDirectory, name);
            if (!Directory.Exists(directory))
            {
                return $"必要なフォルダがありません: {directory} (install スクリプトで作ります)";
            }
            if (VerifyAdminOnlyWritable(directory) is { } problem)
            {
                return problem;
            }
        }
        return null;
    }

    /// そのパスが、信頼できる相手以外には書けないか。リンク (reparse point) は誘導の元なので断る。
    public static string? VerifyAdminOnlyWritable(string path)
    {
        try
        {
            var info = new FileInfo(path);
            var directory = new DirectoryInfo(path);
            var exists = info.Exists || directory.Exists;
            if (!exists)
            {
                return $"見つかりません: {path}";
            }
            var attributes = File.GetAttributes(path);
            if ((attributes & FileAttributes.ReparsePoint) != 0)
            {
                return $"リンクになっている場所は使いません: {path}";
            }
            FileSystemSecurity security = directory.Exists
                ? directory.GetAccessControl()
                : info.GetAccessControl();
            var owner = security.GetOwner(typeof(SecurityIdentifier))?.Value;
            if (owner is null || !TrustedWriterSids.Contains(owner))
            {
                // 所有者は権限を変えられるので、所有者が普通の利用者なら書けるのと同じ
                return $"所有者が管理者側ではありません: {path}";
            }
            foreach (FileSystemAccessRule rule in security.GetAccessRules(
                         includeExplicit: true, includeInherited: true, typeof(SecurityIdentifier)))
            {
                if (rule.AccessControlType != AccessControlType.Allow
                    || (rule.FileSystemRights & WriteRights) == 0)
                {
                    continue;
                }
                if (rule.IdentityReference.Value is { } sid && !TrustedWriterSids.Contains(sid))
                {
                    return $"管理者以外が書ける場所は使いません: {path}";
                }
            }
            return null;
        }
        catch (Exception e)
        {
            return $"権限を確かめられませんでした: {path}: {e.Message}";
        }
    }

    public static bool IsUnderDirectory(string path, string directory)
    {
        var fullPath = Path.GetFullPath(path);
        var fullDirectory = Path.GetFullPath(directory).TrimEnd(Path.DirectorySeparatorChar)
            + Path.DirectorySeparatorChar;
        return fullPath.StartsWith(fullDirectory, StringComparison.OrdinalIgnoreCase);
    }

    /// DLL の検索先を絞り、一時フォルダと単一ファイルの展開先を管理者だけ書ける場所へ向ける。
    /// 展開はプロセス開始時に済んでいるので、展開先は install 側 (サービスの環境変数) でも指定する。
    public static void HardenProcess()
    {
        NativeMethods.SetDefaultDllDirectories(
            NativeMethods.LoadLibrarySearchSystem32 | NativeMethods.LoadLibrarySearchApplicationDir);
        var temp = Path.Combine(InstallDirectory, "temp");
        Environment.SetEnvironmentVariable("TEMP", temp);
        Environment.SetEnvironmentVariable("TMP", temp);
        Environment.SetEnvironmentVariable("DOTNET_BUNDLE_EXTRACT_BASE_DIR",
            Path.Combine(InstallDirectory, "extract"));
    }
}
