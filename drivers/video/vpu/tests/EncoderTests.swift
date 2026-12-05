// SPDX-License-Identifier: BSD-3-Clause

// The H.264 encoder's side of the firmware conversation (linlon-vpu 03 sections 3.5.3, 3.5.4, 3.5.8 to 3.5.10 and
// 3.9): the options queued before the session runs, the PARAM messages for the quantiser and the frame rate, the
// raw frame and empty bitstream descriptors, and the returns the link reads on the encoder's rings.

import Testing

@testable import VPU

@Test func theProfileIsReadByNameOrNumberAndNoOtherWay() {
  #expect(VPUH264.profile(named: "baseline") == 1)
  #expect(VPUH264.profile(named: "Main") == 2)
  #expect(VPUH264.profile(named: "HIGH") == 3)
  #expect(VPUH264.profile(named: "extended") == nil)
  #expect(VPUH264.profile(named: "base") == nil)
}

@Test func aLevelIsTheFirmwaresValueForTheLevelIDC() {
  #expect(VPUH264.level(idc: 10) == 1 && VPUH264.level(idc: 9) == 2)
  #expect(VPUH264.level(idc: 11) == 3 && VPUH264.level(idc: 30) == 9 && VPUH264.level(idc: 31) == 10)
  #expect(VPUH264.level(idc: 40) == 12 && VPUH264.level(idc: 51) == 16 && VPUH264.level(idc: 62) == 20)
  // One the table doesn't have is written as itself, 32 more (03 section 3.5.4: `level_idc` unchecked).
  #expect(VPUH264.level(idc: 14) == 46)
  #expect(VPUH264.level(idc: 256) == nil && VPUH264.level(idc: -1) == nil)
}

@Test func anEncoderSessionStartsWithProfileLevelAndGOPBetweenTheJobAndGo() {
  var o = VPUEncoderOptions()
  o.profile = VPUH264.main
  o.level = 10
  o.pPictures = 4
  let m = o.startMessages(cores: 4, frames: 0)
  #expect(m.map { $0.code } == [1013, 1010, 1009, 1010, 1010, 1010, 1010, 1010, 1010, 1001, 1006])
  // Option 3: the profile in the low half and the level in the high one.
  #expect(m[3].payload == [3, 0, 0, 0, 2, 0, 10, 0])
  #expect(m[4].payload == [17, 0, 0, 0, 0, 0, 0, 0])  // no B pictures
  #expect(m[5].payload == [16, 0, 0, 0, 4, 0, 0, 0])  // four P pictures after each I
  #expect(m[6].payload == [18, 0, 0, 0, 2, 0, 0, 0])  // a low-delay GOP
  #expect(m[7].payload == [1, 0, 0, 0, 1, 0, 0, 0])  // start codes
  #expect(m[8].payload == [2, 0, 0, 0, 1, 0, 0, 0])  // emulation prevention
}

@Test func baselineSwitchesCABACOff() {
  var o = VPUEncoderOptions()
  o.profile = VPUH264.baseline
  let m = o.startMessages(cores: 1, frames: 1)
  #expect(m.count == 12)
  #expect(m[7].payload == [27, 0, 0, 0, 0, 0, 0, 0])
}

@Test func theParametersSetRateControlOffTheFrameRateAndTheConstantQuantiser() {
  var o = VPUEncoderOptions()
  o.qp = 22
  o.frameRate = 30
  let p = o.parameters()
  #expect(p.map { $0.code } == [3003, 3003, 3003])
  #expect(p[0].payload == [10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
  #expect(p[1].payload == [9, 0, 0, 0, 0, 0, 0x1E, 0])  // 30 fps as Q16.16
  // Type 2 is the QP and the EPR enable: two words, which the board's firmware takes (types 12 to 14 with one word it refuses).
  #expect(p[2].payload == [2, 0, 0, 0, 22, 0, 0, 0, 0, 0, 0, 0])
}

@Test func aRawFrameCarriesItsSizePlanesStridesAndThePictureIsPresentFlag() {
  let m = VPUBuffers.rawFrame(
    handle: 3, tag: 0x77, width: 160, height: 144, planes: [0x7000_0000, 0x7000_5A00, 0], strides: [160, 160, 0], maxWidth: 160,
    maxHeight: 144)
  #expect(m.code == 3001 && m.payload.count == 72)
  #expect(Array(m.payload[0..<8]) == [3, 0, 0, 0, 0, 0, 0, 0])
  #expect(Array(m.payload[8..<16]) == [0x77, 0, 0, 0, 0, 0, 0, 0])
  #expect(Array(m.payload[16..<20]) == le32(0x4))
  #expect(Array(m.payload[20..<22]) == le16(144) && Array(m.payload[22..<24]) == le16(160))
  #expect(Array(m.payload[24..<26]) == [0x01, 0x02])
  #expect(Array(m.payload[28..<32]) == le32(0x7000_0000) && Array(m.payload[32..<36]) == le32(0x7000_5A00))
  #expect(Array(m.payload[52..<56]) == le32(160) && Array(m.payload[56..<60]) == le32(160))
  #expect(Array(m.payload[64..<66]) == le16(160) && Array(m.payload[66..<68]) == le16(144))
  let end = VPUBuffers.endOfStreamFrame(handle: 9, tag: 5)
  #expect(end.payload.count == 72 && Array(end.payload[16..<20]) == le32(0x1_0000))
  #expect(Array(end.payload[24..<26]) == [0x01, 0x02])
}

@Test func anEmptyBitstreamBufferHasItsCapacityAndNoData() {
  let m = VPUBuffers.emptyBitstream(handle: 2, allocated: 65536, address: 0x2000_4000)
  let d = VPUBuffers.parseBitstream(m)
  #expect(m.code == 3002 && m.payload.count == 40)
  #expect(d?.handle == 2 && d?.allocated == 65536 && d?.length == 0 && d?.offset == 0 && d?.address == 0x2000_4000 && d?.flags == 0)
}

@Test func aReturnedBitstreamHasItsOffsetLengthFlagsAndPictureType() {
  var b = [UInt8](repeating: 0, count: 40)
  VPUBuffers.put64(&b, 0, 4)
  VPUBuffers.put64(&b, 8, 12)
  VPUBuffers.put32(&b, 16, 0x20 | 0x10)
  VPUBuffers.put32(&b, 20, 65536)
  VPUBuffers.put32(&b, 24, 0)
  VPUBuffers.put32(&b, 28, 1234)
  VPUBuffers.put32(&b, 32, 0x2000_0000)
  b[36] = 4
  let d = VPUBuffers.parseBitstream(VPUMessage(code: 3002, payload: b))
  #expect(d?.length == 1234 && d?.flags == 0x30 && d?.frameType == 4 && d?.tag == 12)
}

@Test func anEncodersReturnsAreReadFromTheRingsTheOtherWayRound() {
  let m = LinkModel()
  m.link = VPUDecoderLink(
    messages: VPUChannel(host: m.messageHost, firmware: m.messageFirmware),
    inputs: VPUChannel(host: m.inputHost, firmware: m.inputFirmware),
    outputs: VPUChannel(host: m.outputHost, firmware: m.outputFirmware), protocolMajor: 3, protocolMinor: 5, cores: 4, encoder: true)
  // The input ring gives back a raw frame; the output ring a filled bitstream buffer.
  firmwareSends(
    m.inputFirmware, VPUBuffers.frameCode,
    returnedFrame(handle: 6, tag: 2, flags: 0x4, w: 160, h: 144, planes: [0x7000_0000, 0x7000_5A00, 0], strides: [160, 160, 0]),
    at: &m.inputIndex)
  m.say(2005)
  var bits = [UInt8](repeating: 0, count: 40)
  VPUBuffers.put64(&bits, 0, 1)
  VPUBuffers.put32(&bits, 16, 0x20)
  VPUBuffers.put32(&bits, 28, 777)
  firmwareSends(m.outputFirmware, VPUBuffers.bitstreamCode, bits, at: &m.outputIndex)
  m.say(2006)
  let events = m.link.receive().events
  #expect(events.count == 2)
  if case .rawFrame(let f) = events[0] { #expect(f.handle == 6 && f.tag == 2) } else { Issue.record("not a raw frame") }
  if case .encoded(let b) = events[1] { #expect(b.handle == 1 && b.length == 777 && b.flags & 0x20 != 0) } else { Issue.record("not a bitstream") }
}

@Test func anHEVCProfileIsMainByNameOrNumber() {
  #expect(VPUHEVC.profile(named: "main") == 1 && VPUHEVC.profile(named: "MAIN") == 1)
  #expect(VPUHEVC.profile(named: "high") == nil && VPUHEVC.profile(named: "baseline") == nil)
}

@Test func anHEVCLevelIsTheMainTierOfTheNthLevel() {
  // 03 section 3.5.4: the levels 1, 2, 2.1, 3, 3.1, 4, ... are numbered from 1 and the main tier of the k-th is 2k - 1.
  #expect(VPUHEVC.level(idc: 30) == 1 && VPUHEVC.level(idc: 60) == 3 && VPUHEVC.level(idc: 63) == 5)
  #expect(VPUHEVC.level(idc: 90) == 7 && VPUHEVC.level(idc: 93) == 9 && VPUHEVC.level(idc: 120) == 11)
  #expect(VPUHEVC.level(idc: 186) == 25)
  #expect(VPUHEVC.level(idc: 31) == nil && VPUHEVC.level(idc: 0) == nil && VPUHEVC.level(idc: 189) == nil)
}

@Test func anHEVCSessionSendsOneTileAndNoCABACOption() {
  var o = VPUEncoderOptions()
  o.codec = .hevc
  o.profile = VPUHEVC.main
  o.level = VPUHEVC.level(idc: 90) ?? 0
  o.pPictures = 2
  let m = o.startMessages(cores: 4, frames: 0)
  #expect(m.map { $0.code } == [1013, 1010, 1009, 1010, 1010, 1010, 1010, 1010, 1010, 1010, 1001, 1006])
  #expect(m[3].payload == [3, 0, 0, 0, 1, 0, 7, 0])  // Main, level 3.0 main tier
  #expect(m[5].payload == [16, 0, 0, 0, 2, 0, 0, 0])
  #expect(m[7].payload == [23, 0, 0, 0, 1, 0, 1, 0])  // one tile: a row (low half) and a column (high)
  #expect(m[8].payload == [1, 0, 0, 0, 1, 0, 0, 0])
}
