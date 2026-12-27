import AgentKit
import Combine
import SwiftUI
import VoiceKit

/// What Murmur Cloud is, sends and keeps, said the same way everywhere it's offered (onboarding, Commands & AI).
enum MurmurCloudWords {
    static let what = "Optional and free each month: no download and no API key. Murmur works fully without it."
    static let promise = "Your files and memory stay on this Mac."
    static let only = "Murmur Cloud does two jobs, and only the ones you turn on: it turns what you dictate into text, "
        + "and it works out your commands and meeting notes. Your files, their search index, your dictation history "
        + "and what Murmur remembers stay on this Mac and never go to it. Meeting notes use it when your commands do, "
        + "unless you pick another AI for them."
    static let goes = "For those two jobs, your dictation, and each command with the text on screen it needs, pass "
        + "through Murmur Cloud to Sarvam in India. When a command has to look at an app that can't be read as text, a "
        + "picture of that window goes too. It stays here when Murmur recognises a password manager, a banking or payment "
        + "page, or a password, key or card number; “Screenshots go to: On this Mac” in Commands & AI keeps every picture "
        + "here. Murmur Cloud keeps none of it."
    static let dictation = "What you say goes to Sarvam's speech-to-text through Murmur Cloud. Hindi, English and 20 "
        + "more Indian languages, nothing to download."
    static let commands = "Each command, with the text on screen it needs, goes to Sarvam 105B through Murmur Cloud."
    static let fallback = "If the month's allowance runs out or Murmur Cloud can't be reached, Murmur uses the models "
        + "on this Mac and tells you."
    static let email = "We'll email you a six-digit code. No password."
}

/// The promise Murmur Cloud is offered with, before any sign-in: everything stays on this Mac; it does dictation and
/// commands, nothing else.
struct MurmurCloudPrivacy: View {
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 17))
                .foregroundStyle(Theme.good)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 5) {
                Text(MurmurCloudWords.promise).font(.system(size: 13.5, weight: .semibold))
                Text(MurmurCloudWords.only).font(.system(size: 12.5)).foregroundStyle(Theme.ink2)
                Text(MurmurCloudWords.goes).font(.system(size: 12.5)).foregroundStyle(Theme.ink2)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.goodTint))
        .accessibilityElement(children: .combine)
    }
}

/// Sign in to Murmur Cloud with an email code, and, signed in, this month's allowance, what uses it (`uses`), signing
/// out and deleting the account. In onboarding and Commands & AI.
///
/// Signing in chooses nothing by itself: dictation and commands use Murmur Cloud only where you turn it on.
struct MurmurCloudSignIn<Uses: View>: View {
    /// Called once signed in.
    let signedIn: () -> Void
    /// Called when the sign-in ends here (signed out, account deleted, or it stopped working).
    let signedOut: () -> Void
    /// Shown under the allowance while signed in: what uses Murmur Cloud.
    let uses: () -> Uses

    init(signedIn: @escaping () -> Void = {}, signedOut: @escaping () -> Void = {},
         @ViewBuilder uses: @escaping () -> Uses) {
        self.signedIn = signedIn
        self.signedOut = signedOut
        self.uses = uses
    }

    private enum Stage { case email, code }
    private static var resendWait: TimeInterval { 30 }

    @State private var stage = Stage.email
    @State private var email = MurmurCloud.email ?? UserDefaults.standard.string(forKey: "murmurCloudLastEmail") ?? ""
    @State private var code = ""
    /// The code last sent to be checked, so an auto-submitted one isn't sent twice.
    @State private var tried = ""
    @State private var working = false
    @State private var request: Task<Void, Never>?
    @State private var problem: String?
    /// Something that went well or ended, said once ("Signed out…", "A new code is on its way").
    @State private var note: String?
    /// The email field was submitted with something that isn't an address.
    @State private var checkEmail = false
    @State private var resendAt = Date.distantPast
    @State private var isSignedIn = MurmurCloud.isSignedIn
    @State private var allowance: MurmurCloud.Allowance? = MurmurCloud.lastAllowance
    @State private var allowanceProblem: String?
    @State private var refreshing = false
    @State private var confirmingDelete = false
    @State private var deleting = false
    @FocusState private var focus: Field?

    private enum Field { case email, code }

    private var address: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var emailValid: Bool { MurmurCloud.looksLikeEmail(address) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if isSignedIn {
                signedInView
            } else if stage == .email {
                emailView
            } else {
                codeView
            }
            if let problem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 520, alignment: .leading)
                    .accessibilityLabel("Problem: \(problem)")
            }
            if let note {
                Label(note, systemImage: "info.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 520, alignment: .leading)
            }
        }
        .task(id: isSignedIn) {
            if isSignedIn { await refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: MurmurCloud.sessionEnded)) { notification in
            let reason = (notification.userInfo?["reason"] as? String).flatMap(MurmurCloud.SessionEnd.init) ?? .signedOut
            guard isSignedIn else { return }
            isSignedIn = false
            allowance = nil
            allowanceProblem = nil
            stage = .email
            code = ""
            note = reason.note
            signedOut()
        }
        .onDisappear { request?.cancel() }
        .alert("Delete your Murmur Cloud account?", isPresented: $confirmingDelete) {
            Button("Delete Account", role: .destructive) { deleteAccount() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Murmur Cloud deletes your account, the devices signed in to it and its usage, and signs you out here. "
                 + "Dictation and commands go back to this Mac. Nothing on this Mac is deleted. This can't be undone.")
        }
    }

    // MARK: Email

    private var emailView: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("you@example.com", text: $email)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .frame(width: 250)
                    .focused($focus, equals: .email)
                    .onSubmit(send)
                    .onChange(of: email) { checkEmail = false; problem = nil }
                    .disabled(working)
                    .accessibilityLabel("Email address")
                Button(action: send) {
                    HStack(spacing: 6) {
                        if working { ProgressView().controlSize(.small) }
                        Text(working ? "Sending…" : "Email Me a Code")
                    }
                }
                .buttonStyle(.murmurPrimaryCompact)
                .disabled(working || address.isEmpty)
                if working {
                    Button("Cancel", action: cancel).buttonStyle(.murmurSecondaryCompact)
                }
            }
            Text(checkEmail ? "Enter a full email address, like name@example.com." : MurmurCloudWords.email)
                .font(.system(size: 11.5))
                .foregroundStyle(checkEmail ? Theme.danger : Theme.ink3)
        }
    }

    // MARK: Code

    private var codeView: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Enter the code sent to \(address)").font(.system(size: 13, weight: .semibold))
                Text("It works for 10 minutes. Not in your inbox? Check your spam or junk folder.")
                    .font(.system(size: 12)).foregroundStyle(Theme.ink2)
            }
            HStack(spacing: 8) {
                TextField("123456", text: $code)
                    .textFieldStyle(.roundedBorder)
                    .textContentType(.oneTimeCode)
                    .font(.system(size: 15, design: .monospaced))
                    .frame(width: 110)
                    .focused($focus, equals: .code)
                    .onSubmit(verify)
                    // Paste anything with the code in it ("Your code is 123 456"): only the digits stay, and six of
                    // them sign in.
                    .onChange(of: code) { _, typed in
                        let digits = String(typed.filter(\.isNumber).prefix(6))
                        if digits != typed { code = digits; return }
                        if digits.count < 6 { tried = "" }
                        if digits.count == 6, digits != tried, !working { verify() }
                    }
                    .disabled(working)
                    .accessibilityLabel("Six-digit code")
                Button(action: verify) {
                    HStack(spacing: 6) {
                        if working { ProgressView().controlSize(.small) }
                        Text(working ? "Signing In…" : "Sign In")
                    }
                }
                .buttonStyle(.murmurPrimaryCompact)
                .disabled(working || code.count != 6)
            }
            HStack(spacing: 14) {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let wait = Int(resendAt.timeIntervalSince(context.date).rounded(.up))
                    Button(wait > 0 ? "Resend Code (\(wait) s)" : "Resend Code", action: resend)
                        .buttonStyle(.link)
                        .disabled(working || wait > 0)
                }
                Button("Change Email") { backToEmail(keep: true) }.buttonStyle(.link).disabled(working)
                Button("Cancel") { backToEmail(keep: false) }.buttonStyle(.link)
            }
            .font(.system(size: 12))
        }
    }

    // MARK: Signed in

    private var signedInView: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.good).padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Signed in as \(MurmurCloud.email ?? "you")").font(.system(size: 13, weight: .semibold))
                    if let allowance {
                        Text(allowance.summary).font(.system(size: 12)).foregroundStyle(Theme.ink2)
                        ProgressView(value: Double(allowance.leftPercent), total: 100)
                            .tint(allowance.leftPercent <= 10 ? Theme.danger : Theme.accent)
                            .frame(maxWidth: 320)
                            .accessibilityLabel("\(allowance.leftPercent)% of this month's allowance left")
                        Text(allowance.usage).font(.system(size: 11.5)).foregroundStyle(Theme.ink3)
                        if allowance.usedUp {
                            Text("Until it renews, dictation and commands use the models on this Mac.")
                                .font(.system(size: 12)).foregroundStyle(Theme.ink2)
                        }
                    } else if let allowanceProblem {
                        Text("Couldn't check this month's allowance. \(allowanceProblem)")
                            .font(.system(size: 12)).foregroundStyle(Theme.ink2)
                            .fixedSize(horizontal: false, vertical: true)
                    } else {
                        Text("Checking this month's allowance…").font(.system(size: 12)).foregroundStyle(Theme.ink2)
                    }
                }
                Spacer(minLength: 8)
                Button {
                    Task { await refresh() }
                } label: {
                    if refreshing { ProgressView().controlSize(.small) } else { Text("Refresh") }
                }
                .buttonStyle(.murmurSecondaryCompact)
                .disabled(refreshing || deleting)
                .help("Check this month's allowance again")
            }
            uses()
            HStack(spacing: 8) {
                Button("Sign Out", action: signOut)
                    .buttonStyle(.murmurSecondaryCompact)
                    .disabled(deleting)
                Button(deleting ? "Deleting…" : "Delete My Murmur Cloud Account…") { confirmingDelete = true }
                    .buttonStyle(.murmurDestructive)
                    .disabled(deleting)
            }
        }
    }

    // MARK: Actions

    private func send() {
        guard !working else { return }
        guard emailValid else {
            checkEmail = true
            focus = .email
            return
        }
        start {
            try await MurmurCloud.sendCode(to: address)
            UserDefaults.standard.set(address, forKey: "murmurCloudLastEmail")
            stage = .code
            code = ""
            tried = ""
            resendAt = Date().addingTimeInterval(Self.resendWait)
            focus = .code
            log("murmur cloud: sign-in code sent")
        }
    }

    private func resend() {
        guard !working, Date() >= resendAt else { return }
        start {
            try await MurmurCloud.sendCode(to: address)
            code = ""
            tried = ""
            resendAt = Date().addingTimeInterval(Self.resendWait)
            note = "A new code is on its way. Only the newest code works."
            focus = .code
        }
    }

    private func verify() {
        let digits = String(code.filter(\.isNumber))
        guard !working, digits.count == 6 else { return }
        tried = digits
        start {
            allowance = try await MurmurCloud.signIn(email: address, code: digits)
            allowanceProblem = nil
            isSignedIn = true
            stage = .email
            code = ""
            log("murmur cloud: signed in")
            signedIn()
        } failed: { problem in
            // A code that can't work again: ask for a new one (the field clears; Resend is right there).
            if [.codeExpired, .codeTries].contains(problem.kind) { code = ""; tried = "" }
            focus = .code
        }
    }

    private func signOut() {
        MurmurCloud.signOut()   // the session-ended notification updates this view and the app
        log("murmur cloud: signed out")
    }

    private func deleteAccount() {
        guard !deleting else { return }
        deleting = true
        problem = nil
        Task { @MainActor in
            defer { deleting = false }
            do {
                try await MurmurCloud.deleteAccount()
                log("murmur cloud: account deleted")
            } catch {
                problem = error.localizedDescription
            }
        }
    }

    private func refresh() async {
        guard MurmurCloud.isSignedIn, !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            allowance = try await MurmurCloud.refresh()
            allowanceProblem = nil
        } catch {
            // Signed out (the token stopped working): the notification above takes care of it.
            if (error as? MurmurCloud.Problem)?.kind != .signedOut { allowanceProblem = error.localizedDescription }
        }
    }

    private func backToEmail(keep: Bool) {
        request?.cancel()
        request = nil
        working = false
        stage = .email
        code = ""
        tried = ""
        problem = nil
        note = nil
        if !keep { email = "" }
        focus = .email
    }

    private func cancel() {
        request?.cancel()
        request = nil
        working = false
    }

    /// Runs one request: working while it goes, its problem in words when it fails (and not when it was cancelled).
    private func start(_ work: @escaping @MainActor () async throws -> Void,
                       failed: @escaping @MainActor (MurmurCloud.Problem) -> Void = { _ in }) {
        working = true
        problem = nil
        note = nil
        request?.cancel()
        request = Task { @MainActor in
            do {
                try await work()
            } catch {
                guard !Task.isCancelled else { return }
                let refusal = error as? MurmurCloud.Problem ?? MurmurCloud.Problem.network(error)
                problem = refusal.message
                log("murmur cloud: \(refusal.kind.rawValue)")
                failed(refusal)
            }
            if !Task.isCancelled { working = false }
        }
    }
}

extension MurmurCloudSignIn where Uses == EmptyView {
    init(signedIn: @escaping () -> Void = {}, signedOut: @escaping () -> Void = {}) {
        self.init(signedIn: signedIn, signedOut: signedOut, uses: { EmptyView() })
    }
}

/// What uses Murmur Cloud, each turned on or off here: dictation and commands. Nothing is on until you turn it on.
struct MurmurCloudUses: View {
    let dictation: DictationController
    /// Something changed (the page around it redraws its cards).
    var changed: () -> Void = {}
    @State private var revision = 0

    var body: some View {
        let _ = revision
        VStack(alignment: .leading, spacing: 8) {
            Text("Use Murmur Cloud for").font(.system(size: 12.5, weight: .semibold))
            row("Dictation",
                detail: RouterChoice.sarvam.hasKey
                    ? "Your own Sarvam key is saved, so Sarvam speech uses it and not Murmur Cloud."
                    : MurmurCloudWords.dictation,
                isOn: dictation.usesMurmurCloud, enabled: !RouterChoice.sarvam.hasKey) { on in
                if on { dictation.useMurmurCloudForDictation() } else { dictation.stopMurmurCloudForDictation() }
            }
            row("Commands", detail: MurmurCloudWords.commands, isOn: RouterChoice.current == .cloud) { on in
                if on { MurmurCloudChoice.useForCommands() } else { MurmurCloudChoice.stopForCommands() }
            }
            Text(MurmurCloudWords.fallback)
                .font(.system(size: 11.5)).foregroundStyle(Theme.ink3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: 540, alignment: .leading)
    }

    private func row(_ title: String, detail: String, isOn: Bool, enabled: Bool = true,
                     set: @escaping (Bool) -> Void) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13))
                Text(detail).font(.system(size: 11.5)).foregroundStyle(Theme.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            MurmurSwitch(label: "Use Murmur Cloud for \(title.lowercased())",
                         isOn: Binding(get: { isOn }, set: { set($0); revision += 1; changed() }))
                .disabled(!enabled)
        }
    }
}

/// Murmur Cloud as the commands' model, and back to what was chosen before it.
enum MurmurCloudChoice {
    private static let previousKey = "murmurCloud.previousRouter"

    static func useForCommands() {
        guard MurmurCloud.isSignedIn else { return }
        if RouterChoice.current != .cloud {
            UserDefaults.standard.set(RouterChoice.current.rawValue, forKey: previousKey)
        }
        RouterChoice.current = .cloud
    }

    static func stopForCommands() {
        guard RouterChoice.current == .cloud else { return }
        let previous = UserDefaults.standard.string(forKey: previousKey).flatMap(RouterChoice.init)
        RouterChoice.current = previous.map { $0 != .cloud && ($0 == .local || $0.hasKey) } == true ? previous! : .local
    }
}

extension DictationController {
    private static var previousSpeechKey: String { "murmurCloud.previousSpeechModel" }

    /// Dictation goes through Murmur Cloud: Sarvam's speech-to-text, signed in, with no key of your own.
    var usesMurmurCloud: Bool { speechModel == .sarvam && !RouterChoice.sarvam.hasKey && MurmurCloud.isSignedIn }

    /// Murmur Cloud for dictation (Sarvam's speech-to-text, no download), remembering the model it replaces.
    func useMurmurCloudForDictation() {
        guard MurmurCloud.isSignedIn else { return }
        if speechModel != .sarvam { UserDefaults.standard.set(speechModel.rawValue, forKey: Self.previousSpeechKey) }
        setModel(.sarvam)
    }

    /// Dictation back on this Mac: the speech model used before Murmur Cloud, else English. Nil when dictation
    /// wasn't on Murmur Cloud (a model on this Mac, or Sarvam with your own key).
    @discardableResult
    func stopMurmurCloudForDictation() -> SpeechModel? {
        guard speechModel == .sarvam, !RouterChoice.sarvam.hasKey else { return nil }
        let previous = UserDefaults.standard.string(forKey: Self.previousSpeechKey).flatMap(SpeechModel.init(saved:))
        let model = previous.flatMap { $0.isLocal ? $0 : nil } ?? .english
        setModel(model)
        return model
    }

    /// Murmur Cloud for both dictation and commands (onboarding's Murmur Cloud choice). Files and
    /// memory stay on this Mac; meeting notes use it too, unless another AI is picked for them.
    func useMurmurCloud() {
        MurmurCloudChoice.useForCommands()
        useMurmurCloudForDictation()
    }
}
