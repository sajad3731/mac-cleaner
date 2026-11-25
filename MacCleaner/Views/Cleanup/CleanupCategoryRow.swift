import MacCleanerCore
import SwiftUI

struct CleanupCategoryRow: View {
    let category: CleanupCategoryResult
    let isExpanded: Bool
    let reduceMotion: Bool
    let onToggleExpand: () -> Void
    let onToggleCategory: (Bool) -> Void
    let onToggleItem: (String, Bool) -> Void
    let onUnlockHelper: (() -> Void)?

    init(
        category: CleanupCategoryResult,
        isExpanded: Bool,
        reduceMotion: Bool,
        onToggleExpand: @escaping () -> Void,
        onToggleCategory: @escaping (Bool) -> Void,
        onToggleItem: @escaping (String, Bool) -> Void,
        onUnlockHelper: (() -> Void)? = nil
    ) {
        self.category = category
        self.isExpanded = isExpanded
        self.reduceMotion = reduceMotion
        self.onToggleExpand = onToggleExpand
        self.onToggleCategory = onToggleCategory
        self.onToggleItem = onToggleItem
        self.onUnlockHelper = onUnlockHelper
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Button(action: onToggleExpand) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: isExpanded)
                        .frame(width: 16, height: 16)
                }
                .buttonStyle(.plain)
                .disabled(category.items.isEmpty)
                .opacity(category.items.isEmpty ? 0.25 : 1)
                .accessibilityLabel(isExpanded ? String(localized: "Collapse \(category.title)") : String(localized: "Expand \(category.title)"))

                Toggle(
                    isOn: Binding(
                        get: { category.isAllSelected },
                        set: { onToggleCategory($0) }
                    )
                ) {
                    EmptyView()
                }
                .toggleStyle(.checkbox)
                .disabled(category.accessState.isLocked || category.items.isEmpty)
                .accessibilityLabel(String(localized: "Select \(category.title)"))

                Image(systemName: category.symbolName)
                    .font(.title3)
                    .foregroundStyle(category.accessState.isLocked ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
                    .frame(width: 24)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(category.title)
                            .font(.headline)

                        if category.accessState.isLocked {
                            Image(systemName: "lock.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel(String(localized: "Locked"))
                        }
                    }

                    Text(category.accessState.lockReason ?? category.explanation)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 2) {
                    if case .requiresPrivilegedHelper = category.accessState, let onUnlockHelper {
                        Button(String(localized: "Install Helper"), action: onUnlockHelper)
                            .buttonStyle(.glass)
                            .controlSize(.small)
                    } else if case .helperNeedsApproval = category.accessState, let onUnlockHelper {
                        Button(String(localized: "Approve…"), action: onUnlockHelper)
                            .buttonStyle(.glass)
                            .controlSize(.small)
                    } else {
                        Text(category.totalBytes.formatted(.byteCount(style: .file)))
                            .font(.callout.weight(.semibold))
                            .monospacedDigit()
                            .contentTransition(reduceMotion ? .identity : .numericText())

                        if !category.items.isEmpty {
                            Text(String(localized: "\(category.selectedCount)/\(category.items.count) items"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
            .onTapGesture {
                if !category.items.isEmpty {
                    onToggleExpand()
                }
            }

            if isExpanded && !category.items.isEmpty {
                Divider()
                    .padding(.leading, 48)

                VStack(spacing: 0) {
                    ForEach(category.items) { item in
                        HStack(spacing: 10) {
                            Toggle(
                                isOn: Binding(
                                    get: { item.isSelected },
                                    set: { onToggleItem(item.id, $0) }
                                )
                            ) {
                                EmptyView()
                            }
                            .toggleStyle(.checkbox)
                            .accessibilityLabel(String(localized: "Select \(item.displayName)"))

                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.displayName)
                                    .font(.subheadline)
                                    .lineLimit(1)
                                Text(abbreviatedPath(item.path))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }

                            Spacer()

                            if let modDate = item.modifiedDate {
                                Text(modDate.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }

                            Text(item.sizeBytes.formatted(.byteCount(style: .file)))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 72, alignment: .trailing)
                        }
                        .padding(.leading, 48)
                        .padding(.trailing, 8)
                        .padding(.vertical, 6)
                    }
                }
            }
        }
    }

    private func abbreviatedPath(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}
