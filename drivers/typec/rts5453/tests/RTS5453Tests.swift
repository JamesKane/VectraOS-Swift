// SPDX-License-Identifier: BSD-3-Clause

// The RTS5453H as bin/rts5453 reads and acknowledges it (chinese-wall's
// sky1-peripherals 04), and its interrupt line shared with the other chip
// through cdns-gpio's watches.

import CdnsGpio
import DriverHost
import RTS5453
import Testing

func status(_ b1: UInt8, _ b2: UInt8, _ b3: UInt8 = 0) -> PortStatus { PortStatus([5, b1, b2, b3, 0, 0])! }

@Test func theAcknowledgeIsRegister50AndThreeBytes() {
  #expect(RTS5453.acknowledge(hpdIRQ: false) == [0x50, 0x02, 0x04, 0x00])
  #expect(RTS5453.acknowledge(hpdIRQ: true) == [0x50, 0x02, 0x04, 0x20])
  #expect(RTS5453.statusRegister == 0x5F && RTS5453.statusLength == 6)
}

@Test func onlySixBytesAreAStatus() {
  #expect(PortStatus([]) == nil)
  #expect(PortStatus([5, 0, 0, 0, 0]) == nil)
  #expect(PortStatus([5, 0, 0, 0, 0, 0, 0]) == nil)
  #expect(PortStatus([5, 0, 0, 0, 0, 0]) != nil)
}

@Test func bytesOneAndTwoZeroIsNothingAttached() {
  let s = status(0, 0, 0xFF)
  #expect(!s.attached && s.orientation == "none" && s.usb == "none" && s.dataRole == "none")
  #expect(s.mode == "safe" && s.lanes == 0 && !s.hpd)
  #expect(status(0x02, 0).attached && status(0, 0x80).attached)
}

@Test func eachBitOfBytesOneAndTwo() {
  #expect(status(1 << 1, 0).flipped && !status(0xFD, 0).flipped)
  #expect(status(1 << 4, 0).usb2 && !status(0xEF, 0).usb2)
  #expect(status(1 << 5, 0).usb3 && !status(0xDF, 0).usb3)
  #expect(status(1 << 7, 0).isDevice && !status(0x7F, 0).isDevice)
  #expect(status(0, 1 << 0).dp && !status(0, 0xFE).dp)
  #expect(status(0, 1 << 4).debugAccessory && !status(0, 0xEF).debugAccessory)
  #expect(status(0, 1 << 6).hpdIRQ && !status(0, 0xBF).hpdIRQ)
}

@Test func orientationIsToldOnlyWhereSuperSpeedLanesAreUsed() {
  // USB 2 alone, flipped: no orientation.
  #expect(status(0x12, 0).orientation == "none")
  #expect(status(0x22, 0).orientation == "reversed")
  #expect(status(0x20, 0).orientation == "normal")
  #expect(status(0x02, 0x01).orientation == "reversed")
}

@Test func theLaneModesOfTheTable() {
  #expect(status(0x20, 0x01).mode == "usb3+dp" && status(0x20, 0x01).lanes == 2)
  #expect(status(0x00, 0x01).mode == "dp" && status(0x00, 0x01).lanes == 4)
  #expect(status(0x20, 0x00).mode == "usb" && status(0x20, 0x00).lanes == 0)
  #expect(status(0x10, 0x00).mode == "safe" && status(0x10, 0x00).lanes == 0)
}

@Test func hpdIsLowWithoutDisplayPort() {
  #expect(status(0, 0x81).hpd && !status(0, 0x01).hpd && !status(0, 0x80).hpd)
}

@Test func theDataRoleNeedsADataConnection() {
  #expect(status(0x10, 0).dataRole == "host" && status(0x90, 0).dataRole == "device")
  #expect(status(0xA0, 0).dataRole == "device" && status(0x80, 0x01).dataRole == "none")
  #expect(status(0x30, 0).usb == "usb2+usb3" && status(0x20, 0).usb == "usb3" && status(0x10, 0).usb == "usb2")
}

@Test func aPowerRoleThatSaysNeitherIsUnchanged() {
  var p = Port(index: 0)
  _ = p.take(status(0x10, 0, 0x01), interrupted: false)
  #expect(p.power == .source)
  _ = p.take(status(0x10, 0, 0x00), interrupted: true)
  #expect(p.power == .source)
  _ = p.take(status(0x10, 0, 0x03), interrupted: true)
  #expect(p.power == .source)
  _ = p.take(status(0x10, 0, 0x02), interrupted: true)
  #expect(p.power == .sink)
  // Unplugged: there is no role to keep.
  _ = p.take(status(0, 0, 0), interrupted: true)
  #expect(p.power == nil)
}

@Test func theSameBytesAreNothingNewAndEachHpdIrqIsCounted() {
  var p = Port(index: 1)
  #expect(p.text == "port 1\nunread\n")
  #expect(p.take(status(0, 0xC1), interrupted: false) && p.hpdIRQs == 0)
  #expect(!p.take(status(0, 0xC1), interrupted: true) && p.hpdIRQs == 1)
  let before = p.text
  #expect(!p.take(status(0, 0xC1), interrupted: true) && p.hpdIRQs == 2)
  // So a second short pulse changes `events`.
  #expect(p.text != before)
  #expect(p.take(status(0, 0x81), interrupted: true) && p.hpdIRQs == 2)
}

@Test func theTreesTextNamesEveryFactAndTheRawBytes() {
  var p = Port(index: 0)
  _ = p.take(PortStatus([0x05, 0x22, 0x81, 0x01, 0xAB, 0x0C])!, interrupted: false)
  #expect(p.text == """
    port 0
    attached yes
    orientation reversed
    usb usb3
    data-role host
    dp yes
    dp-lanes 2
    mode usb3+dp
    hpd high
    hpd-irqs 0
    power-role source
    debug-accessory no
    raw 05 22 81 01 ab 0c

    """)
  #expect(Port(index: nil).text == "port unknown\nunread\n")
}

@Test func byteZeroIsReportedAndNeverDecidesTheDecode() {
  #expect(status(0, 0).lengthByte == "byte0 5, the count of the 5 after it")
  let other = PortStatus([0x0E, 0x30, 0, 0, 0, 0])!
  #expect(other.lengthByte == "byte0 14, not the count of the 5 after it")
  #expect(other.attached && other.usb == "usb2+usb3")
}

@Test func thePortIsTheDsdIdElseTheAddress() {
  #expect(RTS5453.id(properties: "id 0\n") == 0)
  #expect(RTS5453.id(properties: "other 3\nid 2\n") == 2)
  #expect(RTS5453.id(properties: "") == nil && RTS5453.id(properties: "ids 1\n") == nil)
  #expect(RTS5453.port(address: 0x30) == 0 && RTS5453.port(address: 0x31) == 1 && RTS5453.port(address: 0x32) == nil)
}

@Test func theConnectionsFlagsWordIsNotTheGpioControllersCell() {
  // Level, active low; with wake; and a connection that says edge: the
  // chip's line is watched as a low level whatever the word.
  for flags: UInt32 in [0x02, 0x12, 0x0A, 0x03] {
    let line = InterruptLine(cells: [7, flags])!
    #expect(line.cells == [7, 1])
    #expect(GpioCommand(String(line.watch.dropLast())) == GpioCommand(pin: 7, activeLow: true, action: .watch, trigger: .low))
    #expect(line.describedAsLevelLow == (flags != 0x03))
  }
  #expect(InterruptLine(cells: [7]) == nil && InterruptLine(cells: [7, 8, 2]) == nil)
}

@Test func twoWatchersOfOnePinShareOneWatch() throws {
  let line = InterruptLine(cells: [7, 2])!
  let command = GpioCommand(String(line.watch.dropLast()))!
  var gpio = Watches()
  gpio.watch(command)  // one chip's driver
  gpio.watch(command)  // the other's
  #expect(gpio.lines.count == 1)
  // The line goes low: it fires once, is masked, and both find it.
  let (_, changed) = gpio.take(status: 1 << 7, mask: 0)
  #expect(changed && gpio.lines[0].masked)
  #expect(WatchedGpio.find(gpio.text(level: 0), cells: line.cells) == WatchedGpio(active: true, edges: 1))
  // Either watching again arms it, the count kept.
  gpio.watch(command)
  #expect(!gpio.lines[0].masked && gpio.lines[0].edges == 1)
  #expect(WatchedGpio.find(gpio.text(level: 1 << 7), cells: line.cells) == WatchedGpio(active: false, edges: 1))
}

@Test func aLineHeldLowIsWatchedLessAndLessOften() {
  var b = Backoff()
  // The other chip's event, already served: no wait.
  #expect(b.next(lineActive: false, changed: false, failed: false) == 0)
  var waits: [Int64] = []
  for _ in 0..<10 { waits.append(b.next(lineActive: true, changed: false, failed: false)) }
  #expect(waits.map { $0 / 1_000_000 } == [10, 20, 40, 80, 160, 320, 640, 1000, 1000, 1000])
  // This chip's status changed: soon again.
  #expect(b.next(lineActive: true, changed: true, failed: false) == Backoff.first)
  #expect(b.next(lineActive: false, changed: false, failed: false) == 0)
  // A failed transfer waits even with the line high.
  #expect(b.next(lineActive: false, changed: false, failed: true) == Backoff.first)
  #expect(b.next(lineActive: false, changed: false, failed: true) == 2 * Backoff.first)
}

@Test func aChipThatStopsAnsweringIsGoneAfterSeveralInARow() {
  var p = Presence()
  for _ in 0..<Presence.limit - 1 { p.transfer(noDevice: true) }
  #expect(!p.gone)
  p.transfer(noDevice: false)
  for _ in 0..<Presence.limit - 1 { p.transfer(noDevice: true) }
  #expect(!p.gone)
  p.transfer(noDevice: true)
  #expect(p.gone)
}
