import TexoCore
import SwiftUI

///
///
///
struct RecoveryCardSheet: View {
    let key: RecoveryKey
    var account: String? = nil
    var done: () -> Void

    @State private var backup = RecoveryBackupState()
    @State private var savedURL: URL?
    @State private var confirmingFinal = false

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.treeIndent) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.shield.fill")
                    .foregroundStyle(AppTheme.stateWaiting)
                Text("You Must Back Up the Recovery Card (Required)")
                    .font(.system(size: MacType.title, weight: .semibold))
            }

            Text(L10n.tr(.init("If you forget the master password, **this is the only thing that can unlock your vault**. It is never uploaded,"
                + "and the server doesn't have it — once this window closes, only the copy you saved remains.")))
                .font(.system(size: MacType.secondary))
                .fixedSize(horizontal: false, vertical: true)

            Text(key.formatted)
                .font(.system(size: MacType.body, weight: .medium, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: MacRadius.medium).fill(AppTheme.surface))
                .overlay(RoundedRectangle(cornerRadius: MacRadius.medium).stroke(AppTheme.hairline, lineWidth: 1))

            HStack(spacing: DesignTokens.Space.small) {
                Button(backup.hasCopied ? "Copied ✓" : "Copy Recovery Key") {
                    NSPasteboard.general.clearContents()
                    backup.hasCopied = NSPasteboard.general.setString(key.formatted, forType: .string)
                }
                Button(backup.hasDownloaded ? "Safety Card Downloaded ✓" : "Download Safety Card File…") {
                    if let url = RecoveryCardExportService.saveCard(key: key, account: account) {
                        savedURL = url
                        backup.hasDownloaded = true
                    }
                }
            }

            if let savedURL {
                Text(L10n.tr("Saved recovery card to %@ (permissions 0600)", savedURL.lastPathComponent))
                    .font(.system(size: MacType.caption))
                    .foregroundStyle(AppTheme.statePassed)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Copy the recovery key or download the safety card first. Store it offline or in a password manager.")
                    .font(.system(size: MacType.caption))
                    .foregroundStyle(AppTheme.mutedText)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Toggle("I Saved It and Understand a Forgotten Master Password Cannot Be Recovered", isOn: $backup.understoodLossWarning)
                .toggleStyle(.checkbox)
                .font(.system(size: MacType.secondary))

            HStack {
                Spacer()
                Button("Finish Backup") { confirmingFinal = true }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!backup.canRequestFinalConfirmation)
            }
        }
        .padding(20)
        .frame(width: 460)
        .background(AppTheme.canvas)
        .interactiveDismissDisabled()
        .alert("Final Check: Is the Recovery Card Safely Stored?", isPresented: $confirmingFinal) {
            Button("Go Back and Check", role: .cancel) { confirmingFinal = false }
            Button("I Saved It and Understand a Forgotten Master Password Cannot Be Recovered", role: .destructive) {
                backup.secondaryConfirmed = true
                if backup.canComplete { done() }
            }
        } message: {
            Text("After closing, this recovery card cannot be viewed again. If you forget the master password and lose the card, your encrypted cloud data is permanently unrecoverable.")
        }
    }
}

struct RecoverSheet: View {
    @ObservedObject var sync: SyncCoordinator
    var cancel: () -> Void

    @State private var email = ""
    @State private var card = ""
    @State private var password = ""
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Recover with Card")
                .font(.system(size: MacType.title, weight: .semibold))
            Text(L10n.tr(.init("Use this if you forgot the master password. The card unlocks your vault, then you set a new master password."
                + "**The card itself does not need to be replaced** — it is bound to the vault, not the password.")))
                .font(.system(size: MacType.secondary))
                .fixedSize(horizontal: false, vertical: true)

            TextField("Email", text: $email, prompt: Text("you@example.com"))
            TextField("Recovery Card", text: $card, prompt: Text("The string you wrote down; case and separators don't matter"))
                .font(.system(size: MacType.secondary, design: .monospaced))
            SecureField("New Master Password", text: $password, prompt: Text("Set a new one"))

            if case let .failed(message) = sync.state {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.system(size: MacType.caption))
                    .foregroundStyle(AppTheme.stateWaiting)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Button("Cancel") { cancel() }
                Spacer()
                Button("Recover") { submit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || email.isEmpty || password.isEmpty || parsed == nil)
            }
        }
        .padding(20)
        .frame(width: 420)
        .background(AppTheme.canvas)
    }

    private var parsed: RecoveryKey? {
        card.isEmpty ? nil : RecoveryKey(formatted: card)
    }

    private func submit() {
        guard let parsed else { return }
        busy = true
        let email = email
        let password = password
        Task {
            await sync.recover(email: email, card: parsed, newPassword: password)
            busy = false
            if sync.account != nil { cancel() }
        }
    }
}
