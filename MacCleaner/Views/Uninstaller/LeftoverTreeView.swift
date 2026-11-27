import AppKit
import MacCleanerCore
import SwiftUI

struct LeftoverTreeView: View {
    let selectedApps: [InstalledApp]
    let leftoversByAppID: [String: [LeftoverItem]]
    let helperStatus: HelperStatus
    let reduceMotion: Bool
    let onToggleLeftover: (String, String, Bool) -> Void
    let onToggleApp: (InstalledApp, Bool) -> Void

    @State private var collapsedCategories: Set<String> = []

    var body: some View {
        if selectedApps.isEmpty {
            VStack(spacing: 10) {
                Spacer()
                Image(systemName: "sidebar.right")
                    .font(.system(size: 32))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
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
                    let maybeLeftovers = leftoversByAppID[app.id]
                    Section {
                        // App bundle row itself. Unchecking it deselects the whole app.
                        HStack(spacing: 8) {
                            Toggle(
                                isOn: Binding(
                                    get: { true },
                                    set: { onToggleApp(app, $0) }
                                )
                            ) {
                                EmptyView()
                            }
                            .toggleStyle(.checkbox)
                            .accessibilityLabel(String(localized: "Select \(app.isRemoved ? app.name : app.bundleURL.lastPathComponent)"))
                            .help(
                                app.isRemoved
                                    ? String(localized: "The app is already deleted. Uncheck to keep its leftovers.")
                                    : String(localized: "The app is moved to the Trash. Uncheck to keep the app and deselect it.")
                            )

                            AppIconView(app: app, size: 18)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(app.isRemoved ? app.name : app.bundleURL.lastPathComponent)
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    if app.requiresAdminToRemove {
                                        rootLabel
                                    }
                                }
                                if app.isRemoved {
                                    Text(String(localized: "App already deleted · \(app.bundleIdentifier ?? "")"))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                } else {
                                    Text(abbreviatedPath(app.bundleURL.path))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .help(app.bundleURL.path)
                                }
                            }
                            Spacer(minLength: 8)
                            if !app.isRemoved {
                                confidenceBadge(.high)
                                Text(app.bundleSizeBytes.formatted(.byteCount(style: .file)))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .frame(minWidth: 68, alignment: .trailing)
                            }
                        }
                        .accessibilityElement(children: .combine)

                        if let appLeftovers = maybeLeftovers {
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
                                                    .lineLimit(1)
                                                    .fixedSize(horizontal: true, vertical: false)
                                                    .contentTransition(reduceMotion ? .identity : .numericText())
                                            }
                                        }
                                    }
                                }
                            }
                        } else {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text(String(localized: "Scanning leftovers…"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } header: {
                        HStack(spacing: 6) {
                            Text(app.name)
                                .lineLimit(1)
                            if let bundleID = app.bundleIdentifier {
                                Text("(\(bundleID))")
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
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
            .accessibilityValue(
                item.kind == .packageReceipt
                    ? abbreviatedPath(item.path)
                    : "\(item.sizeBytes.formatted(.byteCount(style: .file))), \(abbreviatedPath(item.path))"
            )

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.displayName)
                        .font(.subheadline)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if item.requiresHelper {
                        rootLabel
                    }
                }
                Text(abbreviatedPath(item.path))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.path)
            }

            Spacer(minLength: 8)

            confidenceBadge(item.confidence)

            if item.kind != .packageReceipt {
                Text(item.sizeBytes.formatted(.byteCount(style: .file)))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minWidth: 68, alignment: .trailing)
            }
        }
        .padding(.vertical, 2)
    }

    private var rootLabel: some View {
        Label(String(localized: "Root"), systemImage: helperStatus == .installed ? "key" : "lock.fill")
            .font(.caption2)
            .foregroundStyle(.secondary)
            .help(
                helperStatus == .installed
                    ? String(localized: "Owned by the system. Removed by the privileged helper.")
                    : String(localized: "Owned by the system. You will be asked for an administrator password once.")
            )
    }

    private func confidenceBadge(_ confidence: LeftoverConfidence) -> some View {
        Text(confidence == .high ? String(localized: "High") : String(localized: "Low"))
            .font(.caption2.weight(.medium))
            .foregroundStyle(confidence == .high ? Color.accentColor : .secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(
                confidence == .high ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.14),
                in: Capsule()
            )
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
