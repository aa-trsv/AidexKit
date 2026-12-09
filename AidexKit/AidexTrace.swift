import Foundation
import os

enum ConstantsLog {
    static let subSystem = "ru.artpancreas.AidexKit"
    static let categoryCGMAidex = "CGMAidex"
    static let categoryBlueToothTransmitter = "BluetoothTransmitter"
}

/// Drop-in replacement for xDrip's trace(): logs to os_log only.
/// xDrip additionally mirrors these into an on-device trace file and a troubleshooting
/// store; neither exists in iAPS.
func trace(_ message: StaticString, log: OSLog, category _: String, type: OSLogType, _ args: CVarArg...) {
    switch args.count {
    case 0:
        os_log(message, log: log, type: type)
    case 1:
        os_log(message, log: log, type: type, args[0])
    case 2:
        os_log(message, log: log, type: type, args[0], args[1])
    case 3:
        os_log(message, log: log, type: type, args[0], args[1], args[2])
    case 4:
        os_log(message, log: log, type: type, args[0], args[1], args[2], args[3])
    case 5:
        os_log(message, log: log, type: type, args[0], args[1], args[2], args[3], args[4])
    default:
        os_log("%{public}@", log: log, type: type, String(describing: args))
    }
}
