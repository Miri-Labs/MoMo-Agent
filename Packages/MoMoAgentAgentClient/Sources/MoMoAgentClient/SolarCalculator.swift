import Foundation

/// Pure-Foundation NOAA sunrise/sunset calculation used as an offline, zero-quota fallback
/// when WeatherKit is unavailable (offline, Personal Team local build, or quota exhaustion).
public struct SolarTimes: Equatable, Sendable {
    public let sunrise: Date?
    public let sunset: Date?

    public init(sunrise: Date?, sunset: Date?) {
        self.sunrise = sunrise
        self.sunset = sunset
    }
}

public enum SolarCalculator {
    /// Computes sunrise and sunset for a `"YYYY-MM-DD"` calendar day at the given coordinates.
    public static func solarTimes(
        forDayKey dayKey: String,
        latitude: Double,
        longitude: Double,
        timeZone: TimeZone
    ) -> SolarTimes? {
        let parts = dayKey.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return solarTimes(
            year: parts[0],
            month: parts[1],
            day: parts[2],
            latitude: latitude,
            longitude: longitude,
            timeZone: timeZone
        )
    }

    /// Computes official sunrise and sunset (solar zenith 90.833°, accounting for atmospheric refraction).
    /// Returns `SolarTimes(sunrise: nil, sunset: nil)` for polar day/night without NaN.
    public static func solarTimes(
        year: Int,
        month: Int,
        day: Int,
        latitude: Double,
        longitude: Double,
        timeZone: TimeZone
    ) -> SolarTimes? {
        guard latitude.isFinite, (-90.0...90.0).contains(latitude),
              longitude.isFinite, (-180.0...180.0).contains(longitude) else {
            return nil
        }

        var utcCalendar = Calendar(identifier: .gregorian)
        utcCalendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        var utcComps = DateComponents()
        utcComps.year = year
        utcComps.month = month
        utcComps.day = day
        utcComps.hour = 0
        utcComps.minute = 0
        utcComps.second = 0
        guard utcComps.isValidDate(in: utcCalendar),
              let utcMidnight = utcCalendar.date(from: utcComps) else { return nil }

        var localCalendar = Calendar(identifier: .gregorian)
        localCalendar.timeZone = timeZone
        var noonComps = DateComponents()
        noonComps.year = year
        noonComps.month = month
        noonComps.day = day
        noonComps.hour = 12
        guard let localNoon = localCalendar.date(from: noonComps) else { return nil }

        let julianDay = (localNoon.timeIntervalSince1970 / 86_400.0) + 2_440_587.5
        let jc = (julianDay - 2_451_545.0) / 36_525.0

        let geomMeanLongSunDeg = normalizedDegrees(280.46646 + jc * (36_000.76983 + jc * 0.0003032))
        let geomMeanAnomSunDeg = 357.52911 + jc * (35_999.05029 - 0.0001537 * jc)
        let eccentEarthOrbit = 0.016708634 - jc * (0.000042037 + 0.0000001267 * jc)

        let anomRad = radians(geomMeanAnomSunDeg)
        let sunEqOfCtr =
            sin(anomRad) * (1.914602 - jc * (0.004817 + 0.000014 * jc))
            + sin(2.0 * anomRad) * (0.019993 - 0.000101 * jc)
            + sin(3.0 * anomRad) * 0.000289

        let sunTrueLongDeg = geomMeanLongSunDeg + sunEqOfCtr
        let omegaDeg = 125.04 - 1934.136 * jc
        let sunAppLongDeg = sunTrueLongDeg - 0.00569 - 0.00478 * sin(radians(omegaDeg))

        let meanObliqEclipticDeg =
            23.0 + (26.0 + (21.448 - jc * (46.815 + jc * (0.00059 - jc * 0.001813))) / 60.0) / 60.0
        let obliqCorrDeg = meanObliqEclipticDeg + 0.00256 * cos(radians(omegaDeg))

        let declRad = asin(sin(radians(obliqCorrDeg)) * sin(radians(sunAppLongDeg)))
        let varY = pow(tan(radians(obliqCorrDeg / 2.0)), 2.0)

        let l0Rad = radians(geomMeanLongSunDeg)
        let eqOfTimeMinutes = 4.0 * degrees(
            varY * sin(2.0 * l0Rad)
            - 2.0 * eccentEarthOrbit * sin(anomRad)
            + 4.0 * eccentEarthOrbit * varY * sin(anomRad) * cos(2.0 * l0Rad)
            - 0.5 * varY * varY * sin(4.0 * l0Rad)
            - 1.25 * eccentEarthOrbit * eccentEarthOrbit * sin(2.0 * anomRad)
        )

        let latRad = radians(latitude)
        let zenithRad = radians(90.833)
        let cosHA = (cos(zenithRad) / (cos(latRad) * cos(declRad))) - tan(latRad) * tan(declRad)
        guard cosHA.isFinite, (-1.0...1.0).contains(cosHA) else {
            return SolarTimes(sunrise: nil, sunset: nil)
        }

        let haDeg = degrees(acos(cosHA))
        // Compute directly in UTC minutes from 00:00 UTC of (year, month, day) so DST spring-forward/fall-back
        // transitions on local midnight never shift sunrise or sunset by ±1 hour.
        let solarNoonUTCMinutes = 720.0 - 4.0 * longitude - eqOfTimeMinutes
        let sunriseUTCMinutes = solarNoonUTCMinutes - haDeg * 4.0
        let sunsetUTCMinutes = solarNoonUTCMinutes + haDeg * 4.0

        let sunriseDate = utcMidnight.addingTimeInterval(sunriseUTCMinutes * 60.0)
        let sunsetDate = utcMidnight.addingTimeInterval(sunsetUTCMinutes * 60.0)
        return SolarTimes(sunrise: sunriseDate, sunset: sunsetDate)
    }

    private static func radians(_ deg: Double) -> Double { deg * .pi / 180.0 }
    private static func degrees(_ rad: Double) -> Double { rad * 180.0 / .pi }
    private static func normalizedDegrees(_ deg: Double) -> Double {
        let m = deg.truncatingRemainder(dividingBy: 360.0)
        return m < 0 ? m + 360.0 : m
    }
}
