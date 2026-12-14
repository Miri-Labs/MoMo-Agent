import Foundation
import HealthKit
import os

enum WatchContinuityAuthorizationStatus: Equatable, Sendable {
    case authorized
    case denied
    case unavailable
}

@MainActor
protocol WatchContinuityManaging: AnyObject {
    var isActive: Bool { get }
    var isAvailable: Bool { get }
    var onUpdate: (@MainActor () -> Void)? { get set }
    func requestAuthorization() async throws -> WatchContinuityAuthorizationStatus
    func ensureActive() async
    func stop() async
}

/// Maintains an opt-in, lightweight watchOS HealthKit workout session (`.mindAndBody`, `.indoor`)
/// alongside continuous recording so watchOS keeps the app process alive during phone calls
/// and system audio interruptions, allowing `AVAudioSession.interruptionNotification (.ended)`
/// to automatically resume capture.
///
/// Authorization is only requested explicitly when the user opts in via Watch Settings
/// ("通话防断保护"). `ensureActive()` never prompts silently during recording start.
/// Intentionally omits `HKLiveWorkoutBuilder` / `HKLiveWorkoutDataSource` so Watch avoids
/// continuous live heart-rate collection wakeups and never writes workouts to Fitness history.
@MainActor
final class WatchContinuitySession: NSObject, WatchContinuityManaging {
    private let healthStore = HKHealthStore()
    private let logger = Logger(subsystem: "com.momoagent.ios.watchkitapp", category: "Continuity")
    private var session: HKWorkoutSession?
    private var starting = false
    private var desiredActive = false

    private(set) var isActive = false
    var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }
    var onUpdate: (@MainActor () -> Void)?

    func requestAuthorization() async throws -> WatchContinuityAuthorizationStatus {
        guard HKHealthStore.isHealthDataAvailable() else { return .unavailable }
        let workoutType = HKObjectType.workoutType()
        switch healthStore.authorizationStatus(for: workoutType) {
        case .sharingAuthorized:
            return .authorized
        case .sharingDenied:
            return .denied
        case .notDetermined:
            let shareTypes: Set<HKSampleType> = [workoutType]
            try await healthStore.requestAuthorization(toShare: shareTypes, read: [])
            return healthStore.authorizationStatus(for: workoutType) == .sharingAuthorized ? .authorized : .denied
        @unknown default:
            return .denied
        }
    }

    func ensureActive() async {
        guard HKHealthStore.isHealthDataAvailable() else { return }
        guard healthStore.authorizationStatus(for: HKObjectType.workoutType()) == .sharingAuthorized else {
            if isActive {
                isActive = false
                onUpdate?()
            }
            logger.info("Watch continuity workout session skipped (HealthKit workout authorization not granted)")
            return
        }
        desiredActive = true
        if isActive || starting { return }
        if let existing = session, existing.state == .running || existing.state == .prepared {
            isActive = true
            onUpdate?()
            return
        }
        starting = true
        defer { starting = false }

        let configuration = HKWorkoutConfiguration()
        configuration.activityType = .mindAndBody
        configuration.locationType = .indoor

        do {
            let workoutSession = try HKWorkoutSession(healthStore: healthStore, configuration: configuration)
            workoutSession.delegate = self
            self.session = workoutSession

            workoutSession.prepare()
            workoutSession.startActivity(with: Date())
            guard desiredActive else {
                if self.session === workoutSession {
                    self.session = nil
                }
                workoutSession.end()
                return
            }
            if self.session === workoutSession {
                isActive = true
                onUpdate?()
                logger.info("Watch continuity workout session started (indoor keep-alive)")
            }
        } catch {
            logger.warning("Continuity workout session unavailable (continuing audio-only): \(error.localizedDescription, privacy: .public)")
            let failedSession = self.session
            self.session = nil
            isActive = false
            failedSession?.end()
            onUpdate?()
        }
    }

    func stop() async {
        desiredActive = false
        let activeSession = session
        session = nil
        let hadState = isActive
        isActive = false
        if hadState { onUpdate?() }

        guard let activeSession else { return }
        if activeSession.state != .ended, activeSession.state != .stopped {
            activeSession.end()
        }
        logger.info("Watch continuity workout session stopped")
    }

    private func handleStateChange(_ workoutSession: HKWorkoutSession, to state: HKWorkoutSessionState) {
        guard self.session === workoutSession else { return }
        switch state {
        case .running:
            if !isActive {
                isActive = true
                onUpdate?()
            }
        case .ended, .stopped:
            self.session = nil
            isActive = false
            onUpdate?()
            logger.info("Watch continuity workout session ended externally")
        default:
            break
        }
    }

    private func handleFailure(_ workoutSession: HKWorkoutSession, error: Error) {
        logger.warning("Watch continuity workout session failed: \(error.localizedDescription, privacy: .public)")
        guard self.session === workoutSession else { return }
        self.session = nil
        isActive = false
        onUpdate?()
    }
}

extension WatchContinuitySession: HKWorkoutSessionDelegate {
    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession,
                                    didChangeTo toState: HKWorkoutSessionState,
                                    from fromState: HKWorkoutSessionState,
                                    date: Date) {
        Task { @MainActor [weak self] in
            self?.handleStateChange(workoutSession, to: toState)
        }
    }

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession, didFailWithError error: Error) {
        Task { @MainActor [weak self] in
            self?.handleFailure(workoutSession, error: error)
        }
    }
}
