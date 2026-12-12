import Foundation

public protocol HTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionTransport: HTTPTransport {
    private let session: URLSession

    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        // Do not follow redirects with a personal access token.
        session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw GitHubError.invalidResponse }
        return (data, response)
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession, task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
            completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) { completionHandler(nil) }
    }
}

public struct NotificationSnapshot: Sendable {
    public let notifications: [GitHubNotification]
    public let checkedAt: Date
    public let pollInterval: TimeInterval
    public internal(set) var requestCount = 1
}

public enum GitHubError: LocalizedError, Sendable {
    case invalidResponse
    case invalidRepository
    case invalidNotificationID
    case http(status: Int, retryAfter: TimeInterval?)

    public var isUnauthorized: Bool {
        if case .http(status: 401, retryAfter: _) = self { return true }
        return false
    }

    public var retryAfter: TimeInterval? {
        if case .http(_, let interval) = self { return interval }
        return nil
    }

    public var errorDescription: String? {
        switch self {
        case .invalidResponse: return "GitHub returned an invalid response."
        case .invalidRepository: return "The repository name must be owner/repository."
        case .invalidNotificationID: return "The notification ID must contain only digits."
        case .http(let status, _):
            switch status {
            case 401: return "GitHub rejected the token. Enter a valid token in Settings."
            case 403: return "GitHub denied access. Check token permissions or wait for the rate limit to reset."
            case 429: return "GitHub's rate limit was reached. Checks will resume automatically."
            default: return "GitHub request failed with HTTP \(status)."
            }
        }
    }
}

public struct GitHubClient: Sendable {
    private let session: GitHubSession
    public let clock: PollClock
    private let baseURL = URL(string: "https://api.github.com")!

    public init(transport: any HTTPTransport = URLSessionTransport(), clock: PollClock = PollClock()) {
        self.clock = clock
        session = GitHubSession(transport: transport, clock: clock)
    }

    public func budget(token: String) async -> PollBudget { await session.budget(token: token) }

    public func notifications(token: String) async throws -> NotificationSnapshot {
        let checkedAt = clock.now()
        let result: Pages<GitHubNotification> = try await pages(path: "notifications", query: [], token: token)
        var seenIDs = Set<String>()
        return NotificationSnapshot(
            notifications: result.items.filter { seenIDs.insert($0.id).inserted },
            checkedAt: checkedAt, pollInterval: result.interval, requestCount: result.requests
        )
    }

    public func markRead(repository: String, through date: Date, token: String) async throws {
        let url = baseURL.appendingPathComponent(try repositoryPath(repository))
            .appendingPathComponent("notifications")
        var request = request(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let timestamp = ISO8601DateFormatter().string(from: date)
        request.httpBody = try JSONSerialization.data(withJSONObject: ["last_read_at": timestamp])
        _ = try await session.send(request, token: token)
    }

    public func markRead(notificationID: String, token: String) async throws {
        guard !notificationID.isEmpty, notificationID.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            throw GitHubError.invalidNotificationID
        }
        let url = baseURL.appendingPathComponent("notifications/threads/\(notificationID)")
        var request = request(url: url)
        request.httpMethod = "PATCH"
        _ = try await session.send(request, token: token)
    }

    public func account(token: String) async throws -> GitHubAccount {
        let (data, _) = try await session.send(request(url: baseURL.appendingPathComponent("user")), token: token)
        let account = try JSONDecoder().decode(GitHubAccount.self, from: data)
        guard account.id > 0, !account.login.isEmpty else { throw GitHubError.invalidResponse }
        return account
    }

    public func repositoryActivity(
        token: String, account: GitHubAccount, issuesSince: Date?, commentsSince: Date? = nil,
        pullRequestsSince: Date? = nil, pullRequestCommentsSince: Date? = nil,
        workflowFailuresSince: Date? = nil, settings: Settings,
        sources: Set<PollSource> = PollSource.repository
    ) async throws -> RepositoryActivitySnapshot {
        let checkedAt = clock.now()
        let stars = sources.contains(.stars) && settings.notifyStars
        let forks = sources.contains(.activity) && settings.notifyForks
        let ci = sources.contains(.ci) && settings.notifyWorkflowFailures && workflowFailuresSince != nil
        var counts: [PollSource: Int] = [:]
        var deferred = Set<PollSource>()
        var repositories: [OwnedRepository] = []
        var issues: [RepositoryIssue] = []
        var comments: [IssueCommentActivity] = []
        var workflowRuns: [RepositoryWorkflowRun] = []
        var workflowFailureErrors: [String] = []
        var stargazers: [String: [GitHubAccount]] = [:]
        var stargazerErrors: [String] = []
        var activityRequestsBlocked = false
        var interval: TimeInterval = 60
        if stars || forks || ci {
            let result: Pages<OwnedRepository> = try await pages(
                path: "user/repos", query: [
                    URLQueryItem(name: "affiliation", value: "owner"),
                    URLQueryItem(name: "sort", value: "full_name"),
                ], token: token
            )
            repositories = result.items.filter { account.owns($0.fullName) }
            interval = max(interval, result.interval)
            counts[forks ? .activity : ci ? .ci : .stars] = result.requests
        }
        let issueDates = [
            settings.notifyIssues ? issuesSince : nil, settings.notifyIssueComments ? commentsSince : nil,
            settings.notifyPullRequests ? pullRequestsSince : nil,
            settings.notifyPullRequestComments ? pullRequestCommentsSince : nil,
        ].compactMap { $0 }
        if sources.contains(.activity), let since = issueDates.min() {
            let result: Pages<RepositoryIssue> = try await pages(
                path: "issues", query: [
                    URLQueryItem(name: "filter", value: "all"),
                    URLQueryItem(name: "state", value: "all"),
                    URLQueryItem(name: "owned", value: "true"),
                    URLQueryItem(name: "pulls", value: settings.notifyPullRequests || settings.notifyPullRequestComments ? "true" : "false"),
                    URLQueryItem(name: "since", value: ISO8601DateFormatter().string(from: since.addingTimeInterval(-120))),
                ], token: token
            )
            issues = result.items
            interval = max(interval, result.interval)
            counts[.activity, default: 0] += result.requests
        }
        var visitedIssues = Set<Int>()
        for issue in issues {
            let enabled = issue.isPullRequest ? settings.notifyPullRequestComments : settings.notifyIssueComments
            let since = issue.isPullRequest ? pullRequestCommentsSince : commentsSince
            guard enabled, let since, account.owns(issue.repository.fullName),
                  issue.number > 0, visitedIssues.insert(issue.id).inserted else { continue }
            let repository = try repositoryPath(issue.repository.fullName)
            let query = [URLQueryItem(name: "since", value: ISO8601DateFormatter().string(from: since.addingTimeInterval(-120)))]
            if issue.comments > 0 {
                let result: Pages<RepositoryIssueComment> = try await pages(
                    path: repository + "/issues/\(issue.number)/comments", query: query, token: token
                )
                comments += result.items.map { IssueCommentActivity(issue: issue, comment: $0) }
                interval = max(interval, result.interval)
                counts[.activity, default: 0] += result.requests
            }
            if issue.isPullRequest {
                // Inline review comments are separate from the pull request's conversation comments.
                let result: Pages<RepositoryIssueComment> = try await pages(
                    path: repository + "/pulls/\(issue.number)/comments", query: query, token: token
                )
                comments += result.items.map { IssueCommentActivity(issue: issue, comment: $0, kind: .review) }
                interval = max(interval, result.interval)
                counts[.activity, default: 0] += result.requests
            }
        }
        // Without a saved checkpoint, the first check only sets the baseline and makes no CI requests.
        if ci, await budget(token: token).shouldDefer(requests: repositories.count) {
            deferred.insert(.ci)
        } else if ci {
            let oldestStart = checkedAt.addingTimeInterval(-RepositoryActivityState.workflowAttemptLifetime)
            var visitedRepositories = Set<Int>()
            for repository in repositories where visitedRepositories.insert(repository.id).inserted {
                let path = try repositoryPath(repository.fullName) + "/actions/runs"
                do {
                    let result: Pages<RepositoryWorkflowRun> = try await pages(
                        path: path, query: [URLQueryItem(name: "status", value: "failure")], token: token,
                        additionalPaginationPaths: ["/repositories/\(repository.id)/actions/runs"],
                        decode: { try $0.decode(WorkflowRunsPage.self, from: $1).workflowRuns }
                    )
                    // Filter on the attempt's start, not creation or update time. Reruns keep the original
                    // creation time, and GitHub rewrites updated_at long after a failure. Runs with an old
                    // updated_at are kept so activity state can record them before any later rewrite.
                    workflowRuns += result.items.filter {
                        $0.runStartedAt >= oldestStart && $0.repository.fullName == repository.fullName
                    }
                    interval = max(interval, result.interval)
                    counts[.ci, default: 0] += result.requests
                } catch GitHubError.http(status: 404, retryAfter: nil) {
                    // GitHub returns 404 for repositories where Actions is unavailable.
                    counts[.ci, default: 0] += 1
                    continue
                } catch {
                    try Task.checkCancellation()
                    if error is CancellationError { throw error }
                    // CI is independent of issue activity. Keep its baseline for a later retry.
                    counts[.ci, default: 0] += 1
                    workflowFailureErrors.append("\(repository.fullName): \(error.localizedDescription)")
                    if let error = error as? GitHubError {
                        interval = max(interval, error.retryAfter ?? 60)
                        if error.isUnauthorized || error.retryAfter != nil {
                            activityRequestsBlocked = true
                            break
                        }
                        if case .http(status: 429, retryAfter: _) = error {
                            activityRequestsBlocked = true
                            break
                        }
                    }
                }
            }
        }
        if stars && !activityRequestsBlocked {
            let pagesNeeded = repositories.reduce(0) { count, repo in
                count + (repo.stargazersCount > 0 ? 1 + (repo.stargazersCount - 1) / 100 : 0)
            }
            if await budget(token: token).shouldDefer(requests: pagesNeeded) {
                deferred.insert(.stars)
            }
        }
        if stars && !activityRequestsBlocked && !deferred.contains(.stars) {
            var visitedRepositories = Set<Int>()
            for repository in repositories where visitedRepositories.insert(repository.id).inserted {
                let key = String(repository.id)
                // Avoid an extra request for every empty repository on each check.
                if repository.stargazersCount == 0 {
                    stargazers[key] = []
                    continue
                }
                do {
                    let result: Pages<GitHubAccount> = try await pages(
                        path: try repositoryPath(repository.fullName) + "/stargazers", query: [], token: token,
                        additionalPaginationPaths: ["/repositories/\(repository.id)/stargazers"]
                    )
                    counts[.stars, default: 0] += result.requests
                    interval = max(interval, result.interval)
                    guard result.items.allSatisfy({ $0.id > 0 && !$0.login.isEmpty }) else { throw GitHubError.invalidResponse }
                    var seen = Set<Int>()
                    let users = result.items.filter { seen.insert($0.id).inserted }
                    // The list can change between pages, even when every request succeeds.
                    guard users.count == repository.stargazersCount else { throw GitHubError.invalidResponse }
                    stargazers[key] = users.sorted { $0.id < $1.id }
                } catch {
                    try Task.checkCancellation()
                    if error is CancellationError { throw error }
                    stargazerErrors.append("\(repository.fullName): \(error.localizedDescription)")
                    if let error = error as? GitHubError {
                        interval = max(interval, error.retryAfter ?? 60)
                        if error.isUnauthorized || error.retryAfter != nil { break }
                        if case .http(status: 429, retryAfter: _) = error { break }
                    }
                }
            }
        }
        return RepositoryActivitySnapshot(
            account: account, repositories: repositories, issues: issues, comments: comments, workflowRuns: workflowRuns,
            workflowFailureErrors: workflowFailureErrors, stargazers: stargazers, stargazerErrors: stargazerErrors,
            checkedAt: checkedAt, pollInterval: interval, sources: sources, deferredSources: deferred, requestCounts: counts
        )
    }

    private func repositoryPath(_ repository: String) throws -> String {
        let parts = repository.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")
        guard parts.count == 2, parts.allSatisfy({
            !$0.isEmpty && $0 != "." && $0 != ".." && $0.unicodeScalars.allSatisfy(allowed.contains)
        }) else { throw GitHubError.invalidRepository }
        return "repos/" + repository
    }

    private struct WorkflowRunsPage: Decodable {
        let workflowRuns: [RepositoryWorkflowRun]
        enum CodingKeys: String, CodingKey { case workflowRuns = "workflow_runs" }
    }

    private typealias Pages<Item> = (items: [Item], interval: TimeInterval, requests: Int)

    private func pages<Item: Decodable>(
        path: String, query: [URLQueryItem], token: String,
        additionalPaginationPaths: Set<String> = [],
        decode: (JSONDecoder, Data) throws -> [Item] = { try $0.decode([Item].self, from: $1) }
    ) async throws -> Pages<Item> {
        var next: URL? = baseURL.appendingPathComponent(path)
            .appending(queryItems: query + [URLQueryItem(name: "per_page", value: "100")])
        var visited = Set<URL>()
        var items: [Item] = []
        var interval: TimeInterval = 0
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        while let url = next {
            try Task.checkCancellation()
            guard visited.insert(url).inserted else { throw GitHubError.invalidResponse }
            let (data, response) = try await session.send(request(url: url), token: token)
            items += try decode(decoder, data)
            if let value = response.value(forHTTPHeaderField: "X-Poll-Interval"),
               let seconds = Double(value), seconds.isFinite, seconds > 0 { interval = max(interval, seconds) }
            next = try nextPage(response.value(forHTTPHeaderField: "Link"), paths: additionalPaginationPaths.union(["/" + path]))
        }
        return (items, interval, visited.count)
    }

    private func request(url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("GitHub-Notify-macOS", forHTTPHeaderField: "User-Agent")
        return request
    }

    private func nextPage(_ link: String?, paths: Set<String>) throws -> URL? {
        guard let link else { return nil }
        for part in link.components(separatedBy: ",") {
            let sections = part.components(separatedBy: ";")
            guard sections.dropFirst().contains(where: {
                $0.trimmingCharacters(in: .whitespaces) == "rel=\"next\""
            }) else { continue }
            let target = sections[0].trimmingCharacters(in: .whitespaces)
            guard target.hasPrefix("<"), target.hasSuffix(">"),
                  let url = URL(string: String(target.dropFirst().dropLast())),
                  url.scheme == "https", url.host == baseURL.host, url.port == nil,
                  url.user == nil, url.password == nil, paths.contains(url.path) else {
                throw GitHubError.invalidResponse
            }
            return url
        }
        return nil
    }
}
