import Foundation

@MainActor
class WorkersViewModel: ObservableObject {
    @Published var accounts: [CFAccount] = []
    @Published var selectedAccountId: String? = nil
    @Published var workers: [Worker] = []
    @Published var pagesProjects: [PagesProject] = []
    @Published var isLoading = false
    @Published var error: String?
    @Published var isActive: Bool = true
    
    func activate() {
        isActive = true
    }

    /// Switches account, remembers the choice for the build list, and loads its
    /// projects.
    func selectAccount(_ accountId: String) async {
        AppPreferences.selectedAccountId = accountId
        selectedAccountId = accountId
        workers = []
        pagesProjects = []
        await loadWorkers(for: accountId)
        guard selectedAccountId == accountId else { return }
        await loadPagesProjects(for: accountId)
    }

    func deactivate() {
        isActive = false
        // Clear data to prevent stale state
        workers = []
        pagesProjects = []
        error = nil
    }
    
    /// Loads accounts and selects one. When `thenLoadProjects` is true (the
    /// default, used by Settings) it also fetches that account's workers and
    /// pages. DataManager passes `false` and fetches those itself once, to avoid
    /// fetching the workers/pages lists twice per refresh.
    func loadAccounts(thenLoadProjects: Bool = true) async {
        guard isActive else { return }
        isLoading = true
        error = nil

        do {
            accounts = try await CloudflareService.shared.fetchAccounts()
            guard isActive else { return }

            let preferredAccountId = await resolveAccountId()
            guard isActive else { return }

            if let preferredAccountId {
                selectedAccountId = preferredAccountId
                if thenLoadProjects {
                    await loadWorkers(for: preferredAccountId)
                    await loadPagesProjects(for: preferredAccountId)
                }
            }
        } catch {
            guard isActive else { return }
            self.error = error.localizedDescription
            DiagnosticsManager.shared.recordError(error, category: "workers", message: "Failed to load Cloudflare accounts")
        }

        guard isActive else { return }
        isLoading = false
    }
    
    /// The saved choice wins. Without one, stay on the account used last time,
    /// moving to the first account with projects only if that one is empty. The
    /// API's account order is arbitrary, so it can't decide this alone.
    private func resolveAccountId() async -> String? {
        let ids = accounts.map(\.id)
        if let saved = AppPreferences.selectedAccountId, ids.contains(saved) {
            return saved
        }
        if let current = selectedAccountId, ids.contains(current),
           !workers.isEmpty || !pagesProjects.isEmpty {
            return current
        }
        guard ids.count > 1 else { return ids.first }

        let previous = AppPreferences.lastRefreshedAccountId.flatMap { ids.contains($0) ? $0 : nil }
        let candidates = [previous].compactMap { $0 } + ids.filter { $0 != previous }

        for id in candidates {
            do {
                if try await !CloudflareService.shared.fetchWorkers(accountId: id).isEmpty { return id }
                if try await !CloudflareService.shared.fetchPagesProjects(accountId: id).isEmpty { return id }
            } catch {
                // A failed lookup doesn't mean the account is empty.
                if id == previous { return id }
            }
        }
        return candidates.first
    }

    func loadWorkers(for accountId: String) async {
        guard isActive else { return }
        isLoading = true
        error = nil
        do {
            var loadedWorkers = try await CloudflareService.shared.fetchWorkers(accountId: accountId)
            guard selectedAccountId == accountId else { return }
            AppPreferences.applyWorkerVisibility(to: &loadedWorkers)
            workers = loadedWorkers
        } catch {
            guard isActive else { return }
            self.error = error.localizedDescription
            DiagnosticsManager.shared.recordError(
                error,
                category: "workers",
                message: "Failed to load Workers",
                metadata: ["accountId": accountId]
            )
        }
        guard isActive else { return }
        isLoading = false
    }
    
    func loadPagesProjects(for accountId: String) async {
        guard isActive else { return }
        isLoading = true
        error = nil
        do {
            var loadedPagesProjects = try await CloudflareService.shared.fetchPagesProjects(accountId: accountId)
            guard selectedAccountId == accountId else { return }
            AppPreferences.applyPagesVisibility(to: &loadedPagesProjects)
            pagesProjects = loadedPagesProjects
        } catch {
            guard isActive else { return }
            self.error = error.localizedDescription
            DiagnosticsManager.shared.recordError(
                error,
                category: "workers",
                message: "Failed to load Pages projects",
                metadata: ["accountId": accountId]
            )
        }
        guard isActive else { return }
        isLoading = false
    }

    func setAllVisibility(_ isVisible: Bool) {
        for i in workers.indices {
            workers[i].isVisible = isVisible
        }

        for i in pagesProjects.indices {
            pagesProjects[i].isVisible = isVisible
        }

        AppPreferences.saveVisibilitySettings(workers: workers, pagesProjects: pagesProjects)
    }
}
