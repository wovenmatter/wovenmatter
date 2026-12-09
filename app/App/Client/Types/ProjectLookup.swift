import Foundation

extension ApplicationModel {
    /// The sidebar's projects, in sidebar order.
    var projects: [ProjectRecord] { workspace.projectList }

    /// The name of the project a folder is in.
    func projectName(ofFolder folderID: String?) -> String? {
        workspace.project(containing: folderID)?.name
    }
}
