using System.Buffers.Binary;
using System.Net;
using System.Net.Sockets;
using System.Threading.Channels;
using PadBridge.Windows.Core;

namespace PadBridge.WindowsHost;

/// 1 本の TCP 接続。8 バイトのヘッダで区切られたメッセージをやり取りする。
/// 送信はキューに積んで順に書き、送信待ちの数を映像の破棄の判断に使う。
public sealed class MessageChannel : IDisposable
{
    private readonly TcpClient _client;
    private readonly NetworkStream _stream;
    private readonly Channel<byte[]> _outgoing = Channel.CreateUnbounded<byte[]>();
    private readonly CancellationTokenSource _cancellation = new();
    private int _pendingSendCount;
    private int _closed;

    public MessageChannel(TcpClient client)
    {
        _client = client;
        _client.NoDelay = true;
        // 応答がなくなった接続を早く知るため
        _client.Client.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.KeepAlive, true);
        try
        {
            _client.Client.SetSocketOption(SocketOptionLevel.Tcp, SocketOptionName.TcpKeepAliveTime, 2);
            _client.Client.SetSocketOption(SocketOptionLevel.Tcp, SocketOptionName.TcpKeepAliveInterval, 2);
            _client.Client.SetSocketOption(SocketOptionLevel.Tcp, SocketOptionName.TcpKeepAliveRetryCount, 4);
        }
        catch (SocketException)
        {
            // 設定できない環境では既定のままにする
        }
        _stream = client.GetStream();
        RemoteAddress = (client.Client.RemoteEndPoint as IPEndPoint)?.Address ?? IPAddress.None;
        _ = WriteLoop();
    }

    public IPAddress RemoteAddress { get; }
    public int PendingSendCount => Volatile.Read(ref _pendingSendCount);
    public bool IsClosed => Volatile.Read(ref _closed) != 0;

    /// メッセージが届いたら呼ばれる。解釈できないものは読み飛ばす。
    public event Action<MessageChannel, WireMessage>? Received;
    /// 接続が閉じたら 1 回だけ呼ばれる。
    public event Action<MessageChannel>? Closed;

    public void StartReading() => _ = ReadLoop();

    public void Send(WireMessage message)
    {
        if (IsClosed)
        {
            return;
        }
        if (Interlocked.Increment(ref _pendingSendCount) > 64)
        {
            // 送れないまま溜まり続ける接続は閉じる (メモリを際限なく使わないため)
            Interlocked.Decrement(ref _pendingSendCount);
            Close();
            return;
        }
        if (!_outgoing.Writer.TryWrite(Wire.EncodeFramed(message)))
        {
            Interlocked.Decrement(ref _pendingSendCount);
        }
    }

    public void Send(ControlMessage message) => Send(new WireMessage.Control(message));

    private async Task WriteLoop()
    {
        try
        {
            await foreach (var data in _outgoing.Reader.ReadAllAsync(_cancellation.Token))
            {
                try
                {
                    await _stream.WriteAsync(data, _cancellation.Token);
                }
                finally
                {
                    Interlocked.Decrement(ref _pendingSendCount);
                }
            }
        }
        catch (Exception e) when (e is IOException or SocketException or OperationCanceledException or ObjectDisposedException)
        {
            Close();
        }
    }

    private async Task ReadLoop()
    {
        var header = new byte[Wire.HeaderSize];
        try
        {
            while (true)
            {
                await ReadExactly(header);
                var kind = BinaryPrimitives.ReadUInt32BigEndian(header);
                var length = BinaryPrimitives.ReadUInt32BigEndian(header.AsSpan(4));
                // 種類ごとに必要な分だけ受ける。SYSTEM で動くときも際限なく確保しない
                if (length > Wire.MaxInboundPayloadLength(kind))
                {
                    Log.Write($"大きすぎるメッセージを受けたので接続を閉じます (種類 {kind}、{length} バイト)");
                    break;
                }
                var payload = new byte[length];
                await ReadExactly(payload);
                if (Wire.Decode(kind, payload) is { } message)
                {
                    Received?.Invoke(this, message);
                }
            }
        }
        catch (Exception e) when (e is IOException or SocketException or OperationCanceledException or ObjectDisposedException)
        {
            // 相手が切断した
        }
        Close();
    }

    private async Task ReadExactly(byte[] buffer)
    {
        var offset = 0;
        while (offset < buffer.Length)
        {
            var read = await _stream.ReadAsync(buffer.AsMemory(offset), _cancellation.Token);
            if (read == 0)
            {
                throw new IOException("接続が閉じられました");
            }
            offset += read;
        }
    }

    /// OS の送信バッファに残った古いデータを即座に捨てて接続をリセットする (RST)。
    /// 映像チャネルの途絶回復時だけ使う。
    public void Abort()
    {
        try
        {
            _client.Client.LingerState = new LingerOption(true, 0);
        }
        catch
        {
            // すでに閉じている
        }
        Close();
    }

    public void Close()
    {
        if (Interlocked.Exchange(ref _closed, 1) != 0)
        {
            return;
        }
        _outgoing.Writer.TryComplete();
        _cancellation.Cancel();
        try
        {
            _client.Close();
        }
        catch
        {
            // すでに閉じている
        }
        Closed?.Invoke(this);
    }

    public void Dispose() => Close();
}
