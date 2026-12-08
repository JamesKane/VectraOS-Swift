// SPDX-License-Identifier: BSD-3-Clause

// A decoder session's conversation with the firmware (linlon-vpu 03 sections
// 3.5, 3.7.3 and 3.8): the buffer descriptors the host queues and reads
// back, what the firmware says, as events, and the host's answers (the idle
// handshake). The session's memory and registers are the hardware side's;
// this is the part that is the same over any page memory.

/// A host-queued or returned `BITSTREAM` descriptor (03 section 3.5.9).
public struct VPUBitstreamDescriptor: Equatable, Sendable {
  public var handle: UInt64
  public var tag: UInt64
  public var flags: UInt32
  public var allocated: UInt32
  public var offset: UInt32
  public var length: UInt32
  public var address: UInt32
  /// An encoder's output: the picture type the firmware says it holds (0 I, 1 P, 2 B, 3 non-reference b, 4 P-key, ...).
  public var frameType: UInt8

  public init(handle: UInt64, tag: UInt64, flags: UInt32, allocated: UInt32, offset: UInt32, length: UInt32, address: UInt32,
              frameType: UInt8 = 0) {
    self.frameType = frameType
    self.handle = handle
    self.tag = tag
    self.flags = flags
    self.allocated = allocated
    self.offset = offset
    self.length = length
    self.address = address
  }
}

/// A `FRAME` descriptor as the firmware returns it (03 section 3.5.8): the planar part only.
public struct VPUFrameDescriptor: Equatable, Sendable {
  public var handle: UInt64
  public var tag: UInt64
  public var flags: UInt32
  public var visibleHeight: Int
  public var visibleWidth: Int
  public var format: UInt16
  public var planes: [UInt32]
  public var strides: [Int32]

  /// The frame holds a picture: a present flag, and a size (03 section 3.5.8).
  public var hasPicture: Bool {
    flags & (VPUBuffers.frameTopPresent | VPUBuffers.frameBottomPresent) != 0 && visibleWidth > 0 && visibleHeight > 0
  }
  public var endOfStream: Bool { flags & VPUBuffers.frameEndOfStream != 0 }
  public var corrupt: Bool { flags & VPUBuffers.frameCorrupt != 0 }
  public var rejected: Bool { flags & VPUBuffers.frameRejected != 0 }
}

public enum VPUBuffers {
  public static let frameCode: UInt16 = 3001
  public static let bitstreamCode: UInt16 = 3002

  /// `BITSTREAM` flags (03 section 3.5.9).
  public static let bitstreamEndOfStream: UInt32 = 0x1
  public static let bitstreamEndOfFrame: UInt32 = 0x10
  public static let bitstreamSync: UInt32 = 0x20
  public static let bitstreamConfig: UInt32 = 0x80
  public static let bitstreamEndOfSubFrame: UInt32 = 0x400
  public static let bitstreamFrameEnd: UInt32 = 0x10_0000

  /// `FRAME` flags (03 section 3.5.8).
  public static let frameTopPresent: UInt32 = 0x4
  public static let frameBottomPresent: UInt32 = 0x8
  public static let frameRejected: UInt32 = 0x1000
  public static let frameCorrupt: UInt32 = 0x2000
  public static let frameDecodeOnly: UInt32 = 0x4000
  public static let frameReference: UInt32 = 0x8000
  public static let frameEndOfStream: UInt32 = 0x1_0000

  /// Format codes (03 section 3.5.8.1).
  public static let formatNV12: UInt16 = 0x0201

  static func put16(_ b: inout [UInt8], _ at: Int, _ v: UInt16) {
    b[at] = UInt8(truncatingIfNeeded: v)
    b[at + 1] = UInt8(truncatingIfNeeded: v >> 8)
  }
  static func put32(_ b: inout [UInt8], _ at: Int, _ v: UInt32) {
    for i in 0..<4 { b[at + i] = UInt8(truncatingIfNeeded: v >> UInt32(8 * i)) }
  }
  static func put64(_ b: inout [UInt8], _ at: Int, _ v: UInt64) {
    for i in 0..<8 { b[at + i] = UInt8(truncatingIfNeeded: v >> UInt64(8 * i)) }
  }
  static func get16(_ b: [UInt8], _ at: Int) -> UInt16 { UInt16(b[at]) | UInt16(b[at + 1]) << 8 }
  static func get32(_ b: [UInt8], _ at: Int) -> UInt32 {
    UInt32(b[at]) | UInt32(b[at + 1]) << 8 | UInt32(b[at + 2]) << 16 | UInt32(b[at + 3]) << 24
  }
  static func get64(_ b: [UInt8], _ at: Int) -> UInt64 { UInt64(get32(b, at)) | UInt64(get32(b, at + 4)) << 32 }

  /// A `BITSTREAM` message for the input ring (40 bytes).
  public static func bitstream(_ d: VPUBitstreamDescriptor) -> VPUMessage {
    var b = [UInt8](repeating: 0, count: 40)
    put64(&b, 0, d.handle)
    put64(&b, 8, d.tag)
    put32(&b, 16, d.flags)
    put32(&b, 20, d.allocated)
    put32(&b, 24, d.offset)
    put32(&b, 28, d.length)
    put32(&b, 32, d.address)
    return VPUMessage(code: bitstreamCode, payload: b)
  }

  /// A `FRAME` message for the output ring: an empty buffer for the decoder to fill, planar (72 bytes). `planes` and
  /// `strides` have a value for each of Y, Cb and Cr (an unused plane's is 0). The maximum width and height tell the
  /// firmware how much the buffer holds (03 section 3.5.8).
  public static func emptyFrame(handle: UInt64, format: UInt16, planes: [UInt32], strides: [UInt32], maxWidth: UInt16, maxHeight: UInt16)
    -> VPUMessage
  {
    var b = [UInt8](repeating: 0, count: 72)
    put64(&b, 0, handle)
    put16(&b, 24, format)
    for i in 0..<3 {
      put32(&b, 28 + 4 * i, i < planes.count ? planes[i] : 0)
      put32(&b, 52 + 4 * i, i < strides.count ? strides[i] : 0)
    }
    put16(&b, 64, maxWidth)
    put16(&b, 66, maxHeight)
    return VPUMessage(code: frameCode, payload: b)
  }

  /// A returned `BITSTREAM` descriptor, or nil if the message isn't one.
  public static func parseBitstream(_ m: VPUMessage) -> VPUBitstreamDescriptor? {
    guard m.code == bitstreamCode, m.payload.count >= 36 else { return nil }
    let b = m.payload
    return VPUBitstreamDescriptor(
      handle: get64(b, 0), tag: get64(b, 8), flags: get32(b, 16), allocated: get32(b, 20), offset: get32(b, 24),
      length: get32(b, 28), address: get32(b, 32), frameType: b.count > 36 ? b[36] : 0)
  }

  /// A returned `FRAME` descriptor, or nil if the message isn't one.
  public static func parseFrame(_ m: VPUMessage) -> VPUFrameDescriptor? {
    guard m.code == frameCode, m.payload.count >= 64 else { return nil }
    let b = m.payload
    var planes: [UInt32] = []
    var strides: [Int32] = []
    for i in 0..<3 {
      planes.append(get32(b, 28 + 4 * i))
      strides.append(Int32(bitPattern: get32(b, 52 + 4 * i)))
    }
    return VPUFrameDescriptor(
      handle: get64(b, 0), tag: get64(b, 8), flags: get32(b, 16), visibleHeight: Int(get16(b, 20)), visibleWidth: Int(get16(b, 22)),
      format: get16(b, 24), planes: planes, strides: strides)
  }
}

/// More codes of the firmware's messages (03 section 3.5.1) than the boot handshake reads.
public enum VPUDecodeMessage {
  public static let inputFlush: UInt16 = 1003
  public static let outputFlush: UInt16 = 1004
  public static let switchOut: UInt16 = 1005
  public static let inputFlushed: UInt16 = 2007
  public static let outputFlushed: UInt16 = 2008
  public static let frameAllocation: UInt16 = 2014
  public static let sequenceParameters: UInt16 = 2015
  public static let event: UInt16 = 2016

  public static let inputFlushRequest = VPUMessage(code: inputFlush)
  public static let outputFlushRequest = VPUMessage(code: outputFlush)
  public static let switchRequest = VPUMessage(code: switchOut)
}

/// `FRAME_ALLOC_PARAM` (03 section 3.5.5): the allocation hints.
public struct VPUFrameAllocation: Equatable, Sendable {
  public var planarWidth: Int
  public var planarHeight: Int
  public var afbcBytes: UInt32

  public init?(_ m: VPUMessage) {
    guard m.payload.count >= 8 else { return nil }
    planarWidth = Int(VPUBuffers.get16(m.payload, 0))
    planarHeight = Int(VPUBuffers.get16(m.payload, 2))
    afbcBytes = VPUBuffers.get32(m.payload, 4)
  }

  public init(planarWidth: Int, planarHeight: Int, afbcBytes: UInt32 = 0) {
    self.planarWidth = planarWidth
    self.planarHeight = planarHeight
    self.afbcBytes = afbcBytes
  }
}

/// A sequence the decoder found: `FRAME_ALLOC_PARAM` and `SEQUENCE_PARAMETERS` together (03 sections 3.5.5 and
/// 3.5.6). After it the decoder waits for an `OUTPUT_FLUSH`.
public struct VPUSequence: Equatable, Sendable {
  public var allocation: VPUFrameAllocation
  public var interlaced: Bool
  public var chroma: Int
  public var lumaDepth: Int
  public var chromaDepth: Int
  public var planarBuffers: Int
  public var afbcBuffers: Int

  public init(allocation: VPUFrameAllocation, interlaced: Bool = false, chroma: Int = 1, lumaDepth: Int = 8,
              chromaDepth: Int = 8, planarBuffers: Int = 0, afbcBuffers: Int = 0) {
    self.allocation = allocation
    self.interlaced = interlaced
    self.chroma = chroma
    self.lumaDepth = lumaDepth
    self.chromaDepth = chromaDepth
    self.planarBuffers = planarBuffers
    self.afbcBuffers = afbcBuffers
  }

  init?(_ m: VPUMessage, allocation: VPUFrameAllocation) {
    guard m.payload.count >= 6 else { return nil }
    self.allocation = allocation
    interlaced = m.payload[0] != 0
    chroma = Int(m.payload[1])
    lumaDepth = Int(m.payload[2])
    chromaDepth = Int(m.payload[3])
    planarBuffers = Int(m.payload[4])
    afbcBuffers = Int(m.payload[5])
  }

  /// 8-bit 4:2:0, the pictures the host's linear output (NV12) holds.
  public var isEightBit420: Bool { chroma == 1 && lumaDepth == 8 && chromaDepth == 8 }

  /// The fewest frame buffers to ask for: the firmware's planar count, and at least 4 (04 section 4.3).
  public var buffers: Int { max(planarBuffers, 4) }

  /// An NV12 frame's stride and size for this allocation (04 section 4.2.3: no extra alignment).
  public var stride: Int { allocation.planarWidth }
  public var chromaOffset: Int { allocation.planarWidth * allocation.planarHeight }
  public var frameBytes: Int { allocation.planarWidth * allocation.planarHeight * 3 / 2 }
}

/// What the firmware said, as the host's decoder needs it.
public enum VPUDecoderEvent: Equatable, Sendable {
  case switchedIn
  case switchedOut
  case running(Bool)
  case sequence(VPUSequence)
  case input(VPUBitstreamDescriptor)
  case frame(VPUFrameDescriptor)
  /// An encoder's raw frame, consumed and returned on the input ring.
  case rawFrame(VPUFrameDescriptor)
  /// An encoder's bitstream buffer, filled (or empty, flushed) and returned on the output ring.
  case encoded(VPUBitstreamDescriptor)
  case inputFlushed
  case outputFlushed
  case jobDequeued
  /// A fatal `ERROR`.
  case error(code: UInt32, text: String)
  /// A stream the firmware says it can't decode (an `EVENT` of code 2), or that is corrupt (code 1): the text.
  case streamEvent(code: UInt32, text: String)
  case optionFailed(String)
  case ponged
  case other(String)
}

/// The three channels of a session with the firmware's decoder, and the host's answers to what it says.
public struct VPUDecoderLink<Page: VPUWordMemory> {
  public var messages: VPUChannel<Page, Page>
  public var inputs: VPUChannel<Page, Page>
  public var outputs: VPUChannel<Page, Page>
  var allocation: VPUFrameAllocation?
  /// `IDLE`s in a row (03 section 3.7.3).
  public private(set) var idles = 0
  /// The host has sent `SWITCH` and no `SWITCHED_OUT` has come.
  public private(set) var switchSent = false
  public let acknowledgesIdle: Bool
  /// The link is an encoder's: the input ring returns raw frames and the output ring bitstream.
  public let encoder: Bool
  /// The cores a `JOB` asks for.
  public let cores: Int
  /// The last messages the firmware sent, named, for the status (newest last).
  public private(set) var seen: [String] = []
  static var seenLimit: Int { 24 }
  public private(set) var messagesRead = 0
  public private(set) var idleMessages = 0
  /// Return descriptors a notice announced that have not shown yet: nothing says the firmware publishes one before its
  /// notice (03 section 3.3.3), and the notice is spent.
  public private(set) var owedInputs = 0
  public private(set) var owedOutputs = 0

  public init(messages: VPUChannel<Page, Page>, inputs: VPUChannel<Page, Page>, outputs: VPUChannel<Page, Page>,
              protocolMajor: Int, protocolMinor: Int, cores: Int, encoder: Bool = false) {
    self.cores = cores
    self.encoder = encoder
    self.messages = messages
    self.messages.verifies = true
    self.inputs = inputs
    self.outputs = outputs
    acknowledgesIdle = VPUBoot(protocolMajor: protocolMajor, protocolMinor: protocolMinor).acknowledgesIdle
  }

  mutating func note(_ text: String) {
    if seen.count >= Self.seenLimit { seen.removeFirst() }
    seen.append(text)
  }

  /// Queues a request on the message channel; false if it has no room.
  public mutating func send(_ m: VPUMessage) -> Bool { messages.send(m) }
  /// Queues a bitstream buffer on the input ring.
  public mutating func queue(bitstream m: VPUMessage) -> Bool { inputs.send(m) }
  /// Queues an empty frame on the output ring.
  public mutating func queue(frame m: VPUMessage) -> Bool { outputs.send(m) }

  /// Takes the announced descriptors that are there.
  mutating func collect(_ events: inout [VPUDecoderEvent]) {
    while owedInputs > 0, let d = inputs.receive() {
      owedInputs -= 1
      if encoder {
        if let f = VPUBuffers.parseFrame(d) { events.append(.rawFrame(f)) } else { note("INPUT without a frame") }
      } else {
        if let b = VPUBuffers.parseBitstream(d) { events.append(.input(b)) } else { note("INPUT without a descriptor") }
      }
    }
    while owedOutputs > 0, let d = outputs.receive() {
      owedOutputs -= 1
      if encoder {
        if let b = VPUBuffers.parseBitstream(d) { events.append(.encoded(b)) } else { note("OUTPUT without a bitstream") }
      } else {
        if let f = VPUBuffers.parseFrame(d) { events.append(.frame(f)) } else { note("OUTPUT without a descriptor") }
      }
    }
  }

  /// Reads everything the firmware has said. The events are in order; the replies the firmware is owed (an
  /// `IDLE_ACK` for each `IDLE`, a `SWITCH` for the second in a row, a new `JOB` for each `JOB_DEQUEUED`) are sent here,
  /// and the result says whether any was (so the host rings the doorbell: 03 section 3.3.3, after every send).
  public mutating func receive() -> (events: [VPUDecoderEvent], spoke: Bool) {
    var events: [VPUDecoderEvent] = []
    var spoke = false
    collect(&events)
    while let m = messages.receive() {
      messagesRead += 1
      if m.code != VPUResponse.idle { idles = 0 }
      switch m.code {
      case VPUResponse.switchedIn:
        switchSent = false
        note(VPUMessages.describe(m))
        events.append(.switchedIn)
      case VPUResponse.switchedOut:
        switchSent = false
        note(VPUMessages.describe(m))
        events.append(.switchedOut)
      case VPUResponse.stateChange:
        note(VPUMessages.describe(m))
        events.append(.running(m.u32(0) == 2))
      case VPUResponse.idle:
        idles += 1
        idleMessages += 1
        if acknowledgesIdle, send(VPUMessages.idleAcknowledge) { spoke = true }
        if idles >= 2, !switchSent, send(VPUDecodeMessage.switchRequest) {
          switchSent = true
          spoke = true
        }
      case VPUResponse.jobDequeued:
        note("JOB_DEQUEUED")
        // The firmware runs again only after a new job (03 section 3.7.3), and reads it when told to.
        if send(VPUMessages.job(cores: cores, frames: 0)) { spoke = true }
        events.append(.jobDequeued)
      case VPUResponse.input:
        owedInputs += 1
        collect(&events)
      case VPUResponse.output:
        owedOutputs += 1
        collect(&events)
      case VPUDecodeMessage.frameAllocation:
        allocation = VPUFrameAllocation(m)
        if let a = allocation { note("FRAME_ALLOC_PARAM \(a.planarWidth)x\(a.planarHeight)") }
      case VPUDecodeMessage.sequenceParameters:
        if let a = allocation, let s = VPUSequence(m, allocation: a) {
          note(
            "SEQUENCE_PARAMETERS chroma \(s.chroma) depth \(s.lumaDepth)/\(s.chromaDepth) planar \(s.planarBuffers) afbc \(s.afbcBuffers)")
          events.append(.sequence(s))
        } else {
          note("SEQUENCE_PARAMETERS without its allocation")
        }
      case VPUDecodeMessage.inputFlushed:
        note("INPUT_FLUSHED")
        events.append(.inputFlushed)
      case VPUDecodeMessage.outputFlushed:
        note("OUTPUT_FLUSHED")
        events.append(.outputFlushed)
      case VPUResponse.error:
        note(VPUMessages.describe(m))
        events.append(.error(code: m.u32(0) ?? 0, text: VPUMessages.errorText(m)))
      case VPUDecodeMessage.event:
        let code = m.u32(0) ?? 0
        var text: [UInt8] = []
        var i = 4
        while i < m.payload.count && m.payload[i] != 0 && text.count < 128 {
          text.append(m.payload[i] >= 0x20 && m.payload[i] < 0x7F ? m.payload[i] : 0x3F)
          i += 1
        }
        if code == 1 || code == 2 {
          let t = String(decoding: text, as: UTF8.self)
          note("EVENT \(code) \(t)")
          events.append(.streamEvent(code: code, text: t))
        }
      case VPUResponse.optionFailed:
        note(VPUMessages.describe(m))
        events.append(.optionFailed(VPUMessages.errorText(m)))
      case VPUResponse.pong:
        note("PONG")
        events.append(.ponged)
      case VPUResponse.optionConfirmed, VPUResponse.debug:
        break
      default:
        note(VPUMessages.describe(m))
        events.append(.other(VPUMessages.describe(m)))
      }
    }
    return (events, spoke)
  }
}

/// A decoder session's start: the messages queued before it is first scheduled (03 section 3.8.1).
public struct VPUDecoderOptions: Equatable, Sendable {
  /// Option 1's argument: 1 start codes, 2 a NAL unit a buffer, 4, 8 and 16 a length prefix; nil sends no
  /// option 1 (VP9's decoder, to which Arm China's driver never sends one).
  public var nalFormat: UInt32? = 1
  /// Option 8: frame reordering on (the firmware's default) or off; nil leaves it.
  public var frameReorder: Bool?

  public init(nalFormat: UInt32? = 1, frameReorder: Bool? = nil) {
    self.nalFormat = nalFormat
    self.frameReorder = frameReorder
  }

  public static let nalFormats: [UInt32] = [1, 2, 4, 8, 16]

  /// Option 1's number, 8's.
  static let nalFormatOption: UInt32 = 1
  static let frameReorderOption: UInt32 = 8

  /// `DEBUG`, the watchdog's off, `JOB`, the decoder's options, `GO` and `PING`, in the order of 03 section 3.8.1.
  public func startMessages(cores: Int, frames: Int, debugLevel: UInt32 = 5) -> [VPUMessage] {
    var m = [
      VPUMessages.debug(level: debugLevel),
      VPUMessages.setOption(VPUOption.watchdogTimeout, 0),
      VPUMessages.job(cores: cores, frames: frames),
    ]
    if let reorder = frameReorder { m.append(VPUMessages.setOption(Self.frameReorderOption, reorder ? 1 : 0)) }
    if let nalFormat { m.append(VPUMessages.setOption(Self.nalFormatOption, nalFormat)) }
    m.append(VPUMessages.go)
    m.append(VPUMessages.ping)
    return m
  }
}
