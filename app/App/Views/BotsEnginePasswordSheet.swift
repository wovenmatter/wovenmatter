import SwiftUI
import WovenProtocol

/// What the password sheet is for: the machine, and whether the bots' container engine is
/// installed, updated or removed there.
struct BotsEnginePasswordRequest: Identifiable, Equatable {
    let machineID: String
    let machineName: String
    let action: BotsEngineSetup.Action
    /// The engine goes because the machine is being removed from Woven Matter.
    var removingMachine = false
    /// The engine is set up so the bots can move there next.
    var movingBots = false
    var id: String { machineID + ":" + action.rawValue }
}

/// Asks for the password sudo wants on a Linux machine, to install, update or remove the
/// bots' container engine there. It appears only when sudo asks for one. The password goes
/// to that machine's server for this one request, is never kept, and the field is cleared
/// after every try.
struct BotsEnginePasswordSheet: View {
    @Environment(\.wovenTheme) private var theme
    let request: BotsEnginePasswordRequest
    /// Does the work with the password; throws to keep the sheet open.
    let perform: @MainActor (String) async throws -> Void
    let onClose: () -> Void

    @State private var password = ""
    @State private var busy = false
    @State private var wrongPassword = false
    @State private var error: String?
    @FocusState private var focused: Bool

    private var name: String { request.machineName }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title)
                .font(.system(size: 18, weight: .semibold))
            Text(explanation)
                .font(.system(size: 12))
                .foregroundStyle(WovenPalette.mutedForeground)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                SecureField("Password", text: $password)
                    .focused($focused)
                    .quietTextInput()
                    .disabled(busy)
                    .onSubmit(submit)
                    .accessibilityLabel("Password for sudo on \(name)")
                if wrongPassword {
                    message("That password didn't work. Try again.", color: WovenPalette.danger)
                } else if let error {
                    message(error, color: WovenPalette.danger)
                } else {
                    message("Used once for this and never saved.", color: WovenPalette.mutedForeground)
                }
            }
            HStack(spacing: 8) {
                if busy {
                    ProgressView().controlSize(.small)
                    Text(progress)
                        .font(.system(size: 11.5))
                        .foregroundStyle(WovenPalette.mutedForeground)
                }
                Spacer()
                Button("Cancel", action: onClose)
                    .disabled(busy)
                    .keyboardShortcut(.cancelAction)
                Button(actionTitle, action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || password.isEmpty)
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(WovenPalette.foreground)
        .padding(22)
        .frame(width: 440)
        .background(theme.palette.surface)
        .interactiveDismissDisabled(busy)
        .formFocusDismissal { focused = false }
        .onAppear { focused = true }
    }

    private func message(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 11.5))
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var title: String {
        switch request.action {
        case .install: "Install the bots' engine on \(name)"
        case .update: "Update the bots' engine on \(name)"
        case .remove: "Remove the bots' engine from \(name)"
        }
    }

    private var explanation: String {
        let password = "so enter the password you use with sudo on \(name)."
            + (request.movingBots ? " Then your bots move there." : "")
        return switch request.action {
        case .install:
            "Bots on Linux run in a container engine of Woven Matter's own, separate from any Docker you use. Installing it needs administrator rights, \(password)"
        case .update:
            "This release comes with a newer container engine for your bots. Updating it needs administrator rights, \(password)"
        case .remove where request.removingMachine:
            "Before \(name) is removed, the bots' container engine there and everything the bots stored in it are removed too. That needs administrator rights, \(password) Any other Docker on \(name) is left alone."
        case .remove:
            "Bots no longer run on \(name). Removing their container engine and everything they stored in it needs administrator rights, \(password) Any other Docker on \(name) is left alone."
        }
    }

    private var actionTitle: String {
        switch request.action {
        case .install: "Install"
        case .update: "Update"
        case .remove: "Remove"
        }
    }

    private var progress: String {
        switch request.action {
        case .install: "Installing. This can take a few minutes…"
        case .update: "Updating…"
        case .remove: "Removing…"
        }
    }

    private func submit() {
        guard !busy, !password.isEmpty else { return }
        let given = password
        password = ""
        busy = true
        wrongPassword = false
        error = nil
        Task {
            defer { busy = false }
            do {
                try await perform(given)
                onClose()
            } catch let failure as ProtocolError where failure.code == .wrongPassword {
                wrongPassword = true
                focused = true
            } catch {
                self.error = (error as? ProtocolError)?.message ?? error.localizedDescription
                focused = true
            }
        }
    }
}
