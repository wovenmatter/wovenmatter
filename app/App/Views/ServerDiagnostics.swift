import SwiftUI
import WovenProtocol

struct ServerLogSheet: View {
    let model: MachinesStore
    let machine: Machine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("\(machine.name) logs").font(.settingsSection)
                Spacer()
                Button("Refresh") { model.loadLogs(on: machine.id) }
                Button("Done") { dismiss() }
            }.buttonStyle(SettingsQuietButtonStyle())
            if let error = model.serverErrors[machine.id] { SettingsError(error) }
            ScrollView {
                Text(model.serverLogs[machine.id] ?? "Loading logs…")
                    .font(.system(size: 11.5, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.scrollIndicators(.never)
        }
        .padding(24).frame(width: 760, height: 520)
        .foregroundStyle(WovenPalette.foreground).background(WovenPalette.background)
    }
}

/// Read status only while this section is on screen. Merely opening Settings
/// never starts a harness or contacts a provider.
struct ServerDiagnostics: View {
    let model: MachinesStore
    let machine: Machine
    private var server: ServerConnection? { model.connection(for: machine.id) }

    var body: some View {
        if let server, let hello = server.remote {
            SettingsSection(title: "Server details") {
                if machine.isThisMachine {
                    SettingsValueRow(label: "Desktop app", value: AppRelease.running.version)
                }
                SettingsValueRow(label: "Server release", value: hello.appVersion)
                if let build = hello.appBuild {
                    SettingsValueRow(label: "Build", value: String(build.prefix(18)))
                }
                if let started = hello.startedAt {
                    SettingsValueRow(label: "Started", value: started.formatted(date: .abbreviated, time: .standard))
                }
            }
            HarnessDiagnostics(server: server, machineName: machine.name)
                .id(hello.serverID)
        }
    }
}

/// Keep the entire snapshot and its in-flight actions scoped to one process.
private struct HarnessDiagnostics: View {
    let server: ServerConnection
    let machineName: String
    @State private var reports: [RuntimeDiscovery] = []
    @State private var error: String?
    @State private var refreshID: UUID?
    @State private var loaded = false
    @State private var unsupported = false

    var body: some View {
        SettingsSection(title: "Harness capabilities") {
            if error == nil && reports.allSatisfy({ $0.installed == false || AgentRuntimeKind(runtime: $0.runtime) == nil }) {
                SettingsEmpty(reports.isEmpty && !loaded ? "Loading…" : "No harnesses installed.")
            }
            ForEach(reports, id: \.runtime) { report in
                if let kind = AgentRuntimeKind(runtime: report.runtime), report.installed != false {
                    SettingsRow(title: kind.displayName, detail: detail(report)) {
                        if report.refreshing {
                            ProgressView().controlSize(.small)
                            SettingsStatus("Refreshing…")
                        } else if report.signedIn == false {
                            SettingsStatus("Signed out")
                        } else if let count = report.modelCount, report.lastSuccess != nil {
                            SettingsStatus(count == 1 ? "1 model" : "\(count) models",
                                           tone: report.failure != nil ? .warning : (count == 0 ? .neutral : .good))
                        } else if report.failure != nil {
                            SettingsStatus("Refresh failed", tone: .warning)
                        } else {
                            SettingsStatus("Waiting")
                        }
                    }
                }
            }
            if let error { SettingsError(error) }
        } accessory: {
            Button("Refresh capabilities") { refreshID = UUID() }
                .disabled(unsupported || refreshID != nil || reports.contains(where: \.refreshing))
                .buttonStyle(SettingsQuietButtonStyle())
        }
        .task(id: refreshID) {
            if let id = refreshID {
                await read(server, refresh: true)
                if id == refreshID { refreshID = nil }
                return
            }
            while !Task.isCancelled {
                await read(server, refresh: false)
                if unsupported { return }
                do { try await Task.sleep(for: .seconds(reports.contains(where: \.refreshing) ? 1 : 10)) }
                catch { return }
            }
        }
        .onDisappear { refreshID = nil }
    }

    private func detail(_ report: RuntimeDiscovery) -> String? {
        let last = report.lastSuccess.map { "Last refreshed " + $0.formatted(date: .abbreviated, time: .shortened) }
        if let failure = report.failure { return [failure, last].compactMap { $0 }.joined(separator: " ") }
        return last
    }

    private func read(_ server: ServerConnection, refresh: Bool) async {
        do {
            let response = try await server.call(GetRuntimeDiscovery(refresh: refresh))
            guard !Task.isCancelled else { return }
            unsupported = false
            loaded = true
            reports = response
            error = nil
        } catch let failure as ProtocolError where failure.code == .unknownMethod {
            guard !Task.isCancelled else { return }
            unsupported = true
            reports = []
            error = "Update Woven Matter on \(machineName) to see its harness status."
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}
