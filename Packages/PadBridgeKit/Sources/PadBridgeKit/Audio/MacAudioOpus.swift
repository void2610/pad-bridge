@preconcurrency import AVFAudio
import Foundation

extension MacAudio {
    /// Mac のサウンドを送る形式。iPad が `opus` を要求したときだけ Opus で送り、未対応の古い iPad アプリや Mac とは無圧縮のままやり取りする。
    public enum Codec: String, Codable, Sendable {
        case pcm
        case opus
    }
}

/// 48kHz・16 ビットのリトルエンディアンで、チャンネルを交互に並べた音声と、1 パケット 20ms の Opus の形式。
struct OpusLayout: Sendable {
    let channelCount: Int
    let framesPerPacket: Int

    /// Mac のサウンド (ステレオ)。
    static let macAudio = OpusLayout(channelCount: MacAudio.channelCount, framesPerPacket: MacAudio.chunkFrames)
    /// iPad のマイク (モノラル)。
    static let padMicrophone = OpusLayout(channelCount: 1, framesPerPacket: PadAudio.opusPacketFrames)

    var bytesPerFrame: Int { channelCount * 2 }

    func makePCMFormat() -> AVAudioFormat? {
        AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(PadAudio.sampleRate), channels: AVAudioChannelCount(channelCount), interleaved: true)
    }

    func makeOpusFormat() -> AVAudioFormat? {
        var description = AudioStreamBasicDescription(
            mSampleRate: Double(PadAudio.sampleRate), mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(framesPerPacket), mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channelCount), mBitsPerChannel: 0, mReserved: 0
        )
        return AVAudioFormat(streamDescription: &description)
    }
}

/// 無圧縮の音声を Opus のパケットにする。無圧縮のままだと、遅い回線や Tailscale の中継で映像の帯域を圧迫し、到着までの遅延もたまる。
/// 1 つのキューから順に呼ぶ。
public final class OpusEncoder: @unchecked Sendable {
    /// Mac のサウンド。音楽でも違いが分かりにくい、ステレオの Opus のビットレート。
    public static let macAudioBitRate = 128_000
    /// iPad のマイク。Typeless に渡す話し声で、無圧縮 (768 kbps) と聞き分けにくいモノラルの Opus のビットレート。
    public static let padMicrophoneBitRate = 64000

    private let layout: OpusLayout
    private let converter: AVAudioConverter
    private let pcmFormat: AVAudioFormat
    private let opusFormat: AVAudioFormat
    // 1 パケットに満たない端数
    private var pending = Data()

    init?(layout: OpusLayout, bitRate: Int) {
        guard let pcmFormat = layout.makePCMFormat(), let opusFormat = layout.makeOpusFormat(),
              let converter = AVAudioConverter(from: pcmFormat, to: opusFormat)
        else { return nil }
        converter.bitRate = bitRate
        self.layout = layout
        self.converter = converter
        self.pcmFormat = pcmFormat
        self.opusFormat = opusFormat
    }

    /// Mac のサウンドのエンコーダ。
    public static func macAudio() -> OpusEncoder? {
        OpusEncoder(layout: .macAudio, bitRate: macAudioBitRate)
    }

    /// iPad のマイクのエンコーダ。
    public static func padMicrophone() -> OpusEncoder? {
        OpusEncoder(layout: .padMicrophone, bitRate: padMicrophoneBitRate)
    }

    /// 無圧縮の音声を Opus のパケットにする。1 パケットに満たない端数は、次に渡した音声と合わせてパケットにする。
    public func encode(_ chunk: Data) -> [Data] {
        pending.append(chunk)
        let packetBytes = layout.framesPerPacket * layout.bytesPerFrame
        var packets: [Data] = []
        // コンバータにまとめて渡すと、数パケット分を内部に持ち越して不規則に出し、その分だけ遅れる。ちょうど 1 パケット分ずつ渡すと 1 つずつ出る
        while pending.count >= packetBytes {
            packets += encodePacket(pending.prefix(packetBytes))
            pending.removeFirst(packetBytes)
        }
        return packets
    }

    private func encodePacket(_ slice: Data) -> [Data] {
        let frames = layout.framesPerPacket
        guard let input = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(frames)),
              let samples = input.int16ChannelData
        else { return [] }
        input.frameLength = AVAudioFrameCount(frames)
        slice.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            memcpy(samples[0], base, frames * layout.bytesPerFrame)
        }
        let output = AVAudioCompressedBuffer(format: opusFormat, packetCapacity: 4, maximumPacketSize: max(converter.maximumOutputPacketSize, 1))
        nonisolated(unsafe) var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, output.packetCount > 0, let descriptions = output.packetDescriptions else { return [] }
        return (0 ..< Int(output.packetCount)).map { index in
            let description = descriptions[index]
            return Data(bytes: output.data.advanced(by: Int(description.mStartOffset)), count: Int(description.mDataByteSize))
        }
    }
}

/// Opus のパケットをデコードして、無圧縮の音声 (16 ビット、チャンネルを交互に並べたもの) に戻す。1 つのキューから順に呼ぶ。
public final class OpusDecoder: @unchecked Sendable {
    private let layout: OpusLayout
    private let converter: AVAudioConverter
    private let pcmFormat: AVAudioFormat
    private let opusFormat: AVAudioFormat

    init?(layout: OpusLayout) {
        guard let pcmFormat = layout.makePCMFormat(), let opusFormat = layout.makeOpusFormat(),
              let converter = AVAudioConverter(from: opusFormat, to: pcmFormat)
        else { return nil }
        self.layout = layout
        self.converter = converter
        self.pcmFormat = pcmFormat
        self.opusFormat = opusFormat
    }

    /// Mac のサウンドのデコーダ (iPad で使う)。
    public static func macAudio() -> OpusDecoder? {
        OpusDecoder(layout: .macAudio)
    }

    /// iPad のマイクのデコーダ (Mac で使う)。
    public static func padMicrophone() -> OpusDecoder? {
        OpusDecoder(layout: .padMicrophone)
    }

    public func decode(_ packet: Data) -> Data? {
        guard !packet.isEmpty else { return nil }
        let input = AVAudioCompressedBuffer(format: opusFormat, packetCapacity: 1, maximumPacketSize: packet.count)
        packet.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            memcpy(input.data, base, packet.count)
        }
        input.byteLength = UInt32(packet.count)
        input.packetCount = 1
        input.packetDescriptions?[0] = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 0, mDataByteSize: UInt32(packet.count))
        // 1 パケットは 20ms だが、デコーダがためた分を一緒に出しても収まるようにする
        guard let output = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(layout.framesPerPacket * 2)) else { return nil }
        nonisolated(unsafe) var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, output.frameLength > 0, let samples = output.int16ChannelData else { return nil }
        return Data(bytes: samples[0], count: Int(output.frameLength) * layout.bytesPerFrame)
    }
}
