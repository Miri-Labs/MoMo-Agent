import Foundation
import Testing
@testable import MoMoRecording

struct LiveAudioTests {
    @Test func headsetRateIsFramedWithoutResamplingAndKeepsTheRemainder() throws {
        var framer = try LiveAudioFramer(inputSampleRate: 16_000)
        let first = framer.append((0..<4_096).map { Float($0) / 4_096 }, uptime: 100)
        #expect(first.count == 12, "4096 samples are 12 full frames with 256 left over")
        #expect(first.allSatisfy { $0.samples.count == LiveAudioFrame.length })
        #expect(first[0].samples[1] == Float(1) / 4_096, "16 kHz input passes through unchanged")
        #expect(abs(first[1].uptime - 100.02) < 1e-9)
        let second = framer.append([Float](repeating: 0, count: 64), uptime: 100.256)
        #expect(second.count == 1, "the 256 carried samples complete a frame with the next block")
        #expect(abs(second[0].uptime - 100.24) < 1e-9, "a carried frame keeps the time of its first sample")
    }

    @Test func builtInMicrophoneRateIsResampledToSixteenKilohertz() throws {
        var framer = try LiveAudioFramer(inputSampleRate: 48_000)
        let tone = (0..<48_000).map { sin(2 * Float.pi * 440 * Float($0) / 48_000) }
        var frames: [(samples: [Float], uptime: TimeInterval)] = []
        for start in stride(from: 0, to: tone.count, by: 4_800) {
            frames += framer.append(Array(tone[start..<start + 4_800]), uptime: Double(start) / 48_000)
        }
        let samples = frames.count * LiveAudioFrame.length
        #expect((15_000...16_000).contains(samples), "one second at 48 kHz becomes about one second at 16 kHz")
        let peak = frames.flatMap(\.samples).map(abs).max() ?? 0
        #expect(peak > 0.8 && peak <= 1.01, "resampling keeps the level")
    }

    @Test func unsupportedRateIsRejected() {
        #expect(throws: AudioCaptureError.unsupportedInput) { try LiveAudioFramer(inputSampleRate: 0) }
    }

    @Test func everySubscriberGetsEveryFrameAndTheFirstMarksADiscontinuity() async {
        let hub = LiveAudioHub()
        let a = hub.frames(), b = hub.frames()
        #expect(hub.snapshot.subscribers == 2)
        hub.markDiscontinuity()
        for index in 0..<3 { hub.publish([Float](repeating: 0, count: LiveAudioFrame.length), uptime: Double(index)) }
        for stream in [a, b] {
            var iterator = stream.makeAsyncIterator()
            var received: [LiveAudioFrame] = []
            for _ in 0..<3 { if let frame = await iterator.next() { received.append(frame) } }
            #expect(received.map(\.sequence) == [0, 1, 2])
            #expect(received.map(\.discontinuity) == [true, false, false])
        }
        #expect(hub.snapshot == LiveAudioStatistics(frames: 3, discontinuities: 1, droppedBlocks: 0, subscribers: 2))
    }

    @Test func aSlowSubscriberLosesItsOldestFramesWithoutBlockingThePublisher() async {
        let hub = LiveAudioHub()
        let slow = hub.frames(buffering: 2)
        for index in 0..<10 { hub.publish([Float](repeating: 0, count: LiveAudioFrame.length), uptime: Double(index)) }
        var iterator = slow.makeAsyncIterator()
        let kept = [await iterator.next(), await iterator.next()].compactMap { $0?.sequence }
        #expect(kept == [8, 9])
    }

    @Test func droppedTapBlocksMarkTheNextFrame() {
        let hub = LiveAudioHub()
        hub.publish([Float](repeating: 0, count: LiveAudioFrame.length), uptime: 0)
        hub.noteDroppedBlock()
        hub.publish([Float](repeating: 0, count: LiveAudioFrame.length), uptime: 1)
        #expect(hub.snapshot.droppedBlocks == 1)
        #expect(hub.snapshot.discontinuities == 2)
    }

    @Test func cancelledSubscriberIsRemoved() async {
        let hub = LiveAudioHub()
        let task = Task { for await _ in hub.frames() {} }
        while hub.snapshot.subscribers == 0 { await Task.yield() }
        task.cancel()
        _ = await task.value
        #expect(hub.snapshot.subscribers == 0)
    }

    @Test func pruningRemovesOnlyTheOldestAudioFilesBeyondTheLimit() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for (index, name) in ["b.wav", "a.wav", "c.wav", "notes.txt"].enumerated() {
            try Data(count: 100).write(to: directory.appendingPathComponent(name))
            try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: Double(index))],
                                                  ofItemAtPath: directory.appendingPathComponent(name).path)
        }
        DebugAudioFiles.prune(directory, toBytes: 300)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 4, "exactly at the limit")
        DebugAudioFiles.prune(directory, toBytes: 250)
        #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() == ["a.wav", "c.wav", "notes.txt"])
    }
}
