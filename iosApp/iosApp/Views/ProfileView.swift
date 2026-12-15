import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Profile tab — Android `ProfileScreen` parity (spec-secondary-screens.md §3).
///
/// Layout: identity card (display name / plan chip / anonymous account-number
/// row / connection status) → subscription summary card → ACCOUNT section
/// (Privacy Policy, Terms) → SESSION section (Sign out, Delete Account).
///
/// Deliberate iOS deviations from Android (platform constraints):
///   - NO "Redeem voucher" row — voucher redemption is an App Store 3.1.1
///     rejection vector (spec-platform-constraints.md §2.4).
///   - NO "Manage on web" row — mirrors the store-build treatment (Android
///     hides it when IS_PLAY_BUILD; anti-steering).
///
/// Tab-root screen: transparent background over the app-root PixelCanvas.
struct ProfileView: View {
    @EnvironmentObject var authVM: AuthViewModel
    @EnvironmentObject var vpnVM: VpnViewModel
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    @State private var showSubscription = false
    @State private var showDeleteDialog = false
    /// MR-179 (review of #616): sign-out is one tap, except while a deletion
    /// is on hold: then it asks first, saying what signing out does to it
    /// (`SignOutConfirmation`; only a hold this session filed is cancelled).
    @State private var showSignOutHoldConfirm = false
    /// MR-179 (hold origin): Sign out was tapped with no hold known, and the
    /// list is being read (at most `SignOutHold.readWait`) before deciding.
    @State private var checkingSignOut = false
    /// Whether that read answered (the confirmation's input).
    @State private var signOutListAnswered = false
    /// That read and its decision; cancelled when Profile goes away.
    @State private var signOutCheckTask: Task<Void, Never>?
    @State private var deletePassword = ""
    /// Local empty-password guard message ("Please enter your password") —
    /// applied ONLY when the account has a password. Server-side results
    /// arrive via `authVM.deleteError`.
    @State private var localDeleteError: String?
    @State private var showCopiedToast = false
    @State private var copyToastTask: Task<Void, Never>?
    /// MR-1362: the account number is masked until the user asks to see it,
    /// as on Android and Windows and as the account API contract says. The
    /// snapshot cover keeps it out of the app switcher; this keeps it out of
    /// sight of whoever is beside the user. Copy still takes all of it.
    /// MR-1094 (owner decision 2026-10-28): revealing it and copying it both
    /// ask for the device owner first (Face ID, Touch ID or the passcode)
    /// whenever the device has a passcode, App Lock on or off; it is masked
    /// again when the app goes to the background.
    @State private var accountNumberShown = false
    /// #522 review: a prompt's success counts only if the app has not been to
    /// the background since it was asked (AppLockPolicy.Epoch).
    @State private var revealEpoch = AppLockPolicy.Epoch()

    /// SSO / password-less anonymous accounts must NOT be asked for a
    /// password — the backend accepts a password-less delete (GDPR Art. 17).
    /// Defaults true (fail-safe: ask rather than let a password account
    /// delete without one).
    private var requiresPassword: Bool { authVM.user?.hasPassword ?? true }

    /// Signed out. The POLICIES stay exactly where they are — they are not
    /// account based and a signed-out user must be able to read them (5.1.1(v)
    /// / 5.1.1(i)). Identity, plan and the session actions are replaced by a
    /// single honest sign-in card rather than empty scaffolding.
    private var isGuest: Bool { authVM.isGuest }

    var body: some View {
        ScrollView {
            VStack(spacing: 12) {
                if isGuest {
                    guestCard
                } else {
                    // MR-179: a deletion on hold is not a deletion yet; say
                    // when it will be, with Cancel, above everything else.
                    if let pending = authVM.pendingDeletion {
                        pendingDeletionBanner(pending)
                    }
                    identityCard
                    subscriptionCard
                }

                sectionLabel("Account")
                    .padding(.top, 4)
                ProfileActionRow(
                    icon: "checkmark.shield",
                    title: "Privacy Policy",
                    subtitle: "birdo.app/privacy"
                ) {
                    openURL(URL(string: "https://birdo.app/privacy")!)
                }
                ProfileActionRow(
                    icon: "doc.text",
                    title: "Terms of Service",
                    subtitle: "birdo.app/terms"
                ) {
                    openURL(URL(string: "https://birdo.app/terms")!)
                }

                if !isGuest {
                    sectionLabel("Session")
                        .padding(.top, 8)
                    ProfileActionRow(
                        icon: "rectangle.portrait.and.arrow.right",
                        title: "Sign out",
                        subtitle: checkingSignOut ? DeletionHold.signOutChecking : signOutSubtitle,
                        destructive: true
                    ) {
                        signOut()
                    }
                    .disabled(checkingSignOut)
                    ProfileActionRow(
                        icon: "trash",
                        title: "Delete Account",
                        subtitle: "Permanently delete your account and data",
                        destructive: true
                    ) {
                        // A fresh attempt: no leftover two-factor step.
                        authVM.resetDeletionFlow()
                        showDeleteDialog = true
                        // Second-pass #9: name the stores still billing before
                        // the user confirms. Never gates the deletion.
                        authVM.loadDeletionPreflight()
                    }
                }

                Spacer(minLength: 40)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 24)
            .adaptiveColumn()
        }
        .scrollIndicators(.hidden)
        .topEdgeScrim()
        .modifier(HideNavigationBar())
        .navigationDestination(isPresented: $showSubscription) {
            SubscriptionView()
        }
        .overlay {
            if showDeleteDialog {
                deleteDialog
                    .transition(.opacity)
            }
        }
        .animation(BirdoTheme.Motion.easeStandard(BirdoTheme.Motion.quick),
                   value: showDeleteDialog)
        .overlay(alignment: .bottom) {
            if showCopiedToast {
                copiedToast
            }
        }
        .task {
            // Tab focus: refetch identity + plan (30 s stats cache keeps this
            // cheap — spec-secondary-screens.md warning 11). Both are no-ops
            // without a session, so the guest card never triggers a request.
            guard !isGuest else { return }
            vpnVM.refreshSubscription()
            // MR-179: the deletion on hold, read when the tab opens.
            authVM.refreshPendingDeletion()
            await authVM.refreshProfile()
        }
        .onDisappear {
            copyToastTask?.cancel()
            // MR-179: a sign-out still waiting for the list read must not act
            // once Profile is gone.
            signOutCheckTask?.cancel()
            signOutCheckTask = nil
            checkingSignOut = false
        }
        .onChange(of: scenePhase) { _, phase in
            // MR-1094: a revealed number is masked again once the app leaves
            // for the background; showing it again asks again.
            // A success that lands after this is dropped (revealEpoch).
            if phase == .background {
                revealEpoch.enterBackground()
                accountNumberShown = false
            }
            // MR-179: and again whenever the app comes back to Profile.
            if phase == .active, !isGuest {
                authVM.refreshPendingDeletion()
            }
        }
        .overlay {
            ZStack {
                if showSignOutHoldConfirm {
                    SignOutConfirmation(
                        title: "Sign out?",
                        message: "Are you sure you want to sign out?",
                        confirmLabel: "Sign out",
                        listAnswered: signOutListAnswered,
                        signOut: {
                            // As performSignOut(): the slot release reads the
                            // access token before the wipe and goes once, never
                            // through a refresh, not awaited (MR-2532), before
                            // the server half (MR-2613).
                            let release = await vpnVM.disconnectForSignOut()
                            authVM.logout(releasing: release)
                        },
                        onClose: { showSignOutHoldConfirm = false }
                    )
                    .transition(.opacity)
                }
            }
            .animation(BirdoTheme.Motion.easeStandard(BirdoTheme.Motion.quick),
                       value: showSignOutHoldConfirm)
        }
        .onChange(of: authVM.deletionHoldFiled) { _, filed in
            // MR-179: a filed hold is not a deletion. The dialog closes, the
            // user stays signed in and connected, and the banner says when.
            guard filed else { return }
            showDeleteDialog = false
            deletePassword = ""
            localDeleteError = nil
            authVM.resetDeletionFlow()
            authVM.acknowledgeDeletionHold()
        }
        .onChange(of: authVM.isLoggedIn) { _, loggedIn in
            // A confirmed deletion signs the user out from inside the dialog.
            // The shell no longer rebuilds on sign-out, so close it here or it
            // would still be on screen over the guest card.
            guard !loggedIn else { return }
            showDeleteDialog = false
            deletePassword = ""
            localDeleteError = nil
        }
    }

    // MARK: - Guest card

    private var guestCard: some View {
        BirdoCard(cornerRadius: 22, horizontalPadding: 20, verticalPadding: 20) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    ZStack {
                        Circle().fill(BirdoTheme.accentA(0.14)).frame(width: 44, height: 44)
                        Image(systemName: "person.crop.circle")
                            .birdoFont(22, max: 26)
                            .foregroundStyle(BirdoTheme.accent)
                    }
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Not signed in")
                            .birdoFont(18, weight: .semibold)
                            .foregroundStyle(BirdoTheme.onBackground)
                        Text("Using BirdoVPN without an account")
                            .birdoFont(13)
                            .foregroundStyle(BirdoTheme.onSurfaceMuted)
                    }
                }

                // D-19: the private key is generated on this device, never by
                // the server — the server registers the public half.
                Text("An account is what lets the server register this device's "
                     + "WireGuard key and hold a connection slot. Settings, VPN "
                     + "settings, the locations list and the policies below all "
                     + "work without one.")
                    .birdoFont(13)
                    .foregroundStyle(BirdoTheme.onSurfaceMuted)
                    .fixedSize(horizontal: false, vertical: true)

                PrimaryButton("Sign in or create an account", variant: .brand) {
                    authVM.requestSignIn(.profile)
                }
                .accessibilityIdentifier("profile_sign_in")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Identity card (§3.1)

    private var identityCard: some View {
        BirdoCard(cornerRadius: 22, horizontalPadding: 20, verticalPadding: 20) {
            VStack(spacing: 14) {
                // Header: name/email left, plan chip right. Long emails and
                // 24-digit ids truncate so the chip never leaves the screen.
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(displayName)
                            .birdoFont(18, weight: .semibold)
                            .foregroundStyle(BirdoTheme.onBackground)
                            .lineLimit(1)
                        if !authVM.isAnonymousAccount, let email = authVM.userEmail, !email.isEmpty {
                            Text(email)
                                .birdoFont(13)
                                .foregroundStyle(BirdoTheme.onSurfaceMuted)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    PlanBadge(vpnVM.currentPlan)
                }

                // Anonymous account number — the account's ONLY credential, so
                // it must be copyable (the display truncates; the clipboard
                // gets the full id).
                if authVM.isAnonymousAccount, let number = authVM.anonymousAccountNumber {
                    // MR-1707: the server's mask has no reveal and no copy.
                    if let tail = AnonNumberMask.lastDigits(number) {
                        MaskedAccountNumberRow(lastDigits: tail)
                    } else {
                        accountNumberRow(number)
                    }
                    ReplaceNumberEntry()
                }

                connectionStatusRow
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Masked (`•••• … 1234`) until revealed, then grouped in fours — Android's
    /// Profile rule (MR-1362), from the same `AccountNumberText` rules.
    private func shownAccountNumber(_ number: String) -> String {
        accountNumberShown ? AccountNumberText.grouped(number) : AccountNumberText.masked(number)
    }

    private func accountNumberRow(_ number: String) -> some View {
        HStack(spacing: 2) {
            Button {
                let asked = revealEpoch
                Task {
                    if await DeviceOwnerAuth.confirmReveal(reason: "Copy your account number"),
                       revealEpoch.stillCurrent(asked) {
                        copyAccountNumber(number)
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("ACCOUNT NUMBER")
                            .birdoFont(10, weight: .semibold)
                            .foregroundStyle(BirdoTheme.onSurfaceFaint)
                        // Every digit, on as many lines as it takes: the user
                        // copies it out by hand (two lines cut it at AX3+).
                        Text(shownAccountNumber(number))
                            .font(BirdoTheme.Fonts.mono)
                            .foregroundStyle(BirdoTheme.onBackground)
                            .fixedSize(horizontal: false, vertical: true)
                            .accountNumberSnapshotCover()
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "doc.on.doc")
                        .birdoFont(18)
                        .foregroundStyle(BirdoTheme.accent)
                        .padding(8)
                }
            }
            .buttonStyle(PressScaleButtonStyle())
            .accessibilityLabel(accountNumberShown
                                ? "Account number \(AccountNumberText.grouped(number))"
                                : "Account number, hidden, ending \(AccountNumberText.lastGroup(number))")
            .accessibilityHint("Copies the full account number")

            Button {
                if accountNumberShown {
                    accountNumberShown = false
                } else {
                    let asked = revealEpoch
                    Task {
                        if await DeviceOwnerAuth.confirmReveal(reason: "Show your account number"),
                           revealEpoch.stillCurrent(asked) {
                            accountNumberShown = true
                        }
                    }
                }
            } label: {
                Image(systemName: accountNumberShown ? "eye.slash" : "eye")
                    .birdoFont(16)
                    .foregroundStyle(BirdoTheme.onSurfaceMuted)
                    .padding(8)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(accountNumberShown ? "Hide account number" : "Show account number")
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(BirdoTheme.surfaceRaised)
        )
    }

    private var connectionStatusRow: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(vpnVM.isProtected ? BirdoTheme.green : BirdoTheme.onSurfaceFaint)
                .frame(width: 10, height: 10)
            VStack(alignment: .leading, spacing: 1) {
                Text(connectionStatus)
                    .birdoFont(13, weight: .semibold)
                    .foregroundStyle(BirdoTheme.onBackground)
                Text(connectionDetail)
                    .birdoFont(11)
                    .foregroundStyle(BirdoTheme.onSurfaceMuted)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: "shield")
                .birdoFont(20)
                .foregroundStyle(vpnVM.isProtected ? BirdoTheme.green : BirdoTheme.onSurfaceFaint)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(BirdoTheme.surfaceRaised)
        )
        .accessibilityElement(children: .combine)
    }

    // MARK: - Subscription summary card (§3.2)

    private var subscriptionCard: some View {
        let subscription = vpnVM.subscription
        let plan = vpnVM.currentPlan
        // Android parity: ACTIVE is a case-insensitive match on the raw
        // status string; nil subscription reads as inactive.
        let isActive = (subscription?.status ?? "INACTIVE")
            .caseInsensitiveCompare("ACTIVE") == .orderedSame
        // MR-2260: a free plan never shows a date, and a past date is never shown.
        let endsAt = Self.renewalDateToShow(plan: plan, raw: subscription?.subscriptionEndsAt)

        return BirdoCard(cornerRadius: 20, horizontalPadding: 18, verticalPadding: 18) {
            VStack(spacing: 14) {
                HStack(spacing: 14) {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(BirdoTheme.planGradient(plan))
                        .frame(width: 48, height: 48)
                        .overlay(
                            Image(systemName: "star")
                                .birdoFont(22, weight: .medium, max: 30)
                                .foregroundStyle(.white)
                        )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(BirdoTheme.planDisplayName(plan))
                            .birdoFont(16, weight: .semibold)
                            .foregroundStyle(BirdoTheme.onBackground)
                        Text(subscriptionStatusLine(isActive: isActive, endsAt: endsAt, isFree: plan.uppercased() == "RECON"))
                            .birdoFont(12)
                            .foregroundStyle(BirdoTheme.onSurfaceMuted)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    statusPill(active: isActive)
                }

                if let subscription {
                    HStack(spacing: 8) {
                        benefitChip(subscription.maxConnections == 1
                                    ? "1 device"
                                    : "\(subscription.maxConnections) devices")
                        benefitChip(subscription.bandwidthLimitGb > 0
                                    ? "\(Self.wholeGb(subscription.bandwidthLimitGb)) GB / month"
                                    : "Unlimited data")
                        if subscription.hasPremiumServers {
                            benefitChip("Premium servers")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if subscription.bandwidthLimitGb <= 0 {
                        FairUseNote(devices: subscription.maxConnections)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }

                // CTA — refresh plan truth, then push the (informational)
                // Subscription screen.
                Button {
                    vpnVM.refreshSubscription()
                    showSubscription = true
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "creditcard")
                            .birdoFont(18)
                        Text(isActive ? "Manage subscription" : "Upgrade plan")
                            .birdoFont(14, weight: .semibold)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "chevron.right")
                            .birdoFont(14, weight: .semibold)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(
                        RoundedRectangle(cornerRadius: BirdoTheme.Radius.sub, style: .continuous)
                            .fill(BirdoTheme.planGradient(plan))
                    )
                }
                .buttonStyle(PressScaleButtonStyle())
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func subscriptionStatusLine(isActive: Bool, endsAt: String?, isFree: Bool) -> String {
        switch (endsAt, isActive) {
        case (let date?, true):
            return "Renews \(date)"
        case (let date?, false):
            // Canceled / expiring: the date is when access ENDS — calling
            // that "Renews" would be a lie.
            return "Access until \(date)"
        case (nil, true) where !isFree:
            return "Active subscription"
        case (nil, _):
            return "Free tier — upgrade for premium"
        }
    }

    private func statusPill(active: Bool) -> some View {
        Text(active ? "ACTIVE" : "INACTIVE")
            .birdoFont(12, weight: .bold)
            .foregroundStyle(active ? BirdoTheme.green : BirdoTheme.onSurfaceMuted)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                Capsule().fill(active ? BirdoTheme.green.opacity(0.18) : BirdoTheme.surfaceRaised)
            )
    }

    private func benefitChip(_ label: String) -> some View {
        Text(label)
            .birdoFont(11, weight: .medium)
            .foregroundStyle(BirdoTheme.onSurfaceMuted)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: BirdoTheme.Radius.sm, style: .continuous)
                    .fill(BirdoTheme.surfaceRaised)
            )
            .overlay(
                RoundedRectangle(cornerRadius: BirdoTheme.Radius.sm, style: .continuous)
                    .strokeBorder(BirdoTheme.hairlineSoft, lineWidth: 1)
            )
    }

    // MARK: - Delete dialog (§3.5)

    private var deleteDialog: some View {
        BirdoConfirmDialog(
            title: "Delete Account",
            // Audit 2026-09-29, A-8 / C-9: this used to say the "subscription
            // will be deleted". An App Store subscription is not — only Apple
            // can cancel it — so the warning below says so BEFORE confirming.
            // The retention sentence is the desktop and Android dialogs'
            // (REMEDIATION-DECISIONS §3, unified erasure; second-pass #19).
            message: requiresPassword
                ? "This action is permanent and cannot be undone. Your account, its data and your VPN keys will be deleted. The account is anonymised immediately and fully deleted within 30 days; payment records are kept, anonymised, for 7 years for tax. Enter your password to confirm."
                : "This action is permanent and cannot be undone. Your account, its data and your VPN keys will be deleted. The account is anonymised immediately and fully deleted within 30 days; payment records are kept, anonymised, for 7 years for tax.",
            icon: "exclamationmark.triangle.fill",
            iconColor: BirdoTheme.red,
            confirmLabel: "Delete My Account",
            confirmIsDestructive: true,
            cancelLabel: "Cancel",
            isWorking: authVM.isDeleting,
            onConfirm: confirmDelete,
            onCancel: dismissDeleteDialog
        ) {
            VStack(spacing: 0) {
                VStack(spacing: 6) {
                    // Second-pass #9: the preflight's named stores when it has
                    // answered with some; otherwise (loading, failed, none)
                    // the static warning, which is true either way.
                    Text(authVM.deletionPreflightStoreWarning
                         ?? "A subscription billed by Birdo is cancelled with your account. One bought through the App Store or Google Play is not: cancel it there first, or the store will keep charging you.")
                        .font(BirdoTheme.Fonts.bodySmall)
                        .foregroundStyle(BirdoTheme.onSurface)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    if authVM.deletionPreflight?.webWillBeCancelled == true {
                        Text("Your subscription billed by Birdo will be cancelled with your account.")
                            .font(BirdoTheme.Fonts.bodySmall)
                            .foregroundStyle(BirdoTheme.onSurface)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Button("Manage App Store subscription") {
                        SystemOpen.manageSubscriptions()
                    }
                    .birdoFont(13, weight: .semibold)
                    .foregroundStyle(BirdoTheme.accent)
                    .buttonStyle(.plain)
                    .frame(minHeight: 44) // touch target
                    .disabled(authVM.isDeleting)
                }
                .padding(.bottom, 12)
                appleReauthNote
                if requiresPassword {
                    // In the two-factor step the server's message belongs to
                    // the code field below, not to the password.
                    BirdoTextField("Password",
                                   placeholder: "Password",
                                   text: $deletePassword,
                                   isSecure: true,
                                   error: authVM.deleteRequiresTwoFactor
                                       ? localDeleteError
                                       : (authVM.deleteError ?? localDeleteError),
                                   textContentType: .password)
                        .disabled(authVM.isDeleting)
                        .onChange(of: deletePassword) { _, _ in
                            localDeleteError = nil
                        }
                }
                if authVM.deleteRequiresAccountNumber {
                    accountNumberStep
                        .padding(.top, requiresPassword ? 12 : 0)
                }
                if authVM.deleteRequiresEmailCode {
                    emailCodeStep
                        .padding(.top, (requiresPassword || authVM.deleteRequiresAccountNumber) ? 12 : 0)
                }
                if authVM.deleteRequiresTwoFactor {
                    twoFactorStep
                        .padding(.top, requiresPassword ? 12 : 0)
                } else if !requiresPassword, !authVM.deleteRequiresAccountNumber,
                          !authVM.deleteRequiresEmailCode, let err = authVM.deleteError {
                    Text(err)
                        .font(BirdoTheme.Fonts.bodySmall)
                        .foregroundStyle(BirdoTheme.red)
                        .multilineTextAlignment(.center)
                }
                if authVM.offersDeletionHold {
                    deletionHoldStep
                        .padding(.top, 12)
                }
            }
            .padding(.top, 4)
        }
    }

    /// MR-179 hold fallback (birdo-web #883): offered only while the preflight
    /// says `holdAvailable`. Without the number (or the e-mailed code) the
    /// deletion waits 24 hours instead; the password and 2FA code above are
    /// still sent where the account has them.
    private var deletionHoldStep: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("The deletion then waits 24 hours, and you can cancel it until then.")
                .font(BirdoTheme.Fonts.bodySmall)
                .foregroundStyle(BirdoTheme.onSurfaceMuted)
                .fixedSize(horizontal: false, vertical: true)
            // MR-179 (hold origin): only once the list ANSWERED that no hold
            // waits (MR-2389). With one waiting, this request is answered 409
            // for a hold this session may not have filed.
            if let note = DeletionHold.holdStepSignOutNote(holdKnown: authVM.pendingDeletion != nil,
                                                           listAnswered: authVM.heldDeletionListAnswered) {
                Text(note)
                    .font(BirdoTheme.Fonts.bodySmall)
                    .foregroundStyle(BirdoTheme.onSurface)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(authVM.deletionHoldIsForLostNumber
                   ? "Delete in 24 hours (I lost my account number)"
                   : "Delete in 24 hours instead") {
                confirmHold()
            }
            .birdoFont(13, weight: .semibold)
            .foregroundStyle(BirdoTheme.red)
            .buttonStyle(.plain)
            .frame(minHeight: 44) // touch target
            .disabled(authVM.isDeleting)
            .accessibilityIdentifier("delete_hold_button")
            if let err = authVM.deleteHoldError {
                Text(err)
                    .font(BirdoTheme.Fonts.bodySmall)
                    .foregroundStyle(BirdoTheme.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// MR-179: the account's deletion on hold. Not deleted yet: when it will
    /// be, and Cancel.
    private func pendingDeletionBanner(_ pending: PendingDeletion) -> some View {
        BirdoCard(cornerRadius: 20, horizontalPadding: 18, verticalPadding: 18) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(BirdoTheme.red)
                        .accessibilityHidden(true)
                    Text(DeletionHold.bannerText(applyAfter: pending.applyAfter))
                        .font(BirdoTheme.Fonts.bodyMedium)
                        .foregroundStyle(BirdoTheme.onBackground)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                // MR-179 (hold origin): signing out of this app cancels only
                // a hold this session filed; one from the website or another
                // device stays.
                Text(DeletionHold.bannerSignOutNote(filedHere: authVM.heldDeletion.filedHere))
                    .font(BirdoTheme.Fonts.bodySmall)
                    .foregroundStyle(BirdoTheme.onSurfaceMuted)
                    .fixedSize(horizontal: false, vertical: true)
                if let err = authVM.pendingDeletionError {
                    Text(err)
                        .font(BirdoTheme.Fonts.bodySmall)
                        .foregroundStyle(BirdoTheme.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button(authVM.isCancellingPendingDeletion ? "Cancelling\u{2026}" : "Cancel deletion") {
                    authVM.cancelPendingDeletion()
                }
                .birdoFont(14, weight: .semibold)
                .foregroundStyle(BirdoTheme.accent)
                .buttonStyle(.plain)
                .frame(minHeight: 44) // touch target
                .disabled(authVM.isCancellingPendingDeletion)
                .accessibilityIdentifier("cancel_pending_deletion_button")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .contain)
    }

    /// Owner item 97: say up front that Apple's sheet will appear, and, if it
    /// was cancelled or failed, that the next tap deletes without it.
    @ViewBuilder
    private var appleReauthNote: some View {
        if let notice = authVM.deleteNotice {
            Text(notice)
                .font(BirdoTheme.Fonts.bodySmall)
                .foregroundStyle(BirdoTheme.yellowLight)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 12)
        } else if authVM.offersAppleReauthForDeletion {
            Text("Apple will ask you to confirm first, so Birdo can also unlink Sign in with Apple.")
                .font(BirdoTheme.Fonts.bodySmall)
                .foregroundStyle(BirdoTheme.onSurfaceMuted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 12)
        }
    }

    /// MR-179: an anonymous account re-enters its 24-digit number. Shown from
    /// the preflight, or once the server answered `account_number_required`.
    private var accountNumberStep: some View {
        VStack(alignment: .leading, spacing: 8) {
            BirdoTextField("Account number",
                           placeholder: "24 digits",
                           text: $authVM.deleteAccountNumber,
                           isSecure: true,
                           error: authVM.deleteError,
                           keyboardType: .numberPad,
                           monospaced: true)
                .disabled(authVM.isDeleting)
                .accessibilityIdentifier("delete_account_number_field")
                .onChange(of: authVM.deleteAccountNumber) { _, newValue in
                    let filtered = String(AccountDeletion.digitsOnly(newValue).prefix(24))
                    if filtered != newValue { authVM.deleteAccountNumber = filtered }
                }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// MR-179: an SSO account asks for a code first, then types it.
    private var emailCodeStep: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let sentTo = authVM.deleteEmailCodeSentTo {
                Text(sentTo.isEmpty
                     ? "We emailed a code to your account address. It works once for 10 minutes."
                     : "We emailed a code to \(sentTo). It works once for 10 minutes.")
                    .font(BirdoTheme.Fonts.bodySmall)
                    .foregroundStyle(BirdoTheme.onSurface)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Enter the code we emailed you to delete your account.")
                    .font(BirdoTheme.Fonts.bodySmall)
                    .foregroundStyle(BirdoTheme.onSurface)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(authVM.deleteEmailCodeSentTo == nil ? "Email me a code" : "Send a new code") {
                authVM.sendDeletionCode()
            }
            .birdoFont(13, weight: .semibold)
            .foregroundStyle(BirdoTheme.accent)
            .buttonStyle(.plain)
            .frame(minHeight: 44) // touch target
            .disabled(authVM.isDeleting || authVM.isSendingDeleteCode)
            .accessibilityIdentifier("delete_send_code_button")
            if authVM.deleteEmailCodeSentTo == nil, let err = authVM.deleteError {
                // A send that was refused (3 an hour, mail down) has no code
                // field to carry its message yet.
                Text(err)
                    .font(BirdoTheme.Fonts.bodySmall)
                    .foregroundStyle(BirdoTheme.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if authVM.deleteEmailCodeSentTo != nil {
                BirdoTextField("Emailed code",
                               placeholder: "123456",
                               text: $authVM.deleteEmailCode,
                               error: authVM.deleteRequiresAccountNumber ? nil : authVM.deleteError,
                               keyboardType: .numberPad,
                               textContentType: .oneTimeCode,
                               monospaced: true)
                    .disabled(authVM.isDeleting)
                    .accessibilityIdentifier("delete_email_code_field")
                    .onChange(of: authVM.deleteEmailCode) { _, newValue in
                        let filtered = String(AccountDeletion.digitsOnly(newValue).prefix(6))
                        if filtered != newValue { authVM.deleteEmailCode = filtered }
                    }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Owner item 85: the server answered `two_factor_required`. The code is
    /// sent with the next "Delete My Account" tap; the user is still connected
    /// and signed in meanwhile.
    private var twoFactorStep: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("This account uses two-factor authentication. Enter the 6-digit code from your authenticator app, or one of your backup codes.")
                .font(BirdoTheme.Fonts.bodySmall)
                .foregroundStyle(BirdoTheme.onSurface)
                .fixedSize(horizontal: false, vertical: true)
            BirdoTextField("Two-factor code",
                           placeholder: "000000 or backup code",
                           text: $authVM.deleteTwoFactorCode,
                           error: authVM.deleteError,
                           keyboardType: .asciiCapable,
                           textContentType: .oneTimeCode,
                           monospaced: true)
                .disabled(authVM.isDeleting)
                .accessibilityIdentifier("delete_2fa_code_field")
                .onChange(of: authVM.deleteTwoFactorCode) { _, newValue in
                    // Same filter as the login 2FA step: digits, hex a–f,
                    // dashes; backup codes are at most 19 characters.
                    let filtered = String(newValue.filter { Self.twoFactorAllowed.contains($0) }.prefix(19))
                    if filtered != newValue { authVM.deleteTwoFactorCode = filtered }
                }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private static let twoFactorAllowed = Set("0123456789abcdefABCDEF-")

    private func confirmDelete() {
        // Local guard ONLY for password accounts — the Android bug ran this
        // check for password-less accounts too and stranded their deletes
        // (spec-secondary-screens.md warning 1). Do not replicate.
        if requiresPassword && deletePassword.isEmpty {
            localDeleteError = "Please enter your password"
            return
        }
        localDeleteError = nil
        // Owner item 43: NO disconnect here any more. The request goes first,
        // with the tunnel up; AuthViewModel tears the tunnel down only once
        // the server has confirmed the erasure — and still before the sign-out
        // wipes the keychain the extension reads. A refusal leaves the user
        // connected and signed in.
        let vpn = vpnVM
        authVM.deleteAccount(password: requiresPassword ? deletePassword : nil,
                             tearDownTunnel: { vpn.tearDownForAccountDeletion() })
    }

    /// MR-179: "Delete in 24 hours". The same local password guard as
    /// `confirmDelete`. Nothing is torn down: a hold is not a deletion.
    private func confirmHold() {
        if requiresPassword && deletePassword.isEmpty {
            localDeleteError = "Please enter your password"
            return
        }
        localDeleteError = nil
        authVM.requestDeletionHold(password: requiresPassword ? deletePassword : nil)
    }

    private func dismissDeleteDialog() {
        guard !authVM.isDeleting else { return }
        showDeleteDialog = false
        deletePassword = ""
        localDeleteError = nil
        authVM.resetDeletionFlow()
    }

    // MARK: - Actions

    private func signOut() {
        guard !checkingSignOut else { return }
        // MR-179 (review of #616): a deletion on hold changes what signing out
        // means, so that one case asks first.
        if authVM.pendingDeletion != nil {
            signOutListAnswered = true
            showSignOutHoldConfirm = true
            return
        }
        // MR-179 (hold origin): no hold known yet, e.g. a tap before Profile's
        // opening list read answered. Read it first (at most 3 s), so a fast
        // tap cannot skip the warning. Nothing waits: one tap, as before. A
        // hold, or a read that failed: the confirmation says which.
        // MR-2589 (owner 2026-11-24): that read is part of the Sign Out: once,
        // never through a refresh, not sent without a usable access token.
        checkingSignOut = true
        signOutCheckTask = Task {
            let answered = await SignOutHold.check(current: { authVM.heldDeletion },
                                                   read: { [authVM] in await authVM.readHeldDeletionForSignOut() })
            checkingSignOut = false
            // Profile went away meanwhile (onDisappear cancels this task):
            // nothing signs out, nothing opens.
            guard !Task.isCancelled, authVM.isLoggedIn else { return }
            if authVM.heldDeletion.signOutNotice(listAnswered: answered) == .nothingWaiting {
                performSignOut()
            } else {
                signOutListAnswered = answered
                showSignOutHoldConfirm = true
            }
        }
    }

    private func performSignOut() {
        // No confirmation dialog (Android parity). The slot release reads the
        // access token before the wipe and goes once, never through a refresh,
        // without holding the wipe up (MR-2532, owner 2026-11-24).
        Task {
            let release = await vpnVM.disconnectForSignOut()
            authVM.logout(releasing: release)
        }
    }

    private func copyAccountNumber(_ number: String) {
        Clipboard.copySensitive(number)
        Announce.message("Account number copied")
        withAnimation(BirdoTheme.Motion.decel()) {
            showCopiedToast = true
        }
        copyToastTask?.cancel()
        copyToastTask = Task {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            withAnimation(BirdoTheme.Motion.accel()) {
                showCopiedToast = false
            }
        }
    }

    // MARK: - Derived copy

    /// user.name → "Anonymous account" → email local-part → "Account".
    private var displayName: String {
        if let name = authVM.user?.name,
           !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return name
        }
        if authVM.isAnonymousAccount { return "Anonymous account" }
        if let email = authVM.userEmail, !email.isEmpty {
            return String(email.prefix(while: { $0 != "@" }))
        }
        return "Account"
    }

    /// Anonymous FIRST (owner item 86): `isAnonymousAccount` reads /auth/me's
    /// `accountType` / `isAnonymous` when the backend sends them, so this no
    /// longer depends on recognising the synthetic email. The account number is
    /// the account's only credential, so signing out says to keep it.
    private var signOutSubtitle: String {
        if authVM.isAnonymousAccount {
            return "Anonymous account. Keep your account number to sign back in."
        }
        if let email = authVM.userEmail, !email.isEmpty { return email }
        return "Sign out of this device"
    }

    /// Android shows "Public IP · {ip}" here, polled from the running VPN
    /// service — iOS has no public-IP plumbing, so the connected state names
    /// the selected server instead of showing a stale prompt.
    private var connectionDetail: String {
        switch vpnVM.tunnelPhase {
        case .protected:
            if let server = vpnVM.selectedServer { return "Connected · \(server.name)" }
            return "Connected"
        case .connecting:
            return vpnVM.selectedServer?.name ?? "Setting up the tunnel"
        case .disconnected:
            return "Tap Connect to start"
        }
    }

    /// MR-974: "Protected" only once a handshake is proven on the session;
    /// a started tunnel nobody has answered yet is still connecting.
    private var connectionStatus: String {
        switch vpnVM.tunnelPhase {
        case .protected: return "Protected"
        case .connecting: return "Connecting…"
        case .disconnected: return "Not connected"
        }
    }

    // MARK: - Small pieces

    /// Plain uppercase section label (Android `SectionLabel` — deliberately
    /// NOT the tick-bar SectionHeader used on Settings).
    private func sectionLabel(_ text: String) -> some View {
        Text(text.uppercased())
            .font(BirdoTheme.Fonts.sectionHeader)
            .tracking(1.5)
            .foregroundStyle(BirdoTheme.onSurfaceMuted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, 4)
            .accessibilityAddTraits(.isHeader)
    }

    private var copiedToast: some View {
        Text("Account number copied")
            .birdoFont(13, weight: .medium)
            .foregroundStyle(BirdoTheme.onSurface)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Capsule().fill(BirdoTheme.surfaceElevated))
            .overlay(Capsule().strokeBorder(BirdoTheme.hairline, lineWidth: 1))
            .padding(.bottom, 24)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
    }

    private static func wholeGb(_ value: Double) -> String {
        value.truncatingRemainder(dividingBy: 1) == 0
            ? String(Int(value))
            : String(format: "%.1f", value)
    }

    /// ISO instant / plain date → "MMM d, yyyy" in the device timezone;
    /// nil / parse failure → nil (Android `formatRenewalDate`).
    /// MR-2260: nil for the free (RECON) plan, which never renews, and for any
    /// date already in the past (never "Renews" a day that has gone).
    static func renewalDateToShow(plan: String, raw: String?, now: Date = Date()) -> String? {
        if plan.uppercased() == "RECON" { return nil }
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        guard let date = parseInstantOrDate(raw) else { return nil }
        if date < Calendar.current.startOfDay(for: now) { return nil }
        let formatter = DateFormatter()
        // Fixed-format string ⇒ fixed locale + Gregorian calendar, or users on
        // non-Gregorian device calendars see a wrong date (twin of LimitView).
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "MMM d, yyyy"
        return formatter.string(from: date)
    }

    private static func parseInstantOrDate(_ raw: String) -> Date? {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFractional.date(from: raw) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: raw) { return date }
        // Plain "yyyy-MM-dd" (or a date-time whose time part failed above).
        let dayOnly = DateFormatter()
        dayOnly.locale = Locale(identifier: "en_US_POSIX")
        dayOnly.dateFormat = "yyyy-MM-dd"
        return dayOnly.date(from: String(raw.prefix(while: { $0 != "T" })))
    }
}

// MARK: - Action row

/// Tappable settings-style row: 36pt icon chip, title + subtitle, trailing
/// chevron. Destructive rows go red (icon + title), matching Android.
private struct ProfileActionRow: View {
    let icon: String
    let title: String
    let subtitle: String?
    var destructive: Bool = false
    let action: () -> Void

    init(icon: String,
         title: String,
         subtitle: String?,
         destructive: Bool = false,
         action: @escaping () -> Void) {
        self.icon = icon
        self.title = title
        self.subtitle = subtitle
        self.destructive = destructive
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            BirdoCard(horizontalPadding: 14, verticalPadding: 14) {
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: BirdoTheme.Radius.sm, style: .continuous)
                        .fill(BirdoTheme.surfaceRaised)
                        .frame(width: 36, height: 36)
                        .overlay(
                            RoundedRectangle(cornerRadius: BirdoTheme.Radius.sm, style: .continuous)
                                .strokeBorder(BirdoTheme.hairlineSoft, lineWidth: 1)
                        )
                        .overlay(
                            Image(systemName: icon)
                                .birdoFont(18, max: 26)
                                .foregroundStyle(destructive ? BirdoTheme.red : BirdoTheme.accent)
                        )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .birdoFont(14, weight: .semibold)
                            .foregroundStyle(destructive ? BirdoTheme.red : BirdoTheme.onBackground)
                        if let subtitle {
                            Text(subtitle)
                                .birdoFont(12)
                                .foregroundStyle(BirdoTheme.onSurfaceMuted)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.right")
                        .birdoFont(14, weight: .semibold)
                        .foregroundStyle(BirdoTheme.onSurfaceFaint)
                }
            }
        }
        .buttonStyle(PressScaleButtonStyle())
        .accessibilityElement(children: .combine)
    }
}
