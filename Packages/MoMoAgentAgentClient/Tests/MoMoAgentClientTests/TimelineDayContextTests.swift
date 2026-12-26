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
        // sunrise must be ~07:31 PDT (451m) and sunset must be ~19:10 PDT (1150m), NOT shifted ±60m.
        let laTZ = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        var laCalendar = Calendar(identifier: .gregorian)
        laCalendar.timeZone = laTZ
        let dstDay = try XCTUnwrap(SolarCalculator.solarTimes(
            forDayKey: "2026-03-08",
            latitude: 37.77,
            longitude: -122.42,
            timeZone: laTZ
        ))
        let dstSunrise = try XCTUnwrap(dstDay.sunrise)
        let dstSunset = try XCTUnwrap(dstDay.sunset)
        XCTAssertEqual(Double(minutesSinceMidnight(dstSunrise, in: laCalendar)), 451, accuracy: 6)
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
        let workoutStart = Date(timeIntervalSince1970: 1_797_935_400)
        let running = DayWorkoutItem(
            startAt: workoutStart,
            durationMinutes: 40,
            activityType: "running",
            timezoneOffsetSeconds: 28_800
        )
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
                totalMinutes: 45,
                workoutCount: 1,
                workouts: [running]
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
        let exerciseJSON = try XCTUnwrap(jsonObject["exercise"] as? [String: Any])
        let workoutsJSON = try XCTUnwrap(exerciseJSON["workouts"] as? [[String: Any]])
        XCTAssertEqual(workoutsJSON.count, 1)
        XCTAssertEqual(workoutsJSON[0]["activity_type"] as? String, "running")
        XCTAssertEqual(workoutsJSON[0]["duration_minutes"] as? Int, 40)
        XCTAssertEqual(workoutsJSON[0]["timezone_offset_seconds"] as? Int, 28_800)

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .secondsSince1970
        let decoded = try decoder.decode(TimelineDayContext.self, from: data)
        XCTAssertEqual(decoded, original)

        // Workout-only day (even with totalMinutes == 0) is not empty.
        let workoutOnly = TimelineDayContext(
            dayKey: "2026-12-21",
            exercise: DayExerciseSummary(totalMinutes: 0, workoutCount: 1, workouts: [running]),
            updatedAt: updated,
            isFinalized: false
        )
        XCTAssertFalse(workoutOnly.isEmpty)

        // Decoding JSON without `workouts` defaults safely to [] in both snake_case wire and camelCase disk cache.
        let snakeWithoutWorkouts = Data(#"{"total_minutes":15,"workout_count":1}"#.utf8)
        let decodedSnake = try decoder.decode(DayExerciseSummary.self, from: snakeWithoutWorkouts)
        XCTAssertEqual(decodedSnake, DayExerciseSummary(totalMinutes: 15, workoutCount: 1, workouts: []))

        let camelDecoder = JSONDecoder()
        camelDecoder.dateDecodingStrategy = .secondsSince1970
        let camelWithoutWorkouts = Data(#"{"totalMinutes":20,"workoutCount":0}"#.utf8)
        let decodedCamel = try camelDecoder.decode(DayExerciseSummary.self, from: camelWithoutWorkouts)
        XCTAssertEqual(decodedCamel, DayExerciseSummary(totalMinutes: 20, workoutCount: 0, workouts: []))

        // Deterministic tie-breaker when two workouts share an identical timestamp.
        let wA = DayWorkoutItem(startAt: workoutStart, durationMinutes: 30, activityType: "cycling")
        let wB = DayWorkoutItem(startAt: workoutStart, durationMinutes: 20, activityType: "running")
        XCTAssertTrue(DayWorkoutItem.chronologicalOrder(wA, wB))
        XCTAssertFalse(DayWorkoutItem.chronologicalOrder(wB, wA))

        // Activity symbol mapping covers explicit workout types and safe fallback.
        XCTAssertEqual(running.symbolName, "figure.run")
        XCTAssertEqual(DayWorkoutItem(startAt: workoutStart, durationMinutes: 30, activityType: "traditional_strength_training").symbolName, "figure.strengthtraining.traditional")
        XCTAssertEqual(DayWorkoutItem(startAt: workoutStart, durationMinutes: 30, activityType: "functional_strength_training").symbolName, "figure.strengthtraining.functional")
        XCTAssertEqual(DayWorkoutItem(startAt: workoutStart, durationMinutes: 30, activityType: "swimming").symbolName, "figure.pool.swim")
        XCTAssertEqual(DayWorkoutItem(startAt: workoutStart, durationMinutes: 30, activityType: "cycling").symbolName, "figure.outdoor.cycle")
        XCTAssertEqual(DayWorkoutItem(startAt: workoutStart, durationMinutes: 30, activityType: "yoga").symbolName, "figure.yoga")
        XCTAssertEqual(DayWorkoutItem(startAt: workoutStart, durationMinutes: 30, activityType: "badminton").symbolName, "figure.badminton")
        XCTAssertEqual(DayWorkoutItem(startAt: workoutStart, durationMinutes: 30, activityType: "other").symbolName, "figure.run")
        XCTAssertFalse(running.displayTitle.isEmpty)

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

    func testContextEventWindowsAndLegacyPayloadDecoding() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase

        // 1. New Mac payload with events_hash, event_windows, scene, and chapters decodes completely.
        let modernSourceJSON = Data("""
        {
          "id": "lib/sess",
          "revision": "1:5:abc:0",
          "events_hash": "deadbeef01234567",
          "total_characters": 1200,
          "windows": [
            {
              "id": "lib/sess#sp1",
              "source_id": "lib/sess",
              "source_revision": "1:5:abc:0",
              "recorded_at": 1797930000,
              "end_at": 1797937200,
              "offset": 0,
              "end": 1200,
              "total_characters": 1200,
              "scene": "office",
              "chapters": [
                {"at": 1797930000, "title": "需求背景"},
                {"at": 1797933600, "title": "技术架构"}
              ]
            }
          ]
        }
        """.utf8)
        let modernSource = try decoder.decode(ContextSource.self, from: modernSourceJSON)
        XCTAssertEqual(modernSource.eventsHash, "deadbeef01234567")
        XCTAssertEqual(modernSource.windows?.first?.scene, "office")
        XCTAssertEqual(modernSource.windows?.first?.chapters?.map(\.title), ["需求背景", "技术架构"])

        let eventsOnlyJSON = Data("""
        {
          "source_revision": "1:5:abc:0",
          "text": "",
          "offset": 0,
          "end": 0,
          "total_characters": 1200,
          "spans": [],
          "events_hash": "deadbeef01234567",
          "early_hour": 8,
          "event_windows": [
            {
              "start_at": 1797930000,
              "end_at": 1797937200,
              "first_span_id": "11111111-1111-4111-8111-111111111111",
              "last_span_id": "22222222-2222-4222-8222-222222222222",
              "timezone_offset": 28800,
              "scene": "office",
              "chapters": [{"at": 1797930000, "title": "需求背景"}]
            }
          ]
        }
        """.utf8)
        let page = try decoder.decode(SourceTextPage.self, from: eventsOnlyJSON)
        XCTAssertEqual(page.eventsHash, "deadbeef01234567")
        XCTAssertEqual(page.earlyHour, 8)
        XCTAssertEqual(page.eventWindows?.count, 1)
        XCTAssertEqual(page.eventWindows?.first?.scene, "office")
        XCTAssertEqual(page.eventWindows?.first?.chapters?.first?.title, "需求背景")

        // 2. Legacy Mac payload omitting all new fields still decodes cleanly.
        let legacyPageJSON = Data("""
        {
          "source_revision": "1:2:def:0",
          "text": "legacy",
          "offset": 0,
          "end": 6,
          "total_characters": 6,
          "spans": []
        }
        """.utf8)
        let legacyPage = try decoder.decode(SourceTextPage.self, from: legacyPageJSON)
        XCTAssertNil(legacyPage.eventWindows)
        XCTAssertNil(legacyPage.eventsHash)
        XCTAssertNil(legacyPage.earlyHour)
    }

    func testDaySunSummaryOccurredEventsAndMetadata() {
        let sunrise = Date(timeIntervalSince1970: 1_797_893_280) // 06:48
        let sunset = Date(timeIntervalSince1970: 1_797_929_760)  // 16:56
        let fullSun = DaySunSummary(
            sunrise: sunrise,
            sunset: sunset,
            timezoneOffsetSeconds: 28_800,
            source: "weatherkit"
        )

        XCTAssertEqual(DaySunSummary.EventKind.sunrise.symbolName, "sunrise.fill")
        XCTAssertEqual(DaySunSummary.EventKind.sunset.symbolName, "sunset.fill")
        XCTAssertEqual(DaySunSummary.EventKind.sunrise.accessibilityID, "timeline.ambient.sunrise")
        XCTAssertEqual(DaySunSummary.EventKind.sunset.accessibilityID, "timeline.ambient.sunset")
        XCTAssertFalse(DaySunSummary.EventKind.sunrise.displayTitle.isEmpty)
        XCTAssertFalse(DaySunSummary.EventKind.sunset.displayTitle.isEmpty)
        XCTAssertNotEqual(DaySunSummary.EventKind.sunrise.displayTitle, DaySunSummary.EventKind.sunset.displayTitle)
        XCTAssertEqual(fullSun.orderedTimestamps, [sunrise, sunset])

        // Before sunrise: nothing occurred yet.
        let beforeSunrise = sunrise.addingTimeInterval(-60)
        XCTAssertTrue(fullSun.occurredEvents(by: beforeSunrise).isEmpty)

        // At exact sunrise and midday: only sunrise occurred.
        XCTAssertEqual(fullSun.occurredEvents(by: sunrise).map(\.kind), [.sunrise])
        let midday = sunrise.addingTimeInterval(4 * 3600)
        XCTAssertEqual(fullSun.occurredEvents(by: midday).map(\.kind), [.sunrise])

        // At and after sunset: both sunrise and sunset in chronological order.
        XCTAssertEqual(fullSun.occurredEvents(by: sunset).map(\.kind), [.sunrise, .sunset])
        XCTAssertEqual(fullSun.occurredEvents(by: sunset.addingTimeInterval(3600)).map(\.timestamp), [sunrise, sunset])

        // Partial (sunrise-only, sunset-only), high-latitude inverted (sunset < sunrise), identical timestamp tie-breaker, and polar nil/nil.
        let sunriseOnly = DaySunSummary(sunrise: sunrise, sunset: nil, timezoneOffsetSeconds: 28_800, source: "local_noaa")
        XCTAssertEqual(sunriseOnly.occurredEvents(by: sunset).map(\.kind), [.sunrise])
        XCTAssertEqual(sunriseOnly.orderedTimestamps, [sunrise])

        let sunsetOnly = DaySunSummary(sunrise: nil, sunset: sunset, timezoneOffsetSeconds: 28_800, source: "weatherkit")
        XCTAssertEqual(sunsetOnly.occurredEvents(by: sunset).map(\.kind), [.sunset])
        XCTAssertEqual(sunsetOnly.orderedTimestamps, [sunset])

        let earlyMidnightSunset = sunrise.addingTimeInterval(-3 * 3600)
        let invertedSun = DaySunSummary(sunrise: sunrise, sunset: earlyMidnightSunset, timezoneOffsetSeconds: 0, source: "weatherkit")
        XCTAssertEqual(invertedSun.occurredEvents(by: sunset).map(\.kind), [.sunset, .sunrise])
        XCTAssertEqual(invertedSun.orderedTimestamps, [earlyMidnightSunset, sunrise])

        let sameMoment = DaySunSummary(sunrise: sunrise, sunset: sunrise, timezoneOffsetSeconds: 0, source: "local_noaa")
        XCTAssertEqual(sameMoment.occurredEvents(by: sunrise).map(\.kind), [.sunrise, .sunset])

        let polarSun = DaySunSummary(sunrise: nil, sunset: nil, timezoneOffsetSeconds: 0, source: "local_noaa")
        XCTAssertTrue(polarSun.occurredEvents(by: sunset).isEmpty)
        XCTAssertTrue(polarSun.orderedTimestamps.isEmpty)
    }

    private func minutesSinceMidnight(_ date: Date, in calendar: Calendar) -> Int {
        let comps = calendar.dateComponents([.hour, .minute], from: date)
        return (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
    }
}
