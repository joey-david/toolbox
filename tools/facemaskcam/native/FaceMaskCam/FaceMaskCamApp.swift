import SwiftUI
import AppKit
import SystemExtensions

final class ExtensionController: NSObject, ObservableObject, OSSystemExtensionRequestDelegate {
    @Published var status = "Not active"
    private let identifier = "com.example.FaceMaskCam.CameraExtension"

    func activate() {
        status = "Requesting approval…"
        let request = OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: identifier, queue: .main)
        request.delegate = self
        OSSystemExtensionManager.shared.submitRequest(request)
    }

    func openControls() {
        NSWorkspace.shared.open(URL(string: "http://127.0.0.1:4173")!)
    }

    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        status = "Approve FaceMaskCam in System Settings"
    }
    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        status = "Camera extension active"
    }
    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        status = "Activation failed: \(error.localizedDescription)"
    }
    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties, withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction {
        .replace
    }
}

@main
struct FaceMaskCamApp: App {
    @StateObject private var controller = ExtensionController()
    var body: some Scene {
        WindowGroup {
            VStack(alignment: .leading, spacing: 16) {
                Text("FaceMaskCam").font(.title)
                Text("Run the web controls, then select FaceMaskCam in any camera app.")
                HStack {
                    Button("Activate camera") { controller.activate() }
                    Button("Open controls") { controller.openControls() }
                }
                Text(controller.status).foregroundStyle(.secondary)
            }.padding(24).frame(width: 430)
        }
    }
}
