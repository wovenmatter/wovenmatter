import Foundation
import Observation
import WovenProtocol

/// The iPhones and iPads in the library, as this Mac's server lists them, and
/// the code a device connects with: this Mac's tailnet address and port.
/// A device is never a machine; removing one goes through `machines.remove`.
@MainActor
@Observable
final class DevicesStore {
    /// Every device in the library, by name.
    private(set) var devices: [DeviceStatus] = []
    /// This Mac's code, nil while its server does not listen on the tailnet.
    private(set) var connectionCode: ConnectionCode?
    private(set) var hasLoaded = false
    var errorMessage: String?

    @ObservationIgnored private weak var server: ServerConnection?

    init() {}

    private(set) var connected: Set<String> = []
    @ObservationIgnored private var following: Task<Void, Never>?

    func attach(_ server: ServerConnection, onChange: @escaping @MainActor () -> Void) {
        self.server = server
        following?.cancel()
        following = Task { [weak self] in
            let update: @MainActor (Set<String>) -> Void = { [weak self] ids in
                guard let self, !hasLoaded || connected != ids else { return }
                connected = ids
                onChange()
            }
            await server.follow(SubscribeConnectedDevices(), reply: update, event: update)
        }
    }

    /// Only project and chat controls offer these alongside the computers.
    var projectDevices: [Machine] {
        devices.map { status in
            let device = status.device
            return Machine(id: device.id, name: device.name, ownName: device.ownName ?? device.name,
                           platform: device.platform == .iPad ? .iPad : .iPhone, isThisMachine: false,
                           connection: connected.contains(device.id) && server?.isConnected == true ? .online : .offline,
                           runtimes: [.defaultAgent])
        }
    }

    func device(id: String) -> DeviceStatus? { devices.first { $0.device.id == id } }

    /// Each device's name by id, for labelling the chats it owns.
    var names: [String: String] {
        Dictionary(devices.map { ($0.device.id, $0.device.name) }, uniquingKeysWith: { first, _ in first })
    }

    /// Reads the devices, and this Mac's tailnet address and port, again.
    func reload() async {
        guard let server, server.isConnected else { return }
        do {
            devices = try await server.call(ListDevices()).sorted {
                ($0.device.name.localizedLowercase, $0.device.id) < ($1.device.name.localizedLowercase, $1.device.id)
            }
            let thisMachine = try await server.call(ListMachines()).first(where: \.isThisMachine)
            connectionCode = thisMachine.flatMap { status in
                status.address.flatMap { ConnectionCode(address: $0, port: status.port ?? wovenPort) }
            }
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        hasLoaded = true
    }

    /// Deletes the device, its chats and its folders from every library;
    /// the device starts again empty.
    func remove(_ deviceID: String) async {
        guard let server, server.isConnected else { return errorMessage = ClientError.notConnected.localizedDescription }
        do {
            _ = try await server.call(RemoveMachine(machineID: deviceID))
            await reload()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

#if os(macOS)
extension ApplicationModel {
    var projectDevices: [Machine] { machines.machines + devices.projectDevices }

    func projectDevice(_ id: String) -> Machine? {
        machines.machine(id: id) ?? devices.projectDevices.first { $0.id == id }
    }

    /// A move across the Apple device boundary needs both ends connected.
    /// Between computers, an offline owner's chat can still be taken over.
    func moveDevices(for chat: WorkspaceConversationRecord) -> [Machine] {
        guard let owner = projectDevice(chat.machineID), let runtime = chat.runtimeKind,
              !owner.platform.isDevice || owner.isOnline else { return [] }
        return projectDevices.filter { target in
            if target.id == owner.id { return true }
            if target.platform.isDevice { return owner.isOnline && target.isOnline }
            return machines.isRuntimeReady(runtime, on: target.id)
        }
    }
}
#endif
