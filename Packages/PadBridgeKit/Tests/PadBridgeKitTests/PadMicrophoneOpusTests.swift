import Foundation
@testable import PadBridgeKit
import Testing

struct PadMicrophoneOpusTests {
    /// 0.25 の 300Hz の正弦波を、`chunkFrames` ずつ区切って送信形式にする。
    private func chunks(seconds: Double, chunkFrames: Int) -> [Data] {
        let total = Int(seconds * Double(PadAudio.sampleRate))
        let wave = (0 ..< total).map { Float(sin(2 * Double.pi * 300 * Double($0) / Double(PadAudio.sampleRate)) * 0.25) }
        return stride(from: 0, to: total, by: chunkFrames).map { start in
            wave[start ..< min(start + chunkFrames, total)].withUnsafeBufferPointer { PadAudio.encode($0) }
        }
    }

    private func rms(_ samples: some Collection<Int16>) -> Double {
        sqrt(samples.reduce(0) { $0 + pow(Double($1) / Double(Int16.max), 2) } / Double(samples.count))
    }

    /// iPad のタップは 100ms ごとに渡すので、そのたびに 20ms のパケットを 5 つ出しきる。コンバータに持ち越すと、話している間に遅延がたまる。
    @Test func emitsAllPacketsOfEachTapChunk() throws {
        let encoder = try #require(OpusEncoder.padMicrophone())
        let counts = chunks(seconds: 2, chunkFrames: PadAudio.sampleRate / 10).map { encoder.encode($0).count }
        #expect(counts.allSatisfy { $0 == 5 }, "\(counts)")
    }

    /// 20ms で割り切れない長さで渡しても、端数を次に回して取りこぼさない。
    @Test func carriesOverPartialPackets() throws {
        let encoder = try #require(OpusEncoder.padMicrophone())
        let packets = chunks(seconds: 1, chunkFrames: 1000).flatMap { encoder.encode($0) }
        #expect(abs(packets.count - 50) <= 1, "\(packets.count) パケット")
    }

    /// デコードすると話し声の大きさのまま戻り (0.25 の正弦波の実効値 0.177)、64 kbps (1 パケット 160 バイト) ほどに収まる。
    @Test func roundTripKeepsLevelAtTargetBitRate() throws {
        let encoder = try #require(OpusEncoder.padMicrophone())
        let decoder = try #require(OpusDecoder.padMicrophone())
        var packets: [Data] = []
        var decoded: [Int16] = []
        for chunk in chunks(seconds: 1, chunkFrames: PadAudio.sampleRate / 10) {
            for packet in encoder.encode(chunk) {
                packets.append(packet)
                let pcm = try #require(decoder.decode(packet))
                decoded += pcm.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
            }
        }
        // エンコード先頭の遅延を含む最初の 100ms は比較しない
        let steady = decoded.dropFirst(PadAudio.sampleRate / 10)
        #expect(abs(rms(steady) - 0.177) < 0.03, "実効値 \(rms(steady))")
        let average = packets.map(\.count).reduce(0, +) / packets.count
        #expect(average < 240, "平均 \(average) バイト")
    }

    @Test func wireRoundTrip() throws {
        let message = WireMessage.audioOpus(Data([1, 2, 3]))
        let (type, payload) = try message.encoded()
        #expect(try WireMessage(type: type, payload: payload) == message)
    }
}
