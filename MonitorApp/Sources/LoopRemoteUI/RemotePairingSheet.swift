import LoopCore
import SwiftUI

/// Hub pairing sheet supporting `loop-remote://pair?...` QR payloads or manual Tailnet HTTPS + Token.
public struct RemotePairingSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: RemoteHubStore

    @State private var payloadInput: String = ""
    @State private var endpoint: String
    @State private var token: String = ""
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
                Section("Quick Pair") {
                    TextField("loop-remote://pair?endpoint=...&token=...", text: $payloadInput)
                        .font(.caption.monospaced())
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                    if !payloadInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button("Apply Pairing Payload") {
                            Task { await pairWithPayload() }
                        }
                        .disabled(isTesting)
                    }
                }

                Section("Hub Connection") {
                    TextField("https://workstation-p620.tail691100.ts.net:18789", text: $endpoint)
                        .font(.caption.monospaced())
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        #endif
                    SecureField("Bearer Token", text: $token)
                        .font(.caption.monospaced())
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(LoopPalette.error)
                    }
                }

                if store.isPaired {
                    Section {
                        Button("Disconnect Hub", role: .destructive) {
                            store.unpair()
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle("Hub Pairing")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isTesting ? "Connecting…" : "Connect") {
                        Task { await pairManually() }
                    }
                    .fontWeight(.semibold)
                    .disabled(
                        isTesting
                            || endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                }
            }
        }
    }

    private func pairWithPayload() async {
        isTesting = true
        errorMessage = nil
        defer { isTesting = false }
        do {
            try await store.pair(payloadString: payloadInput)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func pairManually() async {
        isTesting = true
        errorMessage = nil
        defer { isTesting = false }
        do {
            try await store.pair(endpoint: endpoint, token: token)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
