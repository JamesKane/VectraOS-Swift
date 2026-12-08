// SPDX-License-Identifier: BSD-3-Clause

// The firmware's RPC channel and print buffer (linlon-vpu 03 section 3.6): the
// firmware asks the host for memory in its two regions and for its text to be
// printed, through one page at 0x1007F000. Reading a request and writing the
// reply are here; doing the call (mapping pages) is the session's.

public enum VPURPCCall: UInt32, Sendable {
  case print = 1
  case allocate = 2
  case resize = 3
  case free = 4
}

public struct VPURPCRequest: Equatable, Sendable {
  public var call: VPURPCCall
  public var parameters: [UInt8]

  func u32(_ offset: Int) -> UInt32 {
    guard offset + 4 <= parameters.count else { return 0 }
    return UInt32(parameters[offset]) | UInt32(parameters[offset + 1]) << 8 | UInt32(parameters[offset + 2]) << 16
      | UInt32(parameters[offset + 3]) << 24
  }

  /// `alloc`: its size, maximum size, region and alignment as log2 (03 section 3.6.1, parameters from offset 12 of
  /// the page, so from 0 here).
  public var size: UInt32 { u32(0) }
  public var maximumSize: UInt32 { u32(4) }
  public var region: Int { parameters.count > 8 ? Int(parameters[8]) : 0 }
  public var alignment: UInt32 {
    let log = parameters.count > 9 ? UInt32(parameters[9]) : 0
    return log >= 12 && log < 32 ? 1 << log : 4096
  }
  /// `resize` and `free`: the address; `resize`'s new size is at offset 4.
  public var address: UInt32 { u32(0) }
  public var newSize: UInt32 { u32(4) }

  /// `print`: the NUL-terminated text.
  public var text: String {
    var bytes: [UInt8] = []
    for b in parameters {
      if b == 0 { break }
      bytes.append(b >= 0x20 && b < 0x7F ? b : 0x3F)
    }
    return String(decoding: bytes, as: UTF8.self)
  }
}

public enum VPURPC {
  public static let stateFree: UInt32 = 0
  public static let statePending: UInt32 = 1
  public static let stateReplied: UInt32 = 2
  static let parameterBytes = 1012

  /// The pending request, or nil if the area holds none (or one the host doesn't know).
  public static func read<M: VPUWordMemory>(_ area: M) -> VPURPCRequest? {
    guard area.load32(0) == statePending else { return nil }
    // The request after the state that says it is there.
    area.barrier()
    guard let call = VPURPCCall(rawValue: area.load32(4)) else { return nil }
    let size = min(Int(area.load32(8)), parameterBytes)
    var bytes: [UInt8] = []
    var offset = 12
    while bytes.count < size {
      var w = area.load32(offset)
      for _ in 0..<4 where bytes.count < size {
        bytes.append(UInt8(truncatingIfNeeded: w))
        w >>= 8
      }
      offset += 4
    }
    return VPURPCRequest(call: call, parameters: bytes)
  }

  /// Is there a request of a call number the host doesn't know?
  public static func unknownPending<M: VPUWordMemory>(_ area: M) -> UInt32? {
    guard area.load32(0) == statePending, VPURPCCall(rawValue: area.load32(4)) == nil else { return nil }
    return area.load32(4)
  }

  /// Writes the reply: `value` is `alloc`'s and `resize`'s address (0 a failure), or nil for a reply of size 0.
  public static func reply<M: VPUWordMemory>(_ area: M, value: UInt32?) {
    if let value {
      area.store32(12, value)
      area.store32(8, 4)
    } else {
      area.store32(8, 0)
    }
    area.barrier()
    area.store32(0, stateReplied)
    area.barrier()
  }
}

/// The firmware's print buffer (03 section 3.6.2): a header of 128 bytes (read count at 0, magic at 64, index at 68,
/// write count at 72) and 4095 entries of 128 bytes.
public enum VPUPrintBuffer {
  public static let magic: UInt32 = 0x1122_3356
  public static let entries = 4095

  /// The text of the entries the firmware has written since the host's read count, and the new read count. The
  /// entries' layout beyond their size isn't given: each is shown as its printable bytes, ended at a NUL.
  public static func drain<M: VPUWordMemory>(_ buffer: M, limit: Int = 64) -> (lines: [String], readCount: UInt32) {
    guard buffer.load32(64) == magic else { return ([], buffer.load32(0)) }
    var read = buffer.load32(0)
    let write = buffer.load32(72)
    var lines: [String] = []
    var n = 0
    while read != write && n < limit {
      let base = 128 + 128 * Int(read % UInt32(entries))
      var bytes: [UInt8] = []
      var done = false
      for w in 0..<32 where !done {
        var word = buffer.load32(base + 4 * w)
        for _ in 0..<4 {
          let b = UInt8(truncatingIfNeeded: word)
          word >>= 8
          if b == 0 {
            done = true
            break
          }
          bytes.append(b >= 0x20 && b < 0x7F ? b : 0x3F)
        }
      }
      lines.append(String(decoding: bytes, as: UTF8.self))
      read &+= 1
      n += 1
    }
    return (lines, read)
  }
}
