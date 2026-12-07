# D214. Radharc's vblanks are set by the display's latches, which the driver says when asked; no vblank counter (2026-12-07, V6f item 20)

Radharc composed on a vblank of its own of 16,666,667 ns. The Orange Pi
6 Plus's monitor runs at 59.954 Hz, so the two passed each other every
21.9 s, and for a second or two each time the frames shown fell to about
half (a kernel trace: the display's interrupt crossing the point where
Radharc woke).

## The decision

1. The display class takes `latched(output)` (version 5): when the last
   flush or present latched, on the monotonic clock; 0 where the device
   can't say.
2. Radharc asks after each present, and puts the nearest of its vblanks
   there (`VblankClock`). The period between is the mode's refresh.
3. A driver with no vblank answers 0, and Radharc keeps its own.

linlon answers with its latch interrupt's time, which `present` already
waits for, so nothing takes an interrupt it didn't before.

## Not chosen

- **A counter the driver's interrupt thread adds to,** as D27 has for a
  driven display's vblank. It needs the display's interrupt on at every
  refresh, 60 wakeups a second on an idle desk, or a protocol to turn it
  on and off, to say what `present`'s return already knows.
- **Taking `present`'s return as the vblank,** with no protocol change.
  virtio-gpu's returns at once, so Radharc would have to guess from how
  long a call took which kind of driver it had.
- **The mode's refresh as the period alone.** It is a measurement or a
  rounding (16,679,454 ns here, against 16,679,385 measured), and says
  nothing of where the vblanks are.
