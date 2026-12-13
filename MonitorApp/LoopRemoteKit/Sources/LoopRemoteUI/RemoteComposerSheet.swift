import LoopCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Signature Loop bold ring glyph matching `LoopRemoteMark` / `AppMark` (`92 / 472` stroke ratio),
/// rendered adaptively in `.primary` (or a custom tint) for buttons and floating pills.
struct LoopRingGlyph: View {
    var size: CGFloat = 16
    var color: Color = .primary

    var body: some View {
        let lineWidth = max(2.2, size * 0.195)
        Circle()
            .stroke(color, lineWidth: lineWidth)
            .frame(width: size - lineWidth, height: size - lineWidth)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Unified Gemini iOS-style single-capsule floating input bar powered by genuine
/// iOS 26 / 27 Liquid Glass (`.glassEffect(.regular.interactive())` inside `GlassEffectContainer`).
/// Hosted inside `.safeAreaBar(edge: .bottom)` for 120Hz keyboard tracking and scroll-edge feathering.
struct RemoteNativeGlassInputBar<LeadingMenuContent: View>: View {
    let placeholder: String
    @Binding var text: String
    var isFocused: FocusState<Bool>.Binding
    var isSubmitting: Bool = false
    var leadingIcon: String? = "plus"
    var leadingActive: Bool = false
    var onLeadingTap: (() -> Void)? = nil
    @ViewBuilder var leadingMenu: () -> LeadingMenuContent
    let onSend: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var canSend: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isSubmitting
    }

    var body: some View {
        GlassEffectContainer {
            HStack(alignment: .bottom, spacing: 10) {
                if LeadingMenuContent.self != EmptyView.self {
                    Menu {
                        leadingMenu()
                    } label: {
                        Image(systemName: leadingIcon ?? "plus")
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(Color.primary.opacity(0.8))
                            .frame(width: 32, height: 32)
                            .contentShape(Circle())
                    }
                    .accessibilityLabel("Actions")
                } else if let leadingIcon, let onLeadingTap {
                    Button {
                        RemoteHaptics.lightImpact()
                        onLeadingTap()
                    } label: {
                        Image(systemName: leadingIcon)
                            .font(.system(size: 17, weight: .medium))
                            .foregroundStyle(leadingActive ? LoopPalette.accent : Color.primary.opacity(0.8))
                            .frame(width: 32, height: 32)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                }

                TextField(placeholder, text: $text, axis: .vertical)
                    .font(.system(size: 16))
                    .foregroundStyle(.primary)
                    .lineLimit(1...5)
                    .focused(isFocused)
                    .padding(.vertical, 6)
                    .padding(.leading, (leadingIcon == nil && LeadingMenuContent.self == EmptyView.self) ? 6 : 0)

                Button {
                    guard canSend else { return }
                    onSend()
                } label: {
                    Group {
                        if isSubmitting {
                            ProgressView()
                                .tint(sendForeground)
                                .scaleEffect(0.75)
                        } else {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(canSend ? sendForeground : Color.secondary)
                        }
                    }
                    .frame(width: 32, height: 32)
                    .background(
                        Circle()
                            .fill(canSend ? sendBackground : Color.primary.opacity(0.08))
                    )
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .accessibilityLabel("Send")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 28, style: .continuous))
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 8)
        .animation(RemoteMotion.snappy, value: canSend)
    }

    private var sendBackground: Color {
        colorScheme == .dark ? Color.white : Color(red: 0.08, green: 0.08, blue: 0.09)
    }

    private var sendForeground: Color {
        colorScheme == .dark ? Color.black : Color.white
    }
}

extension RemoteNativeGlassInputBar where LeadingMenuContent == EmptyView {
    init(
        placeholder: String,
        text: Binding<String>,
        isFocused: FocusState<Bool>.Binding,
        isSubmitting: Bool = false,
        leadingIcon: String? = "plus",
        leadingActive: Bool = false,
        onLeadingTap: (() -> Void)? = nil,
        onSend: @escaping () -> Void
    ) {
        self.placeholder = placeholder
        self._text = text
        self.isFocused = isFocused
        self.isSubmitting = isSubmitting
        self.leadingIcon = leadingIcon
        self.leadingActive = leadingActive
        self.onLeadingTap = onLeadingTap
        self.leadingMenu = { EmptyView() }
        self.onSend = onSend
    }
}

/// Native iOS 26 / 27 task composer sheet:
/// - Presented via standard `.sheet` for receding parent parallax & drag-to-dismiss
/// - Native `NavigationStack` toolbar (`Button(role: .close)` + Read-Only toggle)
/// - Unified Gemini-style Liquid Glass single-capsule bottom input bar.
public struct RemoteComposerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: RemoteHubStore
    private let defaultNode: String
    private let onDispatched: (() -> Void)?

    @State private var title: String = ""
    @State private var prompt: String = ""
    @State private var readOnly: Bool = false
    @State private var showTitleField: Bool = false
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    @FocusState private var promptFocused: Bool

    public init(
        store: RemoteHubStore,
        defaultNode: String = "auto",
        onDispatched: (() -> Void)? = nil
    ) {
        self.store = store
        self.defaultNode = defaultNode
        self.onDispatched = onDispatched
    }

    private var hasDraftContent: Bool {
        !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                RemoteSemanticSurface.canvas.ignoresSafeArea()

                RadialGradient(
                    colors: [
                        LoopPalette.accent.opacity(0.14),
                        Color.blue.opacity(0.07),
                        Color.clear,
                    ],
                    center: UnitPoint(x: 0.5, y: 0.88),
                    startRadius: 20,
                    endRadius: 340
                )
                .ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 16) {
                        Spacer(minLength: 56)

                        LoopRemoteMark(size: 48, flat: false)

                        Text("接下来推进什么任务？")
                            .font(.system(size: 24, weight: .semibold))
                            .tracking(-0.3)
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
            }
            .navigationTitle("Loop")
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
                VStack(spacing: 8) {
                    if showTitleField {
                        GlassEffectContainer {
                            TextField("可选任务标题…", text: $title)
                                .font(.system(size: 14.5, weight: .medium))
                                .padding(.horizontal, 16)
                                .padding(.vertical, 9)
                                .glassEffect(.regular.interactive(), in: .capsule)
                        }
                        .padding(.horizontal, 18)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }

                    RemoteNativeGlassInputBar(
                        placeholder: "派发任务给 Loop…",
                        text: $prompt,
                        isFocused: $promptFocused,
                        isSubmitting: isSubmitting,
                        leadingIcon: showTitleField ? "textformat.abc" : "plus",
                        leadingActive: showTitleField,
                        onLeadingTap: {
                            withAnimation(RemoteMotion.snappy) {
                                showTitleField.toggle()
                            }
                        },
                        onSend: {
                            dispatch()
                        }
                    )
                }
            }
        }
        .interactiveDismissDisabled(hasDraftContent && !isSubmitting)
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                promptFocused = true
            }
        }
    }

    private func dispatch() {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPrompt.isEmpty else { return }

        let targetNode = defaultNode == "auto" ? nil : defaultNode
        let req = RemoteSubmitTaskRequest(
            title: cleanTitle.isEmpty ? nil : cleanTitle,
            prompt: cleanPrompt,
            node: targetNode,
            readOnly: readOnly ? true : nil
        )
        _ = store.dispatchTaskOptimistically(req)
        RemoteHaptics.success()
        onDispatched?()
        dismiss()
    }
}
