import AidexKit
import LoopKit
import LoopKitUI
import SwiftUI

final class AidexSetupViewModel: ObservableObject {
    @Published var isScanning = false
    @Published var discovered: [DiscoveredAidexSensor] = []
    @Published var selected: DiscoveredAidexSensor?
    @Published var errorMessage: String?

    private let cgmManager: AidexCGMManager

    init(cgmManager: AidexCGMManager) {
        self.cgmManager = cgmManager
        cgmManager.onStateDidChange = { [weak self] in
            DispatchQueue.main.async { self?.refresh() }
        }
        refresh()
    }

    func refresh() {
        isScanning = cgmManager.isScanning
        discovered = cgmManager.discoveredDevices
    }

    func startScan() {
        selected = nil
        errorMessage = nil
        cgmManager.startScanForDevices()
        refresh()
    }

    func select(_ device: DiscoveredAidexSensor) {
        selected = device
    }

    /// Hands the chosen sensor to the manager and starts the Bluetooth connection.
    /// Pairing (system dialog) and key exchange happen automatically after connect;
    /// activating a brand-new sensor is done from the CGM settings afterwards.
    func finishSetup() {
        guard let device = selected else { return }
        cgmManager.connect(to: device)
    }
}

struct AidexSetupView: View {
    @ObservedObject var viewModel: AidexSetupViewModel
    var didFinish: () -> Void
    var didCancel: () -> Void

    var body: some View {
        Form {
            Section(
                header: Text(LocalizedString("Sensor", comment: "AiDEX setup: sensor section")),
                footer: Text(LocalizedString(
                    "AiDEX, LinX and LumiFlex sensors use the same protocol. Turn the sensor on and keep it close to the phone.",
                    comment: "AiDEX setup: sensor footer"
                ))
            ) {
                Button(
                    viewModel.isScanning
                        ? LocalizedString("Scanning…", comment: "AiDEX setup: scanning")
                        : LocalizedString("Scan for Sensors", comment: "AiDEX setup: scan")
                )
                    {
                        viewModel.startScan()
                    }
                    .disabled(viewModel.isScanning)

                ForEach(viewModel.discovered, id: \.peripheral.identifier) { device in
                    Button {
                        viewModel.select(device)
                    } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(device.name)
                                Text(device.peripheral.identifier.uuidString)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Text("\(device.rssi) dBm")
                                .font(.caption)
                                .foregroundColor(.secondary)
                            if viewModel.selected?.peripheral.identifier == device.peripheral.identifier {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundColor(.accentColor)
                            }
                        }
                    }
                    .foregroundColor(.primary)
                }

                if !viewModel.isScanning && viewModel.discovered.isEmpty {
                    Text(LocalizedString("No sensors found yet.", comment: "AiDEX setup: nothing found"))
                        .foregroundColor(.secondary)
                }
            }

            if viewModel.isScanning {
                Section {
                    HStack {
                        ProgressView()
                        Text(LocalizedString("Looking for AiDEX / LinX sensors…", comment: "AiDEX setup: scanning in progress"))
                            .foregroundColor(.secondary)
                    }
                }
            }

            if let error = viewModel.errorMessage {
                Section {
                    Text(error).foregroundColor(.red)
                }
            }

            Section(
                footer: Text(LocalizedString(
                    "After connecting, accept the Bluetooth pairing dialog. A brand-new sensor is activated from the CGM settings screen.",
                    comment: "AiDEX setup: connect footer"
                ))
            ) {
                Button(LocalizedString("Connect and Use Sensor", comment: "AiDEX setup: finish")) {
                    viewModel.finishSetup()
                    didFinish()
                }
                .disabled(viewModel.selected == nil)
                Button(LocalizedString("Cancel", comment: "AiDEX setup: cancel")) {
                    didCancel()
                }
            }
        }
        .navigationTitle(LocalizedString("AiDEX / LinX CGM", comment: "AiDEX setup title"))
    }
}
