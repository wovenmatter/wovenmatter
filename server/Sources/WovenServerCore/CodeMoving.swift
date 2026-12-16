import Foundation
import WovenLibrary
import WovenProtocol

/// The git work that moves with a chat (`CarriedCode`), as the sessions ask
/// for it. A machine's server does it with git (`GitCodeMover`); a device
/// has no git, so a chat's code never moves there.
package protocol CodeMoving: Sendable {
  func worktree(of folder: String, worktrees: URL) async throws -> CodeMove.NewWorktree
  /// The repository `pack` would name for the work in `directory`, without
  /// packing it; nil when it is not in a git repository with a commit.
  func repository(of directory: String) async -> String?
  /// The git directory `directory`'s checkout shares with its worktrees; nil outside a repository.
  func gitDirectory(of directory: String) async -> String?
  /// The top of the checkout `directory` is in; nil outside one.
  func checkout(of directory: String) async -> String?
  /// Refuses a repository in the middle of a merge or the like (`CodeMove.Failure`).
  func settled(_ directory: String) async throws
  /// The git work in `directory`; nil when it is not in a git repository with a commit.
  func pack(_ directory: String, library: Library) async throws -> CarriedCode?
  /// The copy of `repository` in `folder`; nil when there is none.
  func copy(of repository: String, in folder: String) async -> String?
  /// Sets the work up in the copy of its repository in `folder`; `CodeMove.Mismatch` when it holds none.
  func land(_ code: CarriedCode, in folder: String, bundle: URL?, worktrees: URL) async throws -> CodeMove.Landed
  /// Clones the work's repository into `parent` and sets the work up there.
  func clone(_ code: CarriedCode, into parent: String, bundle: URL?) async throws -> CodeMove.Landed
}

/// What can come of moving a chat's git work.
package enum CodeMove {
  /// A worktree made for a new chat: where the chat works, and how to take
  /// it away again when the chat is removed before anything was said in it.
  package struct NewWorktree: Sendable {
    package let directory: String
    package let remove: @Sendable () async -> Void
    package init(directory: String, remove: @escaping @Sendable () async -> Void) {
      self.directory = directory
      self.remove = remove
    }
  }

  package struct Failure: Error, CustomStringConvertible {
    package let description: String
    package init(_ description: String) { self.description = description }
  }

  /// The folder holds no copy of the work's repository.
  package struct Mismatch: Error {
    package init() {}
  }

  /// Where the work landed.
  package struct Landed: Sendable, Equatable {
    package let directory: String
    /// In a new worktree, rather than in the folder itself.
    package let worktree: Bool
    /// On the commit with no branch, its branch being checked out elsewhere there.
    package let detached: Bool

    package init(directory: String, worktree: Bool, detached: Bool = false) {
      self.directory = directory
      self.worktree = worktree
      self.detached = detached
    }
  }
}
