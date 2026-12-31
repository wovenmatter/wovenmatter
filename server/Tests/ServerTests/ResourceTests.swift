import Foundation
import Testing
@testable import WovenServerCore

@Test func resourcesCountBusyTimeAndReclaimableMemory() throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: root) }
  let stat = root.appendingPathComponent("stat")
  try "cpu  10 0 10 20 0 0 0 0 1 0\ncpu0 1 2 3 4".write(to: stat, atomically: true, encoding: .utf8)
  let start = try #require(LinuxResources.cpu(path: stat.path))
  try "cpu  40 1 12 70 10 3 4 0 20 1".write(to: stat, atomically: true, encoding: .utf8)
  let end = try #require(LinuxResources.cpu(path: stat.path))
  #expect(end.usage(since: start) == 0.4)
  #expect(start.usage(since: end) == nil)
  #expect(start.usage(since: start) == nil)

  let memory = root.appendingPathComponent("meminfo")
  try "MemTotal:  100 kB\nMemFree:  10 kB\nMemAvailable:  60 kB".write(to: memory, atomically: true, encoding: .utf8)
  let ram = try #require(LinuxResources.memory(path: memory.path))
  #expect(ram.totalBytes == 102400 && ram.usedBytes == 40960)
  try "MemTotal: 100 kB".write(to: memory, atomically: true, encoding: .utf8)
  #expect(LinuxResources.memory(path: memory.path) == nil)
}

@Test func cpuTemperatureIgnoresUnrelatedAndFailedSensors() throws {
  let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: root) }
  func sensor(_ path: String, _ contents: String) throws {
    let file = root.appendingPathComponent(path)
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try contents.write(to: file, atomically: true, encoding: .utf8)
  }
  try sensor("hwmon/hwmon0/name", "nvme\n")
  try sensor("hwmon/hwmon0/temp1_input", "88000")
  try sensor("thermal/thermal_zone0/type", "cpu-thermal")
  try sensor("thermal/thermal_zone0/temp", "-273150")
  #expect(LinuxResources.temperature(root: root.path) == nil)
  try sensor("thermal/thermal_zone0/temp", "52500\n")
  #expect(LinuxResources.temperature(root: root.path) == 52.5)
  try sensor("hwmon/hwmon1/name", "coretemp")
  try sensor("hwmon/hwmon1/temp1_input", "61000")
  #expect(LinuxResources.temperature(root: root.path) == 61)
  try sensor("hwmon/hwmon2/name", "k10temp")
  try sensor("hwmon/hwmon2/temp1_label", "Tctl\n")
  try sensor("hwmon/hwmon2/temp1_input", "91000")
  #expect(LinuxResources.temperature(root: root.path) == 91)
  try sensor("hwmon/hwmon2/temp2_label", "Tdie\n")
  try sensor("hwmon/hwmon2/temp2_input", "64000")
  #expect(LinuxResources.temperature(root: root.path) == 64)
  try sensor("thermal/thermal_zone1/type", "bigcore0-thermal")
  try sensor("thermal/thermal_zone1/temp", "79000")
  try sensor("thermal/thermal_zone2/type", "gpu-thermal")
  try sensor("thermal/thermal_zone2/temp", "95000")
  #expect(LinuxResources.temperature(root: root.path) == 79)
  try sensor("thermal/thermal_zone3/type", "littlecore-thermal")
  try sensor("thermal/thermal_zone3/temp", "80500")
  #expect(LinuxResources.temperature(root: root.path) == 80.5)
}

#if os(macOS)
@testable import WovenServerKit

@Test func macReadsOnlyCPUSensorsAndReusesDiscoveredKeys() {
  var sensors = SMCSensors()
  let names = ["Tp05", "Te07", "Tg01", "Tp10", "Te11", "Tp12", "Tp13", "Tp14", "Tf04", "Tf4E", "Tf14", "TfC1"]
  var temperatures: [String: Float] = ["Tp05": 71.25, "Te07": 76, "Tg01": 109, "Tp10": 105,
                                       "Te11": .nan, "Tp12": 0, "Tp13": 255, "Tp14": 97,
                                       "Tf04": 98, "Tf4E": 101, "Tf14": 112, "TfC1": 115]
  var scans = 0
  var reads: [String] = []

  func reply(_ request: Data) -> Data? {
    var data = Data(count: 80)
    func put(_ value: UInt32, at offset: Int) {
      data.withUnsafeMutableBytes { $0.storeBytes(of: value, toByteOffset: offset, as: UInt32.self) }
    }
    let key = String(decoding: request.prefix(4).reversed(), as: UTF8.self)
    switch request[42] {
    case 8:
      let index = Int(request[44])
      guard index < names.count else { return nil }
      data.replaceSubrange(0..<4, with: names[index].utf8.reversed())
    case 9:
      put(4, at: 28)
      let type = key == "Tp10" ? "ui32" : "flt "
      data.replaceSubrange(32..<36, with: type.utf8.reversed())
    case 5:
      #expect(request[28] == 4)
      if key == "#KEY" {
        scans += 1
        put(UInt32(names.count).bigEndian, at: 48)
      } else {
        reads.append(key)
        guard let degrees = temperatures[key] else { return nil }
        put(degrees.bitPattern, at: 48)
        if key == "Tp14" { data[40] = 1 }
      }
    default:
      Issue.record("Unexpected SMC command")
    }
    return data
  }

  let first = sensors.read(using: reply)
  #expect(first == 101)
  #expect(reads == ["Tp05", "Te07", "Te11", "Tp12", "Tp13", "Tp14", "Tf04", "Tf4E"])
  temperatures = ["Tp05": 71.25]
  let second = sensors.read(using: reply)
  #expect(second == 71.25)
  #expect(scans == 1)
  let missing = sensors.read { _ in nil }
  #expect(missing == nil)
  let truncated = sensors.read { _ in Data(count: 10) }
  #expect(truncated == nil)
  let recovered = sensors.read(using: reply)
  #expect(recovered == 71.25)
  #expect(scans == 2)
}
#endif
