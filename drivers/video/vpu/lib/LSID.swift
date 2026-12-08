// SPDX-License-Identifier: BSD-3-Clause

// Attaching a session to a LSID, scheduling it and taking it off again
// (linlon-vpu 01 sections 1.3 and 1.4): the register sequences, over the
// engine's register file.

public enum VPULSIDError: Error, Equatable, Sendable, CustomStringConvertible {
  case inUse(lsid: Int, allocation: UInt32)
  case terminateTimedOut(lsid: Int)
  case queueFull

  public var description: String {
    switch self {
    case .inUse(let l, let a): return "LSID \(l) is allocated (\(a))"
    case .terminateTimedOut(let l): return "LSID \(l) did not finish terminating"
    case .queueFull: return "the job queue has no empty entry"
    }
  }
}

/// What a detach saves for a later attach (01 section 1.4.2).
public struct VPUSavedLSID: Equatable, Sendable {
  public var control: UInt32
  public var mmuControl: UInt32
  public var doorbell: UInt32
  public var nonProtected: UInt32
}

public struct VPULSIDController<E: VPURegisterFile, C: VPUClock> {
  public let engine: E
  public let clock: C
  /// The bound on the waits a termination makes (01 section 1.4.3: 100 ms).
  public var terminateTimeout: Int64 = 100_000_000
  /// AXI bus attributes written on an attach (01 section 1.4: the vendor's defaults).
  public static var defaultBusAttributes: [UInt32] { [0x33, 0x22, 0x33, 0x33] }

  public init(engine: E, clock: C) {
    self.engine = engine
    self.clock = clock
  }

  func reg(_ lsid: Int, _ offset: Int) -> Int { LSIDRegister.base(lsid) + offset }

  /// Attach (01 section 1.4.1): allocate, terminate whatever the slot held, set its cores, its table, its bus
  /// attributes and its interrupt and doorbell, then allow it to be scheduled. Doesn't queue it.
  public func attach(lsid: Int, coreMask: UInt8, cores: Int, mmuControl: UInt32, doorbell: UInt32 = 0) throws(VPULSIDError) {
    let allocation = engine.load32(reg(lsid, LSIDRegister.allocation))
    guard allocation == 0 else { throw .inUse(lsid: lsid, allocation: allocation) }
    engine.store32(reg(lsid, LSIDRegister.allocation), 1)
    engine.store32(reg(lsid, LSIDRegister.terminate), 1)
    let deadline = clock.now() + terminateTimeout
    while engine.load32(reg(lsid, LSIDRegister.terminate)) != 0 {
      if clock.now() > deadline { throw .terminateTimedOut(lsid: lsid) }
      clock.pause(nanoseconds: 1_000)
    }
    engine.store32(reg(lsid, LSIDRegister.control), vpuLSIDControl(coreMask: coreMask, cores: cores))
    engine.store32(reg(lsid, LSIDRegister.mmuControl), mmuControl)
    engine.store32(reg(lsid, LSIDRegister.flushAll), 0)
    var i = 0
    for a in Self.defaultBusAttributes {
      engine.store32(reg(lsid, LSIDRegister.busAttribute + 4 * i), a)
      i += 1
    }
    engine.store32(reg(lsid, LSIDRegister.engineInterrupt), 0)
    engine.store32(reg(lsid, LSIDRegister.hostDoorbell), doorbell)
    engine.barrier()
    engine.store32(reg(lsid, LSIDRegister.schedule), 1)
  }

  /// Adds the LSID to the job queue (01 section 1.3), the scheduler off while the queue changes.
  public func enqueue(lsid: Int, cores: Int) throws(VPULSIDError) {
    engine.store32(VPURegister.enable, 0)
    guard let queue = VPUJobQueue.adding(engine.load32(VPURegister.jobQueue), lsid: lsid, cores: cores) else {
      engine.store32(VPURegister.enable, 1)
      throw .queueFull
    }
    engine.store32(VPURegister.jobQueue, queue)
    engine.store32(VPURegister.enable, 1)
  }

  /// Takes the LSID out of the job queue.
  public func dequeue(lsid: Int) {
    engine.store32(VPURegister.enable, 0)
    engine.store32(VPURegister.jobQueue, VPUJobQueue.removing(engine.load32(VPURegister.jobQueue), lsid: lsid))
    engine.store32(VPURegister.enable, 1)
  }

  /// Rings the firmware's doorbell for the session on `lsid`.
  public func ring(lsid: Int) { engine.store32(reg(lsid, LSIDRegister.hostDoorbell), 1) }

  /// The LSIDs whose engine-to-host interrupt is raised (global `IRQVE`), and the acknowledge of one.
  public func raised() -> UInt32 { engine.load32(VPURegister.irqSummary) & 0xF }
  public func acknowledge(lsid: Int) {
    engine.store32(reg(lsid, LSIDRegister.engineInterrupt), 0)
    // Acknowledged before anything is looked at, or a signal raised meanwhile is erased unseen (00 section 0.8).
    engine.barrier()
  }

  /// Terminate (01 section 1.4.3): out of the queue, everything on it ended, then detached.
  public func terminate(lsid: Int) throws(VPULSIDError) -> VPUSavedLSID? {
    dequeue(lsid: lsid)
    engine.store32(reg(lsid, LSIDRegister.terminate), 1)
    let deadline = clock.now() + terminateTimeout
    while engine.load32(reg(lsid, LSIDRegister.terminate)) != 0 {
      if clock.now() > deadline { throw .terminateTimedOut(lsid: lsid) }
      clock.pause(nanoseconds: 1_000)
    }
    return detach(lsid: lsid)
  }

  /// Detach (01 section 1.4.2): schedule off, the words a re-attach needs saved, the slot freed.
  public func detach(lsid: Int) -> VPUSavedLSID? {
    guard engine.load32(reg(lsid, LSIDRegister.allocation)) != 0 else { return nil }
    engine.store32(reg(lsid, LSIDRegister.schedule), 0)
    let saved = VPUSavedLSID(
      control: engine.load32(reg(lsid, LSIDRegister.control)), mmuControl: engine.load32(reg(lsid, LSIDRegister.mmuControl)),
      doorbell: engine.load32(reg(lsid, LSIDRegister.hostDoorbell)),
      nonProtected: engine.load32(reg(lsid, LSIDRegister.nonProtected)))
    engine.store32(reg(lsid, LSIDRegister.allocation), 0)
    return saved
  }
}
