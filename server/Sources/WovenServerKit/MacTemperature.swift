#if os(macOS)
import Foundation
import IOKit

/// Only the desktop server opens AppleSMC, and only for the duration of a
/// reading. Concurrent viewers share the same sensor list and recent sample.
actor MacTemperature {
  private var sensors = SMCSensors()
  private var nextRead: ContinuousClock.Instant?
  private var temperature: Double?

  func read() -> Double? {
    if let nextRead, ContinuousClock.now < nextRead { return temperature }
    temperature = sample()
    // Some machines don't expose CPU sensors. Avoid repeatedly enumerating
    // their keys, but allow recovery after a transient failure or sleep.
    nextRead = .now + (temperature == nil ? .seconds(60) : .seconds(1))
    return temperature
  }

  private func sample() -> Double? {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
    guard service != IO_OBJECT_NULL else { return nil }
    defer { IOObjectRelease(service) }
    var connection: io_connect_t = 0
    guard IOServiceOpen(service, mach_task_self_, 0, &connection) == KERN_SUCCESS else { return nil }
    defer { IOServiceClose(connection) }

    return sensors.read { request in
      var response = Data(count: request.count)
      var size = response.count
      let result = request.withUnsafeBytes { input in
        response.withUnsafeMutableBytes { output in
          IOConnectCallStructMethod(connection, 2, input.baseAddress, input.count, output.baseAddress, &size)
        }
      }
      guard result == KERN_SUCCESS, size == response.count else { return nil }
      return response
    }
  }
}

/// AppleSMC's key layout is undocumented and varies by chip. Discover
/// CPU sensors by name and type, and let macOS thermal state stand alone
/// if the driver doesn't support this read-only interface.
struct SMCSensors {
  private var keys: [UInt32] = []

  // M3 performance cores share the Tf prefix with GPU sensors. Only
  // accept known CPU keys in that group.
  private static let performanceKeys: Set<UInt32> = Set([
    "Tf04", "Tf09", "Tf0A", "Tf0B", "Tf0D", "Tf0E",
    "Tf44", "Tf49", "Tf4A", "Tf4B", "Tf4D", "Tf4E"
  ].map(code))

  mutating func read(using send: (Data) -> Data?) -> Double? {
    if keys.isEmpty {
      // #KEY stores the number of keys as a big-endian integer.
      guard let count = query(.read, key: Self.code("#KEY"), send: send)?.word(.value).bigEndian,
            count <= 8192 else { return nil }
      for index in 0..<count {
        guard let key = query(.keyAtIndex, index: index, send: send)?.word(.key) else { continue }
        // Apple silicon performance and efficiency cores. Skip the GPU,
        // storage, batteries and unrelated board sensors.
        let prefix = key >> 16
        guard prefix == Self.code("Tp") || prefix == Self.code("Te") || Self.performanceKeys.contains(key),
              let info = query(.keyInfo, key: key, send: send),
              info.word(.size) == 4, info.word(.type) == Self.code("flt ") else { continue }
        keys.append(key)
      }
    }

    let hottest = keys.compactMap { key -> Double? in
      guard let bits = query(.read, key: key, send: send)?.word(.value) else { return nil }
      let degrees = Double(Float(bitPattern: bits))
      return (1...125).contains(degrees) ? degrees : nil
    }.max()
    if hottest == nil { keys.removeAll() }
    return hottest
  }

  private static func code(_ name: String) -> UInt32 {
    name.utf8.reduce(0) { ($0 << 8) | UInt32($1) }
  }

  private enum Command: UInt8 { case read = 5, keyAtIndex = 8, keyInfo = 9 }

  private func query(_ command: Command, key: UInt32 = 0, index: UInt32 = 0,
                     send: (Data) -> Data?) -> Data? {
    var request = Data(count: 80)
    request.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
      bytes.storeBytes(of: key, toByteOffset: SMCField.key.rawValue, as: UInt32.self)
      if command == .read {
        bytes.storeBytes(of: UInt32(4), toByteOffset: SMCField.size.rawValue, as: UInt32.self)
      }
      bytes[SMCField.command.rawValue] = command.rawValue
      bytes.storeBytes(of: index, toByteOffset: SMCField.index.rawValue, as: UInt32.self)
    }
    guard let reply = send(request), reply.count == request.count, reply[SMCField.result.rawValue] == 0 else { return nil }
    return reply
  }
}

// Byte offsets in the driver's 80-byte message. Avoid assuming Swift
// struct layout or alignment for the native-endian fields.
private enum SMCField: Int {
  case key = 0, size = 28, type = 32, result = 40, command = 42, index = 44, value = 48
}

private extension Data {
  func word(_ field: SMCField) -> UInt32 {
    withUnsafeBytes { $0.loadUnaligned(fromByteOffset: field.rawValue, as: UInt32.self) }
  }
}
#endif
