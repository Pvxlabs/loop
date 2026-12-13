import LoopCore
import SwiftUI
#if os(iOS)
import AVFoundation
import UIKit
#endif

/// Native iOS 26 / 27 Hub pairing sheet supporting:
/// 1. Live camera QR code scan (`loop-remote://pair?...` or JSON payload)
/// 2. One-tap clipboard paste
/// 3. Manual Tailnet HTTPS endpoint + Bearer Token entry.
public struct RemotePairingSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: RemoteHubStore

    @State private var endpoint: String
    @State private var token: String = ""
    @State private var showScanner: Bool = false
    @State private var isTesting = false
    @State private var errorMessage: String?

    public init(store: RemoteHubStore) {
        self.store = store
        self._endpoint = State(
            initialValue: store.hubEndpoint.isEmpty
                ? "https://workstation-p620.tail691100.ts.net:18789"
                : store.hubEndpoint
        )
    }

    public var body: some View {
        NavigationStack {
            Form {
                #if os(iOS)
                Section {
                    Button {
                        showScanner = true
                    } label: {
                        Label("Scan Pairing QR", systemImage: "qrcode.viewfinder")
                            .font(.body.weight(.semibold))
                    }
                    .disabled(isTesting)

                    Button {
                        pasteFromClipboard()
                    } label: {
                        Label("Paste Pairing Link", systemImage: "doc.on.clipboard")
                    }
                    .disabled(isTesting)
                }
                #endif

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(LoopPalette.error)
                    }
                }

                Section("Tailnet Endpoint") {
                    TextField("https://workstation-p620.tail691100.ts.net:18789", text: $endpoint)
                        .font(.footnote.monospaced())
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        #endif

                    SecureField("Bearer Token", text: $token)
                        .font(.footnote.monospaced())
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif

                    Button {
                        Task { await pairManually() }
                    } label: {
                        HStack(spacing: 8) {
                            if isTesting {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            Text(isTesting ? "Connecting…" : "Connect")
                                .font(.body.weight(.semibold))
                        }
                    }
                    .disabled(!canConnectManually || isTesting)
                }

                if store.isPaired {
                    Section {
                        Button(role: .destructive) {
                            store.unpair()
                            dismiss()
                        } label: {
                            Label(
                                store.isDemoMode ? "Exit Demo Preview" : "Disconnect Hub",
                                systemImage: "rectangle.portrait.and.arrow.right"
                            )
                        }
                    }
                }
            }
            .navigationTitle("Pair Hub")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) {
                        dismiss()
                    }
                }
            }
            #if os(iOS)
            .fullScreenCover(isPresented: $showScanner) {
                RemoteQRScannerSheet { scanned in
                    showScanner = false
                    Task { await pairWithPayload(scanned) }
                }
            }
            #endif
        }
    }

    private var canConnectManually: Bool {
        !endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    #if os(iOS)
    private func pasteFromClipboard() {
        guard let raw = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            errorMessage = "Clipboard is empty."
            return
        }
        Task { await pairWithPayload(raw) }
    }
    #endif

    private func pairWithPayload(_ payload: String) async {
        isTesting = true
        errorMessage = nil
        defer { isTesting = false }
        do {
            try await store.pair(payloadString: payload)
            RemoteHaptics.success()
            dismiss()
        } catch {
            RemoteHaptics.error()
            errorMessage = error.localizedDescription
        }
    }

    private func pairManually() async {
        isTesting = true
        errorMessage = nil
        defer { isTesting = false }
        do {
            try await store.pair(endpoint: endpoint, token: token)
            RemoteHaptics.success()
            dismiss()
        } catch {
            RemoteHaptics.error()
            errorMessage = error.localizedDescription
        }
    }
}

#if os(iOS)
// MARK: - Live AVFoundation QR Code Scanner

private struct RemoteQRScannerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onScan: (String) -> Void
    @State private var unavailableReason: String?

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                if let unavailableReason {
                    ContentUnavailableView(
                        "Camera Unavailable",
                        systemImage: "camera.fill",
                        description: Text(unavailableReason)
                    )
                    .environment(\.colorScheme, .dark)
                } else {
                    QRCodeCameraPreview(
                        onCodeDetected: { code in
                            RemoteHaptics.success()
                            onScan(code)
                        },
                        onUnavailable: { reason in
                            unavailableReason = reason
                        }
                    )
                    .ignoresSafeArea()

                    RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.85), lineWidth: 2)
                        .frame(width: 240, height: 240)
                }
            }
            .navigationTitle("Scan Hub QR")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) {
                        dismiss()
                    }
                }
            }
        }
    }
}

private struct QRCodeCameraPreview: UIViewControllerRepresentable {
    let onCodeDetected: (String) -> Void
    let onUnavailable: (String) -> Void

    func makeUIViewController(context: Context) -> QRScannerController {
        let controller = QRScannerController()
        controller.onCodeDetected = onCodeDetected
        controller.onUnavailable = onUnavailable
        return controller
    }

    func updateUIViewController(_ uiViewController: QRScannerController, context: Context) {}
}

private final class QRScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCodeDetected: ((String) -> Void)?
    var onUnavailable: ((String) -> Void)?

    private let session = AVCaptureSession()
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var hasDelivered = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            onUnavailable?("Use Paste Pairing Link or Manual Tailnet Endpoint.")
            return
        }

        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else {
            onUnavailable?("Unable to initialize QR metadata scanner.")
            return
        }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
        output.metadataObjectTypes = [.qr]

        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.bounds
        view.layer.addSublayer(preview)
        previewLayer = preview

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.session.startRunning()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if session.isRunning {
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.session.stopRunning()
            }
        }
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !hasDelivered,
              let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let code = obj.stringValue,
              !code.isEmpty else { return }
        hasDelivered = true
        session.stopRunning()
        onCodeDetected?(code)
    }
}
#endif
