import Foundation

/// Where an app's data is: a script an agent wrote on one machine, beside
/// data kept however that agent chose. Woven Matter carries the app's
/// requests to the script and its answers back, and knows nothing else of
/// the data.
public struct AppDataLink: Codable, Equatable, Sendable {
  /// The machine that holds the data and runs the script.
  public var machineID: String
  /// The script's absolute path there: an executable file that reads one
  /// JSON object from its standard input and writes one JSON answer to its
  /// standard output.
  public var script: String

  public init(machineID: String, script: String) {
    self.machineID = machineID
    self.script = script
  }
}

/// Sends one request to the script an app is linked to. The server asked
/// passes it on to the machine the link names.
public struct AskAppData: Request {
  public static let method = "apps.data"
  public typealias Reply = AppDataAnswer
  public var artifactID: String
  /// Where the caller takes the app's data to be. An app linked to other
  /// data since then is refused, so nothing meant for one script reaches another.
  public var link: AppDataLink
  /// The request as the text of a JSON object, given to the script as it is.
  public var request: String
  /// The app keeps showing this answer, so the server asked keeps the last
  /// one and gives it while the machine cannot be reached. Any other
  /// request, such as one that saves, fails then.
  public var watching: Bool
  /// The digest of the answer the caller already has: the same answer comes
  /// back without its text.
  public var known: String?

  public init(artifactID: String, link: AppDataLink, request: String, watching: Bool = false, known: String? = nil) {
    self.artifactID = artifactID
    self.link = link
    self.request = request
    self.watching = watching
    self.known = known
  }
}

public struct AppDataAnswer: Codable, Sendable, Hashable {
  /// The answer as JSON text; nil when it is the one the caller `known`.
  public var answer: String?
  public var digest: String
  /// When the script gave it.
  public var at: Date
  /// Why this is a kept answer rather than the script's own just now.
  public var kept: Kept?

  public enum Kept: String, Codable, Sendable, Hashable {
    /// Given at once, for an app that has just opened: ask again for the script's own.
    case opening
    /// The machine that holds the data cannot be reached.
    case unreachable
  }

  public init(answer: String?, digest: String, at: Date, kept: Kept? = nil) {
    self.answer = answer
    self.digest = digest
    self.at = at
    self.kept = kept
  }
}
