import LoopCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Shared Gemini iOS-style floating frosted-glass capsule input used across
/// both the full-screen task composer and the task detail reply dock.
struct RemoteGeminiInputBar: View {
    let placeholder: String
    @Binding var text: String
    var isFocused: FocusState<Bool>.Binding
    var isSubmitting: Bool = false
    var leadingIcon: String? = "plus"
    var leadingActive: Bool = false
    var onLeadingTap: (() -> Void)? = nil
    let onSend: () -> Void

    private var canSend: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSubmitting
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 10) {
            if let leadingIcon, let onLeadingTap {
                Button {
                    triggerLightHaptic()
                    onLeadingTap()
                } label: {
                    Image(systemName: leadingIcon)
                        .font(.system(size: 17, weight: .regular))
                        .foregroundStyle(leadingActive ? LoopPalette.accent : Color.primary.opacity(0.75))
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
            }

            TextField(placeholder, text: $text, axis: .vertical)
                .font(.system(size: 16))
                .foregroundStyle(.primary)
                .lineLimit(1...5)
                .focused(isFocused)
                .padding(.vertical, 6)
                .padding(.leading, leadingIcon == nil ? 6 : 0)

            Button {
                guard canSend else { return }
                onSend()
            } label: {
                Group {
                    if isSubmitting {
                        ProgressView()
                            .tint(.white)
                            .scaleEffect(0.75)
                    } else {
                        Image(systemName: "arrow.up")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(canSend ? Color.white : Color.secondary)
                    }
                }
                .frame(width: 32, height: 32)
                .background(
                    Circle()
                        .fill(canSend ? Color(red: 0.08, green: 0.08, blue: 0.09) : Color.primary.opacity(0.07))
                )
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 28, style: .continuous)
                        .fill(surfaceFill.opacity(0.74))
                )
                .shadow(color: .black.opacity(0.09), radius: 18, y: 6)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75)
        )
        .animation(.snappy(duration: 0.18), value: canSend)
    }

    private var surfaceFill: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        LoopPalette.surface
        #endif
    }

    private func triggerLightHaptic() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }
}

/// Full-screen Gemini iOS-inspired task composer:
/// instant keyboard focus, ambient glow, centered Loop mark & prompt headline,
/// automatic hub/Skills routing (all tasks dispatched as `auto`), and unified Gemini glass input capsule.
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

    public var body: some View {
        ZStack {
            canvasBackground.ignoresSafeArea()

            RadialGradient(
                colors: [
                    LoopPalette.accent.opacity(0.16),
                    Color.blue.opacity(0.08),
                    Color.clear,
                ],
                center: UnitPoint(x: 0.5, y: 0.88),
                startRadius: 20,
                endRadius: 340
            )
            .ignoresSafeArea()

            VStack(spacing: 0) {
                topChrome

                Spacer(minLength: 16)

                VStack(spacing: 14) {
                    LoopRemoteMark(size: 48, flat: false)

                    Text("接下来推进什么任务？")
                        .font(.system(size: 25, weight: .semibold))
                        .tracking(-0.3)
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, 24)

                if let errorMessage {
                    Text(errorMessage)
                        .font(.system(size: 13))
                        .foregroundStyle(LoopPalette.error)
                        .padding(.top, 12)
                        .padding(.horizontal, 24)
                }

                Spacer(minLength: 20)

                VStack(spacing: 10) {
                    if showTitleField {
                        TextField("可选任务标题…", text: $title)
                            .font(.system(size: 14.5, weight: .medium))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .background(
                                Capsule()
                                    .fill(.ultraThinMaterial)
                                    .overlay(Capsule().fill(surfaceFill.opacity(0.68)))
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75)
                            )
                            .padding(.horizontal, 18)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }

                    RemoteGeminiInputBar(
                        placeholder: "派发任务给 Loop…",
                        text: $prompt,
                        isFocused: $promptFocused,
                        isSubmitting: isSubmitting,
                        leadingIcon: showTitleField ? "textformat.abc" : "plus",
                        leadingActive: showTitleField,
                        onLeadingTap: {
                            withAnimation(.snappy(duration: 0.2)) {
                                showTitleField.toggle()
                            }
                        },
                        onSend: {
                            Task { await dispatch() }
                        }
                    )
                    .padding(.horizontal, 16)
                }
                .padding(.bottom, 12)
            }
        }
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
                promptFocused = true
            }
        }
    }

    // MARK: - Top Bar

    private var topChrome: some View {
        HStack {
            Button {
                triggerLightHaptic()
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 40, height: 40)
                    .background(LinearGlassCircle())
            }
            .buttonStyle(.plain)

            Spacer()

            Text("Loop")
                .font(.system(size: 16.5, weight: .semibold))
                .foregroundStyle(.primary)

            Spacer()

            Button {
                triggerLightHaptic()
                withAnimation(.snappy(duration: 0.2)) {
                    readOnly.toggle()
                }
            } label: {
                Image(systemName: readOnly ? "lock.fill" : "lock.open")
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(readOnly ? LoopPalette.warning : Color.primary)
                    .frame(width: 40, height: 40)
                    .background(LinearGlassCircle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Read-only mode")
        }
        .padding(.horizontal, 18)
        .padding(.top, 10)
    }

    private var canvasBackground: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        LoopPalette.canvas
        #endif
    }

    private var surfaceFill: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        LoopPalette.surface
        #endif
    }

    private func triggerLightHaptic() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }

    private func dispatch() async {
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }

        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        // Always dispatch with `node: nil` (Auto) so the Loop Hub routes
        // automatically according to workspace & Skills rules.
        let req = RemoteSubmitTaskRequest(
            title: cleanTitle.isEmpty ? nil : cleanTitle,
            prompt: cleanPrompt,
            node: nil,
            readOnly: readOnly ? true : nil
        )
        do {
            _ = try await store.submitTask(req)
            #if os(iOS)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            #endif
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
