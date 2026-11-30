import MapKit
import MoMoAgentClient
import SwiftUI

extension LifeIllustration {
    var coordinate: CLLocationCoordinate2D? {
        guard let latitude, let longitude else { return nil }
        let coordinate = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        return CLLocationCoordinate2DIsValid(coordinate) ? coordinate : nil
    }

    func clock(_ timestamp: Double) -> String {
        var format = Date.FormatStyle().hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)
        format.timeZone = TimeZone(identifier: timezone) ?? .current
        return Date(timeIntervalSince1970: timestamp).formatted(format)
    }

    var stayCaption: String {
        guard let placeStart, let placeEnd else { return clock(windowStart) + "–" + clock(windowEnd) }
        return clock(placeStart) + "–" + clock(placeEnd)
    }
}

struct IllustrationJourneyStop: Identifiable, Equatable {
    let id: String
    let illustrations: [LifeIllustration]

    var primary: LifeIllustration { illustrations[0] }

    var coordinate: CLLocationCoordinate2D? {
        illustrations.lazy.compactMap(\.coordinate).first
    }

    var place: String? {
        illustrations.lazy
            .compactMap { $0.place?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    var startTime: Double {
        illustrations.compactMap(\.placeStart).min() ?? illustrations.map(\.windowStart).min() ?? 0
    }

    var endTime: Double {
        illustrations.compactMap(\.placeEnd).max() ?? illustrations.map(\.windowEnd).max() ?? 0
    }

    var stayCaption: String {
        primary.clock(startTime) + "–" + primary.clock(endTime)
    }

    func contains(id itemID: String) -> Bool {
        illustrations.contains { $0.id == itemID }
    }

    static func group(items: [LifeIllustration]) -> [Self] {
        let sorted = items.sorted { $0.windowStart < $1.windowStart }
        let allWaypoints = sorted.flatMap(\.routePoints).filter { $0.kind == "waypoint" }.sorted { $0.timestamp < $1.timestamp }
        var groups: [[LifeIllustration]] = []

        for item in sorted {
            guard var current = groups.last, let previous = current.last else {
                groups.append([item])
                continue
            }
            if shouldMerge(current: current, previous: previous, next: item, waypoints: allWaypoints) {
                current.append(item)
                groups[groups.count - 1] = current
            } else {
                groups.append([item])
            }
        }
        return groups.map { Self(id: $0[0].id, illustrations: $0) }
    }

    private static func shouldMerge(
        current: [LifeIllustration],
        previous: LifeIllustration,
        next: LifeIllustration,
        waypoints: [LifeIllustrationRoutePoint]
    ) -> Bool {
        if let anchor = current.lazy.compactMap(\.coordinate).first, let candidate = next.coordinate {
            let anchorPoint = MKMapPoint(anchor)
            guard anchorPoint.distance(to: MKMapPoint(candidate)) <= 160 else { return false }
            let gapStart = previous.placeEnd ?? previous.windowEnd
            let gapEnd = next.placeStart ?? next.windowStart
            let wanderedAway = waypoints.contains { point in
                guard point.timestamp >= gapStart, point.timestamp <= gapEnd else { return false }
                let coord = CLLocationCoordinate2D(latitude: point.latitude, longitude: point.longitude)
                return CLLocationCoordinate2DIsValid(coord) && anchorPoint.distance(to: MKMapPoint(coord)) > 400
            }
            return !wanderedAway
        }
        if current.allSatisfy({ $0.coordinate == nil }), next.coordinate == nil {
            let lhs = previous.place?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rhs = next.place?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return !lhs.isEmpty && lhs == rhs
        }
        return false
    }
}

struct IllustrationJourneyLeg: Identifiable {
    let origin: IllustrationJourneyStop
    let destination: IllustrationJourneyStop
    let coordinates: [CLLocationCoordinate2D]
    var id: String { origin.id + "/" + destination.id }
    var timeCaption: String? {
        guard let departure = origin.illustrations.last?.placeEnd,
              let arrival = destination.illustrations.first?.placeStart,
              arrival >= departure else { return nil }
        return origin.primary.clock(departure) + " → " + destination.primary.clock(arrival)
    }

    static func make(items: [LifeIllustration]) -> [Self] {
        make(stops: IllustrationJourneyStop.group(items: items), allItems: items)
    }

    static func make(stops: [IllustrationJourneyStop], allItems: [LifeIllustration]) -> [Self] {
        let located = stops.filter { $0.coordinate != nil }
        let points = allItems.flatMap(\.routePoints).sorted { $0.timestamp < $1.timestamp }
        return zip(located, located.dropFirst()).compactMap { origin, destination in
            guard let from = origin.coordinate, let to = destination.coordinate,
                  MKMapPoint(from).distance(to: MKMapPoint(to)) > 30 else { return nil }
            let start = origin.illustrations.last?.placeEnd ?? origin.endTime
            let end = destination.illustrations.first?.placeStart ?? destination.startTime
            let waypoints = points.filter { $0.kind == "waypoint" && $0.timestamp >= start && $0.timestamp <= end }
            var coordinates = [from]
            for point in waypoints {
                let coordinate = CLLocationCoordinate2D(latitude: point.latitude, longitude: point.longitude)
                if let last = coordinates.last, MKMapPoint(last).distance(to: MKMapPoint(coordinate)) > 30 {
                    coordinates.append(coordinate)
                }
            }
            coordinates.append(to)
            return Self(origin: origin, destination: destination, coordinates: coordinates)
        }
    }
}

struct JourneyMapCommand: Equatable {
    enum Action: Equatable {
        case zoomIn
        case zoomOut
        case revealStop(String)
        case fitAll
    }
    let id: Int
    let action: Action
}

struct JourneyProjection: Equatable {
    var mapLoaded = false
    var mapFailed = false
    var cameraCustomized = false
}

struct JourneyPebble: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.minX + rect.width * 0.12, y: rect.midY))
            path.addCurve(to: CGPoint(x: rect.maxX - 2, y: rect.midY - 2.5),
                control1: CGPoint(x: rect.minX + 3, y: rect.minY - 3.5),
                control2: CGPoint(x: rect.maxX - 2, y: rect.minY))
            path.addCurve(to: CGPoint(x: rect.minX + rect.width * 0.12, y: rect.midY),
                control1: CGPoint(x: rect.maxX + 2.5, y: rect.maxY + 3.5),
                control2: CGPoint(x: rect.minX - 5, y: rect.maxY + 1))
            path.closeSubpath()
        }
    }
}

func journeySmoothedPoints(_ raw: [CGPoint], seed: Int = 0) -> [CGPoint] {
    var deduped: [CGPoint] = []
    for point in raw {
        if let last = deduped.last, hypot(point.x - last.x, point.y - last.y) < 4.0 { continue }
        deduped.append(point)
    }
    guard deduped.count >= 2 else { return deduped }

    var waved: [CGPoint] = [deduped[0]]
    for index in 1..<deduped.count {
        let start = deduped[index - 1], end = deduped[index]
        let dx = end.x - start.x, dy = end.y - start.y
        let dist = hypot(dx, dy)
        if dist > 64 {
            let nx = -dy / dist, ny = dx / dist
            let sign: CGFloat = (seed + index).isMultiple(of: 2) ? 1 : -1
            let amp = min(18, max(7, dist * 0.09)) * sign
            waved.append(CGPoint(x: start.x + dx * 0.34 + nx * amp, y: start.y + dy * 0.34 + ny * amp))
            waved.append(CGPoint(x: start.x + dx * 0.68 - nx * amp * 0.55, y: start.y + dy * 0.68 - ny * amp * 0.55))
        }
        waved.append(end)
    }

    let passes = waved.count <= 8 ? 2 : 1
    var smoothed = waved
    for _ in 0..<passes {
        guard smoothed.count >= 3 else { break }
        var next = [smoothed[0]]
        for index in 0..<(smoothed.count - 1) {
            let a = smoothed[index], b = smoothed[index + 1]
            if index > 0 {
                next.append(CGPoint(x: a.x * 0.75 + b.x * 0.25, y: a.y * 0.75 + b.y * 0.25))
            }
            if index + 1 < smoothed.count - 1 {
                next.append(CGPoint(x: a.x * 0.25 + b.x * 0.75, y: a.y * 0.25 + b.y * 0.75))
            }
        }
        next.append(smoothed[smoothed.count - 1])
        smoothed = next
    }
    return smoothed
}

func journeyCurve(_ raw: [CGPoint], seed: Int = 0) -> Path {
    let points = journeySmoothedPoints(raw, seed: seed)
    return Path { path in
        guard let first = points.first else { return }
        path.move(to: first)
        for index in 1..<points.count {
            let before = points[max(0, index - 2)]
            let start = points[index - 1]
            let end = points[index]
            let after = points[min(points.count - 1, index + 1)]
            let tension: CGFloat = 0.21
            path.addCurve(to: end,
                control1: CGPoint(x: start.x + (end.x - before.x) * tension, y: start.y + (end.y - before.y) * tension),
                control2: CGPoint(x: end.x - (after.x - start.x) * tension, y: end.y - (after.y - start.y) * tension))
        }
    }
}

func journeyRouteSample(_ raw: [CGPoint], seed: Int = 0, fraction: CGFloat) -> (point: CGPoint, angle: CGFloat)? {
    let points = journeySmoothedPoints(raw, seed: seed)
    guard points.count >= 2 else { return nil }
    var lengths: [CGFloat] = [0]
    var total: CGFloat = 0
    for index in 1..<points.count {
        total += hypot(points[index].x - points[index - 1].x, points[index].y - points[index - 1].y)
        lengths.append(total)
    }
    guard total > 1 else { return nil }
    let target = min(max(0.05, fraction), 0.95) * total
    for index in 1..<points.count where lengths[index] >= target {
        let segStart = lengths[index - 1]
        let segLen = max(0.001, lengths[index] - segStart)
        let t = (target - segStart) / segLen
        let a = points[index - 1], b = points[index]
        let point = CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
        return (point, atan2(b.y - a.y, b.x - a.x))
    }
    let a = points[points.count - 2], b = points[points.count - 1]
    return (b, atan2(b.y - a.y, b.x - a.x))
}

func journeyWorldCurvePoints(
    _ coordinates: [CLLocationCoordinate2D],
    isRoadFitted: Bool,
    seed: Int = 0
) -> [MKMapPoint] {
    var deduped: [MKMapPoint] = []
    deduped.reserveCapacity(coordinates.count)
    for coordinate in coordinates where CLLocationCoordinate2DIsValid(coordinate) {
        let point = MKMapPoint(coordinate)
        if let last = deduped.last, hypot(point.x - last.x, point.y - last.y) < 2.0 { continue }
        deduped.append(point)
    }
    guard deduped.count >= 2 else { return deduped }

    if isRoadFitted {
        // Real MKDirections street polylines already trace roads; apply one light corner-smoothing pass
        // without injecting synthetic lateral waves that would drift off streets when zooming.
        guard deduped.count >= 3 else { return deduped }
        var smoothed: [MKMapPoint] = [deduped[0]]
        smoothed.reserveCapacity(deduped.count * 2)
        for index in 0..<(deduped.count - 1) {
            let a = deduped[index], b = deduped[index + 1]
            if index > 0 {
                smoothed.append(MKMapPoint(x: a.x * 0.85 + b.x * 0.15, y: a.y * 0.85 + b.y * 0.15))
            }
            if index + 1 < deduped.count - 1 {
                smoothed.append(MKMapPoint(x: a.x * 0.15 + b.x * 0.85, y: a.y * 0.15 + b.y * 0.85))
            }
        }
        smoothed.append(deduped[deduped.count - 1])
        return smoothed
    }

    var waved: [MKMapPoint] = [deduped[0]]
    for index in 1..<deduped.count {
        let start = deduped[index - 1], end = deduped[index]
        let dx = end.x - start.x, dy = end.y - start.y
        let dist = hypot(dx, dy)
        if dist > 120 {
            let nx = -dy / dist, ny = dx / dist
            let sign: Double = (seed + index).isMultiple(of: 2) ? 1 : -1
            let amp = dist * 0.085 * sign
            waved.append(MKMapPoint(x: start.x + dx * 0.34 + nx * amp, y: start.y + dy * 0.34 + ny * amp))
            waved.append(MKMapPoint(x: start.x + dx * 0.68 - nx * amp * 0.55, y: start.y + dy * 0.68 - ny * amp * 0.55))
        }
        waved.append(end)
    }

    var control = waved
    for _ in 0..<(waved.count <= 8 ? 2 : 1) {
        guard control.count >= 3 else { break }
        var next = [control[0]]
        for index in 0..<(control.count - 1) {
            let a = control[index], b = control[index + 1]
            if index > 0 {
                next.append(MKMapPoint(x: a.x * 0.75 + b.x * 0.25, y: a.y * 0.75 + b.y * 0.25))
            }
            if index + 1 < control.count - 1 {
                next.append(MKMapPoint(x: a.x * 0.25 + b.x * 0.75, y: a.y * 0.25 + b.y * 0.75))
            }
        }
        next.append(control[control.count - 1])
        control = next
    }

    // Sample Catmull-Rom cubic segments into dense world-space vertices for crisp MKOverlayRenderer strokes.
    var dense: [MKMapPoint] = [control[0]]
    let tension = 0.21
    let subdivisions = 8
    for index in 1..<control.count {
        let before = control[max(0, index - 2)]
        let start = control[index - 1]
        let end = control[index]
        let after = control[min(control.count - 1, index + 1)]
        let c1 = MKMapPoint(x: start.x + (end.x - before.x) * tension, y: start.y + (end.y - before.y) * tension)
        let c2 = MKMapPoint(x: end.x - (after.x - start.x) * tension, y: end.y - (after.y - start.y) * tension)
        for step in 1...subdivisions {
            let t = Double(step) / Double(subdivisions)
            let u = 1.0 - t
            let x = u * u * u * start.x + 3 * u * u * t * c1.x + 3 * u * t * t * c2.x + t * t * t * end.x
            let y = u * u * u * start.y + 3 * u * u * t * c1.y + 3 * u * t * t * c2.y + t * t * t * end.y
            dense.append(MKMapPoint(x: x, y: y))
        }
    }
    return dense
}

func journeyWorldRouteSample(_ points: [MKMapPoint], fraction: Double) -> (point: MKMapPoint, angle: Double)? {
    guard points.count >= 2 else { return nil }
    var lengths: [Double] = [0]
    lengths.reserveCapacity(points.count)
    var total = 0.0
    for index in 1..<points.count {
        total += hypot(points[index].x - points[index - 1].x, points[index].y - points[index - 1].y)
        lengths.append(total)
    }
    guard total > 1 else { return nil }
    let target = min(max(0.05, fraction), 0.95) * total
    for index in 1..<points.count where lengths[index] >= target {
        let segStart = lengths[index - 1]
        let segLen = max(0.001, lengths[index] - segStart)
        let t = (target - segStart) / segLen
        let a = points[index - 1], b = points[index]
        let point = MKMapPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
        return (point, atan2(b.y - a.y, b.x - a.x))
    }
    let a = points[points.count - 2], b = points[points.count - 1]
    return (b, atan2(b.y - a.y, b.x - a.x))
}
