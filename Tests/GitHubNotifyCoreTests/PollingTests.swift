import Foundation
import XCTest
import os
@testable import GitHubNotifyCore

@MainActor
final class PollingTests: XCTestCase {
    private let owner = GitHubAccount(id: 1, login: "owner")
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    func testNotModifiedPagesKeepPaginationAndUseFreshHeaders() async throws {
        let transport = MockTransport([
            .init(headers: ["ETag": "a", "X-Poll-Interval": "80", "Link": "<https://api.github.com/notifications?page=2>; rel=\"next\""],
                  body: #"[{"id":"1","repository":{"full_name":"owner/a"}}]"#),
            .init(headers: ["ETag": "b"], body: #"[{"id":"2","repository":{"full_name":"owner/b"}}]"#),
            .init(status: 304, body: ""),
            .init(status: 304, headers: ["ETag": "c", "X-Poll-Interval": "120"], body: ""),
            .init(status: 304, body: ""),
            .init(headers: ["ETag": "d"], body: "[]"),
        ])
        let client = GitHubClient(transport: transport)
        let first = try await client.notifications(token: "test")
        let second = try await client.notifications(token: "test")
        let third = try await client.notifications(token: "test")
        XCTAssertEqual(second.notifications, first.notifications)
        XCTAssertEqual(second.pollInterval, 120)
        XCTAssertEqual(third.notifications.map(\.id), ["1"])
        XCTAssertEqual(third.pollInterval, 80)
        let requests = await transport.requests
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "If-None-Match") }, [nil, nil, "a", "b", "a", "c"])
    }

    func testValidatorsNeverCrossCredentialsOrApplyToWrites() async throws {
        let transport = MockTransport([
            .init(headers: ["ETag": "private"], body: #"[{"id":"1","repository":{"full_name":"owner/private"}}]"#),
            .init(status: 205), .init(status: 304),
        ])
        let client = GitHubClient(transport: transport)
        _ = try await client.notifications(token: "alice")
        try await client.markRead(notificationID: "1", token: "alice")
        do {
            _ = try await client.notifications(token: "bob")
            XCTFail("A 304 without a matching cached response must fail")
        } catch GitHubError.invalidResponse {}
        let requests = await transport.requests
        XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "If-None-Match") == nil })
    }

    func testRevalidationReusesBothRepositoryAndStargazerData() async throws {
        let transport = MockTransport([
            .init(headers: ["ETag": "repos"], body: #"[{"id":1,"full_name":"owner/a","stargazers_count":1}]"#),
            .init(headers: ["ETag": "stars"], body: #"[{"id":2,"login":"alice"}]"#),
            .init(status: 304, body: ""), .init(status: 304, body: ""),
        ])
        let client = GitHubClient(transport: transport)
        var state = RepositoryActivityState(accountID: owner.id)
        for _ in 0..<2 {
            let result = try await client.repositoryActivity(
                token: "test", account: owner, issuesSince: nil, settings: Settings(), sources: [.stars]
            )
            XCTAssertEqual(result.stargazers["1"]?.map(\.login), ["alice"])
            XCTAssertTrue(state.alerts(for: result, settings: Settings()).isEmpty)
        }
        let requests = await transport.requests
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "If-None-Match") }, [nil, nil, "repos", "stars"])
    }

    func testOneMinuteTickSkipsBothHundredRepositorySweeps() async throws {
        let repos = (1...100).map { #"{"id":\#($0),"full_name":"owner/r\#($0)","stargazers_count":1}"# }
        let list = MockTransport.Reply(body: "[" + repos.joined(separator: ",") + "]")
        let ci = MockTransport.Reply(body: #"{"workflow_runs":[]}"#)
        let stars = MockTransport.Reply(body: #"[{"id":2,"login":"alice"}]"#)
        let transport = MockTransport(
            [list, .init()] + Array(repeating: ci, count: 100) + Array(repeating: stars, count: 100) + [list, .init()]
        )
        let client = GitHubClient(transport: transport)
        let settings = Settings()
        var schedule = ActivitySchedule(settings: settings)
        let initial = try await client.repositoryActivity(
            token: "test", account: owner, issuesSince: start, workflowFailuresSince: start, settings: settings,
            sources: schedule.due(at: start)
        )
        XCTAssertEqual(initial.requestCounts, [.activity: 2, .ci: 100, .stars: 100])
        let budget = await client.budget(token: "test")
        XCTAssertEqual(schedule.finish(initial, at: start, budget: budget), 60)
        let next = start.addingTimeInterval(60)
        XCTAssertEqual(schedule.due(at: next), [.activity])
        let ordinary = try await client.repositoryActivity(
            token: "test", account: owner, issuesSince: start, workflowFailuresSince: start, settings: settings,
            sources: schedule.due(at: next)
        )
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 204)
        XCTAssertEqual(requests.suffix(2).map { $0.url?.path }, ["/user/repos", "/issues"])
        XCTAssertEqual(ordinary.requestCounts, [.activity: 2])
        XCTAssertEqual(schedule.due(at: start.addingTimeInterval(300)), [.ci, .activity])
        XCTAssertEqual(schedule.due(at: start.addingTimeInterval(600)), PollSource.repository)
    }

    func testStaggeredChecksLeaveUnpolledBaselinesUntouched() throws {
        var state = RepositoryActivityState(accountID: owner.id)
        let initial = RepositoryActivitySnapshot(
            account: owner, repositories: [OwnedRepository(id: 1, fullName: "owner/a", stargazersCount: 1, forksCount: 1)],
            issues: [], stargazers: ["1": [owner]], checkedAt: start, pollInterval: 60
        )
        _ = state.alerts(for: initial, settings: Settings())
        let ciOnly = RepositoryActivitySnapshot(
            account: owner, repositories: [], issues: [], checkedAt: start.addingTimeInterval(300),
            pollInterval: 60, sources: [.ci]
        )
        _ = state.alerts(for: ciOnly, settings: Settings())
        XCTAssertEqual(state.issuesCheckedAt, start)
        XCTAssertEqual(state.commentsCheckedAt, start)
        XCTAssertEqual(state.pullRequestsCheckedAt, start)
        XCTAssertEqual(state.pullRequestCommentsCheckedAt, start)
        XCTAssertEqual(state.stargazers?["1"]?.first?.id, 1)
        let next = RepositoryActivitySnapshot(
            account: owner, repositories: [OwnedRepository(id: 1, fullName: "owner/a", stargazersCount: 0, forksCount: 2)],
            issues: [], stargazers: ["1": []], checkedAt: start.addingTimeInterval(600),
            pollInterval: 60, sources: [.activity, .stars]
        )
        XCTAssertEqual(state.alerts(for: next, settings: Settings()).map(\.title), ["Star removed", "New fork"])
        XCTAssertEqual(state.workflowFailuresCheckedAt, ciOnly.checkedAt)
    }

    func testQuotaSpreadsChecksByRequestCostAndRespectsSlowerIntervals() async throws {
        let now = start
        let transport = MockTransport([.init(headers: ["X-RateLimit-Remaining": "500", "X-RateLimit-Reset": "1700003600"])])
        let client = GitHubClient(transport: transport, clock: PollClock(now: { now }))
        _ = try await client.notifications(token: "test")
        let budget = await client.budget(token: "test")
        var settings = Settings()
        XCTAssertEqual(budget.delay(for: .notifications, settings: settings, hint: 0), 48)
        XCTAssertEqual(budget.delay(for: .notifications, settings: settings, hint: 90), 90)
        XCTAssertEqual(budget.delay(for: .ci, settings: settings, hint: 0, requests: 100), 1800)
        XCTAssertEqual(budget.delay(for: .stars, settings: settings, hint: 0, requests: 100), 3600)
        settings.updateFrequency = "2h"
        XCTAssertEqual(budget.delay(for: .ci, settings: settings, hint: 0), 7200)
    }

    func testIndependentUserIntervalsAndDisabledSources() {
        let budget = PollBudget(retryAfter: 0, remaining: nil, resetIn: 0)
        var settings = Settings()
        settings.ciPollMinutes = 2
        settings.starPollMinutes = 30
        XCTAssertEqual(budget.delay(for: .notifications, settings: settings, hint: 0), 30)
        XCTAssertEqual(budget.delay(for: .activity, settings: settings, hint: 0), 60)
        XCTAssertEqual(budget.delay(for: .ci, settings: settings, hint: 0), 120)
        XCTAssertEqual(budget.delay(for: .stars, settings: settings, hint: 0), 1800)
        settings.notifyWorkflowFailures = false
        XCTAssertEqual(ActivitySchedule(settings: settings).due(at: start), [.activity, .stars])
    }

    func testLowRemainingQuotaDefersExpensiveSweepsWithoutAdvancingCheckpoints() async throws {
        let now = start
        let transport = MockTransport([
            .init(headers: ["X-RateLimit-Remaining": "2", "X-RateLimit-Reset": "1700000900"],
                  body: #"[{"id":1,"full_name":"owner/a","stargazers_count":250},{"id":2,"full_name":"owner/b","stargazers_count":0}]"#),
        ])
        let client = GitHubClient(transport: transport, clock: PollClock(now: { now }))
        let settings = Settings()
        var state = RepositoryActivityState(accountID: owner.id)
        let baseline = RepositoryActivitySnapshot(
            account: owner, repositories: [OwnedRepository(id: 1, fullName: "owner/a", stargazersCount: 1)],
            issues: [], stargazers: ["1": [owner]], checkedAt: now.addingTimeInterval(-60), pollInterval: 60
        )
        _ = state.alerts(for: baseline, settings: settings)
        let result = try await client.repositoryActivity(
            token: "test", account: owner, issuesSince: nil,
            workflowFailuresSince: state.workflowFailuresCheckedAt, settings: settings
        )
        let requests = await transport.requests
        XCTAssertEqual(requests.map { $0.url?.path }, ["/user/repos"])
        XCTAssertEqual(result.deferredSources, [.ci, .stars])
        XCTAssertTrue(state.alerts(for: result, settings: settings).isEmpty)
        XCTAssertEqual(state.workflowFailuresCheckedAt, baseline.checkedAt)
        XCTAssertEqual(state.stargazers?["1"]?.first?.id, 1)
        var schedule = ActivitySchedule(settings: settings)
        let budget = await client.budget(token: "test")
        XCTAssertEqual(schedule.finish(result, at: now, budget: budget), 900)
        XCTAssertEqual(schedule.due(at: now.addingTimeInterval(900)), PollSource.repository)
    }

    func testRateLimitFromActivityBlocksAllRequestsUntilResetForThatTokenOnly() async throws {
        let time = OSAllocatedUnfairLock(initialState: start)
        let transport = MockTransport([
            .init(body: #"[{"id":1,"full_name":"owner/repo","stargazers_count":1}]"#),
            .init(status: 403, headers: ["Retry-After": "30", "X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1700000120"]),
            .init(), .init(),
        ])
        let client = GitHubClient(transport: transport, clock: PollClock(now: { time.withLock { $0 } }))
        let result = try await client.repositoryActivity(
            token: "test", account: owner, issuesSince: nil, workflowFailuresSince: start, settings: Settings()
        )
        XCTAssertEqual(result.workflowFailureErrors.count, 1)
        XCTAssertEqual(result.pollInterval, 120)
        let otherPoller = client
        time.withLock { $0.addTimeInterval(40) }
        do {
            _ = try await otherPoller.notifications(token: "test")
            XCTFail("Notification poll bypassed shared limit")
        } catch let error as GitHubError { XCTAssertEqual(error.retryAfter, 80) }
        do {
            try await client.markRead(notificationID: "1", token: "test")
            XCTFail("Write bypassed shared limit")
        } catch let error as GitHubError { XCTAssertEqual(error.retryAfter, 80) }
        _ = try await client.notifications(token: "other")
        time.withLock { $0.addTimeInterval(80) }
        _ = try await client.notifications(token: "test")
        let requests = await transport.requests
        XCTAssertEqual(requests.map { $0.url?.path }, ["/user/repos", "/repos/owner/repo/actions/runs", "/notifications", "/notifications"])
    }

    func testSuccessfulLastRequestAndHeaderless429AlsoGateOtherPollers() async throws {
        let now = start
        for reply in [
            MockTransport.Reply(headers: ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1700000060"]),
            .init(status: 429),
        ] {
            let transport = MockTransport([reply])
            let client = GitHubClient(transport: transport, clock: PollClock(now: { now }))
            _ = try? await client.notifications(token: "test")
            do {
                _ = try await client.account(token: "test")
                XCTFail("Expected the local rate-limit gate to reject the request")
            } catch let error as GitHubError { XCTAssertEqual(error.retryAfter, 60) }
            let requests = await transport.requests
            XCTAssertEqual(requests.count, 1)
        }
    }
}
