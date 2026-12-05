// SPDX-License-Identifier: BSD-3-Clause

// UIGPU's check (D193), run by compose-test (boot-venus, and the board's image): UICore's kit frame, which draws every
// control the theme has (shapes with borders, bevels, glows and gradients, text at its sizes, an arrow of rows), in
// each shipped theme at 100% and 200%, drawn by the CPU renderer into a canvas and by UIGPU into a texture on the GPU
// that is read back, and the two compared channel by channel. On the native Mali driver they must agree within 3
// steps everywhere (compose-test's own bound for Radharc's frames); under Venus the host GPU rounds as it likes, so
// the difference is reported, and only a gross one (more than one pixel in fifty past 3 steps, a missing layer)
// fails. Then the frame the GPU refuses, drawn on the CPU as Kit does it, is the CPU renderer's frame; and the
// frame's time on the GPU is reported (submit to done, the copy to the CPU's memory not in it).

import GlyphAtlas
import Loinnir
import Node
import OpenType
import Sys
import TextLayout
import UICore
import UIGPU

/// Whether `name` ends in `suffix`.
func ends(_ name: String, _ suffix: String) -> Bool {
  let n = Array(name.utf8), s = Array(suffix.utf8)
  return n.count >= s.count && Array(n[(n.count - s.count)...]) == s
}

/// The faces in /lib/fonts (a directory a family, a file a face), as Kit's session reads them.
func installedFonts(_ ns: Namespace) -> [Font] {
  guard let families = try? ns.list("/lib/fonts") else { return [] }
  var out: [Font] = []
  for family in families {
    let dir = "/lib/fonts/" + family.name
    for face in (try? ns.list(dir)) ?? [] where ends(face.name, ".ttf") || ends(face.name, ".otf") {
      if var f = try? ns.open(dir + "/" + face.name), let bytes = try? f.readAll(), let font = try? Font(bytes) {
        out.append(font)
      }
    }
  }
  return out
}

/// The CPU renderer's frame of the kit frame at `scale`, and the painter that drew it.
func kitFrame(_ theme: Theme, _ fonts: Fonts, scale: Float) -> (painter: Painter, canvas: Canvas) {
  var p = Painter(theme: theme, fonts: fonts, scale: scale, cache: GlyphCache(coverageSize: 2048, fieldSize: 256))
  KitFrame.draw(&p)
  var canvas = Canvas(width: Int(KitFrame.width * scale + 0.5), height: Int(KitFrame.height * scale + 0.5), color: 0)
  p.render(into: &canvas)
  return (p, canvas)
}

func uiGPUChecks(_ ns: Namespace) {
  guard let gpu = try? Loinnir.headless() else {
    check(false, "UIGPU: a GPU to draw on")
    return
  }
  let native = gpu.gpu.backend.utf8.elementsEqual("mali".utf8)
  note("compose-test: UIGPU draws on \(gpu.gpu.backend)")
  guard let ui = try? UIGPURenderer(gpu) else {
    check(false, "UIGPU: a renderer")
    return
  }
  let candidates = installedFonts(ns)
  check(!candidates.isEmpty, "UIGPU: the faces are in /lib/fonts (\(candidates.count))")
  guard !candidates.isEmpty else { return }

  var drawn = 0
  for name in ["platinum-indigo", "neon-tab"] {
    let theme: Theme
    do {
      theme = try Theme.resolve(ThemeStack(theme: name)) { n in
        guard var f = try? ns.open("/lib/theme/" + n) else { return nil }
        return try? f.readAll()
      }
    } catch {
      check(false, "UIGPU: \(name) resolves")
      continue
    }
    let fonts = Fonts(theme: theme, from: candidates)
    for scale: Float in [1, 2] {
      let label = "\(name) at \(Int(scale * 100))%"
      let (painter, canvas) = kitFrame(theme, fonts, scale: scale)
      let width = canvas.width, height = canvas.height
      let background = theme.color("chrome") & 0xFF_FFFF
      guard let target = try? gpu.texture(.bgra8srgb, width: Int32(width), height: Int32(height), renderTarget: true,
                                          sampled: false),
        let back = try? gpu.alloc(.readback, bytes: width * height * 4)
      else {
        check(false, "UIGPU: \(label): a target of \(width) x \(height)")
        continue
      }
      var times: [Int64] = []
      var failure = ""
      for frame in 0..<6 {
        let start = Clock.monotonic()
        do throws(LoinnirError) {
          let value = try ui.draw(painter, width: width, height: height, background: background, to: .texture(target))
          try gpu.wait(value)
          times.append(Clock.monotonic() - start)
          if frame == 0 {
            var cmd = try gpu.commands()
            cmd.copy(target, to: back)
            try gpu.wait(try gpu.submit(cmd))
          }
        } catch {
          failure = describe(error)
          break
        }
      }
      guard failure.isEmpty else {
        check(false, "UIGPU: \(label): drawn on the GPU (\(failure))")
        gpu.free(target)
        gpu.free(back)
        continue
      }
      drawn += 1
      let from = unsafe UnsafePointer<UInt32>(back.pointer!.assumingMemoryBound(to: UInt32.self))
      var most = 0, beyondOne = 0, beyondThree = 0, at = 0
      var samples = ""
      for k in 0..<width * height {
        let a = unsafe from[k] & 0xFF_FFFF, b = canvas.pixels[k] & 0xFF_FFFF
        var worst = 0
        for shift in [UInt32(0), 8, 16] {
          let d = Int(a >> shift & 0xFF) - Int(b >> shift & 0xFF)
          worst = max(worst, d < 0 ? -d : d)
        }
        if worst > 1 { beyondOne += 1 }
        if worst > 3 {
          beyondThree += 1
          if beyondThree <= 8 { samples += " (\(k % width), \(k / width): \(unsafe from[k] & 0xFF_FFFF) against \(canvas.pixels[k] & 0xFF_FFFF))" }
        }
        if worst > most {
          most = worst
          at = k
        }
      }
      note("compose-test: UIGPU: \(label): the GPU's frame differs from the CPU's by at most \(most) steps (at "
        + "\(at % width), \(at / width): \(unsafe from[at] & 0xFF_FFFF) against \(canvas.pixels[at] & 0xFF_FFFF)), "
        + "\(beyondOne) pixels by more than 1, \(beyondThree) by more than 3 of \(width * height)")
      if beyondThree > 0 {
        note("compose-test: UIGPU: \(label): the first pixels past 3:\(samples)")
        // What the list draws over the worst of them: kind, rectangle, colours.
        var shown = 0
        for (n, q) in painter.list.quads.enumerated()
        where Int(q.x) <= at % width && Int(q.x + q.width) >= at % width && Int(q.y) <= at / width
          && Int(q.y + q.height) >= at / width && shown < 12
        {
          shown += 1
          note("compose-test: UIGPU: \(label): quad \(n) of \(painter.list.quads.count): kind \(q.kind) at \(Int(q.x)), "
            + "\(Int(q.y)) \(Int(q.width)) x \(Int(q.height)) fill \(q.fill) stroke \(q.stroke) border \(q.border)")
        }
      }
      if native {
        check(beyondThree == 0, "UIGPU: \(label): the GPU's frame matches the CPU's within 3 steps (\(beyondThree) pixels do not)")
      } else {
        check(beyondThree * 50 <= width * height, "UIGPU: \(label): the GPU's frame is the CPU's but for the host GPU's rounding "
          + "(\(beyondThree) pixels past 3 steps of \(width * height))")
      }
      // Text drawn: some pixel of the frame is neither the window's colour nor the CPU's, if the GPU drew nothing.
      var inked = 0
      for k in 0..<width * height where unsafe from[k] & 0xFF_FFFF != background { inked += 1 }
      check(inked * 4 > width * height / 10, "UIGPU: \(label): the frame has its controls drawn (\(inked) pixels of the window's colour)")
      times.sort()
      // The same frame on the CPU, the whole of it into a canvas (Kit draws only what changed, but the first frame and a
      // theme's change draw it all).
      var cpu: [Int64] = []
      for _ in 0..<5 {
        var whole = Canvas(width: width, height: height, color: 0)
        let began = Clock.monotonic()
        painter.render(into: &whole)
        cpu.append(Clock.monotonic() - began)
      }
      cpu.sort()
      note("compose-test: UIGPU: \(label): the frame, \(painter.list.quads.count) quads (\(ui.lastInstances) instances), "
        + "takes \(times[times.count / 2]) ns on the GPU, submit to done, and \(cpu[cpu.count / 2]) ns on the CPU; "
        + "\(ui.uploads) atlas uploads so far")

      // The frame the GPU refuses is drawn on the CPU, the CPU renderer's own: a frame past the renderer's bound.
      if name.utf8.elementsEqual("platinum-indigo".utf8) && scale == 1 {
        let kept = ui.maxInstances
        ui.maxInstances = 16
        var refused = false
        do throws(LoinnirError) {
          _ = try ui.draw(painter, width: width, height: height, background: background, to: .texture(target))
        } catch { refused = true }
        ui.maxInstances = kept
        check(refused, "UIGPU: a frame past the renderer's bound on instances is refused")
        // Kit draws it on the CPU then (KitPlatform); the CPU's frame is the reference again.
        var again = Canvas(width: width, height: height, color: 0)
        painter.render(into: &again)
        check(again.pixels == canvas.pixels, "UIGPU: the frame the GPU refused is drawn on the CPU, as it was")
        // And the GPU draws on, the next frame it is given.
        if let value = try? ui.draw(painter, width: width, height: height, background: background, to: .texture(target)) {
          check((try? gpu.wait(value)) != nil, "UIGPU: the GPU draws the frame after a refused one")
        } else {
          check(false, "UIGPU: the GPU draws the frame after a refused one")
        }
      }
      gpu.free(target)
      gpu.free(back)
    }
  }
  check(drawn > 0, "UIGPU: a frame was drawn on the GPU")
}

/// A Loinnir error in words (Embedded Swift prints no enums).
func describe(_ e: LoinnirError) -> String {
  switch e {
  case .vulkan(.noLoader): return "no Vulkan loader"
  case .vulkan(.missing(let name)): return "no " + name
  case .vulkan(.failed(let call, let result)): return call + " failed: \(result.rawValue)"
  case .window(let why): return "the window: " + why
  case .unsupported(let why): return why
  }
}
