using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using PadBridge.Windows.Core;

namespace PadBridge.WindowsHost;

/// _padbridge._tcp を Bonjour (mDNS) に登録し、iPad がこの PC を見つけられるようにする。
/// Windows 標準の DnsServiceRegister を使うので、Bonjour のインストールは要らない。
public sealed class BonjourRegistration : IDisposable
{
    private IntPtr _instance;
    private readonly DnsServiceRegisterComplete _callback;
    private GCHandle _self;
    private bool _isRegistered;

    // port は実際に待ち受けているポート。待ち受けに成功してから登録する
    public BonjourRegistration(string hostName, int port)
    {
        _callback = OnRegistered;
        var serviceName = $"{hostName}.{Wire.ServiceType}.local";
        var targetHost = $"{Dns.GetHostName()}.local";
        _instance = DnsServiceConstructInstance(serviceName, targetHost, IntPtr.Zero, IntPtr.Zero,
            (ushort)port, 0, 0, 0, IntPtr.Zero, IntPtr.Zero);
        if (_instance == IntPtr.Zero)
        {
            Log.Write("Bonjour の登録情報を作れませんでした");
            return;
        }
        _self = GCHandle.Alloc(this);
        var request = new DnsServiceRegisterRequest
        {
            Version = 1,
            InterfaceIndex = 0,
            ServiceInstance = _instance,
            RegisterCompleteCallback = Marshal.GetFunctionPointerForDelegate(_callback),
            QueryContext = GCHandle.ToIntPtr(_self),
            HCredentials = IntPtr.Zero,
            UnicastEnabled = false,
        };
        var cancel = IntPtr.Zero;
        var result = DnsServiceRegister(ref request, ref cancel);
        if (result != 0 && result != 9506) // DNS_REQUEST_PENDING
        {
            Log.Write($"Bonjour に登録できませんでした ({result})。アドレスを直接指定すれば接続できます");
        }
    }

    private void OnRegistered(uint status, IntPtr queryContext, IntPtr instance)
    {
        if (status == 0)
        {
            _isRegistered = true;
            Log.Write("Bonjour に登録しました");
        }
        else
        {
            Log.Write($"Bonjour の登録に失敗しました ({status})。アドレスを直接指定すれば接続できます");
        }
    }

    public void Dispose()
    {
        if (_instance != IntPtr.Zero)
        {
            if (_isRegistered)
            {
                var request = new DnsServiceRegisterRequest
                {
                    Version = 1,
                    InterfaceIndex = 0,
                    ServiceInstance = _instance,
                    RegisterCompleteCallback = Marshal.GetFunctionPointerForDelegate(_callback),
                    QueryContext = _self.IsAllocated ? GCHandle.ToIntPtr(_self) : IntPtr.Zero,
                };
                DnsServiceDeRegister(ref request, IntPtr.Zero);
            }
            DnsServiceFreeInstance(_instance);
            _instance = IntPtr.Zero;
        }
        if (_self.IsAllocated)
        {
            _self.Free();
        }
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DnsServiceRegisterRequest
    {
        public uint Version;
        public uint InterfaceIndex;
        public IntPtr ServiceInstance;
        public IntPtr RegisterCompleteCallback;
        public IntPtr QueryContext;
        public IntPtr HCredentials;
        [MarshalAs(UnmanagedType.Bool)]
        public bool UnicastEnabled;
    }

    private delegate void DnsServiceRegisterComplete(uint status, IntPtr queryContext, IntPtr instance);

    [DllImport("dnsapi.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr DnsServiceConstructInstance(string serviceName, string hostName,
        IntPtr ip4, IntPtr ip6, ushort port, ushort priority, ushort weight,
        uint propertiesCount, IntPtr keys, IntPtr values);

    [DllImport("dnsapi.dll")]
    private static extern int DnsServiceRegister(ref DnsServiceRegisterRequest request, ref IntPtr cancel);

    [DllImport("dnsapi.dll")]
    private static extern int DnsServiceDeRegister(ref DnsServiceRegisterRequest request, IntPtr cancel);

    [DllImport("dnsapi.dll")]
    private static extern void DnsServiceFreeInstance(IntPtr instance);
}

/// この PC のインターフェースアドレス。接続元の判定 (PeerAddressPolicy) に使う。
public static class LocalAddresses
{
    public static List<PeerAddressPolicy.LocalAddress> Read()
    {
        var result = new List<PeerAddressPolicy.LocalAddress>();
        foreach (var adapter in NetworkInterface.GetAllNetworkInterfaces())
        {
            if (adapter.OperationalStatus != OperationalStatus.Up)
            {
                continue;
            }
            // PPP・トンネル・仮想インターフェース (Wintun など) は 1 対 1 の接続なので、LAN として扱わない
            var isPointToPoint = PeerAddressPolicy.IsPointToPointInterface(
                (int)adapter.NetworkInterfaceType);
            foreach (var unicast in adapter.GetIPProperties().UnicastAddresses)
            {
                if (unicast.Address.AddressFamily is not (AddressFamily.InterNetwork or AddressFamily.InterNetworkV6))
                {
                    continue;
                }
                result.Add(new PeerAddressPolicy.LocalAddress(
                    unicast.Address.GetAddressBytes(), unicast.PrefixLength, isPointToPoint));
            }
        }
        return result;
    }

    /// iPad に入力してもらう LAN と Tailscale の IPv4 アドレス。トレイに全部出す。
    public static IReadOnlyList<string> ReadReachable()
    {
        var candidates = new List<ReachableAddresses.Candidate>();
        foreach (var adapter in NetworkInterface.GetAllNetworkInterfaces())
        {
            if (adapter.OperationalStatus != OperationalStatus.Up)
            {
                continue;
            }
            var isPointToPoint = PeerAddressPolicy.IsPointToPointInterface(
                (int)adapter.NetworkInterfaceType);
            foreach (var unicast in adapter.GetIPProperties().UnicastAddresses)
            {
                var address = unicast.Address;
                var bytes = address.GetAddressBytes();
                candidates.Add(new ReachableAddresses.Candidate(
                    address.ToString(),
                    bytes,
                    address.AddressFamily == AddressFamily.InterNetwork,
                    isPointToPoint,
                    IPAddress.IsLoopback(address),
                    bytes.Length == 4 && bytes[0] == 169 && bytes[1] == 254));
            }
        }
        return ReachableAddresses.Select(candidates);
    }
    /// この PC の全インターフェースのアドレス。自分のアドレスからの接続を断るために使う。
    public static List<IPAddress> ReadAll()
    {
        var result = new List<IPAddress>();
        foreach (var adapter in NetworkInterface.GetAllNetworkInterfaces())
        {
            if (adapter.OperationalStatus != OperationalStatus.Up)
            {
                continue;
            }
            foreach (var unicast in adapter.GetIPProperties().UnicastAddresses)
            {
                if (unicast.Address.AddressFamily is AddressFamily.InterNetwork
                    or AddressFamily.InterNetworkV6)
                {
                    result.Add(unicast.Address);
                }
            }
        }
        return result;
    }

    /// Tailscale のアドレスだけ。サービスとして動くときはここだけで待ち受ける。
    public static List<IPAddress> ReadTailscale() =>
        ReadAll().Where(address => PeerAddressPolicy.IsTailscaleAddress(
            ServicePeerPolicy.Unmapped(address).GetAddressBytes())).ToList();

}
