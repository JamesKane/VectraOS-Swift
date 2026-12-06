// SPDX-License-Identifier: BSD-3-Clause

// Radharc's GPU renderer (D121, after todhchai's): the scene's display list
// drawn by Loinnir, the CPU renderer's twin (services/radharc/lib's
// `render`). One instanced quad a step (shaders/compose.*): fills; windows'
// images, each the client's own pages sampled where they lie where the device
// imports them (Mali's), else a texture uploaded when its window presents; titles' glyphs
// from a font atlas; the cursor and the prompt's seal from their own
// textures; the dimming beneath the prompt. The target is sRGB, so the
// hardware blends in linear light, as Light does (D110); on Mali's it is the
// fixed-function blender's sRGB mode. The frame is drawn whole, copied into a
// host-visible buffer, and its damage copied from there into Radharc's
// shadow, which the outputs are copied from as before (the one way a frame
// reaches the display, on the CPU's path too), so `pixel` reads what is
// shown. v0 waits for the GPU each frame.

import Console
import GPUClient
import GPUCore
import Loinnir
import Node
import Radharc
import Sys

/// The handle of the right to the compositor's GPU priority, kept for the contexts' opening to duplicate (a handle given to
/// the driver is gone from this process).
public final class PriorityRightHolder: @unchecked Sendable {
  public let handle: Handle
  public init(_ handle: consuming Handle) { self.handle = handle }
  /// A new handle to the same resource, with the rights to be transferred and inspected.
  public func fresh() -> Handle? { try? handle.duplicate([.transfer, .inspect]) }
}

public final class GPURenderer {
  let gpu: Loinnir
  let pipeline: Pipeline
  public let width: Int, height: Int
  /// The frame's targets: one, copied out of for the CPU; or, for a display that shows them as they are (`direct`), two,
  /// drawn into in turn and shown, which nothing on the CPU reads or copies.
  var targets: [Texture]
  /// Targets handed over by `capture` (D210), kept for the GPU's memory to outlive the holders' mappings, and the one
  /// that is still on the glass, for `pixel`.
  var held: [Texture] = []
  var frontHeld: Texture?
  public let direct: Bool
  var front = 0
  /// The memory the CPU reads a frame from, where it does (the CPU renderer's shadow, `pixel`, the tests).
  let readback: GPUAllocation
  let atlas: Texture
  var cursor: Texture
  var cursorColors: (UInt32, UInt32) = (0, 0)
  /// The size the cursor's texture was drawn at (D203).
  var cursorCell = 0
  let seal: Texture
  var quads: GPUAllocation
  var capacity: Int
  /// Windows' images on the GPU: the texture, its upload buffer (nil: the client's own pages, imported), the window's
  /// presents when it was uploaded, and which pages it is of (`Pixels.source`).
  var images: [(window: UInt32, image: UInt32, texture: Texture, staging: GPUAllocation?, presents: UInt64, source: UInt64)] = []
  /// The images whose pages the device would not import: uploaded instead, and not tried again.
  var importRefused: [UInt64] = []
  /// Presents of windows' images sampled where they lie, with nothing uploaded.
  public private(set) var imported = 0
  public private(set) var frames = 0
  /// The last frame's GPU time, submit to done (ns), the copy into host-visible memory included; and where it went:
  /// the uploads and the draw, the copy of the frame into the buffer the CPU reads, and (not in `lastFrame`) the CPU's
  /// copy of the damage from that buffer into the shadow.
  public private(set) var lastFrame: Int64 = 0
  /// The GPU time of each of the last 120 frames, newest last (ns): the compositor's budget, `status`'s median and most.
  public private(set) var recent: [Int64] = []
  /// The priority the GPU's queue runs at (D198) and, when it isn't the one asked for, why: `status` says both.
  public private(set) var priority = GPUPriority.medium
  public private(set) var priorityRefusal: String?
  public private(set) var lastDraw: Int64 = 0
  public private(set) var lastReadback: Int64 = 0
  public private(set) var lastShadowCopy: Int64 = 0
  /// Why the last frame the GPU couldn't draw failed.
  public private(set) var failure: String?
  /// The driver under it: "vulkan" (Venus, or a host's) or "mali".
  public var backend: String { gpu.gpu.backend }

  static let quadBytes = 48, headerBytes = 16
  /// The font atlas: printable ASCII, 8x16 each, in a row.
  static let first: UInt32 = 0x20, glyphs = 95

  /// Gives the GPU driver the right to the compositor's priority (D198) for every context this process opens from now on:
  /// a handle to a system resource of the GPU priority range, which the program holds by its manifest's `gpupriority`. The
  /// driver checks it with the kernel; a process without one composes at medium.
  public static func offerPriorityRight(_ holder: PriorityRightHolder) {
    CSFContext.priorityRight = { holder.fresh() }
  }

  /// A renderer for a screen of `width` by `height` on the first GPU in
  /// /dev, whichever driver it has (Venus's Vulkan, or a native one's), or nil (then the CPU renders).
  public static func open(_ ns: Namespace, width: Int, height: Int, direct: Bool = false) -> GPURenderer? {
    if GPUClient.GPUContext.namespace == nil { GPUClient.GPUContext.namespace = ns }
    return try? GPURenderer(width: width, height: height, direct: direct)
  }

  /// With `direct`, two targets a display shows as they are (see `exportTarget`), if the driver makes them; else one.
  public init(width: Int, height: Int, direct: Bool = false) throws(LoinnirError) {
    gpu = try Loinnir.headless()
    // The compositor's queue runs ahead of applications' (D198): realtime, a right this process holds by its manifest's
    // `gpupriority`. Without it the desk is composed at medium, as before.
    do throws(GPUError) {
      try gpu.gpu.core.requestPriority(.realtime)
      priority = .realtime
    } catch {
      priorityRefusal = "\(error)"
    }
    self.width = width
    self.height = height
    pipeline = try gpu.pipeline(vertex: RadharcShaders.composeVert, fragment: RadharcShaders.composeFrag,
                                target: .bgra8srgb)
    // The target is drawn into and copied out of: no shader reads it, so it takes no heap slot.
    var made: [Texture] = []
    for _ in 0..<(direct ? 2 : 1) {
      made.append(try gpu.texture(.bgra8srgb, width: Int32(width), height: Int32(height), renderTarget: true,
                                  sampled: false, scanout: direct))
    }
    targets = made
    self.direct = direct
    readback = try gpu.alloc(.readback, bytes: width * height * 4)
    capacity = 1024
    quads = try gpu.alloc(.upload, bytes: Self.headerBytes + capacity * Self.quadBytes)

    // The font atlas, from the console's font (an r8 coverage texture).
    let font = Font.spleen8x16
    let atlasWidth = Self.glyphs * 8
    atlas = try gpu.texture(.r8, width: Int32(atlasWidth), height: 16)
    let atlasPixels = try gpu.alloc(.upload, bytes: atlasWidth * 16)
    let ap = unsafe atlasPixels.pointer!.assumingMemoryBound(to: UInt8.self)
    for i in 0..<Self.glyphs {
      guard let g = font.glyph(Self.first + UInt32(i)) else { continue }
      for row in 0..<16 {
        let bits = UInt8(truncatingIfNeeded: font.row(g, row) >> 24)
        for x in 0..<8 { unsafe ap[row * atlasWidth + i * 8 + x] = bits & (0x80 >> UInt8(x)) != 0 ? 255 : 0 }
      }
    }
    // The prompt's seal: its own colours, clear where it has none.
    let r = Scene.sealRadius, side = 2 * r + 1
    seal = try gpu.texture(.bgra8, width: Int32(side), height: Int32(side))
    let sealPixels = try gpu.alloc(.upload, bytes: side * side * 4)
    let sp = unsafe sealPixels.pointer!.assumingMemoryBound(to: UInt32.self)
    for y in 0..<side {
      for x in 0..<side { unsafe sp[y * side + x] = Scene.sealPixel(x - r, y - r).map { 0xFF00_0000 | $0 } ?? 0 }
    }
    let shape = Scene.cursorTexture
    cursor = try gpu.texture(.bgra8, width: Int32(shape.width), height: Int32(shape.height))
    var cmd = try gpu.commands()
    cmd.copy(atlasPixels, to: atlas)
    cmd.copy(sealPixels, to: seal)
    try gpu.wait(try gpu.submit(cmd))
    gpu.free(atlasPixels)
    gpu.free(sealPixels)
  }

  /// Uploads freed once the frame that copies them is done.
  var spent: [GPUAllocation] = []

  /// The cursor in the theme's colours, drawn again when they change.
  func cursorTexture(_ scene: Scene, _ cmd: inout CommandList) throws(LoinnirError) {
    let colors = (scene.decorations.cursorOutline, scene.decorations.cursorFill)
    guard colors != cursorColors || scene.cursorCell != cursorCell else { return }
    cursorColors = colors
    cursorCell = scene.cursorCell
    let shape = Scene.cursorTexture, sheet = scene.cursorSheet
    let pixels = try gpu.alloc(.upload, bytes: shape.width * shape.height * 4)
    let cp = unsafe pixels.pointer!.assumingMemoryBound(to: UInt32.self)
    for i in 0..<shape.width * shape.height {
      unsafe cp[i] = sheet[i] == 0 ? 0 : 0xFF00_0000 | (sheet[i] == 1 ? colors.0 : colors.1)
    }
    cmd.copy(pixels, to: cursor)
    spent.append(pixels)
  }

  /// A window image's texture: the client's own pages where the device can sample them where they lie, else a copy uploaded
  /// if its window has presented since.
  ///
  /// A client that draws on the GPU (Loinnir's window, a Vulkan swapchain) gives pages the GPU wrote, and `Pixels.vmo` is
  /// their VMO. Where this renderer's device imports it (`importTexture`, `DeviceFeatures.importHandle`: Mali's), the texture
  /// is that image and nothing is uploaded, the client's acquire counter having said it is drawn; the CPU's caches are
  /// cleaned over it when its window presents, for a client that drew it with the CPU in memory it maps cached. Under Venus
  /// there is no import, and where the device refuses one (rows its texture unit can't read, as a CPU client's may be) the pixels
  /// are uploaded from the mapping, here.
  func texture(_ scene: Scene, window: UInt32, image: UInt32, _ cmd: inout CommandList) throws(LoinnirError) -> Texture? {
    guard let w = scene.window(window), let pixels = scene.pixels(window: window, image: image) else { return nil }
    var i = images.firstIndex { $0.window == window && $0.image == image }
    if let k = i, images[k].texture.width != Int32(pixels.width) || images[k].texture.height != Int32(pixels.height)
      || images[k].source != pixels.source
    {
      gpu.free(images[k].texture)
      if let s = images[k].staging { gpu.free(s) }
      images.remove(at: k)
      i = nil
    }
    if i == nil {
      if pixels.vmo != 0, !importRefused.contains(pixels.source),
        let t = try? gpu.importTexture(pixels.vmo, format: .bgra8, width: Int32(pixels.width), height: Int32(pixels.height),
                                       stride: Int32(pixels.stride))
      {
        images.append((window, image, t, nil, UInt64.max, pixels.source))
      } else {
        if pixels.vmo != 0 { importRefused.append(pixels.source) }
        let t = try gpu.texture(.bgra8, width: Int32(pixels.width), height: Int32(pixels.height))
        let s = try gpu.alloc(.upload, bytes: pixels.width * pixels.height * 4)
        images.append((window, image, t, s, UInt64.max, pixels.source))
      }
      i = images.count - 1
    }
    guard let k = i else { return nil }
    // A client's image is taken again when its window has presented since; the frame's chrome only when it is a new frame
    // (new pixels, so a new entry above). Uploading the chrome every frame put a copy before every pass, which on Mali, with
    // a client's context beside this one, took a 1080p frame from 0.6 ms to 17.5 ms.
    let taken: UInt64? = images[k].presents == UInt64.max ? nil : images[k].presents
    if Scene.needsUpload(image: image, takenAt: taken, presents: w.presents) {
      if let staging = images[k].staging {
        let into = unsafe staging.pointer!
        for y in 0..<pixels.height { unsafe pixels.copyRow(y, into: into + y * pixels.width * 4) }
        cmd.copy(staging, to: images[k].texture)
      } else {
        let vmo = Handle(raw: pixels.vmo)  // borrowed: the ImageState keeps it
        try? VMO.cacheClean(vmo, offset: 0, length: pixels.stride * pixels.height * 4)
        _ = vmo.release()
        imported += 1
      }
      images[k].presents = w.presents
    }
    return images[k].texture
  }

  /// The frame's display list, kept between frames for its capacity, and
  /// its images' heap indices.
  var list = DrawList()
  var heap: [UInt32] = []

  /// Draws the scene whole into `target` and waits for the GPU (`lastDraw`): the uploads of what changed, then one pass
  /// that ends with the GPU's caches cleaned, so the pixels are in memory a display reads.
  func draw(_ scene: Scene, to target: Texture) throws(LoinnirError) {
      scene.displayList(Rect(x: 0, y: 0, width: width, height: height), into: &list)
      var cmd = try gpu.commands()
      try cursorTexture(scene, &cmd)
      // Images gone from the scene go.
      images.removeAll { r in
        let gone = scene.pixels(window: r.window, image: r.image)?.source != r.source
        if gone {
          gpu.free(r.texture)
          if let s = r.staging { gpu.free(s) }
        }
        return gone
      }
      // The list's images, as heap indices (uploaded if they've changed).
      heap.removeAll(keepingCapacity: true)
      for ref in list.images { heap.append(try texture(scene, window: ref.window, image: ref.image, &cmd)?.index ?? 0) }
      // The quads, into the instance buffer, behind one header, drawn by one draw.
      let per = max(list.quads.count, 1)
      let runs = max((list.quads.count + per - 1) / per, 1)
      let stride = Self.headerBytes + per * Self.quadBytes
      if list.quads.count > capacity || quads.size < runs * stride {
        while capacity < list.quads.count { capacity *= 2 }
        gpu.free(quads)
        quads = try gpu.alloc(.upload, bytes: max(Self.headerBytes + capacity * Self.quadBytes, runs * stride))
      }
      let base = unsafe quads.pointer!
      for run in 0..<runs {
        unsafe base.storeBytes(of: Float(width), toByteOffset: run * stride, as: Float.self)
        unsafe base.storeBytes(of: Float(height), toByteOffset: run * stride + 4, as: Float.self)
      }
      let last = Self.first + UInt32(Self.glyphs)
      for k in list.quads.indices {
        var q = list.quads[k]
        switch q.kind {
        case Quad.image: q.texture = heap[Int(q.texture)]
        case Quad.glyph:
          let index = q.texture >= Self.first && q.texture < last ? q.texture - Self.first : 0x3F - Self.first
          q.sx += Int32(index) * 8
          q.texture = atlas.index
        case Quad.cursor: q.texture = cursor.index
        case Quad.seal:
          q.sx += Int32(Scene.sealRadius)
          q.sy += Int32(Scene.sealRadius)
          q.texture = seal.index
        default: break
        }
        unsafe (base + (k / per) * stride + Self.headerBytes + (k % per) * Self.quadBytes)
          .storeBytes(of: q, as: Quad.self)
      }
      let count = UInt32(list.quads.count)
      // Cleared first (a tiler needs to know before the pass begins; the desk's fill covers it all anyway).
      cmd.render(to: .texture(target), clear: (0, 0, 0, 1)) { r in
        for run in 0..<runs {
          r.draw(pipeline, root: quads.address + UInt64(run * stride), vertices: 6,
                 instances: UInt32(min(per, Int(count) - run * per)))
        }
      }
      let submitted = Clock.monotonic()
      try gpu.wait(try gpu.submit(cmd))
      lastDraw = Clock.monotonic() - submitted
      for a in spent { gpu.free(a) }
      spent = []
  }

  func note(_ frame: Int64) {
    if recent.count == 120 { recent.removeFirst() }
    recent.append(frame)
    // A reported budget (no limit: a time is measured, not judged) every 240 frames, for the board's runs with an application
    // running (docs/boards/orangepi-6-plus/vk.md): the median and the most of the last 120, and the queue's priority.
    if frames % 240 == 239 {
      let t = composeTimes
      print("budget name=radharc.gpu_compose_median value=\(t.median / 1000) unit=us priority=\(priorityName)")
      print("budget name=radharc.gpu_compose_most value=\(t.most / 1000) unit=us priority=\(priorityName)")
    }
  }

  /// The queue's priority by name (Embedded Swift can't print an enum).
  public var priorityName: String {
    switch priority {
    case .low: "low"
    case .medium: "medium"
    case .high: "high"
    case .realtime: "realtime"
    }
  }

  /// The median and the most of the last frames' GPU time (ns), and how many there were.
  public var composeTimes: (median: Int64, most: Int64, count: Int) {
    let sorted = recent.sorted()
    return (sorted.isEmpty ? 0 : sorted[sorted.count / 2], sorted.last ?? 0, sorted.count)
  }

  /// Draws the scene whole and copies `damage` of it into `shadow`
  /// (0x00RRGGBB, `width` a row), the CPU's copy; false if the GPU failed (then the CPU
  /// draws).
  public func render(_ scene: Scene, damage: Rect, into shadow: UnsafeMutablePointer<UInt32>) -> Bool {
    do throws(LoinnirError) {
      try draw(scene, to: targets[0])
      front = 0
      lastReadback = 0
      lastShadowCopy = 0
      try unsafe readFront(damage, into: shadow)
      lastFrame = lastDraw + lastReadback
      note(lastFrame)
      frames += 1
      return true
    } catch {
      failure = describe(error)
      return false
    }
  }

  /// Draws the scene whole into the target not shown, for a display that shows the targets as they are, and gives its
  /// index: nothing is copied, nothing on the CPU reads a pixel. Nil if the GPU failed.
  public func renderDirect(_ scene: Scene) -> Int? {
    guard direct else { return nil }
    let into = 1 - front
    do throws(LoinnirError) {
      try draw(scene, to: targets[into])
      front = into
      frontHeld = nil
      lastFrame = lastDraw
      note(lastFrame)
      lastReadback = 0
      lastShadowCopy = 0
      frames += 1
      return into
    } catch {
      failure = describe(error)
      return nil
    }
  }

  /// A new handle to target `i`'s VMO, for the display to attach: nil where the driver can't share it as it is (the
  /// rows are not `width * 4` bytes), or this renderer is not `direct`.
  public func exportTarget(_ i: Int) -> Handle? {
    guard direct, i >= 0, i < targets.count else { return nil }
    return gpu.exportVMO(targets[i])
  }

  /// The most targets `capture` may have taken out of the rotation: their memory is the GPU's for the process's life.
  public static let mostHeld = 16

  /// Takes target `i`, which the display shows, out of the rotation (D210): a new target is made, `attach` gives it to
  /// the display, and only if that succeeds does it take the old one's place. Gives a handle to the old target's VMO,
  /// read and map only. Nil, nothing changed, if it can't.
  public func replaceTarget(_ i: Int, attach: (consuming Handle) -> Bool) -> Handle? {
    guard direct, i >= 0, i < targets.count, held.count < Self.mostHeld, let given = gpu.exportVMO(targets[i]),
      let fresh = try? gpu.texture(.bgra8srgb, width: Int32(width), height: Int32(height), renderTarget: true,
                                   sampled: false, scanout: true),
      let export = gpu.exportVMO(fresh), attach(export)
    else { return nil }
    held.append(targets[i])
    if i == front { frontHeld = targets[i] }
    targets[i] = fresh
    return given
  }

  /// Another handle to the target last taken out, for a second request before the next frame.
  public func exportHeld() -> Handle? { held.last.flatMap { gpu.exportVMO($0) } }

  /// The frame last drawn, copied by the GPU into the memory the CPU reads (`lastReadback`) and from there, `damage` of
  /// it, into `shadow` (`lastShadowCopy`): on the CPU renderer's path, and when something wants a pixel of a frame that
  /// is shown as it is.
  public func readFront(_ damage: Rect, into shadow: UnsafeMutablePointer<UInt32>) throws(LoinnirError) {
    let start = Clock.monotonic()
    var back = try gpu.commands()
    back.copy(frontHeld ?? targets[front], to: readback)
    try gpu.wait(try gpu.submit(back))
    let read = Clock.monotonic()
    lastReadback = read - start
    // The damage, from the GPU's frame (B, G, R, A bytes: the 0xAARRGGBB word) into the shadow, alpha dropped.
    let from = unsafe UnsafePointer<UInt32>(readback.pointer!.assumingMemoryBound(to: UInt32.self))
    for y in damage.y..<damage.maxY {
      for x in damage.x..<damage.maxX { unsafe shadow[y * width + x] = from[y * width + x] & 0xFF_FFFF }
    }
    lastShadowCopy = Clock.monotonic() - read
  }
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
