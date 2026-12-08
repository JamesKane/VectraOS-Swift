// SPDX-License-Identifier: BSD-3-Clause

// The shared-memory queues between the host and a session's firmware
// (linlon-vpu 03 section 3.3): one page each way, 16 bytes of indices and
// checksum words, then a ring of 1020 32-bit words. Each side writes only its
// own page. A message is a header (code u16, size u16) and its payload, padded
// to whole words, and may wrap at the ring's end.

/// A 4 KiB page of the queues' shared memory, read and written a word at a time.
public protocol VPUWordMemory {
  func load32(_ offset: Int) -> UInt32
  func store32(_ offset: Int, _ value: UInt32)
  /// Orders every earlier store before the next one (and, for a non-coherent engine, makes it visible).
  func barrier()
}

/// A message: its code and the payload's bytes (03 section 3.5).
public struct VPUMessage: Equatable, Sendable {
  public var code: UInt16
  public var payload: [UInt8]
  public init(code: UInt16, payload: [UInt8] = []) {
    self.code = code
    self.payload = payload
  }

  public func u32(_ offset: Int) -> UInt32? {
    guard offset >= 0 && offset + 4 <= payload.count else { return nil }
    return UInt32(payload[offset]) | UInt32(payload[offset + 1]) << 8 | UInt32(payload[offset + 2]) << 16
      | UInt32(payload[offset + 3]) << 24
  }
}

public enum VPUQueue {
  public static let ringWords = 1020
  public static let ringOffset = 0x10
  /// Codes the firmware may send (03 section 3.3.3).
  public static let firmwareCodes: ClosedRange<UInt16> = 2001...3004

  /// Words a message of `size` payload bytes takes.
  public static func words(payload size: Int) -> Int { (4 + size + 3) / 4 }
}

/// A read that was left: the header found, where, and the words the index said there were.
public struct VPURefused: Equatable, Sendable {
  public var header: UInt32 = 0
  public var at = 0
  public var available = 0
}

/// The host's end of a channel: writes the host page, reads the firmware page.
public struct VPUChannel<Host: VPUWordMemory, Firmware: VPUWordMemory> {
  public let host: Host
  public let firmware: Firmware
  /// The host's write index into its ring, and its read index into the firmware's.
  public private(set) var writeIndex = 0
  public private(set) var readIndex = 0
  /// Checksums on the host-written side (03 section 3.3.4): the running sum and the three reserved words.
  public let checksums: Bool
  var sum: UInt32 = 0
  var reserved: [UInt32] = [0, 0, 0]
  /// Reads that found no valid message where the firmware's index said one was, and were left to be made again.
  public private(set) var unready = 0
  /// What the last of those reads found.
  public private(set) var refused = VPURefused()

  public init(host: Host, firmware: Firmware, checksums: Bool = false) {
    self.host = host
    self.firmware = firmware
    self.checksums = checksums
    publish()
  }

  /// Both indices into the host page, in its first word (`out_rpos` low, `in_wpos` high).
  mutating func publish() {
    host.store32(0, UInt32(readIndex) | UInt32(writeIndex) << 16)
  }

  /// Words of the firmware's ring the host has not taken.
  public var waiting: Int {
    var n = Int(firmware.load32(0) & 0xFFFF) - readIndex
    if n < 0 { n += VPUQueue.ringWords }
    return n
  }

  /// Words the firmware has not yet read from the host ring: the ring's used part.
  public var pending: Int {
    let fwRead = Int(firmware.load32(0) >> 16)
    var used = writeIndex - fwRead
    if used < 0 { used += VPUQueue.ringWords }
    return used
  }

  /// Sends a message (03 section 3.3.3). False if the ring has no room; one word is kept free so that full
  /// can't look empty. The doorbell is the caller's.
  public mutating func send(_ message: VPUMessage) -> Bool {
    let extra = checksums ? 1 : 0
    let need = VPUQueue.words(payload: message.payload.count) + extra
    let fwRead = Int(firmware.load32(0) >> 16)
    var free = fwRead - writeIndex
    if free <= 0 { free += VPUQueue.ringWords }
    if free - 1 < need { return false }
    var words: [UInt32] = []
    words.append(UInt32(message.code) | UInt32(message.payload.count) << 16)
    var i = 0
    while i < message.payload.count {
      var w: UInt32 = 0
      for j in 0..<4 where i + j < message.payload.count { w |= UInt32(message.payload[i + j]) << UInt32(8 * j) }
      words.append(w)
      i += 4
    }
    if checksums {
      for w in words { sum = sum &+ w }
      words.insert(sum, at: 1)
      reserved = [reserved[1], reserved[2], sum]
      host.store32(4, reserved[0])
      host.store32(8, reserved[1])
      host.store32(12, reserved[2])
    }
    for w in words {
      host.store32(VPUQueue.ringOffset + 4 * writeIndex, w)
      writeIndex += 1
      if writeIndex == VPUQueue.ringWords { writeIndex = 0 }
    }
    host.barrier()
    publish()
    host.barrier()
    return true
  }

  /// The next message from the firmware, or nil if its ring is empty or what is there does not yet read as a message
  /// (03 section 3.3.3). The read index never passes one that wasn't read: skipped, it would be lost for good.
  public mutating func receive() -> VPUMessage? {
    let head = firmware.load32(0)
    // The ring's words after the index that says they are there: the page isn't ordered for the CPU's loads.
    firmware.barrier()
    let writeAt = Int(head & 0xFFFF)
    var available = writeAt - readIndex
    if available < 0 { available += VPUQueue.ringWords }
    if available == 0 { return nil }
    let header = firmware.load32(VPUQueue.ringOffset + 4 * readIndex)
    let code = UInt16(truncatingIfNeeded: header)
    let size = Int(header >> 16)
    let words = VPUQueue.words(payload: size)
    if !VPUQueue.firmwareCodes.contains(code) || words > available {
      unready += 1
      refused = VPURefused(header: header, at: readIndex, available: available)
      return nil
    }
    var payload: [UInt8] = []
    payload.reserveCapacity(size)
    for k in 0..<(words - 1) {
      var w = firmware.load32(VPUQueue.ringOffset + 4 * ((readIndex + 1 + k) % VPUQueue.ringWords))
      for _ in 0..<4 where payload.count < size {
        payload.append(UInt8(truncatingIfNeeded: w))
        w >>= 8
      }
    }
    advance(words)
    return VPUMessage(code: code, payload: payload)
  }

  mutating func advance(_ words: Int) {
    readIndex = (readIndex + words) % VPUQueue.ringWords
    host.barrier()
    publish()
    host.barrier()
  }

  /// A checksum word of the firmware's page is non-zero: it sends checksums (03 section 3.3.4).
  public var firmwareSendsChecksums: Bool {
    firmware.load32(4) != 0 || firmware.load32(8) != 0 || firmware.load32(12) != 0
  }
}
