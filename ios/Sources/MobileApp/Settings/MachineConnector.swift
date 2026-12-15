import Foundation
import Observation
import WovenDevice
import WovenProtocol

/// Connect to one machine, then learn about the others through it.
@MainActor
@Observable
final class MachineConnector {
    enum Phase: Equatable {
        case idle
        case connecting
        /// The Mac answered; waiting for the machines it named to appear.
        case finding
        case failed(String)
    }

    // A valid short code can also be a MagicDNS name. Never guess which one.
    enum Input { case link, address }
    var input: Input = .link {
        didSet {
            if oldValue != input {
                text = ""
                phase = .idle
            }
        }
    }

    var text = "" {
        didSet {
            if text != oldValue, case .failed = phase { phase = .idle }
        }
    }
    private(set) var phase: Phase = .idle
    @ObservationIgnored private var attempt: Task<Void, Never>?

    var isBusy: Bool { phase == .connecting || phase == .finding }
    var canSubmit: Bool { !isBusy && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func submit(model: MobileModel, done: @escaping @MainActor () -> Void = {}) {
        guard canSubmit else { return }
        switch input {
        case .link:
            guard let code = ConnectionCode(text) else {
                return fail("Paste a Woven Matter connection link or check the code on your Mac.")
            }
            connect(code, model: model, done: done)
        case .address:
            guard let address = MachineAddress(text) else {
                return fail("Enter a Tailscale device name or its 100.x.x.x address.")
            }
            start(model: model, done: done) { try await model.device.add(address) }
        }
    }

    func prepare(_ code: ConnectionCode) {
        cancel()
        input = .link
        text = code.code
        phase = .idle
    }

    private func connect(_ code: ConnectionCode, model: MobileModel, done: @escaping @MainActor () -> Void = {}) {
        prepare(code)
        start(model: model, done: done) { try await model.device.add(code) }
    }

    private func start(model: MobileModel, done: @escaping @MainActor () -> Void,
                       add: @escaping @MainActor () async throws -> String) {
        attempt?.cancel()
        phase = .connecting
        attempt = Task {
            let target: String
            do {
                try Task.checkCancellation()
                target = try await add()
                try Task.checkCancellation()
            } catch {
                guard !Task.isCancelled else { return }
                phase = .failed(Self.message(for: error))
                return
            }
            phase = .finding
            // The core links to each machine on its own; the list follows.
            let machines = model.app.machines
            for _ in 0..<40 where !Task.isCancelled {
                await machines.reload()
                if machines.address(of: target) != nil { break }
                try? await Task.sleep(for: .milliseconds(500))
            }
            guard !Task.isCancelled else { return }
            guard machines.address(of: target) != nil else {
                return fail("The computer answered, but didn’t appear in Devices. Check Tailscale and try again.")
            }
            text = ""
            phase = .idle
            done()
        }
    }

    func cancel() {
        attempt?.cancel()
        attempt = nil
        if isBusy { phase = .idle }
    }

    /// Shown when scanning cannot start or finds no code.
    func fail(_ message: String) {
        phase = .failed(message)
    }

    static func message(for error: any Error) -> String {
        switch error as? DeviceConnectionError {
        case .unresolved:
            error.localizedDescription
        case .unreachable:
            "Check that the computer is awake, Woven Matter is running and both devices are on the same tailnet."
        case .notWoven:
            "Check the address and update Woven Matter on the computer to a release that supports iOS."
        case nil:
            error.localizedDescription
        }
    }
}
