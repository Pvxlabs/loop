import LoopCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Genuine iOS 26 / 27 Liquid Glass bottom input bar powered by `GlassEffectContainer`,
/// `.glassEffect(.regular.interactive())`, and `.buttonStyle(.glassProminent)`.
/// Designed to be hosted inside `.safeAreaBar(edge: .bottom)` for native scroll-edge
/// feathering and 120Hz UIKit keyboard tracking.
struct RemoteNativeGlassInputBar: View {
    let placeholder: String
    @Binding var text: String
    var isFocused: FocusState<Bool>.Binding
    var isSubmitting: Bool = false
    var leadingIcon: String? = nil
    var leadingAccessibilityLabel: String = "Options"
    var leadingActive: Bool = false
    var onLeadingTap: (() -> Void)? = nil
    let onSend: () -> Void

    private var canSend: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSubmitting
    }

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(alignment: .bottom, spacing: 8) {
                if let leadingIcon, let onLeadingTap {
                    Button {
                        RemoteHaptics.lightImpact()
                        onLeadingTap()
                    } label: {
                        Image(systemName: leadingIcon)
                            .font(.system(size: 16, weight: .medium))
                            .foregroundStyle(leadingActive ? LoopPalette.accent : Color.primary)
                            .frame(width: 24, height: 24)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .clipShape(Circle())
                    .accessibilityLabel(leadingAccessibilityLabel)
                }

                HStack(alignment: .bottom, spacing: 8) {
                    TextField(placeholder, text: $text, axis: .vertical)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .lineLimit(1...5)
                        .focused(isFocused)
                        .padding(.leading, 10)
                        .padding(.vertical, 6)

                    Button {
                        guard canSend else { return }
                        onSend()
                    } label: {
                        Group {
                            if isSubmitting {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "arrow.up")
                                    .font(.system(size: 14, weight: .bold))
                            }
                        }
                        .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.glassProminent)
                    .buttonBorderShape(.circle)
                    .clipShape(Circle())
                    .tint(canSend ? LoopPalette.accent : Color.secondary.opacity(0.35))
                    .disabled(!canSend)
                    .accessibilityLabel("Send")
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
                .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 22, style: .continuous))
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 4)
        .padding(.bottom, 8)
    }
}

/// Native iOS 26 / 27 task composer sheet:
/// - Presented via standard `.sheet` for receding parent parallax & drag-to-dismiss
/// - Native `NavigationStack` toolbar (`Button(role: .close)` + Read-Only toggle)
/// - Native `.safeAreaBar(edge: .bottom)` Liquid Glass input capsule with automatic Hub routing.
public struct RemoteComposerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: RemoteHubStore

    @State private var title: String = ""
    @State private var prompt: String = ""
    @State private var readOnly: Bool = false
    @State private var showTitleField: Bool = false
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    @FocusState private var promptFocused: Bool

    public init(store: RemoteHubStore, defaultNode: String = "auto") {
        self.store = store
    }

    private var hasDraftContent: Bool {
        !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    Spacer(minLength: 40)

                    LoopRemoteMark(size: 52, flat: false)

                    Text("接下来推进什么任务？")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)

                    if readOnly {
                        Label("Read-Only Audit Mode", systemImage: "lock.fill")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(LoopPalette.warning)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Capsule().fill(LoopPalette.warning.opacity(0.12)))
                            .transition(.scale.combined(with: .opacity))
                    }

                    if showTitleField {
                        TextField("可选任务标题（6–16 字动词开头）", text: $title)
                            .font(.subheadline)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(RemoteSemanticSurface.elevatedCard)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                            )
                            .padding(.horizontal, 20)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }

                    if let errorMessage {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(LoopPalette.error)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(RemoteSemanticSurface.groupedCanvas.ignoresSafeArea())
            .navigationTitle("New Task")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .close) {
                        dismiss()
                    }
                }

                ToolbarItem(placement: .primaryAction) {
                    Button {
                        RemoteHaptics.lightImpact()
                        withAnimation(RemoteMotion.snappy) {
                            readOnly.toggle()
                        }
                    } label: {
                        Label(
                            readOnly ? "Read-Only On" : "Read-Only Off",
                            systemImage: readOnly ? "lock.fill" : "lock.open"
                        )
                    }
                    .tint(readOnly ? LoopPalette.warning : nil)
                }
            }
            .safeAreaBar(edge: .bottom) {
                RemoteNativeGlassInputBar(
                    placeholder: "派发任务给 Loop…",
                    text: $prompt,
                    isFocused: $promptFocused,
                    isSubmitting: isSubmitting,
                    leadingIcon: showTitleField ? "textformat.abc" : "plus",
                    leadingAccessibilityLabel: "Toggle optional title",
                    leadingActive: showTitleField,
                    onLeadingTap: {
                        withAnimation(RemoteMotion.snappy) {
                            showTitleField.toggle()
                        }
                    },
                    onSend: {
                        Task { await dispatch() }
                    }
                )
            }
        }
        .interactiveDismissDisabled(hasDraftContent && !isSubmitting)
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                promptFocused = true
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
            node: nil,
            readOnly: readOnly ? true : nil
        )
        do {
            _ = try await store.submitTask(req)
            RemoteHaptics.success()
            dismiss()
        } catch {
            RemoteHaptics.error()
            errorMessage = error.localizedDescription
        }
    }
}
