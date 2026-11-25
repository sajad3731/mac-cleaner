import MacCleanerCore
import SwiftUI

struct LeftoverTreeView: View {
    let selectedApps: [InstalledApp]
    let leftoversByAppID: [String: [LeftoverItem]]
    let helperStatus: HelperStatus
    let reduceMotion: Bool
    let onToggleLeftover: (String, String, Bool) -> Void

    @State private var collapsedCategories: Set<String> = []

    var body: some View {
        if selectedApps.isEmpty {
            VStack(spacing: 10) {
                Spacer()
                Image(systemName: "sidebar.right")
                    .font(.system(size: 32))
                    .foregroundStyle(.secondary)
                Text(String(localized: "Select an application to inspect its leftover files."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Spacer()
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(selectedApps) { app in
                    let appLeftovers = leftoversByAppID[app.id] ?? []
                    Section {
                        // App bundle row itself
                        HStack(spacing: 10) {
                            Image(systemName: "app.dashed")
                                .foregroundStyle(.tint)
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(app.bundleURL.lastPathComponent)
                                    .font(.subheadline.weight(.medium))
                                Text(abbreviatedPath(app.bundleURL.path))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            confidenceBadge(.high)
                            Text(app.bundleSizeBytes.formatted(.byteCount(style: .file)))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        if appLeftovers.isEmpty {
                            Text(String(localized: "No leftover support files found."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            let grouped = Dictionary(grouping: appLeftovers, by: \.category)
                            ForEach(LeftoverCategory.allCases) { category in
                                if let categoryItems = grouped[category], !categoryItems.isEmpty {
                                    let catKey = "\(app.id):\(category.id)"
                                    DisclosureGroup(
                                        isExpanded: Binding(
                                            get: { !collapsedCategories.contains(catKey) },
                                            set: { expanded in
                                                if expanded {
                                                    collapsedCategories.remove(catKey)
                                                } else {
                                                    collapsedCategories.insert(catKey)
                                                }
                                            }
                                        )
                                    ) {
                                        ForEach(categoryItems) { item in
                                            leftoverItemRow(item, appID: app.id)
                                        }
                                    } label: {
                                        HStack {
                                            Text(category.title)
                                                .font(.subheadline.weight(.semibold))
                                            Spacer()
                                            let sum = categoryItems.filter(\.isSelected).reduce(Int64(0)) { $0 + $1.sizeBytes }
                                            Text(sum.formatted(.byteCount(style: .file)))
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                                .contentTransition(reduceMotion ? .identity : .numericText())
                                        }
                                    }
                                }
                            }
                        }
                    } header: {
                        HStack {
                            Text(app.name)
                            if let bundleID = app.bundleIdentifier {
                                Text("(\(bundleID))")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .listStyle(.inset)
        }
    }

    private func leftoverItemRow(_ item: LeftoverItem, appID: String) -> some View {
        HStack(spacing: 8) {
            Toggle(
                isOn: Binding(
                    get: { item.isSelected },
                    set: { onToggleLeftover(appID, item.id, $0) }
                )
            ) {
                EmptyView()
            }
            .toggleStyle(.checkbox)
            .accessibilityLabel(String(localized: "Select \(item.displayName)"))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.displayName)
                        .font(.subheadline)
                        .lineLimit(1)

                    if item.requiresHelper {
                        Label(String(localized: "Root"), systemImage: helperStatus == .installed ? "key" : "lock.fill")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Text(abbreviatedPath(item.path))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer()

            confidenceBadge(item.confidence)

            if item.kind != .packageReceipt {
                Text(item.sizeBytes.formatted(.byteCount(style: .file)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 68, alignment: .trailing)
            }
        }
        .padding(.vertical, 2)
    }

    private func confidenceBadge(_ confidence: LeftoverConfidence) -> some View {
        Text(confidence == .high ? String(localized: "High") : String(localized: "Low"))
            .font(.caption2.weight(.medium))
            .foregroundStyle(confidence == .high ? Color.accentColor : .secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .glassEffect(.regular, in: Capsule())
            .accessibilityLabel(
                confidence == .high
                    ? String(localized: "High confidence match")
                    : String(localized: "Low confidence match")
            )
    }

    private func abbreviatedPath(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}
