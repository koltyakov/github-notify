import Foundation

public struct PollClock: Sendable {
    public let now: @Sendable () -> Date
    public let sleep: @Sendable (TimeInterval) async throws -> Void

    public init(
        now: @escaping @Sendable () -> Date = { Date() },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = {
            try await Task.sleep(for: .seconds(min(max(0, $0), 86400)))
        }
    ) {
        self.now = now
        self.sleep = sleep
    }
}

public enum PollSource: Sendable {
    case notifications, activity, ci, stars

    public static let repository: Set<Self> = [.activity, .ci, .stars]

    // Keep routine notifications responsive even for accounts with many repositories.
    // Leave 10% of the hourly quota for manual operations and other clients.
    fileprivate func policy(_ settings: Settings) -> (minimum: TimeInterval, share: Double) {
        switch self {
        case .notifications: (10, 0.15)
        case .activity: (60, 0.15)
        case .ci: (TimeInterval(min(max(settings.ciPollMinutes, 1), 1440)) * 60, 0.40)
        case .stars: (TimeInterval(min(max(settings.starPollMinutes, 1), 1440)) * 60, 0.20)
        }
    }
}

public struct PollBudget: Sendable {
    public let retryAfter: TimeInterval
    let remaining: Int?
    let resetIn: TimeInterval

    // Don't start a repository sweep that would consume the rest of the window.
    func shouldDefer(requests: Int) -> Bool {
        guard requests > 0, let remaining, resetIn > 0 else { return false }
        return Double(requests) > Double(remaining) * 0.9
    }

    public func delay(for source: PollSource, settings: Settings, hint: TimeInterval, requests: Int = 1) -> TimeInterval {
        let policy = source.policy(settings)
        var delay = max(policy.minimum, settings.pollInterval, hint, retryAfter)
        if let remaining, remaining > 0, resetIn > 0 {
            // Budget for a full sweep even if GitHub didn't charge for this round's 304s.
            let spacing = resetIn * Double(requests) / (Double(remaining) * policy.share)
            delay = max(delay, min(resetIn, spacing.rounded(.up)))
        }
        return delay
    }
}

public struct ActivitySchedule: Sendable {
    private let settings: Settings
    private var next: [PollSource: Date] = [:]

    public init(settings: Settings) {
        self.settings = settings
        if settings.notifyForks || settings.notifyIssues || settings.notifyIssueComments
            || settings.notifyPullRequests || settings.notifyPullRequestComments {
            next[.activity] = .distantPast
        }
        if settings.notifyStars { next[.stars] = .distantPast }
        if settings.notifyWorkflowFailures { next[.ci] = .distantPast }
    }

    public func due(at now: Date) -> Set<PollSource> {
        Set(next.compactMap { $0.value <= now ? $0.key : nil })
    }

    public mutating func finish(_ snapshot: RepositoryActivitySnapshot, at now: Date, budget: PollBudget) -> TimeInterval {
        for source in snapshot.sources.union(snapshot.deferredSources) where next[source] != nil {
            let deferred = snapshot.deferredSources.contains(source) ? budget.resetIn : 0
            let delay = budget.delay(
                for: source, settings: settings, hint: max(snapshot.pollInterval, deferred),
                requests: snapshot.requestCounts[source] ?? 1
            )
            next[source] = now.addingTimeInterval(delay)
        }
        return max(budget.retryAfter, next.values.min()?.timeIntervalSince(now) ?? 60)
    }
}
