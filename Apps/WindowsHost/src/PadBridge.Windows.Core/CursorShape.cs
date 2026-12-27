namespace PadBridge.Windows.Core;

/// DXGI Desktop Duplication が返すカーソルの形の種類 (DXGI_OUTDUPL_POINTER_SHAPE_TYPE)。
public enum CursorShapeKind
{
    Monochrome = 1,
    Color = 2,
    MaskedColor = 4,
}

/// カーソルの形を、アルファ付き BGRA の画素へ直す。
/// 色の反転 (XOR) の画素はアルファでは表せないので、あるかどうかを一緒に返す。
/// 反転がある形は、画面の画素と合わせて CPU で合成する側で扱う。
public static class CursorShapeConverter
{
    public sealed record Result(byte[] Bgra, int Width, int Height, bool HasInvert);

    /// 壊れた入力や大きすぎる形では null を返す (カーソルなしとして続ける)。
    public static Result? ToBgra(CursorShapeKind kind, int width, int height, int pitch, byte[] shape)
    {
        if (width <= 0 || height <= 0 || width > 512 || height > 1024 || pitch <= 0)
        {
            return null;
        }
        return kind switch
        {
            CursorShapeKind.Color or CursorShapeKind.MaskedColor =>
                FromColor(kind, width, height, pitch, shape),
            CursorShapeKind.Monochrome => FromMonochrome(width, height, pitch, shape),
            _ => null,
        };
    }

    private static Result? FromColor(
        CursorShapeKind kind, int width, int height, int pitch, byte[] shape)
    {
        if (pitch < width * 4 || shape.Length < pitch * (height - 1) + width * 4)
        {
            return null;
        }
        var bgra = new byte[width * height * 4];
        var hasInvert = false;
        for (var y = 0; y < height; y++)
        {
            for (var x = 0; x < width; x++)
            {
                var source = y * pitch + x * 4;
                var dest = (y * width + x) * 4;
                bgra[dest] = shape[source];
                bgra[dest + 1] = shape[source + 1];
                bgra[dest + 2] = shape[source + 2];
                if (kind == CursorShapeKind.MaskedColor)
                {
                    // アルファ 0x00 は不透明、0xFF は画面の色の反転
                    if (shape[source + 3] == 0xFF)
                    {
                        hasInvert = true;
                        bgra[dest + 3] = 0;
                    }
                    else
                    {
                        bgra[dest + 3] = 0xFF;
                    }
                }
                else
                {
                    bgra[dest + 3] = shape[source + 3];
                }
            }
        }
        return new Result(bgra, width, height, hasInvert);
    }

    private static Result? FromMonochrome(int width, int height, int pitch, byte[] shape)
    {
        // 高さの半分が AND マスク、残りが XOR マスク (どちらも 1 ビット 1 画素)
        var rows = height / 2;
        if (rows <= 0 || pitch < (width + 7) / 8 || shape.Length < pitch * height)
        {
            return null;
        }
        var bgra = new byte[width * rows * 4];
        var hasInvert = false;
        for (var y = 0; y < rows; y++)
        {
            for (var x = 0; x < width; x++)
            {
                var mask = 0x80 >> (x % 8);
                var and = (shape[y * pitch + x / 8] & mask) != 0;
                var xor = (shape[(y + rows) * pitch + x / 8] & mask) != 0;
                var dest = (y * width + x) * 4;
                if (and && xor)
                {
                    hasInvert = true;
                }
                else if (!and)
                {
                    var value = xor ? (byte)0xFF : (byte)0x00;
                    bgra[dest] = value;
                    bgra[dest + 1] = value;
                    bgra[dest + 2] = value;
                    bgra[dest + 3] = 0xFF;
                }
            }
        }
        return new Result(bgra, width, rows, hasInvert);
    }
}
