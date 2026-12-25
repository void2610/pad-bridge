using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text.Json;

// 動作確認用の全画面ウィンドウ。利用者のデスクトップが写らないよう画面いっぱいに表示し、
// 届いたクリック・キー・文字を記録する。映像が正しく見えるか分かるよう、色と格子と文字を描く。

var logPath = Option("--log") ?? "test-window.log";
var windowed = args.Contains("--windowed");
Application.SetHighDpiMode(HighDpiMode.PerMonitorV2);
Application.EnableVisualStyles();
Application.Run(new TestForm(logPath, windowed));

string? Option(string name)
{
    var index = Array.IndexOf(args, name);
    return index >= 0 && index + 1 < args.Length ? args[index + 1] : null;
}

sealed class TestForm : Form
{
    private readonly string _logPath;
    private readonly Stopwatch _stopwatch = Stopwatch.StartNew();
    // 画面の更新が映像の上限にならないよう、描き直しは短い間隔で帯だけにする
    private readonly System.Windows.Forms.Timer _timer = new() { Interval = 8 };
    private readonly TextBox _textBox = new()
    {
        Dock = DockStyle.Bottom,
        Height = 160,
        Multiline = true,
        Font = new Font("Segoe UI", 32),
        ImeMode = ImeMode.NoControl,
    };
    private string _typed = "";
    private string _lastEvent = "";
    private Point _lastMouse;
    private DateTime _lastMoveLogged = DateTime.MinValue;
    private bool _lastImeOpen;

    public TestForm(string logPath, bool windowed)
    {
        _logPath = logPath;
        Text = "PadBridge Test Window";
        KeyPreview = true;
        ImeMode = ImeMode.NoControl;
        DoubleBuffered = true;
        if (windowed)
        {
            Size = new Size(1280, 720);
        }
        else
        {
            FormBorderStyle = FormBorderStyle.None;
            WindowState = FormWindowState.Maximized;
            TopMost = true;
        }
        Controls.Add(_textBox);
        _textBox.TextChanged += (_, _) => Record(new { type = "textChanged", text = _textBox.Text });
        _timer.Tick += (_, _) =>
        {
            Invalidate(new Rectangle(0, 0, ClientSize.Width, ClientSize.Height / 10));
            var imeOpen = ImeOpen();
            if (imeOpen != _lastImeOpen)
            {
                _lastImeOpen = imeOpen;
                Record(new { type = "imeState", imeOpen });
            }
        };
        _timer.Start();
        Record(new { type = "started", width = Screen.PrimaryScreen?.Bounds.Width, height = Screen.PrimaryScreen?.Bounds.Height });
    }

    protected override void OnLoad(EventArgs e)
    {
        base.OnLoad(e);
        Activate();
        BringToFront();
        _textBox.Focus();
    }

    private void Record(object entry)
    {
        var json = JsonSerializer.Serialize(new { elapsedMs = _stopwatch.ElapsedMilliseconds, entry });
        File.AppendAllText(_logPath, json + Environment.NewLine);
        _lastEvent = json;
        Invalidate();
    }

    private object MouseEntry(string type, MouseEventArgs e) => new
    {
        type,
        x = e.X,
        y = e.Y,
        normalizedX = Math.Round((double)e.X / ClientSize.Width, 4),
        normalizedY = Math.Round((double)e.Y / ClientSize.Height, 4),
        button = e.Button.ToString(),
        clicks = e.Clicks,
        delta = e.Delta,
    };

    protected override void OnMouseDown(MouseEventArgs e)
    {
        Record(MouseEntry("mouseDown", e));
        base.OnMouseDown(e);
    }

    protected override void OnMouseUp(MouseEventArgs e)
    {
        Record(MouseEntry("mouseUp", e));
        _textBox.Focus();
        base.OnMouseUp(e);
    }

    protected override void OnMouseMove(MouseEventArgs e)
    {
        _lastMouse = e.Location;
        // ドラッグ中だけ記録する (移動だけで記録が埋まらないように)
        if (e.Button != MouseButtons.None && DateTime.UtcNow - _lastMoveLogged > TimeSpan.FromMilliseconds(50))
        {
            _lastMoveLogged = DateTime.UtcNow;
            Record(MouseEntry("mouseMove", e));
        }
        Invalidate();
        base.OnMouseMove(e);
    }

    protected override void OnMouseWheel(MouseEventArgs e)
    {
        Record(MouseEntry("mouseWheel", e));
        base.OnMouseWheel(e);
    }

    protected override void WndProc(ref Message message)
    {
        // 横ホイールは WinForms の MouseWheel にならないので直接記録する
        if (message.Msg == 0x020E)
        {
            var delta = (short)((message.WParam.ToInt64() >> 16) & 0xFFFF);
            Record(new { type = "mouseHorizontalWheel", delta });
        }
        base.WndProc(ref message);
    }

    protected override void OnKeyDown(KeyEventArgs e)
    {
        Record(new
        {
            type = "keyDown",
            key = e.KeyCode.ToString(),
            keyValue = e.KeyValue,
            shift = e.Shift,
            control = e.Control,
            alt = e.Alt,
            imeOpen = ImeOpen(),
            textBox = _textBox.Text,
        });
        base.OnKeyDown(e);
    }

    protected override void OnKeyUp(KeyEventArgs e)
    {
        Record(new { type = "keyUp", key = e.KeyCode.ToString(), keyValue = e.KeyValue, imeOpen = ImeOpen() });
        base.OnKeyUp(e);
    }

    protected override void OnKeyPress(KeyPressEventArgs e)
    {
        if (e.KeyChar == '\b')
        {
            _typed = _typed.Length > 0 ? _typed[..^1] : _typed;
        }
        else if (!char.IsControl(e.KeyChar))
        {
            _typed += e.KeyChar;
        }
        Record(new { type = "keyPress", character = e.KeyChar.ToString(), code = (int)e.KeyChar, text = _typed });
        base.OnKeyPress(e);
    }

    private bool ImeOpen()
    {
        var context = ImmGetContext(_textBox.Handle);
        if (context == IntPtr.Zero)
        {
            return false;
        }
        try
        {
            return ImmGetOpenStatus(context);
        }
        finally
        {
            ImmReleaseContext(_textBox.Handle, context);
        }
    }

    private Bitmap? _background;

    protected override void OnPaint(PaintEventArgs e)
    {
        var width = ClientSize.Width;
        var height = ClientSize.Height;
        if (_background is null || _background.Width != width || _background.Height != height)
        {
            _background?.Dispose();
            _background = new Bitmap(width, height);
            using var backgroundGraphics = Graphics.FromImage(_background);
            PaintBackground(backgroundGraphics, width, height);
        }
        var graphics = e.Graphics;
        // 描き直す範囲だけ背景を写す (全画面を毎回描くと描画が映像の上限になる)
        var clip = e.ClipRectangle;
        graphics.DrawImage(_background, clip, clip, GraphicsUnit.Pixel);
        // 動く棒。映像が止まっていないか分かる
        var barX = (int)(width * ((_stopwatch.ElapsedMilliseconds % 4000) / 4000.0));
        graphics.FillRectangle(Brushes.White, barX, 0, 8, height / 10);
        using var font = new Font("Segoe UI", 28);
        graphics.DrawString($"{width}x{height} mouse={_lastMouse.X},{_lastMouse.Y}", font, Brushes.White, 40, 160);
        graphics.DrawString($"typed: {_typed}", font, Brushes.Yellow, 40, height - 220);
        using var smallFont = new Font("Segoe UI", 16);
        graphics.DrawString(_lastEvent, smallFont, Brushes.White, 40, height - 140);
    }

    private void PaintBackground(Graphics graphics, int width, int height)
    {
        // 4 色の面。色が入れ替わっていないか、上下左右が合っているか分かる
        graphics.FillRectangle(Brushes.DarkRed, 0, 0, width / 2, height / 2);
        graphics.FillRectangle(Brushes.DarkGreen, width / 2, 0, width - width / 2, height / 2);
        graphics.FillRectangle(Brushes.DarkBlue, 0, height / 2, width / 2, height - height / 2);
        graphics.FillRectangle(Brushes.DarkGoldenrod, width / 2, height / 2, width - width / 2, height - height / 2);
        using var gridPen = new Pen(Color.White, 1);
        for (var i = 1; i < 10; i++)
        {
            graphics.DrawLine(gridPen, width * i / 10, 0, width * i / 10, height);
            graphics.DrawLine(gridPen, 0, height * i / 10, width, height * i / 10);
        }
        // クリックの目標 (0.25, 0.25) と (0.75, 0.75)
        foreach (var (x, y) in new[] { (0.25, 0.25), (0.75, 0.75), (0.5, 0.5) })
        {
            var cx = (int)(width * x);
            var cy = (int)(height * y);
            graphics.DrawEllipse(new Pen(Color.Yellow, 4), cx - 40, cy - 40, 80, 80);
            graphics.DrawLine(new Pen(Color.Yellow, 2), cx - 50, cy, cx + 50, cy);
            graphics.DrawLine(new Pen(Color.Yellow, 2), cx, cy - 50, cx, cy + 50);
        }
        using var titleFont = new Font("Segoe UI", 64, FontStyle.Bold);
        graphics.DrawString("PadBridge Test", titleFont, Brushes.White, 40, 40);
    }

    [DllImport("imm32.dll")]
    private static extern IntPtr ImmGetContext(IntPtr window);

    [DllImport("imm32.dll")]
    private static extern bool ImmReleaseContext(IntPtr window, IntPtr context);

    [DllImport("imm32.dll")]
    private static extern bool ImmGetOpenStatus(IntPtr context);
}
