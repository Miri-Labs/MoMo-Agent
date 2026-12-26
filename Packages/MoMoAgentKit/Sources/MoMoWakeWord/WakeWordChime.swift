#if os(iOS) || os(macOS)
import AVFAudio
import Foundation

/// Short notes that tell the wearer a wake was heard, or how a conversation ended. It plays into the audio session capture
/// already holds and never configures one, so the microphone keeps running.
@MainActor public final class WakeWordChime {
    /// Two rising notes: a wake was heard.
    public nonisolated static let wake = [660.0, 880.0]
    /// Two falling notes: the conversation is over.
    public nonisolated static let end = [880.0, 660.0]
    /// Three low notes: the conversation could not start, or broke off.
    public nonisolated static let failure = [330.0, 330.0, 330.0]

    private let player: AVAudioPlayer

    public init(notes: [Double] = wake) throws {
        player = try AVAudioPlayer(data: Self.wav(notes))
        player.volume = 0.5
    }

    /// Returns false when the player refused to start.
    @discardableResult public func play() -> Bool {
        player.currentTime = 0
        return player.play()
    }

    /// 0.12 s a note, as 16 kHz mono 16-bit PCM, the most a headset's voice link carries.
    nonisolated static func wav(_ notes: [Double] = wake) -> Data {
        let rate = 16_000, note = 1_920
        var samples: [Int16] = []
        for frequency in notes {
            for index in 0..<note {
                let time = Double(index) / Double(rate)
                // Fades at both ends keep the notes free of clicks.
                let envelope = min(1, Double(min(index, note - 1 - index)) / 320)
                samples.append(Int16(sin(2 * .pi * frequency * time) * envelope * 16_000))
            }
        }
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let bytes = UInt32(samples.count * 2)
        data.append(contentsOf: "RIFF".utf8); append(36 + bytes); data.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(rate)); append(UInt32(rate * 2)); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: "data".utf8); append(bytes)
        samples.forEach { append($0) }
        return data
    }
}
#endif
