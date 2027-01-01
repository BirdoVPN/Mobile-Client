import SwiftUI

/// The sign-in sheet's part for the account number that this device still
/// keeps (`KeptNumber`): the number, hidden until it is asked for, and the way
/// back in with it. Showing it, copying it and signing in with it ask for the
/// owner of the device first, as Profile does.
struct KeptNumberCard: View {
    let number: String
    @Binding var password: String
    let isLoading: Bool
    let signIn: () -> Void
    let useAnotherNumber: () -> Void

    @State private var isShown = false
    @State private var isCopied = false
    @State private var copyResetTask: Task<Void, Never>?
    /// Moves on every trip to the background: a yes from before it is dropped.
    @State private var epoch = AppLockPolicy.Epoch()
    @Environment(\.scenePhase) private var scenePhase

    /// The private properties above would make the synthesized one private.
    init(number: String,
         password: Binding<String>,
         isLoading: Bool,
         signIn: @escaping () -> Void,
         useAnotherNumber: @escaping () -> Void) {
        self.number = number
        self._password = password
        self.isLoading = isLoading
        self.signIn = signIn
        self.useAnotherNumber = useAnotherNumber
    }

    private var shownNumber: String {
        isShown ? AccountNumberText.grouped(number) : AccountNumberText.masked(number)
    }

    var body: some View {
        VStack(spacing: 0) {
            numberRow

            BirdoTextField("Password (optional)",
                           placeholder: "••••••••",
                           text: $password,
                           isSecure: true,
                           submitLabel: .done,
                           onSubmit: askAndSignIn)
                .padding(.top, 14)
                .accessibilityIdentifier("login_kept_number_password")

            PrimaryButton("Sign in",
                          loadingTitle: "Signing in…",
                          isLoading: isLoading,
                          action: askAndSignIn)
                .padding(.top, 24)
                .accessibilityIdentifier("login_kept_number_submit")

            Button(action: useAnotherNumber) {
                Text("Use another number")
                    .birdoFont(13, weight: .medium)
                    .underline()
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(PressScaleButtonStyle())
            .disabled(isLoading)
            .padding(.top, 4)
            .accessibilityIdentifier("login_kept_number_other")
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .background else { return }
            epoch.enterBackground()
            isShown = false
        }
        .onDisappear { copyResetTask?.cancel() }
    }

    private var numberRow: some View {
        HStack(spacing: 2) {
            Button {
                Task {
                    if await ownerSaysYes(to: "Copy your account number") { copyNumber() }
                }
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("ACCOUNT NUMBER")
                            .birdoFont(10, weight: .semibold)
                            .foregroundStyle(BirdoTheme.onSurfaceFaint)
                        // Every digit, on as many lines as it takes: it is
                        // copied out by hand too.
                        Text(shownNumber)
                            .font(BirdoTheme.Fonts.mono)
                            .foregroundStyle(BirdoTheme.onBackground)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .accountNumberSnapshotCover()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                        .birdoFont(18)
                        .foregroundStyle(BirdoTheme.accent)
                        .padding(8)
                }
            }
            .buttonStyle(PressScaleButtonStyle())
            .accessibilityLabel(isShown
                                ? "Account number \(AccountNumberText.grouped(number))"
                                : "Account number, hidden, ending \(AccountNumberText.lastGroup(number))")
            .accessibilityHint("Copies the full account number")

            Button {
                guard !isShown else {
                    isShown = false
                    return
                }
                Task {
                    if await ownerSaysYes(to: "Show your account number") { isShown = true }
                }
            } label: {
                Image(systemName: isShown ? "eye.slash" : "eye")
                    .birdoFont(16)
                    .foregroundStyle(BirdoTheme.onSurfaceMuted)
                    .padding(8)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isShown ? "Hide account number" : "Show account number")
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(BirdoTheme.surfaceRaised)
        )
    }

    private func askAndSignIn() {
        guard !isLoading else { return }
        Task {
            if await ownerSaysYes(to: "Sign in with your account number") { signIn() }
        }
    }

    private func ownerSaysYes(to reason: String) async -> Bool {
        let asked = epoch
        guard await DeviceOwnerAuth.confirmReveal(reason: reason) else { return false }
        return epoch.stillCurrent(asked)
    }

    private func copyNumber() {
        Clipboard.copySensitive(number)
        Announce.message("Account number copied")
        isCopied = true
        copyResetTask?.cancel()
        copyResetTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            isCopied = false
        }
    }
}

/// The number and the password never print. SwiftUI keeps a view on the main
/// actor, and a description can be asked for anywhere.
extension KeptNumberCard: CredentialRedacting {
    nonisolated var redactedFields: [(label: String, value: String)] {
        [("number", Redaction.marker), ("password", Redaction.marker)]
    }
}
