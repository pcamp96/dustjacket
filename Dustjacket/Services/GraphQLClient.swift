import Foundation
import os

// MARK: - Protocol

protocol GraphQLClientProtocol: Sendable {
    func execute<T: Decodable>(
        query: String,
        variables: [String: Any]?,
        responseKeyPath: String,
        responseType: T.Type
    ) async throws -> T
}

/// Sends one HTTP request. `URLSession` conforms; tests inject a scripted transport.
protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, URLResponse)
}

extension URLSession: HTTPTransport {
    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        try await data(for: request)
    }
}

// MARK: - Response Wrapper

struct GraphQLResponse<T: Decodable>: Decodable {
    let data: [String: T]?
    let errors: [GraphQLError]?

    struct GraphQLError: Decodable, CustomStringConvertible {
        let message: String
        let extensions: Extensions?

        struct Extensions: Decodable {
            let code: String?
        }

        var description: String { message }
    }
}

// MARK: - Errors

enum GraphQLClientError: LocalizedError {
    /// No token is stored on this device.
    case noToken
    /// Hardcover rejected the token (HTTP 401). It may have expired or been revoked.
    case unauthorized
    case httpError(statusCode: Int)
    case graphQLErrors([String])
    case noData
    case decodingFailed(Error)
    /// HTTP 429: the request was rejected before it ran, so sending it again later is safe.
    /// `retryAfter` is the wait Hardcover asked for, if it named one (hours, at the daily limit).
    case rateLimited(retryAfter: TimeInterval?)
    /// The request has more top-level fields than the plan's burst capacity, so Hardcover rejects it
    /// (HTTP 403 `request_exceeds_capacity`) no matter how long the app waits. It must be split.
    case requestExceedsCapacity(cost: Int, capacity: Int)

    var errorDescription: String? {
        switch self {
        case .noToken:
            return "Not signed in to Hardcover. Sign in again to sync."
        case .unauthorized:
            return "Hardcover rejected your sign-in. Sign in again to resume syncing."
        case .httpError(let code):
            return "Server returned HTTP \(code)"
        case .graphQLErrors(let messages):
            return messages.joined(separator: "\n")
        case .noData:
            return "No data returned from server"
        case .decodingFailed(let error):
            return "Failed to decode response: \(error.localizedDescription)"
        case .rateLimited:
            return "Too many requests. Please try again shortly."
        case .requestExceedsCapacity(let cost, let capacity):
            return "This request asks Hardcover for \(cost) things at once, more than the limit of \(capacity). It was not sent."
        }
    }
}

// MARK: - Request cost

/// Hardcover charges one rate-limit token per top-level field of a GraphQL request
/// (`me { .. }` plus `m2: me { .. }` costs 2). This reads the cost from the query text.
enum GraphQLOperationCost {
    private enum Token: Equatable {
        case name(String)
        case punctuator(Character)
        case spread
        case other
    }

    /// The number of top-level fields in the first operation's root selection set. Aliases count
    /// separately. Introspection fields (`__type`, `__typename`) are not charged. At least 1.
    static func topLevelFieldCount(in query: String) -> Int {
        let tokens = tokenize(query)
        var index = 0
        // Skip the operation header (`query Name($a: T = {..}) @dir`) up to the root `{`.
        var parenDepth = 0
        while index < tokens.count {
            let token = tokens[index]
            if token == .punctuator("(") { parenDepth += 1 }
            if token == .punctuator(")") { parenDepth -= 1 }
            if token == .punctuator("{"), parenDepth == 0 { break }
            index += 1
        }
        guard index < tokens.count else { return 1 }
        index += 1

        // Stack of open selection sets: true for a set whose fields are root fields
        // (the root set, and inline fragments directly inside it).
        var stack: [Bool] = [true]
        parenDepth = 0
        var count = 0
        var pendingInlineFragment = false
        while index < tokens.count, !stack.isEmpty {
            let token = tokens[index]
            let next = index + 1 < tokens.count ? tokens[index + 1] : nil
            switch token {
            case .punctuator("("):
                parenDepth += 1
            case .punctuator(")"):
                parenDepth -= 1
            case .punctuator("{") where parenDepth == 0:
                stack.append(pendingInlineFragment && stack.last == true)
                pendingInlineFragment = false
            case .punctuator("}") where parenDepth == 0:
                stack.removeLast()
            case .spread where parenDepth == 0 && stack.last == true:
                if case .name("on") = next {
                    pendingInlineFragment = true
                    index += 2 // `on TypeName`
                } else if case .name = next {
                    count += 1 // A named fragment spread: its fields are unknown here, charge one.
                    index += 1
                } else {
                    pendingInlineFragment = true // `... @include(..) {`
                }
            case .punctuator("@") where parenDepth == 0:
                index += 1 // directive name
            case .name(let name) where parenDepth == 0 && stack.last == true && !pendingInlineFragment:
                // An alias is followed by `:`; the field name after it is the one charged.
                if next == .punctuator(":") { break }
                if !name.hasPrefix("__") { count += 1 }
            default:
                break
            }
            index += 1
        }
        return max(count, 1)
    }

    /// True for a `mutation` operation. Reads are retried after a 429; writes are handed back to the caller.
    static func isMutation(_ query: String) -> Bool {
        for token in tokenize(query) {
            if case .name(let name) = token { return name == "mutation" }
            return false
        }
        return false
    }

    private static func tokenize(_ text: String) -> [Token] {
        var tokens: [Token] = []
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c.isWhitespace || c == "," || c == "\u{FEFF}" {
                i += 1
            } else if c == "#" {
                while i < chars.count, chars[i] != "\n", chars[i] != "\r" { i += 1 }
            } else if c == "\"" {
                if i + 2 < chars.count, chars[i + 1] == "\"", chars[i + 2] == "\"" {
                    i += 3
                    while i < chars.count {
                        if chars[i] == "\\", i + 3 < chars.count, chars[i + 1] == "\"", chars[i + 2] == "\"", chars[i + 3] == "\"" {
                            i += 4
                        } else if chars[i] == "\"", i + 2 < chars.count, chars[i + 1] == "\"", chars[i + 2] == "\"" {
                            i += 3
                            break
                        } else {
                            i += 1
                        }
                    }
                } else {
                    i += 1
                    while i < chars.count, chars[i] != "\"" {
                        i += chars[i] == "\\" ? 2 : 1
                    }
                    i += 1
                }
                tokens.append(.other)
            } else if c == ".", i + 2 < chars.count, chars[i + 1] == ".", chars[i + 2] == "." {
                tokens.append(.spread)
                i += 3
            } else if c == "_" || c.isLetter {
                var j = i
                while j < chars.count, chars[j] == "_" || chars[j].isLetter || chars[j].isNumber { j += 1 }
                tokens.append(.name(String(chars[i..<j])))
                i = j
            } else if "{}()[]:!=@$|&".contains(c) {
                tokens.append(.punctuator(c))
                i += 1
            } else {
                // Numbers and anything else: skip a run of them.
                var j = i + 1
                while j < chars.count, chars[j].isNumber || chars[j] == "." || chars[j] == "-" || chars[j] == "+" { j += 1 }
                tokens.append(.other)
                i = j
            }
        }
        return tokens
    }
}

// MARK: - Rate Limiter

/// Hardcover's documented limit is a token bucket: a burst of `capacity` (10 on the Free plan) that
/// refills continuously at one token a second (60 a minute), with each top-level field costing one
/// token. Implemented as GCRA: each request reserves its tokens before it waits, so concurrent callers
/// are served in order and the actor's reentrancy cannot over-commit the bucket.
///
/// One limiter is shared by every client in the process (`HardcoverRateLimiter.shared`), because the
/// budget belongs to the account, not to a client instance.
actor HardcoverRateLimiter {
    static let shared = HardcoverRateLimiter()

    let capacity: Int
    let refillPerSecond: Double
    private let now: @Sendable () -> TimeInterval
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    /// GCRA "theoretical arrival time": the moment the bucket would be full again if nothing else were sent.
    private var fullAt: TimeInterval
    /// The latest daily budget Hardcover reported, for diagnostics.
    private(set) var dailyRemaining: Int?

    init(
        capacity: Int = 10,
        refillPerSecond: Double = 1,
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(for: .milliseconds(Int((seconds * 1000).rounded(.up))))
        }
    ) {
        self.capacity = max(capacity, 1)
        self.refillPerSecond = max(refillPerSecond, 0.001)
        self.now = now
        self.sleep = sleep
        self.fullAt = now()
    }

    private var interval: TimeInterval { 1 / refillPerSecond }

    /// Tokens available right now (fractional while refilling).
    var availableTokens: Double {
        let current = now()
        let used = max(fullAt - current, 0) / interval
        return max(Double(capacity) - used, 0)
    }

    /// Waits until `cost` tokens are available and takes them. A cost above the capacity can never be
    /// served and throws `requestExceedsCapacity` without waiting.
    func acquire(cost: Int) async throws {
        let cost = max(cost, 1)
        guard cost <= capacity else {
            throw GraphQLClientError.requestExceedsCapacity(cost: cost, capacity: capacity)
        }
        let current = now()
        let newFullAt = max(fullAt, current) + Double(cost) * interval
        let allowedAt = newFullAt - Double(capacity) * interval
        fullAt = newFullAt
        let wait = allowedAt - current
        guard wait > 0 else { return }
        do {
            try await sleep(wait)
        } catch {
            // Cancelled while waiting: give the reservation back.
            fullAt = max(fullAt - Double(cost) * interval, now())
            throw error
        }
    }

    /// Hardcover answered 429. Nothing may be sent for `seconds`, and the bucket starts empty from then.
    func penalize(for seconds: TimeInterval) {
        let until = now() + max(seconds, 0)
        fullAt = max(fullAt, until + Double(capacity - 1) * interval)
    }

    /// Lines the local bucket up with what Hardcover reports (`X-RateLimit-Remaining`). Requests from
    /// the website or another device share the account's budget, so the server can know of fewer tokens.
    func observe(remaining: Int?, dailyRemaining: Int?) {
        if let dailyRemaining {
            self.dailyRemaining = dailyRemaining
            if dailyRemaining < 250 {
                Logger.graphQL.warning("Hardcover daily request budget is low: \(dailyRemaining, privacy: .public) left")
            }
        }
        guard let remaining else { return }
        let missing = Double(capacity - min(max(remaining, 0), capacity))
        fullAt = max(fullAt, now() + missing * interval)
    }
}

// MARK: - Retry policy

/// What to do after a 429. Reads are retried up to `maxAttempts` in total; writes are not retried here
/// (the offline queue classifies 429 as transient and replays it on its own schedule).
struct RateLimitRetryPolicy: Sendable {
    var maxAttempts = 3
    var baseDelay: TimeInterval = 1
    var maxDelay: TimeInterval = 30
    /// 0...1, the share of the delay that is randomised.
    var jitter: Double = 0.25

    /// Delay before retry number `attempt` (1-based). Honors `Retry-After` when Hardcover sends it.
    func delay(attempt: Int, retryAfter: TimeInterval?, random: Double = Double.random(in: 0...1)) -> TimeInterval {
        if let retryAfter, retryAfter >= 0 {
            return min(retryAfter, maxDelay)
        }
        let exponential = min(baseDelay * pow(2, Double(max(attempt - 1, 0))), maxDelay)
        let spread = exponential * jitter
        return max(0, exponential - spread + 2 * spread * random)
    }

    /// `Retry-After` as delta seconds or an HTTP date.
    static func retryAfter(from response: HTTPURLResponse, now: Date = .now) -> TimeInterval? {
        guard let raw = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces),
              !raw.isEmpty else { return nil }
        if let seconds = Double(raw) { return max(seconds, 0) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: raw) else { return nil }
        return max(date.timeIntervalSince(now), 0)
    }
}

// MARK: - Client

final class GraphQLClient: GraphQLClientProtocol, @unchecked Sendable {
    private let endpoint = URL(string: "https://api.hardcover.app/v1/graphql")!
    private let session: any HTTPTransport
    private let auth: any BearerTokenProvider
    private let rateLimiter: HardcoverRateLimiter
    private let retryPolicy: RateLimitRetryPolicy

    /// GraphQL error codes that mean the token itself was rejected.
    static let authorizationErrorCodes: Set<String> = ["invalid-jwt"]

    init(
        session: any HTTPTransport = URLSession.shared,
        rateLimiter: HardcoverRateLimiter = .shared,
        retryPolicy: RateLimitRetryPolicy = RateLimitRetryPolicy(),
        auth: any BearerTokenProvider
    ) {
        self.session = session
        self.rateLimiter = rateLimiter
        self.retryPolicy = retryPolicy
        self.auth = auth
    }

    /// A client with a fixed token (validating a pasted token, tests, the live harness). Never refreshes.
    convenience init(
        session: any HTTPTransport = URLSession.shared,
        rateLimiter: HardcoverRateLimiter = .shared,
        retryPolicy: RateLimitRetryPolicy = RateLimitRetryPolicy(),
        tokenProvider: @escaping @Sendable () -> String?
    ) {
        self.init(session: session, rateLimiter: rateLimiter, retryPolicy: retryPolicy, auth: StaticTokenProvider(token: tokenProvider))
    }

    func execute<T: Decodable>(
        query: String,
        variables: [String: Any]? = nil,
        responseKeyPath: String,
        responseType: T.Type
    ) async throws -> T {
        let accessToken: String?
        do {
            accessToken = try await auth.validAccessToken()
        } catch AuthSession.AuthError.sessionExpired {
            throw GraphQLClientError.unauthorized
        }
        guard var token = accessToken else {
            throw GraphQLClientError.noToken
        }

        let cost = GraphQLOperationCost.topLevelFieldCount(in: query)
        let isMutation = GraphQLOperationCost.isMutation(query)

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 30

        var body: [String: Any] = ["query": query]
        if let variables {
            body["variables"] = variables
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        var attempt = 0
        var retriedAfterUnauthorized = false
        while true {
            attempt += 1
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            try await rateLimiter.acquire(cost: cost)
            let (data, response) = try await session.send(request)

            do {
                if let httpResponse = response as? HTTPURLResponse {
                    await rateLimiter.observe(
                        remaining: Self.intHeader("X-RateLimit-Remaining", in: httpResponse),
                        dailyRemaining: Self.intHeader("X-RateLimit-Daily-Remaining", in: httpResponse)
                    )
                    switch httpResponse.statusCode {
                    case 200...299:
                        break
                    case 401:
                        throw GraphQLClientError.unauthorized
                    case 429:
                        let retryAfter = RateLimitRetryPolicy.retryAfter(from: httpResponse)
                        let delay = retryPolicy.delay(attempt: attempt, retryAfter: retryAfter)
                        // Every request in the process waits out the penalty, not just this one.
                        await rateLimiter.penalize(for: delay)
                        Logger.graphQL.notice("Hardcover rate limit (429), attempt \(attempt, privacy: .public), waiting \(delay, privacy: .public)s")
                        // A 429 was rejected before it ran. Reads retry here; writes go back to the caller
                        // (the offline queue treats them as transient and replays them).
                        guard !isMutation, attempt < retryPolicy.maxAttempts else {
                            throw GraphQLClientError.rateLimited(retryAfter: retryAfter)
                        }
                        continue // `acquire` waits out the penalty.
                    case 403 where Self.isCapacityRejection(data):
                        throw GraphQLClientError.requestExceedsCapacity(cost: cost, capacity: rateLimiter.capacity)
                    default:
                        throw GraphQLClientError.httpError(statusCode: httpResponse.statusCode)
                    }
                }
                return try decode(data, responseKeyPath: responseKeyPath, responseType: responseType)
            } catch GraphQLClientError.unauthorized {
                guard !retriedAfterUnauthorized else {
                    // Rejected again after the refresh: the session is over until the user signs in again.
                    await auth.tokenRejected(token)
                    throw GraphQLClientError.unauthorized
                }
                retriedAfterUnauthorized = true
                // The token was rejected before the request ran (401 or `invalid-jwt`), so sending it again is
                // safe, writes included. Refresh once (OAuth only) and retry once.
                let replacement: String?
                do {
                    replacement = try await auth.tokenAfterUnauthorized(rejected: token)
                } catch AuthSession.AuthError.sessionExpired, GraphQLClientError.noToken {
                    throw GraphQLClientError.unauthorized
                }
                // Any other failure passes through: the refresh is on hold after an unknown outcome, the device
                // is offline, or the sign-in can't be read. The session may be fine, so try later.
                guard let replacement, replacement != token else {
                    // A personal token (nothing to refresh) or no session: Hardcover will keep rejecting it.
                    await auth.tokenRejected(token)
                    throw GraphQLClientError.unauthorized
                }
                token = replacement
                attempt = 0
                continue
            }
        }
    }

    private func decode<T: Decodable>(_ data: Data, responseKeyPath: String, responseType: T.Type) throws -> T {
        do {
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

            // Check for GraphQL errors
            if let errors = json?["errors"] as? [[String: Any]] {
                // Hasura reports a rejected or expired JWT as `invalid-jwt` with HTTP 200, not 401.
                // Treat it like a 401 so the queue pauses instead of failing every row.
                let codes = errors.compactMap { ($0["extensions"] as? [String: Any])?["code"] as? String }
                if codes.contains(where: Self.authorizationErrorCodes.contains) {
                    throw GraphQLClientError.unauthorized
                }
                let messages = errors.compactMap { $0["message"] as? String }
                if !messages.isEmpty {
                    throw GraphQLClientError.graphQLErrors(messages)
                }
            }

            // Extract the data at the specified key path
            guard let dataObject = json?["data"] as? [String: Any],
                  let targetData = dataObject[responseKeyPath] else {
                throw GraphQLClientError.noData
            }

            // A root field can be JSON null (for example a delete of a row that is already gone) or a scalar.
            // `.fragmentsAllowed` serialises both. Without it, JSONSerialization raises an Objective-C
            // exception that Swift cannot catch. Callers decode an Optional where the schema allows null.
            let targetJSON = try JSONSerialization.data(withJSONObject: targetData, options: .fragmentsAllowed)
            do {
                let decoded = try JSONDecoder().decode(T.self, from: targetJSON)
                return decoded
            } catch {
                // Never log the raw payload: it contains the user's library data.
                Logger.graphQL.error(
                    "Decoding failed for key path \(responseKeyPath, privacy: .public): \(String(describing: error), privacy: .private)"
                )
                throw GraphQLClientError.decodingFailed(error)
            }
        } catch let error as GraphQLClientError {
            throw error
        } catch {
            throw GraphQLClientError.decodingFailed(error)
        }
    }

    /// Hardcover's 403 for a request with more top-level fields than the burst capacity:
    /// `{"errors": ["request_exceeds_capacity"], "message": "..."}`.
    static func isCapacityRejection(_ data: Data) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        if let errors = json["errors"] as? [String], errors.contains("request_exceeds_capacity") { return true }
        if let error = json["error"] as? String, error == "request_exceeds_capacity" { return true }
        return false
    }

    private static func intHeader(_ name: String, in response: HTTPURLResponse) -> Int? {
        response.value(forHTTPHeaderField: name).flatMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }
}
