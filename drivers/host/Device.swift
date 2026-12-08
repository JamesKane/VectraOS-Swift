// SPDX-License-Identifier: BSD-3-Clause

// A driver host's device (architecture §9): exactly the MMIO, IRQ, BTI and
// I/O port handles for it, which devmgr grants (drivers/devmgr/lib's
// Grants.swift) as startup handles of type `HandleType.device`, whose
// argument says which: 0-5 the BAR of that index, `configSpace` the
// configuration space, `interruptBase` plus the trigger mode the first
// interrupt and `indexedInterruptBase` plus 16 times the index plus the mode
// each later one (`DeviceHandle.interrupt(index:_:)`), `dmaBTI` the BTI, `msiAllocation` an MSI allocation,
// `firmwareCall` an SMC resource for the firmware it calls. A
// driver waits for its interrupt on a port bound to it (`InterruptPort`:
// V1's object_bind and interrupt_ack, D20, D40).
//
// A register window comes as an MMIO resource, or, for an ACPI platform
// device, as a physical VMO devmgr made from its resource and bound to the
// device's supplies (D170). The VMO's name says what the resource would:
// `windowName`. `map(bar:)` and `bar(_:)` take either; and a host that was
// given a VMO ends when its supplies end (`releasesOnSupplyEnd`).

import Sys

public enum DeviceHandle {
  /// The argument of the configuration space's resource.
  public static let configSpace: UInt32 = 0x10

  /// The interrupt's argument, plus its mode's value (Interrupt.Mode).
  public static let interruptBase: UInt32 = 0x100
  public static let dmaBTI: UInt32 = 0x20
  public static var bti: UInt32 { HandleType.info(HandleType.device, dmaBTI) }
  /// An MSI allocation for a function with MSI-X or MSI (croi K9d).
  public static let msiAllocation: UInt32 = 0x30
  public static var msi: UInt32 { HandleType.info(HandleType.device, msiAllocation) }
  /// An SMC resource for firmware the device's driver calls (arm64).
  public static let firmwareCall: UInt32 = 0x40
  public static var smc: UInt32 { HandleType.info(HandleType.device, firmwareCall) }

  public static func bar(_ index: Int) -> UInt32 { HandleType.info(HandleType.device, UInt32(index)) }

  /// The argument of interrupt 1 and on: this plus 16 times the index plus
  /// the trigger mode's value (at most 8). Interrupt 0 keeps `interruptBase`,
  /// so a host that asks for one interrupt is granted what it was.
  public static let indexedInterruptBase: UInt32 = 0x200
  /// Interrupts a device is granted, at most (indices 0 to 15).
  public static let interruptLimit = 16

  /// The name of a window VMO devmgr grants in place of a BAR's resource
  /// (a VMO has no physical address to ask for): `m` and the range's base
  /// and size in hex, which fits the 31 bytes of a name.
  public static func windowName(base: UInt64, size: UInt64) -> String {
    "m" + String(base, radix: 16) + ":" + String(size, radix: 16)
  }

  /// The range a window VMO's name says, or nil for any other name.
  public static func parseWindow(_ name: String) -> (base: UInt64, size: UInt64)? {
    var base: UInt64 = 0, size: UInt64 = 0, digits = 0
    var seenColon = false, first = true
    for c in name.utf8 {
      if first {
        guard c == UInt8(ascii: "m") else { return nil }
        first = false
        continue
      }
      if c == UInt8(ascii: ":") {
        guard !seenColon, digits > 0 else { return nil }
        seenColon = true
        digits = 0
        continue
      }
      let v: UInt64
      switch c {
      case UInt8(ascii: "0")...UInt8(ascii: "9"): v = UInt64(c - UInt8(ascii: "0"))
      case UInt8(ascii: "a")...UInt8(ascii: "f"): v = UInt64(c - UInt8(ascii: "a")) + 10
      default: return nil
      }
      guard digits < 16 else { return nil }
      digits += 1
      if seenColon { size = size << 4 | v } else { base = base << 4 | v }
    }
    return seenColon && digits > 0 ? (base, size) : nil
  }
  public static var config: UInt32 { HandleType.info(HandleType.device, configSpace) }
  public static func interrupt(_ mode: Interrupt.Mode) -> UInt32 {
    HandleType.info(HandleType.device, interruptBase + mode.rawValue)
  }

  /// The info word of the device's interrupt number `index` (its place in
  /// the device's description: panthor's 0 JOB, 1 MMU, 2 GPU), of mode `mode`.
  public static func interrupt(index: Int, _ mode: Interrupt.Mode) -> UInt32 {
    precondition(index >= 0 && index < interruptLimit)
    if index == 0 { return interrupt(mode) }
    return HandleType.info(HandleType.device, indexedInterruptBase + UInt32(index) << 4 + mode.rawValue)
  }

  /// What an interrupt's argument says: its index and mode, or nil for any
  /// other argument.
  public static func parseInterrupt(argument a: UInt32) -> (index: Int, mode: Interrupt.Mode)? {
    if a >= interruptBase && a < interruptBase + 16 {
      guard let mode = Interrupt.Mode(rawValue: a - interruptBase) else { return nil }
      return (0, mode)
    }
    if a >= indexedInterruptBase && a < indexedInterruptBase + UInt32(interruptLimit) << 4 {
      guard let mode = Interrupt.Mode(rawValue: (a - indexedInterruptBase) & 15) else { return nil }
      return (Int((a - indexedInterruptBase) >> 4), mode)
    }
    return nil
  }
}

/// A driver host's device: the resources it was started with, taken by
/// their info words (natively `Startup.current.take`).
public struct DeviceResources: ~Copyable {
  var bars: [(index: Int, handle: UInt32)] = []
  var config: UInt32 = 0
  var irq: UInt32 = 0
  /// Interrupts 1 and on, by index.
  var laterIRQs: [(index: Int, handle: UInt32, mode: Interrupt.Mode)] = []
  var bti: UInt32 = 0
  var msi: UInt32 = 0
  var smc: UInt32 = 0
  /// The BARs that came as window VMOs (D170), with the range each stands for.
  var windows: [(index: Int, base: UInt64, size: UInt64)] = []
  /// The interrupt's trigger mode, if one was granted.
  public private(set) var interruptMode: Interrupt.Mode?

  /// `releasesOnSupplyEnd`: when devmgr ends the supplies a window VMO is
  /// bound to (SUPPLY_ENDING on it), the host says so, runs the steps its
  /// driver added to `HostShutdown.shared` and exits, which
  /// releases every handle and mapping it holds (D170). A driver that
  /// wants to quiesce and release in place passes false and handles
  /// `Supply.endingSignal` itself; none does yet.
  public init(take: (UInt32) -> UInt32?, releasesOnSupplyEnd: Bool = true) {
    for i in 0..<6 {
      if let h = take(DeviceHandle.bar(i)) {
        bars.append((i, h))
        if let w = DeviceResources.window(h) { windows.append((i, w.base, w.size)) }
      }
    }
    config = take(DeviceHandle.config) ?? 0
    bti = take(DeviceHandle.bti) ?? 0
    msi = take(DeviceHandle.msi) ?? 0
    smc = take(DeviceHandle.smc) ?? 0
    for mode in [Interrupt.Mode.default, .edgeLow, .edgeHigh, .levelLow, .levelHigh] {
      if let h = take(DeviceHandle.interrupt(mode)) {
        irq = h
        interruptMode = mode
      }
    }
    for index in 1..<DeviceHandle.interruptLimit {
      for mode in [Interrupt.Mode.default, .edgeLow, .edgeHigh, .levelLow, .levelHigh] {
        if let h = take(DeviceHandle.interrupt(index: index, mode)) { laterIRQs.append((index, h, mode)) }
      }
    }
    if releasesOnSupplyEnd, let first = windows.first, let raw = bars.first(where: { $0.index == first.index })?.handle {
      DeviceResources.watchSupply(raw)
    }
  }

  /// The range window `raw` stands for, if it is a window VMO (by the
  /// handle's object type, then its name), else nil: a resource.
  static func window(_ raw: UInt32) -> (base: UInt64, size: UInt64)? {
    let h = Handle(raw: raw)  // still the caller's
    var name: String?
    if let info = try? h.info(), info.type == ObjectType.vmo { name = try? h.name() }
    _ = h.release()
    guard let name else { return nil }
    return DeviceHandle.parseWindow(name)
  }

  /// A thread that waits for SUPPLY_ENDING on window `raw` and, when it
  /// fires, ends the host, saying `<driver>: supply ending: releasing` (DEBUG).
  static func watchSupply(_ raw: UInt32) {
    let h = Handle(raw: raw)
    let copy = try? h.duplicate()
    _ = h.release()
    guard let copy else { return }
    let watched = copy.release()
    let path = Array((Startup.current.args.first ?? "?").utf8)
    let name = String(decoding: path[(path.lastIndex(of: UInt8(ascii: "/")).map { $0 + 1 } ?? 0)...], as: UTF8.self)
    _ = try? Thread.spawn {
      let vmo = Handle(raw: watched)
      _ = try? vmo.wait(for: Supply.endingSignal)
      Log.debug(name + ": supply ending: releasing")
      // What the driver asked to do first (HostShutdown), while its device
      // is still powered.
      HostShutdown.shared.run()
      Process.exit(code: 0)
    }.release()
  }

  deinit {
    for b in bars { close(raw: b.handle) }
    if config != 0 { close(raw: config) }
    if irq != 0 { close(raw: irq) }
    for l in laterIRQs { close(raw: l.handle) }
    if bti != 0 { close(raw: bti) }
    if msi != 0 { close(raw: msi) }
    if smc != 0 { close(raw: smc) }
  }

  /// The SMC resource for the firmware its driver calls, which the
  /// caller owns from then on.
  public mutating func takeSMC() -> Handle? {
    guard smc != 0 else { return nil }
    let h = Handle(raw: smc)
    smc = 0
    return h
  }

  /// Whether an MSI allocation was granted.
  public var hasMSI: Bool { msi != 0 }

  /// MSI interrupt `id` from the allocation, its MSI-X table at `offset` in
  /// BAR `bar` (a physical VMO over the BAR is made for croi to program it).
  public func msixInterrupt(id: UInt32, bar: Int, offset: Int) throws(Status) -> Handle {
    guard msi != 0, let raw = bars.first(where: { $0.index == bar })?.handle else { throw .notFound }
    let vmo = try borrowed(raw) { (h: borrowing Handle) throws(Status) in
      let info = try Resource.info(h)
      let base = info.base & ~4095
      return try VMO.physical(resource: h, address: base, size: Int((info.base - base + info.size + 4095) & ~4095))
    }
    return try borrowed(msi) { (allocation: borrowing Handle) throws(Status) in
      try Interrupt.msi(allocation: allocation, id: id, vmo: vmo, offset: offset, msix: true)
    }
  }

  /// The device's BTI, which the caller owns from then on.
  public mutating func takeBTI() -> Handle? {
    guard bti != 0 else { return nil }
    let h = Handle(raw: bti)
    bti = 0
    return h
  }

  /// The interrupt's number (the GSI), if one was granted.
  public func interruptNumber() throws(Status) -> UInt32 { try interruptNumber(index: 0) }

  /// The indices of the interrupts granted (devmgr skips one it can't make
  /// after the first, and the ones after it keep their indices).
  public var interruptIndices: [Int] {
    (irq != 0 ? [0] : []) + laterIRQs.map { $0.index }
  }

  func interruptResource(_ index: Int) -> (raw: UInt32, mode: Interrupt.Mode)? {
    if index == 0 { return irq != 0 ? interruptMode.map { (irq, $0) } : nil }
    return laterIRQs.first { $0.index == index }.map { ($0.handle, $0.mode) }
  }

  /// Interrupt `index`'s number (the GSI), if it was granted.
  public func interruptNumber(index: Int) throws(Status) -> UInt32 {
    guard let r = interruptResource(index) else { throw .notFound }
    return try borrowed(r.raw) { (h: borrowing Handle) throws(Status) in UInt32(truncatingIfNeeded: try Resource.info(h).base) }
  }

  /// The device's interrupt object, to wait for through an `InterruptPort`.
  public func interrupt() throws(Status) -> Handle { try interrupt(index: 0) }

  /// The interrupt object of the device's interrupt number `index`.
  public func interrupt(index: Int) throws(Status) -> Handle {
    guard let r = interruptResource(index) else { throw .notFound }
    let number = try interruptNumber(index: index)
    return try borrowed(r.raw) { (h: borrowing Handle) throws(Status) in
      try Interrupt.create(resource: h, number: number, mode: r.mode)
    }
  }

  /// The BARs it may use.
  public var barIndices: [Int] { bars.map { $0.index } }

  /// What resource `index` grants: base and size, and whether it is I/O ports.
  public func bar(_ index: Int) throws(Status) -> ResourceInfo {
    guard let raw = bars.first(where: { $0.index == index })?.handle else { throw .notFound }
    if let w = windows.first(where: { $0.index == index }) {
      return ResourceInfo(kind: ResourceKind.mmio.rawValue, flags: 0, base: w.base, size: w.size, name: "")
    }
    return try borrowed(raw) { (h: borrowing Handle) throws(Status) in try Resource.info(h) }
  }

  /// Calls `body` with BAR `index`'s resource, which stays this value's (a
  /// window VMO where devmgr granted one: `isWindow`).
  public func borrowedBAR<R: ~Copyable>(_ index: Int, _ body: (borrowing Handle) throws(Status) -> R) throws(Status) -> R {
    guard let raw = bars.first(where: { $0.index == index })?.handle else { throw .notFound }
    return try borrowed(raw, body)
  }

  /// Whether BAR `index` came as a window VMO, not a resource.
  public func isWindow(_ index: Int) -> Bool { windows.contains { $0.index == index } }

  /// BAR `index` (memory) mapped uncached, as device registers are: from
  /// its resource, or its window VMO.
  public func map(bar index: Int, extent: Int = 0) throws(Status) -> Registers {
    guard let raw = bars.first(where: { $0.index == index })?.handle else { throw .notFound }
    if let w = windows.first(where: { $0.index == index }) {
      return try borrowed(raw) { (h: borrowing Handle) throws(Status) in
        try Registers.map(window: h, base: w.base, size: w.size, extent: extent)
      }
    }
    return try borrowed(raw) { (h: borrowing Handle) throws(Status) in try Registers.map(h, extent: extent) }
  }

  /// The function's configuration space, mapped.
  public func mapConfig() throws(Status) -> Registers {
    guard config != 0 else { throw .notFound }
    return try map(config)
  }

  func map(_ raw: UInt32) throws(Status) -> Registers {
    try borrowed(raw) { (h: borrowing Handle) throws(Status) in try Registers.map(h) }
  }

  func borrowed<R: ~Copyable>(_ raw: UInt32, _ body: (borrowing Handle) throws(Status) -> R) throws(Status) -> R {
    let h = Handle(raw: raw)  // still owned by the DeviceResources
    let result: Result<R, Status>
    do throws(Status) { result = .success(try body(h)) } catch { result = .failure(error) }
    _ = h.release()
    return try result.get()
  }
}

/// An interrupt waited for on a port of its own: each packet is one
/// firing, and a level interrupt stays masked from then until `ack`.
public struct InterruptPort: ~Copyable {
  let interrupt: Handle
  let port: Handle

  public init(_ interrupt: consuming Handle) throws(Status) {
    let port = try Port.create(bindToInterrupt: true)
    try Interrupt.bind(interrupt, port: port, key: 1)
    self.interrupt = interrupt
    self.port = port
  }

  /// Waits until it fires or `deadline` (timedOut); when it fired.
  public func wait(deadline: Int64 = infiniteDeadline) throws(Status) -> Int64 {
    Int64(bitPattern: try Port.wait(port, deadline: deadline).payload.0)
  }

  /// Waits until it fires, or another thread's `wake`, or `deadline`
  /// (timedOut): the packet's key, 1 for the interrupt, 2 for a wake.
  public func waitKey(deadline: Int64 = infiniteDeadline) throws(Status) -> UInt64 {
    try Port.wait(port, deadline: deadline).key
  }

  /// Ends a wait that has none to end it, or the next one at once: a packet
  /// of its own, from any thread.
  public func wake() { try? Port.queue(port, Packet(key: 2)) }

  /// Re-arms it once the device has been served.
  public func ack() throws(Status) { try Interrupt.ack(interrupt) }
}

/// A device's interrupt served on a thread of its own. Each wait ends when
/// it fires, or, where `lossy` says an interrupt can be lost (PCI's INTx, a
/// shared line), after 50 ms (a poll); a device's own wired line can't, and
/// its thread sleeps until there is something to serve. `next`, when it gives a time, ends one sooner. `serve` is told whether
/// it fired, and acks it with `ack` where the device needs (before or
/// after reading the cause). The counts are a status's `interrupts` and
/// `polls`.
public final class InterruptThread: @unchecked Sendable {
  let lock = Lock()
  var fired = 0, polled = 0

  /// How many waits ended with the interrupt, and how many timed out.
  public var counts: (interrupts: Int, polls: Int) { lock.withLock { (fired, polled) } }

  public init(_ irq: borrowing Handle, lossy: Bool, next: @escaping @Sendable () -> Int64? = { nil },
              serve: @escaping @Sendable (_ fired: Bool, _ ack: () -> Void) -> Void) throws(Status)
  {
    let port = try Port.create(bindToInterrupt: true)
    try Interrupt.bind(irq, port: port, key: 1)
    let portRaw = port.release(), irqRaw = try irq.duplicate().release()
    _ = try Thread.spawn { [self] in
      let port = Handle(raw: portRaw), irq = Handle(raw: irqRaw)
      while true {
        var deadline = lossy ? Clock.monotonic() + 50_000_000 : infiniteDeadline
        if let due = next() { deadline = min(deadline, due) }
        let interrupted = (try? Port.wait(port, deadline: deadline)) != nil
        lock.withLock { if interrupted { fired += 1 } else { polled += 1 } }
        serve(interrupted) { try? Interrupt.ack(irq) }
      }
    }.release()
  }
}

/// A PCI function's capability list in its configuration space: each
/// capability's offset, in order (at most 48, against a looped list).
public func pciCapabilities(_ config: borrowing Registers) -> [Int] {
  var list: [Int] = []
  guard config.load16(0x06) & 0x10 != 0 else { return list }
  var next = Int(config.load8(0x34) & 0xFC)
  while next >= 0x40, list.count < 48 {
    list.append(next)
    next = Int(config.load8(next + 1) & 0xFC)
  }
  return list
}

/// A PCI function's capability `id`: its offset, or nil.
public func pciCapability(_ config: borrowing Registers, _ id: UInt8) -> Int? {
  pciCapabilities(config).first { config.load8($0) == id }
}

/// A PCI function's interrupt for a driver that isn't virtio's: MSI-X
/// vector 0 where devmgr granted an allocation and the function has the
/// capability (its table where the capability says, MSI-X enabled and
/// INTx off), else its INTx, on.
public final class PCIInterrupt: @unchecked Sendable {
  public let handle: Handle
  public let msix: Bool

  public init(_ resources: borrowing DeviceResources, config: borrowing Registers) throws(Status) {
    if resources.hasMSI, let cap = pciCapability(config, 0x11) {
      let table = config.load32(cap + 4)
      if let h = try? resources.msixInterrupt(id: 0, bar: Int(table & 7), offset: Int(table & ~7)) {
        config.store16(cap + 2, (config.load16(cap + 2) | 0x8000) & ~UInt16(0x4000))
        config.store16(4, config.load16(4) | 0x400)
        handle = h
        msix = true
        return
      }
    }
    handle = try resources.interrupt()
    config.store16(4, config.load16(4) & ~UInt16(0x400))
    msix = false
  }
}
