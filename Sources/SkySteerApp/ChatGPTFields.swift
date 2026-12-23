import Providers
import SwiftUI

/// Connect a Model with a ChatGPT plan: sign in, choose a model, check it.
struct ChatGPTFields<Check: View>: View {
    @ObservedObject var model: AppModel
    let check: Check

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.medium) {
            if model.signingIn { waiting } else {
                switch model.chatGPT {
                case .signedIn(let account): connected(account)
                case .signedOut(let remembered): signedOut(remembered, text: "Uses your ChatGPT plan. No API key and no separate bill.")
                case .expired(let email): signedOut(email ?? "your account", text: "Your ChatGPT session has ended. Sign in again to go on.")
                }
            }
            if let problem = model.signInProblem { warning(problem) }
        }
        .padding(.leading, Theme.small)
    }

    private var waiting: some View {
        HStack(spacing: Theme.medium) {
            ProgressView().controlSize(.small)
            Text("Finish signing in in your browser.").font(Theme.body).foregroundStyle(Theme.textSecondary)
            Spacer(minLength: 0)
            Button("Cancel", action: model.cancelSignIn).buttonStyle(PillButtonStyle())
        }
        .frame(minHeight: 32)
    }

    @ViewBuilder private func signedOut(_ remembered: String?, text: String) -> some View {
        Text(text).font(Theme.body).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        Button("Sign in with ChatGPT") { model.signIn() }.buttonStyle(PillButtonStyle(kind: .primary, wide: true))
            .accessibilityHint("Opens auth.openai.com in your browser.")
        if let remembered {
            HStack(spacing: Theme.medium) {
                Text("Last used: \(remembered)").font(Theme.caption).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Button("Use Another Account") { model.signIn(another: true) }.buttonStyle(PillButtonStyle())
            }
        }
    }

    @ViewBuilder private func connected(_ account: ChatGPTAccount) -> some View {
        HStack(spacing: Theme.medium) {
            Image(systemName: account.canUsePlan ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(account.canUsePlan ? Theme.success : Theme.warning).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(account.label).font(Theme.label).lineLimit(1).truncationMode(.middle)
                HStack(spacing: Theme.small) {
                    Text(account.canUsePlan ? "Using ChatGPT plan" : "Plan use not allowed").foregroundStyle(Theme.textSecondary)
                    Text("·").foregroundStyle(Theme.textMuted)
                    Link("Manage usage", destination: ChatGPTOAuth.usageURL).foregroundStyle(Theme.accent)
                }
                .font(Theme.caption)
            }
            Spacer(minLength: 0)
            Button("Sign Out", action: model.signOut).buttonStyle(PillButtonStyle())
        }
        if account.canUsePlan { choices } else {
            Text("You are signed in, but did not allow Open Voice Cursor to use your ChatGPT plan.")
                .font(Theme.body).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            Button("Allow Plan Use") { model.signIn() }.buttonStyle(PillButtonStyle(kind: .primary, wide: true))
        }
    }

    @ViewBuilder private var choices: some View {
        HStack(spacing: Theme.medium) {
            Text("Model").font(Theme.body).foregroundStyle(Theme.textSecondary).fixedSize()
            Picker("Model", selection: chosen) {
                if model.draft.chatGPTModel == nil { Text(model.loadingModels ? "Loading…" : "None").tag("") }
                ForEach(offered) { Text($0.name).tag($0.id) }
            }
            .labelsHidden()
            .fixedSize()
            Button(action: model.loadChatGPTModels) { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.plain).foregroundStyle(Theme.textSecondary).disabled(model.loadingModels)
                .help("Ask again which models this account can use").accessibilityLabel("Reload models")
            Spacer(minLength: 0)
            if model.vision != .passed, model.draft.chatGPTModel != nil { check }
        }
        .frame(minHeight: 24)
        if let problem = model.modelsProblem { warning(problem) }
        if case .failed(let problem) = model.vision { warning(problem) }
        if model.draft.chatGPTModel != nil {
            HStack(spacing: Theme.medium) {
                Text("Effort").font(Theme.body).foregroundStyle(Theme.textSecondary).fixedSize()
                Picker("Reasoning effort", selection: $model.draft.effort) {
                    ForEach(model.draft.efforts, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: CGFloat(model.draft.efforts.count) * 64, alignment: .leading)
                .disabled(!model.canChangeEffort)
                .help("Reasoning effort for tasks. Higher is slower and uses more of your plan. Changing it ends a session.")
                Spacer(minLength: 0)
            }
        }
    }

    /// Also the one kept from last time while the list is still on its way.
    private var offered: [ChatGPTModel] {
        guard let kept = model.draft.chatGPTModel, !model.chatGPTModels.contains(where: { $0.id == kept.id }) else { return model.chatGPTModels }
        return [kept] + model.chatGPTModels
    }

    private var chosen: Binding<String> {
        Binding(get: { model.draft.chatGPTModel?.id ?? "" },
                set: { id in if let next = offered.first(where: { $0.id == id }) { model.draft.chatGPTModel = next } })
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(Theme.body).foregroundStyle(Theme.error).fixedSize(horizontal: false, vertical: true)
    }
}
