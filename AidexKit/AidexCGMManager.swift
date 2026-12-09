import CoreBluetooth
import Foundation
import HealthKit
import LoopKit
import os.log

public final class AidexCGMManager: CGMManager {
    // MARK: - Pluggable / CGMManager identity

    public static let pluginIdentifier = "AidexCGMManager"

    public static let localizedTitle = NSLocalizedString(
        "AiDEX / LinX / LumiFlex",
        comment: "Title for the AiDEX CGMManager option"
    )

    public var localizedTitle: String {
        AidexCGMManager.localizedTitle
    }

    public var appURL: URL? { nil }

    public func initializationComplete(for _: [Pluggable]) {}

    // MARK: - CGMManager

    public let delegate = WeakSynchronizedDelegate<CGMManagerDelegate>()

    public var delegateQueue: DispatchQueue! {
        get { delegate.queue }
        set { delegate.queue = newValue }
    }

    public var cgmManagerDelegate: CGMManagerDelegate? {
        get { delegate.delegate }
        set { delegate.delegate = newValue }
    }

    /// The BLE link keeps the app alive, like the other direct CGM drivers.
    public let providesBLEHeartbeat = true

    public var managedDataInterval: TimeInterval? { nil }

    /// iAPS uploads glucose itself (Nightscout); Loop's remote-data upload stays off.
    public let shouldSyncToRemoteService = false

    public static var healthKitStorageDelay: TimeInterval { 0 }

    public var cgmManagerStatus: CGMManagerStatus {
        CGMManagerStatus(hasValidSensorSession: hasValidSensorSession, lastCommunicationDate: lastReadingDate, device: device)
    }

    public var glucoseDisplay: GlucoseDisplayable? {
        stateQueue.sync {
            guard latestReadingValue != nil else { return nil }
            return AidexGlucoseDisplayable(isStateValid: !sensorExpired, trendType: latestTrend, isLocal: true)
        }
    }

    public var isOnboarded: Bool { sensorSerial != nil }

    public func fetchNewDataIfNeeded(_ completion: @escaping (CGMReadingResult) -> Void) {
        // Push model: readings arrive over BLE notifications. Nothing to poll.
        delegateQueue.async { completion(.noData) }
    }

    // MARK: - state (persisted via rawState)

    private enum StateKey {
        static let serial = "serial"
        static let peripheralUUID = "peripheralUUID"
        static let sessionStart = "sessionStart"
        static let wearDays = "wearDays"
        static let lastActivationMs = "lastActivationMs"
    }

    /// Advertised name / serial of the sensor (e.g. "AiDEX123456" or a LinX/LumiFlex name).
    /// nil until onboarding picks a sensor.
    public private(set) var sensorSerial: String?

    /// CoreBluetooth identifier of the connected sensor, used for direct retrieval on restart.
    public private(set) var peripheralUUID: UUID?

    /// Activation time of the running sensor session, as reported by the sensor.
    public private(set) var sessionStartDate: Date?

    /// Rated sensor lifetime in days, reported by the sensor (startup info / snapshot).
    public private(set) var wearDays: Int = 0

    /// Timestamp (ms) of the last SET_NEW_SENSOR / reset, used as a fallback start time when
    /// the sensor keeps reporting a stale factory start time after CLEAR_STORAGE.
    private var lastActivationMs: Int64 = 0

    private var latestReadingValue: AidexGlucosePoint?

    private var latestTrend: GlucoseTrend?

    /// Readings accepted this run, newest first, for trend calculation (about 20 minutes).
    private var recentReadings: [AidexGlucosePoint] = []

    /// Battery as last reported by the sensor.
    public private(set) var batteryMillivolts: Int = 0

    /// Cached calibration value (mg/dL) to send after the next glucose reading arrives.
    /// AidexSensor.calibrateSensor requires a valid currentOffsetMinutes, which is only
    /// available after the first F003 glucose notification.
    private var pendingCalibrationMgDl: Int?

    /// Result of the last calibration attempt, for the settings UI.
    public private(set) var lastCalibrationResult: (success: Bool, message: String)?

    private var hasValidSensorSession: Bool {
        sensorSerial != nil && sessionStartDate != nil && !sensorExpired
    }

    private var device: HKDevice? {
        guard let sensorSerial = sensorSerial else { return nil }
        return HKDevice(
            name: "AiDEX",
            manufacturer: "MicroTech Medical",
            model: modelName.isEmpty ? "AiDEX CGM" : modelName,
            hardwareVersion: hardwareVersion.isEmpty ? nil : hardwareVersion,
            firmwareVersion: firmwareVersion.isEmpty ? nil : firmwareVersion,
            softwareVersion: nil,
            localIdentifier: sensorSerial,
            udiDeviceIdentifier: nil
        )
    }

    // MARK: - driver

    private var sensor: AidexSensor?

    /// Lightweight advertisement scanner used during onboarding (never connects, never pairs).
    private var scanner: AidexDeviceScanner?

    private let log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryCGMAidex)

    /// mg/dL. Built the long way because LoopKit has an internal `HKUnit.milligramsPerDeciliter`
    /// extension that shadows HealthKit's accessor in this module.
    private let milligramsPerDeciliterUnit = HKUnit.gramUnit(with: .milli).unitDivided(by: .literUnit(with: .deci))

    /// State touches happen on this queue; delegate calls go to delegateQueue.
    private let stateQueue = DispatchQueue(label: "ru.artpancreas.AidexKit.manager", qos: .userInitiated)

    // MARK: - init

    public init() {
        delegate.queue = DispatchQueue(label: "ru.artpancreas.AidexKit.delegate", qos: .unspecified)
    }

    public required convenience init?(rawState: RawStateValue) {
        self.init()
        guard let serial = rawState[StateKey.serial] as? String else {
            // No sensor selected yet — a fresh, not-onboarded manager.
            return
        }
        sensorSerial = serial
        if let uuidString = rawState[StateKey.peripheralUUID] as? String {
            peripheralUUID = UUID(uuidString: uuidString)
        }
        sessionStartDate = rawState[StateKey.sessionStart] as? Date
        wearDays = rawState[StateKey.wearDays] as? Int ?? 0
        if let activation = rawState[StateKey.lastActivationMs] as? Int64 {
            lastActivationMs = activation
        } else if let activation = rawState[StateKey.lastActivationMs] as? Int {
            lastActivationMs = Int64(activation)
        }
        startSensorConnection()
    }

    public var rawState: RawStateValue {
        stateQueue.sync {
            var raw: RawStateValue = [:]
            raw[StateKey.serial] = sensorSerial
            raw[StateKey.peripheralUUID] = peripheralUUID?.uuidString
            raw[StateKey.sessionStart] = sessionStartDate
            raw[StateKey.wearDays] = wearDays
            raw[StateKey.lastActivationMs] = lastActivationMs
            return raw
        }
    }

    // MARK: - connection control (used by the setup / settings UI)

    /// True while CoreBluetooth holds the link to the sensor.
    public private(set) var isConnected = false
    public private(set) var isVendorPaired = false

    /// Current CoreBluetooth power state, for the setup UI.
    public private(set) var bluetoothState: CBManagerState = .unknown

    /// True while the onboarding advertisement scan is active.
    public private(set) var isScanning = false

    /// Sensors found by the latest onboarding scan, strongest signal first.
    public private(set) var discoveredDevices: [DiscoveredAidexSensor] = []

    /// Human-readable driver status (e.g. "Pairing required — accept dialog").
    public private(set) var statusMessage = ""

    /// Firmware version reported by the sensor.
    public private(set) var firmwareVersion = ""

    /// Hardware version reported by the sensor.
    public private(set) var hardwareVersion = ""

    /// Model name reported by the sensor.
    public private(set) var modelName = ""

    /// True once the sensor reported it has expired; it will never stream again.
    public private(set) var sensorExpired = false

    /// Starts scanning for nearby AiDEX/LinX/LumiFlex sensors without connecting.
    /// Results arrive via `onStateDidChange` (see `discoveredDevices`).
    public func startScanForDevices() {
        stateQueue.sync {
            guard scanner == nil else { return }
            discoveredDevices = []
            isScanning = true
            let scanner = AidexDeviceScanner { [weak self] devices in
                guard let self = self else { return }
                self.stateQueue.sync {
                    self.scanner = nil
                    self.isScanning = false
                    self.discoveredDevices = devices
                }
                DispatchQueue.main.async { self.onStateDidChange?() }
            }
            self.scanner = scanner
            scanner.start(timeout: 10)
        }
        DispatchQueue.main.async { self.onStateDidChange?() }
    }

    /// Stops the onboarding scan without connecting.
    public func stopScanForDevices() {
        let scanner: AidexDeviceScanner? = stateQueue.sync {
            let s = self.scanner
            self.scanner = nil
            isScanning = false
            return s
        }
        scanner?.cancel()
        DispatchQueue.main.async { self.onStateDidChange?() }
    }

    /// Hands the chosen sensor to the manager and starts the Bluetooth connection.
    /// Called by the setup flow once the sensor is picked.
    public func connect(to discovered: DiscoveredAidexSensor) {
        stateQueue.sync {
            stopScanLocked()
            let uuid = discovered.peripheral.identifier
            if sensorSerial != discovered.name || (peripheralUUID != nil && peripheralUUID != uuid) {
                clearSelectedSensorState()
            }
            sensorSerial = discovered.name
            peripheralUUID = uuid
            startSensorConnectionLocked()
        }
        notifyStateSaved()
        notifyStatusObservers()
    }

    /// Reconnects to the onboarded sensor (settings UI "reconnect" or app start).
    public func startSensorConnection() {
        stateQueue.sync { startSensorConnectionLocked() }
    }

    /// "Start sensor" — activates a new sensor session through the protocol (SET_NEW_SENSOR 0x20).
    public func startSensor() {
        stateQueue.sync {
            guard isConnected, isVendorPaired, sessionStartDate == nil, !sensorExpired else { return }
            sensor?.startNewSensor()
        }
    }

    public func resetSensor() {
        stateQueue.sync {
            guard isConnected, isVendorPaired else { return }
            sensor?.resetSensor()
        }
    }

    public func unpairSensor() {
        stateQueue.sync {
            guard isConnected, isVendorPaired else { return }
            sensor?.unpairSensor()
        }
    }

    /// Sends a calibration value (mg/dL) to the sensor (SET_CALIBRATION 0x25).
    /// Requires a completed key exchange and at least one glucose reading; otherwise the
    /// value is queued and flushed when the next reading arrives.
    public func calibrate(glucoseMgDl: Int) {
        guard (20 ... 500).contains(glucoseMgDl) else { return }
        stateQueue.sync {
            guard let sensor = sensor else { return }
            if sensor.isVendorPaired, sensor.currentOffsetMinutes > 0 {
                sensor.calibrateSensor(glucoseMgDl: glucoseMgDl)
            } else {
                pendingCalibrationMgDl = glucoseMgDl
            }
        }
        trace(
            "AidexCGM: calibrate requested %{public}d mg/dL",
            log: log,
            category: ConstantsLog.categoryCGMAidex,
            type: .info,
            glucoseMgDl
        )
    }

    /// True while a calibration value waits for key exchange / the first reading.
    public var hasPendingCalibration: Bool {
        stateQueue.sync { pendingCalibrationMgDl != nil }
    }

    /// Date of the newest accepted reading this run.
    public var lastReadingDate: Date? {
        stateQueue.sync { latestReadingValue?.timestamp }
    }

    /// The newest accepted glucose value in mg/dL, if any.
    public var latestGlucoseMgdl: Double? {
        stateQueue.sync { latestReadingValue.map { Double($0.glucoseMgDl) } }
    }

    /// Expected end of the sensor session (start + sensor-rated lifetime), if both are known.
    public var sessionExpiresAt: Date? {
        guard let start = sessionStartDate, wearDays > 0 else { return nil }
        return start.addingTimeInterval(TimeInterval(wearDays) * 24 * 3600)
    }

    /// Sensor age, with the persisted-activation fallback for stale factory start times.
    public var sensorAge: TimeInterval? {
        stateQueue.sync {
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            let effectiveStartMs: Int64
            if let start = sessionStartDate, wearDays > 0 {
                let startMs = Int64(start.timeIntervalSince1970 * 1000)
                let maxAllowedAgeMs = Int64(wearDays + 1) * 86_400_000
                if nowMs - startMs > maxAllowedAgeMs, lastActivationMs > 0 {
                    effectiveStartMs = lastActivationMs
                } else {
                    effectiveStartMs = startMs
                }
            } else if let start = sessionStartDate {
                effectiveStartMs = Int64(start.timeIntervalSince1970 * 1000)
            } else {
                return nil
            }
            return TimeInterval(max(0, nowMs - effectiveStartMs) / 1000)
        }
    }

    /// True while the session is younger than the sensor warm-up (60 min per the LinX manual).
    public var isWarmingUp: Bool {
        guard let age = sensorAge else { return false }
        return age < ConstantsAidex.warmupMinutes * 60
    }

    /// Sensor lifetime remaining in whole hours, if known.
    public var sensorRemainingHours: Int? {
        guard let expires = sessionExpiresAt else { return nil }
        return max(0, Int(expires.timeIntervalSinceNow / 3600))
    }

    /// Called on the main queue whenever visible state changes (for the settings UI).
    public var onStateDidChange: (() -> Void)?

    /// Stops the driver and forgets the sensor. LoopKit deletion goes through `delete(completion:)`.
    public func delete(completion: @escaping () -> Void) {
        let s: AidexSensor? = stateQueue.sync {
            let s = sensor
            sensor = nil
            stopScanLocked()
            sensorSerial = nil
            peripheralUUID = nil
            clearSelectedSensorState()
            return s
        }
        s?.delegate = nil
        s?.disconnect()
        delegateQueue.async {
            self.cgmManagerDelegate?.cgmManagerDidUpdateState(self)
            self.cgmManagerDelegate?.cgmManagerWantsDeletion(self)
            completion()
        }
    }

    // MARK: - private

    private func clearSelectedSensorState() {
        sessionStartDate = nil
        wearDays = 0
        lastActivationMs = 0
        sensorExpired = false
        latestReadingValue = nil
        latestTrend = nil
        recentReadings = []
        pendingCalibrationMgDl = nil
        lastCalibrationResult = nil
        batteryMillivolts = 0
        firmwareVersion = ""
        hardwareVersion = ""
        modelName = ""
        statusMessage = ""
        isConnected = false
        isVendorPaired = false
    }

    /// Must be called on stateQueue.
    private func stopScanLocked() {
        scanner?.cancel()
        scanner = nil
        isScanning = false
    }

    /// Must be called on stateQueue.
    private func startSensorConnectionLocked() {
        guard let serial = sensorSerial else { return }
        isConnected = false
        isVendorPaired = false
        sensor?.delegate = nil
        sensor?.disconnect()

        let config = AidexSensorConfig(deviceName: serial, peripheralIdentifier: peripheralUUID, scanOnly: false)
        let s = AidexSensor(config: config)
        s.delegate = self
        sensor = s
        s.connect()
        trace(
            "AidexCGM: sensor connection started for %{public}@",
            log: log,
            category: ConstantsLog.categoryCGMAidex,
            type: .info,
            serial
        )
    }

    private func notifyStateSaved() {
        delegateQueue.async {
            self.cgmManagerDelegate?.cgmManagerDidUpdateState(self)
        }
    }

    private func notifyStatusObservers() {
        delegateQueue.async {
            self.cgmManagerDelegate?.cgmManager(self, didUpdate: self.cgmManagerStatus)
        }
        DispatchQueue.main.async {
            self.onStateDidChange?()
        }
    }

    // MARK: - trend

    /// GlucoseTrend from the newest reading against the one about 5 minutes back.
    /// Must be called on stateQueue.
    private func trend(for newest: AidexGlucosePoint) -> GlucoseTrend? {
        guard let reference = recentReadings.first(where: {
            newest.timestamp.timeIntervalSince($0.timestamp) >= 4 * 60
        }) else { return nil }
        let minutes = newest.timestamp.timeIntervalSince(reference.timestamp) / 60
        guard minutes > 0 else { return nil }
        let perMinute = (newest.glucoseMgDl - reference.glucoseMgDl) / Float(minutes)
        switch perMinute {
        case ..<(-2): return .downDown
        case -2 ..< -1: return .down
        case 2...: return .upUp
        case 1 ..< 2: return .up
        default: return .flat
        }
    }

    /// Must be called on stateQueue. Returns samples oldest-first.
    private func recordReading(_ point: AidexGlucosePoint) -> NewGlucoseSample {
        let trend = self.trend(for: point)
        recentReadings.insert(point, at: 0)
        recentReadings = recentReadings.filter { reading in
            guard let first = recentReadings.first else { return false }
            return first.timestamp.timeIntervalSince(reading.timestamp) < 20 * 60
        }
        latestReadingValue = point
        latestTrend = trend
        return makeSample(point, trend: trend)
    }

    /// Must be called on stateQueue.
    private func makeSample(_ point: AidexGlucosePoint, trend: GlucoseTrend?) -> NewGlucoseSample {
        NewGlucoseSample(
            date: point.timestamp,
            quantity: HKQuantity(unit: milligramsPerDeciliterUnit, doubleValue: Double(point.glucoseMgDl)),
            condition: nil,
            trend: trend,
            trendRate: nil,
            isDisplayOnly: false,
            wasUserEntered: false,
            syncIdentifier: "\(sensorSerial ?? "aidex")-\(Int(point.timestamp.timeIntervalSince1970))",
            device: device
        )
    }

    // MARK: - CustomDebugStringConvertible

    public var debugDescription: String {
        stateQueue.sync {
            """
            ## AidexCGMManager
            sensorSerial: \(sensorSerial ?? "nil")
            peripheralUUID: \(peripheralUUID?.uuidString ?? "nil")
            sessionStartDate: \(String(describing: sessionStartDate))
            wearDays: \(wearDays)
            latestReading: \(String(describing: latestReadingValue))
            isConnected: \(isConnected)
            providesBLEHeartbeat: \(providesBLEHeartbeat)
            """
        }
    }
}

// MARK: - AidexDriverDelegate

extension AidexCGMManager: AidexDriverDelegate {
    public func aidexDidConnect(_ sensor: AidexSensor) {
        stateQueue.sync {
            isConnected = true
            sensorExpired = sensor.sensorExpired
            if let identifier = sensor.peripheral?.identifier {
                peripheralUUID = identifier
            }
            // Refresh cached telemetry from the live driver.
            if !sensor.firmwareVersion.isEmpty { firmwareVersion = sensor.firmwareVersion }
            if !sensor.hardwareVersion.isEmpty { hardwareVersion = sensor.hardwareVersion }
            if !sensor.modelName.isEmpty { modelName = sensor.modelName }
            if sensor.wearDays > 0 { wearDays = sensor.wearDays }
            if sensor.sensorStartTimeMs > 0 {
                sessionStartDate = Date(timeIntervalSince1970: TimeInterval(sensor.sensorStartTimeMs) / 1000)
            }
            batteryMillivolts = sensor.batteryMV
        }
        notifyStateSaved()
        notifyStatusObservers()
    }

    public func aidex(_ driver: AidexSensor, bluetoothStateDidChange state: CBManagerState) {
        stateQueue.sync {
            guard sensor === driver else { return }
            bluetoothState = state
            if state != .poweredOn {
                isConnected = false
                isVendorPaired = false
            }
        }
        notifyStatusObservers()
    }

    public func aidexDidDisconnect(_: AidexSensor, reason _: String) {
        stateQueue.sync {
            isConnected = false
            isVendorPaired = false
        }
        notifyStatusObservers()
    }

    public func aidexNeedsPairing(_: AidexSensor) {
        stateQueue.sync { statusMessage = "Pairing required — accept dialog" }
        DispatchQueue.main.async { self.onStateDidChange?() }
    }

    public func aidex(_ sensor: AidexSensor, didReceive glucose: AidexGlucosePoint) {
        // Flush any pending calibration now that the driver has a valid offset.
        let pending: Int? = stateQueue.sync {
            if let pending = pendingCalibrationMgDl, sensor.isVendorPaired, sensor.currentOffsetMinutes > 0 {
                pendingCalibrationMgDl = nil
                return pending
            }
            return nil
        }
        if let pending = pending {
            trace(
                "AidexCGM: flushing pending calibration %{public}d mg/dL",
                log: log,
                category: ConstantsLog.categoryCGMAidex,
                type: .info,
                pending
            )
            sensor.calibrateSensor(glucoseMgDl: pending)
        }

        // Guard against timestamps more than 10 minutes in the future.
        guard AidexReadingPolicy.accepts(timestamp: glucose.timestamp, now: Date()),
              AidexReadingPolicy.finishedWarmup(offsetMinutes: glucose.timeOffsetMinutes, sessionAge: sensorAge)
        else { return }
        // Glucose outside the protocol's valid range (sentinel etc.) is dropped by the driver
        // already, but keep the hard limits as a second line of defense.
        guard (AidexFrame.minValidGlucose ... AidexFrame.maxValidGlucose).contains(Int(glucose.glucoseMgDl)) else { return }

        let sample = stateQueue.sync { recordReading(glucose) }
        delegateQueue.async {
            self.cgmManagerDelegate?.cgmManager(self, hasNew: .newData([sample]))
            self.cgmManagerDelegate?.cgmManager(self, didUpdate: self.cgmManagerStatus)
        }
        DispatchQueue.main.async {
            self.onStateDidChange?()
        }
    }

    public func aidex(_: AidexSensor, didUpdateState state: SensorSnapshot) {
        var changed = false
        stateQueue.sync {
            if state.startTimeMs > 0 {
                let start = Date(timeIntervalSince1970: TimeInterval(state.startTimeMs) / 1000)
                if sessionStartDate != start {
                    sessionStartDate = start
                    changed = true
                }
            }
            if state.officialEndMs > state.startTimeMs, state.startTimeMs > 0 {
                let days = Int((state.officialEndMs - state.startTimeMs) / 86_400_000)
                if days > 0, days != wearDays {
                    wearDays = days
                    changed = true
                }
            }
            if state.batteryMillivolts > 0, state.batteryMillivolts != batteryMillivolts {
                batteryMillivolts = state.batteryMillivolts
                changed = true
            }
            if !state.vendorFirmware.isEmpty { firmwareVersion = state.vendorFirmware }
            if !state.vendorHardware.isEmpty { hardwareVersion = state.vendorHardware }
            if !state.vendorModel.isEmpty { modelName = state.vendorModel }
            if state.isSensorExpired != sensorExpired {
                sensorExpired = state.isSensorExpired
                changed = true
            }
            statusMessage = state.detailedStatus
        }
        if changed { notifyStateSaved() }
        notifyStatusObservers()
    }

    public func aidex(_ driver: AidexSensor, keyExchangeComplete: Bool) {
        stateQueue.sync {
            guard driver === sensor else { return }
            isVendorPaired = keyExchangeComplete
        }
        notifyStatusObservers()
    }

    public func aidex(_: AidexSensor, didReceiveCalibrationResult success: Bool, message: String) {
        stateQueue.sync { lastCalibrationResult = (success, message) }
        trace(
            "AidexCGM: calibration result success=%{public}@ message=%{public}@",
            log: log,
            category: ConstantsLog.categoryCGMAidex,
            type: .info,
            success.description,
            message
        )
        DispatchQueue.main.async { self.onStateDidChange?() }
    }

    public func aidex(_: AidexSensor, didReceiveCalibratedHistory entries: [CalibratedHistoryEntry]) {
        guard !entries.isEmpty else { return }
        let age = sensorAge
        let samples: [NewGlucoseSample] = stateQueue.sync {
            guard let start = sessionStartDate else { return [] }
            let startMs = Int64(start.timeIntervalSince1970 * 1000)
            let now = Date()
            var result: [NewGlucoseSample] = []
            // oldest first so the trend history grows in order
            for entry in entries.sorted(by: { $0.timeOffsetMinutes < $1.timeOffsetMinutes }) {
                guard AidexReadingPolicy.finishedWarmup(offsetMinutes: entry.timeOffsetMinutes, sessionAge: age),
                      !entry.isSentinel,
                      (AidexFrame.minValidGlucose ... AidexFrame.maxValidGlucose).contains(entry.glucoseMgDl),
                      let timestamp = AidexReadingPolicy.timestamp(
                          startTimeMs: startMs,
                          offsetMinutes: entry.timeOffsetMinutes,
                          now: now
                      )
                else { continue }
                // Never let a backfilled entry overwrite a newer live reading.
                guard latestReadingValue == nil || timestamp >= latestReadingValue!.timestamp else { continue }
                let point = AidexGlucosePoint(
                    timestamp: timestamp,
                    glucoseMgDl: Float(entry.glucoseMgDl),
                    rawMgDl: nil,
                    sensorGlucoseMgDl: nil,
                    rawI1: nil,
                    rawI2: nil,
                    timeOffsetMinutes: entry.timeOffsetMinutes,
                    sensorSerial: sensorSerial ?? ""
                )
                result.append(recordReading(point))
            }
            return result
        }
        guard !samples.isEmpty else { return }
        delegateQueue.async {
            self.cgmManagerDelegate?.cgmManager(self, hasNew: .newData(samples))
            self.cgmManagerDelegate?.cgmManager(self, didUpdate: self.cgmManagerStatus)
        }
        DispatchQueue.main.async {
            self.onStateDidChange?()
        }
    }

    public func aidex(_: AidexSensor, didReceiveStartupInfo info: StartupDeviceInfo) {
        stateQueue.sync {
            if info.wearDays > 0 { wearDays = info.wearDays }
            if !info.firmwareVersion.isEmpty { firmwareVersion = info.firmwareVersion }
            if !info.hardwareVersion.isEmpty { hardwareVersion = info.hardwareVersion }
            if !info.modelName.isEmpty { modelName = info.modelName }
        }
        notifyStateSaved()
        notifyStatusObservers()
    }

    public func aidex(_: AidexSensor, batteryMillivolts: Int) {
        stateQueue.sync { self.batteryMillivolts = batteryMillivolts }
        DispatchQueue.main.async { self.onStateDidChange?() }
    }

    public func aidexDidRequestReset(_ driver: AidexSensor, at date: Date) {
        stateQueue.sync {
            guard driver === sensor else { return }
            isVendorPaired = false
            lastActivationMs = Int64(date.timeIntervalSince1970 * 1000)
            sessionStartDate = nil
            wearDays = 0
            latestReadingValue = nil
            latestTrend = nil
            recentReadings.removeAll()
            pendingCalibrationMgDl = nil
            lastCalibrationResult = nil
            sensorExpired = false
        }
        notifyStateSaved()
        notifyStatusObservers()
    }

    public func aidex(_: AidexSensor, didActivateSensorAtMs activationMs: Int64) {
        stateQueue.sync {
            lastActivationMs = activationMs
            sessionStartDate = Date(timeIntervalSince1970: TimeInterval(activationMs) / 1000)
            sensorExpired = false
        }
        notifyStateSaved()
        notifyStatusObservers()
    }
}

// MARK: - GlucoseDisplayable

/// Display state for the settings screen, following Libre's ConcreteGlucoseDisplayable.
public struct AidexGlucoseDisplayable: GlucoseDisplayable {
    public var glucoseRangeCategory: GlucoseRangeCategory?

    public var isStateValid: Bool

    public var trendType: GlucoseTrend?

    public var isLocal: Bool

    public var trendRate: HKQuantity? { nil }
}

// MARK: - AlertResponder / AlertSoundVendor

public extension AidexCGMManager {
    func acknowledgeAlert(alertIdentifier _: Alert.AlertIdentifier, completion: @escaping (Error?) -> Void) {
        completion(nil)
    }

    func getSoundBaseURL() -> URL? { nil }

    func getSounds() -> [Alert.Sound] { [] }
}

// MARK: - AidexDeviceScanner (lightweight scan-only, no bonding)

/// Lightweight BLE scanner for AiDEX sensors. Uses its own CBCentralManager with no
/// restore identifier, never connects, never triggers pairing — only collects advertisements.
final class AidexDeviceScanner: NSObject, CBCentralManagerDelegate {
    private static let log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryCGMAidex)

    private let completion: ([DiscoveredAidexSensor]) -> Void
    private var centralManager: CBCentralManager?
    private var discovered: [UUID: DiscoveredAidexSensor] = [:]
    private var timeoutWork: DispatchWorkItem?
    private let queue = DispatchQueue(
        label: "ru.artpancreas.AidexKit.scanonly.\(UUID().uuidString.prefix(8))",
        qos: .userInitiated
    )

    init(completion: @escaping ([DiscoveredAidexSensor]) -> Void) {
        self.completion = completion
        super.init()
    }

    func start(timeout: TimeInterval) {
        centralManager = CBCentralManager(
            delegate: self,
            queue: queue,
            options: [CBCentralManagerOptionShowPowerAlertKey: false]
        )
        let work = DispatchWorkItem { [weak self] in self?.finish() }
        timeoutWork = work
        queue.asyncAfter(deadline: .now() + timeout, execute: work)
    }

    /// Cancels the scan without delivering results.
    func cancel() {
        timeoutWork?.cancel()
        timeoutWork = nil
        centralManager?.stopScan()
        centralManager?.delegate = nil
        centralManager = nil
    }

    private func finish() {
        centralManager?.stopScan()
        centralManager?.delegate = nil
        centralManager = nil
        timeoutWork = nil
        let devices = discovered.values.sorted { $0.rssi > $1.rssi }
        completion(devices)
    }

    // MARK: - CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            // Scan without service filter — AiDEX sensors may not advertise the service UUID.
            // Filtering by device name prefix happens in didDiscover instead.
            central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        }
    }

    func centralManager(
        _: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    )
    {
        let name = peripheral.name ?? advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? ""
        let isAidexSensor = name.isEmpty ? false : AidexUUID.knownNamePrefixes.contains { prefix in
            name.range(of: prefix, options: .caseInsensitive) != nil
        }
        guard isAidexSensor else { return }
        guard discovered[peripheral.identifier] == nil else { return }

        os_log("AidexScanner: matched sensor name='%{public}@' rssi=%{public}@", log: Self.log, type: .info, name, RSSI)
        discovered[peripheral.identifier] = DiscoveredAidexSensor(
            peripheral: peripheral,
            name: name,
            rssi: RSSI.intValue,
            advertisementData: advertisementData
        )
    }
}
