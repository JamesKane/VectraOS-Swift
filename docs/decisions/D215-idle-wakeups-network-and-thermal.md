# D215. The idle desktop's wakeups don't count network traffic, and a cool machine's temperatures are read every 5 s (2026-12-08, accepted by the owner, V6f item 2)

The budget "idle desktop wakeups over 60 s: 0" (`docs/performance.md`)
was written for a machine with nothing to do. A board on a LAN is sent
frames it didn't ask for, and power(8) reads the thermal zones once a
second for as long as the machine runs. On the Orange Pi 6 Plus those
are what is left once the drivers' polls are gone: about 26 wakeups a
second from the network card, its driver and `net`, and 17 from devmgr
evaluating the 13 zones' `_TMP` and power asking for them.

## The decision

1. The budget doesn't count the wakeups arriving network traffic causes:
   the network card's interrupt, its driver's and `net`'s. This loosens
   it.
2. While every thermal zone reads at least 20 °C below its passive trip
   (its critical trip where it has no passive one), power reads them
   every 5 s. Otherwise, or where a zone can't be read, as before: at
   the zones' shortest `_TZP`, at most a second apart.

## Not chosen

- **Reading once a second as it is,** and counting the thermal reads out
  of the budget too. Nine tenths of the readings on a cool machine change
  nothing.
- **Waiting for a trip notification** from firmware instead of reading.
  No source of one is known on this board.

## What it doesn't cover

A cool machine that heats is seen up to 5 s later. At 42 °C idle, with
the passive trip at 85 °C and the critical at 98 °C, the reading goes
back to once a second from 65 °C.

The budget has no running check on a board: it is read by hand from
`/proc/sysstat` and a trace. The thermal readings and the HD Audio
jack's once-a-second look still miss it.
