// SPDX-License-Identifier: BSD-3-Clause

// Which size an output runs: its monitor's preferred mode, unless another
// of the monitor's own has been set since.

/// Whether an output now `width` × `height` is to be set to the first of
/// its monitor's `modes` (the preferred one): when the monitor is new and
/// the output isn't that size, or when the output's size is none the
/// monitor has, as when firmware scales a larger desk down to it.
public func wantsPreferredMode(width: UInt32, height: UInt32, modes: [(width: UInt32, height: UInt32)],
                               newMonitor: Bool) -> Bool {
  guard let preferred = modes.first else { return false }
  if newMonitor { return preferred.width != width || preferred.height != height }
  return !modes.contains { $0.width == width && $0.height == height }
}
