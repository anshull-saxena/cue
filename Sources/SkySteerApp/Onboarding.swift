import SwiftUI

/// First screen and Settings in one. Nothing is requested until the user chooses it, and the two things that
/// send data, checking the model and rehearsing, each say what they send next to their own button.
struct ConnectView: View {
    @ObservedObject var model: AppModel
    let start: () -> Void
    @FocusState private var keyFocused: Bool
    /// Nil until the user opens or closes the list; until then it opens when one of its permissions was refused.
    @State private var optionalAccess: Bool?

    var body: some View {
        Form {
            // First, because macOS may want SkySteer reopened, which clears a pasted key.
            Section { row(.screen) }
            Section("OpenAI") {
                SecureField("API key", text: $model.draft.key, prompt: Text("Kept in memory until you quit"))
                    .focused($keyFocused)
                if usesEnvironmentKey {
                    caption("Using \(ProviderDraft.environmentName) from the environment.")
                }
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Button("Check Model") { Task { await model.verifyModel() } }
                            .keyboardShortcut(model.vision == .passed ? nil : .defaultAction)
                            .disabled(model.vision == .checking)
                        visionStatus
                        Spacer()
                        if !model.draft.key.isEmpty { Button("Forget Key", action: model.forgetKey).controlSize(.small) }
                    }
                    caption("Sends synthetic test images to \(ProviderDraft.host), never your screen. Starting a session, opening "
                            + "the task field or turning on Talk may send another. Requests may cost money.")
                }
                DisclosureGroup("Model: \(model.draft.model)") {
                    TextField("Model", text: $model.draft.model, prompt: Text("A model that can read images"))
                }
            }
            Section("Rehearsal") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        // Never the default button: Return alone must not start sharing the screen.
                        Button("Start Rehearsal", action: start)
                            .buttonStyle(.borderedProminent)
                            .disabled(model.vision != .passed || model.starting)
                        if model.starting { ProgressView().controlSize(.small) }
                        Spacer()
                        if model.mode != .idle { Button("End Session", action: model.endSession) }
                    }
                    if let notice = model.notice {
                        Text(notice).font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                    caption("Captures your main display. Each task sends screenshots, your words and recent results to "
                            + "\(ProviderDraft.host), which may cost money, and previews one step without clicking or typing.")
                }
            }
            Section {
                DisclosureGroup(isExpanded: optionalExpanded) {
                    ForEach(Permission.allCases.filter { $0 != .screen }) { row($0) }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("For Execute and Talk")
                        caption("Off until you turn them on in the capsule. Execute sends real clicks and keys. "
                                + "Talk uploads what you say.")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .frame(minHeight: 400, idealHeight: 560)
        .onAppear { keyFocused = model.draft.key.isEmpty && !usesEnvironmentKey }
        .task {
            // Look without prompting; asking happens only when the user presses Allow.
            await model.refreshPermissions()
        }
    }

    private var usesEnvironmentKey: Bool {
        model.draft.key.isEmpty && model.draft.resolvedKey(environment: model.environment) != nil
    }

    private var optionalExpanded: Binding<Bool> {
        Binding(get: { optionalAccess ?? Permission.allCases.contains { $0 != .screen && model.wasRefused($0) } },
                set: { optionalAccess = $0 })
    }

    private func row(_ permission: Permission) -> some View {
        PermissionRow(permission: permission, granted: model.permissions[permission], refused: model.wasRefused(permission),
                      ask: { Task { await model.check(permission, request: true) } },
                      open: { model.openSettings(for: permission) })
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var visionStatus: some View {
        switch model.vision {
        case .unchecked: EmptyView()
        case .checking: ProgressView().controlSize(.small)
        case .passed: Label("Can see and point", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed(let text): Text(text).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// One permission with the one thing to do about it: ask, or after a refusal, which macOS asks about only once, go to
/// System Settings.
struct PermissionRow: View {
    let permission: Permission
    let granted: Bool?
    let refused: Bool
    let ask: () -> Void
    let open: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: granted == true ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(granted == true ? Color.green : Color.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(permission.title)
                if granted != true {
                    Text(refused ? "Already on in System Settings? Quit and reopen SkySteer." : permission.purpose)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityValue(granted == true ? "Allowed" : granted == false ? "Not allowed" : "Not checked")
            Spacer()
            if granted != true {
                Button(refused ? "Open System Settings" : "Allow…", action: refused ? open : ask).controlSize(.small)
                    .accessibilityLabel(refused ? "Open System Settings for \(permission.title)" : "Allow \(permission.title)")
            }
        }
    }
}
