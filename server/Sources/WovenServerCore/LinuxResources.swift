#if !os(iOS)
import Foundation
import WovenProtocol

enum LinuxResources {
  /// procfs files report a size of zero. Only the first line of stat and
  /// the first few lines of meminfo are needed, even on very large hosts.
  private static func read(_ path: String) -> String? {
    guard let file = FileHandle(forReadingAtPath: path) else { return nil }
    defer { try? file.close() }
    guard let data = try? file.read(upToCount: 4096) else { return nil }
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func cpu(path: String = "/proc/stat") -> CPUTicks? {
    guard let line = read(path)?.split(separator: "\n").first else { return nil }
    let fields = line.split(whereSeparator: \.isWhitespace)
    guard fields.first == "cpu", fields.count >= 9 else { return nil }
    // user and nice already include guest time. I/O wait is idle time.
    let ticks = fields[1...8].compactMap { UInt64($0) }
    guard ticks.count == 8 else { return nil }
    return CPUTicks(busy: ticks[0] + ticks[1] + ticks[2] + ticks[5] + ticks[6] + ticks[7],
                    idle: ticks[3] + ticks[4])
  }

  static func memory(path: String = "/proc/meminfo") -> MachineResources.Memory? {
    guard let lines = read(path)?.split(separator: "\n") else { return nil }
    func bytes(_ name: String) -> Int64? {
      guard let line = lines.first(where: { $0.hasPrefix(name) }) else { return nil }
      let fields = line.split(whereSeparator: \.isWhitespace)
      guard fields.count == 3, fields[2] == "kB", let value = Int64(fields[1]),
            value >= 0, value <= Int64.max / 1024 else { return nil }
      return value * 1024
    }
    guard let total = bytes("MemTotal:"), total > 0,
          let available = bytes("MemAvailable:"), available <= total else { return nil }
    return .init(usedBytes: total - available, totalBytes: total)
  }

  /// Hottest CPU or SoC sensor in millidegrees. Ignore unrelated sensors
  /// such as batteries, SSDs and graphics cards.
  static func temperature(root: String = "/sys/class") -> Double? {
    func entries(_ path: String) -> [String] {
      (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
    }
    func degrees(_ path: String) -> Double? {
      guard let raw = read(path), let value = Int(raw), (1...150_000).contains(value) else { return nil }
      return Double(value) / 1000
    }
    var values: [Double] = []
    for sensor in entries("\(root)/hwmon") where sensor.hasPrefix("hwmon") {
      let path = "\(root)/hwmon/\(sensor)"
      guard let name = read("\(path)/name"), ["coretemp", "k10temp", "zenpower", "cpu_thermal"].contains(name) else { continue }
      // AMD's Tctl can include a fan-control offset. Prefer the measured
      // temperatures from this chip when the driver exposes them.
      let amd = name == "k10temp" || name == "zenpower"
      var control: Double?
      var measured: [Double] = []
      for input in entries(path) where input.hasPrefix("temp") && input.hasSuffix("_input") {
        guard let value = degrees("\(path)/\(input)") else { continue }
        if amd, read("\(path)/\(input.dropLast("_input".count))_label") == "Tctl" {
          control = value
        } else {
          measured.append(value)
        }
      }
      if let hottest = measured.max() ?? control { values.append(hottest) }
    }
    for zone in entries("\(root)/thermal") where zone.hasPrefix("thermal_zone") {
      let path = "\(root)/thermal/\(zone)"
      guard let type = read("\(path)/type")?.lowercased(),
            type.hasPrefix("cpu") || type.hasPrefix("soc") || type == "x86_pkg_temp"
            || type.hasPrefix("bigcore") || type.hasPrefix("littlecore") else { continue }
      if let value = degrees("\(path)/temp") { values.append(value) }
    }
    return values.max()
  }
}
#endif
