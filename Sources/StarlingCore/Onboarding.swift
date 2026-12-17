import Foundation

/// The first-run flow as a pure state machine, so its gates are tested.
///
/// Three steps on screen (Agent, Permissions, Voice), then an optional
/// practice run. The Agent tab has two pages: pick the agent, then what is
/// sent and to whom, because who receives data depends on the agent.
///
/// Two pages are gates that Skip never passes:
/// - `share`: the disclosure (what is sent, and to whom). Nothing moves past
///   it until the consent covers every company that would receive data.
/// - `permissions`: Accessibility, Screen Recording, Microphone. Continue works
///   without a grant, because macOS cannot be forced and each one can be
///   turned on later. When all three are already allowed it is passed over
///   (counted as shown): finished setup is never asked again.
/// The only thing that may send a frame (the dry run on your own screen on
/// the practice page) comes after both, and needs the consent at that moment.
public enum OnboardingStep: Int, CaseIterable, Sendable, Comparable {
    case agent, share, permissions, voice, practice

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    /// The short name of the page.
    public var name: String {
        switch self {
        case .agent: return "Agent"
        case .share: return "What is sent"
        case .permissions: return "Permissions"
        case .voice: return "Voice"
        case .practice: return "Practice"
        }
    }

    /// The tab this page belongs to; the practice page has none.
    public var tab: OnboardingTab? {
        switch self {
        case .agent, .share: return .agent
        case .permissions: return .permissions
        case .voice: return .voice
        case .practice: return nil
        }
    }

    /// Saved between launches (`OnboardingFlow.resume`). Stable words, not raw values.
    public var key: String {
        switch self {
        case .agent: return "agent"
        case .share: return "share"
        case .permissions: return "permissions"
        case .voice: return "voice"
        case .practice: return "practice"
        }
    }

    public init?(key: String) {
        guard let s = Self.allCases.first(where: { $0.key == key }) else { return nil }
        self = s
    }

    /// Skip never moves past a gate.
    public var isGate: Bool { self == .share || self == .permissions }
}

/// The three steps shown at the top of every page.
public enum OnboardingTab: Int, CaseIterable, Sendable {
    case agent, permissions, voice

    public var name: String {
        switch self {
        case .agent: return "Agent"
        case .permissions: return "Permissions"
        case .voice: return "Voice"
        }
    }

    public var number: Int { rawValue + 1 }
}

public struct OnboardingFlow: Equatable, Sendable {
    /// What the app knows right now. Read fresh on every move.
    public struct Facts: Equatable, Sendable {
        /// The accepted consent covers everyone who would receive data now
        /// (`AppState.disclosureAccepted`).
        public var consentCovered: Bool
        /// Accessibility, Screen Recording and Microphone are all allowed now.
        public var permissionsGranted: Bool
        public init(consentCovered: Bool, permissionsGranted: Bool = false) {
            self.consentCovered = consentCovered
            self.permissionsGranted = permissionsGranted
        }
    }

    public private(set) var step: OnboardingStep
    /// Pages shown at least once (or passed over because they were already done).
    public private(set) var seen: Set<OnboardingStep>
    public private(set) var finished = false

    public init(step: OnboardingStep = .agent) {
        self.step = step
        seen = [step]
    }

    public static let tabCount = OnboardingTab.allCases.count

    /// "Step 2 of 3", or "Practice" after the three steps.
    public var position: String {
        guard let tab = step.tab else { return "Practice, optional" }
        return "Step \(tab.number) of \(Self.tabCount)"
    }

    public var canGoBack: Bool { step != .agent && !finished }

    /// Skip is offered on the agent page (it lands on the disclosure) and on
    /// Voice (it lands on the practice page). Never on a gate, and not on the
    /// practice page, whose Done already finishes.
    public var canSkip: Bool { (step == .agent || step == .voice) && !finished }

    /// May the user leave this page forward?
    public func canContinue(_ f: Facts) -> Bool {
        guard !finished else { return false }
        switch step {
        case .share: return f.consentCovered
        case .practice: return canFinish(f)
        default: return true
        }
    }

    /// May anything be sent (a frame, audio, a request to the model)? Only
    /// after the share page was shown and with the consent covering everyone.
    public func maySend(_ f: Facts) -> Bool {
        f.consentCovered && seen.contains(.share) && step > .share
    }

    /// Done needs the consent and the permissions page shown (or passed over
    /// because everything was already allowed).
    public func canFinish(_ f: Facts) -> Bool {
        f.consentCovered && seen.contains(.share) && seen.contains(.permissions)
    }

    /// Can a page be entered from here with these facts? Everything after the
    /// share page needs the consent.
    public func canEnter(_ s: OnboardingStep, _ f: Facts) -> Bool {
        s <= .share || (f.consentCovered && seen.contains(.share))
    }

    private mutating func go(_ s: OnboardingStep) {
        step = s
        seen.insert(s)
    }

    /// Continue. On the last page it finishes. Returns false when refused.
    /// Leaving the disclosure with every permission already allowed goes
    /// straight to Voice: the permissions page has nothing left to do.
    @discardableResult
    public mutating func next(_ f: Facts) -> Bool {
        guard canContinue(f) else { return false }
        guard var n = OnboardingStep(rawValue: step.rawValue + 1) else {
            finished = true
            return true
        }
        guard canEnter(n, f) else { return false }
        if n == .permissions && f.permissionsGranted {
            seen.insert(.permissions)
            n = .voice
        }
        go(n)
        return true
    }

    @discardableResult
    public mutating func back() -> Bool {
        guard canGoBack, let p = OnboardingStep(rawValue: step.rawValue - 1) else { return false }
        go(p)
        return true
    }

    /// Where Skip goes: the next gate, else the practice page. Never past a gate.
    public func skipTarget(_ f: Facts) -> OnboardingStep? {
        guard canSkip else { return nil }
        return OnboardingStep.allCases.first { $0 > step && $0.isGate } ?? .practice
    }

    @discardableResult
    public mutating func skip(_ f: Facts) -> Bool {
        guard let target = skipTarget(f), canEnter(target, f) else { return false }
        go(target)
        return true
    }

    /// A flow that reached `step` through every page before it, with the
    /// consent given (screenshots and previews).
    public static func walked(to step: OnboardingStep) -> OnboardingFlow {
        var f = OnboardingFlow()
        while f.step < step, f.next(Facts(consentCovered: true)) {}
        return f
    }

    /// Where a first run left off (`saved` is `OnboardingStep.key`), reached
    /// through the same moves and gates as by hand: without the consent it
    /// stops at the disclosure, and allowed permissions are passed over. A
    /// relaunch after macOS asked to quit and reopen (Screen Recording) lands
    /// back on the page the user was on, with nothing finished asked again.
    public static func resume(saved: String?, _ f: Facts) -> OnboardingFlow {
        var flow = OnboardingFlow()
        guard let target = saved.flatMap(OnboardingStep.init(key:)) else { return flow }
        while flow.step < target, flow.next(f) {}
        return flow
    }
}

/// The permissions page: allowed ones fold into one line, the first missing
/// one is open with its button, the rest wait below it.
public enum PermissionFocus: Equatable, Sendable {
    case done, current, waiting

    /// One row per permission, in page order (Accessibility, Screen Recording, Microphone).
    public static func rows(_ granted: [Bool]) -> [PermissionFocus] {
        let first = granted.firstIndex(of: false)
        return granted.indices.map { i in granted[i] ? .done : (i == first ? .current : .waiting) }
    }
}
