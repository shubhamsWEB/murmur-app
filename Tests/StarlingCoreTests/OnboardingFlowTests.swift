import Testing
@testable import StarlingCore

private let noConsent = OnboardingFlow.Facts(consentCovered: false)
private let consent = OnboardingFlow.Facts(consentCovered: true)
private let allowed = OnboardingFlow.Facts(consentCovered: true, permissionsGranted: true)

/// One move, and whether it was allowed (#expect cannot call a mutating method).
private enum Move { case next, back, skip }

private func apply(_ f: inout OnboardingFlow, _ m: Move, _ facts: OnboardingFlow.Facts) -> Bool {
    switch m {
    case .next: return f.next(facts)
    case .back: return f.back()
    case .skip: return f.skip(facts)
    }
}

@Test func threeStepsThenAnOptionalPractice() {
    #expect(OnboardingStep.allCases == [.agent, .share, .permissions, .voice, .practice])
    #expect(OnboardingStep.allCases.filter(\.isGate) == [.share, .permissions])
    #expect(OnboardingTab.allCases.map(\.name) == ["Agent", "Permissions", "Voice"])
    #expect(OnboardingStep.allCases.map(\.tab) == [.agent, .agent, .permissions, .voice, nil])
    #expect(OnboardingFlow(step: .share).position == "Step 1 of 3")
    #expect(OnboardingFlow(step: .voice).position == "Step 3 of 3")
    for s in OnboardingStep.allCases { #expect(OnboardingStep(key: s.key) == s) }
    #expect(OnboardingStep(key: "welcome") == nil)
}

@Test func continueStopsAtTheDisclosureUntilConsent() {
    var f = OnboardingFlow()
    #expect(apply(&f, .next, noConsent) && f.step == .share)
    // However many times: no consent, no way forward.
    for _ in 0..<5 {
        let moved = apply(&f, .next, noConsent)
        #expect(!moved)
    }
    #expect(f.step == .share)
    #expect(!f.maySend(noConsent))
    #expect(apply(&f, .next, consent) && f.step == .permissions)
}

@Test func nothingCanBeSentBeforeConsentFromAnyPathOrStep() {
    // Every reachable state, by every move, without consent: sending stays
    // refused, nothing after the disclosure is entered, nothing finishes.
    for facts in [noConsent, OnboardingFlow.Facts(consentCovered: false, permissionsGranted: true)] {
        var frontier = [OnboardingFlow()]
        var visited: [OnboardingFlow] = []
        let moves: [Move] = [.next, .back, .skip]
        while let f = frontier.popLast() {
            if visited.contains(f) { continue }
            visited.append(f)
            #expect(!f.maySend(facts))
            #expect(f.step <= .share)
            #expect(!f.finished)
            for m in moves {
                var g = f
                if apply(&g, m, facts) { frontier.append(g) }
            }
        }
        #expect(visited.contains { $0.step == .share })
    }
}

@Test func skipNeverSkipsConsentOrThePermissionCheck() {
    var agent = OnboardingFlow()
    #expect(agent.skipTarget(noConsent) == .share)
    #expect(apply(&agent, .skip, noConsent) && agent.step == .share)
    #expect(!OnboardingFlow(step: .share).canSkip)
    #expect(!OnboardingFlow(step: .permissions).canSkip)
    var share = OnboardingFlow(step: .share)
    #expect(!apply(&share, .skip, consent) && share.step == .share)
    var f = OnboardingFlow()
    #expect(apply(&f, .skip, noConsent) && f.step == .share)
    #expect(apply(&f, .next, consent) && f.step == .permissions)
    #expect(!apply(&f, .skip, consent) && f.step == .permissions)
    #expect(apply(&f, .next, consent) && f.step == .voice)
    #expect(apply(&f, .skip, consent) && f.step == .practice)  // practice is offered, and skippable with Done
    #expect(f.seen.isSuperset(of: [.share, .permissions]))
    #expect(!f.canSkip)
    #expect(!apply(&f, .skip, consent) && !f.finished)
    #expect(apply(&f, .next, consent) && f.finished)  // Done without running the practice
    // Consent withdrawn by a model change on the way: Skip from voice is refused.
    var voice = OnboardingFlow.walked(to: .voice)
    #expect(!apply(&voice, .skip, noConsent) && voice.step == .voice)
}

@Test func allowedPermissionsAreNotAskedAgain() {
    var f = OnboardingFlow(step: .share)
    #expect(apply(&f, .next, allowed) && f.step == .voice)  // passed over, counted as shown
    #expect(f.seen.contains(.permissions))
    #expect(apply(&f, .next, allowed) && f.step == .practice)
    #expect(f.canFinish(consent))  // even if one is revoked later, the page did its job
    // Back still reaches it, to look.
    #expect(apply(&f, .back, allowed) && apply(&f, .back, allowed) && f.step == .permissions)
    // Without consent, allowed permissions change nothing at the disclosure.
    var g = OnboardingFlow(step: .share)
    #expect(!apply(&g, .next, OnboardingFlow.Facts(consentCovered: false, permissionsGranted: true)))
}

@Test func walkedFlowPassesEveryGate() {
    let f = OnboardingFlow.walked(to: .practice)
    #expect(f.step == .practice)
    #expect(f.seen == Set(OnboardingStep.allCases))
    #expect(f.canFinish(consent))
}

@Test func finishingNeedsConsentAndThePermissionsPage() {
    // Opened straight at the last page (screenshots), it cannot finish: no gate was shown.
    var direct = OnboardingFlow(step: .practice)
    #expect(!direct.canFinish(consent))
    #expect(!apply(&direct, .next, consent))
    #expect(!apply(&direct, .skip, consent))
    #expect(!direct.finished)

    var f = OnboardingFlow()
    while f.step != .practice { #expect(apply(&f, .next, consent)) }
    #expect(f.canFinish(consent))
    #expect(!f.canFinish(noConsent))  // the model changed to a new company: ask again first
    #expect(!apply(&f, .next, noConsent))
    #expect(apply(&f, .next, consent) && f.finished)
    #expect(!apply(&f, .back, consent))
}

@Test func changingTheAgentAfterConsentBlocksSendingUntilAskedAgain() {
    var f = OnboardingFlow()
    while f.step != .practice { #expect(apply(&f, .next, consent)) }
    #expect(f.maySend(consent))
    while f.step != .agent { #expect(apply(&f, .back, consent)) }
    #expect(f.canEnter(.practice, consent))
    #expect(!f.canEnter(.practice, noConsent))
    #expect(!f.canEnter(.voice, noConsent))
    #expect(apply(&f, .skip, noConsent) && f.step == .share)
    #expect(!apply(&f, .next, noConsent))
    #expect(!f.maySend(noConsent))
    #expect(apply(&f, .next, consent))
    #expect(f.step == .permissions)
    #expect(!apply(&f, .skip, consent))
    while f.step != .practice { #expect(apply(&f, .next, consent)) }
    #expect(f.maySend(consent))
}

@Test func backGoesToEveryEarlierPage() {
    var f = OnboardingFlow()
    #expect(!f.canGoBack)
    #expect(!apply(&f, .back, consent))
    for _ in 0..<2 { #expect(apply(&f, .next, consent)) }
    #expect(f.step == .permissions)
    #expect(apply(&f, .back, consent) && f.step == .share)
    #expect(apply(&f, .back, consent) && f.step == .agent)
    #expect(f.canSkip)
}

@Test func aRelaunchResumesWhereTheFirstRunLeftOff() {
    // macOS asked to quit and reopen after Screen Recording: back on Permissions.
    let back = OnboardingFlow.resume(saved: "permissions", consent)
    #expect(back.step == .permissions)
    #expect(back.seen.isSuperset(of: [.agent, .share, .permissions]))
    #expect(back.maySend(consent))
    // Everything allowed by then: on to Voice, nothing asked again.
    #expect(OnboardingFlow.resume(saved: "permissions", allowed).step == .voice)
    #expect(OnboardingFlow.resume(saved: "voice", consent).step == .voice)
    #expect(OnboardingFlow.resume(saved: "practice", consent).canFinish(consent))
    // The consent no longer covers everyone (or was never given): the disclosure first.
    #expect(OnboardingFlow.resume(saved: "voice", noConsent).step == .share)
    // Nothing saved, or an unknown word from an older version: the start.
    #expect(OnboardingFlow.resume(saved: nil, consent).step == .agent)
    #expect(OnboardingFlow.resume(saved: "firstTry", consent).step == .agent)
}

@Test func permissionsFoldAllowedAndOpenTheFirstMissing() {
    #expect(PermissionFocus.rows([false, false, false]) == [.current, .waiting, .waiting])
    #expect(PermissionFocus.rows([true, false, false]) == [.done, .current, .waiting])
    #expect(PermissionFocus.rows([true, false, true]) == [.done, .current, .done])
    #expect(PermissionFocus.rows([false, true, false]) == [.current, .done, .waiting])
    #expect(PermissionFocus.rows([true, true, false]) == [.done, .done, .current])  // e.g. microphone denied
    #expect(PermissionFocus.rows([true, true, true]) == [.done, .done, .done])
    // Every combination: at most one current, and it is the first missing one.
    for n in 0..<8 {
        let g = [n & 1 != 0, n & 2 != 0, n & 4 != 0]
        let rows = PermissionFocus.rows(g)
        #expect(rows.filter { $0 == .current }.count == (g.contains(false) ? 1 : 0))
        #expect(rows.firstIndex(of: .current) == g.firstIndex(of: false))
        #expect(zip(g, rows).allSatisfy { $0 == ($1 == .done) })
    }
}
