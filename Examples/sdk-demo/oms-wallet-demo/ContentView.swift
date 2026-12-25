import SwiftUI
import Combine
import OMSWallet
#if os(iOS)
import GoogleSignIn
import UIKit
import SafariServices
#elseif os(macOS)
import AppKit
#endif

// MARK: - Clipboard helper

enum Clipboard {
    static func copy(_ string: String) {
        #if os(iOS)
        UIPasteboard.general.string = string
        #elseif os(macOS)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(string, forType: .string)
        #endif
    }
}

// MARK: - Chains

private let supportedNetworks: [Network] = Network.supportedNetworks
private let oidcRedirectUri = "omsclientswiftdemo://auth/callback"
private let googleIssuer = "https://accounts.google.com"
private let googleWebClientId = "970987756660-0dh5gubqfiugm452raf7mm39qaq639hn.apps.googleusercontent.com"
#if os(iOS)
private let googleIOSClientId = "970987756660-remcfkci9g8bh1gjd4alg14elgtnsukt.apps.googleusercontent.com"
#endif

struct SafariAuthSession: Identifiable {
    let url: URL

    var id: String {
        url.absoluteString
    }
}

struct SessionExpiredPrompt: Identifiable {
    let id = UUID()
    let event: OMSWalletExpiredSession

    var email: String? {
        event.session.auth.email
    }
}

private enum DemoAuthError: Error, LocalizedError {
    case invalidAuthorizationURL
    case invalidSessionLifetime
    #if os(iOS)
    case googlePresenterUnavailable
    case missingGoogleIdToken
    #endif

    var errorDescription: String? {
        switch self {
        case .invalidAuthorizationURL:
            return "The authorization URL could not be opened."
        case .invalidSessionLifetime:
            return "Enter a session length from 1 to \(WalletClient.maxSessionLifetimeSeconds.formatted()) seconds."
        #if os(iOS)
        case .googlePresenterUnavailable:
            return "Unable to present Google sign-in."
        case .missingGoogleIdToken:
            return "Google sign-in did not return an ID token."
        #endif
        }
    }
}

#if os(iOS)
@MainActor
private func currentPresentingViewController() -> UIViewController? {
    UIApplication.shared.connectedScenes
        .compactMap { $0 as? UIWindowScene }
        .flatMap(\.windows)
        .first { $0.isKeyWindow }?
        .rootViewController?
        .topMostPresentedViewController
}

private extension UIViewController {
    var topMostPresentedViewController: UIViewController {
        if let presentedViewController {
            return presentedViewController.topMostPresentedViewController
        }
        if let navigationController = self as? UINavigationController,
           let visibleViewController = navigationController.visibleViewController {
            return visibleViewController.topMostPresentedViewController
        }
        if let tabBarController = self as? UITabBarController,
           let selectedViewController = tabBarController.selectedViewController {
            return selectedViewController.topMostPresentedViewController
        }
        return self
    }
}
#endif

@MainActor
fileprivate final class FeeOptionSelectionRequest: Identifiable {
    let id = UUID()
    let options: [FeeOptionWithBalance]

    private var continuation: CheckedContinuation<FeeOptionSelection?, Error>?

    init(
        options: [FeeOptionWithBalance],
        continuation: CheckedContinuation<FeeOptionSelection?, Error>
    ) {
        self.options = options
        self.continuation = continuation
    }

    var isResolved: Bool {
        continuation == nil
    }

    func select(_ option: FeeOptionWithBalance) {
        resume(returning: option.selection)
    }

    func cancel() {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(throwing: CancellationError())
    }

    private func resume(returning selection: FeeOptionSelection?) {
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(returning: selection)
    }
}

// MARK: - Styling

private var appBackgroundColor: Color {
    DesignTokens.Color.page
}

private var panelBackgroundColor: Color {
    DesignTokens.Color.surface
}

private var panelBorderColor: Color {
    DesignTokens.Color.headerBorder
}

private var fieldBackground: some View {
    RoundedRectangle(cornerRadius: DesignTokens.Radius.input)
        .fill(panelBackgroundColor)
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.input)
                .stroke(DesignTokens.Color.border, lineWidth: DesignTokens.Stroke.defaultWidth)
        )
}

private extension View {
    func tokenTextInput() -> some View {
        self
            .textFieldStyle(.plain)
            .foregroundStyle(DesignTokens.Color.primaryText)
            .tint(DesignTokens.Color.info)
            .padding(14)
            .background(fieldBackground)
    }
}

// MARK: - USDC

/// USDC contract on the configured chain.
private let usdcContractAddress = "0x41E94Eb019C0762f9Bfcf9Fb1E58725BfB0e7582"

/// USDC has 6 decimals. Raw balance is an atomic-unit integer string.
private func formatUSDCBalance(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "0.00" }

    let decimals = 6
    let padded = trimmed.count <= decimals
        ? String(repeating: "0", count: decimals - trimmed.count + 1) + trimmed
        : trimmed
    let splitIdx = padded.index(padded.endIndex, offsetBy: -decimals)
    let whole = String(padded[..<splitIdx])
    let frac = String(padded[splitIdx...].prefix(2))

    let wholeStripped = String(whole.drop(while: { $0 == "0" }))
    let wholeOut = wholeStripped.isEmpty ? "0" : wholeStripped
    return "\(wholeOut).\(frac)"
}

private func formatNativeTokenBalance(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "0" }

    let formatted = trimmed.contains(".")
        ? trimmed
        : ((try? formatUnits(value: trimmed, decimals: 18)) ?? "0")
    return trimBalanceDisplay(formatted, maxFractionDigits: 6)
}

private func trimBalanceDisplay(_ value: String, maxFractionDigits: Int) -> String {
    guard maxFractionDigits > 0 else {
        return String(value.split(separator: ".", omittingEmptySubsequences: false).first ?? "")
    }

    let parts = value.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 2 else { return value }

    let whole = parts[0].isEmpty ? "0" : String(parts[0])
    let fraction = String(parts[1])
    let limitedFraction = String(fraction.prefix(maxFractionDigits))
    let trimmedFraction = String(limitedFraction.reversed().drop(while: { $0 == "0" }).reversed())

    guard !trimmedFraction.isEmpty else {
        let hasTinyRemainder = whole == "0" && fraction.dropFirst(maxFractionDigits).contains { $0 != "0" }
        if hasTinyRemainder {
            return "<0.\(String(repeating: "0", count: maxFractionDigits - 1))1"
        }
        return whole
    }

    return "\(whole).\(trimmedFraction)"
}

// MARK: - App State

enum AppScreen {
    case introduction
    case login
    case confirmCode
    case walletSelection(PendingWalletSelection)
    case wallet
}

@MainActor
final class AppViewModel: ObservableObject {
    @Published var screen: AppScreen = .introduction
    @Published var isLoading: Bool = false
    @Published var error: GenericAppError?
    @Published var safariAuthSession: SafariAuthSession?
    @Published var sessionExpiredPrompt: SessionExpiredPrompt?
    @Published fileprivate var feeOptionSelectionRequest: FeeOptionSelectionRequest?
    @Published var useManualWalletSelection: Bool = false
    /// Type of the active wallet, shown by the wallet screen's type switcher.
    @Published var selectedWalletType: DemoWalletType = .ethereum
    /// Type the wallet screen is switching to while `switchWalletType` runs.
    @Published var switchingWalletType: DemoWalletType?
    @Published var loginEmail: String = ""
    @Published var sessionLifetimeText: String = "604800"
    @Published var omsWallet: OMSWallet = try! OMSWallet(
        publishableKey: "pk_dev_sdbx_01m5a72g1hpk1_01mach465qe82t9zsdnbe5d7vx"
    )
    /// The SDK's active wallet, kept current by the session change observer so views update.
    @Published private(set) var activeWallet: Wallet?
    /// Identities linked to the active wallet, from `listAccounts()`.
    @Published var linkedAccounts: [LinkedAccount] = []
    /// Email a link code was sent to, until `completeEmailLink` finishes.
    @Published var pendingEmailLink: String?
    /// Message shown on the Accounts tab, for example when WaaS asks for a fresh sign-in.
    @Published var accountNotice: String?
    @Published var isAccountBusy: Bool = false
    private var sessionChangeObservation: OMSWalletSessionChangeObservation?

    init() {
        // Observe first, then read, so no change is missed.
        sessionChangeObservation = omsWallet.wallet.addSessionChangeObserver { [weak self] change in
            self?.handleSessionChange(change)
        }
        activeWallet = omsWallet.wallet.activeWallet
    }

    private var walletSelectionBehavior: WalletSelectionBehavior {
        useManualWalletSelection ? .manual : .automatic
    }

    /// Wallet family to sign in with. Fresh sign-ins use the SDK default (Ethereum) and switch
    /// type on the wallet screen; reauthentication keeps the expired wallet's family. An expiry
    /// during a pending wallet selection has no wallet, so it uses Ethereum.
    private var reauthWalletType: WalletType?

    private var walletType: WalletType {
        reauthWalletType ?? .ethereum
    }

    var sessionLifetimeSeconds: UInt32? {
        let trimmed = sessionLifetimeText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let seconds = UInt32(trimmed),
              seconds >= 1,
              seconds <= WalletClient.maxSessionLifetimeSeconds else {
            return nil
        }
        return seconds
    }

    func checkSession() async {
        if omsWallet.wallet.activeWallet != nil {
            showWallet()
        } else {
            screen = .introduction
        }
    }

    /// Shows the wallet screen for the active wallet; the restored or newly signed-in wallet
    /// keeps its own type.
    private func showWallet() {
        reauthWalletType = nil
        if let walletType = DemoWalletType(omsWallet.wallet.activeWallet?.type) {
            selectedWalletType = walletType
        }
        screen = .wallet
    }

    /// Activates the account's first wallet of `type`, creating one when none exists.
    func switchWalletType(to type: DemoWalletType) async {
        guard switchingWalletType == nil,
              omsWallet.wallet.activeWallet?.type != type.walletType else {
            return
        }

        switchingWalletType = type
        defer { switchingWalletType = nil }

        do {
            let existing = try await omsWallet.wallet.listWallets().first { $0.type == type.walletType }
            if let existing {
                try await omsWallet.wallet.useWallet(walletId: existing.id)
            } else {
                try await omsWallet.wallet.createWallet(walletType: type.walletType)
            }
            if let walletType = DemoWalletType(omsWallet.wallet.activeWallet?.type) {
                selectedWalletType = walletType
            }
        } catch {
            present(error)
        }
    }

    func signOut() {
        do {
            #if os(iOS)
            GIDSignIn.sharedInstance.signOut()
            #endif
            try omsWallet.wallet.signOut()
            safariAuthSession = nil
            sessionExpiredPrompt = nil
            reauthWalletType = nil
            resetAccountState()
            screen = .introduction
        } catch {
            present(error)
        }
    }

    // MARK: Login

    func signInAsGuest() async {
        isLoading = true
        defer { isLoading = false }

        do {
            try await omsWallet.wallet.signInAsGuest(walletType: walletType)
            showWallet()
        } catch {
            present(error)
        }
    }

    func submitLogin() async {
        let input = loginEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else {
            return
        }
        guard let lifetimeSeconds = sessionLifetimeSeconds else {
            present(DemoAuthError.invalidSessionLifetime)
            return
        }

        isLoading = true
        defer { isLoading = false }

        do {
            try await omsWallet.wallet.startEmailAuth(
                email: input,
                sessionLifetimeSeconds: lifetimeSeconds
            )
            screen = .confirmCode
        } catch {
            present(error)
        }
    }

    #if os(iOS)
    func startGoogleIdTokenAuth() async {
        guard let lifetimeSeconds = sessionLifetimeSeconds else {
            present(DemoAuthError.invalidSessionLifetime)
            return
        }

        isLoading = true
        defer { isLoading = false }

        do {
            let idToken = try await requestGoogleIdToken()
            let result = try await omsWallet.wallet.signInWithOidcIdToken(
                idToken: idToken,
                issuer: googleIssuer,
                audience: googleWebClientId,
                walletType: walletType,
                walletSelection: walletSelectionBehavior,
                sessionLifetimeSeconds: lifetimeSeconds,
                provider: "google",
                providerLabel: "Google"
            )

            switch result {
            case .walletSelected:
                showWallet()
            case .walletSelection(let pendingSelection):
                screen = .walletSelection(pendingSelection)
            }
        } catch {
            present(error)
        }
    }

    private func requestGoogleIdToken() async throws -> String {
        guard let presentingViewController = currentPresentingViewController() else {
            throw DemoAuthError.googlePresenterUnavailable
        }

        GIDSignIn.sharedInstance.configuration = GIDConfiguration(
            clientID: googleIOSClientId,
            serverClientID: googleWebClientId
        )

        let signInResult = try await signInWithGoogle(presentingViewController: presentingViewController)
        let user = try await refreshGoogleTokens(for: signInResult.user)
        guard let idToken = user.idToken?.tokenString else {
            throw DemoAuthError.missingGoogleIdToken
        }
        return idToken
    }

    private func signInWithGoogle(presentingViewController: UIViewController) async throws -> GIDSignInResult {
        try await withCheckedThrowingContinuation { continuation in
            GIDSignIn.sharedInstance.signIn(withPresenting: presentingViewController) { result, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let result else {
                    continuation.resume(throwing: DemoAuthError.missingGoogleIdToken)
                    return
                }
                continuation.resume(returning: result)
            }
        }
    }

    private func refreshGoogleTokens(for user: GIDGoogleUser) async throws -> GIDGoogleUser {
        try await withCheckedThrowingContinuation { continuation in
            user.refreshTokensIfNeeded { refreshedUser, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let refreshedUser else {
                    continuation.resume(throwing: DemoAuthError.missingGoogleIdToken)
                    return
                }
                continuation.resume(returning: refreshedUser)
            }
        }
    }
    #endif

    func startGoogleRedirectAuth() async {
        await startOIDCRedirectAuth(provider: OMSRelayOIDCProviders.google)
    }

    func startAppleRedirectAuth() async {
        await startOIDCRedirectAuth(provider: OMSRelayOIDCProviders.apple)
    }

    private func startOIDCRedirectAuth(provider: OMSRelayOIDCProvider) async {
        guard let lifetimeSeconds = sessionLifetimeSeconds else {
            present(DemoAuthError.invalidSessionLifetime)
            return
        }

        isLoading = true
        defer { isLoading = false }

        do {
            let started = try await omsWallet.wallet.startOIDCRedirectAuth(
                provider: provider,
                omsRelayReturnURI: oidcRedirectUri,
                walletType: walletType,
                walletSelection: walletSelectionBehavior,
                sessionLifetimeSeconds: lifetimeSeconds
            )
            guard let authorizationURL = URL(string: started.authorizationURL) else {
                throw DemoAuthError.invalidAuthorizationURL
            }

            #if os(iOS)
            safariAuthSession = SafariAuthSession(url: authorizationURL)
            #elseif os(macOS)
            NSWorkspace.shared.open(authorizationURL)
            #endif
        } catch {
            present(error)
        }
    }

    func handleOpenURL(_ url: URL) async {
        do {
            let result = try await omsWallet.wallet.handleOIDCRedirectCallback(
                url.absoluteString
            )

            switch result {
            case .completed(.walletSelected):
                safariAuthSession = nil
                showWallet()
            case .completed(.walletSelection(let pendingSelection)):
                safariAuthSession = nil
                screen = .walletSelection(pendingSelection)
            case .notOIDCRedirectCallback, .noPendingAuth:
                await handleOIDCRedirectLinkCallback(url)
            }
        } catch {
            safariAuthSession = nil
            present(error)
        }
    }

    // MARK: Accounts

    /// Completes a redirect `startGoogleRedirectLink` started; ignores other URLs.
    private func handleOIDCRedirectLinkCallback(_ url: URL) async {
        isAccountBusy = true
        defer { isAccountBusy = false }

        do {
            guard try await omsWallet.wallet.handleOIDCRedirectLinkCallback(url.absoluteString) else {
                return
            }
            safariAuthSession = nil
            accountNotice = "Google account linked."
            await loadLinkedAccounts()
        } catch {
            safariAuthSession = nil
            presentAccountError(error)
        }
    }

    func refreshLinkedAccounts() async {
        isAccountBusy = true
        defer { isAccountBusy = false }
        await loadLinkedAccounts()
    }

    private func loadLinkedAccounts() async {
        do {
            linkedAccounts = try await omsWallet.wallet.listAccounts()
        } catch {
            presentAccountError(error)
        }
    }

    func startEmailLink(email: String) async {
        let email = email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !email.isEmpty else { return }
        await runAccountAction {
            try await omsWallet.wallet.startEmailLink(email: email)
            pendingEmailLink = email
            accountNotice = "Code sent to \(email)."
        }
    }

    func completeEmailLink(code: String) async {
        await runAccountAction {
            try await omsWallet.wallet.completeEmailLink(code: code)
            accountNotice = "\(pendingEmailLink ?? "Email") linked."
            pendingEmailLink = nil
            await loadLinkedAccounts()
        }
    }

    func cancelEmailLink() {
        pendingEmailLink = nil
        accountNotice = nil
    }

    func startGoogleRedirectLink() async {
        await runAccountAction {
            let started = try await omsWallet.wallet.startOIDCRedirectLink(
                provider: OMSRelayOIDCProviders.google,
                omsRelayReturnURI: oidcRedirectUri
            )
            guard let authorizationURL = URL(string: started.authorizationURL) else {
                throw DemoAuthError.invalidAuthorizationURL
            }

            #if os(iOS)
            safariAuthSession = SafariAuthSession(url: authorizationURL)
            #elseif os(macOS)
            NSWorkspace.shared.open(authorizationURL)
            #endif
        }
    }

    func unlinkAccount(_ account: LinkedAccount) async {
        await runAccountAction {
            try await omsWallet.wallet.unlinkAccount(identity: account.identity)
            accountNotice = "\(linkedAccountTitle(account)) unlinked."
            await loadLinkedAccounts()
        }
    }

    func deleteGuestAccount() {
        do {
            try omsWallet.wallet.deleteGuestAccount()
            resetAccountState()
            screen = .introduction
        } catch {
            present(error)
        }
    }

    private func resetAccountState() {
        linkedAccounts = []
        pendingEmailLink = nil
        accountNotice = nil
    }

    private func runAccountAction(_ action: () async throws -> Void) async {
        isAccountBusy = true
        defer { isAccountBusy = false }
        accountNotice = nil

        do {
            try await action()
        } catch {
            presentAccountError(error)
        }
    }

    /// Shows WaaS's step-up refusal on the Accounts tab; other errors open the error window.
    private func presentAccountError(_ error: Error) {
        if let error = error as? OMSWalletError, error.code == .stepUpRequired {
            accountNotice = "Linking needs a sign-in less than 10 minutes old. Sign out, sign in again, then link."
            return
        }
        present(error)
    }

    // MARK: Confirm Code

    func submitConfirmCode(code: String) async {
        isLoading = true
        defer { isLoading = false }

        do {
            let result = try await omsWallet.wallet.completeEmailAuth(
                code: code,
                walletSelection: walletSelectionBehavior,
                walletType: walletType
            )
            switch result {
            case .walletSelected:
                showWallet()
            case .walletSelection(let pendingSelection):
                screen = .walletSelection(pendingSelection)
            }
        } catch {
            present(error)
        }
    }

    func selectWallet(_ wallet: Wallet, from pendingSelection: PendingWalletSelection) async {
        await completeWalletSelection {
            try await pendingSelection.selectWallet(walletId: wallet.id)
        }
    }

    func createWallet(from pendingSelection: PendingWalletSelection) async {
        await completeWalletSelection {
            try await pendingSelection.createAndSelectWallet()
        }
    }

    func cancelWalletSelection() {
        isLoading = false
        safariAuthSession = nil
        do {
            try omsWallet.wallet.signOut()
        } catch {
            present(error)
        }
        reauthWalletType = nil
        screen = .login
    }

    private func completeWalletSelection(
        _ operation: () async throws -> WalletActivationResult
    ) async {
        isLoading = true
        defer { isLoading = false }

        do {
            _ = try await operation()
            showWallet()
        } catch {
            present(error)
        }
    }

    func retryExpiredSession(_ prompt: SessionExpiredPrompt) async {
        sessionExpiredPrompt = nil

        if let email = prompt.email {
            loginEmail = email
        }

        switch prompt.event.session.auth {
        #if os(iOS)
        case .oidc(let auth) where auth.provider == "google" && auth.flow == .idToken:
            await startGoogleIdTokenAuth()
        #endif
        case .oidc(let auth) where auth.provider == "google":
            await startGoogleRedirectAuth()
        case .oidc(let auth) where auth.provider == "apple":
            await startAppleRedirectAuth()
        case .email:
            guard let email = prompt.email else {
                screen = .login
                return
            }
            loginEmail = email
            await submitLogin()
        case .oidc, .oauth2, .guest:
            screen = .login
        }
    }

    func dismissExpiredSessionPrompt() {
        sessionExpiredPrompt = nil
        screen = .login
    }

    private func handleSessionChange(_ change: OMSWalletSessionChangeEvent) {
        activeWallet = change.activeWallet
        switch change {
        case .expired(let expired):
            handleSessionExpired(expired)
        case .restored:
            // A launch while the device was locked restores the session once it is unlocked.
            if case .introduction = screen {
                showWallet()
            }
        case .walletChanged, .expiryUpdated, .signedIn:
            if let walletType = DemoWalletType(change.activeWallet?.type) {
                selectedWalletType = walletType
            }
        case .signedOut:
            // For example another process sharing the keychain signed in again.
            if case .wallet = screen {
                screen = .introduction
            }
        }
    }

    private func handleSessionExpired(_ event: OMSWalletExpiredSession) {
        safariAuthSession = nil
        feeOptionSelectionRequest?.cancel()
        feeOptionSelectionRequest = nil
        if let email = event.session.auth.email {
            loginEmail = email
        }
        // Sign the user back in to the expired wallet's family; an expiry during a pending wallet
        // selection has no wallet, so it uses Ethereum.
        reauthWalletType = DemoWalletType(event.wallet?.type)?.walletType
        screen = .login
        sessionExpiredPrompt = SessionExpiredPrompt(event: event)
    }

    func present(_ error: Error) {
        if let appError = GenericAppError(error) {
            self.error = appError
        }
    }

    func selectFeeOption(_ options: [FeeOptionWithBalance]) async throws -> FeeOptionSelection? {
        guard !options.isEmpty else { return nil }

        return try await withCheckedThrowingContinuation { continuation in
            feeOptionSelectionRequest?.cancel()
            feeOptionSelectionRequest = FeeOptionSelectionRequest(
                options: options,
                continuation: continuation
            )
        }
    }

    fileprivate func clearFeeOptionSelectionRequest(_ request: FeeOptionSelectionRequest) {
        guard feeOptionSelectionRequest?.id == request.id else { return }
        feeOptionSelectionRequest = nil
    }
}

// MARK: - Root

struct ContentView: View {
    @StateObject private var vm = AppViewModel()

    var body: some View {
        Group {
            switch vm.screen {
            case .introduction:
                IntroductionWindow()
            case .login:
                LoginWindow()
            case .confirmCode:
                ConfirmCodeWindow()
            case .walletSelection(let pendingSelection):
                WalletSelectionWindow(pendingSelection: pendingSelection)
            case .wallet:
                WalletWindow()
            }
        }
        .environmentObject(vm)
        .genericErrorWindow(error: $vm.error)
        .sessionExpiredAlert(prompt: $vm.sessionExpiredPrompt) { prompt in
            Task {
                await vm.retryExpiredSession(prompt)
            }
        } dismiss: {
            vm.dismissExpiredSessionPrompt()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(appBackgroundColor)
        .task {
            await vm.checkSession()
        }
        .onOpenURL { url in
            #if os(iOS)
            if GIDSignIn.sharedInstance.handle(url) {
                return
            }
            #endif
            Task {
                await vm.handleOpenURL(url)
            }
        }
        #if os(iOS)
        .sheet(item: $vm.safariAuthSession) { session in
            SafariView(url: session.url)
                .ignoresSafeArea()
        }
        #endif
    }
}

// MARK: - Introduction Window

struct IntroductionWindow: View {
    @EnvironmentObject private var vm: AppViewModel

    var body: some View {
        NavigationScreenContainer(maxWidth: 440) {
            VStack(spacing: 0) {
                VStack(alignment: .center, spacing: 18) {
                    Image("logo")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 72, height: 72)
                        .accessibilityLabel("Sequence logo")

                    VStack(alignment: .center, spacing: 10) {
                        DesignText("OMS Wallet demo", variant: .title)
                            .multilineTextAlignment(.center)

                        DesignText("Try wallet authentication, balances, transactions, contract calls, and message signing from one demo wallet.", variant: .body)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(.top, 72)

                VStack(alignment: .leading, spacing: 12) {
                    IntroductionFeatureRow(systemImage: "person.crop.circle.badge.checkmark", title: "Authenticate", subtitle: "Start email, Google, Apple or guest wallet auth.")
                    IntroductionFeatureRow(systemImage: "creditcard", title: "Review assets", subtitle: "Check native and USDC balances by network.")
                    IntroductionFeatureRow(systemImage: "paperplane", title: "Execute actions", subtitle: "Send value, call contracts, and sign messages.")
                }
                .padding(.top, 40)

                Spacer()

                Button {
                    vm.screen = .login
                } label: {
                    label(for: "Get started", loading: false)
                }
                .buttonStyle(DesignButtonStyle(variant: .primary))
                .padding(.bottom, 24)
            }
        }
    }
}

private struct IntroductionFeatureRow: View {
    let systemImage: String
    let title: String
    let subtitle: String

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: systemImage)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(DesignTokens.Color.info)
                .frame(width: 32, height: 32)
                .background(DesignTokens.Color.infoSoft)
                .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.button))

            VStack(alignment: .leading, spacing: 3) {
                DesignText(title, variant: .caption)
                    .font(.custom(DesignTokens.Typography.family, size: 14).weight(.bold))

                DesignText(subtitle, variant: .caption)
            }
        }
    }
}

// MARK: - Login Window

struct LoginWindow: View {
    @EnvironmentObject private var vm: AppViewModel
    @FocusState private var emailFocused: Bool

    var body: some View {
        NavigationScreenContainer(maxWidth: 440) {
            VStack(spacing: 0) {
                AuthWelcomeHeader(
                    title: "Sign in to OMS Wallet demo",
                    subtitle: "Sign in to continue to your wallet."
                )
                .padding(.top, 64)

                FieldGroup(title: "Email address", titleStyle: .secondary) {
                    TextField("you@example.com", text: $vm.loginEmail)
                        .tokenTextInput()
                        .autocorrectionDisabled()
                        .focused($emailFocused)
                        #if os(iOS)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        #endif
                }
                .padding(.top, 32)

                FieldGroup(title: "Session length", titleStyle: .secondary) {
                    HStack(spacing: 10) {
                        TextField("604800", text: $vm.sessionLifetimeText)
                            .monospacedDigit()
                            .tokenTextInput()
                            #if os(iOS)
                            .keyboardType(.numberPad)
                            #endif

                        DesignText("seconds", variant: .caption)
                    }
                }
                .padding(.top, 16)

                ManualWalletSelectionToggle()
                    .padding(.top, 16)

                Spacer()

                Button {
                    Task { await vm.submitLogin() }
                } label: {
                    label(for: "Continue", loading: vm.isLoading)
                }
                .buttonStyle(DesignButtonStyle(variant: .primary))
                .disabled(vm.loginEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || vm.sessionLifetimeSeconds == nil || vm.isLoading)

                #if os(iOS)
                Button {
                    Task { await vm.startGoogleIdTokenAuth() }
                } label: {
                    label(for: "Continue with Google ID token", systemImage: "person.crop.circle.badge.checkmark", loading: vm.isLoading)
                }
                .buttonStyle(DesignButtonStyle(variant: .secondary))
                .disabled(vm.isLoading)
                .padding(.top, 12)
                #endif

                Button {
                    Task { await vm.startGoogleRedirectAuth() }
                } label: {
                    label(for: "Continue with Google redirect", systemImage: "globe", loading: vm.isLoading)
                }
                .buttonStyle(DesignButtonStyle(variant: .secondary))
                .disabled(vm.isLoading)
                .padding(.top, 8)

                Button {
                    Task { await vm.startAppleRedirectAuth() }
                } label: {
                    label(for: "Continue with Apple", systemImage: "apple.logo", loading: vm.isLoading)
                }
                .buttonStyle(DesignButtonStyle(variant: .secondary))
                .disabled(vm.isLoading)
                .padding(.top, 8)

                Button {
                    Task { await vm.signInAsGuest() }
                } label: {
                    label(for: "Continue as guest", systemImage: "person.crop.circle.badge.questionmark", loading: vm.isLoading)
                }
                .buttonStyle(DesignButtonStyle(variant: .secondary))
                .disabled(vm.isLoading)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
        }
        .onAppear { emailFocused = true }
    }
}

// MARK: - Confirm Code Window

struct ConfirmCodeWindow: View {
    @EnvironmentObject private var vm: AppViewModel
    @State private var codeText: String = ""

    var body: some View {
        NavigationScreenContainer(maxWidth: 440) {
            VStack(spacing: 0) {
                AuthWelcomeHeader(
                    subtitle: "Verify your email to finish signing in."
                )
                .padding(.top, 64)

                DesignText("Enter the 6-digit code sent to your email.", variant: .caption)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 32)

                VerificationCodeInput(code: $codeText)
                    .padding(.top, 32)

                ManualWalletSelectionToggle()
                    .padding(.top, 24)

                Spacer()

                Button {
                    Task { await vm.submitConfirmCode(code: codeText) }
                } label: {
                    label(for: "Verify", loading: vm.isLoading)
                }
                .buttonStyle(DesignButtonStyle(variant: .primary))
                .disabled(codeText.count != 6 || vm.isLoading)
                .padding(.bottom, 12)

                Button {
                    vm.screen = .login
                    codeText = ""
                } label: {
                    label(for: "Back", loading: false)
                }
                .buttonStyle(DesignButtonStyle(variant: .secondary))
                .disabled(vm.isLoading)
                .padding(.bottom, 24)
            }
        }
    }
}

// MARK: - Wallet Selection Window

struct WalletSelectionWindow: View {
    @EnvironmentObject private var vm: AppViewModel
    let pendingSelection: PendingWalletSelection

    var body: some View {
        NavigationScreenContainer(maxWidth: 520) {
            VStack(alignment: .leading, spacing: 0) {
                AuthWelcomeHeader(
                    title: "Select a wallet",
                    subtitle: "Select a wallet to finish signing in."
                )
                .padding(.top, 48)

                VStack(alignment: .leading, spacing: 20) {
                    walletsSection
                    createSection

                    if vm.isLoading {
                        ProgressView()
                            .tint(DesignTokens.Color.info)
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                }
                .padding(.top, 32)

                Spacer()

                Button {
                    vm.cancelWalletSelection()
                } label: {
                    label(for: "Cancel", systemImage: "xmark", loading: false)
                }
                .buttonStyle(DesignButtonStyle(variant: .secondary))
                .disabled(vm.isLoading)
                .padding(.bottom, 24)
            }
        }
    }

    private var walletsSection: some View {
        FieldGroup(title: "Wallets", titleStyle: .secondary) {
            VStack(spacing: 8) {
                if pendingSelection.wallets.isEmpty {
                    WalletSelectionRow(
                        title: "No \(walletTypeLabel) wallets",
                        subtitle: "Create a wallet to continue",
                        leadingText: walletLeadingText,
                        isEnabled: false
                    )
                } else {
                    ForEach(pendingSelection.wallets, id: \.id) { wallet in
                Button {
                    Task { await vm.selectWallet(wallet, from: pendingSelection) }
                } label: {
                            WalletSelectionRow(
                                title: shortWalletAddress(wallet.address),
                                subtitle: walletSelectionSubtitle(wallet),
                                leadingText: walletLeadingText
                            )
                }
                .buttonStyle(.plain)
                .foregroundStyle(DesignTokens.Color.primaryText)
                .disabled(vm.isLoading)
                    }
                }
            }
        }
    }

    private var createSection: some View {
        FieldGroup(title: "Create", titleStyle: .secondary) {
            Button {
                Task { await vm.createWallet(from: pendingSelection) }
            } label: {
                WalletSelectionRow(
                    title: "Create New Wallet",
                    subtitle: "\(walletTypeLabel) wallet",
                    leadingText: "+"
                )
            }
            .buttonStyle(.plain)
            .foregroundStyle(DesignTokens.Color.primaryText)
            .disabled(vm.isLoading)
        }
    }

    private var walletTypeLabel: String {
        pendingSelection.walletType.wireValue
    }

    private var walletLeadingText: String {
        switch pendingSelection.walletType {
        case .tron: "T"
        case .solana: "SOL"
        default: "0x"
        }
    }

    private func walletSelectionSubtitle(_ wallet: Wallet) -> String {
        [
            nonEmpty(wallet.reference),
            wallet.type.wireValue,
            nonEmpty(wallet.id)
        ]
        .compactMap { $0 }
        .joined(separator: " / ")
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return value
    }

    private func shortWalletAddress(_ address: String) -> String {
        guard address.count > 18 else { return address }
        return "\(address.prefix(10))...\(address.suffix(6))"
    }
}

enum DemoWalletType: String, CaseIterable, Identifiable {
    case ethereum = "Ethereum"
    case solana = "Solana"
    case tron = "Tron"

    var id: String { rawValue }

    init?(_ walletType: WalletType?) {
        switch walletType {
        case .ethereum: self = .ethereum
        case .solana: self = .solana
        case .tron: self = .tron
        default: return nil
        }
    }

    var walletType: WalletType {
        switch self {
        case .ethereum: .ethereum
        case .solana: .solana
        case .tron: .tron
        }
    }
}

/// Switches the signed-in account between its Ethereum, Solana, and Tron wallets.
private struct WalletTypeSwitcher: View {
    @EnvironmentObject private var vm: AppViewModel
    var isDisabled: Bool = false

    private var selection: Binding<DemoWalletType> {
        Binding(
            get: { vm.switchingWalletType ?? vm.selectedWalletType },
            set: { type in
                Task { await vm.switchWalletType(to: type) }
            }
        )
    }

    var body: some View {
        FieldGroup(title: "Wallet type") {
            Picker("Wallet type", selection: selection) {
                ForEach(DemoWalletType.allCases) { type in
                    Text(type.rawValue).tag(type)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(isDisabled || vm.switchingWalletType != nil || vm.feeOptionSelectionRequest != nil)

            if let switching = vm.switchingWalletType {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .tint(DesignTokens.Color.info)
                    DesignText("Switching to a \(switching.rawValue) wallet...", variant: .caption)
                }
            }
        }
    }
}

private struct ManualWalletSelectionToggle: View {
    @EnvironmentObject private var vm: AppViewModel

    var body: some View {
        DesignToggle("Use manual wallet selection", isOn: $vm.useManualWalletSelection)
        .toggleStyle(.switch)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct WalletSelectionRow: View {
    let title: String
    let subtitle: String
    let leadingText: String
    var isEnabled: Bool = true

    var body: some View {
        HStack(spacing: 12) {
            Text(leadingText)
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(DesignTokens.Color.primaryText)
                .frame(width: 38, height: 38)
                .background(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.button)
                        .fill(DesignTokens.Color.secondarySurface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.button)
                        .stroke(panelBorderColor, lineWidth: 1)
                )

            VStack(alignment: .leading, spacing: 3) {
                DesignText(title, variant: .caption)
                    .font(.custom(DesignTokens.Typography.family, size: 14).weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)

                DesignText(subtitle, variant: .caption)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            if isEnabled {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(DesignTokens.Color.secondaryText)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.input)
                .fill(panelBackgroundColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.input)
                .stroke(panelBorderColor, lineWidth: 1)
        )
        .opacity(isEnabled ? 1 : 0.72)
        .contentShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.input))
    }
}

// MARK: - Wallet Window

struct WalletWindow: View {
    @EnvironmentObject private var vm: AppViewModel
    @State private var didCopy: Bool = false
    @State private var nativeBalance: String = "—"
    @State private var nativeBalanceRaw: String = ""
    @State private var usdcBalance: String = "—"
    @State private var usdcBalanceRaw: String = ""
    @State private var isFetchingBalance: Bool = false
    @State private var selectedNetwork: Network = Network.amoy

    private func clearBalance() {
        nativeBalance = "—"
        nativeBalanceRaw = ""
        usdcBalance = "—"
        usdcBalanceRaw = ""
    }

    private func refreshBalance() async {
        guard let walletAddress = vm.activeWallet?.address else { return }
        isFetchingBalance = true
        clearBalance()
        defer { isFetchingBalance = false }

        do {
            let balances = try await vm.omsWallet.indexer.getBalances(
                GetBalancesParams(
                    walletAddress: walletAddress,
                    networks: [selectedNetwork],
                    contractAddresses: [usdcContractAddress],
                    includeMetadata: false
                )
            )
            if let raw = balances.balances.first?.balance {
                usdcBalance = formatUSDCBalance(raw)
                usdcBalanceRaw = raw
            } else {
                usdcBalance = "0.00"
                usdcBalanceRaw = "0"
            }

            let nativeTokenBalance = balances.nativeBalances.first {
                $0.chainId == Int64(selectedNetwork.id)
            }
            if let raw = nativeTokenBalance?.balance {
                nativeBalance = formatNativeTokenBalance(raw)
                nativeBalanceRaw = raw
            } else {
                nativeBalance = "0"
                nativeBalanceRaw = "0"
            }
        } catch {
            clearBalance()
            vm.present(error)
        }
    }

    var body: some View {
        switch vm.activeWallet?.type {
        case .tron:
            TronWalletWindow()
        case .solana:
            SolanaWalletWindow()
        default:
            evmWalletTabs
        }
    }

    private var evmWalletTabs: some View {
        TabView {
            walletTab
                .tabItem {
                    Label("Wallet", systemImage: "wallet.pass")
                }

            SendTransactionWindow(showsCloseButton: false)
                .environmentObject(vm)
                .tabItem {
                    Label("Send", systemImage: "arrow.up.circle")
                }

            CallContractWindow(onCompleted: {
                Task { await refreshBalance() }
            }, showsCloseButton: false)
            .environmentObject(vm)
            .tabItem {
                Label("Call", systemImage: "curlybraces")
            }

            SignMessageWindow(showsCloseButton: false)
                .environmentObject(vm)
                .tabItem {
                    Label("Sign", systemImage: "signature")
                }

            AccountsWindow()
                .tabItem {
                    Label("Accounts", systemImage: "person.2")
                }
        }
        .tint(DesignTokens.Color.info)
        #if os(macOS)
        .frame(minWidth: 640, minHeight: 560)
        #endif
    }

    private var walletTab: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 24) {
                    walletHeader
                    WalletTypeSwitcher(isDisabled: isFetchingBalance)
                    walletAddressBar
                    assetSection
                }
                .frame(maxWidth: 560)
                .padding(.top, 24)
                .padding(.horizontal, 20)
                .padding(.bottom, 88)
                .frame(maxWidth: .infinity)
            }
            .background(appBackgroundColor.ignoresSafeArea())
            .task {
                await refreshBalance()
            }
            .onChange(of: selectedNetwork) { _ in
                Task { await refreshBalance() }
            }
        }
    }

    private var walletHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            Text("Wallet")
                .font(.custom(DesignTokens.Typography.family, size: 34).weight(.bold))
                .foregroundStyle(DesignTokens.Color.primaryText)

            Spacer()

            DesignIconButton(
                systemImage: "rectangle.portrait.and.arrow.right",
                accessibilityLabel: "Sign out"
            ) {
                vm.signOut()
            }
            .help("Sign out")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var walletAddressBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Text(collapsedAddress(vm.activeWallet?.address ?? ""))
                    .font(.system(size: 22, weight: .semibold, design: .monospaced))
                    .foregroundStyle(DesignTokens.Color.primaryText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)

                Button {
                    guard let walletAddress = vm.activeWallet?.address else { return }
                    Clipboard.copy(walletAddress)
                    didCopy = true
                    Task {
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        didCopy = false
                    }
                } label: {
                    Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 18))
                        .foregroundStyle(didCopy ? DesignTokens.Color.success : DesignTokens.Color.info)
                }
                .buttonStyle(.plain)
                .disabled(vm.activeWallet == nil)
                .help(didCopy ? "Copied" : "Copy address")
            }

            DesignText(sessionSubtitle, variant: .caption)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity)
        .multilineTextAlignment(.center)
        .padding(.top, 32)
        .padding(.bottom, 8)
    }

    private var assetSection: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Text("Assets")
                    .font(.headline)
                    .foregroundStyle(DesignTokens.Color.primaryText)

                Spacer()

            Picker("", selection: $selectedNetwork) {
                ForEach(supportedNetworks, id: \.self) { network in
                    Text(network.displayName).tag(network)
                }
            }
            .pickerStyle(.menu)
            .tint(DesignTokens.Color.primaryText)
            .foregroundStyle(DesignTokens.Color.primaryText)
            .labelsHidden()
            .fixedSize(horizontal: true, vertical: false)

            Button {
                Task { await refreshBalance() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .foregroundStyle(DesignTokens.Color.info)
            }
            .buttonStyle(.plain)
            .disabled(isFetchingBalance)
                .help("Refresh balance")
            }

            nativeTokenCard
            usdcCard
        }
    }

    private var nativeTokenCard: some View {
        DesignCard {
            HStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(DesignTokens.Color.success)
                    .frame(width: 44, height: 44)

                Image(systemName: "hexagon.fill")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(DesignTokens.Color.primaryButtonText)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("\(selectedNetwork.displayName) Native")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DesignTokens.Color.primaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text(selectedNetwork.nativeTokenSymbol)
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Color.secondaryText)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                if isFetchingBalance {
                    ProgressView()
                        .controlSize(.small)
                        .tint(DesignTokens.Color.info)
                } else {
                    Text(nativeBalance)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DesignTokens.Color.primaryText)
                        .monospacedDigit()
                    Text(selectedNetwork.nativeTokenSymbol)
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Color.secondaryText)
                        .monospacedDigit()
                }
            }
        }
        }
    }

    private var usdcCard: some View {
        DesignCard {
            HStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(DesignTokens.Color.info)
                    .frame(width: 44, height: 44)

                Text("$")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(DesignTokens.Color.primaryButtonText)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("USD Coin")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DesignTokens.Color.primaryText)
                Text("USDC")
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Color.secondaryText)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                if isFetchingBalance {
                    ProgressView()
                        .controlSize(.small)
                        .tint(DesignTokens.Color.info)
                } else {
                    Text(usdcBalance)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(DesignTokens.Color.primaryText)
                        .monospacedDigit()
                    Text("$\(usdcBalance)")
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Color.secondaryText)
                        .monospacedDigit()
                }
            }
        }
        }
    }

    private func collapsedAddress(_ address: String) -> String {
        guard !address.isEmpty else { return "Loading..." }
        guard address.count > 10 else { return address }
        return "\(address.prefix(6))...\(address.suffix(4))"
    }

    private var sessionSubtitle: String {
        sessionAuthLabel(vm.omsWallet.wallet.session?.auth)
    }

}

private func sessionAuthLabel(_ auth: OMSWalletSessionAuth?) -> String {
    switch auth {
    case .email(let auth):
        return auth.email
    case .oidc(let auth):
        let provider = auth.providerLabel ?? auth.provider ?? "OIDC"
        let flow = auth.flow == .idToken ? "ID token" : "Redirect"
        let providerAndFlow = "\(provider) (\(flow))"
        guard let email = auth.email, !email.isEmpty else {
            return providerAndFlow
        }
        return "\(providerAndFlow) - \(email)"
    case .oauth2(let auth):
        let provider = auth.providerLabel ?? auth.provider ?? "OAuth 2.0"
        guard let email = auth.email, !email.isEmpty else {
            return provider
        }
        return "\(provider) - \(email)"
    case .guest:
        return "Guest"
    case .none:
        return "Auth unavailable"
    }
}

// MARK: - Tron Wallet Window

private let usdtDecimals = 6
private let trxDecimals = 6

private struct TronNetworkConfig {
    let network: TronNetwork
    let label: String
    let explorerURL: String
    let usdtContract: String
    let faucetURL: URL?
}

/// Networks the Tron panel can switch between. Nile is the default.
private enum TronDemoNetwork: String, CaseIterable, Identifiable {
    case nile = "Nile testnet"
    case mainnet = "Mainnet"

    var id: Self { self }

    var config: TronNetworkConfig {
        switch self {
        case .nile:
            TronNetworkConfig(
                network: .nile,
                label: "Nile",
                explorerURL: "https://nile.tronscan.org/#",
                usdtContract: "TXYZopYRdj2D9XRtbG411XZZ3kM5VkAeBf",
                faucetURL: URL(string: "https://nileex.io/join/getJoinPage")
            )
        case .mainnet:
            TronNetworkConfig(
                network: .mainnet,
                label: "Mainnet",
                explorerURL: "https://tronscan.org/#",
                usdtContract: "TR7NHqjeKQxGTCi8q8ZY4pL8otSzgjLj6t",
                faucetURL: nil
            )
        }
    }

    var sendTitle: String {
        self == .mainnet ? "Send on Tron mainnet" : "Send on Tron Nile"
    }
}

private func tronTransactionExplorerURL(_ txnHash: String, config: TronNetworkConfig) -> URL? {
    URL(string: "\(config.explorerURL)/transaction/\(txnHash)")
}

private func tronAddressExplorerURL(_ address: String, config: TronNetworkConfig) -> URL? {
    URL(string: "\(config.explorerURL)/address/\(address)")
}

/// Network selector shared by the Solana and Tron wallet screens.
private struct DemoNetworkPicker<Option: Hashable & Identifiable & RawRepresentable & CaseIterable>: View
where Option.RawValue == String, Option.AllCases: RandomAccessCollection {
    @Binding var selection: Option
    let isMainnet: Bool
    let isDisabled: Bool

    var body: some View {
        FieldGroup(title: "Network") {
            Picker("Network", selection: $selection) {
                ForEach(Option.allCases) { option in
                    Text(option.rawValue).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(isDisabled)

            if isMainnet {
                DesignText("Mainnet transfers move real funds.", variant: .caption)
            }
        }
    }
}

private func formatTokenAmount(_ raw: String, decimals: Int) -> String {
    trimBalanceDisplay((try? formatUnits(value: raw, decimals: decimals)) ?? raw, maxFractionDigits: decimals)
}

struct TronWalletWindow: View {
    @EnvironmentObject private var vm: AppViewModel

    @State private var network: TronDemoNetwork = .nile
    @State private var isSendBusy: Bool = false
    @State private var isSignBusy: Bool = false

    var body: some View {
        TabView {
            TronBalancesWindow(network: $network, isBusy: isSendBusy || isSignBusy)
                .tabItem {
                    Label("Wallet", systemImage: "wallet.pass")
                }

            TronSendWindow(network: $network, isSendBusy: $isSendBusy, isSignBusy: isSignBusy)
                .tabItem {
                    Label("Send", systemImage: "arrow.up.circle")
                }

            TronSignMessageWindow(isBusy: $isSignBusy)
                .tabItem {
                    Label("Sign", systemImage: "signature")
                }

            AccountsWindow()
                .tabItem {
                    Label("Accounts", systemImage: "person.2")
                }
        }
        .tint(DesignTokens.Color.info)
        #if os(macOS)
        .frame(minWidth: 640, minHeight: 560)
        #endif
    }
}

private struct TronBalancesWindow: View {
    @EnvironmentObject private var vm: AppViewModel
    @Binding var network: TronDemoNetwork
    let isBusy: Bool

    @State private var trxBalance: String = "—"
    @State private var usdtBalance: String = "—"
    @State private var balanceStatus: String?
    @State private var isFetchingBalance: Bool = false
    @State private var balanceRequest: Int = 0
    @State private var error: GenericAppError?

    private var config: TronNetworkConfig { network.config }

    var body: some View {
        ModalContainer(
            title: "Tron wallet",
            subtitle: "Tron wallets use native mode only. Transactions are often sponsored by each account's daily free bandwidth; once it is spent, the network fee is paid in TRX.",
            showsCloseButton: false
        ) {
            WalletTypeSwitcher(isDisabled: isBusy || isFetchingBalance)

            DemoNetworkPicker(
                selection: $network,
                isMainnet: network == .mainnet,
                isDisabled: isBusy || vm.feeOptionSelectionRequest != nil || vm.switchingWalletType != nil
            )

            if let address = vm.activeWallet?.address {
                FieldGroup(title: "Address") {
                    CopyableResult(text: address)
                    if let url = tronAddressExplorerURL(address, config: config) {
                        Link("View wallet on Tronscan", destination: url)
                            .font(.caption.weight(.semibold))
                    }
                }
            }

            DesignText(sessionAuthLabel(vm.omsWallet.wallet.session?.auth), variant: .caption)

            Panel {
                tronBalanceRow(title: "\(config.label) TRX balance", value: "\(trxBalance) TRX", faucetTitle: "Open TRX faucet")
                tronBalanceRow(title: "\(config.label) USDT balance", value: "\(usdtBalance) USDT", faucetTitle: "Open USDT faucet")

                if let balanceStatus {
                    DesignText(balanceStatus, variant: .error)
                }
            }

            Button {
                Task { await refreshBalances() }
            } label: {
                label(for: "Refresh balances", systemImage: "arrow.clockwise", loading: isFetchingBalance)
            }
            .buttonStyle(DesignButtonStyle(variant: .secondary))
            .disabled(isFetchingBalance)

            Button {
                vm.signOut()
            } label: {
                label(for: "Sign out", systemImage: "rectangle.portrait.and.arrow.right", loading: false)
            }
            .buttonStyle(DesignButtonStyle(variant: .secondary))
        }
        .genericErrorWindow(error: $error)
        .onChange(of: network) { _ in
            trxBalance = "—"
            usdtBalance = "—"
            balanceStatus = nil
        }
        .task(id: network) {
            await refreshBalances()
        }
    }

    private func tronBalanceRow(title: String, value: String, faucetTitle: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                DesignText(title, variant: .caption)
                if let faucetURL = config.faucetURL {
                    Link(faucetTitle, destination: faucetURL)
                        .font(.caption.weight(.semibold))
                }
            }

            Spacer()

            if isFetchingBalance {
                ProgressView()
                    .controlSize(.small)
                    .tint(DesignTokens.Color.info)
            } else {
                Text(value)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DesignTokens.Color.primaryText)
                    .monospacedDigit()
            }
        }
    }

    private func refreshBalances() async {
        guard let address = vm.activeWallet?.address else { return }
        let config = config
        balanceRequest += 1
        let request = balanceRequest
        isFetchingBalance = true
        balanceStatus = nil
        defer {
            if request == balanceRequest { isFetchingBalance = false }
        }

        do {
            let result = try await vm.omsWallet.indexer.getTronBalances(
                GetTronBalancesParams(
                    walletAddress: address,
                    networks: [config.network],
                    contractAddresses: [config.usdtContract]
                )
            )
            // Ignore a response for a network the screen has already moved away from.
            guard request == balanceRequest else { return }
            if let networkError = result.errors.first(where: { $0.network == config.network }) {
                trxBalance = "—"
                usdtBalance = "—"
                balanceStatus = networkError.reason
                return
            }

            var trxRaw = "0"
            var usdtRaw = "0"
            for balance in result.balances {
                switch balance {
                case .native(let native):
                    trxRaw = native.balance
                case .fungibleToken(let token) where token.contractAddress == config.usdtContract:
                    usdtRaw = token.balance
                case .fungibleToken:
                    break
                }
            }
            trxBalance = formatTokenAmount(trxRaw, decimals: trxDecimals)
            usdtBalance = formatTokenAmount(usdtRaw, decimals: usdtDecimals)
        } catch {
            guard request == balanceRequest else { return }
            trxBalance = "—"
            usdtBalance = "—"
            self.error = GenericAppError(error)
        }
    }
}

private enum TronTransferAsset: String, CaseIterable, Identifiable {
    case trx = "TRX"
    case usdt = "USDT"
    case custom = "Custom TRC-20"

    var id: String { rawValue }
}

private struct TronSendWindow: View {
    @EnvironmentObject private var vm: AppViewModel
    @Binding var network: TronDemoNetwork
    @Binding var isSendBusy: Bool
    let isSignBusy: Bool

    @State private var asset: TronTransferAsset = .trx
    @State private var recipientText: String = ""
    @State private var amountText: String = "1"
    @State private var tokenContractText: String = ""
    @State private var tokenDecimalsText: String = "6"
    @State private var result: SendTransactionResponse?
    @State private var transferStatus: String?
    @State private var isSending: Bool = false
    @State private var error: GenericAppError?

    var body: some View {
        ModalContainer(
            title: network.sendTitle,
            subtitle: "Send TRX or TRC-20 tokens. TRX transfers use sendTronTransaction; token transfers call the contract's transfer method.",
            showsCloseButton: false
        ) {
            DemoNetworkPicker(
                selection: $network,
                isMainnet: network == .mainnet,
                isDisabled: isSending || isSignBusy || vm.feeOptionSelectionRequest != nil
            )

            FieldGroup(title: "Asset") {
                Picker("Asset", selection: $asset) {
                    ForEach(TronTransferAsset.allCases) { asset in
                        Text(asset.rawValue).tag(asset)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                if asset == .usdt {
                    DesignText("USDT contract address: \(network.config.usdtContract)", variant: .caption)
                        .textSelection(.enabled)
                }
            }

            if asset == .custom {
                FieldGroup(title: "Token contract") {
                    TextField("TRC-20 contract address (T...)", text: $tokenContractText)
                        .tokenTextInput()
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                }

                FieldGroup(title: "Token decimals") {
                    TextField("6", text: $tokenDecimalsText)
                        .tokenTextInput()
                        #if os(iOS)
                        .keyboardType(.numberPad)
                        #endif
                }
            }

            FieldGroup(title: "Recipient wallet") {
                TextField("Tron wallet address (T...)", text: $recipientText)
                    .tokenTextInput()
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
            }

            FieldGroup(title: amountTitle) {
                TextField("Enter amount", text: $amountText)
                    .tokenTextInput()
                    #if os(iOS)
                    .keyboardType(.decimalPad)
                    #endif
            }

            Button {
                Task { await sendTransfer() }
            } label: {
                label(for: network.sendTitle, systemImage: "paperplane", loading: isSending)
            }
            .buttonStyle(DesignButtonStyle(variant: .primary))
            .disabled(!canSend || isSending)

            if let transferStatus {
                DesignText(transferStatus, variant: .body)
            }

            if let result {
                TransactionResultPanel(result: result)

                if let txnHash = result.txnHash, !txnHash.isEmpty,
                   let url = tronTransactionExplorerURL(txnHash, config: network.config) {
                    Link("View on Tronscan", destination: url)
                        .font(.caption.weight(.semibold))
                }
            }
        }
        .genericErrorWindow(error: $error)
        .sheet(item: $vm.feeOptionSelectionRequest) { request in
            FeeOptionSelectionWindow(request: request)
                .environmentObject(vm)
        }
        .onChange(of: network) { _ in
            result = nil
            transferStatus = nil
        }
        .onChange(of: isSending) { isSendBusy = $0 }
    }

    private var amountTitle: String {
        switch asset {
        case .trx: "Amount (TRX)"
        case .usdt: "Amount (USDT)"
        case .custom: "Amount (token units)"
        }
    }

    private var canSend: Bool {
        let hasRequiredFields = !recipientText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !amountText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard asset == .custom else { return hasRequiredFields }
        return hasRequiredFields
            && !tokenContractText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && tokenDecimals != nil
    }

    private var tokenDecimals: Int? {
        guard let decimals = Int(tokenDecimalsText.trimmingCharacters(in: .whitespacesAndNewlines)),
              (0...255).contains(decimals) else {
            return nil
        }
        return decimals
    }

    private func sendTransfer() async {
        let recipient = recipientText.trimmingCharacters(in: .whitespacesAndNewlines)
        let amount = amountText.trimmingCharacters(in: .whitespacesAndNewlines)
        isSending = true
        result = nil
        transferStatus = "Preparing transfer..."
        defer { isSending = false }

        let selectFeeOption = FeeOptionSelector.custom { options in
            try await vm.selectFeeOption(options)
        }
        let statusPolling = TransactionStatusPollingOptions(timeoutMs: 120_000)
        let config = network.config

        do {
            let transaction: SendTransactionResponse
            switch asset {
            case .trx:
                transaction = try await vm.omsWallet.wallet.sendTronTransaction(
                    network: config.network,
                    to: recipient,
                    value: try parseUnits(value: amount, decimals: trxDecimals),
                    selectFeeOption: selectFeeOption,
                    statusPolling: statusPolling
                )
            case .usdt, .custom:
                let contract = asset == .usdt
                    ? config.usdtContract
                    : tokenContractText.trimmingCharacters(in: .whitespacesAndNewlines)
                let decimals = asset == .usdt ? usdtDecimals : (tokenDecimals ?? 0)
                // TRC-20 transfers are contract calls; the wallet service ABI-encodes the arguments.
                transaction = try await vm.omsWallet.wallet.callTronContract(
                    network: config.network,
                    contractAddress: contract,
                    method: "transfer",
                    args: [
                        AbiArg(type: "address", value: .string(recipient)),
                        AbiArg(type: "uint256", value: .string(try parseUnits(value: amount, decimals: decimals)))
                    ],
                    selectFeeOption: selectFeeOption,
                    statusPolling: statusPolling
                )
            }

            result = transaction
            // Tron reports `pending` with a hash until the block is solidified (about a minute).
            transferStatus = transaction.status == .executed || transaction.status == .failed
                ? "Transfer \(transaction.status.wireValue)."
                : "Transaction submitted."
        } catch {
            transferStatus = nil
            self.error = GenericAppError(error)
        }
    }
}

private struct TronSignMessageWindow: View {
    @EnvironmentObject private var vm: AppViewModel
    @Binding var isBusy: Bool

    @State private var messageText: String = "Sign in to OMS Wallet"
    @State private var signature: String = ""
    @State private var signStatus: String?
    @State private var isSigning: Bool = false
    @State private var error: GenericAppError?

    var body: some View {
        ModalContainer(
            title: "Sign Tron message",
            subtitle: "Sign a message with the Tron wallet and verify the signature.",
            showsCloseButton: false
        ) {
            FieldGroup(title: "Message") {
                TextField("Enter message", text: $messageText)
                    .tokenTextInput()
            }

            Button {
                Task { await signAndVerify() }
            } label: {
                label(for: "Sign Tron message", systemImage: "signature", loading: isSigning)
            }
            .buttonStyle(DesignButtonStyle(variant: .primary))
            .disabled(messageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSigning)

            if !signature.isEmpty {
                ResultPanel(title: "Signature", text: signature)
            }

            if let signStatus {
                DesignText(signStatus, variant: .body)
            }
        }
        .genericErrorWindow(error: $error)
        .onChange(of: isSigning) { isBusy = $0 }
    }

    private func signAndVerify() async {
        guard let walletAddress = vm.activeWallet?.address else { return }
        let message = messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        isSigning = true
        signature = ""
        signStatus = "Signing message..."
        defer { isSigning = false }

        do {
            let signed = try await vm.omsWallet.wallet.signTronMessage(message: message)
            signature = signed
            signStatus = "Verifying signature..."
            let isValid = try await vm.omsWallet.wallet.isValidTronMessageSignature(
                walletAddress: walletAddress,
                message: message,
                signature: signed
            )
            signStatus = isValid ? "Message signed and verified." : "Signature verification failed."
        } catch {
            signStatus = nil
            self.error = GenericAppError(error)
        }
    }
}

// MARK: - Solana Wallet Window

private let solanaExplorerURL = "https://explorer.solana.com"
private let usdcDecimals = 6
private let solDecimals = 9

private struct SolanaNetworkConfig {
    let network: SolanaNetwork
    let label: String
    let usdcMint: String
    /// Solana Explorer `cluster` query parameter; mainnet is the explorer default.
    let explorerCluster: String?
    let solFaucetURL: URL?
    let usdcFaucetURL: URL?
}

/// Networks the Solana panel can switch between. Devnet is the default.
private enum SolanaDemoNetwork: String, CaseIterable, Identifiable {
    case devnet = "Devnet"
    case mainnet = "Mainnet"

    var id: Self { self }

    var config: SolanaNetworkConfig {
        switch self {
        case .devnet:
            SolanaNetworkConfig(
                network: .devnet,
                label: "Devnet",
                usdcMint: "4zMMC9srt5Ri5X14GAgXhaHii3GnPAEERYPJgZJDncDU",
                explorerCluster: "devnet",
                solFaucetURL: URL(string: "https://faucet.solana.com/"),
                usdcFaucetURL: URL(string: "https://faucet.circle.com/")
            )
        case .mainnet:
            SolanaNetworkConfig(
                network: .mainnet,
                label: "Mainnet",
                usdcMint: "EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v",
                explorerCluster: nil,
                solFaucetURL: nil,
                usdcFaucetURL: nil
            )
        }
    }

    var sendTitle: String {
        self == .mainnet ? "Send on Solana mainnet" : "Send on Solana Devnet"
    }
}

private func solanaExplorerURL(_ path: String, config: SolanaNetworkConfig) -> URL? {
    let cluster = config.explorerCluster.map { "?cluster=\($0)" } ?? ""
    return URL(string: "\(solanaExplorerURL)/\(path)\(cluster)")
}

private struct SolanaDemoError: LocalizedError {
    let message: String

    var errorDescription: String? { message }
}

/// Converts a decimal amount to base units, rejecting malformed and zero amounts.
private func solanaBaseUnits(_ amount: String, decimals: Int, label: String) throws -> String {
    let raw: String
    do {
        raw = try parseUnits(value: amount, decimals: decimals)
    } catch {
        throw SolanaDemoError(message: "Enter a valid \(label) amount.")
    }
    guard !raw.hasPrefix("-"), raw != "0" else {
        throw SolanaDemoError(message: "Enter a \(label) amount greater than zero.")
    }
    return raw
}

struct SolanaWalletWindow: View {
    @EnvironmentObject private var vm: AppViewModel

    @State private var network: SolanaDemoNetwork = .devnet
    @State private var isSendBusy: Bool = false
    @State private var isSignBusy: Bool = false

    var body: some View {
        TabView {
            SolanaBalancesWindow(network: $network, isBusy: isSendBusy || isSignBusy)
                .tabItem {
                    Label("Wallet", systemImage: "wallet.pass")
                }

            SolanaSendWindow(network: $network, isSendBusy: $isSendBusy, isSignBusy: isSignBusy)
                .tabItem {
                    Label("Send", systemImage: "arrow.up.circle")
                }

            SolanaSignMessageWindow(isBusy: $isSignBusy)
                .tabItem {
                    Label("Sign", systemImage: "signature")
                }

            AccountsWindow()
                .tabItem {
                    Label("Accounts", systemImage: "person.2")
                }
        }
        .tint(DesignTokens.Color.info)
        #if os(macOS)
        .frame(minWidth: 640, minHeight: 560)
        #endif
    }
}

private struct SolanaBalancesWindow: View {
    @EnvironmentObject private var vm: AppViewModel
    @Binding var network: SolanaDemoNetwork
    let isBusy: Bool

    @State private var solBalance: String = "—"
    @State private var usdcBalance: String = "—"
    @State private var balanceStatus: String?
    @State private var isFetchingBalance: Bool = false
    @State private var balanceRequest: Int = 0
    @State private var error: GenericAppError?

    private var config: SolanaNetworkConfig { network.config }

    var body: some View {
        ModalContainer(
            title: "Solana wallet",
            subtitle: "Transfers are relayed, so the network fee is sponsored. Sending an SPL token to a wallet without a token account asks you to choose how to pay its rent.",
            showsCloseButton: false
        ) {
            WalletTypeSwitcher(isDisabled: isBusy || isFetchingBalance)

            DemoNetworkPicker(
                selection: $network,
                isMainnet: network == .mainnet,
                isDisabled: isBusy || vm.feeOptionSelectionRequest != nil || vm.switchingWalletType != nil
            )

            if let address = vm.activeWallet?.address {
                FieldGroup(title: "Address") {
                    CopyableResult(text: address)
                    if let url = solanaExplorerURL("address/\(address)", config: config) {
                        Link("View wallet on Solana Explorer", destination: url)
                            .font(.caption.weight(.semibold))
                    }
                }
            }

            DesignText(sessionAuthLabel(vm.omsWallet.wallet.session?.auth), variant: .caption)

            Panel {
                solanaBalanceRow(
                    title: "\(config.label) SOL balance",
                    value: "\(solBalance) SOL",
                    faucetTitle: "Open SOL faucet",
                    faucetURL: config.solFaucetURL
                )
                solanaBalanceRow(
                    title: "\(config.label) USDC balance",
                    value: "\(usdcBalance) USDC",
                    faucetTitle: "Open USDC faucet",
                    faucetURL: config.usdcFaucetURL
                )

                if let balanceStatus {
                    DesignText(balanceStatus, variant: .error)
                }
            }

            Button {
                Task { await refreshBalances() }
            } label: {
                label(for: "Refresh balances", systemImage: "arrow.clockwise", loading: isFetchingBalance)
            }
            .buttonStyle(DesignButtonStyle(variant: .secondary))
            .disabled(isFetchingBalance)

            Button {
                vm.signOut()
            } label: {
                label(for: "Sign out", systemImage: "rectangle.portrait.and.arrow.right", loading: false)
            }
            .buttonStyle(DesignButtonStyle(variant: .secondary))
        }
        .genericErrorWindow(error: $error)
        .onChange(of: network) { _ in
            solBalance = "—"
            usdcBalance = "—"
            balanceStatus = nil
        }
        .task(id: network) {
            await refreshBalances()
        }
    }

    private func solanaBalanceRow(title: String, value: String, faucetTitle: String, faucetURL: URL?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                DesignText(title, variant: .caption)
                if let faucetURL {
                    Link(faucetTitle, destination: faucetURL)
                        .font(.caption.weight(.semibold))
                }
            }

            Spacer()

            if isFetchingBalance {
                ProgressView()
                    .controlSize(.small)
                    .tint(DesignTokens.Color.info)
            } else {
                Text(value)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(DesignTokens.Color.primaryText)
                    .monospacedDigit()
            }
        }
    }

    private func refreshBalances() async {
        guard let address = vm.activeWallet?.address else { return }
        let config = config
        balanceRequest += 1
        let request = balanceRequest
        isFetchingBalance = true
        balanceStatus = nil
        defer {
            if request == balanceRequest { isFetchingBalance = false }
        }

        do {
            let result = try await vm.omsWallet.indexer.getSolanaBalances(
                GetSolanaBalancesParams(
                    walletAddress: address,
                    networks: [config.network],
                    mintAddresses: [config.usdcMint]
                )
            )
            // Ignore a response for a network the screen has already moved away from.
            guard request == balanceRequest else { return }
            if let networkError = result.errors.first(where: { $0.network == config.network }) {
                solBalance = "—"
                usdcBalance = "—"
                balanceStatus = networkError.reason
                return
            }

            var solRaw = "0"
            var usdcRaw = "0"
            for balance in result.balances where balance.network == config.network {
                switch balance {
                case .native:
                    solRaw = balance.balance
                case .fungibleToken(let token) where token.mintAddress == config.usdcMint:
                    usdcRaw = balance.balance
                case .fungibleToken:
                    break
                }
            }
            solBalance = formatTokenAmount(solRaw, decimals: solDecimals)
            usdcBalance = formatTokenAmount(usdcRaw, decimals: usdcDecimals)
        } catch {
            guard request == balanceRequest else { return }
            solBalance = "—"
            usdcBalance = "—"
            self.error = GenericAppError(error)
        }
    }
}

private enum SolanaTransferAsset: String, CaseIterable, Identifiable {
    case sol = "SOL"
    case usdc = "USDC"
    case custom = "Custom SPL"

    var id: String { rawValue }
}

private struct SolanaSendWindow: View {
    @EnvironmentObject private var vm: AppViewModel
    @Binding var network: SolanaDemoNetwork
    @Binding var isSendBusy: Bool
    let isSignBusy: Bool

    @State private var asset: SolanaTransferAsset = .sol
    @State private var recipientText: String = ""
    @State private var amountText: String = "0.001"
    @State private var mintText: String = ""
    @State private var tokenDecimalsText: String = "6"
    @State private var result: SendTransactionResponse?
    @State private var transferStatus: String?
    @State private var isSending: Bool = false
    @State private var error: GenericAppError?

    var body: some View {
        ModalContainer(
            title: network.sendTitle,
            subtitle: "Send SOL or an SPL token with sendSolanaTransfer. Transfers are relayed; the wallet service creates the recipient's token account when needed.",
            showsCloseButton: false
        ) {
            DemoNetworkPicker(
                selection: $network,
                isMainnet: network == .mainnet,
                isDisabled: isSending || isSignBusy || vm.feeOptionSelectionRequest != nil
            )

            FieldGroup(title: "Asset") {
                Picker("Asset", selection: $asset) {
                    ForEach(SolanaTransferAsset.allCases) { asset in
                        Text(asset.rawValue).tag(asset)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(isSending)

                if asset == .usdc {
                    DesignText("USDC mint address: \(network.config.usdcMint)", variant: .caption)
                        .textSelection(.enabled)
                }
            }

            if asset == .custom {
                FieldGroup(title: "Token mint") {
                    TextField("SPL or Token-2022 mint address", text: $mintText)
                        .tokenTextInput()
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                }

                FieldGroup(title: "Token decimals") {
                    TextField("6", text: $tokenDecimalsText)
                        .tokenTextInput()
                        #if os(iOS)
                        .keyboardType(.numberPad)
                        #endif
                }
            }

            FieldGroup(title: "Recipient wallet") {
                TextField("Solana wallet address", text: $recipientText)
                    .tokenTextInput()
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
            }

            FieldGroup(title: amountTitle) {
                TextField("Enter amount", text: $amountText)
                    .tokenTextInput()
                    #if os(iOS)
                    .keyboardType(.decimalPad)
                    #endif
            }

            if asset != .sol {
                DesignText("Enter the recipient's wallet address, not a token account. If the recipient has no token account yet, you choose how to pay its rent before the transfer is sent.", variant: .caption)
            }

            Button {
                Task { await sendTransfer() }
            } label: {
                label(for: network.sendTitle, systemImage: "paperplane", loading: isSending)
            }
            .buttonStyle(DesignButtonStyle(variant: .primary))
            .disabled(!canSend || isSending)

            if let transferStatus {
                DesignText(transferStatus, variant: .body)
            }

            if let result {
                TransactionResultPanel(result: result)

                if let signature = result.txnHash, !signature.isEmpty,
                   let url = solanaExplorerURL("tx/\(signature)", config: network.config) {
                    Link("View on Solana Explorer", destination: url)
                        .font(.caption.weight(.semibold))
                }
            }
        }
        .genericErrorWindow(error: $error)
        .sheet(item: $vm.feeOptionSelectionRequest) { request in
            FeeOptionSelectionWindow(request: request)
                .environmentObject(vm)
        }
        .onChange(of: asset) { asset in
            amountText = asset == .sol ? "0.001" : "1"
        }
        .onChange(of: network) { _ in
            result = nil
            transferStatus = nil
        }
        .onChange(of: isSending) { isSendBusy = $0 }
    }

    private var amountTitle: String {
        switch asset {
        case .sol: "Amount (SOL)"
        case .usdc: "Amount (USDC)"
        case .custom: "Amount (token units)"
        }
    }

    private var canSend: Bool {
        let hasRequiredFields = !recipientText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !amountText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard asset == .custom else { return hasRequiredFields }
        return hasRequiredFields
            && !mintText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && tokenDecimals != nil
    }

    private var tokenDecimals: Int? {
        guard let decimals = Int(tokenDecimalsText.trimmingCharacters(in: .whitespacesAndNewlines)),
              (0...255).contains(decimals) else {
            return nil
        }
        return decimals
    }

    private func sendTransfer() async {
        let recipient = recipientText.trimmingCharacters(in: .whitespacesAndNewlines)
        let amount = amountText.trimmingCharacters(in: .whitespacesAndNewlines)
        isSending = true
        result = nil
        transferStatus = "Preparing relayed transfer..."
        defer { isSending = false }

        let selectFeeOption = FeeOptionSelector.custom { options in
            try await vm.selectFeeOption(options)
        }
        let config = network.config

        do {
            let transferAsset: String
            let baseUnits: String
            switch asset {
            case .sol:
                transferAsset = "SOL"
                baseUnits = try solanaBaseUnits(amount, decimals: solDecimals, label: "SOL")
            case .usdc:
                transferAsset = config.usdcMint
                baseUnits = try solanaBaseUnits(amount, decimals: usdcDecimals, label: "USDC")
            case .custom:
                transferAsset = mintText.trimmingCharacters(in: .whitespacesAndNewlines)
                baseUnits = try solanaBaseUnits(amount, decimals: tokenDecimals ?? 0, label: "token")
            }

            let transaction = try await vm.omsWallet.wallet.sendSolanaTransfer(
                network: config.network,
                asset: transferAsset,
                to: recipient,
                amount: baseUnits,
                selectFeeOption: selectFeeOption,
                statusPolling: TransactionStatusPollingOptions(timeoutMs: 120_000)
            )

            result = transaction
            transferStatus = transaction.status == .executed || transaction.status == .failed
                ? "Transfer \(transaction.status.wireValue)."
                : "Transaction submitted."
        } catch {
            transferStatus = nil
            self.error = GenericAppError(error)
        }
    }
}

private struct SolanaSignMessageWindow: View {
    @EnvironmentObject private var vm: AppViewModel
    @Binding var isBusy: Bool

    @State private var messageText: String = "Sign in to OMS Wallet"
    @State private var signature: String = ""
    @State private var signStatus: String?
    @State private var isSigning: Bool = false
    @State private var error: GenericAppError?

    var body: some View {
        ModalContainer(
            title: "Sign Solana message",
            subtitle: "Sign an off-chain message with the Solana wallet and verify the signature against the active wallet.",
            showsCloseButton: false
        ) {
            FieldGroup(title: "Message") {
                TextField("Enter message", text: $messageText)
                    .tokenTextInput()
            }

            Button {
                Task { await signAndVerify() }
            } label: {
                label(for: "Sign Solana message", systemImage: "signature", loading: isSigning)
            }
            .buttonStyle(DesignButtonStyle(variant: .primary))
            .disabled(messageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSigning)

            if !signature.isEmpty {
                ResultPanel(title: "Signature", text: signature)
            }

            if let signStatus {
                DesignText(signStatus, variant: .body)
            }
        }
        .genericErrorWindow(error: $error)
        .onChange(of: isSigning) { isBusy = $0 }
    }

    private func signAndVerify() async {
        let message = messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        isSigning = true
        signature = ""
        signStatus = "Signing message..."
        defer { isSigning = false }

        do {
            let signed = try await vm.omsWallet.wallet.signSolanaMessage(message: message)
            signature = signed
            signStatus = "Verifying signature..."
            // Without `walletAddress`, the SDK verifies against the active Solana wallet.
            let isValid = try await vm.omsWallet.wallet.isValidSolanaMessageSignature(
                message: message,
                signature: signed
            )
            signStatus = isValid ? "Message signed and verified." : "Signature verification failed."
        } catch {
            signStatus = nil
            self.error = GenericAppError(error)
        }
    }
}

// MARK: - Sign Message Window

struct SignMessageWindow: View {
    @EnvironmentObject private var vm: AppViewModel
    var showsCloseButton: Bool = true

    @State private var messageText: String = ""
    @State private var network: Network = Network.amoy
    @State private var signature: String = ""
    @State private var isSigning: Bool = false
    @State private var error: GenericAppError?

    var body: some View {
        ModalContainer(
            title: "Sign message",
            subtitle: "Create a wallet signature for the selected network.",
            showsCloseButton: showsCloseButton
        ) {
            FieldGroup(title: "Network") {
                Picker("Network", selection: $network) {
                    ForEach(supportedNetworks, id: \.self) { network in
                        Text(network.displayName).tag(network)
                    }
                }
                .pickerStyle(.menu)
                .tint(DesignTokens.Color.primaryText)
                .foregroundStyle(DesignTokens.Color.primaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            FieldGroup(title: "Message") {
                TextField("Enter message", text: $messageText)
                    .tokenTextInput()
            }

            Button {
                Task {
                    isSigning = true
                    defer { isSigning = false }

                    do {
                        let result = try await vm.omsWallet.wallet.signMessage(
                            network: network,
                            message: messageText
                        )
                        signature = result
                    } catch {
                        self.error = GenericAppError(error)
                    }
                }
            } label: {
                label(for: "Sign message", systemImage: "signature", loading: isSigning)
            }
            .buttonStyle(DesignButtonStyle(variant: .primary))
            .disabled(messageText.isEmpty || isSigning)

            if !signature.isEmpty {
                ResultPanel(title: "Signature", text: signature)
            }
        }
        .genericErrorWindow(error: $error)
    }
}

// MARK: - Accounts Window

struct AccountsWindow: View {
    @EnvironmentObject private var vm: AppViewModel
    @State private var linkEmail: String = ""
    @State private var linkCode: String = ""
    @State private var showDeleteGuestConfirmation: Bool = false

    private var isGuest: Bool {
        vm.omsWallet.wallet.session?.auth.isGuest == true
    }

    var body: some View {
        ModalContainer(
            title: "Accounts",
            subtitle: isGuest
                ? "Signed in as a guest. Link an email or Google account to upgrade the guest; the wallet stays the same."
                : "Signed in as \(sessionAuthLabel(vm.omsWallet.wallet.session?.auth)). Link another email or Google account to this wallet.",
            showsCloseButton: false
        ) {
            if let notice = vm.accountNotice {
                Panel {
                    DesignText(notice, variant: .body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            linkedAccountsPanel
            linkEmailPanel

            Button {
                Task { await vm.startGoogleRedirectLink() }
            } label: {
                label(for: isGuest ? "Upgrade with Google" : "Link Google account", systemImage: "globe", loading: false)
            }
            .buttonStyle(DesignButtonStyle(variant: .secondary))
            .disabled(vm.isAccountBusy)

            if isGuest {
                Button {
                    showDeleteGuestConfirmation = true
                } label: {
                    label(for: "Delete guest account", systemImage: "trash", loading: false)
                }
                .buttonStyle(DesignButtonStyle(variant: .dangerPrimary))
                .disabled(vm.isAccountBusy)
            }
        }
        .task {
            await vm.refreshLinkedAccounts()
        }
        .confirmationDialog(
            "Delete the guest account on this device? The guest wallet cannot be reached again unless an account was linked to it.",
            isPresented: $showDeleteGuestConfirmation,
            titleVisibility: .visible
        ) {
            Button("Delete guest account", role: .destructive) {
                vm.deleteGuestAccount()
            }
        }
    }

    private var linkedAccountsPanel: some View {
        Panel {
            HStack {
                DesignText("Linked accounts", variant: .body)
                    .font(.custom(DesignTokens.Typography.family, size: 16).weight(.semibold))
                Spacer()
                if vm.isAccountBusy {
                    ProgressView()
                        .controlSize(.small)
                        .tint(DesignTokens.Color.info)
                }
                Button {
                    Task { await vm.refreshLinkedAccounts() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .foregroundStyle(DesignTokens.Color.info)
                }
                .buttonStyle(.plain)
                .disabled(vm.isAccountBusy)
                .help("Refresh accounts")
            }

            if vm.linkedAccounts.isEmpty {
                DesignText("No accounts loaded.", variant: .caption)
            }

            ForEach(vm.linkedAccounts, id: \.identity) { account in
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        DesignText(linkedAccountTitle(account), variant: .body)
                            .lineLimit(2)
                        DesignText(account.identity.type, variant: .caption)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if account.isCaller {
                        DesignBadge("You", variant: .info)
                    } else if !isGuest {
                        Button {
                            Task { await vm.unlinkAccount(account) }
                        } label: {
                            Text("Unlink")
                        }
                        .buttonStyle(DesignButtonStyle(variant: .dangerPrimary, size: .small))
                        .disabled(vm.isAccountBusy)
                    }
                }
            }
        }
    }

    private var linkEmailPanel: some View {
        Panel {
            DesignText(isGuest ? "Upgrade with email" : "Link email", variant: .body)
                .font(.custom(DesignTokens.Typography.family, size: 16).weight(.semibold))

            if let pendingEmail = vm.pendingEmailLink {
                DesignText("Enter the 6-digit code sent to \(pendingEmail).", variant: .caption)
                TextField("123456", text: $linkCode)
                    .tokenTextInput()
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif

                HStack(spacing: 8) {
                    Button {
                        vm.cancelEmailLink()
                        linkCode = ""
                    } label: {
                        label(for: "Cancel", loading: false)
                    }
                    .buttonStyle(DesignButtonStyle(variant: .secondary))

                    Button {
                        Task {
                            await vm.completeEmailLink(code: linkCode)
                            if vm.pendingEmailLink == nil { linkCode = "" }
                        }
                    } label: {
                        label(for: "Link email", loading: vm.isAccountBusy)
                    }
                    .buttonStyle(DesignButtonStyle(variant: .primary))
                    .disabled(linkCode.count != 6 || vm.isAccountBusy)
                }
            } else {
                TextField("you@example.com", text: $linkEmail)
                    .tokenTextInput()
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    #endif

                Button {
                    Task {
                        await vm.startEmailLink(email: linkEmail)
                        if vm.pendingEmailLink != nil { linkEmail = "" }
                    }
                } label: {
                    label(for: "Send code", systemImage: "envelope", loading: vm.isAccountBusy)
                }
                .buttonStyle(DesignButtonStyle(variant: .primary))
                .disabled(linkEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || vm.isAccountBusy)
            }
        }
    }
}

private func linkedAccountTitle(_ account: LinkedAccount) -> String {
    if let email = account.email, !email.isEmpty {
        return email
    }
    switch account.identity.type {
    case "device":
        return "This device (guest)"
    case "oidc", "oauth2":
        let issuer = account.identity.issuer.flatMap { URL(string: $0)?.host } ?? account.identity.issuer ?? ""
        return issuer.isEmpty ? account.identity.subject : "\(issuer) account"
    default:
        return account.identity.subject
    }
}

// MARK: - Send Transaction Window

struct SendTransactionWindow: View {
    @EnvironmentObject private var vm: AppViewModel
    var showsCloseButton: Bool = true

    @State private var toText: String = ""
    @State private var amountText: String = "0.001"
    @State private var network: Network = Network.amoy
    @State private var result: SendTransactionResponse?
    @State private var isSending: Bool = false
    @State private var error: GenericAppError?

    var body: some View {
        ModalContainer(
            title: "Send transaction",
            subtitle: "Transfer native token value from this wallet.",
            showsCloseButton: showsCloseButton
        ) {
            FieldGroup(title: "Network") {
                Picker("Network", selection: $network) {
                    ForEach(supportedNetworks, id: \.self) { network in
                        Text(network.displayName).tag(network)
                    }
                }
                .pickerStyle(.menu)
                .tint(DesignTokens.Color.primaryText)
                .foregroundStyle(DesignTokens.Color.primaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            FieldGroup(title: "To address") {
                TextField("0x...", text: $toText)
                    .tokenTextInput()
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
            }

            FieldGroup(title: "Amount (\(network.nativeTokenSymbol))") {
                TextField("Enter amount", text: $amountText)
                    .tokenTextInput()
                    #if os(iOS)
                    .keyboardType(.decimalPad)
                    #endif
            }

            Button {
                Task {
                    isSending = true
                    defer { isSending = false }

                    do {
                        let txResult = try await vm.omsWallet.wallet.sendTransaction(
                            network: network,
                            to: toText,
                            value: try parseUnits(value: amountText, decimals: 18),
                            selectFeeOption: .custom { options in
                                try await vm.selectFeeOption(options)
                            }
                        )
                        result = txResult
                    } catch {
                        self.error = GenericAppError(error)
                    }
                }
            } label: {
                label(for: "Execute transaction", systemImage: "paperplane", loading: isSending)
            }
            .buttonStyle(DesignButtonStyle(variant: .primary))
            .disabled(amountText.isEmpty || toText.isEmpty || isSending)

            if let result {
                TransactionResultPanel(result: result)
            }
        }
        .genericErrorWindow(error: $error)
        .sheet(item: $vm.feeOptionSelectionRequest) { request in
            FeeOptionSelectionWindow(request: request)
                .environmentObject(vm)
        }
        .onAppear {
            if toText.isEmpty, let walletAddress = vm.activeWallet?.address {
                toText = walletAddress
            }
        }
    }
}

// MARK: - Call Contract Window

private struct AbiArgInput: Identifiable {
    let id = UUID()
    var type: String = ""
    var value: String = ""
}

/// Convert a free-form text input into a `JSONValue`.
///
/// Plain text is always preserved as a `.string` — no numeric coercion. This
/// matters for ABI args because uint256 / int256 values exceed JSON's safe
/// number range and downstream encoders re-interpret them as floats, so the
/// only safe wire format for numbers is a string. JSON literals (`[`, `{`) are
/// still decoded so users can pass tuples / arrays explicitly.
///
/// Rules (in order):
///   - empty → .null
///   - looks like JSON (`[` or `{`) and decodes → .array / .object
///   - otherwise → .string  (numbers, addresses, hex, bools — all kept verbatim)
private func parseAbiValue(_ raw: String) -> JSONValue {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)

    if trimmed.isEmpty {
        return .null
    }

    if trimmed.hasPrefix("[") || trimmed.hasPrefix("{") {
        if let data = trimmed.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(JSONValue.self, from: data) {
            return decoded
        }
    }

    return .string(trimmed)
}

struct CallContractWindow: View {
    @EnvironmentObject private var vm: AppViewModel

    /// Invoked after a successful contract call so the parent view can refresh
    /// any derived state (e.g. balances).
    var onCompleted: (() -> Void)? = nil
    var showsCloseButton: Bool = true

    @State private var contractText: String = "0x41e94eb019c0762f9bfcf9fb1e58725bfb0e7582"
    @State private var methodText: String = "transfer"
    @State private var network: Network = Network.amoy
    @State private var args: [AbiArgInput] = [
        AbiArgInput(type: "address", value: "0xE5E8B483FfC05967FcFed58cc98D053265af6D99"),
        AbiArgInput(type: "uint256", value: "1000000"),
    ]
    @State private var result: SendTransactionResponse?
    @State private var isSending: Bool = false
    @State private var error: GenericAppError?

    var body: some View {
        ModalContainer(
            title: "Call contract",
            subtitle: "Build a contract method call with ABI arguments.",
            showsCloseButton: showsCloseButton
        ) {
            FieldGroup(title: "Network") {
                Picker("Network", selection: $network) {
                    ForEach(supportedNetworks, id: \.self) { network in
                        Text(network.displayName).tag(network)
                    }
                }
                .pickerStyle(.menu)
                .tint(DesignTokens.Color.primaryText)
                .foregroundStyle(DesignTokens.Color.primaryText)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            FieldGroup(title: "Contract") {
                TextField("0x...", text: $contractText)
                    .tokenTextInput()
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
            }

            FieldGroup(title: "Method") {
                TextField("e.g. transfer", text: $methodText)
                    .tokenTextInput()
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
            }

            FieldGroup(title: "Arguments") {
                HStack {
                    Spacer()
                    Button {
                        args.append(AbiArgInput())
                    } label: {
                        Image(systemName: "plus.circle.fill")
                            .foregroundStyle(DesignTokens.Color.info)
                    }
                    .buttonStyle(.plain)
                    .help("Add argument")
                }

                ForEach($args) { $arg in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            abiTypeField(arg: $arg)
                            removeAbiArgButton(arg: arg)
                        }
                        abiValueField(arg: $arg)
                    }
                }
            }

            Button {
                Task {
                    isSending = true
                    defer { isSending = false }

                    do {
                        let abiArgs: [AbiArg] = args
                            .filter { !$0.type.isEmpty || !$0.value.isEmpty }
                            .map { AbiArg(type: $0.type, value: parseAbiValue($0.value)) }
                        let txResult = try await vm.omsWallet.wallet.callContract(
                            network: network,
                            contractAddress: contractText,
                            method: methodText,
                            args: abiArgs.isEmpty ? nil : abiArgs,
                            selectFeeOption: .custom { options in
                                try await vm.selectFeeOption(options)
                            }
                        )
                        result = txResult
                        onCompleted?()
                    } catch {
                        self.error = GenericAppError(error)
                    }
                }
            } label: {
                label(for: "Execute transaction", systemImage: "paperplane", loading: isSending)
            }
            .buttonStyle(DesignButtonStyle(variant: .primary))
            .disabled(contractText.isEmpty || methodText.isEmpty || isSending)

            if let result {
                TransactionResultPanel(result: result)
            }
        }
        .genericErrorWindow(error: $error)
        .sheet(item: $vm.feeOptionSelectionRequest) { request in
            FeeOptionSelectionWindow(request: request)
                .environmentObject(vm)
        }
    }

    private func abiTypeField(arg: Binding<AbiArgInput>) -> some View {
        TextField("type (e.g. uint256)", text: arg.type)
            .tokenTextInput()
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
    }

    private func abiValueField(arg: Binding<AbiArgInput>) -> some View {
        TextField("value", text: arg.value)
            .tokenTextInput()
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
    }

    private func removeAbiArgButton(arg: AbiArgInput) -> some View {
        Button {
            args.removeAll { $0.id == arg.id }
        } label: {
            Image(systemName: "minus.circle.fill")
                .foregroundStyle(DesignTokens.Color.secondaryText)
        }
        .buttonStyle(.plain)
        .disabled(args.count <= 1)
        .help("Remove argument")
    }
}

// MARK: - Fee Option Selection Window

private struct FeeOptionSelectionWindow: View {
    @EnvironmentObject private var vm: AppViewModel

    let request: FeeOptionSelectionRequest

    @State private var selectedIndex: Int?

    private var selectedOption: FeeOptionWithBalance? {
        guard let selectedIndex, request.options.indices.contains(selectedIndex) else {
            return nil
        }
        return request.options[selectedIndex]
    }

    private var firstAvailableIndex: Int? {
        request.options.firstIndex(where: hasEnoughBalance)
    }

    var body: some View {
        ModalContainer(
            title: "Select fee",
            subtitle: "Choose which token to use for this transaction fee."
        ) {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(request.options.indices, id: \.self) { index in
                    FeeOptionRow(
                        option: request.options[index],
                        isSelected: selectedIndex == index,
                        onSelect: {
                            selectedIndex = index
                        },
                        onConfirm: {
                            select(request.options[index])
                        }
                    )
                }
            }

            HStack(spacing: 12) {
                Button("Cancel", role: .cancel) {
                    cancel()
                }
                .buttonStyle(DesignButtonStyle(variant: .secondary))

                Spacer()

                Button("Select first available") {
                    if let firstAvailableIndex {
                        select(request.options[firstAvailableIndex])
                    }
                }
                .buttonStyle(DesignButtonStyle(variant: .secondary))
                .disabled(firstAvailableIndex == nil)

                Button("Select fee") {
                    if let selectedOption {
                        select(selectedOption)
                    }
                }
                .buttonStyle(DesignButtonStyle(variant: .primary))
                .disabled(selectedOption == nil || selectedOption.map(hasEnoughBalance) == false)
            }
        }
        .onAppear {
            selectedIndex = firstAvailableIndex ?? request.options.indices.first
        }
        .onDisappear {
            if !request.isResolved {
                request.cancel()
            }
            vm.clearFeeOptionSelectionRequest(request)
        }
    }

    private func select(_ option: FeeOptionWithBalance) {
        request.select(option)
        vm.clearFeeOptionSelectionRequest(request)
    }

    private func cancel() {
        request.cancel()
        vm.clearFeeOptionSelectionRequest(request)
    }
}

private struct FeeOptionRow: View {
    let option: FeeOptionWithBalance
    let isSelected: Bool
    let onSelect: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.title3)
                .foregroundStyle(isSelected ? DesignTokens.Color.info : DesignTokens.Color.secondaryText)
                .frame(width: 24, height: 24)

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(feeTokenLabel(option))
                        .font(.headline)
                        .foregroundStyle(DesignTokens.Color.primaryText)
                        .lineLimit(1)

                    Text(feeAmountLabel(option))
                        .font(.subheadline)
                        .foregroundStyle(DesignTokens.Color.secondaryText)
                        .lineLimit(1)
                }

                DesignBadge(balanceStatusLabel(option), variant: balanceStatusBadgeVariant(option))
                    .lineLimit(1)

                Text("Available \(option.available ?? "unknown")")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(DesignTokens.Color.secondaryText)
                .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button("Select") {
                onConfirm()
            }
            .buttonStyle(DesignButtonStyle(variant: .secondary))
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelected ? DesignTokens.Color.infoSoft : panelBackgroundColor)
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card)
                .stroke(isSelected ? DesignTokens.Color.focusRing : panelBorderColor, lineWidth: isSelected ? 2 : 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.card))
        .contentShape(Rectangle())
        .onTapGesture {
            onSelect()
        }
    }
}

private func feeTokenLabel(_ option: FeeOptionWithBalance) -> String {
    let token = option.feeOption.token
    let symbol = token.symbol.trimmingCharacters(in: .whitespacesAndNewlines)
    if !symbol.isEmpty {
        return symbol
    }

    let name = token.name.trimmingCharacters(in: .whitespacesAndNewlines)
    if !name.isEmpty {
        return name
    }

    return token.tokenId ?? "Unknown token"
}

private func feeAmountLabel(_ option: FeeOptionWithBalance) -> String {
    let displayValue = option.feeOption.displayValue.trimmingCharacters(in: .whitespacesAndNewlines)
    return displayValue.isEmpty ? option.feeOption.value : displayValue
}

private func balanceStatusLabel(_ option: FeeOptionWithBalance) -> String {
    guard let comparison = compareBalanceToFee(option) else {
        return "Balance unavailable"
    }
    return comparison == .orderedAscending ? "Insufficient balance" : "Enough balance"
}

private func balanceStatusBadgeVariant(_ option: FeeOptionWithBalance) -> DesignBadgeVariant {
    guard let comparison = compareBalanceToFee(option) else {
        return .neutral
    }
    return comparison == .orderedAscending ? .danger : .success
}

private func hasEnoughBalance(_ option: FeeOptionWithBalance) -> Bool {
    compareBalanceToFee(option).map { $0 != .orderedAscending } ?? false
}

private func compareBalanceToFee(_ option: FeeOptionWithBalance) -> ComparisonResult? {
    guard let balance = normalizedUnsignedInteger(option.availableRaw),
          let fee = normalizedUnsignedInteger(option.feeOption.value) else {
        return nil
    }

    if balance.count != fee.count {
        return balance.count < fee.count ? .orderedAscending : .orderedDescending
    }

    if balance == fee {
        return .orderedSame
    }

    return balance < fee ? .orderedAscending : .orderedDescending
}

private func normalizedUnsignedInteger(_ value: String?) -> String? {
    guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
          !trimmed.isEmpty,
          trimmed.allSatisfy({ $0.isNumber }) else {
        return nil
    }

    let stripped = trimmed.drop(while: { $0 == "0" })
    return stripped.isEmpty ? "0" : String(stripped)
}

// MARK: - Helpers

#if os(iOS)
private struct SafariView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }

    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}
#endif

private struct AuthWelcomeHeader: View {
    var title: String = "Welcome"
    let subtitle: String

    var body: some View {
        VStack(alignment: .center, spacing: 18) {
            Image("logo")
                .resizable()
                .scaledToFit()
                .frame(width: 64, height: 64)
                .accessibilityLabel("Sequence logo")

            VStack(alignment: .center, spacing: 6) {
                DesignText(title, variant: .title)
                    .multilineTextAlignment(.center)

                DesignText(subtitle, variant: .caption)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }
}

private struct NavigationScreenContainer<Content: View>: View {
    let maxWidth: CGFloat
    let content: Content

    init(
        maxWidth: CGFloat,
        @ViewBuilder content: () -> Content
    ) {
        self.maxWidth = maxWidth
        self.content = content()
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                content
            }
                .frame(maxWidth: maxWidth, maxHeight: .infinity)
                .padding(.horizontal, 24)
                .foregroundStyle(DesignTokens.Color.primaryText)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(appBackgroundColor.ignoresSafeArea())
        }
        #if os(macOS)
        .frame(minWidth: maxWidth + 80, minHeight: 520)
        #endif
    }
}

private struct ModalContainer<Content: View>: View {
    @Environment(\.dismiss) private var dismiss

    let title: String
    let subtitle: String?
    let showsCloseButton: Bool
    let content: Content

    init(
        title: String,
        subtitle: String? = nil,
        showsCloseButton: Bool = true,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.showsCloseButton = showsCloseButton
        self.content = content()
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(alignment: .center, spacing: 12) {
                        DesignText(title, variant: .title)
                            .fixedSize(horizontal: false, vertical: true)

                        Spacer()

                        if showsCloseButton {
                            DesignIconButton(
                                systemImage: "xmark",
                                accessibilityLabel: "Close"
                            ) {
                                dismiss()
                            }
                            .help("Close")
                        }
                    }

                    if let subtitle {
                        DesignText(subtitle, variant: .caption)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    content
                }
                .frame(maxWidth: 560, alignment: .leading)
                .padding(.horizontal, 20)
                .padding(.vertical, 24)
                .foregroundStyle(DesignTokens.Color.primaryText)
                .frame(maxWidth: .infinity)
            }
            .background(appBackgroundColor.ignoresSafeArea())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct FieldGroup<Content: View>: View {
    enum TitleStyle: Equatable {
        case primary
        case secondary
    }

    let title: String
    let titleStyle: TitleStyle
    let content: Content

    init(title: String, titleStyle: TitleStyle = .primary, @ViewBuilder content: () -> Content) {
        self.title = title
        self.titleStyle = titleStyle
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            DesignText(title, variant: titleStyle == .secondary ? .caption : .body)
                .font(titleStyle == .secondary
                    ? Font.custom(DesignTokens.Typography.family, size: 14).weight(.semibold)
                    : Font.custom(DesignTokens.Typography.family, size: 16).weight(.semibold))

            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct VerificationCodeInput: View {
    @Binding var code: String
    @FocusState private var isFocused: Bool

    private let length = 6

    private var codeBinding: Binding<String> {
        Binding(
            get: { code },
            set: { code = normalized($0) }
        )
    }

    var body: some View {
        ZStack(alignment: .leading) {
            TextField("", text: codeBinding)
                .autocorrectionDisabled()
                .focused($isFocused)
                .foregroundStyle(DesignTokens.Color.primaryText)
                .tint(DesignTokens.Color.info)
                .frame(width: 1, height: 1)
                .opacity(0.01)
                .accessibilityLabel("6-digit code")
                #if os(iOS)
                .keyboardType(.numberPad)
                .textContentType(.oneTimeCode)
                #endif

            GeometryReader { proxy in
                let spacing: CGFloat = 8
                let availableWidth = proxy.size.width - spacing * CGFloat(length - 1)
                let boxSize = min(52, max(0, availableWidth / CGFloat(length)))

                HStack(spacing: spacing) {
                    ForEach(0..<length, id: \.self) { index in
                        codeBox(at: index, size: boxSize)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                .contentShape(Rectangle())
                .onTapGesture {
                    isFocused = true
                }
                .accessibilityHidden(true)
            }
            .frame(height: 52)
        }
        .onAppear {
            code = normalized(code)
        }
    }

    private func codeBox(at index: Int, size: CGFloat) -> some View {
        let digit = digit(at: index)
        let isActive = isFocused && index == min(code.count, length - 1)

        return Text(digit)
            .font(.title3.monospacedDigit().weight(.semibold))
            .foregroundStyle(DesignTokens.Color.primaryText)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.input)
                    .fill(panelBackgroundColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.input)
                    .stroke(isActive ? DesignTokens.Color.focusRing : panelBorderColor, lineWidth: isActive ? 2 : 1)
            )
    }

    private func digit(at index: Int) -> String {
        let characters = Array(code)
        guard characters.indices.contains(index) else { return "" }
        return String(characters[index])
    }

    private func normalized(_ value: String) -> String {
        String(
            value.compactMap { character in
                character.wholeNumberValue.map(String.init)
            }
            .joined()
            .prefix(length)
        )
    }
}

private struct Panel<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        DesignCard {
            VStack(alignment: .leading, spacing: 12) {
            content
        }
        }
    }
}

private struct ResultPanel: View {
    let title: String
    let text: String

    var body: some View {
        Panel {
            DesignText(title, variant: .body)
                .font(.custom(DesignTokens.Typography.family, size: 16).weight(.semibold))

            CopyableResult(text: text)
        }
    }
}

private struct TransactionResultPanel: View {
    let result: SendTransactionResponse

    var body: some View {
        Panel {
            DesignText("Transaction result", variant: .body)
                .font(.custom(DesignTokens.Typography.family, size: 16).weight(.semibold))

            ResultRow(label: "Status", value: result.status.wireValue)
            ResultRow(label: "Transaction ID", value: result.txnId)

            if let txnHash = result.txnHash, !txnHash.isEmpty {
                ResultRow(label: "Transaction hash", value: txnHash)
            }
        }
    }
}

private struct ResultRow: View {
    let label: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DesignText(label, variant: .caption)
                .font(.custom(DesignTokens.Typography.family, size: 14).weight(.semibold))

            CopyableResult(text: value)
        }
    }
}

/// A truncated, monospaced result string with a copy-to-clipboard button.
struct CopyableResult: View {
    let text: String
    @State private var didCopy: Bool = false

    var body: some View {
        HStack(spacing: 8) {
            Text(text)
                .font(.system(.footnote, design: .monospaced))
                .foregroundStyle(DesignTokens.Color.secondaryText)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                Clipboard.copy(text)
                didCopy = true
                Task {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    didCopy = false
                }
            } label: {
                Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                    .foregroundStyle(didCopy ? DesignTokens.Color.success : DesignTokens.Color.info)
            }
            .buttonStyle(DesignButtonStyle(variant: .secondary))
            .help(didCopy ? "Copied" : "Copy")
        }
    }
}

/// Shared button label that swaps text for a spinner while loading.
@ViewBuilder
private func label(for title: String, systemImage: String? = nil, loading: Bool) -> some View {
    Group {
        if loading {
            ProgressView()
                .progressViewStyle(.circular)
                .tint(DesignTokens.Color.info)
        } else if let systemImage {
            Label(title, systemImage: systemImage)
                .frame(maxWidth: .infinity)
        } else {
            Text(title)
                .frame(maxWidth: .infinity)
        }
    }
    .frame(maxWidth: .infinity)
}

private extension View {
    func sessionExpiredAlert(
        prompt: Binding<SessionExpiredPrompt?>,
        retry: @escaping (SessionExpiredPrompt) -> Void,
        dismiss: @escaping () -> Void
    ) -> some View {
        overlay {
            if let prompt = prompt.wrappedValue {
                TokenDialog(
                    title: "Session expired",
                    message: sessionExpiredMessage(prompt),
                    primaryTitle: "Sign in again",
                    primaryAction: {
                        retry(prompt)
                    },
                    secondaryTitle: "Not now",
                    secondaryAction: dismiss
                )
            }
        }
    }
}

private func sessionExpiredMessage(_ prompt: SessionExpiredPrompt) -> String {
    if let email = prompt.email {
        return "Your wallet session expired. Do you want to sign in with \(email) again?"
    }
    return "Your wallet session expired. Do you want to sign in again?"
}

// MARK: - Previews

#Preview("Login") {
    LoginWindow()
        .environmentObject(AppViewModel())
}

#Preview("Introduction") {
    IntroductionWindow()
        .environmentObject(AppViewModel())
}

#Preview("Confirm Code") {
    ConfirmCodeWindow()
        .environmentObject(AppViewModel())
}

#Preview("Wallet") {
    WalletWindow()
        .environmentObject(AppViewModel())
}

#Preview("Send Transaction") {
    SendTransactionWindow()
        .environmentObject(AppViewModel())
}

#Preview("Call Contract") {
    CallContractWindow()
        .environmentObject(AppViewModel())
}

#Preview("Sign Message") {
    SignMessageWindow()
        .environmentObject(AppViewModel())
}
