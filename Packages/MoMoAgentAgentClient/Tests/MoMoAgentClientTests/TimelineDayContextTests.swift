import Foundation
import XCTest
@testable import MoMoAgentClient

final class TimelineDayContextTests: XCTestCase {
    func testSolarCalculatorComputesShanghaiSolsticeSunsetWithinTolerance() throws {
        var calendar = Calendar(identifier: .gregorian)
        let shanghaiTZ = try XCTUnwrap(TimeZone(secondsFromGMT: 8 * 3600))
        calendar.timeZone = shanghaiTZ

        let winter = try XCTUnwrap(SolarCalculator.solarTimes(
            forDayKey: "2026-12-21",
            latitude: 31.23,
            longitude: 121.47,
            timeZone: shanghaiTZ
        ))
        let winterSunrise = try XCTUnwrap(winter.sunrise)
        let winterSunset = try XCTUnwrap(winter.sunset)
        let winterSunriseMins = minutesSinceMidnight(winterSunrise, in: calendar)
        let winterSunsetMins = minutesSinceMidnight(winterSunset, in: calendar)
        // NOAA Shanghai Dec 21: sunrise ~06:48 (408m), sunset ~16:56 (1016m).
        XCTAssertEqual(Double(winterSunriseMins), 408, accuracy: 6)
        XCTAssertEqual(Double(winterSunsetMins), 1016, accuracy: 6)

        let summer = try XCTUnwrap(SolarCalculator.solarTimes(
            forDayKey: "2026-06-21",
            latitude: 31.23,
            longitude: 121.47,
            timeZone: shanghaiTZ
        ))
        let summerSunrise = try XCTUnwrap(summer.sunrise)
        let summerSunset = try XCTUnwrap(summer.sunset)
        let summerSunriseMins = minutesSinceMidnight(summerSunrise, in: calendar)
        let summerSunsetMins = minutesSinceMidnight(summerSunset, in: calendar)
        // NOAA Shanghai Jun 21: sunrise ~04:50 (290m), sunset ~19:01 (1141m).
        XCTAssertEqual(Double(summerSunriseMins), 290, accuracy: 6)
        XCTAssertEqual(Double(summerSunsetMins), 1141, accuracy: 6)
    }

    func testSolarCalculatorHandlesSanFranciscoAndPolarAndInvalidInputs() throws {
        var sfCalendar = Calendar(identifier: .gregorian)
        let pdt = try XCTUnwrap(TimeZone(secondsFromGMT: -7 * 3600))
        sfCalendar.timeZone = pdt
        let sf = try XCTUnwrap(SolarCalculator.solarTimes(
            year: 2026,
            month: 3,
            day: 20,
            latitude: 37.77,
            longitude: -122.42,
            timeZone: pdt
        ))
        let sfSunset = try XCTUnwrap(sf.sunset)
        // NOAA San Francisco Mar 20 (PDT): sunset ~19:21 (1161m).
        XCTAssertEqual(Double(minutesSinceMidnight(sfSunset, in: sfCalendar)), 1161, accuracy: 6)

        // Polar midnight sun in Svalbard on Jun 21: no sunrise or sunset, no NaN crash.
        let utc = TimeZone(secondsFromGMT: 0)!
        let arctic = try XCTUnwrap(SolarCalculator.solarTimes(
            year: 2026,
            month: 6,
            day: 21,
            latitude: 78.22,
            longitude: 15.63,
            timeZone: utc
        ))
        XCTAssertNil(arctic.sunrise)
        XCTAssertNil(arctic.sunset)

        // DST spring-forward transition day in America/Los_Angeles (2026-03-08):
        // sunset must be ~19:10 PDT (1150m), NOT shifted +60m to 20:10 PDT.
        let laTZ = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        var laCalendar = Calendar(identifier: .gregorian)
        laCalendar.timeZone = laTZ
        let dstDay = try XCTUnwrap(SolarCalculator.solarTimes(
            forDayKey: "2026-03-08",
            latitude: 37.77,
            longitude: -122.42,
            timeZone: laTZ
        ))
        let dstSunset = try XCTUnwrap(dstDay.sunset)
        XCTAssertEqual(Double(minutesSinceMidnight(dstSunset, in: laCalendar)), 1150, accuracy: 6)

        // Invalid coordinates and non-existent calendar dates return nil safely.
        XCTAssertNil(SolarCalculator.solarTimes(year: 2026, month: 6, day: 21, latitude: 95, longitude: 121, timeZone: utc))
        XCTAssertNil(SolarCalculator.solarTimes(year: 2026, month: 6, day: 21, latitude: .nan, longitude: 121, timeZone: utc))
        XCTAssertNil(SolarCalculator.solarTimes(year: 2026, month: 6, day: 21, latitude: 31, longitude: 190, timeZone: utc))
        XCTAssertNil(SolarCalculator.solarTimes(forDayKey: "bad-key", latitude: 31, longitude: 121, timeZone: utc))
        XCTAssertNil(SolarCalculator.solarTimes(forDayKey: "2026-02-31", latitude: 31, longitude: 121, timeZone: utc))
    }

    func testTimelineDayContextCodableRoundTripAndWeatherPresentation() throws {
        let updated = Date(timeIntervalSince1970: 1_797_931_200)
        let sunrise = Date(timeIntervalSince1970: 1_797_893_280)
        let sunset = Date(timeIntervalSince1970: 1_797_929_760)
        let original = TimelineDayContext(
            dayKey: "2026-12-20",
            weather: DayWeatherSummary(
                symbolName: "cloud.snow.fill",
                conditionCode: "snow",
                highCelsius: 5,
                lowCelsius: 1
            ),
            sun: DaySunSummary(
                sunrise: sunrise,
                sunset: sunset,
                timezoneOffsetSeconds: 28_800,
                source: "weatherkit"
            ),
            exercise: DayExerciseSummary(
                totalMinutes: 15,
                workoutCount: 1
            ),
            updatedAt: updated,
            isFinalized: true
        )

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .secondsSince1970
        let data = try encoder.encode(original)

        let jsonObject = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(jsonObject["day_key"] as? String, "2026-12-20")
        XCTAssertEqual(jsonObject["is_finalized"] as? Bool, true)

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .secondsSince1970
        let decoded = try decoder.decode(TimelineDayContext.self, from: data)
        XCTAssertEqual(decoded, original)

        XCTAssertEqual(original.weather?.accentTone, .sky)
        XCTAssertEqual(
            DayWeatherSummary(symbolName: "sun.max.fill", conditionCode: "clear", highCelsius: 24, lowCelsius: 15).accentTone,
            .amber
        )
        XCTAssertEqual(
            DayWeatherSummary(symbolName: "cloud.fill", conditionCode: "cloudy", highCelsius: 18, lowCelsius: 11).accentTone,
            .neutral
        )
    }

    private func minutesSinceMidnight(_ date: Date, in calendar: Calendar) -> Int {
        let comps = calendar.dateComponents([.hour, .minute], from: date)
        return (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
    }
}
