import AppKit
import MacCleanerCore
import SwiftUI

struct PerformanceView: View {
    @Bindable var appState: AppState

    private var viewModel: PerformanceViewModel { appState.performanceViewModel }

    var body: some View {
        Group {
            if let snapshot = viewModel.snapshot {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        overview(snapshot)
                        processSection
                    }
                    .padding()
                }
            } else {
                ProgressView(String(localized: "Measuring…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(String(localized: "Performance"))
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    viewModel.freeMemory(maintenance: appState.maintenanceViewModel, isDryRun: appState.isDryRun)
                } label: {
                    Label(String(localized: "Free Up RAM"), systemImage: "memorychip")
                }
                .disabled(appState.maintenanceViewModel.isBusy)
                .help(String(localized: "Runs purge as administrator to free inactive memory"))
            }
        }
        .confirmationDialog(
            quitTitle,
            isPresented: Binding(
                get: { viewModel.quitRequest != nil },
                set: { if !$0 { viewModel.quitRequest = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button(viewModel.quitRequest?.force == true ? String(localized: "Force Quit") : String(localized: "Quit"), role: .destructive) {
                viewModel.confirmQuit()
            }
            Button(String(localized: "Cancel"), role: .cancel) { viewModel.quitRequest = nil }
        } message: {
            Text(viewModel.quitRequest?.force == true
                 ? String(localized: "Unsaved changes in it are lost.")
                 : String(localized: "Apps are asked to quit and may ask you to save first."))
        }
        .alert(
            String(localized: "Performance"),
            isPresented: Binding(
                get: { viewModel.alertMessage != nil },
                set: { if !$0 { viewModel.alertMessage = nil } }
            )
        ) {
            Button(String(localized: "OK"), role: .cancel) { viewModel.alertMessage = nil }
        } message: {
            Text(viewModel.alertMessage ?? "")
        }
        .onAppear { viewModel.startSampling() }
        .onDisappear { viewModel.stopSampling() }
    }

    private var quitTitle: String {
        guard let request = viewModel.quitRequest else { return "" }
        return request.force
            ? String(localized: "Force quit \(request.process.name)?")
            : String(localized: "Quit \(request.process.name)?")
    }

    // MARK: - Overview

    private func overview(_ snapshot: PerformanceSnapshot) -> some View {
        let memory = snapshot.memory
        let cpu = snapshot.cpu
        return Grid(horizontalSpacing: 16, verticalSpacing: 16) {
            GridRow {
                gauge(
                    title: String(localized: "Memory"),
                    value: memory.usedFraction,
                    primary: "\(memory.usedBytes.formatted(.byteCount(style: .memory))) of \(memory.totalBytes.formatted(.byteCount(style: .memory)))",
                    detail: memoryDetail(memory),
                    tint: pressureTint(memory.pressure)
                )
                gauge(
                    title: String(localized: "CPU"),
                    value: cpu.busyFraction,
                    primary: cpu.busyFraction.formatted(.percent.precision(.fractionLength(0))),
                    detail: String(localized: "User \(cpu.userFraction.formatted(.percent.precision(.fractionLength(0)))) · System \(cpu.systemFraction.formatted(.percent.precision(.fractionLength(0)))) · Load \(cpu.loadAverage.0.formatted(.number.precision(.fractionLength(2)))) on \(cpu.coreCount) cores"),
                    tint: cpu.busyFraction > 0.85 ? .orange : .accentColor
                )
            }
            GridRow {
                stat(
                    title: String(localized: "Memory pressure"),
                    value: pressureTitle(memory.pressure),
                    tint: pressureTint(memory.pressure)
                )
                stat(
                    title: String(localized: "Swap used"),
                    value: memory.swapTotalBytes == 0
                        ? String(localized: "None")
                        : "\(memory.swapUsedBytes.formatted(.byteCount(style: .memory))) of \(memory.swapTotalBytes.formatted(.byteCount(style: .memory)))",
                    tint: memory.swapUsedBytes > memory.totalBytes / 4 ? .orange : nil
                )
            }
            GridRow {
                stat(title: String(localized: "Uptime"), value: uptimeText(snapshot.uptime), tint: snapshot.uptime > 14 * 86_400 ? .orange : nil)
                stat(
                    title: String(localized: "Last Free Up RAM"),
                    value: viewModel.freedMemoryBytes.map { $0 > 0 ? String(localized: "Freed \($0.formatted(.byteCount(style: .memory)))") : String(localized: "Nothing to free") }
                        ?? (appState.maintenanceViewModel.isRunning(.freeMemory) ? String(localized: "Running…") : "—"),
                    tint: nil
                )
            }
        }
    }

    private func memoryDetail(_ memory: MemoryStats) -> String {
        let app = memory.appBytes.formatted(.byteCount(style: .memory))
        let wired = memory.wiredBytes.formatted(.byteCount(style: .memory))
        let compressed = memory.compressedBytes.formatted(.byteCount(style: .memory))
        let cached = memory.cachedBytes.formatted(.byteCount(style: .memory))
        return String(localized: "Apps \(app) · Wired \(wired) · Compressed \(compressed) · Cached files \(cached)")
    }

    private func gauge(title: String, value: Double, primary: String, detail: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            Text(primary).font(.title2.monospacedDigit().weight(.semibold))
            ProgressView(value: value)
                .tint(tint)
                .accessibilityLabel(title)
                .accessibilityValue(value.formatted(.percent.precision(.fractionLength(0))))
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14))
    }

    private func stat(title: String, value: String, tint: Color?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value)
                .font(.headline.monospacedDigit())
                .foregroundStyle(tint ?? .primary)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12))
    }

    private func pressureTitle(_ pressure: MemoryStats.Pressure) -> String {
        switch pressure {
        case .normal: return String(localized: "Normal")
        case .warning: return String(localized: "High")
        case .critical: return String(localized: "Critical")
        }
    }

    private func pressureTint(_ pressure: MemoryStats.Pressure) -> Color {
        switch pressure {
        case .normal: return .green
        case .warning: return .orange
        case .critical: return .red
        }
    }

    private func uptimeText(_ seconds: TimeInterval) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = seconds >= 86_400 ? [.day, .hour] : [.hour, .minute]
        formatter.unitsStyle = .abbreviated
        return formatter.string(from: seconds) ?? "—"
    }

    // MARK: - Processes

    private var processSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(String(localized: "Heavy consumers")).font(.headline)
                Spacer()
                Picker(String(localized: "Sort by"), selection: Bindable(viewModel).sortOrder) {
                    ForEach(PerformanceViewModel.SortOrder.allCases) { order in
                        Text(order.title).tag(order)
                    }
                }
                .pickerStyle(.segmented)
                .fixedSize()
            }
            Text(String(localized: "Your own processes. macOS processes are listed but cannot be quit here."))
                .font(.caption)
                .foregroundStyle(.secondary)

            VStack(spacing: 0) {
                ForEach(viewModel.topProcesses) { process in
                    processRow(process)
                    Divider()
                }
            }
            .padding(.horizontal, 8)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12))
        }
    }

    private func processRow(_ process: ProcessUsage) -> some View {
        HStack(spacing: 10) {
            FileIconView(path: process.appPath, fallbackSystemImage: "gearshape", size: 22)
            VStack(alignment: .leading, spacing: 1) {
                Text(process.name).lineLimit(1)
                Text("PID \(process.pid)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            Spacer()
            Text(process.cpuFraction.formatted(.percent.precision(.fractionLength(1))))
                .font(.callout.monospacedDigit())
                .foregroundStyle(process.cpuFraction > 0.8 ? .orange : .secondary)
                .frame(width: 64, alignment: .trailing)
            Text(process.memoryBytes.formatted(.byteCount(style: .memory)))
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 84, alignment: .trailing)
            Menu {
                Button(String(localized: "Quit")) { viewModel.requestQuit(process, force: false) }
                Button(String(localized: "Force Quit")) { viewModel.requestQuit(process, force: true) }
                Divider()
                Button(String(localized: "Show in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: process.appPath ?? process.executablePath)])
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(!process.canQuit)
            .accessibilityLabel(String(localized: "Actions for \(process.name)"))
        }
        .padding(.vertical, 6)
    }
}
