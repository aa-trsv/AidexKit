import AidexKit
import HealthKit
import LoopKit
import LoopKitUI
import SwiftUI

final class AidexSettingsViewModel: ObservableObject {
    @Published var isConnected = false
    @Published var canManagePairing = false
    @Published var bluetoothStateDescription = ""
    @Published var serial = ""
    @Published var statusMessage = ""
    @Published var batteryMillivolts = 0
    @Published var firmwareVersion = ""
    @Published var modelName = ""
    @Published var latestGlucoseText: String?
    @Published var latestGlucoseDate: Date?
    @Published var sessionStart: Date?
    @Published var sessionExpires: Date?
    @Published var sensorAgeText: String?
    @Published var isWarmingUp = false
    @Published var warmupMinutes: Int = 60
    @Published var sensorExpired = false

    // calibration (sensor-level, SET_CALIBRATION 0x25)
    @Published var calibrationText = ""
    @Published var calibrationPending = false
    @Published var calibrationResultText: String?
    @Published var calibrationSucceeded = false

    let cgmManager: AidexCGMManager
    private let displayGlucosePreference: DisplayGlucosePreference
    private var timer: Timer?

    private let milligramsPerDeciliterUnit = HKUnit.gramUnit(with: .milli).unitDivided(by: .literUnit(with: .deci))

    init(cgmManager: AidexCGMManager, displayGlucosePreference: DisplayGlucosePreference) {
        self.cgmManager = cgmManager
        self.displayGlucosePreference = displayGlucosePreference
        cgmManager.onStateDidChange = { [weak self] in
            DispatchQueue.main.async { self?.refresh() }
        }
        refresh()
        // countdowns (sensor age, expiry) tick on their own
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { self?.refresh() }
        }
    }

    deinit {
        timer?.invalidate()
    }

    func refresh() {
        let manager = cgmManager
        isConnected = manager.isConnected
        canManagePairing = isConnected && manager.isVendorPaired
        switch manager.bluetoothState {
        case .poweredOff:
            bluetoothStateDescription = NSLocalizedString("Bluetooth is off", comment: "AiDEX settings: bluetooth off")
        case .unauthorized:
            bluetoothStateDescription = NSLocalizedString(
                "Bluetooth is not authorized",
                comment: "AiDEX settings: bluetooth unauthorized"
            )
        default:
            bluetoothStateDescription = ""
        }
        serial = manager.sensorSerial ?? ""
        statusMessage = manager.statusMessage
        batteryMillivolts = manager.batteryMillivolts
        firmwareVersion = manager.firmwareVersion
        modelName = manager.modelName
        sensorExpired = manager.sensorExpired
        isWarmingUp = manager.isWarmingUp
        sessionStart = manager.sessionStartDate
        sessionExpires = manager.sessionExpiresAt
        if let age = manager.sensorAge {
            let days = Int(age / 86400)
            let hours = Int(age.truncatingRemainder(dividingBy: 86400) / 3600)
            sensorAgeText = String(
                format: NSLocalizedString("%dd %dh", comment: "AiDEX settings: sensor age format"),
                days,
                hours
            )
        } else {
            sensorAgeText = nil
        }
        if let mgdl = manager.latestGlucoseMgdl {
            latestGlucoseText = displayGlucosePreference
                .format(HKQuantity(unit: milligramsPerDeciliterUnit, doubleValue: mgdl))
            latestGlucoseDate = manager.lastReadingDate
        } else {
            latestGlucoseText = nil
            latestGlucoseDate = nil
        }
        calibrationPending = manager.hasPendingCalibration
        if let result = manager.lastCalibrationResult {
            calibrationResultText = result.message.isEmpty
                ? (
                    result.success
                        ? NSLocalizedString("Calibration accepted by the sensor", comment: "AiDEX settings: calibration ok")
                        : NSLocalizedString("Calibration rejected by the sensor", comment: "AiDEX settings: calibration failed")
                )
                : result.message
            calibrationSucceeded = result.success
        } else {
            calibrationResultText = nil
        }
    }

    /// Calibration value in mg/dL parsed from the display-unit text field.
    var calibrationMgDl: Int? {
        let normalized = calibrationText.replacingOccurrences(of: ",", with: ".")
        guard let value = Double(normalized.trimmingCharacters(in: .whitespaces)), value > 0 else { return nil }
        let mgdl = HKQuantity(unit: displayGlucosePreference.unit, doubleValue: value)
            .doubleValue(for: milligramsPerDeciliterUnit)
        let rounded = mgdl.rounded()
        return (20 ... 500).contains(rounded) ? Int(rounded) : nil
    }

    func sendCalibration() {
        guard let mgdl = calibrationMgDl else { return }
        cgmManager.calibrate(glucoseMgDl: mgdl)
        calibrationText = ""
        refresh()
    }

    /// Activation applies to a sensor that has no confirmed session yet.
    var canActivate: Bool {
        canManagePairing && !sensorExpired && sessionStart == nil
    }

    func startSensor() {
        cgmManager.startSensor()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.refresh() }
    }

    func reconnect() {
        cgmManager.startSensorConnection()
    }
}

struct AidexSettingsView: View {
    @ObservedObject var viewModel: AidexSettingsViewModel
    var didFinish: () -> Void
    var deleteCGM: () -> Void

    @State private var showResetConfirmation = false
    @State private var showUnpairConfirmation = false
    @State private var showDeleteConfirmation = false
    @State private var showActivateConfirmation = false

    var body: some View {
        Form {
            Section(header: Text(LocalizedString("Status", comment: "AiDEX settings: status section"))) {
                HStack {
                    Text(LocalizedString("Connection", comment: "AiDEX settings: connection"))
                    Spacer()
                    Text(
                        viewModel.isConnected
                            ? LocalizedString("Connected", comment: "AiDEX settings: connected")
                            : LocalizedString("Searching…", comment: "AiDEX settings: searching")
                    )
                    .foregroundColor(.secondary)
                }
                if !viewModel.bluetoothStateDescription.isEmpty {
                    Text(viewModel.bluetoothStateDescription).foregroundColor(.red)
                }
                if !viewModel.statusMessage.isEmpty {
                    Text(viewModel.statusMessage).foregroundColor(.secondary)
                }
                if viewModel.isWarmingUp {
                    Text(String(
                        format: NSLocalizedString("Warming up (about %d min)", comment: "AiDEX settings: warmup"),
                        viewModel.warmupMinutes
                    ))
                        .foregroundColor(.secondary)
                }
                if viewModel.sensorExpired {
                    Text(LocalizedString("Sensor expired", comment: "AiDEX settings: sensor expired"))
                        .foregroundColor(.red)
                }
                if let glucose = viewModel.latestGlucoseText {
                    HStack {
                        Text(LocalizedString("Latest Glucose", comment: "AiDEX settings: latest glucose"))
                        Spacer()
                        Text(glucose).foregroundColor(.secondary)
                    }
                }
                if viewModel.batteryMillivolts > 0 {
                    HStack {
                        Text(LocalizedString("Battery", comment: "AiDEX settings: battery"))
                        Spacer()
                        Text(String(
                            format: NSLocalizedString("%d mV", comment: "AiDEX settings: battery format"),
                            viewModel.batteryMillivolts
                        ))
                            .foregroundColor(.secondary)
                    }
                }
            }

            Section(header: Text(LocalizedString("Session", comment: "AiDEX settings: session section"))) {
                if let start = viewModel.sessionStart {
                    HStack {
                        Text(LocalizedString("Started", comment: "AiDEX settings: session start"))
                        Spacer()
                        Text(start, style: .date).foregroundColor(.secondary)
                    }
                }
                if let age = viewModel.sensorAgeText {
                    HStack {
                        Text(LocalizedString("Age", comment: "AiDEX settings: sensor age"))
                        Spacer()
                        Text(age).foregroundColor(.secondary)
                    }
                }
                if let expires = viewModel.sessionExpires {
                    HStack {
                        Text(LocalizedString("Expires", comment: "AiDEX settings: session expiry"))
                        Spacer()
                        Text(expires, style: .date).foregroundColor(.secondary)
                    }
                }
                if viewModel.sessionStart == nil {
                    Text(LocalizedString("No confirmed session yet.", comment: "AiDEX settings: no session"))
                        .foregroundColor(.secondary)
                }
            }

            Section(header: Text(LocalizedString("Sensor", comment: "AiDEX settings: sensor section"))) {
                if !viewModel.serial.isEmpty {
                    HStack {
                        Text(LocalizedString("Serial", comment: "AiDEX settings: serial"))
                        Spacer()
                        Text(viewModel.serial).foregroundColor(.secondary)
                    }
                }
                if !viewModel.modelName.isEmpty {
                    HStack {
                        Text(LocalizedString("Model", comment: "AiDEX settings: model"))
                        Spacer()
                        Text(viewModel.modelName).foregroundColor(.secondary)
                    }
                }
                if !viewModel.firmwareVersion.isEmpty {
                    HStack {
                        Text(LocalizedString("Firmware", comment: "AiDEX settings: firmware"))
                        Spacer()
                        Text(viewModel.firmwareVersion).foregroundColor(.secondary)
                    }
                }
                if !viewModel.isConnected {
                    Button(LocalizedString("Reconnect", comment: "AiDEX settings: reconnect")) {
                        viewModel.reconnect()
                    }
                }
                Button(LocalizedString("Start / Activate Sensor", comment: "AiDEX settings: activate")) {
                    showActivateConfirmation = true
                }
                .disabled(!viewModel.canActivate)
                .confirmationDialog(
                    LocalizedString(
                        "Activate a new sensor session? This cannot be undone.",
                        comment: "AiDEX settings: activate confirmation"
                    ),
                    isPresented: $showActivateConfirmation,
                    titleVisibility: .visible
                ) {
                    Button(LocalizedString("Activate", comment: "AiDEX settings: confirm activate"), role: .destructive) {
                        viewModel.startSensor()
                    }
                    Button(LocalizedString("Cancel", comment: "AiDEX settings: cancel"), role: .cancel) {}
                }
            }

            Section(
                header: Text(LocalizedString("Calibration", comment: "AiDEX settings: calibration section")),
                footer: Text(calibrationFooter)
            ) {
                HStack {
                    TextField(
                        LocalizedString("Fingerstick glucose", comment: "AiDEX settings: calibration value"),
                        text: $viewModel.calibrationText
                    )
                    .keyboardType(.decimalPad)
                    Button(LocalizedString("Send", comment: "AiDEX settings: send calibration")) {
                        viewModel.sendCalibration()
                    }
                    .disabled(viewModel.calibrationMgDl == nil || !viewModel.isConnected)
                }
                if viewModel.calibrationPending {
                    Text(LocalizedString(
                        "Queued — will be sent after pairing and the first reading.",
                        comment: "AiDEX settings: calibration queued"
                    ))
                        .foregroundColor(.secondary)
                }
                if let result = viewModel.calibrationResultText {
                    Text(result)
                        .foregroundColor(viewModel.calibrationSucceeded ? .secondary : .red)
                }
            }

            Section {
                Button("Reset Sensor", role: .destructive) { showResetConfirmation = true }
                    .disabled(!viewModel.canManagePairing)
                    .confirmationDialog("Factory-reset this sensor?", isPresented: $showResetConfirmation, titleVisibility: .visible) {
                        Button("Reset Sensor", role: .destructive) { viewModel.cgmManager.resetSensor() }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("This clears the sensor’s stored data and restarts setup. A new session requires warm-up.")
                    }
                Button("Unpair Sensor", role: .destructive) { showUnpairConfirmation = true }
                    .disabled(!viewModel.canManagePairing)
                    .confirmationDialog("Unpair this sensor?", isPresented: $showUnpairConfirmation, titleVisibility: .visible) {
                        Button("Unpair Sensor", role: .destructive) { viewModel.cgmManager.unpairSensor() }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("This removes the sensor pairing and stops readings. To remove the iPhone pairing as well, forget the sensor in Bluetooth settings.")
                    }
                Button(LocalizedString("Delete CGM", comment: "AiDEX settings: delete"), role: .destructive) {
                    showDeleteConfirmation = true
                }
                .confirmationDialog(
                    LocalizedString("Delete this CGM and forget the sensor?", comment: "AiDEX settings: delete confirmation"),
                    isPresented: $showDeleteConfirmation,
                    titleVisibility: .visible
                ) {
                    Button(LocalizedString("Delete", comment: "AiDEX settings: confirm delete"), role: .destructive) {
                        deleteCGM()
                    }
                    Button(LocalizedString("Cancel", comment: "AiDEX settings: cancel"), role: .cancel) {}
                }
            }
        }
        .navigationTitle(LocalizedString("AiDEX / LinX CGM", comment: "AiDEX settings title"))
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(LocalizedString("Done", comment: "AiDEX settings: done")) { didFinish() }
            }
        }
    }

    private var calibrationFooter: String {
        NSLocalizedString(
            "Sends a fingerstick value to the sensor (protocol calibration). iAPS calibrations from the Calibrations screen are applied on top of the sensor values.",
            comment: "AiDEX settings: calibration footer"
        )
    }
}
