import AidexKit
import Foundation
import LoopKit
import LoopKitUI
import SwiftUI
import UIKit

class AidexUICoordinator: UINavigationController, CGMManagerOnboarding, CompletionNotifying, UINavigationControllerDelegate {
    var cgmManagerOnboardingDelegate: CGMManagerOnboardingDelegate?
    var completionDelegate: CompletionDelegate?
    var cgmManager: AidexCGMManager?
    var displayGlucosePreference: DisplayGlucosePreference
    var colorPalette: LoopUIColorPalette

    init(
        cgmManager: AidexCGMManager? = nil,
        colorPalette: LoopUIColorPalette,
        displayGlucosePreference: DisplayGlucosePreference,
        allowDebugFeatures _: Bool
    )
    {
        self.cgmManager = cgmManager
        self.colorPalette = colorPalette
        self.displayGlucosePreference = displayGlucosePreference
        super.init(navigationBarClass: UINavigationBar.self, toolbarClass: UIToolbar.self)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        delegate = self
        navigationBar.prefersLargeTitles = true

        setViewControllers([initialView()], animated: false)
    }

    private func initialView() -> UIViewController {
        if let cgmManager = cgmManager {
            let view = AidexSettingsView(
                viewModel: AidexSettingsViewModel(cgmManager: cgmManager, displayGlucosePreference: displayGlucosePreference),
                didFinish: { [weak self] in
                    if let self = self {
                        self.completionDelegate?.completionNotifyingDidComplete(self)
                    }
                },
                deleteCGM: { [weak self] in
                    guard let self = self else { return }
                    self.cgmManager?.delete {
                        DispatchQueue.main.async {
                            self.completionDelegate?.completionNotifyingDidComplete(self)
                            self.dismiss(animated: true)
                        }
                    }
                }
            )
            return DismissibleHostingController(content: view, colorPalette: colorPalette)
        } else {
            let manager = AidexCGMManager()
            let view = AidexSetupView(
                viewModel: AidexSetupViewModel(cgmManager: manager),
                didFinish: { [weak self] in
                    self?.completeSetup(manager)
                },
                didCancel: { [weak self] in
                    if let self = self {
                        self.completionDelegate?.completionNotifyingDidComplete(self)
                    }
                }
            )
            let hostingController = DismissibleHostingController(content: view, colorPalette: colorPalette)
            hostingController.navigationItem.largeTitleDisplayMode = .never
            return hostingController
        }
    }

    private func completeSetup(_ manager: AidexCGMManager) {
        cgmManager = manager
        cgmManagerOnboardingDelegate?.cgmManagerOnboarding(didCreateCGMManager: manager)
        cgmManagerOnboardingDelegate?.cgmManagerOnboarding(didOnboardCGMManager: manager)
        completionDelegate?.completionNotifyingDidComplete(self)
    }
}
