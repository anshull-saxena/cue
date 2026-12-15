import SwiftUI

/// First screen: two ways in, neither of which asks for anything up front.
struct WelcomeView: View {
    let tryDemo: () -> Void
    let connect: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("SkySteer").font(.largeTitle.bold())
            Text("Tell your Mac what to do by typing or talking. SkySteer re-checks the live screen before every click.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            entry(title: "Connect OpenAI", symbol: "key",
                  text: "Paste your OpenAI key and see where your data goes, then check permissions. Starts in rehearsal.",
                  action: connect)
            entry(title: "Try Offline Demo", symbol: "play.rectangle",
                  text: "No permissions, no key, no network. A scripted replay on a simulated desktop.",
                  action: tryDemo)
        }
        .padding(24)
        .frame(width: 460)
    }

    private func entry(title: String, symbol: String, text: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: symbol).font(.title2).frame(width: 28)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline)
                    Text(text).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }
            .padding(12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
        .accessibilityHint(text)
    }
}

/// Connect a Model, which doubles as Settings: provider, key, vision check and permission checklist.
struct ConnectView: View {
    @ObservedObject var model: AppModel
    let tryDemo: () -> Void

    var body: some View {
        Form {
            providerSection
            Section("Check the model") {
                HStack {
                    Button("Check Model") { Task { await model.verifyModel() } }
                        .disabled(model.vision == .checking)
                    visionStatus
                }
                Text("Sends one synthetic test image, never your screen, to confirm the model can point at things.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Permissions") {
                ForEach(Permission.allCases) { permission in
                    PermissionRow(permission: permission, granted: model.permissions[permission],
                                  check: { Task { await model.check(permission, request: true) } },
                                  open: { model.openSettings(for: permission) })
                }
                ForEach(model.fallbacks, id: \.self) { note in
                    Label(note, systemImage: "arrow.uturn.right").font(.caption)
                }
                Text("Revoke any of these later in System Settings > Privacy & Security.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Start") {
                HStack {
                    Button("Start Rehearsal") { Task { await model.startRehearsal() } }
                        .disabled(model.vision != .passed || model.starting)
                    Button("Try Offline Demo", action: tryDemo)
                    Spacer()
                    if model.mode != .idle { Button("End Session", action: model.endSession) }
                }
                Text("Rehearsal shows what SkySteer would do and sends no input. Turn on Execute from the capsule.")
                    .font(.caption).foregroundStyle(.secondary)
                if let notice = model.notice { Text(notice).font(.caption) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .frame(minHeight: 560)
        .task {
            // Look without prompting; asking happens only when the user presses Allow.
            for permission in Permission.allCases where model.permissions[permission] == nil {
                await model.check(permission, request: false)
            }
        }
    }

    private var providerSection: some View {
        Section("OpenAI") {
            TextField("Model", text: $model.draft.model, prompt: Text("A model that can read images"))
            SecureField("API key", text: $model.draft.key, prompt: Text("Kept in memory until you quit"))
            let name = ProviderDraft.environmentName
            Group {
                if model.draft.key.isEmpty, model.environment[name]?.isEmpty == false {
                    Text("Using \(name) from the environment.")
                } else {
                    Text("Or launch SkySteer with \(name) set.")
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            Label(destination, systemImage: "network").font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            if !model.draft.key.isEmpty { Button("Forget Key", action: model.forgetKey) }
        }
    }

    private var destination: String {
        "Your key, screenshots of your main display, your task and recent results will be sent to "
            + "\(ProviderDraft.host). Talk audio goes there too, only while Talk is on. "
            + "Requests may cost money on your account. Nothing is sent until you start."
    }

    @ViewBuilder private var visionStatus: some View {
        switch model.vision {
        case .unchecked: Text("Not checked").foregroundStyle(.secondary)
        case .checking: ProgressView().controlSize(.small)
        case .passed: Label("Can see and point", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed(let text): Text(text).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct PermissionRow: View {
    let permission: Permission
    let granted: Bool?
    let check: () -> Void
    let open: () -> Void

    var body: some View {
        HStack(alignment: .top) {
            Image(systemName: granted == true ? "checkmark.circle.fill" : granted == false ? "xmark.circle" : "questionmark.circle")
                .foregroundStyle(granted == true ? Color.green : granted == false ? Color.orange : Color.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(permission.title)
                Text(permission.purpose).font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityValue(granted == true ? "Allowed" : granted == false ? "Not allowed" : "Not checked")
            Spacer()
            if granted != true {
                Button("Allow…", action: check).controlSize(.small)
                Button("Open Settings", action: open).controlSize(.small)
            }
        }
    }
}
