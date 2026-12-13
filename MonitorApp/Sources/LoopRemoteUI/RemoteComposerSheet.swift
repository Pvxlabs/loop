import LoopCore
import SwiftUI

/// Thumb-friendly task dispatch sheet for `LoopRemote`.
public struct RemoteComposerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: RemoteHubStore

    @State private var title: String = ""
    @State private var prompt: String = ""
    @State private var targetNode: String = "auto"
    @State private var readOnly: Bool = false
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    private let nodeOptions = ["auto", "p620", "imac", "air"]

    public init(store: RemoteHubStore) {
        self.store = store
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("Target") {
                    Picker("Node", selection: $targetNode) {
                        ForEach(nodeOptions, id: \.self) { node in
                            Text(node).tag(node)
                        }
                    }
                    .pickerStyle(.segmented)

                    Toggle("Read-Only Audit", isOn: $readOnly)
                }

                Section("Task") {
                    TextField("Title (optional)", text: $title)
                    TextField("Prompt", text: $prompt, axis: .vertical)
                        .lineLimit(4...10)
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(LoopPalette.error)
                    }
                }
            }
            .navigationTitle("New Task")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Dispatch") {
                        Task { await dispatch() }
                    }
                    .fontWeight(.semibold)
                    .disabled(isSubmitting || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func dispatch() async {
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }

        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let req = RemoteSubmitTaskRequest(
            title: cleanTitle.isEmpty ? nil : cleanTitle,
            prompt: cleanPrompt,
            node: targetNode == "auto" ? nil : targetNode,
            readOnly: readOnly ? true : nil
        )
        do {
            _ = try await store.submitTask(req)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
