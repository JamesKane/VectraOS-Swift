// SPDX-License-Identifier: BSD-3-Clause

// USB mass storage as bin/xhci drives it (xhci(3)): the Bulk-Only Transport
// (USB-IF, Mass Storage Class Bulk-Only Transport 1.0) and the SCSI
// commands a stick takes (T10's SPC-4 and SBC-3): INQUIRY, TEST UNIT READY,
// REQUEST SENSE, MODE SENSE(6), READ CAPACITY(10) and (16), READ and WRITE
// (10) and (16), SYNCHRONIZE CACHE(10). The transport's bulk pipes are a
// `BulkTransport`, so the state machine runs against a model device in the
// host tests (drivers/usb/tests) and against a controller's endpoints in
// the driver. Nothing here waits or allocates DMA memory: the driver's
// storage thread (drivers/usb/bus/Storage.swift) calls it.

// MARK: Wire formats

/// A Command Block Wrapper (BOT 1.0 §5.1), 31 bytes.
public struct CBW: Equatable, Sendable {
  public static let signature: UInt32 = 0x4342_5355  // "USBC"
  public static let length = 31

  public var tag: UInt32
  public var dataLength: UInt32
  public var toHost: Bool
  public var lun: UInt8
  public var block: [UInt8]

  /// nil for a command block that isn't 1 to 16 bytes.
  public init?(tag: UInt32, dataLength: UInt32, toHost: Bool, lun: UInt8 = 0, block: [UInt8]) {
    guard block.count >= 1, block.count <= 16 else { return nil }
    self.tag = tag
    self.dataLength = dataLength
    self.toHost = toHost
    self.lun = lun & 0x0F
    self.block = block
  }

  public var bytes: [UInt8] {
    var b = [UInt8](repeating: 0, count: Self.length)
    put32(&b, 0, Self.signature)
    put32(&b, 4, tag)
    put32(&b, 8, dataLength)
    b[12] = toHost ? 0x80 : 0
    b[13] = lun
    b[14] = UInt8(block.count)
    for (i, v) in block.enumerated() { b[15 + i] = v }
    return b
  }

  /// A wrapper as a device reads it: nil unless it is 31 bytes with the
  /// signature and a command block of 1 to 16 bytes (BOT 1.0 §6.2's
  /// valid and meaningful CBW, without the device's LUN check).
  public init?(_ b: [UInt8]) {
    guard b.count == Self.length, get32(b, 0) == Self.signature else { return nil }
    let n = Int(b[14] & 0x1F)
    guard n >= 1, n <= 16, b[12] & 0x7F == 0, b[13] & 0xF0 == 0 else { return nil }
    self.init(tag: get32(b, 4), dataLength: get32(b, 8), toHost: b[12] & 0x80 != 0, lun: b[13],
              block: Array(b[15..<(15 + n)]))
  }
}

/// A Command Status Wrapper (BOT 1.0 §5.2), 13 bytes.
public struct CSW: Equatable, Sendable {
  public static let signature: UInt32 = 0x5342_5355  // "USBS"
  public static let length = 13
  public static let passed: UInt8 = 0, failed: UInt8 = 1, phaseError: UInt8 = 2

  public var tag: UInt32
  public var residue: UInt32
  public var status: UInt8

  public init(tag: UInt32, residue: UInt32, status: UInt8) {
    self.tag = tag
    self.residue = residue
    self.status = status
  }

  /// A valid CSW (BOT 1.0 §6.3): 13 bytes, and the signature.
  public init?(_ b: [UInt8]) {
    guard b.count == Self.length, get32(b, 0) == Self.signature else { return nil }
    self.init(tag: get32(b, 4), residue: get32(b, 8), status: b[12])
  }

  public var bytes: [UInt8] {
    var b = [UInt8](repeating: 0, count: Self.length)
    put32(&b, 0, Self.signature)
    put32(&b, 4, tag)
    put32(&b, 8, residue)
    b[12] = status
    return b
  }

  /// Meaningful for `cbw` (BOT 1.0 §6.3): its tag, a status of 0, 1 or 2,
  /// and, unless it says phase error, a residue within the length asked.
  public func isMeaningful(for cbw: CBW) -> Bool {
    guard tag == cbw.tag, status <= Self.phaseError else { return false }
    return status == Self.phaseError || residue <= cbw.dataLength
  }
}

func put32(_ b: inout [UInt8], _ at: Int, _ v: UInt32) {
  for i in 0..<4 { b[at + i] = UInt8(truncatingIfNeeded: v >> (8 * UInt32(i))) }
}

func get32(_ b: [UInt8], _ at: Int) -> UInt32 {
  UInt32(b[at]) | UInt32(b[at + 1]) << 8 | UInt32(b[at + 2]) << 16 | UInt32(b[at + 3]) << 24
}

func putBE(_ b: inout [UInt8], _ at: Int, _ v: UInt64, bytes: Int) {
  for i in 0..<bytes { b[at + i] = UInt8(truncatingIfNeeded: v >> (8 * UInt64(bytes - 1 - i))) }
}

func getBE(_ b: [UInt8], _ at: Int, bytes: Int) -> UInt64 {
  var v: UInt64 = 0
  for i in 0..<bytes { v = v << 8 | UInt64(b[at + i]) }
  return v
}

/// The class requests (BOT 1.0 §3) and CLEAR_FEATURE(ENDPOINT_HALT) (USB
/// 2.0 §9.4.1) as setup packets.
extension SetupPacket {
  /// Bulk-Only Mass Storage Reset, for `interface`.
  public static func massStorageReset(interface: UInt8) -> SetupPacket {
    SetupPacket(requestType: 0x21, request: 0xFF, index: UInt16(interface))
  }
  /// CLEAR_FEATURE(ENDPOINT_HALT) on the endpoint at `address`.
  public static func clearEndpointHalt(address: UInt8) -> SetupPacket {
    SetupPacket(requestType: 0x02, request: 1, value: 0, index: UInt16(address))
  }
}

extension Interface {
  /// Mass storage over the Bulk-Only Transport: class 8, subclass 6 (SCSI
  /// transparent command set) or 2, 5 or 4 (ATAPI, SFF-8070, UFI: their
  /// commands are not SCSI's disk commands, so only 6 and 2, RBC, are
  /// taken), protocol 0x50.
  public var isBulkOnlyStorage: Bool {
    interfaceClass == 8 && (subclass == 6 || subclass == 2) && interfaceProtocol == 0x50
  }
  public var bulkIn: Endpoint? { endpoints.first { $0.type == 2 && $0.isIn } }
  public var bulkOut: Endpoint? { endpoints.first { $0.type == 2 && !$0.isIn } }
}

// MARK: SCSI

/// The command blocks (SPC-4 §6, SBC-3 §5), each as the bytes the CBW
/// carries.
public enum SCSI {
  public static func testUnitReady() -> [UInt8] { [0x00, 0, 0, 0, 0, 0] }
  public static func requestSense(_ length: UInt8 = 18) -> [UInt8] { [0x03, 0, 0, 0, length, 0] }
  public static func inquiry(_ length: UInt8 = 36) -> [UInt8] { [0x12, 0, 0, 0, length, 0] }
  /// MODE SENSE(6) of all pages (3F) or none, `length` bytes.
  public static func modeSense6(_ length: UInt8 = 4) -> [UInt8] { [0x1A, 0, 0x3F, 0, length, 0] }
  public static func readCapacity10() -> [UInt8] { [0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0] }
  /// SERVICE ACTION IN(16), READ CAPACITY(16): 32 bytes.
  public static func readCapacity16() -> [UInt8] {
    var b = [UInt8](repeating: 0, count: 16)
    b[0] = 0x9E
    b[1] = 0x10
    putBE(&b, 10, 32, bytes: 4)
    return b
  }
  public static func read10(_ lba: UInt32, _ count: UInt16) -> [UInt8] { rw10(0x28, lba, count) }
  public static func write10(_ lba: UInt32, _ count: UInt16) -> [UInt8] { rw10(0x2A, lba, count) }
  public static func read16(_ lba: UInt64, _ count: UInt32) -> [UInt8] { rw16(0x88, lba, count) }
  public static func write16(_ lba: UInt64, _ count: UInt32) -> [UInt8] { rw16(0x8A, lba, count) }
  /// SYNCHRONIZE CACHE(10) of the whole medium (a block count of 0).
  public static func synchronizeCache10() -> [UInt8] { [0x35, 0, 0, 0, 0, 0, 0, 0, 0, 0] }

  static func rw10(_ op: UInt8, _ lba: UInt32, _ count: UInt16) -> [UInt8] {
    var b = [UInt8](repeating: 0, count: 10)
    b[0] = op
    putBE(&b, 2, UInt64(lba), bytes: 4)
    putBE(&b, 7, UInt64(count), bytes: 2)
    return b
  }

  static func rw16(_ op: UInt8, _ lba: UInt64, _ count: UInt32) -> [UInt8] {
    var b = [UInt8](repeating: 0, count: 16)
    b[0] = op
    putBE(&b, 2, lba, bytes: 8)
    putBE(&b, 10, UInt64(count), bytes: 4)
    return b
  }

  /// The 10-byte forms address up to 2^32 blocks and 65535 at a time.
  public static func read(_ lba: UInt64, _ count: Int) -> [UInt8] {
    lba + UInt64(count) <= 0x1_0000_0000 && count <= 0xFFFF
      ? read10(UInt32(lba), UInt16(count)) : read16(lba, UInt32(count))
  }
  public static func write(_ lba: UInt64, _ count: Int) -> [UInt8] {
    lba + UInt64(count) <= 0x1_0000_0000 && count <= 0xFFFF
      ? write10(UInt32(lba), UInt16(count)) : write16(lba, UInt32(count))
  }
}

/// What REQUEST SENSE said (SPC-4 §4.5): the key, the additional sense
/// code and its qualifier, from the fixed format (0x70, 0x71) or the
/// descriptor format's first bytes (0x72, 0x73).
public struct Sense: Equatable, Sendable {
  public var key: UInt8, code: UInt8, qualifier: UInt8

  public init(key: UInt8, code: UInt8, qualifier: UInt8) {
    self.key = key
    self.code = code
    self.qualifier = qualifier
  }

  public init?(_ b: [UInt8]) {
    guard b.count >= 8 else { return nil }
    switch b[0] & 0x7F {
    case 0x70, 0x71:
      key = b[2] & 0x0F
      code = b.count > 12 ? b[12] : 0
      qualifier = b.count > 13 ? b[13] : 0
    case 0x72, 0x73:
      key = b[1] & 0x0F
      code = b[2]
      qualifier = b[3]
    default:
      return nil
    }
  }

  public enum Kind: Equatable, Sendable {
    /// No sense, or a recovered error: the command did what it was asked.
    case ok
    /// Not ready (2): worth waiting for, unless no medium is present (3A).
    case notReady, noMedium
    /// A unit attention (6): the medium changed or the device reset; the
    /// command is tried again.
    case attention
    /// A medium or hardware error (3, 4), or anything else.
    case error
    case illegalRequest
    /// Write protected (7).
    case dataProtect
  }

  public var kind: Kind {
    switch key {
    case 0, 1: .ok
    case 2: code == 0x3A ? .noMedium : .notReady
    case 3, 4: .error
    case 5: .illegalRequest
    case 6: .attention
    case 7: .dataProtect
    default: .error
    }
  }
}

// MARK: Transport

public enum BulkResult: Equatable, Sendable {
  /// A bulk IN's bytes (a short packet ends it), or `moved` bytes of a
  /// bulk OUT.
  case moved(Int)
  /// The endpoint halted (a STALL handshake).
  case stalled
  /// A transaction error, a timeout, or a device that is gone.
  case failed
}

/// The device's two bulk pipes and its control pipe's recovery requests.
public protocol BulkTransport: AnyObject {
  /// A bulk OUT transfer of `bytes`.
  func send(_ bytes: [UInt8]) -> BulkResult
  /// A bulk IN transfer of up to `count` bytes: what came, with
  /// `.moved(bytes.count)`.
  func receive(_ count: Int) -> (BulkResult, [UInt8])
  /// CLEAR_FEATURE(ENDPOINT_HALT) of the IN or OUT endpoint, and the
  /// controller's side of it (the endpoint reset, the data toggle):
  /// whether it succeeded.
  func clearHalt(in isIn: Bool) -> Bool
  /// The Bulk-Only Mass Storage Reset request: whether it succeeded.
  func massStorageReset() -> Bool
  /// Waits `milliseconds` (a device that isn't ready yet).
  func pause(milliseconds: Int)
}

public enum Direction: Equatable, Sendable { case none, toHost, toDevice }

/// The Bulk-Only Transport's state machine (BOT 1.0 §5.3, §6.6, §6.7): a
/// CBW, the data stage, a CSW, and its failures recovered as the
/// specification has them.
public final class BulkOnly<T: BulkTransport> {
  public let transport: T
  var tag: UInt32 = 0
  /// What the status counts: reset recoveries, endpoint halts cleared, and
  /// statuses that were phase errors or weren't valid.
  public private(set) var resets = 0, halts = 0, phaseErrors = 0, invalid = 0

  public init(_ transport: T) { self.transport = transport }

  public enum Outcome: Equatable, Sendable {
    /// Command Passed.
    case passed
    /// Command Failed: a REQUEST SENSE says why.
    case failed
    /// The transport failed and was reset (recovery done): the command
    /// didn't run, or its outcome is unknown.
    case reset
    /// The transport failed and couldn't be reset.
    case dead
  }

  public struct Response: Equatable, Sendable {
    public var outcome: Outcome
    /// A data stage toward the host, as far as it came.
    public var data: [UInt8]
    public var residue: Int
  }

  /// Runs `block`: a data stage toward the host of up to `length` bytes, or
  /// away from it of `out`, or none.
  public func execute(_ block: [UInt8], direction: Direction = .none, length: Int = 0, out: [UInt8] = [])
    -> Response
  {
    tag &+= 1
    let size = direction == .toDevice ? out.count : length
    guard let cbw = CBW(tag: tag, dataLength: UInt32(size), toHost: direction == .toHost, block: block) else {
      return Response(outcome: .failed, data: [], residue: size)
    }
    // The command (§6.6.1): a failure or a stall is reset recovery.
    guard transport.send(cbw.bytes) == .moved(CBW.length) else { return recovered(size) }

    var data: [UInt8] = []
    switch direction {
    case .none:
      break
    case .toHost:
      let (result, bytes) = transport.receive(length)
      switch result {
      case .moved: data = bytes
      case .stalled: guard clear(in: true) else { return recovered(size) }  // §6.7.2: then the status
      case .failed: return recovered(size)
      }
    case .toDevice:
      switch transport.send(out) {
      case .moved: break
      case .stalled: guard clear(in: false) else { return recovered(size) }  // §6.7.3
      case .failed: return recovered(size)
      }
    }

    // The status (§6.7.1): a stall is cleared and the status read again,
    // once.
    var csw: CSW?
    for attempt in 0..<2 {
      let (result, bytes) = transport.receive(CSW.length)
      if case .moved = result {
        csw = CSW(bytes)
        if csw == nil { invalid += 1 }
        break
      }
      guard result == .stalled, attempt == 0, clear(in: true) else { return recovered(size) }
    }
    guard let csw, csw.isMeaningful(for: cbw) else {
      if csw != nil { invalid += 1 }
      return recovered(size)
    }
    if csw.status == CSW.phaseError {
      phaseErrors += 1
      return recovered(size)
    }
    return Response(outcome: csw.status == CSW.passed ? .passed : .failed, data: data, residue: Int(csw.residue))
  }

  func clear(in isIn: Bool) -> Bool {
    halts += 1
    return transport.clearHalt(in: isIn)
  }

  /// Reset recovery (§5.3.4): the reset request, then each endpoint's halt
  /// cleared.
  func recovered(_ size: Int) -> Response {
    resets += 1
    let ok = transport.massStorageReset() && transport.clearHalt(in: true) && transport.clearHalt(in: false)
    return Response(outcome: ok ? .reset : .dead, data: [], residue: size)
  }
}

// MARK: Disk

public enum SCSIError: Error, Equatable, Sendable {
  /// The device or its medium isn't a disk this reads, or a request is
  /// past its end.
  case notSupported, invalid
  /// A medium or hardware error, or a transport that kept failing.
  case io
  /// Write protected.
  case protect
  /// No medium.
  case noMedium
  /// The transport couldn't be reset: the device is let be.
  case gone

  public var text: String {
    switch self {
    case .notSupported: "not a disk this reads"
    case .invalid: "bad request"
    case .io: "i/o error"
    case .protect: "write protected"
    case .noMedium: "no medium"
    case .gone: "gone"
    }
  }
}

/// A direct-access block device behind a transport: what INQUIRY and READ
/// CAPACITY say of it, and its blocks read and written in pieces of at
/// most `maxBytes`.
public final class SCSIDisk<T: BulkTransport> {
  public let bot: BulkOnly<T>
  public private(set) var sectors: UInt64 = 0
  public private(set) var sectorSize = 512
  public private(set) var readOnly = false
  /// `VENDOR PRODUCT` as INQUIRY gives them.
  public private(set) var name = ""
  public private(set) var removable = false
  /// Commands that failed with a sense, and the last one's key, code and
  /// qualifier (0 for none).
  public private(set) var checkConditions = 0
  public private(set) var lastSense = Sense(key: 0, code: 0, qualifier: 0)
  /// The most bytes one command moves.
  public let maxBytes: Int
  /// Set when the transport couldn't be reset: every command fails.
  public private(set) var dead = false

  public init(_ transport: T, maxBytes: Int = 65536) {
    bot = BulkOnly(transport)
    self.maxBytes = maxBytes
  }

  /// The blocks in one command.
  public var chunkSectors: Int { max(maxBytes / sectorSize, 1) }

  /// A command with its sense handled: tried again after a unit attention
  /// or a transport reset or while the unit is becoming ready (up to
  /// `patience` tries, 100 ms apart for the last), its Command Failed
  /// turned into what REQUEST SENSE says.
  /// What the last command that failed was, and why, for the status.
  public private(set) var lastFailure = ""

  func run(_ block: [UInt8], direction: Direction = .none, length: Int = 0, out: [UInt8] = [], patience: Int = 3)
    throws(SCSIError) -> [UInt8]
  {
    var tries = 0
    while true {
      guard !dead else { throw SCSIError.gone }
      let r = bot.execute(block, direction: direction, length: length, out: out)
      tries += 1
      switch r.outcome {
      case .passed:
        return r.data
      case .dead:
        dead = true
        throw SCSIError.gone
      case .reset:
        lastFailure = "command 0x\(String(block[0], radix: 16)) needed the bus reset twice"
        guard tries < 2 else { throw SCSIError.io }
      case .failed:
        checkConditions += 1
        let s = sense()
        lastSense = s
        lastFailure = "command 0x\(String(block[0], radix: 16)): sense key \(s.key), code \(s.code), qualifier \(s.qualifier), try \(tries)"
        switch s.kind {
        case .ok:
          return r.data
        case .attention:
          guard tries < patience + 1 else { throw SCSIError.io }
        case .notReady:
          guard tries < patience + 1 else { throw SCSIError.io }
          bot.transport.pause(milliseconds: 100)
        case .noMedium: throw SCSIError.noMedium
        case .dataProtect: throw SCSIError.protect
        case .illegalRequest: throw SCSIError.invalid
        case .error: throw SCSIError.io
        }
      }
    }
  }

  /// REQUEST SENSE; no sense if it can't be had.
  func sense() -> Sense {
    let r = bot.execute(SCSI.requestSense(), direction: .toHost, length: 18)
    guard r.outcome == .passed || r.outcome == .failed, let s = Sense(r.data) else {
      return Sense(key: 4, code: 0, qualifier: 0)
    }
    return s
  }

  /// Looks at the device: INQUIRY (a direct-access device, its medium
  /// connected), the unit made ready, READ CAPACITY, MODE SENSE for write
  /// protection.
  public func probe() throws(SCSIError) {
    let id = try run(SCSI.inquiry(), direction: .toHost, length: 36)
    guard id.count >= 5 else { throw SCSIError.notSupported }
    let type = id[0] & 0x1F
    guard id[0] >> 5 == 0, type == 0x00 || type == 0x0E else { throw SCSIError.notSupported }
    removable = id[1] & 0x80 != 0
    name = id.count >= 32 ? Self.trimmed(Array(id[8..<16])) + " " + Self.trimmed(Array(id[16..<32])) : ""

    // Not ready is waited for, up to about 5 s, as a stick spins up.
    _ = try run(SCSI.testUnitReady(), patience: 40)

    var blockSize = 0
    let c10 = try run(SCSI.readCapacity10(), direction: .toHost, length: 8)
    guard c10.count == 8 else { throw SCSIError.io }
    let last = getBE(c10, 0, bytes: 4)
    blockSize = Int(getBE(c10, 4, bytes: 4))
    if last == 0xFFFF_FFFF {
      let c16 = try run(SCSI.readCapacity16(), direction: .toHost, length: 32)
      guard c16.count >= 12 else { throw SCSIError.io }
      sectors = getBE(c16, 0, bytes: 8) &+ 1
      blockSize = Int(getBE(c16, 8, bytes: 4))
    } else {
      sectors = last + 1
    }
    guard blockSize >= 512, blockSize <= 4096, blockSize & (blockSize - 1) == 0, sectors > 0 else {
      throw SCSIError.notSupported
    }
    sectorSize = blockSize

    // Write protection (MODE SENSE(6)'s device-specific parameter, bit 7);
    // a device that doesn't answer is taken to be writable.
    if let m = try? run(SCSI.modeSense6(), direction: .toHost, length: 4), m.count >= 3 {
      readOnly = m[2] & 0x80 != 0
    }
  }

  static func trimmed(_ b: [UInt8]) -> String {
    var end = b.count
    while end > 0, b[end - 1] == 0x20 || b[end - 1] == 0 { end -= 1 }
    var out: [UInt8] = []
    for c in b[0..<end] { out.append(c >= 0x20 && c < 0x7F ? c : 0x3F) }
    return String(decoding: out, as: UTF8.self)
  }

  /// `count` blocks from `sector`, at most `chunkSectors`.
  public func read(sector: UInt64, count: Int) throws(SCSIError) -> [UInt8] {
    try check(sector, count)
    let bytes = count * sectorSize
    let data = try run(SCSI.read(sector, count), direction: .toHost, length: bytes)
    guard data.count == bytes else { throw SCSIError.io }
    return data
  }

  /// Blocks written from `sector`: whole sectors, at most `chunkSectors`.
  /// A write protect that REQUEST SENSE reports makes the disk read only.
  public func write(sector: UInt64, _ bytes: [UInt8]) throws(SCSIError) {
    guard bytes.count % sectorSize == 0 else { throw SCSIError.invalid }
    let count = bytes.count / sectorSize
    try check(sector, count)
    guard !readOnly else { throw SCSIError.protect }
    do {
      _ = try run(SCSI.write(sector, count), direction: .toDevice, out: bytes)
    } catch {
      if error == .protect { readOnly = true }
      throw error
    }
  }

  func check(_ sector: UInt64, _ count: Int) throws(SCSIError) {
    guard count >= 1, count <= chunkSectors, sector < sectors, UInt64(count) <= sectors - sector else {
      throw SCSIError.invalid
    }
  }

  /// SYNCHRONIZE CACHE: a device that doesn't have the command has no
  /// cache to flush.
  public func flush() throws(SCSIError) {
    do {
      _ = try run(SCSI.synchronizeCache10())
    } catch {
      if error != .invalid { throw error }
    }
  }
}
