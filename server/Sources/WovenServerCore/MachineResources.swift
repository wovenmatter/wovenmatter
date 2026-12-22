import Foundation
import WovenProtocol

/// Each server reads its own counters on demand. Only a computer supplies
/// disk space. A device never sends its disk information over the tailnet.
package func registerResources(_ router: inout Router,
                               storage: @escaping @Sendable () -> MachineStorage? = { nil },
                               temperature: @escaping @Sendable () async -> Double? = { nil }) {
  let cpu = CPUUsage()
  router.on(ReadResources.self) { _, _ in
    let usage = try await cpu.read()
    let processors = ProcessInfo.processInfo.activeProcessorCount
    #if os(Linux)
    return MachineResources(cpu: usage, logicalProcessors: processors,
                            memory: LinuxResources.memory(), storage: storage(),
                            temperatureCelsius: LinuxResources.temperature())
    #else
    return MachineResources(cpu: usage, logicalProcessors: processors,
                            memory: AppleResources.memory(), storage: storage(),
                            temperatureCelsius: await temperature(), thermalState: AppleResources.thermalState)
    #endif
  }
}

struct CPUTicks: Equatable, Sendable {
  let busy: UInt64
  let idle: UInt64

  func usage(since start: Self) -> Double? {
    // A counter reset or a wrap costs one interval.
    guard busy >= start.busy, idle >= start.idle else { return nil }
    let work = Double(busy - start.busy)
    let total = work + Double(idle - start.idle)
    return total > 0 ? work / total : nil
  }

  static func read() -> Self? {
    #if os(Linux)
    LinuxResources.cpu()
    #else
    AppleResources.cpu()
    #endif
  }
}

private actor CPUUsage {
  private var previous: (ticks: CPUTicks, time: ContinuousClock.Instant)?
  private var fraction: Double?

  /// Average across refreshes. After a long gap, take a short first sample
  /// instead of averaging over the time the page was closed.
  func read() async throws -> Double? {
    let now = ContinuousClock.now
    if let previous, now - previous.time < .seconds(1) { return fraction }
    guard let ticks = CPUTicks.read() else { return nil }
    if let previous, now - previous.time < .seconds(12) {
      fraction = ticks.usage(since: previous.ticks)
      self.previous = (ticks, now)
    } else {
      try await Task.sleep(for: .milliseconds(500))
      guard var end = CPUTicks.read() else { return nil }
      // Darwin can return the same cached counters twice when another
      // monitor is sampling too. Allow a full second before giving up.
      if end == ticks {
        try await Task.sleep(for: .milliseconds(600))
        guard let fresh = CPUTicks.read() else { return nil }
        end = fresh
      }
      fraction = end.usage(since: ticks)
      previous = (end, .now)
    }
    return fraction
  }
}

#if canImport(Darwin)
import Darwin

private enum AppleResources {
  static func cpu() -> CPUTicks? {
    var load = host_cpu_load_info()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: load) / MemoryLayout<integer_t>.size)
    let host = mach_host_self()
    defer { mach_port_deallocate(mach_task_self_, host) }
    let result = withUnsafeMutablePointer(to: &load) { pointer in
      pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
      }
    }
    guard result == KERN_SUCCESS else { return nil }
    let (user, system, idle, nice) = load.cpu_ticks
    return CPUTicks(busy: UInt64(user) + UInt64(system) + UInt64(nice), idle: UInt64(idle))
  }

  static func memory() -> MachineResources.Memory? {
    var vm = vm_statistics64()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: vm) / MemoryLayout<integer_t>.size)
    let host = mach_host_self()
    defer { mach_port_deallocate(mach_task_self_, host) }
    let result = withUnsafeMutablePointer(to: &vm) { pointer in
      pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        host_statistics64(host, HOST_VM_INFO64, $0, &count)
      }
    }
    guard result == KERN_SUCCESS else { return nil }
    // Anonymous memory, wired pages and the physical compressor footprint.
    // Leave file cache and purgeable pages available.
    let pages = max(0, Int64(vm.internal_page_count) - Int64(vm.purgeable_count))
      + Int64(vm.wire_count) + Int64(vm.compressor_page_count)
    let total = Int64(ProcessInfo.processInfo.physicalMemory)
    guard total > 0, pages > 0 else { return nil }
    return .init(usedBytes: min(total, pages * Int64(getpagesize())), totalBytes: total)
  }

  static var thermalState: MachineResources.ThermalState? {
    switch ProcessInfo.processInfo.thermalState {
    case .nominal: .nominal
    case .fair: .fair
    case .serious: .serious
    case .critical: .critical
    @unknown default: nil
    }
  }
}
#endif
