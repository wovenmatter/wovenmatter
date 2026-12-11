import Foundation
import WovenProtocol
#if os(macOS)
import ImageIO
import UniformTypeIdentifiers
#endif

/// This Mac's iOS Simulators, driven for the Woven tool `simulator` with the
/// Mac's own Xcode (`xcrun simctl`). The server carries them out itself, as
/// the person, so a runtime's sandbox does not stand between an agent and
/// the Simulator, and a screenshot reaches the chat as well as the agent.
enum Simulators {
  /// One simulator as `simctl list` describes it.
  struct Device: Sendable, Hashable {
    var id: String
    var name: String
    /// The runtime's name, such as "iOS 27.2".
    var runtime: String
    var booted: Bool
  }

  /// The longest side of a screenshot as the agent and the chat get it.
  static let screenshotSide = 1_600

  /// The available simulators, the booted ones first.
  static func devices() async throws -> [Device] {
    let listed = try await simctl(["list", "devices", "available", "--json"])
    return try parse(listed)
  }

  /// The devices in `simctl list devices --json` output.
  static func parse(_ json: String) throws -> [Device] {
    guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
          let byRuntime = object["devices"] as? [String: [[String: Any]]] else {
      throw ToolFailure("The Simulator's device list could not be read.")
    }
    var devices: [Device] = []
    for (runtimeID, entries) in byRuntime {
      for entry in entries where entry["isAvailable"] as? Bool ?? true {
        guard let id = entry["udid"] as? String, let name = entry["name"] as? String else { continue }
        devices.append(Device(id: id, name: name, runtime: runtimeName(runtimeID), booted: entry["state"] as? String == "Booted"))
      }
    }
    return devices.sorted { ($0.booted ? 0 : 1, $0.runtime, $0.name) < ($1.booted ? 0 : 1, $1.runtime, $1.name) }
  }

  /// "com.apple.CoreSimulator.SimRuntime.iOS-27-2" → "iOS 27.2".
  static func runtimeName(_ id: String) -> String {
    let last = id.split(separator: ".").last.map(String.init) ?? id
    var parts = last.split(separator: "-").map(String.init)
    guard parts.count > 1 else { return last }
    let platform = parts.removeFirst()
    return platform + " " + parts.joined(separator: ".")
  }

  /// The device a call names, else the one booted.
  static func device(_ given: String?, in devices: [Device]) throws -> Device {
    if let given, !given.isEmpty {
      if let found = devices.first(where: { $0.id.caseInsensitiveCompare(given) == .orderedSame }) { return found }
      let named = devices.filter { $0.name.caseInsensitiveCompare(given) == .orderedSame }
      if named.count == 1 { return named[0] }
      if let booted = named.first(where: \.booted), named.filter(\.booted).count == 1 { return booted }
      throw ToolFailure(named.isEmpty ? "There is no simulator \(given) on this Mac; `devices` lists them."
                                      : "Several simulators are named \(given); give one's `device` id from `devices`.")
    }
    let booted = devices.filter(\.booted)
    guard !booted.isEmpty else { throw ToolFailure("No simulator is booted. `boot` one first, with its `device` from `devices`.") }
    guard booted.count == 1 else {
      throw ToolFailure("Several simulators are booted (\(booted.map(\.name).joined(separator: ", "))); give `device`.")
    }
    return booted[0]
  }

  /// Boots `device` and shows it on the Mac's screen, where the person can
  /// watch and `computer` can act on it, and returns once it has finished booting.
  static func boot(_ device: Device) async throws {
    if !device.booted {
      let result = await ChildProcess.run(xcrun, ["simctl", "boot", device.id], timeout: .seconds(120))
      // Booted meanwhile, by Xcode or another call, is booted.
      if result.status != 0, !result.output.contains("current state: Booted") {
        throw ToolFailure(failure("boot", result.output))
      }
    }
    await show(device)
    _ = try await simctl(["bootstatus", device.id], timeout: .seconds(180))
  }

  /// Opens the app that shows simulators, without taking the person's focus:
  /// Xcode's Device Hub, or the Simulator app of an Xcode before it. Device
  /// Hub opens on the device it is launched with; one already open keeps the
  /// device it shows, and lists the others.
  private static func show(_ device: Device) async {
    let hub = await ChildProcess.run("/usr/bin/open", ["-g", "-b", "com.apple.dt.Devices", "--args",
                                                       "-lastSelectedDeviceIdentifier", device.id], timeout: .seconds(30))
    guard hub.status != 0 else { return }
    await ChildProcess.run("/usr/bin/open", ["-g", "-b", "com.apple.iphonesimulator", "--args", "-CurrentDeviceUDID", device.id],
                           timeout: .seconds(30))
  }

  /// The bundle identifier of the app at `path`, read from its Info.plist.
  static func bundleID(ofApp path: String) -> String? {
    let plist = URL(fileURLWithPath: path).appendingPathComponent("Info.plist")
    guard let data = try? Data(contentsOf: plist),
          let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
    return info["CFBundleIdentifier"] as? String
  }

  /// A screenshot of `device`'s screen as a PNG of at most `screenshotSide`
  /// pixels on its longer side, with its size.
  static func screenshot(_ device: Device) async throws -> (png: Data, width: Int, height: Int) {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("woven-simulator-\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(at: file) }
    _ = try await simctl(["io", device.id, "screenshot", "--type=png", file.path])
    guard let data = try? Data(contentsOf: file), let fitted = fitted(data, side: screenshotSide) else {
      throw ToolFailure("The screenshot of \(device.name) could not be read.")
    }
    return fitted
  }

  /// Runs `xcrun simctl` and returns its output; a failure throws what it said.
  @discardableResult
  static func simctl(_ arguments: [String], timeout: Duration = .seconds(60)) async throws -> String {
    #if os(macOS)
    let result = await ChildProcess.run(xcrun, ["simctl"] + arguments, mergeErrors: false, timeout: timeout)
    guard result.status == 0 else {
      throw ToolFailure(failure(arguments.first ?? "simctl", result.errors.isEmpty ? result.output : result.errors))
    }
    return result.output
    #else
    throw ToolFailure("Simulators run on a Mac, and this machine is not one.")
    #endif
  }

  private static let xcrun = "/usr/bin/xcrun"

  private static func failure(_ action: String, _ said: String) -> String {
    let said = said.trimmingCharacters(in: .whitespacesAndNewlines)
    if said.contains("unable to find utility \"simctl\"") || said.contains("xcode-select") {
      return "Simulators need Xcode on this Mac, and it is not installed or selected."
    }
    return said.isEmpty ? "simctl \(action) failed." : "simctl \(action) failed: \(said.suffix(2_000))"
  }

  /// `data` as a PNG no larger than `side` pixels on its longer side, with
  /// its size; nil when it is not an image.
  static func fitted(_ data: Data, side: Int) -> (png: Data, width: Int, height: Int)? {
    #if os(macOS)
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let full = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
    guard max(full.width, full.height) > side else { return (data, full.width, full.height) }
    let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                    kCGImageSourceThumbnailMaxPixelSize: side,
                                    kCGImageSourceCreateThumbnailWithTransform: true]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return (output as Data, image.width, image.height)
    #else
    return nil
    #endif
  }
}
