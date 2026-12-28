import CoreLocation
import CoreMotion
import CryptoKit
import EventKit
import Foundation
import MoMoAgentClient

/// EventKit is read-only here. Visits use the system's low-power arrival/departure service.
@MainActor final class PhoneSourcesReader: NSObject, PhoneSourcesReading, CLLocationManagerDelegate {
    var onChange: (() -> Void)?
    var onKindsChanged: ((Set<PhoneSourceKind>) -> Void)?
    private let events = EKEventStore()
    private let location = CLLocationManager()
    private let geocoder = CLGeocoder()
    private let motion = CMMotionActivityManager()
    private nonisolated let eventKitQueue = DispatchQueue(label: "com.momoagent.phone-sources.eventkit", qos: .utility)
    private nonisolated let motionQueue: OperationQueue = {
        let q = OperationQueue(); q.name = "com.momoagent.phone-sources.motion"
        q.maxConcurrentOperationCount = 1; q.qualityOfService = .utility; return q
    }()
    private nonisolated let visitsDiskQueue = DispatchQueue(label: "com.momoagent.phone-sources.visits-disk", qos: .utility)
    private let file: URL
    private var visits: [PhoneSourceSnapshot.Record] = []
    private var enabled = false
    private var monitoringActive = false
    private var lastLocationRequestAt: Date?
    private var locationFailed = false
    private var visitAccessWaiter: CheckedContinuation<Void, Error>?
    private static let alwaysPromptedKey = "momo.location.didRequestAlwaysAuthorization"
    enum ReadError: Error { case denied, unavailable, tooManyRecords }

    private struct RawMotionSample: Sendable { let start: Double; let kind, confidence: String; let confidenceRank: Int }

    init(directory: URL) throws {
        file = directory.appendingPathComponent("phone-visits.json")
        if FileManager.default.fileExists(atPath: file.path) {
            visits = try JSONDecoder().decode([PhoneSourceSnapshot.Record].self, from: Data(contentsOf: file))
        }
        super.init()
        location.delegate = self
        NotificationCenter.default.addObserver(self, selector: #selector(eventsChanged), name: .EKEventStoreChanged, object: events)
    }

    private func notifyChanged(_ kinds: Set<PhoneSourceKind>) {
        if let onKindsChanged { onKindsChanged(kinds) } else { onChange?() }
    }
    @objc nonisolated private func eventsChanged() { Task { @MainActor [weak self] in self?.notifyChanged([.calendar, .reminders]) } }

    func canPromptAuthorization(_ kind: PhoneSourceKind) -> Bool {
        switch kind {
        case .visits: location.authorizationStatus == .notDetermined
        case .calendar: EKEventStore.authorizationStatus(for: .event) == .notDetermined
        case .reminders: EKEventStore.authorizationStatus(for: .reminder) == .notDetermined
        case .motion: CMMotionActivityManager.isActivityAvailable() && CMMotionActivityManager.authorizationStatus() == .notDetermined
        }
    }

    func authorization(_ kind: PhoneSourceKind) -> String {
        switch kind {
        case .visits:
            if locationFailed { return "temporarily_unavailable" }
            switch location.authorizationStatus {
            case .authorizedAlways: return "enabled"
            case .authorizedWhenInUse: return "foreground_only"
            default: return "needs_permission"
            }
        case .calendar: return EKEventStore.authorizationStatus(for: .event) == .fullAccess ? "enabled" : "needs_permission"
        case .reminders: return EKEventStore.authorizationStatus(for: .reminder) == .fullAccess ? "enabled" : "needs_permission"
        case .motion:
            guard CMMotionActivityManager.isActivityAvailable() else { return "unavailable" }
            return CMMotionActivityManager.authorizationStatus() == .authorized ? "enabled" : "needs_permission"
        }
    }

    func authorize(_ kind: PhoneSourceKind) async throws {
        switch kind {
        case .calendar: guard try await events.requestFullAccessToEvents() else { throw ReadError.denied }
        case .reminders: guard try await events.requestFullAccessToReminders() else { throw ReadError.denied }
        case .visits:
            locationFailed = false
            switch location.authorizationStatus {
            case .notDetermined:
                try await withCheckedThrowingContinuation { c in visitAccessWaiter = c; location.requestWhenInUseAuthorization() }
            case .authorizedWhenInUse, .authorizedAlways: break
            default: throw ReadError.denied
            }
        case .motion:
            guard CMMotionActivityManager.isActivityAvailable() else { throw ReadError.unavailable }
            let status = CMMotionActivityManager.authorizationStatus()
            if status == .denied || status == .restricted { throw ReadError.denied }
            let now = Date()
            nonisolated(unsafe) let manager = motion
            _ = try await Self.runMotionQuery(using: manager, queue: motionQueue, from: now.addingTimeInterval(-86400), to: now) { $0.map(Self.rawMotionSample) }
            guard CMMotionActivityManager.authorizationStatus() == .authorized else { throw ReadError.denied }
        }
    }

    func canPromptBackgroundVisits() -> Bool {
        location.authorizationStatus == .authorizedWhenInUse && !UserDefaults.standard.bool(forKey: Self.alwaysPromptedKey)
    }
    func requestBackgroundVisits() {
        guard enabled && location.authorizationStatus == .authorizedWhenInUse else { return }
        UserDefaults.standard.set(true, forKey: Self.alwaysPromptedKey)
        location.requestAlwaysAuthorization()
    }

    private func stopLocationMonitoring() {
        monitoringActive = false
        location.stopMonitoringVisits()
        location.stopMonitoringSignificantLocationChanges()
    }

    func setVisitsEnabled(_ value: Bool) throws {
        enabled = value
        if enabled { locationFailed = false; updateMonitoring() }
        else { stopLocationMonitoring(); lastLocationRequestAt = nil; geocoder.cancelGeocode(); visits = []; try saveVisits() }
    }

    func foregroundVisitsIfEnabled() { guard enabled else { return }; locationFailed = false; updateMonitoring() }

    func bestVisitCoordinate(forDayKey dayKey: String, calendar: Calendar) -> (latitude: Double, longitude: Double)? {
        guard enabled, ["enabled", "foreground_only"].contains(authorization(.visits)), !visits.isEmpty else { return nil }
        let parts = dayKey.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3, let dayStartDate = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])),
              let dayEndDate = calendar.date(byAdding: .day, value: 1, to: dayStartDate) else { return nil }
        let dayStart = dayStartDate.timeIntervalSince1970, dayEnd = dayEndDate.timeIntervalSince1970, dayMid = (dayStart + dayEnd) * 0.5

        let located = visits.compactMap { r -> (record: PhoneSourceSnapshot.Record, lat: Double, lon: Double, start: Double, end: Double)? in
            guard let lat = r.latitude, let lon = r.longitude, lat.isFinite, lon.isFinite,
                  (-90.0...90.0).contains(lat), (-180.0...180.0).contains(lon), let start = r.start ?? r.end else { return nil }
            return (r, lat, lon, start, max(start, r.end ?? start))
        }
        guard !located.isEmpty else { return nil }

        if let best = located.filter({ $0.end >= dayStart && $0.start < dayEnd }).max(by: { lhs, rhs in
            let lV = lhs.record.sourceName == "CoreLocation visits", rV = rhs.record.sourceName == "CoreLocation visits"
            if lV != rV { return !lV && rV }
            let lOv = max(0, min(lhs.end, dayEnd) - max(lhs.start, dayStart)), rOv = max(0, min(rhs.end, dayEnd) - max(rhs.start, dayStart))
            return lOv != rOv ? lOv < rOv : lhs.start < rhs.start
        }) { return (best.lat, best.lon) }

        return located.compactMap { item -> (lat: Double, lon: Double, delta: Double)? in
            let delta = abs((item.start + item.end) * 0.5 - dayMid)
            return delta <= 3 * 86_400 ? (item.lat, item.lon, delta) : nil
        }.min(by: { $0.delta < $1.delta }).map { ($0.lat, $0.lon) }
    }

    private func isNearbyRecent(sourceName: String, lat: Double, lon: Double, timestamp: TimeInterval, maxMeters: Double, maxSeconds: Double) -> Bool {
        guard let prior = visits.filter({ $0.sourceName == sourceName }).max(by: { ($0.start ?? 0) < ($1.start ?? 0) }),
              let pTime = prior.start, let pLat = prior.latitude, let pLon = prior.longitude else { return false }
        return CLLocation(latitude: lat, longitude: lon).distance(from: CLLocation(latitude: pLat, longitude: pLon)) < maxMeters && abs(timestamp - pTime) < maxSeconds
    }

    func recordWatchLocationAnchor(latitude: Double, longitude: Double, accuracy: Double, sampledAt: TimeInterval) {
        guard enabled, latitude.isFinite, (-90.0...90.0).contains(latitude), longitude.isFinite, (-180.0...180.0).contains(longitude),
              accuracy.isFinite, (0.0...10_000.0).contains(accuracy), sampledAt.isFinite, sampledAt > 0 else { return }
        let sourceName = "Watch coarse_location"
        if isNearbyRecent(sourceName: sourceName, lat: latitude, lon: longitude, timestamp: sampledAt, maxMeters: 500, maxSeconds: 600) { return }
        let id = Self.digest("watch:\(latitude):\(longitude):\(sampledAt)")
        guard !visits.contains(where: { $0.id == id }) else { return }
        let record = PhoneSourceSnapshot.Record(id: id, title: nil, sourceName: sourceName, start: sampledAt, end: sampledAt,
                                                latitude: latitude, longitude: longitude, accuracy: accuracy)
        visits.append(record); pruneVisits()
        do { try saveVisits() } catch { locationFailed = true }
        notifyChanged([.visits])
        Task { @MainActor [weak self] in await self?.enrichVisit(record) }
    }

    private func updateMonitoring() {
        if enabled && ["enabled", "foreground_only"].contains(authorization(.visits)) {
            if !monitoringActive {
                monitoringActive = true; location.startMonitoringVisits()
                if CLLocationManager.significantLocationChangeMonitoringAvailable() { location.startMonitoringSignificantLocationChanges() }
            }
            let now = Date(), latestStart = visits.compactMap(\.start).max() ?? 0
            let needsFresh = visits.isEmpty || now.timeIntervalSince1970 - latestStart > 1800
            let cooled = lastLocationRequestAt.map { now.timeIntervalSince($0) > 1800 } ?? true
            if needsFresh && cooled { lastLocationRequestAt = now; location.requestLocation() }
        } else { stopLocationMonitoring() }
    }

    private nonisolated static func validateAndSort(_ records: [PhoneSourceSnapshot.Record]) throws -> [PhoneSourceSnapshot.Record] {
        guard records.count <= 2000, records.allSatisfy({ ($0.title?.utf8.count ?? 0) <= 8192 && $0.sourceName.utf8.count <= 1024 }) else {
            throw ReadError.tooManyRecords
        }
        return records.sorted { ($0.start ?? 0, $0.id) < ($1.start ?? 0, $1.id) }
    }

    func read(_ kind: PhoneSourceKind, from: Date, to: Date) async throws -> [PhoneSourceSnapshot.Record] {
        guard ["enabled", "foreground_only"].contains(authorization(kind)) else { throw ReadError.denied }
        switch kind {
        case .visits:
            if pruneVisits() { try saveVisits() }
            let minTime = from.timeIntervalSince1970, maxTime = to.timeIntervalSince1970 + 250
            var seenIDs = Set<String>()
            let values = visits.filter { r in
                guard seenIDs.insert(r.id).inserted else { return false }
                let latest = max(r.start ?? 0, r.end ?? 0)
                return latest >= minTime && latest <= maxTime
            }
            return try Self.validateAndSort(values)
        case .calendar:
            nonisolated(unsafe) let store = events
            let values = try await Self.queryCalendarRecords(using: store, queue: eventKitQueue, from: from, to: to)
            try Task.checkCancellation(); guard authorization(kind) == "enabled" else { throw ReadError.denied }
            return values
        case .reminders:
            nonisolated(unsafe) let store = events
            let result = try await Self.queryRemindersRecords(using: store)
            try Task.checkCancellation(); guard authorization(kind) == "enabled" else { throw ReadError.denied }
            guard let result else { throw ReadError.unavailable }
            return result
        case .motion:
            guard CMMotionActivityManager.isActivityAvailable() else { throw ReadError.unavailable }
            guard CMMotionActivityManager.authorizationStatus() == .authorized else { throw ReadError.denied }
            nonisolated(unsafe) let manager = motion
            let values = try await Self.queryMergedMotionRecords(using: manager, queue: motionQueue, from: max(from, to.addingTimeInterval(-86400)), to: to)
            try Task.checkCancellation(); guard authorization(.motion) == "enabled" else { throw ReadError.denied }
            return values
        }
    }

    private nonisolated static func queryCalendarRecords(using store: EKEventStore, queue: DispatchQueue, from start: Date, to end: Date) async throws -> [PhoneSourceSnapshot.Record] {
        nonisolated(unsafe) let unsafeStore = store
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                let predicate = unsafeStore.predicateForEvents(withStart: start, end: end, calendars: nil)
                let records = unsafeStore.events(matching: predicate).map { e in
                    PhoneSourceSnapshot.Record(id: Self.digest(e.calendarItemIdentifier + ":" + String(e.startDate.timeIntervalSince1970)),
                                               title: e.title ?? "", sourceName: e.calendar.title,
                                               start: e.startDate.timeIntervalSince1970, end: e.endDate.timeIntervalSince1970, allDay: e.isAllDay)
                }
                do { continuation.resume(returning: try Self.validateAndSort(records)) } catch { continuation.resume(throwing: error) }
            }
        }
    }

    private nonisolated static func queryRemindersRecords(using store: EKEventStore) async throws -> [PhoneSourceSnapshot.Record]? {
        nonisolated(unsafe) let unsafeStore = store
        let predicate = unsafeStore.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
        return try await withCheckedThrowingContinuation { continuation in
            unsafeStore.fetchReminders(matching: predicate) { reminders in
                guard let reminders else { continuation.resume(returning: nil); return }
                do { continuation.resume(returning: try Self.validateAndSort(reminders.map(Self.reminderRecord))) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    nonisolated static func queryMergedMotionRecords(using motion: CMMotionActivityManager, queue: OperationQueue, from start: Date, to end: Date) async throws -> [PhoneSourceSnapshot.Record] {
        let ws = start.timeIntervalSince1970, we = end.timeIntervalSince1970
        let merged = try await runMotionQuery(using: motion, queue: queue, from: start, to: end) {
            Self.mergeMotionSamples($0.map(Self.rawMotionSample), windowStart: ws, windowEnd: we)
        }
        return try Self.validateAndSort(merged)
    }

    nonisolated static func runMotionQuery<Result: Sendable>(
        using motion: CMMotionActivityManager, queue: OperationQueue, from start: Date, to end: Date,
        transform: @escaping @Sendable ([CMMotionActivity]) -> Result
    ) async throws -> Result {
        nonisolated(unsafe) let unsafeMotion = motion
        return try await withCheckedThrowingContinuation { continuation in
            unsafeMotion.queryActivityStarting(from: start, to: end, to: queue) { activities, error in
                if let error {
                    let ns = error as NSError
                    continuation.resume(throwing: (ns.domain == CMErrorDomain && ns.code == Int(CMErrorMotionActivityNotAuthorized.rawValue)) ? ReadError.denied : error)
                    return
                }
                continuation.resume(returning: transform(activities ?? []))
            }
        }
    }

    private nonisolated static func rawMotionSample(_ activity: CMMotionActivity) -> RawMotionSample {
        let kind = activity.automotive ? "automotive" : activity.cycling ? "cycling" : activity.running ? "running"
            : activity.walking ? "walking" : activity.stationary ? "stationary" : "unknown"
        let (conf, rank): (String, Int) = switch activity.confidence {
        case .high: ("high", 2); case .medium: ("medium", 1); default: ("low", 0)
        }
        return RawMotionSample(start: activity.startDate.timeIntervalSince1970, kind: kind, confidence: conf, confidenceRank: rank)
    }

    private nonisolated static func mergeMotionSamples(_ samples: [RawMotionSample], windowStart: Double, windowEnd: Double) -> [PhoneSourceSnapshot.Record] {
        guard !samples.isEmpty, windowEnd > windowStart else { return [] }
        let sorted = samples.filter { $0.start.isFinite }.sorted { $0.start < $1.start }
        guard !sorted.isEmpty else { return [] }

        struct Segment { var kind: String; var start, end: Double; var confDur: [String: Double] }
        var segments: [Segment] = []
        for i in sorted.indices {
            let cur = sorted[i], rawEnd = i + 1 < sorted.count ? sorted[i + 1].start : windowEnd
            let s = max(windowStart, cur.start), e = min(windowEnd, rawEnd)
            guard e > s else { continue }
            let dur = e - s
            if (cur.confidenceRank == 0 || cur.kind == "unknown") && dur < 45 {
                if !segments.isEmpty { segments[segments.count - 1].end = max(segments[segments.count - 1].end, e) }
                continue
            }
            if var last = segments.last, last.kind == cur.kind, s - last.end <= 60 {
                last.end = max(last.end, e); last.confDur[cur.confidence, default: 0] += dur; segments[segments.count - 1] = last
            } else {
                segments.append(Segment(kind: cur.kind, start: s, end: e, confDur: [cur.confidence: dur]))
            }
        }
        if segments.count > 180 { segments = Array(segments.suffix(180)) }

        var usedIDs = Set<String>()
        return segments.map { seg in
            let hi = seg.confDur["high", default: 0], med = seg.confDur["medium", default: 0], lo = seg.confDur["low", default: 0]
            let conf = (hi >= med && hi >= lo && hi > 0) ? "high" : ((med >= lo && med > 0) ? "medium" : "low")
            var sec = Int(seg.start), cid = "motion-\(sec)-\(seg.kind)"
            while !usedIDs.insert(cid).inserted { sec += 1; cid = "motion-\(sec)-\(seg.kind)" }
            return PhoneSourceSnapshot.Record(id: cid, title: seg.kind, sourceName: "CoreMotion confidence:\(conf)", start: seg.start, end: seg.end)
        }
    }

    private nonisolated static func reminderRecord(_ r: EKReminder) -> PhoneSourceSnapshot.Record {
        let due = r.dueDateComponents.flatMap { ($0.calendar ?? Calendar.current).date(from: $0)?.timeIntervalSince1970 }
        return .init(id: digest(r.calendarItemIdentifier), title: r.title ?? "", sourceName: r.calendar.title,
                     start: due, allDay: r.dueDateComponents.map { $0.hour == nil })
    }
    private nonisolated static func digest(_ value: String) -> String { SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined() }
    private func saveVisits() throws { Self.writeVisits(visits, to: file, on: visitsDiskQueue) }

    private nonisolated static func writeVisits(_ snapshot: [PhoneSourceSnapshot.Record], to destination: URL, on queue: DispatchQueue) {
        queue.async { if let data = try? JSONEncoder().encode(snapshot) { try? AtomicFileIO.writeProtected(data, to: destination) } }
    }

    @discardableResult
    private func pruneVisits() -> Bool {
        let before = visits.count, cutoff = Date.now.addingTimeInterval(-7 * 86400).timeIntervalSince1970
        visits.removeAll { ($0.end ?? $0.start ?? 0) < cutoff }
        visits.sort { ($0.start ?? $0.end ?? 0) < ($1.start ?? $1.end ?? 0) }
        var excess = max(0, visits.count - 1800)
        visits.removeAll { guard excess > 0, $0.sourceName == "CoreLocation significant_change" else { return false }; excess -= 1; return true }
        if visits.count > 1800 { visits.removeFirst(visits.count - 1800) }
        return visits.count != before
    }

    private func enrichVisit(_ record: PhoneSourceSnapshot.Record) async {
        guard enabled, !geocoder.isGeocoding, let lat = record.latitude, let lon = record.longitude else { return }
        do {
            let places = try await geocoder.reverseGeocodeLocation(CLLocation(latitude: lat, longitude: lon))
            guard enabled, let idx = visits.firstIndex(where: { $0.id == record.id }), let place = places.first else { return }
            let name = Self.formatVisitPlace(place)
            guard !name.isEmpty, visits[idx].title != name else { return }
            visits[idx].title = name; try saveVisits(); notifyChanged([.visits])
        } catch {}
    }

    private nonisolated static func formatVisitPlace(_ place: CLPlacemark) -> String {
        let aoi = place.areasOfInterest?.first?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sub = place.subLocality?.trimmingCharacters(in: .whitespacesAndNewlines)
        let loc = place.locality?.trimmingCharacters(in: .whitespacesAndNewlines)
        let admin = place.administrativeArea?.trimmingCharacters(in: .whitespacesAndNewlines)
        func withSub(_ base: String) -> String { (sub.map { !$0.isEmpty && !base.contains($0) } == true) ? "\(sub!) · \(base)" : base }
        if let aoi, !aoi.isEmpty { return withSub(aoi) }
        if var raw = place.name?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            for prefix in [admin, loc].compactMap({ $0 }) where !prefix.isEmpty && raw.count > prefix.count && raw.hasPrefix(prefix) {
                raw.removeFirst(prefix.count)
            }
            raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !raw.isEmpty { return withSub(raw) }
        }
        return [loc, sub, place.thoroughfare].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            locationFailed = false
            if location.authorizationStatus != .notDetermined, let waiter = visitAccessWaiter {
                visitAccessWaiter = nil
                if ["enabled", "foreground_only"].contains(authorization(.visits)) { waiter.resume() } else { waiter.resume(throwing: ReadError.denied) }
            }
            if authorization(.visits) == "needs_permission" {
                geocoder.cancelGeocode(); visits = []
                do { try saveVisits() } catch { locationFailed = true }
            }
            updateMonitoring(); notifyChanged([.visits])
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didVisit visit: CLVisit) {
        let lat = visit.coordinate.latitude, lon = visit.coordinate.longitude, acc = visit.horizontalAccuracy
        let arr = visit.arrivalDate == .distantPast ? nil : visit.arrivalDate.timeIntervalSince1970
        let dep = visit.departureDate == .distantFuture ? nil : visit.departureDate.timeIntervalSince1970
        Task { @MainActor [weak self] in
            guard let self, enabled, [.authorizedAlways, .authorizedWhenInUse].contains(location.authorizationStatus),
                  (-90...90).contains(lat), (-180...180).contains(lon), acc.isFinite, acc >= 0, arr != nil || dep != nil else { return }
            locationFailed = false
            let id = Self.digest("\(lat):\(lon):\(arr ?? dep!)")
            let existingTitle = visits.first(where: { $0.id == id })?.title
            let record = PhoneSourceSnapshot.Record(id: id, title: existingTitle, sourceName: "CoreLocation visits",
                                                    start: arr, end: dep, latitude: lat, longitude: lon, accuracy: acc)
            visits.removeAll { $0.id == id }; visits.append(record); pruneVisits()
            do { try saveVisits() } catch { locationFailed = true }
            notifyChanged([.visits])
            if existingTitle == nil { await enrichVisit(record) }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let records = locations.compactMap { fix -> PhoneSourceSnapshot.Record? in
            let lat = fix.coordinate.latitude, lon = fix.coordinate.longitude, ts = fix.timestamp.timeIntervalSince1970
            guard CLLocationCoordinate2DIsValid(fix.coordinate), lat.isFinite, lon.isFinite, ts.isFinite,
                  fix.horizontalAccuracy.isFinite, (0...500).contains(fix.horizontalAccuracy) else { return nil }
            return .init(id: Self.digest("sig:\(lat):\(lon):\(ts)"), title: nil, sourceName: "CoreLocation significant_change",
                         start: ts, end: ts, latitude: lat, longitude: lon, accuracy: fix.horizontalAccuracy)
        }.sorted { ($0.start ?? 0) < ($1.start ?? 0) }
        Task { @MainActor [weak self] in
            guard let self, enabled, !records.isEmpty, [.authorizedAlways, .authorizedWhenInUse].contains(location.authorizationStatus) else { return }
            locationFailed = false
            var didAppend = false
            for record in records {
                guard let lat = record.latitude, let lon = record.longitude, let ts = record.start else { continue }
                if isNearbyRecent(sourceName: "CoreLocation significant_change", lat: lat, lon: lon, timestamp: ts, maxMeters: 150, maxSeconds: 300) { continue }
                visits.append(record); didAppend = true
            }
            guard didAppend else { return }
            pruneVisits()
            do { try saveVisits() } catch { locationFailed = true }
            notifyChanged([.visits])
            if let newest = visits.last, newest.title == nil { await enrichVisit(newest) }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if let clError = error as? CLError, clError.code == .denied {
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.stopLocationMonitoring(); self.notifyChanged([.visits])
            }
        }
    }
}
