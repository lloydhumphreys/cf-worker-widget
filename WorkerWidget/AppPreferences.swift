import Foundation

enum AppPreferences {
    private static let userDefaults = UserDefaults.standard

    private static let workerVisibilityKey = "workerVisibilitySettings"
    private static let pagesVisibilityKey = "pagesVisibilitySettings"
    private static let selectedAccountIdKey = "selectedAccountId"
    private static let lastRefreshedAccountIdKey = "lastRefreshedAccountId"

    /// The account the user explicitly picked. Nil until they pick one.
    static var selectedAccountId: String? {
        get { userDefaults.string(forKey: selectedAccountIdKey) }
        set { userDefaults.set(newValue, forKey: selectedAccountIdKey) }
    }

    /// The account the cached builds and notification baseline belong to.
    static var lastRefreshedAccountId: String? {
        get { userDefaults.string(forKey: lastRefreshedAccountIdKey) }
        set { userDefaults.set(newValue, forKey: lastRefreshedAccountIdKey) }
    }

    static func applyWorkerVisibility(to workers: inout [Worker]) {
        let savedVisibility = userDefaults.dictionary(forKey: workerVisibilityKey) as? [String: Bool] ?? [:]

        for index in workers.indices {
            if let isVisible = savedVisibility[workers[index].id] {
                workers[index].isVisible = isVisible
            }
        }
    }

    static func applyPagesVisibility(to projects: inout [PagesProject]) {
        let savedVisibility = userDefaults.dictionary(forKey: pagesVisibilityKey) as? [String: Bool] ?? [:]

        for index in projects.indices {
            if let isVisible = savedVisibility[projects[index].id] {
                projects[index].isVisible = isVisible
            }
        }
    }

    static func applyVisibility(workers: inout [Worker], pagesProjects: inout [PagesProject]) {
        applyWorkerVisibility(to: &workers)
        applyPagesVisibility(to: &pagesProjects)
    }

    static func saveVisibilitySettings(workers: [Worker], pagesProjects: [PagesProject]) {
        // Merge into what's saved so other accounts' settings survive.
        let savedWorkers = userDefaults.dictionary(forKey: workerVisibilityKey) as? [String: Bool] ?? [:]
        let savedPages = userDefaults.dictionary(forKey: pagesVisibilityKey) as? [String: Bool] ?? [:]

        let workerVisibility = workers.reduce(into: savedWorkers) { result, worker in
            result[worker.id] = worker.isVisible
        }

        let pagesVisibility = pagesProjects.reduce(into: savedPages) { result, project in
            result[project.id] = project.isVisible
        }

        userDefaults.set(workerVisibility, forKey: workerVisibilityKey)
        userDefaults.set(pagesVisibility, forKey: pagesVisibilityKey)
    }
}
