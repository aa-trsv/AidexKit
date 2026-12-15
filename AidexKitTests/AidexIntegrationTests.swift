@testable import AidexKit
import XCTest

final class AidexIntegrationTests: XCTestCase {
    func testTimestampAcceptanceNeverReplacesHistoryWithNow() {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        XCTAssertFalse(AidexReadingPolicy.accepts(timestamp: now.addingTimeInterval(601), now: now))
        XCTAssertFalse(AidexReadingPolicy.accepts(timestamp: Date(timeIntervalSince1970: 0), now: now))
        let historical = now.addingTimeInterval(-3600)
        XCTAssertTrue(AidexReadingPolicy.accepts(timestamp: historical, now: now))
        XCTAssertEqual(historical.timeIntervalSince1970, 1_789_996_400)
    }

    func testWarmupUsesBothSessionAgeAndMeasurementOffset() {
        XCTAssertFalse(AidexReadingPolicy.finishedWarmup(offsetMinutes: nil, sessionAge: 3600))
        XCTAssertFalse(AidexReadingPolicy.finishedWarmup(offsetMinutes: 60, sessionAge: nil))
        XCTAssertFalse(AidexReadingPolicy.finishedWarmup(offsetMinutes: 61, sessionAge: 3599))
        XCTAssertFalse(AidexReadingPolicy.finishedWarmup(offsetMinutes: 59, sessionAge: 7200))
        XCTAssertTrue(AidexReadingPolicy.finishedWarmup(offsetMinutes: 60, sessionAge: 3600))
    }

    func testUnknownSessionStartCannotGenerateFreshGlucoseTimestamp() {
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        XCTAssertNil(AidexReadingPolicy.timestamp(startTimeMs: 0, offsetMinutes: 2, now: now))
        XCTAssertNil(AidexReadingPolicy.timestamp(startTimeMs: 1_790_000_000_000, offsetMinutes: -1, now: now))
        XCTAssertNil(AidexReadingPolicy.timestamp(startTimeMs: 1_790_000_000_000, offsetMinutes: 11, now: now))
        XCTAssertEqual(
            AidexReadingPolicy.timestamp(startTimeMs: 1_789_999_000_000, offsetMinutes: 2, now: now),
            Date(timeIntervalSince1970: 1_789_999_120)
        )
    }

    func testHeartbeatCannotPublishSensorNameAsBluetoothUUID() {
        XCTAssertNil(AidexReadingPolicy.heartbeatIdentifier("AiDEX123456"))
        XCTAssertNil(AidexReadingPolicy.heartbeatIdentifier(nil))
        let uuid = "E9F7A234-6366-4FB4-ACB8-DF3B092D6E72"
        XCTAssertEqual(AidexReadingPolicy.heartbeatIdentifier(uuid.lowercased()), uuid)
    }

    func testF003LengthsCRCScalingAndSentinel() throws {
        var payload = Data(repeating: 0, count: 15)
        payload[0] = 0xD2
        payload[4] = 2
        payload[6] = 200
        let valid = CRC16.append(payload)
        XCTAssertTrue(AidexParser.validateFrameCRC(valid))
        let parsed = try XCTUnwrap(AidexParser.parseDataFrame(valid))
        XCTAssertTrue(parsed.isValid)
        XCTAssertEqual(parsed.glucoseMgDl, 100)
        XCTAssertEqual(parsed.timeOffsetMinutes, 2)
        var corrupt = valid
        corrupt[6] ^= 1
        XCTAssertFalse(AidexParser.validateFrameCRC(corrupt))
        XCTAssertNil(AidexParser.parseDataFrame(Data(valid.prefix(16))))
        XCTAssertNil(AidexParser.parseDataFrame(valid + Data([0])))
        payload[6] = 0xFF
        payload[7] = 0x03
        XCTAssertFalse(try XCTUnwrap(AidexParser.parseDataFrame(CRC16.append(payload))).isValid)
    }

    func testF003CapturedMinuteOffset() throws {
        // Captured frame from JugglucoNG's AiDexParserDataFrameTests, including its original CRC.
        let data = Data([0x01, 0x00, 0x02, 0x00, 0x2B, 0x00, 0x3F, 0x84, 0x4F, 0x03, 0x86, 0x0B, 0x43, 0x02, 0x00, 0x7D, 0xCE])
        XCTAssertTrue(AidexParser.validateFrameCRC(data))
        let frame = try XCTUnwrap(AidexParser.parseDataFrame(data))
        XCTAssertEqual(frame.timeOffsetMinutes, 43)
        XCTAssertEqual(frame.glucoseMgDl, 63)
    }

    func testF003OffsetDrivesTimestampAndWarmup() throws {
        let startMs: Int64 = 1_790_000_000_000
        for minutes in [59, 60, 75, 255, 256, 2285] {
            var payload = Data([0x01, 0x91, 0x02, 0x37, 0, 0, 100, 0, 0, 0, 0, 0, 0, 0, 0])
            payload[4] = UInt8(minutes & 0xFF)
            payload[5] = UInt8(minutes >> 8)
            let frame = try XCTUnwrap(AidexParser.parseDataFrame(CRC16.append(payload)))
            XCTAssertEqual(frame.timeOffsetMinutes, minutes)
            let age = TimeInterval(minutes * 60)
            let now = Date(timeIntervalSince1970: Double(startMs) / 1000 + age)
            XCTAssertEqual(AidexReadingPolicy.timestamp(startTimeMs: startMs, offsetMinutes: frame.timeOffsetMinutes, now: now), now)
            XCTAssertEqual(AidexReadingPolicy.finishedWarmup(offsetMinutes: frame.timeOffsetMinutes, sessionAge: age), minutes >= 60)
        }
    }

    func testRangeUsesScaledMgDlWhileSentinelUsesRawValue() throws {
        let cases: [(UInt8, Int, Float, Bool)] = [
            (0xD2, 40, 20, true), (0xD2, 39, 19.5, false),
            (0xD2, 600, 300, true), (0xD2, 1000, 500, true),
            (0xD2, 1001, 500.5, false), (0xD2, 1023, 511.5, false),
            (0xA1, 20, 20, true), (0xA1, 500, 500, true), (0xA1, 501, 501, false)
        ]
        for (opcode, raw, expected, valid) in cases {
            var payload = Data(repeating: 0, count: 15)
            payload[0] = opcode
            payload[6] = UInt8(raw & 0xFF)
            payload[7] = UInt8(raw >> 8)
            let frame = try XCTUnwrap(AidexParser.parseDataFrame(CRC16.append(payload)))
            XCTAssertEqual(frame.glucoseMgDl, expected, "opcode=\(opcode) raw=\(raw)")
            XCTAssertEqual(frame.isValid, valid, "opcode=\(opcode) raw=\(raw)")
        }
    }

    @MainActor func testWarmupIsOneHourFromExistingSessionStart() {
        XCTAssertEqual(ConstantsAidex.warmupMinutes, 60)
        XCTAssertEqual(AidexSensor.warmupDurationSeconds, 3600)
        XCTAssertEqual(AidexTimeout.warmupDurationSec, 3600)
        for model in ["AiDex X", "LinX", "LumiFlex"] { XCTAssertTrue(ConstantsAidex.matchesModelDescription(model)) }
        XCTAssertFalse(ConstantsAidex.matchesModelDescription("Ottai/Syai"))
    }
}
