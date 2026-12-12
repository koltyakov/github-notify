import Foundation
import XCTest
@testable import GitHubNotifyCore

final class NotificationSummaryTests: XCTestCase {
    private func notifications(_ repositories: [String]) throws -> [GitHubNotification] {
        let objects = repositories.enumerated().map { index, repo in
            ["id": String(index), "repository": ["full_name": repo]] as [String: Any]
        }
        return try JSONDecoder().decode([GitHubNotification].self, from: JSONSerialization.data(withJSONObject: objects))
    }

    func testEmptySummary() {
        let summary = NotificationSummary(notifications: [], settings: Settings())
        XCTAssertEqual(summary.title, "0")
        XCTAssertEqual(summary.tooltip, "No unread notifications")
    }

    func testCountersAndSortedTooltipMatchOriginalBehavior() throws {
        var settings = Settings()
        settings.favoriteRepos = ["^org/", "org/favorite"]
        let summary = NotificationSummary(
            notifications: try notifications(["zzz/repo", "org/favorite", "org/favorite"]), settings: settings
        )
        XCTAssertEqual(summary.count, 3)
        XCTAssertEqual(summary.favoriteCount, 2)
        XCTAssertEqual(summary.title, "[2]/3/2")
        XCTAssertEqual(summary.tooltip, "org/favorite (2)\nzzz/repo (1)")
    }

    func testFavoriteFilterOnlyExposesFavoriteRepositoriesForMarkingRead() throws {
        var settings = Settings()
        settings.favoriteRepos = ["^org/"]
        settings.filtersMode = .favorite
        let summary = NotificationSummary(
            notifications: try notifications(["org/one", "org/one", "other/two"]), settings: settings
        )
        XCTAssertEqual(summary.visibleRepositories, ["org/one": 2])
        XCTAssertEqual(summary.visibleNotifications.map(\.repository.fullName), ["org/one", "org/one"])
        XCTAssertEqual(summary.title, "2")
        XCTAssertEqual(summary.tooltip, "org/one (2)")
    }

    func testEmptyAndInvalidPatternsDoNotMatchEveryRepository() throws {
        var settings = Settings()
        settings.favoriteRepos = ["", "["]
        settings.filtersMode = .favorite
        let summary = NotificationSummary(notifications: try notifications(["org/one"]), settings: settings)
        XCTAssertEqual(summary.count, 0)
        XCTAssertEqual(summary.title, "0")
    }

    func testLiteralFavoriteOnlySelectsThatRepositoryForBulkRead() throws {
        var settings = Settings()
        settings.filtersMode = .favorite
        settings.favoriteRepos = ["org/api.v1"]
        let threads = try notifications(["Org/api.v1", "org/api.v1-old", "otherorg/api.v1", "org/apiXv1"])
        let summary = NotificationSummary(notifications: threads, settings: settings)
        XCTAssertEqual(summary.visibleNotifications.map(\.repository.fullName), ["Org/api.v1"])
        XCTAssertEqual(summary.visibleRepositories, ["Org/api.v1": 1])
    }

    func testSavedRegexAndGlobPreferencesRemainDistinctFromLiteralNames() throws {
        let json = #"{"filtersMode":"favorite","favoriteRepos":["^foo/(one|two)$","bar/repo.*","baz/api.v*","regex:org/api.v1"]}"#
        let settings = try JSONDecoder().decode(Settings.self, from: Data(json.utf8))
        try settings.validate()
        let threads = try notifications(["foo/one", "foo/ones", "bar/repository", "baz/api.v2", "baz/apiXv2", "org/apiXv1"])
        let summary = NotificationSummary(notifications: threads, settings: settings)
        XCTAssertEqual(summary.visibleNotifications.map(\.repository.fullName), [
            "foo/one", "bar/repository", "baz/api.v2", "org/apiXv1",
        ])
    }

    func testWildcardFavoritesMatchOwnersAndRepositoryPrefixes() throws {
        var settings = Settings()
        settings.favoriteRepos = ["owner/*", "org/project-*"]
        settings.filtersMode = .favorite
        let summary = NotificationSummary(
            notifications: try notifications([
                "owner/repo", "owner/another", "org/project-app", "org/project-app",
                "org/project-", "org/project", "org/other", "other/project-app",
                "notowner/repo", "other/owner/repo", "org/projec-app",
            ]), settings: settings
        )
        XCTAssertEqual(summary.visibleRepositories, [
            "owner/repo": 1, "owner/another": 1,
            "org/project-app": 2, "org/project-": 1,
        ])
        XCTAssertEqual(summary.favoriteCount, 5)
    }

    func testWildcardFavoritesEscapeDotsAndMatchTheWholeName() throws {
        var settings = Settings()
        settings.favoriteRepos = ["owner/repo.v*-docs"]
        settings.filtersMode = .favorite
        let summary = NotificationSummary(
            notifications: try notifications([
                "owner/repo.v1-docs", "owner/repoXv1-docs", "owner/repo.v1-docs-extra",
            ]), settings: settings
        )
        XCTAssertEqual(summary.visibleRepositories, ["owner/repo.v1-docs": 1])
    }

    func testExplicitRegularExpressionsKeepTheirMeaning() throws {
        var settings = Settings()
        settings.favoriteRepos = ["^owner/project-*", "other/repo.*", "^org/(one|two)$"]
        settings.filtersMode = .favorite
        let summary = NotificationSummary(
            notifications: try notifications([
                "owner/project", "owner/project---", "other/repository", "org/one", "org/two", "org/three",
            ]), settings: settings
        )
        XCTAssertEqual(summary.visibleRepositories, [
            "owner/project": 1, "owner/project---": 1, "other/repository": 1, "org/one": 1, "org/two": 1,
        ])
    }

    func testAllFavoritesTitle() throws {
        var settings = Settings()
        settings.favoriteRepos = ["^org/"]
        let summary = NotificationSummary(notifications: try notifications(["org/a", "org/b"]), settings: settings)
        XCTAssertEqual(summary.title, "[2]/2")
    }

    func testOwnedModeFiltersCountsTooltipsAndMarkReadTargets() throws {
        var settings = Settings()
        settings.filtersMode = .owned
        settings.favoriteRepos = ["^other/"]
        let summary = NotificationSummary(
            notifications: try notifications(["Owner/one", "Owner/one", "owner/two", "other/favorite", "owner-extra/three"]),
            settings: settings, accountLogin: "owner"
        )
        XCTAssertEqual(summary.visibleRepositories, ["Owner/one": 2, "owner/two": 1])
        XCTAssertEqual(summary.visibleNotifications.map(\.repository.fullName), ["Owner/one", "Owner/one", "owner/two"])
        XCTAssertEqual(summary.count, 3)
        XCTAssertEqual(summary.favoriteCount, 0)
        XCTAssertEqual(summary.title, "3/2")
        XCTAssertEqual(summary.tooltip, "Owner/one (2)\nowner/two (1)")
    }

    func testOwnedModeFailsClosedUntilAccountIsKnown() throws {
        var settings = Settings()
        settings.filtersMode = .owned
        let summary = NotificationSummary(notifications: try notifications(["owner/repo", "other/repo"]), settings: settings)
        XCTAssertEqual(summary.count, 0)
        XCTAssertTrue(summary.visibleRepositories.isEmpty)
        XCTAssertTrue(summary.visibleNotifications.isEmpty)
    }

    func testActivityAndGitHubThreadsShareCountsAndFiltersButRemainSeparateSources() throws {
        let events = ["owner/one", "owner/local", "other/three"].map { repository in
            RepositoryToast(
                id: repository, repository: repository, title: "CI pipeline failed", body: "Build on main",
                url: URL(string: "https://github.com/\(repository)/actions")!
            )
        }
        let threads = try notifications(["owner/one", "other/two"])
        var settings = Settings()
        settings.favoriteRepos = ["owner/*"]
        let all = NotificationSummary(notifications: threads, activity: events, settings: settings)
        XCTAssertEqual(all.count, 5)
        XCTAssertEqual(all.favoriteCount, 3)
        XCTAssertEqual(all.title, "[3]/5/4")
        XCTAssertEqual(all.visibleActivity, events)
        XCTAssertEqual(all.visibleNotifications, threads)
        XCTAssertEqual(all.tooltip, "other/three (1)\nother/two (1)\nowner/local (1)\nowner/one (2)")

        for mode in [FilterMode.favorite, .owned] {
            settings.filtersMode = mode
            let summary = NotificationSummary(
                notifications: threads, activity: events, settings: settings, accountLogin: "owner"
            )
            XCTAssertEqual(summary.count, 3)
            XCTAssertEqual(summary.visibleRepositories, ["owner/one": 2, "owner/local": 1])
            XCTAssertEqual(summary.visibleNotifications.map(\.repository.fullName), ["owner/one"])
            XCTAssertEqual(summary.visibleActivity.map(\.repository), ["owner/one", "owner/local"])
        }
        let unknownAccount = NotificationSummary(notifications: [], activity: events, settings: settings)
        XCTAssertEqual(unknownAccount.count, 0)
        XCTAssertTrue(unknownAccount.visibleActivity.isEmpty)
    }
}
