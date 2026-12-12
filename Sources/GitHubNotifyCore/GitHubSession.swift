import CryptoKit
import Foundation

// Copies of GitHubClient share one cache and one rate-limit gate, including manual writes.
actor GitHubSession {
    private let transport: any HTTPTransport
    private let clock: PollClock
    private var limits: [SHA256.Digest: RateLimit] = [:]
    private var credential: SHA256.Digest?
    private let pages = NSCache<NSURL, Page>()

    init(transport: any HTTPTransport, clock: PollClock) {
        self.transport = transport
        self.clock = clock
        pages.countLimit = 1024
        pages.totalCostLimit = 32 * 1024 * 1024
    }

    func budget(token: String) -> PollBudget {
        let key = SHA256.hash(data: Data(token.utf8))
        return (limits[key] ?? RateLimit()).budget(at: clock.now())
    }

    func send(_ request: URLRequest, token: String) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        guard let url = request.url else { throw GitHubError.invalidResponse }
        let key = SHA256.hash(data: Data(token.utf8))
        if let delay = limits[key]?.budget(at: clock.now()).retryAfter, delay > 0 {
            throw GitHubError.http(status: 429, retryAfter: delay)
        }
        if credential != key {
            pages.removeAllObjects()
            credential = key
        }
        let read = request.httpMethod == "GET"
        let cached = read ? pages.object(forKey: url as NSURL) : nil
        var request = request
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(cached?.etag, forHTTPHeaderField: "If-None-Match")
        let (data, response) = try await transport.data(for: request)
        let now = clock.now()
        limits[key, default: RateLimit()].record(response, data: data, at: now)
        try Task.checkCancellation()

        if response.statusCode == 304 {
            guard let cached else { throw GitHubError.invalidResponse }
            // A 304 commonly omits pagination and polling headers. Never reuse old quota headers.
            let headers = ["Link", "X-Poll-Interval", "ETag"].reduce(into: [String: String]()) { headers, field in
                headers[field] = response.value(forHTTPHeaderField: field) ?? cached.response.value(forHTTPHeaderField: field)
            }
            guard let reused = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers) else {
                throw GitHubError.invalidResponse
            }
            if credential == key { cache(cached.data, response: reused, url: url) }
            return (cached.data, reused)
        }
        guard (200..<300).contains(response.statusCode) else {
            let delay = limits[key]?.budget(at: now).retryAfter ?? 0
            throw GitHubError.http(status: response.statusCode, retryAfter: delay > 0 ? delay : nil)
        }
        if read, credential == key { cache(data, response: response, url: url) }
        return (data, response)
    }

    private final class Page {
        let data: Data
        let response: HTTPURLResponse
        let etag: String

        init(_ data: Data, _ response: HTTPURLResponse, _ etag: String) {
            self.data = data
            self.response = response
            self.etag = etag
        }
    }

    private func cache(_ data: Data, response: HTTPURLResponse, url: URL) {
        guard let tag = response.value(forHTTPHeaderField: "ETag"), !tag.isEmpty else {
            pages.removeObject(forKey: url as NSURL)
            return
        }
        pages.setObject(Page(data, response, tag), forKey: url as NSURL, cost: data.count)
    }
}

private struct RateLimit {
    var blockedUntil = Date.distantPast
    var remaining: Int?
    var reset = Date.distantPast

    func budget(at now: Date) -> PollBudget {
        PollBudget(
            retryAfter: max(0, blockedUntil.timeIntervalSince(now)),
            remaining: reset > now ? remaining : nil,
            resetIn: max(0, reset.timeIntervalSince(now))
        )
    }

    mutating func record(_ response: HTTPURLResponse, data: Data, at now: Date) {
        let left = response.value(forHTTPHeaderField: "X-RateLimit-Remaining").flatMap(Int.init)
        if let seconds = response.value(forHTTPHeaderField: "X-RateLimit-Reset").flatMap(Double.init),
           seconds.isFinite, let left {
            let deadline = Date(timeIntervalSince1970: seconds)
            // Concurrent requests may complete out of order.
            if deadline > reset {
                reset = deadline
                remaining = left
            } else if deadline == reset {
                remaining = min(left, remaining ?? left)
            }
        }
        var retry: TimeInterval = 0
        if let header = response.value(forHTTPHeaderField: "Retry-After") {
            if let seconds = Double(header), seconds.isFinite {
                retry = seconds
            } else {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                retry = formatter.date(from: header)?.timeIntervalSince(now) ?? 0
            }
        }
        if left == 0 { retry = max(retry, reset.timeIntervalSince(now)) }
        let secondaryLimit = response.statusCode == 403 &&
            String(decoding: data, as: UTF8.self).localizedCaseInsensitiveContains("secondary rate limit")
        if retry <= 0, response.statusCode == 429 || left == 0 || secondaryLimit { retry = 60 }
        if retry > 0 { blockedUntil = max(blockedUntil, now.addingTimeInterval(retry)) }
    }
}
