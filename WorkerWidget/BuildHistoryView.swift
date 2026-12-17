import SwiftUI

struct BuildHistoryView: View {
    @State private var selectedProject: BuildStatus?
    @State private var detailBuilds: [BuildStatus] = []
    @State private var loadingDetail = false
    @State private var detailError: String?
    /// Failed builds whose log is open.
    @State private var openLogs: Set<String> = []
    /// The build a retry or cancel is being sent for.
    @State private var pendingActionId: String?
    @State private var actionError: String?
    @StateObject private var dataManager = DataManager.shared
    @StateObject private var networkMonitor = NetworkMonitor.shared
    @Environment(\.openSettings) private var openSettings

    /// Opens the Settings window and brings the app forward. As an accessory
    /// (LSUIElement) app we never auto-activate, so without this the Settings
    /// window opens behind whatever app is frontmost.
    private func showSettings() {
        NSApp.activate(ignoringOtherApps: true)
        openSettings()
    }

    /// Inline, dismissible banner for a failed refresh or build action. Mirrors
    /// the offline-badge styling.
    @ViewBuilder
    private func errorBanner(_ message: String, onDismiss: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10, weight: .semibold))
            Text(message)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
            }
            .buttonStyle(.plain)
            .help("Dismiss")
        }
        .foregroundColor(.orange)
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.1))
    }

    var body: some View {
        VStack(spacing: 0) {
            // Toolbar
            HStack(spacing: 12) {
                if selectedProject != nil {
                    Button(action: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            closeDetail()
                        }
                    }) {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 11, weight: .semibold))
                            Text("Back")
                                .font(.system(size: 12, weight: .medium))
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(.secondary)

                    Spacer()
                } else {
                    ZStack {
                        if dataManager.isLoading {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Button(action: {
                                Task {
                                    await dataManager.refreshBuildHistory(force: true)
                                }
                            }) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 13, weight: .medium))
                            }
                            .buttonStyle(.plain)
                            .foregroundColor(.secondary)
                        }
                    }
                    .frame(width: 16, height: 16)

                    Spacer()
                }

                if !networkMonitor.isOnline {
                    HStack(spacing: 4) {
                        Image(systemName: "wifi.slash")
                            .font(.system(size: 10, weight: .semibold))
                        Text("Offline")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundColor(.orange)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        Capsule()
                            .fill(.orange.opacity(0.15))
                    )
                    .help("No internet connection — showing cached data")
                }

                Button(action: showSettings) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 13, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundColor(.secondary)
            }
            .overlay {
                if selectedProject == nil {
                    ToolbarAccountPicker(viewModel: dataManager.workersViewModel)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            // Non-fatal refresh error (only in list view, with cached data present).
            if selectedProject == nil,
               let bannerMessage = dataManager.lastRefreshError,
               !dataManager.buildHistory.isEmpty {
                errorBanner(bannerMessage) { dataManager.dismissRefreshError() }
            }

            if selectedProject != nil, let actionError {
                errorBanner(actionError) { self.actionError = nil }
            }

            if selectedProject != nil {
                BuildHistoryRow(buildStatus: detailBuilds.first ?? selectedProject!)
                    .padding(.horizontal, 6)
            }

            // Content
            if selectedProject != nil {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        detailContent
                    }
                    .background(listContainerBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(.white.opacity(0.25), lineWidth: 0.5)
                    )
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                }
            } else if !hasApiKey {
                listContent
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        listContent
                    }
                    .background(listContainerBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(.white.opacity(0.25), lineWidth: 0.5)
                    )
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            ZStack {
                Rectangle().fill(.ultraThinMaterial)
                LinearGradient(
                    colors: [.white.opacity(0.18), .white.opacity(0.04)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }
        }
        // Keep the open project in step with the list: a build finishing or a new
        // one starting reloads it.
        .onChange(of: currentDetailKey) { old, new in
            guard old != nil, new != nil, let selectedProject else { return }
            Task { await loadDetail(for: selectedProject) }
        }
        // The open project belongs to the previous account.
        .onReceive(dataManager.workersViewModel.$selectedAccountId.removeDuplicates().dropFirst()) { _ in
            closeDetail()
        }
    }

    // MARK: - List Content

    private var listContainerBackground: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(.white.opacity(0.20))
    }

    private var hasApiKey: Bool {
        KeychainManager.isApiKeyConfigured
    }

    @ViewBuilder
    private var listContent: some View {
        if !hasApiKey {
            VStack(spacing: 12) {
                Image(systemName: "cloud")
                    .font(.system(size: 28, weight: .light))
                    .foregroundColor(.secondary)
                Text("Connect your Cloudflare account")
                    .font(.system(size: 13, weight: .medium))
                Text("Create a custom API token with these permissions:")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)

                VStack(alignment: .leading, spacing: 2) {
                    Label("Workers Scripts — Read", systemImage: "checkmark.circle.fill")
                    Label("Workers Builds Configuration — Edit", systemImage: "checkmark.circle.fill")
                    Label("Cloudflare Pages — Edit", systemImage: "checkmark.circle.fill")
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.secondary)

                HStack(spacing: 8) {
                    Button("Create Token") {
                        if let url = URL(string: "https://dash.cloudflare.com/profile/api-tokens") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    Button("Add API Key", action: showSettings)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if dataManager.isLoading && dataManager.buildHistory.isEmpty {
            VStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Loading...")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 40)
        } else if let error = dataManager.error, dataManager.buildHistory.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 20, weight: .light))
                    .foregroundColor(.orange)
                Text(error)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 40)
        } else if dataManager.buildHistory.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "tray")
                    .font(.system(size: 20, weight: .light))
                    .foregroundColor(.secondary)
                Text("No build history")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 40)
        } else {
            let items = Array(dataManager.buildHistory.prefix(14))
            ForEach(Array(items.enumerated()), id: \.element.id) { index, buildStatus in
                BuildHistoryRow(buildStatus: buildStatus)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        openDetail(for: buildStatus)
                    }
                if index < items.count - 1 {
                    Divider().opacity(0.35)
                }
            }
        }
    }

    // MARK: - Detail Content

    @ViewBuilder
    private var detailContent: some View {
        if loadingDetail {
            VStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Loading builds...")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 40)
        } else if let detailError {
            VStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 20, weight: .light))
                    .foregroundColor(.orange)
                Text(detailError)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 40)
        } else if detailBuilds.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "tray")
                    .font(.system(size: 20, weight: .light))
                    .foregroundColor(.secondary)
                Text("No builds found")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 40)
        } else {
            ForEach(Array(detailBuilds.enumerated()), id: \.element.id) { index, build in
                let showsLog = build.status == .failure && build.hasBuildLog
                VStack(spacing: 0) {
                    DetailBuildRow(
                        build: build,
                        isBusy: pendingActionId == build.id,
                        // Retrying an older build would put old code live.
                        onRetry: index == 0 && build.canRetry ? { perform(build) { try await dataManager.retry(build) } } : nil,
                        onCancel: build.canCancel ? { perform(build) { try await dataManager.cancel(build) } } : nil,
                        onOpen: { openBuildInBrowser(build) }
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if showsLog {
                            openLogs.formSymmetricDifference([build.id])
                        } else {
                            openBuildInBrowser(build)
                        }
                    }

                    if showsLog && openLogs.contains(build.id) {
                        BuildLogView(build: build)
                            .padding(.horizontal, 10)
                            .padding(.bottom, 8)
                    }
                }
                if index < detailBuilds.count - 1 {
                    Divider().opacity(0.35)
                }
            }
        }
    }

    // MARK: - Detail Loading

    /// Identifies the open project's latest build and its status.
    private var currentDetailKey: String? {
        guard let selectedProject,
              let current = dataManager.buildHistory.first(where: { $0.projectKey == selectedProject.projectKey })
        else { return nil }
        return "\(current.id)_\(current.status.rawValue)"
    }

    private func openDetail(for project: BuildStatus) {
        selectedProject = project
        detailBuilds = []
        openLogs = []
        loadingDetail = true
        Task { await loadDetail(for: project) }
    }

    private func closeDetail() {
        selectedProject = nil
        detailBuilds = []
        detailError = nil
        actionError = nil
        openLogs = []
    }

    private func loadDetail(for project: BuildStatus) async {
        let result: Result<[BuildStatus], Error>
        do {
            result = .success(try await dataManager.fetchRecentBuilds(for: project))
        } catch {
            result = .failure(error)
        }
        // Only apply if the user hasn't navigated away
        guard selectedProject?.projectKey == project.projectKey else { return }

        loadingDetail = false
        switch result {
        case .success(let builds):
            // Open the log of a build that has just turned out to have failed.
            if let latest = builds.first, latest.status == .failure,
               detailBuilds.first?.id != latest.id || detailBuilds.first?.status != .failure {
                openLogs.insert(latest.id)
            }
            detailBuilds = builds
            detailError = nil
        case .failure(let error):
            detailError = detailBuilds.isEmpty ? error.localizedDescription : nil
        }
    }

    private func perform(_ build: BuildStatus, action: @escaping () async throws -> Void) {
        guard pendingActionId == nil else { return }
        pendingActionId = build.id
        actionError = nil
        Task {
            defer { pendingActionId = nil }
            do {
                try await action()
                if let selectedProject { await loadDetail(for: selectedProject) }
            } catch {
                actionError = error.localizedDescription
            }
        }
    }

    private func formatRelativeTime(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    private func openBuildInBrowser(_ build: BuildStatus) {
        guard let accountId = dataManager.workersViewModel.selectedAccountId else { return }
        if let url = BuildDestination.dashboardURL(for: build, accountId: accountId) {
            NSWorkspace.shared.open(url)
        }
    }

}

// MARK: - Toolbar Account Picker

private struct ToolbarAccountPicker: View {
    @ObservedObject var viewModel: WorkersViewModel

    var body: some View {
        if viewModel.accounts.count > 1 {
            AccountPicker(viewModel: viewModel)
                .labelsHidden()
                .buttonStyle(.borderless)
                .controlSize(.small)
                .fixedSize()
                .frame(maxWidth: 190)
        }
    }
}

// MARK: - Build History Row (summary)

struct BuildHistoryRow: View {
    let buildStatus: BuildStatus

    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(buildStatus.projectName)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .lineLimit(1)

                Spacer()

                HStack(spacing: 5) {
                    statusIcon(for: buildStatus.status)
                    Text(buildStatus.status.displayName(for: buildStatus.projectType))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(statusColor(for: buildStatus.status))
                }
            }

            if let message = buildStatus.commitMessage, !message.starts(with: "Build ") {
                Text(message)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }

            HStack(spacing: 8) {
                if let branch = buildStatus.branch {
                    HStack(spacing: 3) {
                        Image(systemName: branch.lowercased() == "wrangler" ? "terminal" : "arrow.branch")
                            .font(.system(size: 9, weight: .medium))
                        Text(branch)
                            .font(.system(size: 10, weight: .medium))
                    }
                    .foregroundColor(branch.lowercased() == "wrangler" ? .orange : .purple)
                    .opacity(0.8)
                }

                if let commitHash = buildStatus.commitHash {
                    Text(String(commitHash.prefix(7)))
                        .font(.system(size: 10, weight: .regular, design: .monospaced))
                        .foregroundColor(.secondary)
                }

                Spacer()

                Text(formatRelativeTime(buildStatus.createdAt))
                    .font(.system(size: 10, weight: .regular))
                    .foregroundColor(.secondary.opacity(0.7))
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, 10)
        .background(
            Rectangle()
                .fill(.white.opacity(isHovered ? 0.14 : 0))
        )
        .help(buildStatus.commitMessage ?? "")
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) {
                isHovered = hovering
            }
        }
    }

    private func formatRelativeTime(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

// MARK: - Detail Build Row

struct DetailBuildRow: View {
    let build: BuildStatus
    var isBusy = false
    var onRetry: (() -> Void)?
    var onCancel: (() -> Void)?
    let onOpen: (() -> Void)?

    @State private var isHovered = false

    private var commitLabel: String {
        if let msg = build.commitMessage, !msg.starts(with: "Build ") {
            return msg
        }
        return build.status.displayName(for: build.projectType)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            statusIcon(for: build.status)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline) {
                    Text(commitLabel)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(2)
                        .foregroundColor(.primary)

                    Spacer(minLength: 8)

                    Text(formatRelativeTime(build.createdAt))
                        .font(.system(size: 10))
                        .foregroundColor(.secondary.opacity(0.7))
                        .layoutPriority(1)
                }

                HStack(spacing: 8) {
                    if let branch = build.branch {
                        HStack(spacing: 3) {
                            Image(systemName: branch.lowercased() == "wrangler" ? "terminal" : "arrow.branch")
                                .font(.system(size: 9, weight: .medium))
                            Text(branch)
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundColor(branch.lowercased() == "wrangler" ? .orange : .purple)
                        .opacity(0.8)
                    }

                    if let commitHash = build.commitHash {
                        Text(String(commitHash.prefix(7)))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.secondary)
                    }

                    Spacer()

                    if let completedAt = build.completedAt {
                        let duration = completedAt.timeIntervalSince(build.createdAt)
                        if duration > 0 {
                            Text(formatDuration(duration))
                                .font(.system(size: 10))
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }

            if isBusy {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.7)
                    .frame(width: 12, height: 12)
            } else if let onRetry {
                Button(action: onRetry) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundColor(.secondary)
                .help("Retry")
            } else if let onCancel {
                Button(action: onCancel) {
                    Image(systemName: "stop.circle")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundColor(.secondary)
                .help("Cancel")
            }

            if let onOpen {
                Button(action: onOpen) {
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundColor(.secondary)
                .help("Open in Cloudflare")
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 10)
        .background(
            Rectangle()
                .fill(.white.opacity(isHovered ? 0.14 : 0))
        )
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) {
                isHovered = hovering
            }
        }
    }

    private func formatRelativeTime(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    private func formatDuration(_ seconds: TimeInterval) -> String {
        let s = Int(seconds)
        if s < 60 { return "\(s)s" }
        return "\(s / 60)m \(s % 60)s"
    }
}

// MARK: - Shared Helpers

func statusIcon(for statusType: BuildStatus.BuildStatusType?) -> some View {
    Group {
        switch statusType {
        case .success:
            Image(systemName: "checkmark.circle.fill")
                .foregroundColor(.green)
        case .failure:
            Image(systemName: "xmark.circle.fill")
                .foregroundColor(.red)
        case .inProgress:
            ProgressView()
                .controlSize(.small)
                .scaleEffect(0.7)
                .frame(width: 12, height: 12)
        case .canceled:
            Image(systemName: "minus.circle.fill")
                .foregroundColor(.secondary)
        case .queued:
            Image(systemName: "clock.fill")
                .foregroundColor(.secondary)
        default:
            Image(systemName: "questionmark.circle")
                .foregroundColor(.secondary)
        }
    }
    .font(.system(size: 12))
}

func statusColor(for statusType: BuildStatus.BuildStatusType?) -> Color {
    guard let statusType = statusType else { return .secondary }
    switch statusType {
    case .success: return .green
    case .failure: return .red
    case .inProgress: return .blue
    case .canceled: return .secondary
    case .queued: return .orange
    }
}

#Preview("Build History") {
    BuildHistoryView()
        .frame(width: 400, height: 500)
}

#if DEBUG
#Preview("Offline") {
    let _ = NetworkMonitor.shared.setOnlineForPreview(false)
    BuildHistoryView()
        .frame(width: 400, height: 500)
}
#endif

#Preview("Rows") {
    let now = Date()
    let samples: [BuildStatus] = [
        BuildStatus(
            id: "1", projectId: "api-worker", projectName: "api-worker",
            projectType: .worker, status: .success,
            createdAt: now.addingTimeInterval(-300),
            completedAt: now.addingTimeInterval(-270),
            environment: "production", deploymentId: "1",
            commitHash: "a1b2c3d4e5f6", branch: "main",
            commitMessage: "Fix rate limiting on auth endpoint"
        ),
        BuildStatus(
            id: "2", projectId: "marketing-site", projectName: "marketing-site",
            projectType: .pages, status: .failure,
            createdAt: now.addingTimeInterval(-1800),
            completedAt: now.addingTimeInterval(-1750),
            environment: "production", deploymentId: "2",
            commitHash: "9f8e7d6c5b4a", branch: "preview/redesign",
            commitMessage: "Try new hero section layout"
        ),
        BuildStatus(
            id: "3", projectId: "edge-router", projectName: "edge-router",
            projectType: .worker, status: .inProgress,
            createdAt: now.addingTimeInterval(-30),
            completedAt: nil,
            environment: "production", deploymentId: "3",
            commitHash: "1122334455", branch: "wrangler",
            commitMessage: nil
        ),
        BuildStatus(
            id: "4", projectId: "docs", projectName: "docs",
            projectType: .pages, status: .queued,
            createdAt: now.addingTimeInterval(-5),
            completedAt: nil,
            environment: "production", deploymentId: "4",
            commitHash: "deadbeef00", branch: "main",
            commitMessage: "Add migration guide for v2"
        ),
    ]

    return VStack(spacing: 8) {
        ForEach(samples) { sample in
            BuildHistoryRow(buildStatus: sample)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(.white.opacity(0.65))
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(.ultraThinMaterial)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(.white.opacity(0.5), lineWidth: 0.5)
                        )
                        .shadow(color: .black.opacity(0.05), radius: 4, y: 1)
                )
        }
    }
    .padding(16)
    .frame(width: 400)
    .background(
        LinearGradient(
            colors: [.blue.opacity(0.4), .purple.opacity(0.3), .pink.opacity(0.2)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    )
}
