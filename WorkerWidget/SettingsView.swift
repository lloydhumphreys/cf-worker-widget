import SwiftUI
import ServiceManagement
import Sparkle

extension Notification.Name {
    static let apiKeyUpdated = Notification.Name("apiKeyUpdated")
}

struct SettingsView: View {
    @State private var apiKey: String = ""
    @State private var errorMessage: String?
    @StateObject private var workersViewModel = WorkersViewModel()
    
    var body: some View {
        TabView {
            ConnectionView(apiKey: $apiKey, errorMessage: $errorMessage, workersViewModel: workersViewModel)
                .tabItem {
                    Label("Cloudflare Connection", systemImage: "cloud")
                }
            
            WorkersView(viewModel: workersViewModel)
                .tabItem {
                    Label("Workers & Pages", systemImage: "server.rack")
                }

            DebugSettingsView()
                .tabItem {
                    Label("Debug", systemImage: "ladybug")
                }
        }
        .frame(width: 620, height: 460)
        .onAppear {
            loadApiKey()
            workersViewModel.activate()
            Task {
                await workersViewModel.loadAccounts()
            }
        }
        .onDisappear {
            workersViewModel.deactivate()
            Task {
                await DataManager.shared.refreshBuildHistory(force: true)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .apiKeyUpdated)) { _ in
            Task {
                await workersViewModel.loadAccounts()
            }
        }
        // Follow the picker in the build list.
        .onReceive(DataManager.shared.workersViewModel.$selectedAccountId) { accountId in
            guard let accountId, workersViewModel.isActive,
                  let current = workersViewModel.selectedAccountId, current != accountId else { return }
            Task { await workersViewModel.selectAccount(accountId) }
        }
    }
    
    private func loadApiKey() {
        guard KeychainManager.isApiKeyConfigured else {
            apiKey = ""
            return
        }
        do {
            apiKey = try KeychainManager.shared.getApiKey() ?? ""
        } catch {
            errorMessage = error.localizedDescription
            DiagnosticsManager.shared.recordError(error, category: "settings", message: "Failed to load API key from keychain")
        }
    }
}

struct ConnectionView: View {
    @Binding var apiKey: String
    @Binding var errorMessage: String?
    @ObservedObject var workersViewModel: WorkersViewModel
    @State private var refreshMinutes: Int = DataManager.shared.refreshIntervalMinutes
    @State private var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled

    var body: some View {
        Form {
            Section {
                HStack {
                    SecureField("Cloudflare API Key", text: $apiKey)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit {
                            saveApiKey()
                        }

                    Button("Save") {
                        saveApiKey()
                    }
                    .disabled(apiKey.isEmpty)
                }

                if !workersViewModel.accounts.isEmpty {
                    AccountPicker(viewModel: workersViewModel)
                }

                if let error = errorMessage {
                    Text(error)
                        .foregroundColor(.red)
                        .font(.caption)
                }
            } header: {
                Text("API Configuration")
            } footer: {
                Text("Your API key will be stored securely in the keychain.")
            }

            Section {
                Picker("Refresh Interval", selection: $refreshMinutes) {
                    Text("1 minute").tag(1)
                    Text("2 minutes").tag(2)
                    Text("5 minutes").tag(5)
                    Text("10 minutes").tag(10)
                    Text("15 minutes").tag(15)
                    Text("30 minutes").tag(30)
                }
                .onChange(of: refreshMinutes) { _, newValue in
                    DataManager.shared.refreshIntervalMinutes = newValue
                }
            } header: {
                Text("Auto Refresh")
            } footer: {
                Text("How often build history refreshes automatically. The refresh button always fetches immediately.")
            }

            Section {
                Toggle("Start at Login", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, newValue in
                        do {
                            if newValue {
                                try SMAppService.mainApp.register()
                            } else {
                                try SMAppService.mainApp.unregister()
                            }
                        } catch {
                            launchAtLogin = !newValue
                        }
                    }
            } footer: {
                Text("Automatically start WorkerWidget when you log in.")
            }

            Section {
                HStack {
                    CheckForUpdatesView()
                    Spacer()
                    Text(appVersionString)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } footer: {
                Text("Check for new versions of WorkerWidget.")
            }
        }
        .padding()
    }

    private var appVersionString: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "Version \(version) (\(build))"
    }

    private func saveApiKey() {
        do {
            try KeychainManager.shared.saveApiKey(apiKey)
            CloudflareService.shared.clearCachedApiKey()
            errorMessage = nil
            DiagnosticsManager.shared.log(.info, category: "settings", message: "Saved Cloudflare API key")

            // Launch skips the auto-refresh timer when no key exists, so
            // (re)start it here once the user has provided one.
            DataManager.shared.startPeriodicRefresh()

            // Trigger loading of accounts after successful save
            NotificationCenter.default.post(name: .apiKeyUpdated, object: nil)
            Task {
                await DataManager.shared.refreshBuildHistory(force: true)
            }
        } catch {
            errorMessage = error.localizedDescription
            DiagnosticsManager.shared.recordError(error, category: "settings", message: "Failed to save API key to keychain")
        }
    }
}

struct AccountPicker: View {
    @ObservedObject var viewModel: WorkersViewModel

    var body: some View {
        Picker("Account", selection: Binding(
            get: { viewModel.selectedAccountId },
            set: { newValue in
                guard let newValue, newValue != viewModel.selectedAccountId else { return }
                // Settings loads its own project lists.
                if viewModel !== DataManager.shared.workersViewModel {
                    Task { await viewModel.selectAccount(newValue) }
                }
                Task { await DataManager.shared.selectAccount(newValue) }
            }
        )) {
            ForEach(viewModel.accounts) { account in
                Text(account.name).tag(account.id as String?)
            }
        }
        .pickerStyle(.menu)
    }
}

struct WorkersView: View {
    @ObservedObject var viewModel: WorkersViewModel
    
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            // Account Picker
            if !viewModel.accounts.isEmpty {
                AccountPicker(viewModel: viewModel)
                    .padding(.horizontal)
            }
            
            // Enable/Disable All
            HStack {
                Button("Enable All") {
                    viewModel.setAllVisibility(true)
                }
                Button("Disable All") {
                    viewModel.setAllVisibility(false)
                }
            }
            .padding(.horizontal)
            
            // Unified List
            if viewModel.isLoading {
                ProgressView("Loading...")
                    .frame(maxWidth: .infinity, alignment: .center)
            } else if let error = viewModel.error {
                Text(error)
                    .foregroundColor(.red)
                    .padding()
            } else {
                List {
                    if !viewModel.workers.isEmpty {
                        Section(header: Text("Workers")) {
                            ForEach($viewModel.workers) { $worker in
                                HStack {
                                    Text(worker.id)
                                    Spacer()
                                    Toggle("", isOn: Binding(
                                        get: { worker.isVisible },
                                        set: { newValue in
                                            guard viewModel.isActive else { return }
                                            worker.isVisible = newValue
                                            AppPreferences.saveVisibilitySettings(
                                                workers: viewModel.workers,
                                                pagesProjects: viewModel.pagesProjects
                                            )
                                        }
                                    ))
                                    .disabled(!viewModel.isActive)
                                }
                            }
                        }
                    }
                    if !viewModel.pagesProjects.isEmpty {
                        Section(header: Text("Pages")) {
                            ForEach($viewModel.pagesProjects) { $project in
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(project.name)
                                        Text(project.subdomain)
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    Toggle("", isOn: Binding(
                                        get: { project.isVisible },
                                        set: { newValue in
                                            guard viewModel.isActive else { return }
                                            project.isVisible = newValue
                                            AppPreferences.saveVisibilitySettings(
                                                workers: viewModel.workers,
                                                pagesProjects: viewModel.pagesProjects
                                            )
                                        }
                                    ))
                                    .disabled(!viewModel.isActive)
                                }
                            }
                        }
                    }
                }
                .frame(maxHeight: .infinity)
            }
        }
        .padding(.vertical)
    }
}

// MARK: - Sparkle Update View

struct CheckForUpdatesView: View {
    @StateObject private var checkForUpdatesViewModel = CheckForUpdatesViewModel()

    var body: some View {
        Button("Check for Updates...") {
            (NSApp.delegate as? AppDelegate)?.updaterController.checkForUpdates(nil)
        }
        .disabled(!checkForUpdatesViewModel.canCheckForUpdates)
    }
}

final class CheckForUpdatesViewModel: ObservableObject {
    @Published var canCheckForUpdates = false
    private var observation: NSKeyValueObservation?

    init() {
        guard let updater = (NSApp.delegate as? AppDelegate)?.updaterController.updater else { return }
        observation = updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
            DispatchQueue.main.async {
                self?.canCheckForUpdates = updater.canCheckForUpdates
            }
        }
    }
}

#Preview {
    SettingsView()
}
