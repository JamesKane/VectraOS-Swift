# D212. Devices on an SPI bus: an ACPI SpiSerialBus connection is an `spi` link whose cells are the device's settings, and the controller's driver serves full-duplex transfers that carry them (2026-12-06, accepted by the owner 2026-12-07, V6f item 1; extends D158 and D163)

The Orange Pi 6 Plus's firmware tables enable one of the Sky1's two
Cadence SPI controllers, `\_SB_.SPI0` (`CIXH2001`; `_DSD` `fifo-width`
32 and `num-cs` 2; `CLKT` SCMI clock 250; `RSTL` `RST1`). Its two
children, `TP3_` and `TP4_` (`SPT0002`, chip selects 0 and 1, 500 kHz,
8 bits, mode 0), are placeholders with no chip behind them. Outside it,
`\_SB_.SPB3` and `SPB4` (`SPBD0000`) and `\_SB_.DTPM` (`MSFT0101`, a
discrete TPM) name the same controller's chip selects 0, 1 and 0; no
TPM is known to be fitted, and none of them has a driver. The
serial-flash controller (`CIXH2002`) is another block, holds the boot
firmware and is disabled in the tables; it stays out of this.

D158 and D163 made a device on an I2C bus a devmgr device linked to its
controller, whose driver serves the bus as an IPC library. SPI differs
in one way that matters: an I2C bus has one speed, the controller's, and
a device has an address; an SPI device has its own chip select, clock,
mode and word size, and the controller has none of them of its own.

## The decision

1. **An `SpiSerialBus` connection is an `spi` link,** from `_CRS` as an
   I2C one is: `spi - <controller> <chip select> <Hz> <mode> <bits>`, the
   controller by its namespace path, a resource source that names no
   present device giving no provider. The mode is CPHA in bit 0 and CPOL
   in bit 1, then what a plain controller doesn't do, so that it stays
   visible: bit 2 a chip select active high, bit 3 three wires.
2. **The controller's driver serves `vectraos.spi.Bus`** at `bus` in its
   tree: `transfer(chipSelect, speed, mode, bits, write)`, the chip
   select held throughout, as many bytes read as written. A command
   followed by an answer is one transfer, its bytes padded and the
   leading ones dropped by the caller. Errors are typed, and the API's
   baseline is committed beside the library.
3. **The settings go with every transfer.** A device's driver reads them
   from its link and passes them. The controller programs itself from
   them each time, under one lock, and keeps nothing between two, so no
   client can leave another a mode or a rate. A speed is a ceiling: the
   controller takes the fastest rate it makes that is not over it, and
   refuses one slower than its slowest (`tooSlow`) sooner than run the
   device too fast. Words are 8 bits; others are refused.
4. **The bring-up is the graph's** (D170): the driver's record says
   `power-up graph`, so devmgr turns the clock on and releases the reset
   before the driver starts.
5. **The controller checks itself,** since the board has nothing to talk
   to: the FIFO's depth probed, then eight bytes clocked with no chip
   selected, both in `status`. A `ctl` command, `loopback`, sends a
   pattern and compares what came back, for a board with MOSI joined to
   MISO. It is a check, not a way to transfer: it takes no data and
   gives none back but its verdict, so D158's objection to text files for
   transfers doesn't arise.
6. **Devicetree is left out.** No machine we run has an SPI device its
   tree describes; the K1's QSPI controller has no driver.

## Not chosen

- **Settings fixed per link in the controller** (devmgr or the
  controller's driver reading each child's link, a client opening a
  channel per device). Nothing today says which client a channel is, so
  it would need a second mechanism for what an argument does; and a
  client that can open the bus can already select any chip, as an I2C
  client can name any address (D158).
- **A configure call and then transfers.** State between two calls is
  what one client could disturb in another's.
- **Separate write and read lengths,** as I2C's transfer has. SPI shifts
  both ways at once, and a device that answers while it is written to
  would be cut off.
