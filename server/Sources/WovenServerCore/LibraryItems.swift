import Foundation
import WovenLibrary
import WovenProtocol

/// The Library page: links, images and files from every chat, read from this
/// machine's library's index.
package func registerLibraryItems(_ router: inout Router, library: Library) {
  router.on(ListLibraryItems.self) { request, _ in
    try await library.libraryItems(request)
  }
}
