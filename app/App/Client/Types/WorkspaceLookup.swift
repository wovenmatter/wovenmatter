import Foundation

extension ApplicationModel {
    /// The sidebar's workspaces, in sidebar order.
    var workspaces: [WorkspaceRecord] { workspace.workspaceList }

    /// The name of the workspace a folder is in.
    func workspaceName(ofFolder folderID: String?) -> String? {
        workspace.workspace(containing: folderID)?.name
    }
}
