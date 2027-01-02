import Accelerate
import Foundation
import XCTest
@testable import MoMoMacSpeech

final class AudioTriageTests: XCTestCase {
    private let sampleRate = 16_000

    private func makeSine(freqHz: Double, amp: Float, durationSec: Double) -> [Float] {
        let count = Int(Double(sampleRate) * durationSec)
        return (0..<count).map { i in
            amp * sin(Float(2.0 * Double.pi * freqHz * Double(i) / Double(sampleRate)))
        }
    }

    private func makeSyntheticSpeech(
        durationSec: Double = 4.0,
        f0Hz: Double = 160.0,
        hfAmp: Float = 0.08,
        lowAmp: Float = 0.14,
        sub80Amp: Float = 0.0,
        floorAmp: Float = 0.0005
    ) -> [Float] {
        let count = Int(Double(sampleRate) * durationSec)
        var out = [Float](repeating: 0, count: count)
        var seed: UInt64 = 0x1234_5678_9ABC_DEF0
        func nextUniform() -> Float {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let val = Double((seed >> 33) & 0x7FFFFFFF) / Double(0x7FFFFFFF)
            return Float(val * 2.0 - 1.0)
        }
        for i in 0..<count {
            let t = Double(i) / Double(sampleRate)
            // Alternating 0.6s speech bursts + 0.4s pauses
            let inSpeech = (t.truncatingRemainder(dividingBy: 1.0)) < 0.6
            var v = floorAmp * nextUniform()
            if inSpeech {
                let s1 = lowAmp * sin(Float(2.0 * Double.pi * f0Hz * t))
                let s2 = (lowAmp * 0.7) * sin(Float(2.0 * Double.pi * 650.0 * t))
                let s3 = hfAmp * sin(Float(2.0 * Double.pi * 4500.0 * t))
                v += s1 + s2 + s3
            }
            if sub80Amp > 0 {
                v += sub80Amp * sin(Float(2.0 * Double.pi * 45.0 * t))
            }
            out[i] = max(-0.99, min(0.99, v))
        }
        return out
    }

    func testCleanSpeechAndLowMaleVoiceAndQuietFarFieldBypassAsPassRaw() {
        // 1. Clean indoor speech
        let clean = makeSyntheticSpeech(f0Hz: 180, hfAmp: 0.09, lowAmp: 0.14)
        let rClean = AudioTriageAnalyzer.analyze(samples: clean, sourceKind: "watch", astMusicRatio: 0.0)
        XCTAssertEqual(rClean.route, .passRaw)
        XCTAssertFalse(rClean.muffled)
        XCTAssertFalse(rClean.rubImpact)
        XCTAssertFalse(rClean.highNoise)

        // 2. Low-pitched male voice (F0 = 115 Hz) must NOT trigger sub-80Hz rub/impact
        let lowMale = makeSyntheticSpeech(f0Hz: 115, hfAmp: 0.05, lowAmp: 0.16)
        let rMale = AudioTriageAnalyzer.analyze(samples: lowMale, sourceKind: "watch", astMusicRatio: 0.0)
        XCTAssertEqual(rMale.route, .passRaw)
        XCTAssertFalse(rMale.rubImpact)
        XCTAssertFalse(rMale.severeImpact)

        // 3. Quiet far-field speech (-55 dBFS) must NEVER trigger
        let farField = makeSyntheticSpeech(f0Hz: 180, hfAmp: 0.002, lowAmp: 0.003, floorAmp: 0.0002)
        let rFar = AudioTriageAnalyzer.analyze(samples: farField, sourceKind: "watch", astMusicRatio: 0.0)
        XCTAssertEqual(rFar.route, .passRaw)
        XCTAssertFalse(rFar.muffled)
        XCTAssertFalse(rFar.highNoise)

        // 4. Naturally dark quiet indoor voice (low HF but zero sub-80Hz fabric rumble) must NOT trigger muffled
        let darkIndoor = makeSyntheticSpeech(f0Hz: 130, hfAmp: 0.002, lowAmp: 0.12, sub80Amp: 0.0, floorAmp: 0.0003)
        let rDark = AudioTriageAnalyzer.analyze(samples: darkIndoor, sourceKind: "watch", astMusicRatio: 0.0)
        XCTAssertEqual(rDark.route, .passRaw, "Naturally dark indoor voice without fabric rumble must stay passRaw")
        XCTAssertFalse(rDark.muffled)
    }

    func testWinterCoatMuffledSpeechTriggersMuffledHfShelfAndBoostsSpeechHFOnly() {
        // Muffled winter coat: weak 4.5 kHz + moderate fabric-contact 45 Hz rumble + -45 dBFS floor
        let muffled = makeSyntheticSpeech(
            durationSec: 4.0,
            f0Hz: 170,
            hfAmp: 0.004,
            lowAmp: 0.05,
            sub80Amp: 0.02,
            floorAmp: 0.004
        )
        let assess = AudioTriageAnalyzer.analyze(samples: muffled, sourceKind: "watch", astMusicRatio: 0.05)
        XCTAssertTrue(assess.muffled, "Expected winter-coat muffled speech to flag muffled=true: \(assess)")
        XCTAssertEqual(assess.route, .muffledHfShelf)

        // Observe mode must NOT modify samples
        let obs = AudioSurgicalProcessor.process(samples: muffled, assessment: assess, mode: .observe)
        XCTAssertEqual(obs.appliedAction, "pass_raw")
        XCTAssertEqual(obs.samples, muffled)

        // Surgical mode must apply muffled_hf_shelf and raise 3.5-7.5 kHz ratio on speech
        let surg = AudioSurgicalProcessor.process(samples: muffled, assessment: assess, mode: .surgical)
        XCTAssertEqual(surg.appliedAction, "muffled_hf_shelf")
        let after = AudioTriageAnalyzer.analyze(samples: surg.samples, sourceKind: "watch", astMusicRatio: 0.05)
        XCTAssertGreaterThan(after.metrics.hf35P90Db, assess.metrics.hf35P90Db + 3.0, "High-shelf must lift speech HF energy")
    }

    func testSub80ImpactTriggersTransientSurgeryAndAttenuatesLowFreqWithoutDamagingCleanClip() {
        // Clean clip: millisecond transient surgery must bit-exact bypass
        let clean = makeSyntheticSpeech(f0Hz: 165, hfAmp: 0.08, lowAmp: 0.14)
        let cleanOut = AudioSurgicalProcessor.applyMillisecondTransientSurgery(samples: clean)
        XCTAssertEqual(cleanOut, clean, "Clean speech must bit-exact bypass millisecond transient surgery")

        // Heavy 45 Hz pocket thump + normal speech
        let thumpy = makeSyntheticSpeech(
            durationSec: 4.0,
            f0Hz: 170,
            hfAmp: 0.06,
            lowAmp: 0.10,
            sub80Amp: 0.20,
            floorAmp: 0.002
        )
        let assess = AudioTriageAnalyzer.analyze(samples: thumpy, sourceKind: "earphone", astMusicRatio: 0.0)
        XCTAssertTrue(assess.rubImpact)
        XCTAssertTrue(assess.severeImpact)

        let surg = AudioSurgicalProcessor.process(samples: thumpy, assessment: assess, mode: .surgical)
        XCTAssertEqual(surg.appliedAction, "transient_surgery")
        let after = AudioTriageAnalyzer.analyze(samples: surg.samples, sourceKind: "earphone", astMusicRatio: 0.0)
        XCTAssertLessThan(after.metrics.sub80Db, assess.metrics.sub80Db - 8.0, "Transient surgery must sharply cut sub-80Hz thump energy")
    }

    func testDualPathRescueRecoversDroppedOOS4UtteranceWithoutDuplicates() {
        let rawSegments = [
            MOSSSegment(startSec: 1.0, endSec: 5.5, speakerTag: "S01", text: "好好吃我要看这四个人拿五人号的"),
            MOSSSegment(startSec: 10.2, endSec: 15.0, speakerTag: "S01", text: "哎田径你后面就是四人拿五人号的"),
            MOSSSegment(startSec: 54.0, endSec: 55.1, speakerTag: "S02", text: "你要说你怀孕了"),
            MOSSSegment(startSec: 56.0, endSec: 57.2, speakerTag: "S01", text: "我这个"),
        ]
        // Enhanced pass dropped the [54.0, 55.1] soft interlocutor turn and slightly improved S01 text
        let enhancedSegments = [
            MOSSSegment(startSec: 1.0, endSec: 5.5, speakerTag: "S01", text: "好好吃我要看这四个人拿五人号的"),
            MOSSSegment(startSec: 10.2, endSec: 15.0, speakerTag: "S01", text: "哎肯定你后面就是四人拿五人号的"),
            MOSSSegment(startSec: 56.0, endSec: 57.2, speakerTag: "S01", text: "我这个"),
        ]

        let fused = DualPathTranscriptRescue.fuse(rawSegments: rawSegments, enhancedSegments: enhancedSegments)
        XCTAssertEqual(fused.rescuedCount, 1)
        XCTAssertEqual(fused.segments.count, 4)
        XCTAssertEqual(fused.segments[1].text, "哎肯定你后面就是四人拿五人号的", "Must preserve enhanced improvement")
        XCTAssertEqual(fused.segments[2].text, "你要说你怀孕了", "Must chronologically splice dropped RAW turn")
        XCTAssertEqual(fused.segments[2].speakerTag, "BRAW_S02", "Rescued RAW tag must be namespaced to prevent ReDimNet speaker collision")

        // Swapped-tag collision guard: RAW tags dropped Person B as "S01", while enhanced already uses "S01" for Person A.
        let swappedRaw = [
            MOSSSegment(startSec: 1.0, endSec: 5.5, speakerTag: "S02", text: "好好吃我要看这四个人拿五人号的"),
            MOSSSegment(startSec: 54.0, endSec: 55.1, speakerTag: "S01", text: "你要说你怀孕了"),
        ]
        let fusedSwapped = DualPathTranscriptRescue.fuse(rawSegments: swappedRaw, enhancedSegments: enhancedSegments)
        XCTAssertEqual(fusedSwapped.rescuedCount, 1)
        XCTAssertEqual(fusedSwapped.segments[2].speakerTag, "BRAW_S01", "Must isolate colliding RAW S01 from enhanced S01")

        // Empty enhanced fallback keeps RAW tags unchanged
        let fusedFallback = DualPathTranscriptRescue.fuse(rawSegments: rawSegments, enhancedSegments: [])
        XCTAssertEqual(fusedFallback.rescuedCount, rawSegments.count)
        XCTAssertEqual(fusedFallback.segments, rawSegments)

        // Short filler (<3 chars) dropped by enhanced pass must NOT be rescued
        let fillerRaw = rawSegments + [MOSSSegment(startSec: 30.0, endSec: 30.4, speakerTag: "S02", text: "嗯啊")]
        let fusedFiller = DualPathTranscriptRescue.fuse(rawSegments: fillerRaw, enhancedSegments: enhancedSegments)
        XCTAssertEqual(fusedFiller.rescuedCount, 1)
    }

    func testRealZhFixtureStaysPassRawAndFast() throws {
        let zhWav = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Models/TestFixtures/zh.wav")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: zhWav.path), "zh.wav fixture missing")

        let decoded = try AudioDecoder.decodeFile(at: zhWav)
        let assess = AudioTriageAnalyzer.analyze(samples: decoded.samples, sourceKind: "watch", astMusicRatio: 0.0)
        XCTAssertEqual(assess.route, .passRaw)
        XCTAssertFalse(assess.muffled)
        XCTAssertFalse(assess.rubImpact)
        XCTAssertLessThan(assess.elapsedMs, 50.0)
    }
}
