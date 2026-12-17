import AppKit
import Foundation
import SwiftUI
import Combine

// Shared data manager to handle persistence and data sharing between views
@MainActor
class DataManager: ObservableObject {
    enum MenuBarState {
        case normal
        case inProgress
        case failed
    }

    static let shared = DataManager()
    
    @Published var workersViewModel = WorkersViewModel()
    @Published var buildHistory: [BuildStatus] = []
    @Published var isLoading = false
    @Published var error: String?
    /// Non-fatal error from the most recent refresh, shown as an inline banner
    /// while cached data is still visible. Nil when the last refresh was clean.
    @Published private(set) var lastRefreshError: String?
    @Published private(set) var menuBarState: MenuBarState = .normal
    @Published private(set) var lastRefreshStartedAt: Date?
    @Published private(set) var lastSuccessfulRefreshAt: Date?

    private static let refreshIntervalKey = "refreshIntervalMinutes"
    private static let defaultRefreshMinutes = 5

    private var refreshTimer: Timer?
    private var lastRefreshTime: Date = Date.distantPast
    private let failureHighlightWindow: TimeInterval = 30 * 60
    private var cancellables = Set<AnyCancellable>()

    /// Bumped whenever a newer refresh takes over, so an older one stops
    /// publishing results.
    private var refreshGeneration = 0
    private var activeBuildPoll: Task<Void, Never>?
    private let activeBuildPollInterval: TimeInterval = 15
    /// Past this age an "active" build is a gradual rollout or stuck, not worth polling.
    private let activeBuildMaxAge: TimeInterval = 60 * 60

    var refreshIntervalMinutes: Int {
        get {
            let stored = UserDefaults.standard.integer(forKey: Self.refreshIntervalKey)
            return stored > 0 ? stored : Self.defaultRefreshMinutes
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.refreshIntervalKey)
            startPeriodicRefresh()
        }
    }

    private var refreshInterval: TimeInterval {
        TimeInterval(refreshIntervalMinutes * 60)
    }
    
    private init() {
        NetworkMonitor.shared.$isOnline
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] online in
                guard let self, online else { return }
                DiagnosticsManager.shared.log(
                    .info,
                    category: "network",
                    message: "Connectivity restored; refreshing"
                )
                Task { [weak self] in
                    await self?.refreshBuildHistory(force: true)
                }
            }
            .store(in: &cancellables)

        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .sink { _ in
                Task { [weak self] in
                    // Give Wi-Fi a moment to come back.
                    try? await Task.sleep(for: .seconds(5))
                    await self?.refreshIfOlder(than: 30)
                }
            }
            .store(in: &cancellables)
    }
    
    // MARK: - Build History Management
    
    /// Refreshes build history. Pass `projectsToRefresh` (a set of project names)
    /// to fetch only those projects — used by `smartRefresh` so timer ticks only
    /// re-fetch what CacheManager considers stale. `nil` fetches everything.
    func refreshBuildHistory(force: Bool = false, projectsToRefresh: Set<String>? = nil) async {
        // Load cached data immediately if available
        if buildHistory.isEmpty, let cachedData = CacheManager.shared.getCachedBuildHistory() {
            buildHistory = cachedData
            updateDerivedState(using: cachedData)
        }

        // Offline: keep cached data, don't hit the network. The offline badge
        // covers this case, so clear any stale refresh-error banner.
        if !NetworkMonitor.shared.isOnline {
            isLoading = false
            error = nil
            lastRefreshError = nil
            return
        }
        
        // Rate limiting: don't refresh more than once per interval unless forced.
        // A selective refresh (projectsToRefresh != nil) bypasses this gate —
        // CacheManager has already decided per-project freshness.
        let timeSinceLastRefresh = Date().timeIntervalSince(lastRefreshTime)
        if !force && projectsToRefresh == nil && timeSinceLastRefresh < refreshInterval {
            return
        }
        
        refreshGeneration += 1
        let generation = refreshGeneration
        lastRefreshTime = Date()
        lastRefreshStartedAt = Date()
        isLoading = true
        error = nil
        DiagnosticsManager.shared.log(
            .info,
            category: "data",
            message: "Refreshing build history",
            metadata: ["force": force ? "true" : "false"]
        )
        
        // Load accounts only (workers/pages are fetched once, below — passing
        // false avoids loadAccounts re-fetching them and doubling the API calls).
        await workersViewModel.loadAccounts(thenLoadProjects: false)
        let accountsError = workersViewModel.error

        guard generation == refreshGeneration else { return }

        guard let accountId = workersViewModel.selectedAccountId else {
            self.error = accountsError
            if accountsError == nil {
                buildHistory = []
                updateDerivedState(using: [])
            }
            lastRefreshError = buildHistory.isEmpty ? nil : accountsError
            isLoading = false
            return
        }

        // Builds and notification baselines belong to one account; start clean
        // when it changes.
        var projectsToRefresh = projectsToRefresh
        if let previous = AppPreferences.lastRefreshedAccountId, previous != accountId {
            buildHistory = []
            updateDerivedState(using: [])
            CacheManager.shared.clearCache()
            NotificationManager.shared.clearStoredStatuses()
            projectsToRefresh = nil
        }
        AppPreferences.lastRefreshedAccountId = accountId

        // Load workers and pages
        await workersViewModel.loadWorkers(for: accountId)
        let workersError = workersViewModel.error
        await workersViewModel.loadPagesProjects(for: accountId)
        let pagesError = workersViewModel.error
        // The account can be switched mid-refresh; the newer refresh takes over.
        guard generation == refreshGeneration else { return }

        // loadWorkers/loadPagesProjects reset error to nil on success, so a plain
        // last-write-wins would lose an earlier failure.
        let listError = accountsError ?? workersError ?? pagesError

        let visibleWorkers = workersViewModel.workers.filter(\.isVisible)
        let visiblePages = workersViewModel.pagesProjects.filter(\.isVisible)
        let visibleWorkerIds = Set(visibleWorkers.map(\.id))
        let visiblePageNames = Set(visiblePages.map(\.name))

        // Drop projects that are gone or hidden. If a project list failed to
        // load, its absence proves nothing, so keep what was there.
        buildHistory = buildHistory.filter {
            switch $0.projectType {
            case .worker: return workersError != nil || visibleWorkerIds.contains($0.projectName)
            case .pages: return pagesError != nil || visiblePageNames.contains($0.projectName)
            }
        }

        // Selective refresh only knows about projects already listed, so add any
        // that have appeared since.
        if let stale = projectsToRefresh {
            let listed = Set(buildHistory.map(\.projectName))
            projectsToRefresh = stale.union(visibleWorkerIds.union(visiblePageNames).subtracting(listed))
        }

        guard let outcome = await fetchLatestStatuses(
            workers: visibleWorkers.filter { projectsToRefresh?.contains($0.id) ?? true },
            pages: visiblePages.filter { projectsToRefresh?.contains($0.name) ?? true },
            accountId: accountId,
            generation: generation
        ) else { return }

        error = listError ?? outcome.message
        // The banner needs cached data on screen; otherwise the empty-state error
        // view handles it. Cleared on a clean refresh.
        lastRefreshError = buildHistory.isEmpty ? nil : error
        if error == nil {
            lastSuccessfulRefreshAt = Date()
        }
        DiagnosticsManager.shared.log(
            .info,
            category: "data",
            message: "Build history refresh finished",
            metadata: ["items": "\(buildHistory.count)", "failed": "\(outcome.failed)"]
        )

        isLoading = false
    }

    private struct FetchOutcome {
        var failed = 0
        var message: String?
    }

    /// Fetches the latest status of each project and merges it into
    /// `buildHistory`. A project whose check fails keeps its previous entry and
    /// is left out of notifications. Returns nil if a newer refresh took over.
    private func fetchLatestStatuses(
        workers: [Worker],
        pages: [PagesProject],
        accountId: String,
        generation: Int
    ) async -> FetchOutcome? {
        typealias Lookup = (name: String, type: BuildStatus.ProjectType, result: Result<LatestStatus, Error>)
        var outcome = FetchOutcome()
        var checked: [BuildStatus] = []
        var firstError: Error?
        var canReadBuilds = true

        await withTaskGroup(of: Lookup.self) { group in
            for worker in workers {
                group.addTask {
                    do {
                        return (worker.id, .worker, .success(try await CloudflareService.shared.fetchLatestStatus(for: worker, accountId: accountId)))
                    } catch {
                        return (worker.id, .worker, .failure(error))
                    }
                }
            }
            for page in pages {
                group.addTask {
                    do {
                        return (page.name, .pages, .success(try await CloudflareService.shared.fetchLatestStatus(for: page, accountId: accountId)))
                    } catch {
                        return (page.name, .pages, .failure(error))
                    }
                }
            }

            for await lookup in group {
                guard generation == refreshGeneration, !Task.isCancelled else { continue }
                switch lookup.result {
                case .success(let latest):
                    canReadBuilds = canReadBuilds && latest.canReadBuilds
                    var builds = buildHistory.filter {
                        $0.projectName != lookup.name || $0.projectType != lookup.type
                    }
                    if let status = latest.status {
                        builds.append(status)
                        checked.append(status)
                    }
                    buildHistory = builds.sorted { $0.createdAt > $1.createdAt }
                case .failure(let error):
                    outcome.failed += 1
                    firstError = firstError ?? error
                    DiagnosticsManager.shared.recordError(
                        error,
                        category: "data",
                        message: "Status check failed; kept the previous status",
                        metadata: ["project": lookup.name, "type": lookup.type.rawValue]
                    )
                }
            }
        }

        guard generation == refreshGeneration, !Task.isCancelled else { return nil }

        if let firstError {
            let projects = outcome.failed == 1 ? "1 project" : "\(outcome.failed) projects"
            outcome.message = "Couldn't check \(projects): \(firstError.localizedDescription)"
        } else if !canReadBuilds {
            outcome.message = "API key can't read Workers Builds — check Settings"
        }

        NotificationManager.shared.checkForBuildStatusChanges(checked, accountId: accountId)
        CacheManager.shared.cacheBuildHistory(buildHistory, refreshed: Set(checked.map(\.projectName)))
        updateDerivedState(using: buildHistory)
        return outcome
    }

    // MARK: - Refresh Triggers

    /// Refreshes everything unless a refresh is running or just ran.
    func refreshIfOlder(than age: TimeInterval) async {
        guard KeychainManager.isApiKeyConfigured, !isLoading,
              Date().timeIntervalSince(lastRefreshTime) > age else { return }
        await refreshBuildHistory(force: true)
    }

    /// Switches account and shows its builds.
    func selectAccount(_ accountId: String) async {
        AppPreferences.selectedAccountId = accountId
        if workersViewModel.selectedAccountId != accountId {
            workersViewModel.selectedAccountId = accountId
            workersViewModel.workers = []
            workersViewModel.pagesProjects = []
        }
        await refreshBuildHistory(force: true)
    }

    private func isWorthPolling(_ build: BuildStatus) -> Bool {
        isActiveBuild(build) && Date().timeIntervalSince(build.createdAt) < activeBuildMaxAge
    }

    private func updateActiveBuildPolling() {
        guard buildHistory.contains(where: isWorthPolling(_:)) else {
            activeBuildPoll?.cancel()
            activeBuildPoll = nil
            return
        }
        guard activeBuildPoll == nil else { return }

        let interval = activeBuildPollInterval
        activeBuildPoll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled else { return }
                await self?.refreshActiveBuilds()
            }
        }
    }

    /// Re-checks only the projects that are building.
    private func refreshActiveBuilds() async {
        guard !isLoading, NetworkMonitor.shared.isOnline,
              let accountId = workersViewModel.selectedAccountId else { return }
        let active = Set(buildHistory.filter(isWorthPolling(_:)).map(\.projectKey))
        guard !active.isEmpty else {
            updateDerivedState(using: buildHistory)
            return
        }

        _ = await fetchLatestStatuses(
            workers: workersViewModel.workers.filter { active.contains("\($0.id)_worker") },
            pages: workersViewModel.pagesProjects.filter { active.contains("\($0.name)_pages") },
            accountId: accountId,
            generation: refreshGeneration
        )
    }

    // MARK: - Build Actions

    func fetchBuildLog(for build: BuildStatus) async throws -> [String] {
        guard let accountId = workersViewModel.selectedAccountId else { return [] }
        return try await CloudflareService.shared.fetchBuildLog(for: build, accountId: accountId)
    }

    func retry(_ build: BuildStatus) async throws {
        guard let accountId = workersViewModel.selectedAccountId else { return }
        let tag = workersViewModel.workers.first { $0.id == build.projectName }?.tag
        try await CloudflareService.shared.retryBuild(build, workerTag: tag, accountId: accountId)
        await refreshBuildHistory(projectsToRefresh: [build.projectName])
    }

    func cancel(_ build: BuildStatus) async throws {
        guard let accountId = workersViewModel.selectedAccountId else { return }
        try await CloudflareService.shared.cancelWorkerBuild(build, accountId: accountId)
        await refreshBuildHistory(projectsToRefresh: [build.projectName])
    }
    
    func smartRefresh() async {
        // A running refresh already covers this one.
        guard !isLoading else { return }

        // Always show cached data first for instant loading
        if buildHistory.isEmpty, let cachedData = CacheManager.shared.getCachedBuildHistory() {
            buildHistory = cachedData
        }

        // First launch (no cache yet) — do a full fetch.
        if buildHistory.isEmpty {
            await refreshBuildHistory(force: true)
            return
        }

        // Otherwise only re-fetch the projects whose cache has gone stale.
        let stale = CacheManager.shared.getProjectsNeedingRefresh(from: buildHistory)
        guard !stale.isEmpty else { return }
        await refreshBuildHistory(force: false, projectsToRefresh: stale)
    }

    /// Dismisses the inline refresh-error banner until the next failed refresh.
    func dismissRefreshError() {
        lastRefreshError = nil
    }

    func startPeriodicRefresh() {
        // Prevent multiple timers
        refreshTimer?.invalidate()

        refreshTimer = Timer.scheduledTimer(withTimeInterval: refreshInterval, repeats: true) { [weak self] _ in
            Task { [weak self] in
                await self?.smartRefresh()
            }
        }
    }

    // MARK: - Detail Builds

    func fetchRecentBuilds(for project: BuildStatus) async throws -> [BuildStatus] {
        guard let accountId = workersViewModel.selectedAccountId else { return [] }
        let service = CloudflareService.shared

        if project.projectType == .pages {
            return try await service.fetchPagesDeployments(accountId: accountId, projectName: project.projectName, limit: 10)
                .map { $0.toBuildStatus(projectName: project.projectName) }
        }

        async let deploysResult = service.fetchWorkerDeployments(accountId: accountId, scriptName: project.projectName, limit: 10)

        var builds: [BuildStatus] = []
        if let tag = workersViewModel.workers.first(where: { $0.id == project.projectName })?.tag {
            do {
                builds = try await service.fetchWorkerBuilds(accountId: accountId, workerTag: tag, limit: 10)
                    .map { $0.toBuildStatus(workerName: project.projectName) }
            } catch CloudflareError.httpError(let code) where code == 401 || code == 403 {
                // No access to builds; the deployments are still worth showing.
            }
        }

        // Git builds deploy through wrangler too, so drop the deployments a listed
        // build already accounts for.
        let deployments = try await deploysResult
            .map { $0.toBuildStatus(workerName: project.projectName) }
            .filter { deployment in
                !builds.contains { $0.status == .success && $0.produced(deployment) }
            }
        return Array((builds + deployments).sorted { $0.finishedAt > $1.finishedAt }.prefix(10))
    }

    private func updateDerivedState(using builds: [BuildStatus]) {
        if builds.contains(where: isRecentFailure(_:)) {
            menuBarState = .failed
        } else if builds.contains(where: isActiveBuild(_:)) {
            menuBarState = .inProgress
        } else {
            menuBarState = .normal
        }
        updateActiveBuildPolling()
    }

    private func isRecentFailure(_ build: BuildStatus) -> Bool {
        build.status == .failure && Date().timeIntervalSince(build.createdAt) <= failureHighlightWindow
    }

    private func isActiveBuild(_ build: BuildStatus) -> Bool {
        build.status == .inProgress || build.status == .queued
    }
}
