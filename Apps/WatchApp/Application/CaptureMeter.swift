import Foundation
import Observation
import MoMoRecording

@MainActor @Observable
final class CaptureMeter {
    static let columns = 29
    nonisolated let deliveryGate = CaptureLevelGate()
    private(set) var history = Array(repeating: Float.zero, count: columns)
    /// Coalesced edge-triggered flags keep 10 Hz meter updates from invalidating outer capture views.
    private(set) var hasSignal = false
    private(set) var isVoiceActive = false
    @ObservationIgnored private var samples = Array(repeating: Float.zero, count: columns)
    @ObservationIgnored private var visible = true
    @ObservationIgnored private var presented = true
    @ObservationIgnored private var lastTick: TimeInterval?
    @ObservationIgnored private var visibleSince: TimeInterval?
    #if DEBUG && targetEnvironment(simulator)
    @ObservationIgnored private var showcaseFrozen = false
    #endif

    func setVisible(_ value: Bool, at uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard value != visible else { return }
        visible = value
        syncVisibility(becameActive: value, at: uptime)
    }

    func setPresented(_ value: Bool) {
        guard value != presented else { return }
        presented = value
        syncVisibility(becameActive: value, at: ProcessInfo.processInfo.systemUptime)
    }

    private func syncVisibility(becameActive: Bool, at uptime: TimeInterval) {
        deliveryGate.setEnabled(visible && presented)
        if becameActive {
            visibleSince = uptime
            if history != samples { history = samples }
            updateActivityFlags()
        }
    }

    /// Advance only the display envelope between encoder callbacks; capture history stays unchanged.
    func displayHistory(at uptime: TimeInterval) -> [Float] {
        guard visible, presented, let lastTick, uptime.isFinite, uptime >= 0 else { return history }
        var offset = max(0, uptime * 10 - lastTick)
        if let visibleSince { offset = min(offset, max(0, (uptime - visibleSince) * 10)) }
        guard offset < Double(Self.columns) else { return Array(repeating: 0, count: Self.columns) }
        func value(at index: Int) -> Float {
            if index < Self.columns { return history[index] }
            // An absent callback contributes decaying display energy, never another audio sample.
            return (history.last ?? 0) * pow(0.72, Float(index - Self.columns + 1))
        }
        return (0..<Self.columns).map { column in
            let position = Double(column) + offset
            let lower = Int(position.rounded(.down)), fraction = Float(position - Double(lower))
            return value(at: lower) * (1 - fraction) + value(at: lower + 1) * fraction
        }
    }

    func record(rms: Float, at uptime: TimeInterval) {
        #if DEBUG && targetEnvironment(simulator)
        if showcaseFrozen { return }
        #endif
        guard visible, presented else { return }
        let tick = (uptime * 10).rounded(.down)
        guard tick.isFinite, tick >= 0 else { return }
        let rawStrength = Float(Self.strength(for: rms))
        let strength = rawStrength > 0.02 ? rawStrength : 0
        guard let previousTick = lastTick else {
            samples[Self.columns - 1] = strength
            publishHistoryIfChanged()
            lastTick = tick
            return
        }
        guard tick >= previousTick else { return }
        let elapsed = tick - previousTick
        lastTick = tick
        if elapsed == 0 {
            samples[Self.columns - 1] = max(samples[Self.columns - 1], strength)
            publishHistoryIfChanged()
            return
        }

        if elapsed >= Double(Self.columns) {
            // This unlabelled envelope shows observed samples, not wall-clock coverage.
            // A suspended callback must not wipe it and replay a right-to-left entrance on wake.
            samples.removeFirst()
            samples.append(strength)
        } else {
            // Preserve the 10 Hz display envelope using capture timestamps, without a UI timer.
            let steps = Int(elapsed)
            for step in 0..<steps {
                let input: Float = step == steps - 1 ? strength : 0
                let decayed = (samples.last ?? 0) * 0.72
                let displayed = max(input, decayed > 0.02 ? decayed : 0)
                samples.removeFirst()
                samples.append(displayed)
            }
        }
        publishHistoryIfChanged()
    }

    private func publishHistoryIfChanged() {
        // Sub-threshold values draw the same idle dots; do not invalidate SwiftUI for them.
        if visible, history != samples {
            history = samples
            updateActivityFlags()
        }
    }

    private func updateActivityFlags() {
        let recent = samples.suffix(6)
        let nextSignal = recent.contains { $0 > 0.02 }
        if hasSignal != nextSignal { hasSignal = nextSignal }
        let nextVoice = recent.contains { $0 > 0.06 }
        if isVoiceActive != nextVoice { isVoiceActive = nextVoice }
    }

    func reset() {
        samples = Array(repeating: 0, count: Self.columns)
        history = samples
        updateActivityFlags()
        lastTick = nil
        visibleSince = nil
    }

    #if DEBUG && targetEnvironment(simulator)
    /// Static speech-like envelope for simulator showcase screenshots (no live mic signal in sim).
    func seedShowcaseWaveform() {
        let wave: [Float] = [
            0.08, 0.14, 0.24, 0.38, 0.22, 0.16, 0.34, 0.56, 0.44, 0.26,
            0.32, 0.62, 0.78, 0.52, 0.36, 0.68, 0.58, 0.30, 0.46, 0.72,
            0.48, 0.28, 0.18, 0.40, 0.30, 0.16, 0.22, 0.12, 0.08
        ]
        samples = wave
        history = wave
        updateActivityFlags()
        lastTick = nil
        showcaseFrozen = true
    }
    #endif

    static func strength(for rms: Float) -> Double {
        guard rms.isFinite, rms > 0 else { return 0 }
        // Map the microphone's quiet-to-speech range, rather than compressing it with a fourth root.
        let decibels = 20 * log10(Double(rms))
        return min(1, max(0, (decibels + 55) / 35))
    }
}
