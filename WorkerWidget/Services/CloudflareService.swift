import Foundation

class CloudflareService {
    static let shared = CloudflareService()
    private let baseURL = "https://api.cloudflare.com/client/v4"
    private var cachedApiKey: String?

    private static let apiDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSSSSZ"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        // A menu bar popover shouldn't hang on a stalled connection.
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config)
    }()

    /// URLError codes worth retrying — transient connectivity blips, not hard failures.
    private static let retryableURLErrorCodes: Set<URLError.Code> = [
        .timedOut, .networkConnectionLost, .notConnectedToInternet,
        .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed
    ]

    private func getApiKey() throws -> String {
        if let cached = cachedApiKey {
            return cached
        }
        // Short-circuit before touching the keychain so callers on the
        // refresh path never trigger a macOS access prompt when nothing
        // has been saved yet.
        guard KeychainManager.isApiKeyConfigured else {
            throw CloudflareError.noApiKey
        }
        guard let apiKey = try KeychainManager.shared.getApiKey(), !apiKey.isEmpty else {
            throw CloudflareError.noApiKey
        }
        cachedApiKey = apiKey
        return apiKey
    }

    func clearCachedApiKey() {
        cachedApiKey = nil
    }

    private init() {}
    
    func fetchAccounts() async throws -> [CFAccount] {
        try await fetchAllPages(
            path: "/accounts",
            as: AccountsResponse.self,
            errorContext: "Accounts API"
        )
    }
    
    func fetchWorkers(accountId: String) async throws -> [Worker] {
        let workers = try await fetchAllPages(
            path: "/accounts/\(accountId)/workers/scripts",
            as: WorkersResponse.self,
            errorContext: "Workers API",
            errorMetadata: ["accountId": accountId]
        )
        // Set all workers to visible by default
        return workers.map { worker in
            var modifiedWorker = worker
            modifiedWorker.isVisible = true
            return modifiedWorker
        }
    }

    func fetchPagesProjects(accountId: String) async throws -> [PagesProject] {
        try await fetchAllPages(
            path: "/accounts/\(accountId)/pages/projects",
            as: PagesProjectsResponse.self,
            perPage: 10, // Pages rejects larger pages with error 8000024
            errorContext: "Pages projects API",
            errorMetadata: ["accountId": accountId]
        )
    }

    /// Fetches every page of a Cloudflare list endpoint, looping until
    /// `result_info.total_pages` is exhausted (bounded by `pageCap`). Builds URLs
    /// with URLComponents so account/project path segments are encoded safely.
    private func fetchAllPages<R: PaginatedResponse>(
        path: String,
        as type: R.Type,
        perPage: Int = 50,
        pageCap: Int = 20,
        errorContext: String,
        errorMetadata: [String: String] = [:]
    ) async throws -> [R.Element] {
        let apiKey = try getApiKey()
        let decoder = createJSONDecoder()
        var results: [R.Element] = []
        var page = 1

        while true {
            guard var components = URLComponents(string: "\(baseURL)\(path)") else {
                throw CloudflareError.invalidResponse
            }
            components.queryItems = (components.queryItems ?? []) + [
                URLQueryItem(name: "page", value: "\(page)"),
                URLQueryItem(name: "per_page", value: "\(perPage)")
            ]
            guard let url = components.url else { throw CloudflareError.invalidResponse }

            var request = URLRequest(url: url)
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")

            let (data, response) = try await performRequest(request)
            guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
                throw responseError(for: url, response: response)
            }

            let decoded = try decoder.decode(R.self, from: data)
            guard decoded.success else {
                DiagnosticsManager.shared.log(
                    .error,
                    category: "cloudflare",
                    message: "\(errorContext) returned an error",
                    metadata: errorMetadata.merging(["errors": decoded.errors.map(\.message).joined(separator: " | ")]) { current, _ in current }
                )
                throw CloudflareError.apiError(decoded.errors)
            }

            results.append(contentsOf: decoded.result)

            let totalPages = decoded.result_info?.total_pages ?? 1
            if page >= totalPages { break }
            if page >= pageCap {
                DiagnosticsManager.shared.log(
                    .warning,
                    category: "cloudflare",
                    message: "\(errorContext) hit page cap; results may be truncated",
                    metadata: ["pageCap": "\(pageCap)", "totalPages": "\(totalPages)"]
                )
                break
            }
            page += 1
        }

        return results
    }
    
    
    func fetchPagesDeployments(accountId: String, projectName: String, limit: Int = 25) async throws -> [PagesDeployment] {
        let apiKey = try getApiKey()
        let url = URL(string: "\(baseURL)/accounts/\(accountId)/pages/projects/\(projectName)/deployments?limit=\(limit)")!
        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await performRequest(request)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw responseError(for: url, response: response)
        }
        let decoder = createJSONDecoder()
        let deploymentsResponse = try decoder.decode(PagesDeploymentsResponse.self, from: data)
        if !deploymentsResponse.success {
            DiagnosticsManager.shared.log(
                .error,
                category: "cloudflare",
                message: "Pages deployments API returned an error",
                metadata: ["accountId": accountId, "project": projectName, "errors": deploymentsResponse.errors.map(\.message).joined(separator: " | ")]
            )
            throw CloudflareError.apiError(deploymentsResponse.errors)
        }
        return deploymentsResponse.result
    }

    func fetchWorkerDeployments(accountId: String, scriptName: String, limit: Int = 25) async throws -> [WorkerDeployment] {
        let apiKey = try getApiKey()
        let url = URL(string: "\(baseURL)/accounts/\(accountId)/workers/scripts/\(scriptName)/deployments?limit=\(limit)")!
        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await performRequest(request)
        
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw responseError(for: url, response: response)
        }
        
        let decoder = createJSONDecoder()
        let deploymentsResponse = try decoder.decode(WorkerDeploymentsResponse.self, from: data)
        if !deploymentsResponse.success {
            DiagnosticsManager.shared.log(
                .error,
                category: "cloudflare",
                message: "Worker deployments API returned an error",
                metadata: ["accountId": accountId, "script": scriptName, "errors": deploymentsResponse.errors.map(\.message).joined(separator: " | ")]
            )
            throw CloudflareError.apiError(deploymentsResponse.errors)
        }
        
        return deploymentsResponse.result.deployments
    }
    
    func fetchWorkerBuilds(accountId: String, workerTag: String, limit: Int = 25) async throws -> [WorkerBuild] {
        let apiKey = try getApiKey()
        let url = URL(string: "\(baseURL)/accounts/\(accountId)/builds/workers/\(workerTag)/builds?per_page=\(limit)")!
        var request = URLRequest(url: url)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await performRequest(request)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw responseError(for: url, response: response)
        }
        let buildsResponse = try JSONDecoder().decode(WorkerBuildsResponse.self, from: data)
        if !buildsResponse.success {
            DiagnosticsManager.shared.log(
                .error,
                category: "cloudflare",
                message: "Worker builds API returned an error",
                metadata: ["accountId": accountId, "workerTag": workerTag, "errors": buildsResponse.errors.map(\.message).joined(separator: " | ")]
            )
            throw CloudflareError.apiError(buildsResponse.errors)
        }
        return Array(buildsResponse.result.prefix(limit))
    }

    /// The Worker's latest build or deployment. Throws when a lookup fails, so a
    /// failed check is never reported as a status.
    func fetchLatestStatus(for worker: Worker, accountId: String) async throws -> LatestStatus {
        async let buildsResult = latestBuild(of: worker, accountId: accountId)
        async let deploysResult = fetchWorkerDeployments(accountId: accountId, scriptName: worker.id, limit: 1)

        var canReadBuilds = true
        let build: BuildStatus?
        do {
            build = try await buildsResult
        } catch CloudflareError.httpError(let code) where code == 401 || code == 403 {
            // The deployment is still a true answer; the caller reports the gap.
            canReadBuilds = false
            build = nil
        }

        let deploy: BuildStatus?
        do {
            deploy = try await deploysResult.first?.toBuildStatus(workerName: worker.id)
        } catch CloudflareError.httpError(404) {
            deploy = nil
        }

        return LatestStatus(
            status: mostRecent(build, deploy) ?? worker.toBuildStatus(),
            canReadBuilds: canReadBuilds
        )
    }

    /// The project's latest deployment, or a nil status if it has never deployed.
    func fetchLatestStatus(for project: PagesProject, accountId: String) async throws -> LatestStatus {
        let statuses = try await fetchPagesDeployments(accountId: accountId, projectName: project.name)
            .map { $0.toBuildStatus(projectName: project.name) }
        return LatestStatus(
            status: statuses.first {
                $0.status == .inProgress && Date().timeIntervalSince($0.createdAt) < 60 * 60
            } ?? statuses.first,
            canReadBuilds: true
        )
    }

    private func latestBuild(of worker: Worker, accountId: String) async throws -> BuildStatus? {
        guard let tag = worker.tag else { return nil }
        return try await fetchWorkerBuilds(accountId: accountId, workerTag: tag, limit: 1)
            .first?.toBuildStatus(workerName: worker.id)
    }

    /// Picks the most relevant status when both a git build and a deployment exist.
    /// Prefers in-progress builds, then whichever is more recent.
    private func mostRecent(_ build: BuildStatus?, _ deploy: BuildStatus?) -> BuildStatus? {
        guard let build, let deploy else { return build ?? deploy }
        // In-progress build is always the most relevant event
        if !build.status.isComplete { return build }
        if build.status != .canceled && build.produced(deploy) { return build }
        return deploy.createdAt > build.createdAt ? deploy : build
    }

    // MARK: - Build logs and actions

    func fetchBuildLog(for build: BuildStatus, accountId: String) async throws -> [String] {
        if build.projectType == .pages {
            let data = try await send("GET", "/accounts/\(accountId)/pages/projects/\(build.projectName)/deployments/\(build.id)/history/logs")
            return try JSONDecoder().decode(PagesLogResponse.self, from: data).result.data.map(\.line)
        }

        var lines: [String] = []
        var cursor: String?
        for _ in 0..<20 {
            let data = try await send(
                "GET",
                "/accounts/\(accountId)/builds/builds/\(build.id)/logs",
                query: cursor.map { [URLQueryItem(name: "cursor", value: $0)] } ?? []
            )
            let log = try JSONDecoder().decode(WorkerBuildLogResponse.self, from: data).result
            lines += (log.lines ?? []).map(\.text)
            // A cursor is always sent; only `truncated` means there is more.
            guard log.truncated == true, let next = log.cursor, next != cursor else { break }
            cursor = next
        }
        return lines
    }

    func retryBuild(_ build: BuildStatus, workerTag: String?, accountId: String) async throws {
        if build.projectType == .pages {
            _ = try await send("POST", "/accounts/\(accountId)/pages/projects/\(build.projectName)/deployments/\(build.id)/retry")
        } else {
            guard let workerTag else { throw CloudflareError.invalidResponse }
            _ = try await send("POST", "/accounts/\(accountId)/builds/workers/\(workerTag)/builds/\(build.id)/retry")
        }
    }

    func cancelWorkerBuild(_ build: BuildStatus, accountId: String) async throws {
        _ = try await send("PUT", "/accounts/\(accountId)/builds/builds/\(build.id)/cancel")
    }

    private func send(_ method: String, _ path: String, query: [URLQueryItem] = []) async throws -> Data {
        guard var components = URLComponents(string: baseURL + path) else { throw CloudflareError.invalidResponse }
        if !query.isEmpty { components.queryItems = query }
        guard let url = components.url else { throw CloudflareError.invalidResponse }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(try getApiKey())", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        // Repeating a change could start a second build, so only reads are retried.
        let (data, response) = try await performRequest(request, maxAttempts: method == "GET" ? 3 : 1)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw responseError(for: url, response: response)
        }
        return data
    }

    private func createJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .formatted(Self.apiDateFormatter)
        return decoder
    }

    /// Performs a request with bounded retries. Retries transient network errors,
    /// HTTP 429 (honoring `Retry-After`), and HTTP 5xx with exponential backoff.
    /// Non-retryable responses (401/403/4xx, decode errors) are returned/thrown
    /// to the caller's existing `statusCode == 200` handling unchanged.
    private func performRequest(_ request: URLRequest, maxAttempts: Int = 3) async throws -> (Data, URLResponse) {
        var attempt = 0
        while true {
            do {
                let (data, response) = try await session.data(for: request)
                if let http = response as? HTTPURLResponse,
                   http.statusCode == 429 || http.statusCode >= 500,
                   attempt + 1 < maxAttempts {
                    let delay = retryDelay(for: http, attempt: attempt)
                    DiagnosticsManager.shared.log(
                        .warning,
                        category: "cloudflare",
                        message: "Transient HTTP \(http.statusCode); retrying",
                        metadata: ["attempt": "\(attempt + 1)", "delaySeconds": String(format: "%.1f", delay)]
                    )
                    try await Task.sleep(for: .seconds(delay))
                    attempt += 1
                    continue
                }
                return (data, response)
            } catch let urlError as URLError where Self.retryableURLErrorCodes.contains(urlError.code) {
                guard attempt + 1 < maxAttempts else { throw urlError }
                let delay = min(pow(2.0, Double(attempt)), 60)
                DiagnosticsManager.shared.log(
                    .warning,
                    category: "cloudflare",
                    message: "Transient network error; retrying",
                    metadata: ["attempt": "\(attempt + 1)", "error": "\(urlError.code.rawValue)"]
                )
                try await Task.sleep(for: .seconds(delay))
                attempt += 1
            }
        }
    }

    private func retryDelay(for response: HTTPURLResponse, attempt: Int) -> TimeInterval {
        if response.statusCode == 429,
           let header = response.value(forHTTPHeaderField: "Retry-After"),
           let seconds = Double(header) {
            return min(seconds, 60)
        }
        return min(pow(2.0, Double(attempt)), 60) // 1s, 2s, 4s, …
    }

    private func responseError(for url: URL, response: URLResponse?) -> CloudflareError {
        if let httpResponse = response as? HTTPURLResponse {
            DiagnosticsManager.shared.log(
                .error,
                category: "cloudflare",
                message: "Cloudflare request failed",
                metadata: ["url": url.absoluteString, "statusCode": "\(httpResponse.statusCode)"]
            )

            return .httpError(statusCode: httpResponse.statusCode)
        }

        DiagnosticsManager.shared.log(
            .error,
            category: "cloudflare",
            message: "Cloudflare request returned a non-HTTP response",
            metadata: ["url": url.absoluteString]
        )

        return .invalidResponse
    }
}

struct LatestStatus {
    let status: BuildStatus?
    /// False when the API key isn't allowed to read Workers Builds.
    let canReadBuilds: Bool
}

enum CloudflareError: LocalizedError {
    case noApiKey
    case invalidResponse
    case httpError(statusCode: Int)
    case apiError([APIError])

    // Conform to LocalizedError so `(error as Error).localizedDescription` — used
    // in the view models' catch blocks — yields the friendly message, not the
    // generic "operation couldn't be completed" bridge string.
    var errorDescription: String? { friendlyDescription }

    /// Short, user-facing message for inline UI (e.g. the refresh-error banner).
    var friendlyDescription: String {
        switch self {
        case .noApiKey:
            return "No API key — add one in Settings"
        case .invalidResponse:
            return "Couldn't reach Cloudflare"
        case .httpError(let code):
            switch code {
            case 401: return "Invalid API key — check Settings"
            case 403: return "API key is missing a permission — check Settings"
            case 429: return "Rate limited by Cloudflare"
            case 500...599: return "Cloudflare server error (\(code))"
            default: return "Cloudflare request failed (\(code))"
            }
        case .apiError(let errors):
            return errors.first?.message ?? "Cloudflare returned an error"
        }
    }
}
