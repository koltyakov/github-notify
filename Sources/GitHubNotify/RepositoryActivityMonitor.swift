import Foundation
import GitHubNotifyCore
import os

@MainActor
final class RepositoryActivityMonitor {
    private let store: RepositoryActivityStore
    private let notifications = NativeNotifications()
    private let logger = Logger(subsystem: "com.koltyakov.github-notify", category: "RepositoryActivity")
    private(set) var task: Task<Void, Never>?
    private var verifiedToken: String?
    private(set) var account: GitHubAccount?
    private(set) var accountError: (any Error)?
    private(set) var state: RepositoryActivityState?
    private var pendingBannerOpens = Set<String>()
    var onChange: ((RepositoryActivityState?) -> Void)?

    init(store: RepositoryActivityStore = RepositoryActivityStore()) {
        self.store = store
        notifications.onOpen = { [weak self] id in self?.openedBanner(id) }
    }

    func openedBanner(_ id: String) {
        // A banner can launch the app before /user has returned. Don't read the cache early.
        guard account != nil else {
            pendingBannerOpens.insert(id)
            return
        }
        do { try dismiss([id]) }
        catch { logger.error("Activity dismissal failed: \(error.localizedDescription, privacy: .public)") }
    }

    func restore(for account: GitHubAccount, settings: Settings = Settings()) throws {
        self.account = account
        accountError = nil
        state = nil
        defer {
            pendingBannerOpens.removeAll()
            onChange?(state)
        }
        guard var saved = try store.load() else { return }
        var remove = pendingBannerOpens
        if saved.accountID != account.id {
            remove = Set(saved.unreadEvents.map(\.id))
            saved = RepositoryActivityState(accountID: account.id)
        } else if !pendingBannerOpens.isEmpty {
            saved.dismiss(pendingBannerOpens)
        }
        saved.configure(settings)
        try store.save(saved)
        state = saved
        notifications.removeDelivered(matching: remove)
    }

    @discardableResult
    func receive(_ snapshot: RepositoryActivitySnapshot, settings: Settings) throws -> [RepositoryToast] {
        var updated = state ?? RepositoryActivityState(accountID: snapshot.account.id)
        if updated.accountID != snapshot.account.id { updated = RepositoryActivityState(accountID: snapshot.account.id) }
        let alerts = updated.alerts(for: snapshot, settings: settings)
        // Commit unread events and checkpoints together, before submitting banners.
        try store.save(updated)
        account = snapshot.account
        state = updated
        onChange?(state)
        return alerts
    }

    func dismiss(_ ids: Set<String>) throws {
        guard !ids.isEmpty, var updated = state else { return }
        updated.dismiss(ids)
        try store.save(updated)
        state = updated
        onChange?(state)
        notifications.removeDelivered(matching: ids)
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    func start(token: String, settings: Settings, client: GitHubClient) {
        stop()
        // Never publish another credential's cache, even for one render during verification.
        if token.isEmpty || verifiedToken != token {
            verifiedToken = nil
            account = nil
            accountError = nil
            state = nil
            onChange?(nil)
        }
        guard !token.isEmpty else { return }
        task = Task { [weak self] in
            guard let self else { return }
            do {
                // The cache and "My repositories" need identity even with every alert disabled.
                let account = try await self.verify(token: token, client: client)
                try Task.checkCancellation()
                self.verifiedToken = token
                try self.restore(for: account, settings: settings)
                guard settings.hasRepositoryAlerts else { return }
                // Denied banner permission must not prevent the local unread feed.
                var bannersAllowed = false
                do {
                    try await self.notifications.authorize()
                    bannersAllowed = true
                }
                catch { self.logger.error("Repository banners unavailable: \(error.localizedDescription, privacy: .public)") }
                try Task.checkCancellation()
                var schedule = ActivitySchedule(settings: settings)
                while !Task.isCancelled {
                    var delay = max(60, settings.pollInterval)
                    do {
                        let baseline = self.state
                        let snapshot = try await client.repositoryActivity(
                            token: token, account: account,
                            issuesSince: baseline?.issuesCheckedAt,
                            commentsSince: baseline?.commentsCheckedAt,
                            pullRequestsSince: baseline?.pullRequestsCheckedAt,
                            pullRequestCommentsSince: baseline?.pullRequestCommentsCheckedAt,
                            workflowFailuresSince: baseline?.workflowFailuresCheckedAt,
                            settings: settings, sources: schedule.due(at: client.clock.now())
                        )
                        try Task.checkCancellation()
                        for error in snapshot.workflowFailureErrors {
                            self.logger.error("CI alert check failed: \(error, privacy: .public)")
                        }
                        for error in snapshot.stargazerErrors {
                            self.logger.error("Stargazer check failed: \(error, privacy: .public)")
                        }
                        let alerts = try self.receive(snapshot, settings: settings)
                        for alert in alerts where bannersAllowed {
                            try Task.checkCancellation()
                            do { try await self.notifications.show(alert) }
                            catch { self.logger.error("Repository banner failed: \(error.localizedDescription, privacy: .public)") }
                        }
                        let budget = await client.budget(token: token)
                        delay = schedule.finish(snapshot, at: client.clock.now(), budget: budget)
                    } catch is CancellationError { return }
                    catch {
                        guard !Task.isCancelled else { return }
                        self.logger.error("Repository alert check failed: \(error.localizedDescription, privacy: .public)")
                        if let error = error as? GitHubError {
                            if error.isUnauthorized { return }
                            delay = max(delay, error.retryAfter ?? 60)
                        }
                    }
                    try await client.clock.sleep(delay)
                }
            } catch is CancellationError { return }
            catch {
                guard !Task.isCancelled else { return }
                self.logger.error("Repository alerts could not start: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func verify(token: String, client: GitHubClient) async throws -> GitHubAccount {
        while true {
            do {
                return try await client.account(token: token)
            } catch {
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                accountError = error
                let failure = error as? GitHubError
                if failure?.isUnauthorized == true {
                    account = nil
                    verifiedToken = nil
                    state = nil
                }
                onChange?(state)
                if failure?.isUnauthorized == true { throw error }
                try await client.clock.sleep(max(60, failure?.retryAfter ?? 0))
            }
        }
    }
}
