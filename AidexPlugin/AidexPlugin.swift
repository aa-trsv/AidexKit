import AidexKit
import AidexKitUI
import LoopKitUI
import os.log

class AidexPlugin: NSObject, CGMManagerUIPlugin {
    private let log = OSLog(subsystem: "ru.artpancreas.AidexPlugin", category: "AidexPlugin")

    public var cgmManagerType: CGMManagerUI.Type? {
        AidexCGMManager.self
    }

    override init() {
        super.init()
        log.default("Instantiated")
    }
}
