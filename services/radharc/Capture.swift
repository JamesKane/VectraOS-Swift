// SPDX-License-Identifier: BSD-3-Clause

// `capture` (D210): the screen as the user sees it, a frame an output, each the image the output last presented,
// handed over read only with no pixel copied (Display.swift's `takeFrame`). A gated service, as `shortcuts` is
// (D111): a client the user allowed gets it, and revoking the grant in Settings closes its channel. No frame is served
// while a trusted surface is up, nor of an image that held one.

import IPC
import Node
import Radharc
import Sys

/// The frames one channel may take: Radharc can't see when a holder lets go of one, so a channel has a few.
let captureFramesPerChannel = 8

/// A channel's count, shared with its server.
final class CaptureTally: @unchecked Sendable {
  var taken = 0
}

struct CaptureSession: RadharcIPC.CaptureHandler {
  let state: State
  let tally: CaptureTally
  let end: OnGone

  func outputs() -> [RadharcIPC.CaptureOutput] {
    state.lock.withLock {
      // The boot framebuffer's one output, where no display driver gives images (see `frame`).
      guard let sink = state.framebuffer.display else {
        return [RadharcIPC.CaptureOutput(index: 0, x: 0, width: UInt32(state.scene.width), height: UInt32(state.scene.height))]
      }
      return sink.lock.withLock {
        sink.outputs.map {
          RadharcIPC.CaptureOutput(index: $0.id, x: Int32($0.x), width: UInt32($0.width), height: UInt32($0.height))
        }
      }
    }
  }

  func frame(output: UInt32) throws(RadharcIPC.CaptureError) -> RadharcIPC.CaptureFrame {
    let taken = state.lock.withLock { () -> DisplaySink.Taken in
      guard tally.taken < captureFramesPerChannel else { return .refused(.busy) }
      let r: DisplaySink.Taken
      if let sink = state.framebuffer.display {
        r = sink.takeFrame(output: output, secure: state.trusted, gpu: state.directOn ? state.gpu : nil)
      } else {
        r = state.copyFrame(output: output)
      }
      if case .frame = r {
        tally.taken += 1
        state.captured += 1
      }
      return r
    }
    switch taken {
    case .frame(let image, let width, let height, let serial):
      return RadharcIPC.CaptureFrame(image: Handle(raw: image), width: UInt32(width), height: UInt32(height),
                                     stride: UInt32(width * 4), serial: serial)
    case .refused(let why):
      throw why
    }
  }
}

/// Serves `capture` on channel `raw` for `client` (off the lock).
func serveCapture(_ raw: UInt32, _ client: String, recorded: Bool, _ state: State) {
  let key = state.lock.withLock { () -> UInt64 in
    state.nextSubscriber += 1
    return state.nextSubscriber
  }
  let end = OnGone {
    state.lock.withLock {
      state.desk.captors.removeAll { $0.key == key }
      state.noteCapturing()
    }
  }
  let server = RadharcIPC.CaptureServer(channel: Handle(raw: raw),
                                        impl: CaptureSession(state: state, tally: CaptureTally(), end: end))
  guard let id = try? state.dispatcher.add(server) else { return }
  print("radharc: \(client) holds capture")
  state.lock.withLock {
    state.desk.captors.append((key, id, client, recorded))
    state.noteCapturing()
  }
}

extension State {
  /// Where the screen is the boot framebuffer, which holds no image of ours to hand over: the composed desk copied
  /// into pages of their own, read only. Under the lock.
  func copyFrame(output: UInt32) -> DisplaySink.Taken {
    guard output == 0 else { return .refused(.invalid) }
    guard !trusted else { return .refused(.secure) }
    guard frames > 0 else { return .refused(.nothing) }
    let width = scene.width, height = scene.height
    let bytes = (width * height * 4 + 4095) & ~4095
    guard let vmo = try? VMO.create(size: bytes), let map = try? VMO.map(vmo, length: bytes),
      let given = try? vmo.duplicate([.read, .map, .transfer, .inspect])
    else { return .refused(.invalid) }
    unsafe map.address.copyMemory(from: shadow, byteCount: width * height * 4)
    return .frame(image: given.release(), width: width, height: height, serial: UInt64(frames))
  }
}
