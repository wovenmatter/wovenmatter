import SwiftUI

/// The Pi Durable SDK on each machine in scope: this Mac inline, the others folded.
/// It comes with Woven Matter, so there is nothing to install or update here.
struct SettingsDefaultAgentSDKView: View {
    let connections: AgentSettingsStore
    let machines: [Machine]
    @State private var expanded: Set<String> = []

    private var inScope: [Machine] {
        connections.scope == "global" ? machines : machines.filter { $0.id == connections.scope }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(inScope) { device in
                let state = connections.sdkState(on: device.id)
                if device.isThisMachine {
                    VStack(alignment: .leading, spacing: 10) {
                        if connections.scope == "global" {
                            deviceLabel(device, state: state)
                        }
                        deviceContent(device, state: state)
                    }
                    .padding(.vertical, 3)
                    .task {
                        let state = connections.sdkState(on: device.id)
                        if state.version == nil && !state.busy { connections.readSDK(on: device.id) }
                    }
                } else {
                    DisclosureGroup(isExpanded: Binding(get: { expanded.contains(device.id) }, set: { value in
                        if value {
                            expanded.insert(device.id)
                            let state = connections.sdkState(on: device.id)
                            if state.version == nil && !state.busy { connections.readSDK(on: device.id) }
                        } else { expanded.remove(device.id) }
                    })) {
                        if expanded.contains(device.id) {
                            deviceContent(device, state: state).padding(.top, 10).padding(.bottom, 4)
                        }
                    } label: {
                        deviceLabel(device, state: state)
                    }
                    .disclosureGroupStyle(SettingsDisclosureGroupStyle())
                    .padding(.vertical, 3)
                }
            }
        }
    }

    private func deviceLabel(_ device: Machine, state: PiDurableSDKState) -> some View {
        HStack {
            Text(device.name).font(.settingsBody.weight(.medium))
            if state.busy { ProgressView().controlSize(.mini) }
        }
    }

    @ViewBuilder private func deviceContent(_ device: Machine, state: PiDurableSDKState) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsRuntimeSummaryRow(
                summary: state.version.map { "Pi Durable SDK \($0)" } ?? "Pi Durable SDK",
                status: state.version != nil ? "Included with Woven Matter" : state.busy ? "Checking" : "Unavailable",
                tone: state.version != nil ? .good : state.busy ? .neutral : .warning) { EmptyView() }
            if let error = state.error { Text(error).font(.settingsBody).foregroundStyle(WovenPalette.danger).textSelection(.enabled) }
        }
    }
}
