import CoreLocation
import Foundation
import os
import WatchKit

enum WatchContinuityStatus: Equatable, Sendable {
    case inactive
    case active
    case awaitingPermission
    case unavailable
}

struct WatchCoarseLocationAnchor: Equatable, Sendable {
    let latitude: Double
    let longitude: Double
    let horizontalAccuracy: Double
    let timestamp: Date
}

struct WatchLocationSessionDiagnostic: Equatable, Sendable {
    let authorizationDenied: Bool
    let authorizationDeniedGlobally: Bool
    let authorizationRestricted: Bool
    let insufficientlyInUse: Bool
}

@MainActor
protocol WatchContinuityManaging: AnyObject {
    var isActive: Bool { get }
    var status: WatchContinuityStatus { get }
    var latestLocationAnchor: WatchCoarseLocationAnchor? { get }
    var onUpdate: (@MainActor () -> Void)? { get set }
    func ensureActive() async
    func stop() async
}

@MainActor
protocol WatchLocationContinuityBackend: AnyObject {
    var authorizationStatus: CLAuthorizationStatus { get }
    var supportsBackgroundLocation: Bool { get }
    var isApplicationActive: Bool { get }
    var onAuthorizationChange: (@MainActor (CLAuthorizationStatus) -> Void)? { get set }
    var onLocationAnchor: (@MainActor (WatchCoarseLocationAnchor) -> Void)? { get set }
    var onLocationError: (@MainActor (Error) -> Void)? { get set }
    var onSessionDiagnostic: (@MainActor (WatchLocationSessionDiagnostic) -> Void)? { get set }
    func requestWhenInUseAuthorization()
    func startBackgroundLocation()
    func stopBackgroundLocation()
}

private struct UncheckedLocationManagerBox: @unchecked Sendable {
    let value: CLLocationManager
}

@MainActor
final class LiveWatchLocationContinuityBackend: NSObject, WatchLocationContinuityBackend {
    nonisolated(unsafe) private let manager = CLLocationManager()
    nonisolated(unsafe) private var activitySession: CLBackgroundActivitySession?
    nonisolated(unsafe) private var diagnosticsTask: Task<Void, Never>?
    private var sessionToken: UUID?
    private var updatingLocation = false

    var onAuthorizationChange: (@MainActor (CLAuthorizationStatus) -> Void)?
    var onLocationAnchor: (@MainActor (WatchCoarseLocationAnchor) -> Void)?
    var onLocationError: (@MainActor (Error) -> Void)?
    var onSessionDiagnostic: (@MainActor (WatchLocationSessionDiagnostic) -> Void)?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.distanceFilter = 500
        manager.activityType = .other
    }

    deinit {
        diagnosticsTask?.cancel()
        activitySession?.invalidate()
        let box = UncheckedLocationManagerBox(value: manager)
        if Thread.isMainThread {
            box.value.delegate = nil
            box.value.stopUpdatingLocation()
        } else {
            DispatchQueue.main.async {
                box.value.delegate = nil
                box.value.stopUpdatingLocation()
            }
        }
    }

    var authorizationStatus: CLAuthorizationStatus {
        manager.authorizationStatus
    }

    var supportsBackgroundLocation: Bool {
        let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String]
        return modes?.contains("location") == true
    }

    var isApplicationActive: Bool {
        WKApplication.shared().applicationState == .active
    }

    func requestWhenInUseAuthorization() {
        manager.requestWhenInUseAuthorization()
    }

    func startBackgroundLocation() {
        guard supportsBackgroundLocation else { return }
        if activitySession == nil {
            let session = CLBackgroundActivitySession()
            let token = UUID()
            activitySession = session
            sessionToken = token
            diagnosticsTask?.cancel()
            if #available(watchOS 11.0, *) {
                diagnosticsTask = Task { @MainActor [weak self] in
                    do {
                        for try await diagnostic in session.diagnostics {
                            guard let self, self.sessionToken == token else { return }
                            self.onSessionDiagnostic?(WatchLocationSessionDiagnostic(
                                authorizationDenied: diagnostic.authorizationDenied,
                                authorizationDeniedGlobally: diagnostic.authorizationDeniedGlobally,
                                authorizationRestricted: diagnostic.authorizationRestricted,
                                insufficientlyInUse: diagnostic.insufficientlyInUse
                            ))
                        }
                    } catch is CancellationError {
                    } catch {
                        // Diagnostic stream termination is handled alongside CLLocationManagerDelegate callbacks.
                    }
                }
            }
        }
        manager.allowsBackgroundLocationUpdates = true
        if !updatingLocation {
            updatingLocation = true
            manager.startUpdatingLocation()
        }
    }

    func stopBackgroundLocation() {
        sessionToken = nil
        diagnosticsTask?.cancel()
        diagnosticsTask = nil
        if updatingLocation {
            updatingLocation = false
            manager.stopUpdatingLocation()
        }
        if supportsBackgroundLocation {
            manager.allowsBackgroundLocationUpdates = false
        }
        activitySession?.invalidate()
        activitySession = nil
    }
}

extension LiveWatchLocationContinuityBackend: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let authorization = manager.authorizationStatus
        Task { @MainActor [weak self] in
            self?.onAuthorizationChange?(authorization)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last(where: { fix in
            let lat = fix.coordinate.latitude
            let lon = fix.coordinate.longitude
            return CLLocationCoordinate2DIsValid(fix.coordinate)
                && lat.isFinite && (-90.0...90.0).contains(lat)
                && lon.isFinite && (-180.0...180.0).contains(lon)
                && fix.horizontalAccuracy.isFinite && fix.horizontalAccuracy >= 0
                && fix.timestamp.timeIntervalSince1970.isFinite
                && fix.timestamp.timeIntervalSince1970 > 0
        }) else { return }
        let anchor = WatchCoarseLocationAnchor(
            latitude: latest.coordinate.latitude,
            longitude: latest.coordinate.longitude,
            horizontalAccuracy: latest.horizontalAccuracy,
            timestamp: latest.timestamp
        )
        Task { @MainActor [weak self] in
            self?.onLocationAnchor?(anchor)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor [weak self] in
            self?.onLocationError?(error)
        }
    }
}

/// Maintains an optional low-power watchOS CoreLocation context session
/// (`CLBackgroundActivitySession` + coarse 3 km `CLLocationManager` updates) alongside
/// Watch audio recording: records coarse region anchors for timeline/life-journal context
/// while also keeping capture eligible to auto-resume across calls, Siri, and alarms
/// without creating HealthKit workouts or affecting Apple Fitness rings.
@MainActor
final class WatchContinuitySession: WatchContinuityManaging {
    private let backend: any WatchLocationContinuityBackend
    private let logger = Logger(subsystem: "com.momoagent.ios.watchkitapp", category: "Continuity")
    private var desiredActive = false
    private var authorizationRequested = false

    private(set) var status: WatchContinuityStatus = .inactive
    private(set) var latestLocationAnchor: WatchCoarseLocationAnchor?
    var isActive: Bool { status == .active }
    var onUpdate: (@MainActor () -> Void)?

    init(backend: (any WatchLocationContinuityBackend)? = nil) {
        let resolvedBackend = backend ?? LiveWatchLocationContinuityBackend()
        self.backend = resolvedBackend
        resolvedBackend.onAuthorizationChange = { [weak self] authorization in
            self?.handleAuthorizationChange(authorization)
        }
        resolvedBackend.onLocationAnchor = { [weak self] anchor in
            self?.handleLocationAnchor(anchor)
        }
        resolvedBackend.onLocationError = { [weak self] error in
            self?.handleLocationError(error)
        }
        resolvedBackend.onSessionDiagnostic = { [weak self] diagnostic in
            self?.handleSessionDiagnostic(diagnostic)
        }
    }

    func ensureActive() async {
        desiredActive = true
        reconcileAuthorization(backend.authorizationStatus, allowPrompt: true)
    }

    func stop() async {
        desiredActive = false
        authorizationRequested = false
        let clearedAnchor = latestLocationAnchor != nil
        latestLocationAnchor = nil
        deactivate(newStatus: .inactive)
        if clearedAnchor {
            onUpdate?()
        }
        logger.info("Watch coarse location continuity session stopped")
    }

    private func reconcileAuthorization(_ authorization: CLAuthorizationStatus, allowPrompt: Bool) {
        guard backend.supportsBackgroundLocation else {
            authorizationRequested = false
            logger.warning("Background location mode unavailable in Info.plist (continuing audio-only)")
            deactivate(newStatus: desiredActive ? .unavailable : .inactive)
            return
        }

        switch authorization {
        case .authorizedWhenInUse, .authorizedAlways:
            authorizationRequested = false
            guard desiredActive else { return }
            if status == .active { return }
            // Per CLBackgroundActivitySession.h, a brand-new session only becomes active when
            // created in the foreground. If authorization arrives off-foreground (e.g. during alert
            // dismissal or Settings change), stay inactive until foreground() calls ensureActive().
            guard backend.isApplicationActive else {
                updateStatus(.inactive)
                return
            }
            activate()
        case .notDetermined:
            if status == .active {
                backend.stopBackgroundLocation()
            }
            guard desiredActive else {
                authorizationRequested = false
                updateStatus(.inactive)
                return
            }
            if backend.isApplicationActive {
                if allowPrompt, !authorizationRequested {
                    authorizationRequested = true
                    backend.requestWhenInUseAuthorization()
                    logger.info("Requested Watch When-In-Use location authorization for recording continuity")
                }
                updateStatus(authorizationRequested ? .awaitingPermission : .inactive)
            } else {
                // If the user dismissed the prompt with wrist-down/Crown, clear the latch so the
                // next foreground return can cleanly re-prompt instead of wedging in awaitingPermission.
                authorizationRequested = false
                updateStatus(.inactive)
            }
        case .denied, .restricted:
            authorizationRequested = false
            deactivate(newStatus: desiredActive ? .unavailable : .inactive)
            logger.info("Watch continuity location authorization denied or restricted (continuing audio-only)")
        @unknown default:
            authorizationRequested = false
            deactivate(newStatus: desiredActive ? .unavailable : .inactive)
        }
    }

    private func activate() {
        backend.startBackgroundLocation()
        updateStatus(.active)
        logger.info("Watch coarse location context session started (3km)")
    }

    private func deactivate(newStatus: WatchContinuityStatus) {
        backend.stopBackgroundLocation()
        updateStatus(newStatus)
    }

    private func updateStatus(_ newStatus: WatchContinuityStatus) {
        guard status != newStatus else { return }
        status = newStatus
        onUpdate?()
    }

    private func handleAuthorizationChange(_ authorization: CLAuthorizationStatus) {
        reconcileAuthorization(authorization, allowPrompt: false)
    }

    private func handleLocationAnchor(_ anchor: WatchCoarseLocationAnchor) {
        guard desiredActive, status == .active else { return }
        if latestLocationAnchor != anchor {
            latestLocationAnchor = anchor
            onUpdate?()
        }
    }

    private func handleSessionDiagnostic(_ diagnostic: WatchLocationSessionDiagnostic) {
        if diagnostic.authorizationDenied || diagnostic.authorizationDeniedGlobally || diagnostic.authorizationRestricted {
            authorizationRequested = false
            deactivate(newStatus: desiredActive ? .unavailable : .inactive)
            logger.warning("Watch continuity location session unauthorized (global or per-app); continuing audio-only")
            return
        }
        if diagnostic.insufficientlyInUse, status == .active {
            deactivate(newStatus: .inactive)
            logger.warning("Watch continuity location session suspended as insufficientlyInUse; will re-arm in foreground")
        }
    }

    private func handleLocationError(_ error: Error) {
        if let clError = error as? CLError {
            switch clError.code {
            case .denied:
                authorizationRequested = false
                deactivate(newStatus: desiredActive ? .unavailable : .inactive)
                logger.warning("Watch continuity location denied at runtime (continuing audio-only)")
                return
            case .locationUnknown:
                return
            default:
                break
            }
        }
        logger.warning("Watch continuity location transient error (keeping session active): \(error.localizedDescription, privacy: .public)")
    }
}
