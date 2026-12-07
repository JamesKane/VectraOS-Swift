// SPDX-License-Identifier: BSD-3-Clause

// An SPI bus as its controller's driver serves it (D212): a device on it,
// which devmgr binds as a device of its own linked to the controller,
// reaches its chip through `transfer`, at `bus` in the controller's
// tree (/dev/provider/SERVICE/bus in the device's driver). The device's
// chip select, speed, mode and word size are its `spi` link's cells, and
// go with every transfer: the controller keeps none of them between two.

import IPC
import Node

@IPCLibrary(id: "vectraos.spi", version: 1)
public enum SPIBusIPC {
  public enum SPIError: Int32, IPCErrorCode, Sendable {
    /// The controller has no chip select of that number.
    case noChipSelect = 1
    /// A mode it can't drive: more than CPOL and CPHA (three wires, or a
    /// chip select active high).
    case badMode
    /// A word size other than 8 bits.
    case wordSize
    /// Slower than the controller's slowest divider makes.
    case tooSlow
    /// More bytes than one transfer moves.
    case tooLong
    /// Another host drove the controller's chip-select input.
    case modeFault
    /// The transfer didn't end in its time.
    case timedOut
    /// The controller's registers don't answer.
    case notResponding
  }

  public protocol Bus {
    /// With `chipSelect` asserted throughout, `write` is sent and as many
    /// bytes are read as it goes: what was read. `speed` is the fastest
    /// clock the device takes, in Hz; `mode` is CPHA in bit 0 and CPOL in
    /// bit 1; `bits` is the word size, 8.
    func transfer(chipSelect: UInt32, speed: UInt32, mode: UInt32, bits: UInt32, write: [UInt8]) throws(SPIError)
      -> [UInt8]
  }
}
