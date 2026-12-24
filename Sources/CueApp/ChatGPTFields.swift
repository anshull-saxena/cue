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
            if let problem = model.signInProblem { ProblemText(text: problem) }
        }
    }

    @ViewBuilder private var waiting: some View {
        HStack(spacing: Theme.medium) {
            ProgressView().controlSize(.small)
            Text("Finish signing in in your browser.").font(Theme.body).foregroundStyle(Theme.textSecondary)
            Spacer(minLength: 0)
            Button("Cancel", action: model.cancelSignIn).buttonStyle(CueButtonStyle())
        }
        .frame(minHeight: 32)
        // OpenAI shows some refusals only in the browser, so Cue never hears of them.
        if model.canRegisterAnew {
            HStack(spacing: Theme.medium) {
                Text("Does the page say that Cue is only for members of a workspace? Connect this account as a new one.")
                    .font(Theme.caption).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button("Use Another Account") { model.signIn(another: true) }.buttonStyle(CueButtonStyle())
            }
        }
    }

    @ViewBuilder private func signedOut(_ remembered: String?, text: String) -> some View {
        Text(text).font(Theme.body).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
        Button("Sign in with ChatGPT") { model.signIn() }.buttonStyle(CueButtonStyle(kind: .primary, wide: true))
            .accessibilityHint("Opens auth.openai.com in your browser.")
        if let remembered {
            HStack(spacing: Theme.medium) {
                Text("Last used: \(remembered)").font(Theme.caption).foregroundStyle(Theme.textSecondary).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                Button("Use Another Account") { model.signIn(another: true) }.buttonStyle(CueButtonStyle())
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
            Button("Sign Out", action: model.signOut).buttonStyle(CueButtonStyle())
        }
        if account.canUsePlan { choices } else {
            Text("You are signed in, but did not allow Cue to use your ChatGPT plan.")
                .font(Theme.body).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
            Button("Allow Plan Use") { model.signIn() }.buttonStyle(CueButtonStyle(kind: .primary, wide: true))
        }
    }

    @ViewBuilder private var choices: some View {
        FieldRow(title: "Model") {
            Picker("Model", selection: chosen) {
                if model.draft.chatGPTModel == nil { Text(model.loadingModels ? "Loading…" : "None").tag("") }
                ForEach(offered) { Text($0.name).tag($0.id) }
            }
            .labelsHidden()
            .fixedSize()
            Button(action: model.loadChatGPTModels) { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.plain).foregroundStyle(Theme.textSecondary).disabled(model.loadingModels)
                .help("Ask again which models this account can use").accessibilityLabel("Reload models")
        }
        if let problem = model.modelsProblem { ProblemText(text: problem) }
        if model.draft.chatGPTModel != nil {
            EffortRow(model: model, help: "Reasoning effort for tasks. Higher is slower and uses more of your plan. Changing it ends a session.")
            if case .failed(let problem) = model.vision { ProblemText(text: problem) }
            if model.vision != .passed { check }
        } else if case .failed(let problem) = model.vision { ProblemText(text: problem) }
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

}
