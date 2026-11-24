import Foundation

/// When a screen's list last answered, so showing the screen again does not ask
/// for it again.
///
/// SwiftUI restarts a view's `.task` every time the view appears: each return
/// to the chat list from a chat, and each hop between tabs, re-ran the tab's
/// whole load — 3 requests for Conversas, 1 for Notas, 5 or more for Workspace
/// (measured through a recording proxy, 1.17). An appearance inside `maxAge` of
/// the last answer is now free. Explicit reloads — pull to refresh, a save, an
/// editor closing — do not go through this and always ask.
struct Freshness {
    /// Long enough to cover going into a chat and back, or a look at another tab;
    /// short enough that something changed on the web shows up on the next visit.
    static let maxAge: TimeInterval = 60

    private(set) var answeredAt: Date?

    func isFresh(at now: Date) -> Bool {
        guard let answeredAt else { return false }
        let age = now.timeIntervalSince(answeredAt)
        return age >= 0 && age < Self.maxAge
    }

    /// Only an answer counts: a load that failed leaves the list stale, so the
    /// next appearance tries again.
    mutating func answered(at now: Date) { answeredAt = now }
}

/// How long an open chat waits between two looks at the server's copy.
///
/// Each look is the whole chat (`GET /api/v1/chats/{id}`); the server has no
/// "changed since". Quick at first and while something is changing — a reply
/// streaming in on the web — then twice as long after each look that found
/// nothing new, up to `slowest`.
struct RemotePace {
    static let quickest: TimeInterval = 15
    static let slowest: TimeInterval = 120

    private(set) var interval: TimeInterval = quickest

    mutating func record(changed: Bool) {
        interval = changed ? Self.quickest : min(interval * 2, Self.slowest)
    }
}
