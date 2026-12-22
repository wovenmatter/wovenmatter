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
}
