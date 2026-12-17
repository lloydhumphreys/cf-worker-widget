import AppKit
import SwiftUI

/// The log of one build, opened at the first error.
struct BuildLogView: View {
    let build: BuildStatus

    @State private var lines: [String] = []
    @State private var error: String?
    @State private var isLoading = true

    var body: some View {
        Group {
            if isLoading {
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, minHeight: 40)
            } else if let error {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundColor(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            } else if lines.isEmpty {
                Text("No log")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            } else {
                logLines
            }
        }
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(.black.opacity(0.08)))
        .task(id: build.id) { await load() }
    }

    private var logLines: some View {
        let firstError = BuildLog.firstErrorIndex(in: lines)
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(lines.indices, id: \.self) { index in
                        Text(lines[index])
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(BuildLog.isError(lines[index]) ? .red : .primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(index)
                    }
                }
                .padding(8)
            }
            .frame(height: 180)
            .onAppear {
                proxy.scrollTo(firstError ?? lines.count - 1, anchor: firstError == nil ? .bottom : .top)
            }
        }
        .overlay(alignment: .topTrailing) {
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(lines.joined(separator: "\n"), forType: .string)
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 10, weight: .medium))
                    .padding(5)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5))
            }
            .buttonStyle(.plain)
            .foregroundColor(.secondary)
            .help("Copy Log")
            .padding(5)
        }
    }

    private func load() async {
        isLoading = true
        error = nil
        do {
            lines = BuildLog.clean(try await DataManager.shared.fetchBuildLog(for: build))
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
        isLoading = false
    }
}

enum BuildLog {
    /// Removes terminal color codes and blank lines.
    static func clean(_ lines: [String]) -> [String] {
        lines
            .map { $0.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression) }
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    static func firstErrorIndex(in lines: [String]) -> Int? {
        lines.firstIndex(where: isError)
    }

    /// "error" or "failed" as a word of its own, so file names such as
    /// `assets/error-page.js` don't count.
    static func isError(_ line: String) -> Bool {
        line.range(
            of: #"(^|[\s\[(✘✗×])([A-Za-z]*error|failed|failure)(?=$|[\s:\])!])"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
    }
}
