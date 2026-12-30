import Foundation
import WovenProtocol

/// How an open App reaches the data it is linked to.
struct AppDataAccess {
    let link: AppDataLink
    /// The name of the machine that holds the data.
    let machine: String
    let ask: @MainActor (_ request: String, _ watching: Bool, _ known: String?) async throws -> AppDataAnswer
}

/// What the views of an App's data show now, by request, and the one line that says so.
struct AppDataStatus: Equatable {
    enum View: Equatable {
        case live
        /// What was last shown on this device, while the machine is asked again.
        case opening(Date)
        /// What was last shown on this device: the machine cannot be reached.
        case unreachable(Date)
        case failed(String)
    }

    var views: [String: View] = [:]

    /// The line above the App, and whether something is wrong.
    func line(machine: String) -> (text: String, warns: Bool) {
        let views = Array(views.values)
        if let failure = views.lazy.compactMap({ if case .failed(let message) = $0 { message } else { nil } }).min() {
            return (failure, true)
        }
        if let at = views.compactMap({ if case .unreachable(let at) = $0 { at } else { nil } }).min() {
            return ("\(machine) is offline. Showing data from \(eventTime(at)).", true)
        }
        if let at = views.compactMap({ if case .opening(let at) = $0 { at } else { nil } }).min() {
            return ("Updating. Showing data from \(eventTime(at)).", false)
        }
        return (views.isEmpty ? "Data on \(machine)" : "Live data from \(machine)", false)
    }
}
