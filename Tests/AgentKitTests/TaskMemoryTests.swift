import Foundation
import Testing
@testable import AgentKit

/// What a finished task teaches about the user's own pages (17 Dec: Live opened the portfolio from LinkedIn, and the
/// next "open my portfolio" still didn't know where it was).
struct TaskMemoryTests {
    let tabs = """
        Tabs in Google Chrome:
        1. Shubham Agrawal | LinkedIn — https://www.linkedin.com/in/shubham-agrawal-950078170/
        2. Shubham Agrawal | Software Engineer — https://shubhamsweb.netlify.app/  (current)
        In another window:
        - Murmur: free voice typing & AI meeting notes — https://usemurmur.live/
        """

    @Test func theBrowsersTabsAreRead() {
        let pages = TaskMemory.pages(fromTabList: tabs)
        #expect(pages.count == 3)
        #expect(pages[0] == .init(title: "Shubham Agrawal | LinkedIn", url: "https://www.linkedin.com/in/shubham-agrawal-950078170/"))
        #expect(pages[1].url == "https://shubhamsweb.netlify.app/")
    }

    @Test func thePortfolioFoundOnLinkedInIsLearned() {
        let before = [TaskMemory.Page(title: "Murmur", url: "https://usemurmur.live/")]
        let learned = TaskMemory.learned(said: "You open my LinkedIn profile and get the portfolio link from there.",
                                         before: before, after: TaskMemory.pages(fromTabList: tabs))
        #expect(learned.contains(.init(subject: "my linkedin profile",
                                       fact: "The user's LinkedIn profile: https://www.linkedin.com/in/shubham-agrawal-950078170")))
        #expect(learned.contains(.init(subject: "my portfolio", fact: "The user's portfolio: https://shubhamsweb.netlify.app/")))
        // As the Live model words it.
        let live = TaskMemory.learned(said: "Open the user's portfolio website", before: before,
                                      after: before + [.init(title: "Shubham98", url: "https://shubhamsweb.netlify.app/")])
        #expect(live == [.init(subject: "my portfolio", fact: "The user's portfolio: https://shubhamsweb.netlify.app/")])
    }

    @Test func onlyWhatsClearIsLearned() {
        // Someone else's site, nothing new, no "my", a feed instead of a profile, two candidates.
        #expect(TaskMemory.learned(said: "open the Stripe website from my email", before: [],
                                   after: [.init(title: "Stripe", url: "https://stripe.com/in")]).isEmpty)
        let open = TaskMemory.pages(fromTabList: tabs)
        #expect(TaskMemory.learned(said: "open my portfolio", before: open, after: open).isEmpty)
        #expect(TaskMemory.learned(said: "search portfolio examples", before: [],
                                   after: [.init(title: "x", url: "https://dribbble.com/tags/portfolio")]).isEmpty)
        #expect(TaskMemory.learned(said: "open my linkedin", before: [],
                                   after: [.init(title: "Feed", url: "https://www.linkedin.com/feed/")]).isEmpty)
        #expect(TaskMemory.learned(said: "open my portfolio and my blog", before: [],
                                   after: [.init(title: "a", url: "https://a.dev"), .init(title: "b", url: "https://b.dev")]).isEmpty)
        #expect(TaskMemory.learned(said: "open my github", before: [],
                                   after: [.init(title: "gh", url: "https://github.com/shubhamsWEB?tab=repositories")])
                == [.init(subject: "my github", fact: "The user's GitHub: https://github.com/shubhamsWEB")])
    }
}
