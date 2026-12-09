import AidexKit
import Foundation
import HealthKit
import LoopKit
import LoopKitUI
import UIKit

public struct AidexDeviceStatusHighlight: DeviceStatusHighlight, Equatable {
    public let localizedMessage: String
    public let imageName: String
    public let state: DeviceStatusHighlightState

    init(localizedMessage: String, imageName: String, state: DeviceStatusHighlightState) {
        self.localizedMessage = localizedMessage
        self.imageName = imageName
        self.state = state
    }
}

struct AidexLifecycleProgress: DeviceLifecycleProgress {
    var percentComplete: Double
    var progressState: DeviceLifecycleProgressState
}

extension AidexCGMManager: CGMManagerUI {
    public static var onboardingImage: UIImage? {
        UIImage(systemName: "sensor.tag.radiowaves.forward.fill")
    }

    public var smallImage: UIImage? {
        UIImage(systemName: "sensor.tag.radiowaves.forward.fill")
    }

    public static func setupViewController(
        bluetoothProvider _: BluetoothProvider,
        displayGlucosePreference: DisplayGlucosePreference,
        colorPalette: LoopUIColorPalette,
        allowDebugFeatures: Bool,
        prefersToSkipUserInteraction _: Bool
    ) -> SetupUIResult<CGMManagerViewController, CGMManagerUI> {
        let vc = AidexUICoordinator(
            colorPalette: colorPalette,
            displayGlucosePreference: displayGlucosePreference,
            allowDebugFeatures: allowDebugFeatures
        )
        return .userInteractionRequired(vc)
    }

    public func settingsViewController(
        bluetoothProvider _: BluetoothProvider,
        displayGlucosePreference: DisplayGlucosePreference,
        colorPalette: LoopUIColorPalette,
        allowDebugFeatures: Bool
    ) -> CGMManagerViewController {
        AidexUICoordinator(
            cgmManager: self,
            colorPalette: colorPalette,
            displayGlucosePreference: displayGlucosePreference,
            allowDebugFeatures: allowDebugFeatures
        )
    }

    public var cgmStatusHighlight: DeviceStatusHighlight? {
        if sensorExpired {
            return AidexDeviceStatusHighlight(
                localizedMessage: NSLocalizedString("Sensor\nExpired", comment: "AiDEX status highlight: sensor expired"),
                imageName: "clock",
                state: .critical
            )
        }
        if !isConnected {
            return AidexDeviceStatusHighlight(
                localizedMessage: NSLocalizedString("Searching for\nSensor", comment: "AiDEX status highlight: not connected"),
                imageName: "dot.radiowaves.left.and.right",
                state: .normalCGM
            )
        }
        if isWarmingUp {
            return AidexDeviceStatusHighlight(
                localizedMessage: NSLocalizedString("Sensor\nWarmup", comment: "AiDEX status highlight: warmup"),
                imageName: "clock",
                state: .normalCGM
            )
        }
        if let lastReading = lastReadingDate, lastReading.timeIntervalSinceNow < -15 * 60 {
            return AidexDeviceStatusHighlight(
                localizedMessage: NSLocalizedString("Signal\nLoss", comment: "AiDEX status highlight: signal loss"),
                imageName: "exclamationmark.circle.fill",
                state: .warning
            )
        }
        return nil
    }

    public var cgmStatusBadge: DeviceStatusBadge? { nil }

    public var cgmLifecycleProgress: DeviceLifecycleProgress? {
        guard let expiration = sessionExpiresAt else { return nil }
        let remaining = expiration.timeIntervalSinceNow
        if remaining <= 0 {
            return AidexLifecycleProgress(percentComplete: 1, progressState: .critical)
        }
        guard let start = sessionStartDate else { return nil }
        let lifetime = expiration.timeIntervalSince(start)
        guard lifetime > 0, remaining < 24 * 3600 else { return nil }
        return AidexLifecycleProgress(percentComplete: 1 - remaining / lifetime, progressState: .warning)
    }
}
