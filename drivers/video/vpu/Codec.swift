// SPDX-License-Identifier: BSD-3-Clause

// The H.264, HEVC and VP9 decoders and the H.264 and HEVC encoders on the engine, behind the video class (D207, video(3)):
// a session of the firmware's own address space with the client's buffers mapped into it, its three queues, and the conversation of
// linlon-vpu 03 section 3.8 (the boot messages, bitstream and empty frames queued, `FRAME_ALLOC_PARAM` and
// `SEQUENCE_PARAMETERS` and the flush that answers them, the frames returned, the end of stream).
//
// The class's flow maps onto it so: a `start` makes the firmware session and queues the boot messages; a
// bitstream buffer the client submits is queued as a `BITSTREAM` and a frame buffer as an empty `FRAME`
// (planar, the sequence's stride), each mapped into the session's tables once, where the VMO's own pages are
// (nothing is copied); the firmware's sequence is the class's `sequence` event, and the client's answer is the
// `OUTPUT_FLUSH` after which the frame buffers are queued again; a frame returned is a completion with its
// descriptor. The engine's own polling is the video class's (`VideoDevice.pollEngines`, from the thread
// below); everything here runs under the session's lock.

import CroiMMIO
import DriverHost
import Node
import Sys

/// What the engine's sessions share: the registers, the memory the engine reads, the images, and the one lock
/// on the registers that every session's slot changes (the job queue is one register).
final class VPUHost: @unchecked Sendable {
  let memory: PinnedMemory
  let engine: Window
  let probe: VPUProbe
  let controller: VPULSIDController<Window, DeviceClock>
  let files: Namespace?
  let lock = Lock()
  /// The pinned memory's list of what it holds is changed by every session's firmware asking for memory (the polling thread)
  /// and by a session being made or ended (a client's call): one at a time.
  let allocLock = Lock()
  let wake: EngineWake

  init(memory: PinnedMemory, engine: Window, probe: VPUProbe, files: Namespace?) throws(Status) {
    wake = try EngineWake()
    self.memory = memory
    self.engine = engine
    self.probe = probe
    self.files = files
    controller = VPULSIDController(engine: engine, clock: DeviceClock())
  }
}

/// The poller's doorbell: a counter a session's work rings, so the thread that polls the engines sleeps while
/// there is nothing in flight.
final class EngineWake: @unchecked Sendable {
  let counter: Handle

  init() throws(Status) { counter = try Counter.create() }

  func ring() { try? Counter.add(counter, 1) }

  /// Waits for a ring, and clears it.
  func wait() {
    try? Counter.wait(counter, until: 1)
    if let n = try? Counter.read(counter), n > 0 { try? Counter.add(counter, -n) }
  }
}

/// A client's buffer in a session's tables.
struct MappedBuffer {
  var role: PortRole
  var index: Int
  var address: UInt32
  var pages: Int
  var pmt: UInt32
  var region: Int
  /// The client's buffer, whose lines the CPU may hold (the host cleans them out when the engine has written it).
  var buffer: PoolBuffer
  var size: Int
}

final class HardwareEngine: FirmwareEngine, @unchecked Sendable {
  let host: VPUHost
  var firmware: Session?
  var link: VPUDecoderLink<WordPage>?
  var lsid = -1
  var cores = 0
  var resident = false
  var scheduled = false
  var silence = VPUSilence()
  /// The silences that were answered with a nudge, and whether the slot was taken off the engine for one too many.
  var nudged = 0
  var off = false
  var mismatchSaid = false
  var running = false
  var dead = false
  var ponged = false
  var outputFlushed = false
  var inputFlushed = false
  /// The sequence the decoder is at, for the frames' geometry.
  var sequence: VPUSequence?
  var mapped: [MappedBuffer] = []
  /// Events for the session's next `poll`.
  var events: [EngineEvent] = []
  /// Messages the host could not queue yet: the rings have room for only so many descriptors.
  var inputBacklog: [VPUMessage] = []
  var outputBacklog: [VPUMessage] = []
  var inFlightInputs = 0
  /// The buffers queued with the end of stream.
  var endsOfStream: [Int] = []
  var printed: [String] = []
  var lastError = ""
  var frames = 0
  var framesRejected = 0
  var rpcSeen = 0
  /// The session is an encoder: frames in on the input port (region 1), bitstream out on the output port (region 0).
  var encoder = false
  /// The session's codec, which the firmware image runs.
  var codec: VPUCodec = .h264
  var encodedWidth = 0
  var encodedHeight = 0
  var bitstreamBytes = 0
  /// The picture type of each bitstream buffer the encoder returned (the first 32), for the status.
  var pictureTypes: [UInt8] = []
  /// The raw flags word, frame type and length of each bitstream descriptor the firmware returned (the first 32).
  var rawReturns: [String] = []

  init(host: VPUHost, image: String) {
    self.host = host
    super.init(image: image, ready: true)
  }

  override var isAsynchronous: Bool { true }

  override var wantsPolling: Bool { firmware != nil && !dead && (resident || scheduled) }

  override var statusLines: [String] {
    var out: [String] = []
    guard let link else { return out }
    out.append(
      "firmware lsid \(lsid) cores \(cores) resident \(resident) running \(running) frames \(frames) "
        + "rejected \(framesRejected) rpc \(firmware?.rpcCalls ?? 0)\(dead ? " DEAD: " + lastError : "")")
    out.append("firmware said: " + joined(link.seen))
    if lsid >= 0 {
      // What a silent firmware has not read, and whether it was told: words unread on each of the host's rings, the
      // slot's doorbell and interrupt, and the job queue.
      let base = LSIDRegister.base(lsid)
      out.append(
        "rings unread messages \(link.messages.pending) input \(link.inputs.pending) output \(link.outputs.pending) "
          + "unready \(link.messages.unready + link.inputs.unready + link.outputs.unready) nudged \(nudged) "
          + "owed \(link.owedInputs) \(link.owedOutputs) "
          + "irqhost \(hex(host.engine.load32(base + LSIDRegister.hostDoorbell))) "
          + "lirqve \(hex(host.engine.load32(base + LSIDRegister.engineInterrupt))) "
          + "jobqueue \(hex(host.engine.load32(VPURegister.jobQueue)))")
      // Whether it is really on the cores, and what holds the slots.
      out.append(
        "reads waiting \(link.messages.waiting) idle \(link.idleMessages) silences \(silence.count) "
          + "sum mismatches \(link.messages.mismatched)")
      var slots = ""
      for i in 0..<4 { slots += " \(host.engine.load32(LSIDRegister.base(i) + LSIDRegister.allocation))" }
      out.append(
        "sched corelsid \(hex(host.engine.load32(VPURegister.coreLSID))) enable \(host.engine.load32(VPURegister.enable)) "
          + "sched \(host.engine.load32(base + LSIDRegister.schedule)) slots\(slots) scheduled \(scheduled) "
          + "inflight \(inFlightInputs) backlog \(inputBacklog.count) \(outputBacklog.count)")
    }
    if let fw = firmware, !fw.allocationLog.isEmpty {
      // Five to a line: a line of the status is read whole through a console that cuts at about 150 bytes.
      var i = 0
      while i < fw.allocationLog.count {
        out.append("firmware allocations: " + joined(Array(fw.allocationLog[i..<min(i + 5, fw.allocationLog.count)])))
        i += 5
      }
    }
    if encoder {
      var types = ""
      for t in pictureTypes { types += " \(t)" }
      out.append("encoder \(encodedWidth)x\(encodedHeight) bitstream \(bitstreamBytes) bytes, picture types:\(types)")
      var n = 0
      for r in rawReturns {
        out.append("encoder returned \(n): flags \(r)")
        n += 1
      }
    }
    if !printed.isEmpty { out.append("firmware text: " + joined(printed)) }
    return out
  }

  // MARK: Open and close

  /// An encoder's options from the session's: nil if they're all taken, or why not.
  func parseEncoderOptions(_ config: EngineConfig, _ out: inout VPUEncoderOptions) -> String? {
    let w = config.width, h = config.height
    guard w & 1 == 0, h & 1 == 0, w >= VPUH264.minimumSide, h >= VPUH264.minimumSide, w <= VPUH264.maximumSide,
      h <= VPUH264.maximumSide
    else { return "the encoder takes an even size from \(VPUH264.minimumSide) to \(VPUH264.maximumSide) on a side" }
    for o in config.options {
      if VideoText.same(o.name, "profile") {
        guard let p = codec == .hevc ? VPUHEVC.profile(named: o.value) ?? VideoText.number(o.value).flatMap({ $0 == 1 ? UInt16($0) : nil }) : VPUH264.profile(named: o.value) ?? VideoText.number(o.value).flatMap({ $0 >= 1 && $0 <= 3 ? UInt16($0) : nil })
        else { return codec == .hevc ? "profile is main" : "profile is baseline, main or high" }
        out.profile = p
        continue
      }
      guard let n = VideoText.number(o.value) else { return "option \(o.name) takes a number" }
      if VideoText.same(o.name, "level") {
        guard let l = codec == .hevc ? VPUHEVC.level(idc: n) : VPUH264.level(idc: n) else { return codec == .hevc ? "level is a general_level_idc, 30 times the level: 93 for 3.1" : "level is a level_idc: 10 for 1, 31 for 3.1" }
        out.level = l
      } else if VideoText.same(o.name, "qp") {
        guard n >= 0, n <= 51 else { return "qp is 0 to 51" }
        out.qp = UInt32(n)
      } else if VideoText.same(o.name, "gop") {
        guard n >= 0, n <= 1000 else { return "gop is the P pictures after each I picture, 0 to 1000" }
        out.pPictures = UInt32(n)
      } else if VideoText.same(o.name, "frame-rate") {
        guard n >= 1, n <= 256 else { return "frame-rate is 1 to 256" }
        out.frameRate = UInt32(n)
      } else if VideoText.same(o.name, "rate-control") {
        guard n == 0 else { return "rate-control is 0 (a constant quantiser), the only mode the host sets" }
      } else {
        return "option \(o.name) is not an encoder's"
      }
    }
    return nil
  }

  override func open(_ config: EngineConfig) -> EngineOpen {
    if VideoText.same(config.codec, "h264") {
      codec = .h264
    } else if VideoText.same(config.codec, "vp9"), config.direction == .decode {
      codec = .vp9
    } else if VideoText.same(config.codec, "hevc") {
      codec = .hevc
    } else {
      return .refused("the host runs the H.264 and HEVC decoders and encoders and the VP9 decoder on the engine, nothing else yet")
    }
    guard config.format == .nv12 else { return .refused("the host takes and gives frames as nv12") }
    guard let slot = config.lsid else { return .refused("the engine has no session slot free") }
    encoder = config.direction == .encode
    var encoderOptions = VPUEncoderOptions()
    encoderOptions.codec = codec
    if codec == .hevc {
      encoderOptions.profile = VPUHEVC.main
      encoderOptions.level = VPUHEVC.level(idc: 93) ?? 9
    }
    var encoderStart: [VPUMessage] = []
    if encoder {
      if let why = parseEncoderOptions(config, &encoderOptions) { return .refused(why) }
    }
    var options = VPUDecoderOptions()
    if codec == .vp9 { options.nalFormat = nil }
    for o in config.options where !encoder {
      guard let n = VideoText.number(o.value) else { return .refused("option \(o.name) takes a number") }
      if VideoText.same(o.name, "nal-format") {
        guard codec != .vp9 else { return .refused("nal-format is not a VP9 decoder's") }
        guard VPUDecoderOptions.nalFormats.contains(UInt32(truncatingIfNeeded: n)) else {
          return .refused("nal-format is 1, 2, 4, 8 or 16")
        }
        options.nalFormat = UInt32(n)
      } else if VideoText.same(o.name, "frame-reorder") {
        options.frameReorder = n != 0
      } else {
        return .refused("option \(o.name) is not a decoder's")
      }
    }
    let file = readFirmware(host.files, firmwarePath(image))
    let parsed: VPUFirmwareImage
    do throws(VPUFirmwareError) { parsed = try VPUFirmwareImage.parse(file) } catch {
      return .refused("\(image).fwb: \(error)")
    }
    let made: Session
    do throws(StepFailed) {
      made = try host.allocLock.withLock { () throws(StepFailed) -> Session in
        try Session(memory: host.memory, file: file, image: parsed, coreMask: host.probe.coreMask, firstPage: false)
      }
    } catch {
      return .refused(error.text)
    }
    firmware = made
    lsid = slot
    cores = host.probe.usableCores
    var l = VPUDecoderLink(
      messages: made.channel, inputs: made.inputChannel, outputs: made.outputChannel, protocolMajor: parsed.protocolMajor,
      protocolMinor: parsed.protocolMinor, cores: cores, encoder: encoder)
    encoderStart = encoder ? encoderOptions.startMessages(cores: cores, frames: 0) : options.startMessages(cores: cores, frames: 0)
    encodedWidth = config.width
    encodedHeight = config.height
    for m in encoderStart {
      if !l.send(m) {
        release()
        return .refused("the firmware's message queue took no boot message")
      }
    }
    link = l
    host.lock.lock()
    do throws(VPULSIDError) {
      try host.controller.attach(lsid: slot, coreMask: host.probe.coreMask, cores: cores, mmuControl: made.rootDescriptor, doorbell: 1)
      try host.controller.enqueue(lsid: slot, cores: cores)
      scheduled = true
      silence = VPUSilence()
      mismatchSaid = false
      silence.start(at: DeviceClock().now())
      nudged = 0
      off = false
      host.lock.unlock()
    } catch {
      host.lock.unlock()
      release()
      return .refused("LSID \(slot): \(error)")
    }
    // The firmware starts on a core, runs and answers the ping, as at boot.
    let clock = DeviceClock()
    let deadline = clock.now() + bootDeadline
    while clock.now() < deadline && !(running && ponged) && !dead {
      service()
      clock.pause(nanoseconds: 100_000)
    }
    guard running && ponged && !dead else {
      var why = dead ? lastError : "the firmware didn't start (said: " + joined(link?.seen ?? []) + ")"
      if !dead, let link {
        // Whether it was ever put on a core, and what it left unread (the status is gone once the session closes).
        let base = LSIDRegister.base(slot)
        why += " lsid \(slot) rpc \(firmware?.rpcCalls ?? 0) unread \(link.messages.pending) jobqueue "
          + "\(hex(host.engine.load32(VPURegister.jobQueue))) corelsid \(hex(host.engine.load32(VPURegister.coreLSID))) "
          + "enable \(host.engine.load32(VPURegister.enable)) sched \(host.engine.load32(base + LSIDRegister.schedule)) "
          + "terminate \(hex(host.engine.load32(base + LSIDRegister.terminate))) "
          + "irqhost \(hex(host.engine.load32(base + LSIDRegister.hostDoorbell))) "
          + "lirqve \(hex(host.engine.load32(base + LSIDRegister.engineInterrupt))) "
          + "rpcstate \(firmware?.rpc.load32(0) ?? 0) call \(firmware?.rpc.load32(4) ?? 0) nudged \(nudged) \(unreadable())"
      }
      close()
      return .refused(why)
    }
    if encoder {
      // The quantiser and the frame rate go to the input ring ahead of the first frame.
      for m in encoderOptions.parameters() { inputBacklog.append(m) }
      queueBacklog()
      kick()
    }
    host.wake.ring()
    var bytes = 0
    for b in made.blocks { bytes += b.size }
    return .ok(bytes: bytes)
  }

  /// Ends the firmware's session: its slot terminated first, then everything the engine could read given back.
  override func close() {
    guard firmware != nil else { return }
    host.lock.lock()
    if lsid >= 0 && !off { _ = try? host.controller.terminate(lsid: lsid) }
    host.lock.unlock()
    release()
  }

  func release() {
    guard let fw = firmware else { return }
    for m in mapped { try? DMA.unpin(pmt: m.pmt) }
    mapped = []
    host.allocLock.withLock { fw.free() }
    firmware = nil
    link = nil
    resident = false
    scheduled = false
  }

  // MARK: Buffers

  /// The address `buffer` has in the firmware's tables, mapping and pinning it the first time.
  func address(_ role: PortRole, _ index: Int, _ buffer: PoolBuffer) -> UInt32? {
    for m in mapped where m.role == role && m.index == index { return m.address }
    guard let fw = firmware, let size = try? VMO.size(buffer.vmo), size > 0 else { return nil }
    // Bitstream is region 0 and frames region 1 (linlon-vpu 02 section 2.5): a decoder's input is bitstream, an encoder's frames.
    let region = (role == .input) != encoder ? 0 : 1
    guard let pinned = try? host.memory.pin(buffer.vmo, size: size), pinned.addresses.count == size / 4096,
      let va = fw.regions[region].allocate(length: UInt32(size))
    else { return nil }
    var done = 0
    do throws(VPUMapError) {
      for page in 0..<pinned.addresses.count {
        try fw.table.map(virtual: va + UInt32(page) * 4096, physical: pinned.addresses[page], attribute: .sharedReadWrite, access: .readWrite)
        done += 1
      }
    } catch {
      for p in 0..<done { _ = fw.table.unmap(virtual: va + UInt32(p) * 4096) }
      _ = fw.regions[region].free(va)
      try? DMA.unpin(pmt: pinned.pmt)
      return nil
    }
    // The tables are in memory the engine reads; its own TLB is told.
    croi_dma_barrier()
    host.engine.store32(LSIDRegister.base(lsid) + LSIDRegister.flushAll, 0)
    mapped.append(
      MappedBuffer(role: role, index: index, address: va, pages: pinned.addresses.count, pmt: pinned.pmt, region: region, buffer: buffer, size: size))
    return va
  }

  override func discard(_ role: PortRole) {
    guard let fw = firmware else { return }
    var keep: [MappedBuffer] = []
    var gone: [MappedBuffer] = []
    for m in mapped {
      if m.role == role {
        for p in 0..<m.pages { _ = fw.table.unmap(virtual: m.address + UInt32(p) * 4096) }
        _ = fw.regions[m.region].free(m.address)
        gone.append(m)
      } else {
        keep.append(m)
      }
    }
    mapped = keep
    croi_dma_barrier()
    host.engine.store32(LSIDRegister.base(lsid) + LSIDRegister.flushAll, 0)
    // The pages unpinned only once the engine no longer translates to them.
    for m in gone { try? DMA.unpin(pmt: m.pmt) }
  }

  override func submit(_ role: PortRole, index: Int, buffer: PoolBuffer, offset: Int, length: Int, flags: UInt32, tag: UInt64) -> Bool {
    guard firmware != nil, !dead else { return false }
    if encoder { return submitEncoder(role, index: index, buffer: buffer, offset: offset, length: length, flags: flags, tag: tag) }
    guard let va = address(role, index, buffer) else { return false }
    if role == .input {
      // The buffer's bytes were written by the client through its own mapping: out of the CPU's caches, and ordered
      // before the engine looks (linlon-vpu 02 section 2.6).
      try? VMO.cacheClean(buffer.vmo, offset: 0, length: buffer.size)
      croi_dma_barrier()
      var f: UInt32 = 0
      if flags & VideoFlags.endOfStream != 0 { f |= VPUBuffers.bitstreamEndOfStream }
      if flags & VideoFlags.config != 0 {
        f |= VPUBuffers.bitstreamConfig | VPUBuffers.bitstreamEndOfSubFrame
      } else if flags & VideoFlags.endOfStream == 0 || length > 0 {
        f |= VPUBuffers.bitstreamEndOfFrame | VPUBuffers.bitstreamFrameEnd
      }
      inputBacklog.append(
        VPUBuffers.bitstream(
          VPUBitstreamDescriptor(
            handle: UInt64(index), tag: tag, flags: f, allocated: UInt32(max(buffer.size - offset, 0)), offset: 0,
            length: UInt32(length), address: va + UInt32(offset))))
      inFlightInputs += 1
      if flags & VideoFlags.endOfStream != 0 { endsOfStream.append(index) }
    } else if let s = sequence {
      // A frame buffer before the first sequence waits in the session; it is queued when the sequence is answered.
      guard buffer.size >= s.frameBytes else { return false }
      // Whatever the CPU holds of the buffer (zeroing, a client's writes) goes to memory and out of the caches now, before the engine
      // writes it, so nothing is written back over the engine's pixels later (linlon-vpu 02 section 2.6).
      try? VMO.cacheCleanInvalidate(buffer.vmo, offset: 0, length: buffer.size)
      outputBacklog.append(
        VPUBuffers.emptyFrame(
          handle: UInt64(index), format: VPUBuffers.formatNV12, planes: [va, va + UInt32(s.chromaOffset), 0],
          strides: [UInt32(s.stride), UInt32(s.stride), 0], maxWidth: UInt16(truncatingIfNeeded: s.stride),
          maxHeight: UInt16(truncatingIfNeeded: s.allocation.planarHeight)))
    }
    queueBacklog()
    kick()
    return true
  }

  /// An encoder's buffer: a raw frame for the input ring (the frame the session's size says, planar NV12 packed from
  /// `offset`), the end of stream's empty frame, or an empty bitstream buffer for the output ring.
  func submitEncoder(_ role: PortRole, index: Int, buffer: PoolBuffer, offset: Int, length: Int, flags: UInt32, tag: UInt64) -> Bool {
    let eos = flags & VideoFlags.endOfStream != 0
    if role == .input {
      if eos && length == 0 {
        inputBacklog.append(VPUBuffers.endOfStreamFrame(handle: UInt64(index), tag: tag))
        endsOfStream.append(index)
        inFlightInputs += 1
        queueBacklog()
        kick()
        return true
      }
      let need = encodedWidth * encodedHeight * 3 / 2
      guard length >= need, let va = address(role, index, buffer) else { return false }
      // The client wrote the frame through its own mapping: out of the CPU's caches before the engine reads it.
      try? VMO.cacheClean(buffer.vmo, offset: 0, length: buffer.size)
      croi_dma_barrier()
      let base = va + UInt32(offset)
      inputBacklog.append(
        VPUBuffers.rawFrame(
          handle: UInt64(index), tag: tag, flags: eos ? VPUBuffers.frameEndOfStream : 0, width: encodedWidth, height: encodedHeight,
          planes: [base, base + UInt32(encodedWidth * encodedHeight), 0], strides: [UInt32(encodedWidth), UInt32(encodedWidth), 0],
          maxWidth: UInt16(truncatingIfNeeded: encodedWidth), maxHeight: UInt16(truncatingIfNeeded: encodedHeight)))
      inFlightInputs += 1
      if eos { endsOfStream.append(index) }
    } else {
      guard let va = address(role, index, buffer) else { return false }
      // What the CPU holds of the buffer goes out of its caches before the engine writes it, so nothing is written back over the bitstream.
      try? VMO.cacheCleanInvalidate(buffer.vmo, offset: 0, length: buffer.size)
      outputBacklog.append(
        VPUBuffers.emptyBitstream(handle: UInt64(index), allocated: UInt32(max(buffer.size - offset, 0)), address: va + UInt32(offset)))
    }
    queueBacklog()
    kick()
    return true
  }

  /// Puts what the rings have room for on them; true if anything went on, so the doorbell is owed.
  @discardableResult
  func queueBacklog() -> Bool {
    guard var l = link else { return false }
    var queued = false
    while let m = inputBacklog.first, l.queue(bitstream: m) {
      inputBacklog.removeFirst()
      queued = true
    }
    while let m = outputBacklog.first, l.queue(frame: m) {
      outputBacklog.removeFirst()
      queued = true
    }
    link = l
    return queued
  }

  /// The doorbell, and the scheduler's switch-in if the session is off the cores (03 section 3.7.2), or, with `queue`,
  /// even if it is thought to be on them.
  func kick(queue: Bool = false) {
    host.lock.lock()
    if queue || !resident {
      if (try? host.controller.enqueue(lsid: lsid, cores: cores)) != nil {
        scheduled = true
        silence.start(at: DeviceClock().now())
      }
    }
    host.controller.ring(lsid: lsid)
    host.lock.unlock()
    host.wake.ring()
  }

  // MARK: What the firmware says

  /// Serves the firmware's RPC, reads what it said and turns it into events (kept for `poll`, or kept out when `drop`
  /// says a flush is in progress). Rings the doorbell if it answered anything.
  @discardableResult
  func service() -> Bool {
    guard let fw = firmware, var l = link, !off else { return false }
    let (calls, read) = (fw.rpcCalls, l.messagesRead)
    if host.controller.raised() & (1 << UInt32(lsid)) != 0 { host.controller.acknowledge(lsid: lsid) }
    var spoke = false
    while host.allocLock.withLock({
      fw.serveRPC { host.engine.store32(LSIDRegister.base(lsid) + LSIDRegister.flushAll, 0) }
    }) {
      spoke = true
      // The doorbell after each reply: the firmware need not go on without it (03 section 3.6.1).
      host.lock.lock()
      host.controller.ring(lsid: lsid)
      host.lock.unlock()
    }
    let got = l.receive()
    link = l
    if got.spoke { spoke = true }
    if fw.rpcCalls != calls || l.messagesRead != read {
      if silence.count > 0 { print("vpu: lsid \(lsid): heard again after \(silence.count) silences") }
      silence.heard(at: DeviceClock().now())
    }
    for e in got.events { translate(e) }
    if l.messages.mismatched > 0 && !mismatchSaid {
      mismatchSaid = true
      print("vpu: lsid \(lsid): the firmware's sums don't agree, no longer checked; \(unreadable())")
    }
    if queueBacklog() { spoke = true }
    let (lines, upTo) = VPUPrintBuffer.drain(fw.printBuffer, limit: 16)
    if !lines.isEmpty {
      fw.printBuffer.store32(0, upTo)
      for t in lines {
        if printed.count >= 8 { printed.removeFirst() }
        printed.append(t)
      }
    }
    if spoke || !inputBacklog.isEmpty || !outputBacklog.isEmpty {
      host.lock.lock()
      host.controller.ring(lsid: lsid)
      host.lock.unlock()
    }
    if !dead && (resident || scheduled) { watch() }
    return spoke
  }

  /// What was last left unread of the firmware's messages, for a log line.
  func unreadable() -> String {
    guard let m = link?.messages, m.unready > 0 else { return "unready 0" }
    let f = m.refused
    var s = "unready \(m.unready) header \(hex(f.header)) at \(f.at) available \(f.available) sum \(hex(f.sum)) theirs"
    for w in f.theirs {
      s += " "
      s += hex(w)
    }
    return s
  }

  /// A silent session is queued and rung again, as Arm's own driver does, and given up in the end, its slot taken off
  /// the engine so that the others can run (03 sections 3.4 and 3.7.4).
  func watch() {
    switch silence.due(at: DeviceClock().now()) {
    case .wait:
      return
    case .nudge:
      nudged += 1
      if silence.count == 1 {
        print(
          "vpu: lsid \(lsid): silent; corelsid \(hex(host.engine.load32(VPURegister.coreLSID))) jobqueue "
            + "\(hex(host.engine.load32(VPURegister.jobQueue))) unread \(link?.messages.pending ?? 0) resident \(resident) \(unreadable())")
      }
      host.lock.lock()
      _ = try? host.controller.enqueue(lsid: lsid, cores: cores)
      host.controller.ring(lsid: lsid)
      host.lock.unlock()
    case .giveUp:
      print("vpu: lsid \(lsid): still silent after \(VPUSilence.nudges) nudges; given up; \(unreadable())")
      host.lock.lock()
      off = (try? host.controller.terminate(lsid: lsid)) != nil
      host.lock.unlock()
      fail("the firmware went silent")
    }
  }

  func fail(_ text: String) {
    dead = true
    silence.stop()
    lastError = text
    events.append(.failed(code: VideoError.engine, text: text))
  }

  func translate(_ e: VPUDecoderEvent) {
    switch e {
    case .switchedIn:
      resident = true
      scheduled = false
      silence.start(at: DeviceClock().now())
    case .switchedOut:
      resident = false
      scheduled = false
      silence.stop()
      // Work is left (a buffer in the firmware, or one waiting for room): it is switched in again at once.
      if inFlightInputs > 0 || !inputBacklog.isEmpty { kick() }
    case .running(let r):
      running = r
    case .ponged:
      ponged = true
    case .jobDequeued:
      // The link has answered with a new `JOB`. The firmware may leave the cores without a `SWITCHED_OUT` (board,
      // 2026-12-07), so the switch-in is asked for with the job: queuing a queued slot changes nothing.
      kick(queue: true)
    case .sequence(let s):
      sequence = s
      firmware?.note("SEQUENCE_PARAMETERS")
      if !s.isEightBit420 {
        fail("the stream isn't 8-bit 4:2:0 (chroma \(s.chroma), depth \(s.lumaDepth)): only that is taken as nv12")
      } else {
        events.append(
          .sequence(SequenceInfo(width: s.allocation.planarWidth, height: s.allocation.planarHeight, format: .nv12, buffers: s.buffers,
                                 frameBytes: s.frameBytes)))
      }
    case .input(let d):
      guard !flushingInput else { return }
      if inFlightInputs > 0 { inFlightInputs -= 1 }
      // The end of stream's descriptor is told by its flag, or by the buffer it was queued with.
      let index = Int(truncatingIfNeeded: d.handle)
      var ended = d.flags & VPUBuffers.bitstreamEndOfStream != 0
      if let k = endsOfStream.firstIndex(of: index) {
        endsOfStream.remove(at: k)
        ended = true
      }
      events.append(.inputDone(index: index, flags: ended ? VideoFlags.endOfStream : 0))
    case .frame(let f):
      let index = Int(truncatingIfNeeded: f.handle)
      var flags: UInt32 = 0
      if f.endOfStream { flags |= VideoFlags.endOfStream }
      if f.corrupt { flags |= VideoFlags.corrupt }
      if f.flags & VPUBuffers.frameReference != 0 { flags |= VideoFlags.reference }
      if f.flags & VPUBuffers.frameDecodeOnly != 0 { flags |= VideoFlags.decodeOnly }
      if f.hasPicture, !f.rejected, let s = sequence {
        let offset1 = f.planes[1] &- f.planes[0]
        let descriptor = FrameDescriptor(
          format: .nv12, width: UInt16(truncatingIfNeeded: f.visibleWidth), height: UInt16(truncatingIfNeeded: f.visibleHeight),
          stride0: UInt32(truncatingIfNeeded: f.strides[0]), offset1: offset1, stride1: UInt32(truncatingIfNeeded: f.strides[1]),
          allocatedHeight: UInt16(truncatingIfNeeded: s.allocation.planarHeight))
        frames += 1
        // Nothing wrote the buffer while the engine owned it (its lines were cleaned out when it was queued), so this only drops lines the CPU may have read in.
        for m in mapped where m.role == .output && m.index == index { try? VMO.cacheCleanInvalidate(m.buffer.vmo, offset: 0, length: m.size) }
        events.append(.frame(index: index, tag: f.tag, flags: flags, frame: descriptor, length: s.frameBytes))
      } else {
        // A frame buffer given back with no picture: by a flush (the session has it back already), or too small.
        if f.rejected { framesRejected += 1 }
        if !flushingOutput {
          events.append(.frame(index: index, tag: f.tag, flags: flags | (f.rejected ? VideoFlags.rejected : 0), frame: nil, length: 0))
        }
      }
    case .rawFrame(let f):
      guard !flushingInput else { return }
      if inFlightInputs > 0 { inFlightInputs -= 1 }
      let index = Int(truncatingIfNeeded: f.handle)
      var ended = f.endOfStream
      if let k = endsOfStream.firstIndex(of: index) {
        endsOfStream.remove(at: k)
        ended = true
      }
      events.append(.inputDone(index: index, flags: ended ? VideoFlags.endOfStream : 0))
    case .encoded(let b):
      let index = Int(truncatingIfNeeded: b.handle)
      // What the firmware wrote, as it wrote it: the flags word (offset 16), the frame type (offset 36) and the length.
      if rawReturns.count < 32 { rawReturns.append("\(hex(b.flags)) type \(b.frameType) \(b.length) bytes") }
      var flags: UInt32 = 0
      if b.flags & VPUBuffers.bitstreamEndOfStream != 0 { flags |= VideoFlags.endOfStream }
      // A key frame: the firmware's sync flag, or the picture type I or P-key (03 section 3.5.9).
      if b.length > 0, b.flags & VPUBuffers.bitstreamSyncFrame != 0 || b.frameType == 0 || b.frameType == 4 { flags |= VideoFlags.sync }
      defer {
        // The end of stream's frame is never returned on the input ring (the board's firmware ends the stream with
        // an empty bitstream buffer carrying the flag): the stream's end consumes it.
        if b.flags & VPUBuffers.bitstreamEndOfStream != 0, let k = endsOfStream.first {
          endsOfStream.removeFirst()
          if inFlightInputs > 0 { inFlightInputs -= 1 }
          events.append(.inputDone(index: k, flags: VideoFlags.endOfStream))
        }
      }
      if b.length > 0 {
        frames += 1
        bitstreamBytes += Int(b.length)
        if pictureTypes.count < 32 { pictureTypes.append(b.frameType) }
        // The engine wrote through its own path: what the CPU has of the buffer is dropped before the client reads it.
        for m in mapped where m.role == .output && m.index == index { try? VMO.cacheCleanInvalidate(m.buffer.vmo, offset: 0, length: m.size) }
        events.append(.bitstream(index: index, tag: b.tag, flags: flags, offset: Int(b.offset), length: Int(b.length)))
      } else if !flushingOutput {
        if flags & VideoFlags.endOfStream == 0 { framesRejected += 1 }
        events.append(
          .bitstream(index: index, tag: b.tag, flags: flags | (flags & VideoFlags.endOfStream == 0 ? VideoFlags.rejected : 0), offset: 0, length: 0))
      }
    case .inputFlushed:
      inputFlushed = true
    case .outputFlushed:
      outputFlushed = true
    case .error(_, let text):
      fail("the firmware reported an error: \(text)")
    case .streamEvent(let code, let text):
      if code == 2 { fail("the firmware can't decode the stream: \(text)") }
    case .optionFailed(let text):
      lastError = "an option failed: " + text
    case .other:
      break
    }
  }

  var flushingInput = false
  var flushingOutput = false

  override func poll() -> [EngineEvent] {
    guard firmware != nil else { return [] }
    service()
    let out = events
    events = []
    return out
  }

  /// Sends the flush and waits for the firmware's answer, bounded; what the firmware returns meanwhile is not
  /// reported (the host has those buffers back), except pictures.
  override func flush(_ role: PortRole) -> Bool {
    guard firmware != nil, !dead, var l = link else { return !dead }
    let input = role == .input
    if input {
      inputFlushed = false
      flushingInput = true
      inputBacklog.removeAll()
      endsOfStream = []
    } else {
      outputFlushed = false
      flushingOutput = true
      outputBacklog.removeAll()
    }
    defer {
      flushingInput = false
      flushingOutput = false
    }
    guard l.send(input ? VPUDecodeMessage.inputFlushRequest : VPUDecodeMessage.outputFlushRequest) else { return false }
    link = l
    if input { inFlightInputs = 0 }
    kick()
    let clock = DeviceClock()
    let deadline = clock.now() + flushDeadline
    while clock.now() < deadline && !(input ? inputFlushed : outputFlushed) && !dead {
      service()
      clock.pause(nanoseconds: 100_000)
    }
    return (input ? inputFlushed : outputFlushed) && !dead
  }
}

/// How long the firmware has to answer a flush.
let flushDeadline: Int64 = 2_000_000_000
