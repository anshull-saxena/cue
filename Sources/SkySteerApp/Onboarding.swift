import Providers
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
        VStack(spacing: 0) {
            header
            Form {
                // First, because macOS may want SkySteer reopened, which clears a pasted key.
                Section { row(.screen, step: mark(1)) }
                Section {
                    HStack {
                        title("OpenAI", mark(2))
                        Spacer()
                        if !model.draft.key.isEmpty { Button("Forget Key", action: model.forgetKey).controlSize(.small) }
                    }
                    SecureField("API key", text: $model.draft.key, prompt: Text("Kept in memory until you quit"))
                        .textFieldStyle(.roundedBorder)
                        .focused($keyFocused)
                    if usesEnvironmentKey {
                        caption("Using \(ProviderDraft.environmentName) from the environment.")
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            checkButton
                            visionStatus
                        }
                        fact("photo", "Sends synthetic test images to \(ProviderDraft.host), never your screen. Starting a session, "
                             + "opening the task field or turning on Talk may send another.")
                        fact("dollarsign.circle", "Requests may cost money.")
                    }
                    DisclosureGroup("Model: \(model.draft.model)" + (model.draft.executeSpeed == .quick ? " · Quick Execute" : "")) {
                        ModelOptions(model: model)
                    }
                }
                Section {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            title("Rehearsal", mark(3))
                            Spacer()
                            if model.starting { ProgressView().controlSize(.small) }
                            if model.mode != .idle { Button("End Session", action: model.endSession) }
                            startButton
                        }
                        if let notice = model.notice {
                            Text(notice).font(.callout).fixedSize(horizontal: false, vertical: true)
                        }
                        // Right after the start the notice says the same.
                        if model.notice != AppModel.rehearsalNotice {
                            fact("display", "Captures your main display. Each task sends screenshots, your words and recent results to "
                                 + "\(ProviderDraft.host), which may cost money.")
                            fact("eye", "Previews one step without clicking or typing.")
                        }
                    }
                }
                Section {
                    DisclosureGroup(isExpanded: optionalExpanded) {
                        ForEach(Permission.allCases.filter { $0 != .screen }) { row($0) }
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("For Execute and Talk")
                            caption("Off by default. Execute sends real clicks and keys. Talk uploads what you say.")
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 8, for: .scrollContent)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(width: 480)
        .frame(minHeight: 560)
        .onAppear { keyFocused = model.draft.key.isEmpty && !usesEnvironmentKey }
        .task {
            // Look without prompting; asking happens only when the user presses Allow.
            await model.refreshPermissions()
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            BrandMark()
            VStack(alignment: .leading, spacing: 2) {
                Text("SkySteer").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text("Give your Mac a task. Start with a preview.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
    }

    /// Where the user is: what is done, the one thing to do next, and what comes after.
    private func mark(_ step: Int) -> StepMark.State {
        let done = [model.permissions[.screen] == true, model.vision == .passed, model.hasLive]
        // Execute is running, not a rehearsal.
        if step == 3, model.execute { return .later(step) }
        if done[step - 1] { return .done }
        return done.firstIndex(of: false) == step - 1 ? .next(step) : .later(step)
    }

    private func title(_ text: String, _ state: StepMark.State) -> some View {
        HStack(spacing: 8) {
            StepMark(state: state)
            Text(text).font(.headline)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
        .accessibilityValue(state.spoken)
    }

    /// Return checks the model at any time. macOS paints such a button blue, so while Screen Recording is still to be
    /// allowed it wears a plain style: checking first is possible, but a restart would lose the key and the check.
    @ViewBuilder private var checkButton: some View {
        let button = Button("Check Model") { Task { await model.verifyModel() } }
            .keyboardShortcut(model.vision == .passed ? nil : .defaultAction)
            .disabled(model.vision == .checking)
        if mark(1).isNext { button.buttonStyle(CapsuleButtonStyle()) } else { button }
    }

    /// Blue only when it is the next step. Never the default button: Return alone must not start sharing the screen.
    @ViewBuilder private var startButton: some View {
        let button = Button("Start Rehearsal", action: start).disabled(model.vision != .passed || model.starting)
        if mark(3).isNext { button.buttonStyle(.borderedProminent) } else { button }
    }

    /// One thing to know before pressing the button above it.
    private func fact(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol).font(.caption).foregroundStyle(.secondary).frame(width: 16).accessibilityHidden(true)
            caption(text)
        }
    }

    private var usesEnvironmentKey: Bool {
        model.draft.key.isEmpty && model.draft.resolvedKey(environment: model.environment) != nil
    }

    private var optionalExpanded: Binding<Bool> {
        Binding(get: { optionalAccess ?? Permission.allCases.contains { $0 != .screen && model.wasRefused($0) } },
                set: { optionalAccess = $0 })
    }

    private func row(_ permission: Permission, step: StepMark.State? = nil) -> some View {
        PermissionRow(permission: permission, step: step, granted: model.permissions[permission], refused: model.wasRefused(permission),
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
        case .passed: verdict("Can see and point", "checkmark.circle.fill", .green)
        case .failed(let text): verdict(text, "exclamationmark.triangle.fill", .red)
        }
    }

    /// The color is on the symbol, so the words stay readable in light and dark.
    private func verdict(_ text: String, _ symbol: String, _ color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: symbol).foregroundStyle(color).accessibilityHidden(true)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// What is behind the folded model line: its name, and how long it may reason in Execute.
struct ModelOptions: View {
    @ObservedObject var model: AppModel

    var body: some View {
        TextField("Model", text: $model.draft.model, prompt: Text("A model that can read images"))
        VStack(alignment: .leading, spacing: 5) {
            Picker("Execute speed", selection: $model.draft.executeSpeed) {
                Text("Standard").tag(ExecuteSpeed.standard)
                Text("Quick").tag(ExecuteSpeed.quick)
            }
            .pickerStyle(.segmented)
            .disabled(!model.canChangeSpeed)
            Text(model.canChangeSpeed
                 ? "Quick skips reasoning and may make more mistakes on complex tasks. Some models don’t support it. "
                    + "Changing speed ends this session."
                 : "You can change speed once the check or start has finished.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A numbered dot that turns into a check.
struct StepMark: View {
    enum State: Equatable {
        case done, next(Int), later(Int)

        var isNext: Bool {
            if case .next = self { return true }
            return false
        }

        var spoken: String {
            switch self {
            case .done: return "Done"
            case .next: return "Next step"
            case .later: return "Not done yet"
            }
        }
    }

    let state: State

    var body: some View {
        Group {
            switch state {
            case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .next(let step): Image(systemName: "\(step).circle.fill").symbolRenderingMode(.palette)
                .foregroundStyle(.white, Color.accentColor)
            case .later(let step): Image(systemName: "\(step).circle").foregroundStyle(.secondary)
            }
        }
        .font(.title3)
        .accessibilityHidden(true)
    }
}

/// One permission with the one thing to do about it: ask, or after a refusal, which macOS asks about only once, go to
/// System Settings.
struct PermissionRow: View {
    let permission: Permission
    /// Set for the one that is a step of its own.
    var step: StepMark.State?
    let granted: Bool?
    let refused: Bool
    let ask: () -> Void
    let open: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            if let step { StepMark(state: step) } else {
                Image(systemName: granted == true ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(granted == true ? Color.green : Color.secondary)
                    .accessibilityHidden(true)
            }
            if let step {
                // Read out like the titles of the other steps.
                VStack(alignment: .leading, spacing: 2) {
                    Text(permission.title).font(.headline)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityValue(step.spoken)
                    explanation
                }
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text(permission.title)
                    explanation
                }
                .accessibilityElement(children: .combine)
                .accessibilityValue(granted == true ? "Allowed" : granted == false ? "Not allowed" : "Not checked")
            }
            Spacer()
            if granted != true {
                if step?.isNext == true { button.buttonStyle(.borderedProminent) } else { button }
            }
        }
    }

    @ViewBuilder private var explanation: some View {
        if granted != true {
            Text(refused ? "Already on in System Settings? Quit and reopen SkySteer." : permission.purpose)
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var button: some View {
        Button(refused ? "Open System Settings" : "Allow…", action: refused ? open : ask).controlSize(.small)
            .accessibilityLabel(refused ? "Open System Settings for \(permission.title)" : "Allow \(permission.title)")
    }
}
