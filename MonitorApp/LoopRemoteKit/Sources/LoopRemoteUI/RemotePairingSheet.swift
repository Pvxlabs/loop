import LoopCore
import SwiftUI
#if os(iOS)
import AVFoundation
import UIKit
#endif

/// Minimalist Hub pairing experience supporting:
/// 1. Live camera QR code scan (`loop-remote://pair?...` or JSON payload)
/// 2. One-tap clipboard paste
/// 3. Manual Tailnet HTTPS endpoint + Bearer Token entry.
public struct RemotePairingSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: RemoteHubStore

    @State private var endpoint: String
    @State private var token: String = ""
    @State private var showManualFields: Bool = false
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
        ZStack {
            canvasBackground.ignoresSafeArea()

            VStack(spacing: 0) {
                // Top bar
                HStack {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 38, height: 38)
                            .background(LinearGlassCircle())
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Text("Pair Hub")
                        .font(.system(size: 16.5, weight: .semibold))
                        .foregroundStyle(.primary)

                    Spacer()

                    Color.clear.frame(width: 38, height: 38)
                }
                .padding(.horizontal, 18)
                .padding(.top, 12)
                .padding(.bottom, 10)

                ScrollView {
                    VStack(spacing: 22) {
                        VStack(spacing: 12) {
                            LoopRemoteMark(size: 56, flat: false)

                            Text("Connect to P620 Hub")
                                .font(.system(size: 21, weight: .bold))
                                .tracking(-0.2)
                                .foregroundStyle(.primary)
                        }
                        .padding(.top, 14)

                        // Primary QR scan + Clipboard paste actions
                        VStack(spacing: 10) {
                            #if os(iOS)
                            Button {
                                triggerLightHaptic()
                                showScanner = true
                            } label: {
                                HStack(spacing: 9) {
                                    Image(systemName: "qrcode.viewfinder")
                                        .font(.system(size: 17, weight: .medium))
                                    Text("Scan Pairing QR")
                                        .font(.system(size: 15.5, weight: .semibold))
                                }
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 13)
                                .background(
                                    Capsule()
                                        .fill(Color(red: 0.08, green: 0.08, blue: 0.09))
                                )
                            }
                            .buttonStyle(.plain)
                            .disabled(isTesting)

                            Button {
                                triggerLightHaptic()
                                pasteFromClipboard()
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "doc.on.clipboard")
                                        .font(.system(size: 15, weight: .medium))
                                    Text("Paste Pairing Link")
                                        .font(.system(size: 15, weight: .medium))
                                }
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(
                                    Capsule()
                                        .fill(Color.primary.opacity(0.055))
                                )
                                .overlay(
                                    Capsule()
                                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
                                )
                            }
                            .buttonStyle(.plain)
                            .disabled(isTesting)
                            #endif
                        }
                        .padding(.horizontal, 20)

                        if let errorMessage {
                            Text(errorMessage)
                                .font(.system(size: 13))
                                .foregroundStyle(LoopPalette.error)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 24)
                        }

                        // Collapsible Manual Configuration
                        VStack(alignment: .leading, spacing: 12) {
                            Button {
                                withAnimation(.snappy(duration: 0.22)) {
                                    showManualFields.toggle()
                                }
                            } label: {
                                HStack {
                                    Text("Manual Tailnet Configuration")
                                        .font(.system(size: 14, weight: .medium))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .rotationEffect(.degrees(showManualFields ? 180 : 0))
                                }
                                .padding(.vertical, 4)
                            }
                            .buttonStyle(.plain)

                            if showManualFields {
                                VStack(spacing: 10) {
                                    TextField("https://workstation-p620.tail691100.ts.net:18789", text: $endpoint)
                                        .font(.system(size: 13.5, design: .monospaced))
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 11)
                                        .background(fieldBackground)
                                        #if os(iOS)
                                        .textInputAutocapitalization(.never)
                                        .autocorrectionDisabled()
                                        .keyboardType(.URL)
                                        #endif

                                    SecureField("Bearer Token", text: $token)
                                        .font(.system(size: 13.5, design: .monospaced))
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 11)
                                        .background(fieldBackground)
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
                                                    .tint(.white)
                                                    .scaleEffect(0.8)
                                            }
                                            Text(isTesting ? "Connecting…" : "Connect")
                                                .font(.system(size: 15, weight: .semibold))
                                        }
                                        .foregroundStyle(.white)
                                        .frame(maxWidth: .infinity)
                                        .padding(.vertical, 12)
                                        .background(
                                            Capsule()
                                                .fill(canConnectManually ? LoopPalette.accent : Color.primary.opacity(0.18))
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(!canConnectManually || isTesting)
                                }
                                .transition(.opacity.combined(with: .move(edge: .top)))
                            }
                        }
                        .padding(16)
                        .background(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(Color.primary.opacity(0.035))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
                        )
                        .padding(.horizontal, 20)

                        if store.isPaired {
                            Button {
                                store.unpair()
                                dismiss()
                            } label: {
                                Text(store.isDemoMode ? "Exit Demo Preview" : "Disconnect Hub")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(LoopPalette.error)
                                    .padding(.vertical, 10)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.bottom, 32)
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

    private var canConnectManually: Bool {
        !endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var fieldBackground: some View {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(canvasBackground)
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.75)
            )
    }

    private var canvasBackground: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        LoopPalette.canvas
        #endif
    }

    private func triggerLightHaptic() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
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
            #if os(iOS)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            #endif
            dismiss()
        } catch {
            #if os(iOS)
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            #endif
            errorMessage = error.localizedDescription
        }
    }

    private func pairManually() async {
        isTesting = true
        errorMessage = nil
        defer { isTesting = false }
        do {
            try await store.pair(endpoint: endpoint, token: token)
            #if os(iOS)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            #endif
            dismiss()
        } catch {
            #if os(iOS)
            UINotificationFeedbackGenerator().notificationOccurred(.error)
            #endif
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
        ZStack {
            Color.black.ignoresSafeArea()

            if let unavailableReason {
                VStack(spacing: 14) {
                    Image(systemName: "camera.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(.white.opacity(0.6))
                    Text(unavailableReason)
                        .font(.system(size: 15))
                        .foregroundStyle(.white.opacity(0.85))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
            } else {
                QRCodeCameraPreview(
                    onCodeDetected: { code in
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        onScan(code)
                    },
                    onUnavailable: { reason in
                        unavailableReason = reason
                    }
                )
                .ignoresSafeArea()

                // Minimalist viewfinder reticle
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.85), lineWidth: 2)
                    .frame(width: 240, height: 240)
            }

            VStack {
                HStack {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .background(Circle().fill(.ultraThinMaterial))
                    }
                    .buttonStyle(.plain)
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)

                Spacer()

                Text("Scan Loop Hub QR Code")
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Color.black.opacity(0.55)))
                    .padding(.bottom, 36)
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
            onUnavailable?("Camera unavailable on this device. Use Paste Pairing Link or Manual Configuration.")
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
