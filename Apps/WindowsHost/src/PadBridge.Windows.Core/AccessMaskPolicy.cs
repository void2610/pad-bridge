namespace PadBridge.Windows.Core;

/// ACE のアクセス マスクが「書ける」ものかどうかの判定。
/// FileSystemRights の Modify / FullControl は読み取りのビットも含むので、
/// それらと重なるかで見ると、読み取りと実行だけの許可まで書ける扱いになる。
/// ここでは書き込みに当たるビットだけを見る。
public static class AccessMaskPolicy
{
    // ファイル・フォルダの書き込みに当たるビット (winnt.h の FILE_* と標準の権利)
    public const uint WriteData = 0x00000002; // FILE_WRITE_DATA / FILE_ADD_FILE
    public const uint AppendData = 0x00000004; // FILE_APPEND_DATA / FILE_ADD_SUBDIRECTORY
    public const uint WriteExtendedAttributes = 0x00000010; // FILE_WRITE_EA
    public const uint DeleteSubdirectoriesAndFiles = 0x00000040; // FILE_DELETE_CHILD
    public const uint WriteAttributes = 0x00000100; // FILE_WRITE_ATTRIBUTES
    public const uint Delete = 0x00010000; // DELETE
    public const uint ChangePermissions = 0x00040000; // WRITE_DAC (自分に許可を足せる)
    public const uint TakeOwnership = 0x00080000; // WRITE_OWNER (所有者になれば許可を変えられる)
    public const uint GenericWrite = 0x40000000; // GENERIC_WRITE
    public const uint GenericAll = 0x10000000; // GENERIC_ALL

    public const uint WriteMask = WriteData | AppendData | WriteExtendedAttributes
        | DeleteSubdirectoriesAndFiles | WriteAttributes | Delete
        | ChangePermissions | TakeOwnership | GenericWrite | GenericAll;

    /// accessMask は ACE のマスクそのまま、isDirectory は対象がフォルダかどうか、
    /// inheritOnly は ACE が継承専用 (INHERIT_ONLY_ACE、その物自体には効かない) かどうか。
    /// 継承専用の許可は、ファイルでは効かないので書ける扱いにしない。
    /// フォルダでは、中に作られる物がその許可を引き継ぐので書ける扱いにする。
    public static bool HasWriteAccess(uint accessMask, bool isDirectory, bool inheritOnly)
    {
        if (inheritOnly && !isDirectory)
        {
            return false;
        }
        return (accessMask & WriteMask) != 0;
    }
}
