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
    private let transport: any HTTPTransport
    private let baseURL = URL(string: "https://api.github.com")!

    public init(transport: any HTTPTransport = URLSessionTransport()) { self.transport = transport }

    public func notifications(token: String) async throws -> NotificationSnapshot {
        let checkedAt = Date()
        var next: URL? = baseURL.appendingPathComponent("notifications")
            .appending(queryItems: [URLQueryItem(name: "per_page", value: "100")])
        var visited = Set<URL>()
        var seenIDs = Set<String>()
        var notifications: [GitHubNotification] = []
        var pollInterval: TimeInterval = 0
        while let url = next {
            try Task.checkCancellation()
            guard visited.insert(url).inserted else { throw GitHubError.invalidResponse }
            let (data, response) = try await send(request(url: url, token: token))
            if let value = response.value(forHTTPHeaderField: "X-Poll-Interval"),
               let seconds = Double(value), seconds.isFinite, seconds > 0 {
                pollInterval = max(pollInterval, seconds)
            }
            let page = try JSONDecoder().decode([GitHubNotification].self, from: data)
            notifications += page.filter { seenIDs.insert($0.id).inserted }
            next = try nextPage(response.value(forHTTPHeaderField: "Link"))
        }
        return NotificationSnapshot(notifications: notifications, checkedAt: checkedAt, pollInterval: pollInterval)
    }

    public func markRead(repository: String, through date: Date, token: String) async throws {
        let url = baseURL.appendingPathComponent(try repositoryPath(repository))
            .appendingPathComponent("notifications")
        var request = request(url: url, token: token)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let timestamp = ISO8601DateFormatter().string(from: date)
        request.httpBody = try JSONSerialization.data(withJSONObject: ["last_read_at": timestamp])
        _ = try await send(request)
    }

    public func markRead(notificationID: String, token: String) async throws {
        guard !notificationID.isEmpty, notificationID.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            throw GitHubError.invalidNotificationID
        }
        let url = baseURL.appendingPathComponent("notifications/threads/\(notificationID)")
        var request = request(url: url, token: token)
        request.httpMethod = "PATCH"
        _ = try await send(request)
    }

    public func account(token: String) async throws -> GitHubAccount {
        let (data, _) = try await send(request(url: baseURL.appendingPathComponent("user"), token: token))
        return try JSONDecoder().decode(GitHubAccount.self, from: data)
    }

    public func repositoryActivity(
        token: String, account: GitHubAccount, issuesSince: Date?, commentsSince: Date? = nil,
        pullRequestsSince: Date? = nil, pullRequestCommentsSince: Date? = nil,
        workflowFailuresSince: Date? = nil, settings: Settings
    ) async throws -> RepositoryActivitySnapshot {
        let checkedAt = Date()
        var repositories: [OwnedRepository] = []
        var issues: [RepositoryIssue] = []
        var comments: [IssueCommentActivity] = []
        var workflowRuns: [RepositoryWorkflowRun] = []
        var workflowFailureErrors: [String] = []
        var stargazers: [String: [GitHubAccount]] = [:]
        var stargazerErrors: [String] = []
        var activityRequestsBlocked = false
        var interval: TimeInterval = 60
        if settings.notifyStars || settings.notifyForks || (settings.notifyWorkflowFailures && workflowFailuresSince != nil) {
            let result: ([OwnedRepository], TimeInterval) = try await pages(
                path: "user/repos", query: [
                    URLQueryItem(name: "affiliation", value: "owner"),
                    URLQueryItem(name: "sort", value: "full_name"),
                ], token: token
            )
            repositories = result.0.filter { account.owns($0.fullName) }
            interval = max(interval, result.1)
        }
        let issueDates = [
            settings.notifyIssues ? issuesSince : nil, settings.notifyIssueComments ? commentsSince : nil,
            settings.notifyPullRequests ? pullRequestsSince : nil,
            settings.notifyPullRequestComments ? pullRequestCommentsSince : nil,
        ].compactMap { $0 }
        if let since = issueDates.min() {
            let result: ([RepositoryIssue], TimeInterval) = try await pages(
                path: "issues", query: [
                    URLQueryItem(name: "filter", value: "all"),
                    URLQueryItem(name: "state", value: "all"),
                    URLQueryItem(name: "owned", value: "true"),
                    URLQueryItem(name: "pulls", value: settings.notifyPullRequests || settings.notifyPullRequestComments ? "true" : "false"),
                    URLQueryItem(name: "since", value: ISO8601DateFormatter().string(from: since.addingTimeInterval(-120))),
                ], token: token
            )
            issues = result.0
            interval = max(interval, result.1)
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
                let result: ([RepositoryIssueComment], TimeInterval) = try await pages(
                    path: repository + "/issues/\(issue.number)/comments", query: query, token: token
                )
                comments += result.0.map { IssueCommentActivity(issue: issue, comment: $0) }
                interval = max(interval, result.1)
            }
            if issue.isPullRequest {
                // Inline review comments are separate from the pull request's conversation comments.
                let result: ([RepositoryIssueComment], TimeInterval) = try await pages(
                    path: repository + "/pulls/\(issue.number)/comments", query: query, token: token
                )
                comments += result.0.map { IssueCommentActivity(issue: issue, comment: $0, kind: .review) }
                interval = max(interval, result.1)
            }
        }
        // Without a saved checkpoint, the first check only sets the baseline and makes no CI requests.
        if settings.notifyWorkflowFailures, workflowFailuresSince != nil {
            let oldestStart = checkedAt.addingTimeInterval(-RepositoryActivityState.workflowAttemptLifetime)
            var visitedRepositories = Set<Int>()
            for repository in repositories where visitedRepositories.insert(repository.id).inserted {
                let path = try repositoryPath(repository.fullName) + "/actions/runs"
                do {
                    let result: ([RepositoryWorkflowRun], TimeInterval) = try await pages(
                        path: path, query: [URLQueryItem(name: "status", value: "failure")], token: token,
                        additionalPaginationPaths: ["/repositories/\(repository.id)/actions/runs"],
                        decode: { try $0.decode(WorkflowRunsPage.self, from: $1).workflowRuns }
                    )
                    // Filter on the attempt's start, not creation or update time. Reruns keep the original
                    // creation time, and GitHub rewrites updated_at long after a failure. Runs with an old
                    // updated_at are kept so activity state can record them before any later rewrite.
                    workflowRuns += result.0.filter {
                        $0.runStartedAt >= oldestStart && $0.repository.fullName == repository.fullName
                    }
                    interval = max(interval, result.1)
                } catch GitHubError.http(status: 404, retryAfter: nil) {
                    // GitHub returns 404 for repositories where Actions is unavailable.
                    continue
                } catch {
                    try Task.checkCancellation()
                    if error is CancellationError { throw error }
                    // CI is independent of issue activity. Keep its baseline for a later retry.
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
        if settings.notifyStars && !activityRequestsBlocked {
            var visitedRepositories = Set<Int>()
            for repository in repositories where visitedRepositories.insert(repository.id).inserted {
                let key = String(repository.id)
                // Avoid an extra request for every empty repository on each check.
                if repository.stargazersCount == 0 {
                    stargazers[key] = []
                    continue
                }
                do {
                    let result: ([GitHubAccount], TimeInterval) = try await pages(
                        path: try repositoryPath(repository.fullName) + "/stargazers", query: [], token: token,
                        additionalPaginationPaths: ["/repositories/\(repository.id)/stargazers"]
                    )
                    guard result.0.allSatisfy({ $0.id > 0 && !$0.login.isEmpty }) else { throw GitHubError.invalidResponse }
                    var seen = Set<Int>()
                    stargazers[key] = result.0.filter { seen.insert($0.id).inserted }.sorted { $0.id < $1.id }
                    interval = max(interval, result.1)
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
            checkedAt: checkedAt, pollInterval: interval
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

    private func pages<Item: Decodable>(
        path: String, query: [URLQueryItem], token: String,
        additionalPaginationPaths: Set<String> = [],
        decode: (JSONDecoder, Data) throws -> [Item] = { try $0.decode([Item].self, from: $1) }
    ) async throws -> ([Item], TimeInterval) {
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
            let (data, response) = try await send(request(url: url, token: token))
            items += try decode(decoder, data)
            if let value = response.value(forHTTPHeaderField: "X-Poll-Interval"),
               let seconds = Double(value), seconds.isFinite, seconds > 0 { interval = max(interval, seconds) }
            next = try nextPage(response.value(forHTTPHeaderField: "Link"), paths: additionalPaginationPaths.union(["/" + path]))
        }
        return (items, interval)
    }

    private func request(url: URL, token: String) -> URLRequest {
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("GitHub-Notify-macOS", forHTTPHeaderField: "User-Agent")
        return request
    }

    private func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let result = try await transport.data(for: request)
        try Task.checkCancellation()
        guard (200..<300).contains(result.1.statusCode) else {
            let response = result.1
            var delay = response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
            if delay == nil, response.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0",
               let reset = response.value(forHTTPHeaderField: "X-RateLimit-Reset").flatMap(Double.init) {
                delay = max(1, reset - Date().timeIntervalSince1970)
            }
            throw GitHubError.http(status: response.statusCode, retryAfter: delay)
        }
        return result
    }

    private func nextPage(_ link: String?, paths: Set<String> = ["/notifications"]) throws -> URL? {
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
