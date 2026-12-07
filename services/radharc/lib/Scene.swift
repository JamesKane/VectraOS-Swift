// SPDX-License-Identifier: BSD-3-Clause

// Radharc's scene (desktop.md §1, §2; M4c): the windows, their stacking,
// focus and decorations, the pointer's effects on them, and composing a
// damaged region into a 32-bit buffer. Pure: the service gives it images
// (each a client's pixels in shared memory) and a target (the shadow of
// the framebuffer); tests give it arrays.
//
// Window management, decided: a press selects (focus at once) and the
// window rises on release without a drag, so an item can be dragged out
// of a window behind another; the neon tab moves a window; the corner
// grip resizes it, the client asked with a new configure and its old
// buffer shown, never stretched, until it draws for the new size; a moved
// window snaps to the screen's edges within 12 pixels.
//
// Spatial windows (M6j): a window may place itself, and then hears where
// the user moves it; a desktop window (Tracker's) is undecorated, the
// screen's size, and stays beneath every other window.
//
// Views (M6j, view tokens): a view is a window shown only inside another
// window's content, at an area its host gives, clipped to the host;
// drawn just after the host's own layers, it moves with its host and the
// pointer over it is the view's. Keys stay with the focused window.
//
// Colour (D110): pixels are sRGB. An image with alpha, premultiplied or
// straight, is blended over what's beneath it in linear light (Light); an
// opaque one is copied, as fills and the decorations are.
//
// The trusted prompt (D111, Prompt.swift): while a question is up it is
// drawn over every window, the rest of the screen dimmed, and the
// pointer only moves the cursor and works the prompt.

import PixelKernels

/// A rectangle in screen (or window) pixels.
public struct Rect: Equatable, Sendable {
  public var x: Int
  public var y: Int
  public var width: Int
  public var height: Int
  public init(x: Int, y: Int, width: Int, height: Int) {
    self.x = x
    self.y = y
    self.width = width
    self.height = height
  }
  public var isEmpty: Bool { width <= 0 || height <= 0 }
  public var maxX: Int { x + width }
  public var maxY: Int { y + height }
  public func contains(_ px: Int, _ py: Int) -> Bool { px >= x && px < maxX && py >= y && py < maxY }
  public func intersection(_ o: Rect) -> Rect {
    let x0 = max(x, o.x), y0 = max(y, o.y), x1 = min(maxX, o.maxX), y1 = min(maxY, o.maxY)
    return Rect(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0))
  }
  public func union(_ o: Rect) -> Rect {
    if isEmpty { return o }
    if o.isEmpty { return self }
    let x0 = min(x, o.x), y0 = min(y, o.y)
    return Rect(x: x0, y: y0, width: max(maxX, o.maxX) - x0, height: max(maxY, o.maxY) - y0)
  }
  /// What of it lies outside `hole`: at most four rectangles (the rows
  /// above and below it, then its sides), each given to `body`.
  public func pieces(outside hole: Rect, _ body: (Rect) -> Void) {
    let h = hole.intersection(self)
    guard !h.isEmpty else {
      if !isEmpty { body(self) }
      return
    }
    for p in [Rect(x: x, y: y, width: width, height: h.y - y),
              Rect(x: x, y: h.maxY, width: width, height: maxY - h.maxY),
              Rect(x: x, y: h.y, width: h.x - x, height: h.height),
              Rect(x: h.maxX, y: h.y, width: maxX - h.maxX, height: h.height)] where !p.isEmpty {
      body(p)
    }
  }
}

/// Pixels a client shares: 32-bit 0x00RRGGBB words, `stride` a row, or
/// 0xAARRGGBB with alpha.
@safe public struct Pixels: @unchecked Sendable {
  let base: UInt
  public let width: Int
  public let height: Int
  public let stride: Int
  /// What the top byte is: nothing, or alpha (premultiplied or straight).
  public var alpha = RadharcIPC.PixelAlpha.opaque
  /// The VMO the pixels are mapped from, a handle the image's owner keeps (Radharc's `ImageState`), for a renderer that
  /// samples the image where it lies (`importTexture`); 0 for none.
  public var vmo: UInt32 = 0
  /// Which pages they are: a number new for each image added, so a renderer that keeps an import knows an image added
  /// again under the same id (whose handle may have the same value) for another.
  public var source: UInt64 = 0
  public init(unsafe base: UnsafeRawPointer, width: Int, height: Int, stride: Int) {
    self.base = UInt(bitPattern: base)
    self.width = width
    self.height = height
    self.stride = stride
  }
  /// Row `y`, `width` pixels, into `target` (packed).
  public func copyRow(_ y: Int, into target: UnsafeMutableRawPointer) {
    unsafe target.copyMemory(from: UnsafeRawPointer(bitPattern: base)! + y * stride * 4, byteCount: width * 4)
  }
  func pixel(_ x: Int, _ y: Int) -> UInt32 {
    unsafe UnsafeRawPointer(bitPattern: base)!.load(fromByteOffset: (y * stride + x) * 4, as: UInt32.self)
  }
  /// The pixel at (x, y), and those after it in its row.
  func span(_ x: Int, _ y: Int) -> UnsafePointer<UInt32> {
    unsafe UnsafePointer<UInt32>(bitPattern: base)! + (y * stride + x)
  }
}

/// One of a window's layers: an image's pixels, or a solid color, at a
/// place in the window's content.
public struct Layer: Equatable, Sendable {
  public var image: UInt32  // 0: solid
  public var color: UInt32
  public var rect: Rect
  public init(image: UInt32, color: UInt32 = 0, rect: Rect) {
    self.image = image
    self.color = color
    self.rect = rect
  }
}

/// Which edges of a window a resize moves.
public struct Edges: Equatable, Sendable {
  var bits: UInt8 = 0
  public static let left = Edges(bits: 1), right = Edges(bits: 2), top = Edges(bits: 4), bottom = Edges(bits: 8)
  init(bits: UInt8 = 0) { self.bits = bits }
  public func contains(_ e: Edges) -> Bool { bits & e.bits != 0 }
  mutating func insert(_ e: Edges) { bits |= e.bits }
  public var horizontal: Bool { bits & 3 != 0 }
  public var vertical: Bool { bits & 12 != 0 }
}

/// What a window says it allows (`setLimits`, since 13): flags, and the
/// smallest content it may be resized to.
public struct WindowLimits: Equatable, Sendable {
  public static let notResizable: UInt32 = 1, notZoomable: UInt32 = 2
  public var flags: UInt32
  public var minWidth: Int
  public var minHeight: Int
  public init(flags: UInt32 = 0, minWidth: Int = 0, minHeight: Int = 0) {
    self.flags = flags
    self.minWidth = minWidth
    self.minHeight = minHeight
  }
}

public final class SceneWindow {
  public let id: UInt32
  public var title: String
  /// The content's place on screen (decorations around it).
  public var content: Rect
  /// The size the client last drew for, and the configure it answered.
  public var drawn: (width: Int, height: Int) = (0, 0)
  public var configSeq: UInt64 = 0
  /// The size it has been asked to draw (a pending configure if it differs).
  public var asked: (width: Int, height: Int)
  /// Where a resize under way puts the content's top left: its own place until the press, then what dragging an edge on
  /// the left or top gives it.
  var askedAt = (x: 0, y: 0)
  public var layers: [Layer] = []
  public var images: [(id: UInt32, pixels: Pixels)] = []
  /// Its frame as the theme draws it (UICore's Chrome, Frames.swift): its
  /// geometry and pixels; nil, the scene's own plain one.
  public internal(set) var chrome: WindowChrome?
  /// Presents latched: a renderer that copies images (the GPU's) copies
  /// again when this moves.
  public var presents: UInt64 = 0
  /// Fullscreen (M5c): the content is the screen, with no decorations;
  /// where it was before.
  public var fullscreen = false
  var windowed: Rect?
  /// The desktop (M6j): beneath every other window, undecorated.
  public internal(set) var desktop = false
  /// It placed itself (M6j): it hears where it's moved.
  public internal(set) var placed = false
  /// A panel (M6j: Deskbar's): above every other window, undecorated.
  public internal(set) var panel = false
  /// The app it says it belongs to (Deskbar groups windows by it).
  public var app = ""
  /// Hidden (M6l: Be's minimized, Deskbar's Hide): not drawn, not hit,
  /// not focused, until shown or raised.
  public internal(set) var hidden = false
  /// Zoomed (M6l: the tab's zoom box): where it was before.
  var zoomedFrom: Rect?
  public var zoomed: Bool { zoomedFrom != nil }
  /// The service whose connection opened it, as the launcher named it
  /// (M6k k6a: Radharc serves each client its own tree): not the app's
  /// word.
  public var owner = ""
  /// A secure surface (M6k k6a: the keyring's prompt): left out of what
  /// assistive clients and captures get, its pixels black to them.
  public var secure = false
  /// A popup (M6m: a menu's own surface): its owner, and its place in the
  /// owner's content. Above every window, panels too; it follows its owner,
  /// shows when it shows, and goes with it; a press in it focuses the owner.
  public internal(set) var popupOf: UInt32?
  var popupAt = (x: 0, y: 0)
  /// The area a popup was given and has not yet presented for: it moves
  /// there with its first present of that size.
  var popupNext: (x: Int, y: Int, width: Int, height: Int)?
  /// No border or tab: fullscreen, the desktop, a panel, or a popup.
  public var undecorated: Bool { fullscreen || desktop || panel || popupOf != nil }
  /// A view (M6j): shown only where a window embeds it.
  public internal(set) var isView = false
  /// Where it's embedded: its host, the host's id for it, and its area in
  /// the host's content.
  public internal(set) var embedding: (host: UInt32, id: UInt32, area: Rect)?
  /// Its clock (D114, `showClock`): where in its content, and whether in
  /// 24 hours; the face drawn for the time shown (nil: the scene's glyphs).
  public internal(set) var clock: (area: Rect, hours24: Bool)?
  public internal(set) var clockFace: ClockFace?
  /// The frame-rate meter's lines (Meter.swift), drawn in its content's corner; none: no meter.
  public internal(set) var meter: [String] = []
  /// Its workspace (D116), from 1; 0 for every one (the desktop, panels,
  /// views and popups, which follow their owner).
  public internal(set) var workspace = 0
  /// On a workspace not shown: not drawn, not hit, not focused.
  public internal(set) var away = false
  /// Placed by its workspace's layout: its spatial frame (its content's),
  /// kept for when the workspace goes back to `space`.
  public internal(set) var spatial: Rect?
  public var tiled: Bool { spatial != nil }
  /// Shown: neither hidden nor away.
  public var shows: Bool { !hidden && !away }

  init(id: UInt32, title: String, content: Rect) {
    self.id = id
    self.title = title
    self.content = content
    asked = (content.width, content.height)
  }

  /// Content, border and the tab above (just the content, fullscreen).
  /// The frame's border and tab's height: the theme's, or the scene's.
  public var border: Int { chrome?.border ?? UIScale.device(Scene.border, scale) }
  public var tabHeight: Int { chrome?.tabHeight ?? UIScale.device(Scene.tabHeight, scale) }
  /// The UI scale it is at (D203), in 120ths: the output that holds most of it. Its frame, its configures' logical
  /// sizes and its popups are at it.
  public internal(set) var scale = UIScale.one
  public var frame: Rect {
    if undecorated { return content }
    return Rect(x: content.x - border, y: content.y - tabHeight - border,
         width: content.width + 2 * border, height: content.height + tabHeight + 2 * border)
  }
  public var tab: Rect {
    if undecorated { return Rect(x: 0, y: 0, width: 0, height: 0) }
    let w = min(chrome?.tabWidth ?? Scene.tabWidth(title, scale: scale), content.width + 2 * border)
    return Rect(x: content.x - border, y: content.y - tabHeight - border, width: w, height: tabHeight)
  }
  /// What the window covers: its frame less the space right of the tab.
  public var bounds: Rect { frame }
  /// What drawing it touches: its frame, and the theme's glow past it.
  public var painted: Rect {
    guard !undecorated, let m = chrome?.margin, m > 0 else { return frame }
    let f = frame
    return Rect(x: f.x - m, y: f.y - m, width: f.width + 2 * m, height: f.height + 2 * m)
  }
  /// Be's close box, at the tab's left, and zoom box, at its right.
  public var closeBox: Rect {
    let t = tab
    if !undecorated, let c = chrome { return Rect(x: t.x + c.closeBox.x, y: t.y + c.closeBox.y, width: c.closeBox.width, height: c.closeBox.height) }
    let box = UIScale.device(Scene.box, scale), th = UIScale.device(Scene.tabHeight, scale)
    guard !undecorated, t.width >= 2 * box + UIScale.device(12, scale) else { return Rect(x: 0, y: 0, width: 0, height: 0) }
    return Rect(x: t.x + UIScale.device(5, scale), y: t.y + (th - box) / 2, width: box, height: box)
  }
  public var zoomBox: Rect {
    let t = tab
    if !undecorated, let c = chrome { return Rect(x: t.x + c.zoomBox.x, y: t.y + c.zoomBox.y, width: c.zoomBox.width, height: c.zoomBox.height) }
    let box = UIScale.device(Scene.box, scale), th = UIScale.device(Scene.tabHeight, scale)
    guard !undecorated, t.width >= 2 * box + UIScale.device(12, scale) else { return Rect(x: 0, y: 0, width: 0, height: 0) }
    return Rect(x: t.maxX - UIScale.device(5, scale) - box, y: t.y + (th - box) / 2, width: box, height: box)
  }
  /// What the client said it allows (`setLimits`).
  public var limits = WindowLimits()
  public var resizable: Bool { limits.flags & WindowLimits.notResizable == 0 }
  public var zoomable: Bool { limits.flags & WindowLimits.notZoomable == 0 }
  /// The least its content may be, in device pixels: the system's and the client's (`limits`, logical).
  var minimum: (width: Int, height: Int) {
    (max(UIScale.device(Scene.minWidth, scale), UIScale.device(limits.minWidth, scale)), max(UIScale.device(Scene.minHeight, scale), UIScale.device(limits.minHeight, scale)))
  }
  /// The length of border at a corner that resizes: the theme's, or the scene's.
  var gripLength: Int { chrome?.grip ?? UIScale.device(Scene.gripLength, scale) }
  /// The border lies outside the content: the frame without its tab.
  var borderRect: Rect {
    Rect(x: content.x - border, y: content.y - border, width: content.width + 2 * border, height: content.height + 2 * border)
  }
  /// The edges of the window a press at (x, y) resizes, if it is on its
  /// border (never on its content, so its corner is the client's): an edge,
  /// or two at a corner, where the border within a grip's length of the
  /// corner moves both.
  public func resizeEdges(_ x: Int, _ y: Int) -> Edges? {
    guard !undecorated, resizable else { return nil }
    let b = borderRect
    guard b.contains(x, y), !content.contains(x, y) else { return nil }
    var e = Edges()
    if x < content.x { e.insert(.left) }
    if x >= content.maxX { e.insert(.right) }
    if y < content.y { e.insert(.top) }
    if y >= content.maxY { e.insert(.bottom) }
    let g = gripLength
    if e.contains(.left) || e.contains(.right) {
      if y < b.y + g { e.insert(.top) }
      if y >= b.maxY - g { e.insert(.bottom) }
    }
    if e.contains(.top) || e.contains(.bottom) {
      if x < b.x + g { e.insert(.left) }
      if x >= b.maxX - g { e.insert(.right) }
    }
    return e
  }
}

/// One step of composing (M5j's display list), in the layout the GPU's
/// renderer reads (shaders/compose.vert's `Quad`: vec4, ivec4, uvec4, 48
/// bytes), so that a list is one contiguous batch both renderers walk.
/// `rect` is already clipped. By kind: a fill of `color`; a rectangle of
/// an image (`texture` indexes the list's `images`, `sx`, `sy` the source
/// origin in it, `color` its alpha as `PixelAlpha`'s value); a glyph of a
/// title (`texture` its code point, `sx`, `sy` where the clipped rectangle
/// starts in its 8x16 cell); the cursor (`sx`, `sy` likewise in its
/// shape); the screen dimmed beneath the trusted prompt; the prompt's
/// seal (`sx`, `sy` where the rectangle starts from the seal's centre).
public struct Quad: Equatable, Sendable {
  public var x: Float, y: Float, width: Float, height: Float
  public var sx: Int32, sy: Int32
  public var texture: UInt32
  public var kind: UInt32
  public var color: UInt32
  var pad0: UInt32 = 0, pad1: UInt32 = 0, pad2: UInt32 = 0

  public static let fill: UInt32 = 0, image: UInt32 = 1, glyph: UInt32 = 2, cursor: UInt32 = 3, dim: UInt32 = 4
  public static let seal: UInt32 = 5

  public init(_ r: Rect, sx: Int = 0, sy: Int = 0, texture: UInt32 = 0, kind: UInt32, color: UInt32 = 0) {
    x = Float(r.x)
    y = Float(r.y)
    width = Float(r.width)
    height = Float(r.height)
    self.sx = Int32(sx)
    self.sy = Int32(sy)
    self.texture = texture
    self.kind = kind
    self.color = color
  }

  public var rect: Rect { Rect(x: Int(x), y: Int(y), width: Int(width), height: Int(height)) }
}

/// A frame's display list: its quads in draw order, and the window images
/// they draw (an image quad's `texture` is an index here). Kept and filled
/// again each frame (`displayList(_:into:)` empties it, keeping capacity).
public struct DrawList {
  public var quads: [Quad] = []
  public var images: [(window: UInt32, image: UInt32)] = []
  public init() {}
}

/// What the scene asks of the service after an event.
public enum SceneEffect: Equatable, Sendable {
  /// Tell window `id` its new size, under a new configure sequence.
  case configure(window: UInt32, width: Int, height: Int, seq: UInt64, focused: Bool)
  /// Focus moved to `id` (0: none): its keys go there, and both windows'
  /// focus is told.
  case focus(window: UInt32)
  /// Window `id`, which placed itself, moved: its content's top left.
  case moved(window: UInt32, x: Int, y: Int)
  /// The view window `host` embedded as `id` is gone.
  case viewGone(window: UInt32, id: UInt32)
  /// Ask window `id` to close (M6l: its close box, Deskbar's Close all):
  /// its client decides.
  case closeRequested(window: UInt32)
  /// A drag of `types` over window `id`'s content at (x, y), in it.
  case dragOver(window: UInt32, types: [String], x: Int, y: Int)
  /// The drag left window `id`, or ended over it without a drop.
  case dragLeft(window: UInt32)
  /// Dropped on window `id`: the types it accepted, at (x, y).
  case drop(window: UInt32, types: [String], x: Int, y: Int)
  /// The drag window `id` started ended, dropped or not.
  case dragEnded(window: UInt32, dropped: Bool)
  /// Tiled workspace `n` needs its layout asked again (D116).
  case arrange(workspace: Int)
}

/// An output of the desk: where it is, and its UI scale in 120ths (D203).
public struct SceneOutput: Equatable, Sendable {
  public var area: Rect
  public var scale: Int
  public init(area: Rect, scale: Int) {
    self.area = area
    self.scale = UIScale.clamp(scale)
  }
}

public final class Scene {
  /// The scene's own frame's lengths, in logical pixels: a window's frame is the theme's (`window.*`, at its scale),
  /// and these are what is drawn where it has none. Every one is multiplied by the window's scale (`UIScale.device`).
  public static let tabHeight = 24, border = 5, snap = 12
  /// The scene's own frame's length of border at a corner that resizes, and the
  /// smallest a window may be made.
  public static let gripLength = 22, minWidth = 64, minHeight = 32
  /// The longest between the two clicks of a double click, in nanoseconds: Haiku's default, as UICore's.
  public static let doubleClickTime: Int64 = 500_000_000
  /// The image id a window's frame is drawn from (clients' are nonzero).
  public static let chromeImage: UInt32 = 0
  /// The frames set on windows so far: each one's `source` (above any client image's).
  var chromesSet: UInt64 = 0
  /// The clock faces set so far, likewise (`1 << 62 | n`).
  var clockFacesSet: UInt64 = 0
  /// The image id its clock's face is drawn from (clients' are below it).
  public static let clockImage: UInt32 = .max
  /// The close and zoom boxes' size (M6l).
  public static let box = 10
  /// The title, and room for the close box before it and the zoom box
  /// after.
  public static func tabWidth(_ title: String, scale: Int = UIScale.one) -> Int {
    title.utf8.count * 8 * scaleCell(scale) + UIScale.device(24 + 2 * (box + 6), scale)
  }
  /// The 8 by 16 face's pixel, a whole number of device pixels, where the scene draws its own titles.
  static func scaleCell(_ scale: Int) -> Int { max(1, (scale + 59) / UIScale.one) }
  /// Where a tab's title starts: past its close box.
  public static let titleInset = 5 + box + 7

  public private(set) var width: Int
  public private(set) var height: Int
  /// The outputs, left to right, each with its scale; the desk is one at scale 1 until the service says (`setOutputs`).
  public private(set) var outputs: [SceneOutput]
  /// Bottom to top.
  public private(set) var windows: [SceneWindow] = []
  public private(set) var focused: UInt32 = 0
  public private(set) var pointer = (x: 0, y: 0)
  var nextID: UInt32 = 1
  var nextSeq: UInt64 = 1
  /// The workspaces (D116), workspace n at n - 1, and the one shown.
  public internal(set) var spaces: [Workspace] = Array(repeating: Workspace(), count: 4)
  public internal(set) var current = 1
  /// A press: on what, where, and whether it became a drag.
  var lastTabClick: (window: UInt32, time: Int64)?
  var press: (window: UInt32, part: Part, x: Int, y: Int, origin: Rect, dragged: Bool)?
  /// The region that needs composing again.
  public private(set) var damage = Rect(x: 0, y: 0, width: 0, height: 0)

  enum Part: Equatable { case tab, resize(Edges), content, close, zoom }

  public init(width: Int, height: Int) {
    self.width = width
    self.height = height
    outputs = [SceneOutput(area: Rect(x: 0, y: 0, width: width, height: height), scale: UIScale.one)]
    pointer = (width / 2, height / 2)
    damageAll()
  }

  // MARK: Scale (D203)

  /// The output holding most of `r`, or the nearest to its middle where it is off every one.
  func output(holding r: Rect) -> SceneOutput {
    var best = outputs[0], most = -1
    for o in outputs {
      let i = o.area.intersection(r)
      let size = max(0, i.width) * max(0, i.height)
      if size > most {
        best = o
        most = size
      }
    }
    if most > 0 { return best }
    let cx = r.x + r.width / 2
    return outputs.min { abs(($0.area.x + $0.area.width / 2) - cx) < abs(($1.area.x + $1.area.width / 2) - cx) } ?? best
  }

  /// The scale of the output the pointer is on.
  public var pointerScale: Int { output(holding: Rect(x: pointer.x, y: pointer.y, width: 1, height: 1)).scale }

  /// The outputs now (their places in the desk, and their scales): each window is at the scale of the one that
  /// holds most of it, and a window whose scale changed has its content sized again to keep its logical size, and a
  /// configure.
  public func setOutputs(_ new: [SceneOutput]) -> [SceneEffect] {
    guard !new.isEmpty, new != outputs else { return [] }
    outputs = new
    updateCursorSize()
    damageAll()
    return settleScales()
  }

  /// Each window at the scale of its output (the service calls it before each frame). A window keeps its logical
  /// size across a change (its content is that many device pixels at the new scale), and its top left corner; the
  /// desktop and a fullscreen window keep the screen, and a popup takes its owner's scale and its place and size in it.
  public func settleScales() -> [SceneEffect] {
    var effects: [SceneEffect] = []
    for w in windows where !w.isView {
      let owner = w.popupOf.flatMap { window($0) }
      let now = owner?.scale ?? (w.desktop || w.fullscreen ? output(holding: w.content).scale : output(holding: w.frame).scale)
      guard now != w.scale else { continue }
      effects += rescale(w, to: now)
    }
    // A view shown by a window is at its scale.
    for v in windows where v.isView {
      guard let h = v.embedding.flatMap({ window($0.host) }), h.scale != v.scale else { continue }
      v.scale = h.scale
      effects.append(configure(v))
    }
    return effects
  }

  func rescale(_ w: SceneWindow, to now: Int) -> [SceneEffect] {
    add(damage: w.painted)
    let old = w.scale
    w.scale = now
    func conv(_ v: Int) -> Int { UIScale.device(UIScale.logical(v, old), now) }
    if !(w.desktop || w.fullscreen || w.tiled) {
      w.content.width = conv(w.content.width)
      w.content.height = conv(w.content.height)
      if let back = w.zoomedFrom {
        w.zoomedFrom = Rect(x: back.x, y: back.y, width: conv(back.width), height: conv(back.height))
        w.content = zoomArea(for: w)
      }
      if w.popupOf != nil {
        // Its place in the owner is a position, rounded like a size.
        w.popupAt = ((w.popupAt.x * now + old / 2) / old, (w.popupAt.y * now + old / 2) / old)
        if let n = w.popupNext {
          w.popupNext = ((n.x * now + old / 2) / old, (n.y * now + old / 2) / old, conv(n.width), conv(n.height))
        }
      }
    }
    w.asked = (w.content.width, w.content.height)
    add(damage: w.painted)
    return [configure(w)]
  }

  /// The screen `w` by `h` now (D147: an output's mode changed): the
  /// desktop and fullscreen windows take it, zoomed ones its new zoom
  /// area, each with a configure; tiled workspaces are arranged again;
  /// every other window keeps its distance from the nearer edge on each
  /// axis, then is kept on the screen where it fits (its tab where it
  /// has one), and a window that places itself hears where it went.
  public func resize(width w: Int, height h: Int) -> [SceneEffect] {
    guard w > 0, h > 0, w != width || h != height else { return [] }
    let (oldWidth, oldHeight) = (width, height)
    width = w
    height = h
    pointer = (min(pointer.x, w - 1), min(pointer.y, h - 1))
    // One output is the desk; the service sets several again once it has them (`setOutputs`).
    if outputs.count == 1 { outputs[0].area = Rect(x: 0, y: 0, width: w, height: h) }
    var effects: [SceneEffect] = []
    for win in windows where !win.isView && win.popupOf == nil && !win.tiled {
      let top = win.tabHeight + win.border
      if win.desktop || win.fullscreen {
        win.content = Rect(x: 0, y: 0, width: w, height: h)
      } else if win.zoomed {
        win.content = zoomArea(for: win)
      } else {
        let decorated = !win.undecorated
        win.content.x = Scene.keep(win.content.x, win.content.width, old: oldWidth, new: w,
                                   low: decorated ? win.border : 0, margin: decorated ? win.border : 0)
        win.content.y = Scene.keep(win.content.y, win.content.height, old: oldHeight, new: h,
                                   low: decorated ? top : 0, margin: decorated ? win.border : 0)
        if win.placed { effects.append(.moved(window: win.id, x: win.content.x, y: win.content.y)) }
        continue
      }
      win.asked = (win.content.width, win.content.height)
      effects.append(configure(win))
    }
    for n in spaces.indices where spaces[n].mode == .tile { effects.append(.arrange(workspace: n + 1)) }
    damageAll()
    return effects
  }

  /// Where a window `size` long at `at` on an axis `old` long goes on one
  /// `new` long: as far from the nearer edge as it was, then whole on the
  /// axis where it fits (`margin` its frame past it), and never before
  /// `low`.
  static func keep(_ at: Int, _ size: Int, old: Int, new: Int, low: Int, margin: Int) -> Int {
    let far = old - (at + size)
    let kept = far < at ? new - size - far : at
    return max(low, min(kept, new - size - margin))
  }

  public func damageAll() { damage = Rect(x: 0, y: 0, width: width, height: height) }
  public func add(damage r: Rect) { damage = damage.union(r.intersection(Rect(x: 0, y: 0, width: width, height: height))) }
  public func takeDamage() -> Rect {
    followOwners()
    defer { damage = Rect(x: 0, y: 0, width: 0, height: 0) }
    return damage
  }

  public func window(_ id: UInt32) -> SceneWindow? { windows.first { $0.id == id } }

  /// The part of `r` a panel leaves free: where a window is zoomed to, and where a new one opens. Each panel on the
  /// screen takes the larger of what lies left, right, above and below it.
  func freeArea(of r: Rect, excluding w: SceneWindow? = nil) -> Rect {
    var area = r
    for p in windows where p.panel && p.shows && !p.isView && p !== w {
      let f = p.frame
      guard !area.intersection(f).isEmpty else { continue }
      let sides = [Rect(x: area.x, y: area.y, width: f.x - area.x, height: area.height),
                   Rect(x: f.maxX, y: area.y, width: area.maxX - f.maxX, height: area.height),
                   Rect(x: area.x, y: area.y, width: area.width, height: f.y - area.y),
                   Rect(x: area.x, y: f.maxY, width: area.width, height: area.maxY - f.maxY)]
      var best = sides[0]
      for s in sides where max(0, s.width) * max(0, s.height) > max(0, best.width) * max(0, best.height) { best = s }
      if best.width > 0 && best.height > 0 { area = best }
    }
    return area
  }

  /// A new window `w` by `h` logical pixels, cascaded in the output the pointer is on, on top and focused; its
  /// first configure. A window opens where Be's do: the first one in the middle of what a panel leaves of the
  /// output, the next each a tab's height down and right, and past the room for a few, back to the start. So
  /// it is placed by the output's size and its scale, never by pixels from a corner (D203).
  public func open(title: String, width w: Int, height h: Int) -> (SceneWindow, [SceneEffect]) {
    let n = windows.filter { !$0.isView && !$0.desktop && !$0.panel && $0.popupOf == nil && !$0.fullscreen }.count
    let out = output(holding: Rect(x: pointer.x, y: pointer.y, width: 1, height: 1))
    let s = out.scale
    let (cw, ch) = (UIScale.device(w, s), UIScale.device(h, s))
    let (b, tab) = (UIScale.device(Scene.border, s), UIScale.device(Scene.tabHeight, s))
    let frame = (width: cw + 2 * b, height: ch + tab + 2 * b)
    let area = freeArea(of: out.area)
    let step = tab + b
    // How many steps of cascade the area has room for, at most eight; the run is centred on the middle.
    let room = max(0, min((area.width - frame.width) / max(1, step), (area.height - frame.height) / max(1, step)))
    let run = min(room, 8)
    let k = n % (run + 1) - run / 2
    let fx = area.x + (area.width - frame.width) / 2 + k * step
    let fy = area.y + (area.height - frame.height) / 2 + k * step
    let x = min(max(fx, area.x), max(area.x, area.maxX - frame.width)) + b
    let y = min(max(fy, area.y), max(area.y, area.maxY - frame.height)) + tab + b
    let win = SceneWindow(id: nextID, title: title, content: Rect(x: x, y: y, width: cw, height: ch))
    win.scale = s
    nextID += 1
    win.workspace = current
    insertOnTop(win)
    add(damage: win.painted)
    var effects = focus(win.id)
    effects.insert(configure(win), at: 0)
    // A new window comes first in a tiled workspace's order.
    if spaces[current - 1].mode == .tile {
      spaces[current - 1].order.insert(win.id, at: 0)
      effects.append(.arrange(workspace: current))
    }
    return (win, effects)
  }

  public func close(_ id: UInt32) -> [SceneEffect] {
    // A drag it started ends; one over it is over nothing.
    var ended: [SceneEffect] = []
    if let d = drag, d.source == id {
      ended = cancelDrag().filter { if case .dragEnded = $0 { false } else { true } }
    }
    if var d = drag, d.over == id {
      d.over = nil
      d.accepted = []
      drag = d
    }
    return ended + closeWindow(id)
  }

  func closeWindow(_ id: UInt32) -> [SceneEffect] {
    // Its popups go with it.
    for p in windows where p.popupOf == id { add(damage: p.painted) }
    windows.removeAll { $0.popupOf == id }
    guard let i = windows.firstIndex(where: { $0.id == id }) else { return [] }
    let w = windows[i]
    var effects: [SceneEffect] = []
    if let e = w.embedding {
      if let r = screenRect(w) { add(damage: r) }
      effects.append(.viewGone(window: e.host, id: e.id))
    } else if !w.isView {
      add(damage: w.painted)
    }
    windows.remove(at: i)
    // Its views are shown nowhere now.
    for v in windows where v.embedding?.host == id { v.embedding = nil }
    if w.workspace > 0, w.workspace <= spaces.count {
      spaces[w.workspace - 1].order.removeAll { $0 == id }
      if w.tiled { effects += rearrange(w) }
    }
    return effects + (focused == id ? focus(topVisible?.id ?? 0) : [])
  }

  /// The topmost window that shows (not a view, not hidden).
  var topVisible: SceneWindow? { windows.last { !$0.isView && $0.shows } }

  // MARK: Hiding and zooming (M6l)

  /// Hides window `id` (Be's minimize: Deskbar's Hide all): focus goes to
  /// the top window that shows. nil if there's no such window; the
  /// desktop, panels and views don't hide.
  public func hide(_ id: UInt32) -> [SceneEffect]? {
    guard let w = window(id) else { return nil }
    guard !w.hidden, !w.desktop, !w.panel, !w.isView, w.popupOf == nil else { return [] }
    add(damage: w.painted)
    let tiled = w.tiled
    w.hidden = true
    let effects = tiled ? rearrange(w) : []
    return effects + (focused == id ? focus(topVisible?.id ?? 0) : [])
  }

  /// Shows window `id` again, raised and focused (`top` does too), on its
  /// workspace, shown if it wasn't.
  public func show(_ id: UInt32) -> [SceneEffect]? {
    guard let w = window(id) else { return nil }
    guard !w.isView else { return [] }
    var effects = w.away ? (switchTo(w.workspace) ?? []) : []
    if w.hidden {
      w.hidden = false
      effects += rearrange(w)
    }
    raise(id)
    add(damage: w.painted)
    return effects + focus(id)
  }

  /// Asks window `id`'s client to close it; nil if there's no such window.
  public func requestClose(_ id: UInt32) -> [SceneEffect]? {
    guard let w = window(id), !w.isView else { return nil }
    return [.closeRequested(window: id)]
  }

  /// Zooms window `id` (its zoom box): to the screen less its decorations,
  /// or back to where it was; raised and focused, with a configure. nil
  /// if there's no such window.
  public func zoom(_ id: UInt32) -> [SceneEffect]? {
    guard let w = window(id) else { return nil }
    guard !w.undecorated, !w.isView, w.zoomable || w.zoomed else { return [] }
    // Tiled, its zoom box makes it first in the order (the master).
    if w.tiled {
      spaces[w.workspace - 1].order.removeAll { $0 == id }
      spaces[w.workspace - 1].order.insert(id, at: 0)
      raise(id)
      return rearrange(w) + focus(id)
    }
    add(damage: w.painted)
    if let back = w.zoomedFrom {
      w.content = back
      w.zoomedFrom = nil
    } else {
      w.zoomedFrom = w.content
      w.content = zoomArea(for: w)
    }
    w.asked = (w.content.width, w.content.height)
    w.hidden = false
    raise(id)
    add(damage: w.painted)
    return [configure(w)] + focus(id)
  }

  /// Where window `w`'s content goes zoomed: the screen less what a panel
  /// takes from it (Be's zoom leaves the Deskbar its corner), inside the
  /// window's own frame, and no smaller than it said it may be. Each panel
  /// on the screen leaves the larger of what lies left, right, above and
  /// below it.
  public func zoomArea(for w: SceneWindow) -> Rect {
    let area = freeArea(of: output(holding: w.frame).area, excluding: w)
    let b = w.border, t = w.tabHeight
    let (minW, minH) = (max(1, UIScale.device(w.limits.minWidth, w.scale)), max(1, UIScale.device(w.limits.minHeight, w.scale)))
    return Rect(x: area.x + b, y: area.y + t + b, width: UIScale.fit(max(minW, area.width - 2 * b), w.scale),
                height: UIScale.fit(max(minH, area.height - t - 2 * b), w.scale))
  }

  // MARK: Views

  /// A new view, `w` by `h` until embedded; its first configure. It isn't
  /// shown, focused or raised.
  public func openView(title: String, width w: Int, height h: Int) -> (SceneWindow, [SceneEffect]) {
    let view = SceneWindow(id: nextID, title: title, content: Rect(x: 0, y: 0, width: w, height: h))
    view.isView = true
    nextID += 1
    windows.append(view)
    return (view, [configure(view)])
  }

  /// Window `host` shows view `view` as its embedding `id` at `area` (in
  /// its content); a configure for the area's size if it changed. nil if
  /// either isn't there, or `view` isn't a view.
  public func embed(host: UInt32, view: UInt32, id: UInt32, area: Rect) -> [SceneEffect]? {
    guard let h = window(host), !h.isView, let v = window(view), v.isView else { return nil }
    if let r = screenRect(v) { add(damage: r) }
    // Another view embedded as `id` is replaced.
    for other in windows where other !== v && other.embedding?.host == host && other.embedding?.id == id {
      other.embedding = nil
    }
    v.embedding = (host, id, area)
    v.content.width = area.width
    v.content.height = area.height
    if let r = screenRect(v) { add(damage: r) }
    // A view is at its host's scale (D203), and told if that changed.
    let scaled = v.scale != h.scale
    v.scale = h.scale
    guard v.asked != (area.width, area.height) || scaled else { return [] }
    v.asked = (area.width, area.height)
    return [configure(v)]
  }

  /// Window `host`'s embedding `id` to `area`; nil if it has none.
  public func placeEmbedding(host: UInt32, id: UInt32, area: Rect) -> [SceneEffect]? {
    guard let v = windows.first(where: { $0.embedding?.host == host && $0.embedding?.id == id }) else { return nil }
    return embed(host: host, view: v.id, id: id, area: area)
  }

  /// Window `host` stops showing its embedding `id`.
  public func unembed(host: UInt32, id: UInt32) {
    for v in windows where v.embedding?.host == host && v.embedding?.id == id {
      if let r = screenRect(v) { add(damage: r) }
      v.embedding = nil
    }
  }

  // MARK: Popups (M6m)

  /// A popup of window `owner`, `w` by `h` at (x, y) in its content: on top
  /// of everything; its first configure, and the owner focused (a menu's
  /// keys go to it: a right-click focuses nothing). nil if there's no such
  /// window, or it's a view or a popup itself.
  public func openPopup(owner: UInt32, title: String, x: Int, y: Int, width w: Int, height h: Int)
    -> (SceneWindow, [SceneEffect])?
  {
    guard let o = window(owner), !o.isView, o.popupOf == nil else { return nil }
    let p = SceneWindow(id: nextID, title: title, content: Rect(x: o.content.x + x, y: o.content.y + y, width: w, height: h))
    nextID += 1
    p.popupOf = owner
    p.scale = o.scale
    p.popupAt = (x, y)
    p.hidden = o.hidden
    p.away = o.away
    p.app = o.app
    p.owner = o.owner
    windows.append(p)
    add(damage: p.painted)
    return (p, [configure(p)] + focus(owner))
  }

  /// Popup `id` to (x, y) in its owner's content, `w` by `h`, once it
  /// presents for it: a configure if its size changed. Until then it
  /// shows its last present where it was, never its buffer at another
  /// place or the ground beside it. nil if it isn't a popup.
  public func setPopupArea(_ id: UInt32, x: Int, y: Int, width w: Int, height h: Int) -> [SceneEffect]? {
    guard let p = window(id), let owner = p.popupOf, window(owner) != nil else { return nil }
    p.popupNext = (x, y, w, h)
    guard p.asked != (w, h) else { return [] }
    p.asked = (w, h)
    return [configure(p)]
  }

  /// Each popup where its owner is now, shown as it is.
  func followOwners() {
    for p in windows {
      guard let owner = p.popupOf, let o = window(owner) else { continue }
      let x = o.content.x + p.popupAt.x, y = o.content.y + p.popupAt.y
      guard x != p.content.x || y != p.content.y || p.hidden != o.hidden || p.away != o.away else { continue }
      add(damage: p.painted)
      p.content.x = x
      p.content.y = y
      p.hidden = o.hidden
      p.away = o.away
      add(damage: p.painted)
    }
  }

  /// Window `id` a panel or not (M6j): undecorated and above every other
  /// window (where it places itself), or back among them. nil if there's
  /// no such window.
  public func setPanel(_ id: UInt32, _ on: Bool) -> [SceneEffect]? {
    guard let i = windows.firstIndex(where: { $0.id == id }) else { return nil }
    let w = windows[i]
    guard w.panel != on, !w.desktop, !w.isView else { return [] }
    let effects = onEveryWorkspace(w, on)
    add(damage: w.painted)
    windows.remove(at: i)
    w.panel = on
    insertOnTop(w)
    add(damage: w.painted)
    return effects
  }

  /// Window `w` on every workspace (the desktop, a panel), out of a tiled
  /// one's layout; or back on the one shown.
  func onEveryWorkspace(_ w: SceneWindow, _ on: Bool) -> [SceneEffect] {
    guard on else {
      w.workspace = current
      w.away = false
      return []
    }
    guard w.workspace > 0 else { return [] }
    var effects = rearrange(w)
    spaces[w.workspace - 1].order.removeAll { $0 == w.id }
    effects += untile(w)
    w.workspace = 0
    w.away = false
    return effects
  }

  /// Where a window's content is on the screen: a view's, its area in its
  /// host's content, clipped to it (nil if it's shown nowhere).
  public func screenRect(_ w: SceneWindow) -> Rect? {
    guard w.isView else { return w.content }
    if prompts.showing?.view == w.id { return promptLayout?.chooser }
    guard let e = w.embedding, let h = window(e.host), !h.isView else { return nil }
    let r = Rect(x: h.content.x + e.area.x, y: h.content.y + e.area.y, width: e.area.width, height: e.area.height)
    return r.intersection(h.content)
  }

  /// The views a window shows.
  func views(of host: UInt32) -> [SceneWindow] { windows.filter { $0.embedding?.host == host } }

  func configure(_ w: SceneWindow) -> SceneEffect {
    let seq = nextSeq
    nextSeq += 1
    return .configure(window: w.id, width: w.asked.width, height: w.asked.height, seq: seq, focused: w.id == focused)
  }

  func focus(_ id: UInt32) -> [SceneEffect] {
    guard id != focused else { return [] }
    if let old = window(focused) { add(damage: old.painted) }
    focused = id
    given = 0
    if let new = window(id) { add(damage: new.painted) }
    return [.focus(window: id)]
  }

  func raise(_ id: UInt32) {
    // The desktop stays beneath; panels stay above.
    guard let i = windows.firstIndex(where: { $0.id == id }), !windows[i].desktop else { return }
    let w = windows.remove(at: i)
    insertOnTop(w)
    add(damage: w.painted)
  }

  /// `w` on top of its kind: a popup above everything, then panels, then
  /// anything else.
  func insertOnTop(_ w: SceneWindow) {
    if w.popupOf != nil {
      windows.append(w)
    } else if w.panel {
      windows.insert(w, at: windows.firstIndex { $0.popupOf != nil } ?? windows.count)
    } else {
      windows.insert(w, at: windows.firstIndex { $0.panel || $0.popupOf != nil } ?? windows.count)
    }
  }

  // MARK: Window control (the `windows` service's verbs)

  /// Moves window `id`'s content to (x, y); nil if there's no such window
  /// (a desktop doesn't move). A window that placed itself hears of it.
  public func move(_ id: UInt32, x: Int, y: Int) -> [SceneEffect]? {
    guard let w = window(id) else { return nil }
    guard !w.desktop else { return [] }
    // Tiled, its layout places it: the move is to its spatial frame.
    if w.tiled {
      w.spatial?.x = x
      w.spatial?.y = y
      return []
    }
    add(damage: w.painted)
    w.content.x = x
    w.content.y = y
    add(damage: w.painted)
    return w.placed ? [.moved(window: id, x: x, y: y)] : []
  }

  /// Window `id` places itself (M6j): its content's top left to (x, y),
  /// kept where its tab can be grabbed (a tab's height of it on screen), or
  /// for a panel, which has no tab, on the screen; from now on it hears
  /// where it's moved. nil if there's no such window.
  public func place(_ id: UInt32, x: Int, y: Int) -> [SceneEffect]? {
    guard let w = window(id) else { return nil }
    w.placed = true
    guard !w.desktop, !w.fullscreen else { return [] }
    var nx: Int, ny: Int
    if w.panel {
      // A panel has no tab to grab, so it isn't held a tab's height down:
      // it goes where it asks, kept on the screen as far as it fits (flush
      // in a corner, at 0).
      nx = min(max(x, 0), max(0, width - w.content.width))
      ny = min(max(y, 0), max(0, height - w.content.height))
    } else {
      let grab = w.tabHeight + w.border
      nx = min(max(x, grab - w.content.width), width - grab)
      ny = min(max(y, grab), height - w.border)
    }
    if w.tiled {
      w.spatial?.x = nx
      w.spatial?.y = ny
      return []
    }
    add(damage: w.painted)
    w.content.x = nx
    w.content.y = ny
    add(damage: w.painted)
    return [.moved(window: id, x: nx, y: ny)]
  }

  /// Window `id` the desktop or not (M6j): the screen as its content,
  /// undecorated, beneath every other window, with a configure for the
  /// screen's size; or back where it was, on top. nil if there's no such
  /// window.
  public func setDesktop(_ id: UInt32, _ on: Bool) -> [SceneEffect]? {
    guard let i = windows.firstIndex(where: { $0.id == id }) else { return nil }
    let w = windows[i]
    guard w.desktop != on else { return [] }
    let arranging = onEveryWorkspace(w, on).filter { if case .arrange = $0 { true } else { false } }
    windows.remove(at: i)
    if on {
      w.windowed = w.content
      w.content = Rect(x: 0, y: 0, width: width, height: height)
      // Beneath every window, above other desktops.
      let firstNormal = windows.firstIndex { !$0.desktop } ?? windows.count
      windows.insert(w, at: firstNormal)
    } else {
      w.content = w.windowed ?? Rect(x: 40, y: 60, width: min(w.content.width, width / 2), height: min(w.content.height, height / 2))
      insertOnTop(w)
    }
    w.desktop = on
    w.asked = (w.content.width, w.content.height)
    damageAll()
    // Gone beneath: the top window has focus, if there is one.
    let top = windows.last { !$0.desktop && !$0.isView }
    let focusing = on && focused == id && top != nil ? focus(top!.id) : !on ? focus(id) : []
    return [configure(w)] + focusing + arranging
  }

  /// Window `id` says what it allows (`setLimits`): no resizing, no zooming,
  /// a least size. A window smaller than its least is made as large. nil if
  /// there's no such window.
  public func setLimits(_ id: UInt32, flags: UInt32, minWidth: Int, minHeight: Int) -> [SceneEffect]? {
    guard let w = window(id) else { return nil }
    w.limits = WindowLimits(flags: flags, minWidth: max(0, minWidth), minHeight: max(0, minHeight))
    add(damage: w.painted)
    guard !w.undecorated, !w.isView else { return [] }
    let size = (max(w.content.width, UIScale.device(w.limits.minWidth, w.scale)), max(w.content.height, UIScale.device(w.limits.minHeight, w.scale)))
    guard size != (w.content.width, w.content.height) else { return [] }
    return resize(id, width: size.0, height: size.1)
  }

  /// Gives window `id` a new size at once, and its client a configure for
  /// it (its old buffer shows at its own size meanwhile); nil if there's
  /// no such window.
  public func resize(_ id: UInt32, width w: Int, height h: Int) -> [SceneEffect]? {
    guard let win = window(id) else { return nil }
    if win.tiled {
      win.spatial?.width = w
      win.spatial?.height = h
      return []
    }
    add(damage: win.painted)
    // Whole logical sizes, as a drag gives (`fit`).
    let screen = win.desktop || win.fullscreen
    let (fw, fh) = (screen ? w : UIScale.fit(w, win.scale), screen ? h : UIScale.fit(h, win.scale))
    win.asked = (fw, fh)
    win.content.width = fw
    win.content.height = fh
    add(damage: win.painted)
    return [configure(win)]
  }

  /// Window `id` fullscreen or not (M5c): the screen as its content, raised
  /// and focused, with a configure for the screen's size; back to where it
  /// was. nil if there's no such window.
  public func setFullscreen(_ id: UInt32, _ on: Bool) -> [SceneEffect]? {
    guard let w = window(id) else { return nil }
    guard w.fullscreen != on else { return [] }
    add(damage: w.painted)
    // Fullscreen leaves a tiled workspace's layout, at its spatial frame
    // when it comes back; and comes back into it.
    var arranging = rearrange(w)
    if on, let s = w.spatial {
      w.spatial = nil
      w.content = s
    }
    if on {
      w.windowed = w.content
      w.content = Rect(x: 0, y: 0, width: width, height: height)
    } else {
      w.content = w.windowed ?? Rect(x: 40, y: 60, width: min(w.content.width, width / 2), height: min(w.content.height, height / 2))
    }
    w.fullscreen = on
    w.asked = (w.content.width, w.content.height)
    if !on { arranging = rearrange(w) }
    damageAll()
    raise(id)
    let focused = focus(id)
    return [configure(w)] + focused + arranging
  }

  /// The topmost window, if it's fullscreen: what direct scanout may show.
  public var fullscreenOnTop: SceneWindow? { topVisible.flatMap { $0.fullscreen ? $0 : nil } }

  /// Raises and focuses window `id`; nil if there's no such window.
  public func top(_ id: UInt32) -> [SceneEffect]? {
    guard let w = window(id) else { return nil }
    // Its workspace is shown, and a hidden window shows again.
    var effects = w.away ? (switchTo(w.workspace) ?? []) : []
    if w.hidden {
      w.hidden = false
      add(damage: w.painted)
      effects += rearrange(w)
    }
    raise(id)
    return effects + focus(id)
  }

  /// The topmost window under (x, y), and what part of it.
  func hit(_ x: Int, _ y: Int) -> (SceneWindow, Part)? {
    followOwners()
    for w in windows.reversed() where !w.isView && w.shows {
      if w.closeBox.contains(x, y) { return (w, .close) }
      if w.zoomBox.contains(x, y) { return (w, .zoom) }
      if w.tab.contains(x, y) { return (w, .tab) }
      if let e = w.resizeEdges(x, y) { return (w, .resize(e)) }
      if w.borderRect.contains(x, y) { return (w, .content) }
    }
    return nil
  }

  /// A client presented: its layers and the configure it drew for. A
  /// buffer drawn for an older configure is shown only if the size still
  /// matches (never stretched).
  public func present(_ id: UInt32, seq: UInt64, size: (width: Int, height: Int), layers: [Layer], damage: Rect?) {
    window(id)?.presents += 1
    guard let w = window(id) else { return }
    w.configSeq = seq
    w.drawn = size
    w.layers = layers
    // A popup drawn for the area it was given moves there.
    if let n = w.popupNext, size == (n.width, n.height), let o = w.popupOf.flatMap({ window($0) }) {
      add(damage: w.painted)
      w.popupAt = (n.x, n.y)
      w.content = Rect(x: o.content.x + n.x, y: o.content.y + n.y, width: n.width, height: n.height)
      w.popupNext = nil
      add(damage: w.painted)
    }
    // A view shown nowhere damages nothing.
    guard let content = screenRect(w) else { return }
    if w.isView, let e = w.embedding, let h = window(e.host) {
      let at = Rect(x: h.content.x + e.area.x, y: h.content.y + e.area.y, width: e.area.width, height: e.area.height)
      if let d = damage {
        add(damage: Rect(x: at.x + d.x, y: at.y + d.y, width: d.width, height: d.height).intersection(content))
      } else {
        add(damage: content)
      }
      return
    }
    if let d = damage {
      add(damage: Rect(x: content.x + d.x, y: content.y + d.y, width: d.width, height: d.height))
    } else {
      add(damage: content)
    }
  }

  // MARK: The pointer

  public func moveTo(_ x: Int, _ y: Int) -> [SceneEffect] {
    let nx = max(0, min(width - 1, x)), ny = max(0, min(height - 1, y))
    add(damage: cursorRect)
    if drag != nil { add(damage: badgeRect) }
    pointer = (nx, ny)
    updateCursorSize()
    cursorKind = cursorKindNow()
    add(damage: cursorRect)
    // A drag: the badge follows, and the window under it hears.
    if drag != nil {
      add(damage: badgeRect)
      return dragMoved()
    }
    guard prompts.showing == nil, var p = press, let w = window(p.window) else { return [] }
    let dx = nx - p.x, dy = ny - p.y
    if !p.dragged && (abs(dx) > 2 || abs(dy) > 2) { p.dragged = true }
    press = p
    guard p.dragged else { return [] }
    // A tiled window is where its layout put it.
    if w.tiled { return [] }
    switch p.part {
    case .tab:
      add(damage: w.painted)
      w.content.x = snapX(p.origin.x + dx, w)
      w.content.y = snapY(p.origin.y + dy, w)
      add(damage: w.painted)
      return []
    case .resize(let e):
      guard w.resizable else { return [] }
      let r = resized(p.origin, e, dx, dy, w)
      guard (r.width, r.height) != w.asked || (r.x, r.y) != w.askedAt else { return [] }
      let sized = (r.width, r.height) != w.asked
      w.asked = (r.width, r.height)
      w.askedAt = (r.x, r.y)
      return sized ? [configure(w)] : []
    case .content, .close, .zoom:
      return []
    }
  }

  public func moveBy(_ dx: Int, _ dy: Int) -> [SceneEffect] { moveTo(pointer.x + dx, pointer.y + dy) }

  /// `origin`, a content, with the edges `e` dragged (dx, dy): never smaller
  /// than the window allows, nor with its tab above the screen.
  func resized(_ origin: Rect, _ e: Edges, _ dx: Int, _ dy: Int, _ w: SceneWindow) -> Rect {
    let (minW, minH) = w.minimum
    var r = origin
    // Whole logical sizes (`fit`): what a client draws at its scale then fills the buffer exactly (D203).
    let fit = { (px: Int) in UIScale.fit(px, w.scale) }
    if e.contains(.right) { r.width = fit(max(minW, origin.width + dx)) }
    if e.contains(.left) {
      r.width = fit(max(minW, origin.width - dx))
      r.x = origin.maxX - r.width
    }
    if e.contains(.bottom) { r.height = fit(max(minH, origin.height + dy)) }
    if e.contains(.top) {
      r.height = fit(max(minH, origin.height - dy))
      r.y = origin.maxY - r.height
      let least = w.tabHeight + w.border
      if r.y < least {
        r.y = least
        r.height = fit(origin.maxY - least)
      }
    }
    return r
  }

  func snapX(_ x: Int, _ w: SceneWindow) -> Int {
    let left = w.border, right = width - w.content.width - w.border
    let snap = UIScale.device(Scene.snap, w.scale)
    if abs(x - left) <= snap { return left }
    if abs(x - right) <= snap { return right }
    return x
  }
  func snapY(_ y: Int, _ w: SceneWindow) -> Int {
    let top = w.tabHeight + w.border, bottom = height - w.content.height - w.border
    let snap = UIScale.device(Scene.snap, w.scale)
    if abs(y - top) <= snap { return top }
    if abs(y - bottom) <= snap { return bottom }
    return y
  }

  /// A button: the left one selects, moves and resizes, and its release
  /// ends a drag.
  public func button(down: Bool, at time: Int64 = 0) -> [SceneEffect] {
    if !down, let d = drag {
      drag = nil
      press = nil
      add(damage: badgeRect)
      if let o = d.over, !d.accepted.isEmpty, let t = pointerTarget(), t.window == o {
        return [.drop(window: o, types: d.accepted, x: t.x, y: t.y), .dragEnded(window: d.source, dropped: true)]
      }
      return (d.over.map { [SceneEffect.dragLeft(window: $0)] } ?? []) + [.dragEnded(window: d.source, dropped: false)]
    }
    if down {
      guard let (w, part) = hit(pointer.x, pointer.y) else {
        press = nil
        return []
      }
      press = (w.id, part, pointer.x, pointer.y, w.content, false)
      w.askedAt = (w.content.x, w.content.y)
      updateCursor()
      return focus(w.popupOf ?? w.id)  // press selects (a popup's, its owner)
    }
    guard let p = press else { return [] }
    press = nil
    defer { updateCursor() }
    // A box clicked: released over it, not dragged off.
    if p.part == .close || p.part == .zoom, let w = window(p.window) {
      guard !p.dragged, (p.part == .close ? w.closeBox : w.zoomBox).contains(pointer.x, pointer.y) else { return [] }
      return p.part == .close ? [.closeRequested(window: w.id)] : (zoom(w.id) ?? [])
    }
    // A second click on the tab, within the double-click time of the first, hides the window (Be's minimize).
    if p.part == .tab, !p.dragged, time > 0, let w = window(p.window), w.shows {
      if let l = lastTabClick, l.window == w.id, time - l.time <= Scene.doubleClickTime {
        lastTabClick = nil
        return hide(w.id) ?? []
      }
      lastTabClick = (w.id, time)
    }
    // Release raises, unless the press became a drag out of the window.
    if !p.dragged || p.part != .content { raise(p.window) }
    if p.dragged && p.part == .tab, let w = window(p.window), w.placed {
      return [.moved(window: w.id, x: w.content.x, y: w.content.y)]
    }
    if case .resize = p.part, let w = window(p.window), p.dragged {
      add(damage: w.painted)
      w.content = Rect(x: w.askedAt.x, y: w.askedAt.y, width: w.asked.width, height: w.asked.height)
      add(damage: w.painted)
      if w.placed && (w.content.x != p.origin.x || w.content.y != p.origin.y) {
        return [.moved(window: w.id, x: w.content.x, y: w.content.y)]
      }
    }
    return []
  }

  /// Another button's press: it selects the window under the pointer as the left one does, without raising it; not
  /// while the left button holds a press.
  public func select() -> [SceneEffect] {
    guard press == nil, drag == nil, let (w, _) = hit(pointer.x, pointer.y) else { return [] }
    return focus(w.popupOf ?? w.id)
  }

  /// Whether nothing of window `id` shows: off the screen, or its frame
  /// inside one window's above it (one, not a union of several: cheap, and
  /// conservative). Hidden windows' frames are throttled to about 1 Hz.
  public func isHidden(_ id: UInt32) -> Bool {
    guard let i = windows.firstIndex(where: { $0.id == id }) else { return true }
    if !windows[i].shows { return true }
    // A view is hidden where its host is, or shown nowhere.
    if windows[i].isView {
      if prompts.showing?.view == id { return false }
      return windows[i].embedding.map { isHidden($0.host) } ?? true
    }
    let frame = windows[i].frame
    if frame.intersection(Rect(x: 0, y: 0, width: width, height: height)).isEmpty { return true }
    for above in windows[(i + 1)...] where above.shows && !above.isView && above.frame.intersection(frame) == frame {
      return true
    }
    return false
  }

  /// The window the pointer is over, and where in its content.
  public func pointerTarget() -> (window: UInt32, x: Int, y: Int)? {
    guard let (w, part) = hit(pointer.x, pointer.y), part == .content else { return nil }
    // Over one of its views: the view's, the last embedded on top.
    for v in views(of: w.id).reversed() {
      guard let e = v.embedding, let r = screenRect(v), r.contains(pointer.x, pointer.y) else { continue }
      return (v.id, pointer.x - (w.content.x + e.area.x), pointer.y - (w.content.y + e.area.y))
    }
    return (w.id, pointer.x - w.content.x, pointer.y - w.content.y)
  }

  // MARK: Drag and drop (D112)

  /// A drag under way: the window it started from and the types it
  /// carries; the window under the pointer, and what it would take.
  public struct Drag: Equatable, Sendable {
    public var source: UInt32
    public var types: [String]
    public var over: UInt32?
    public var accepted: [String] = []
  }
  public private(set) var drag: Drag?

  /// The badge drawn beside the cursor while a drag is under way.
  var badgeRect: Rect { Rect(x: pointer.x + 14, y: pointer.y + 14, width: 18, height: 14) }

  /// A drag of `types` from window `source`: only while the left button
  /// pressed on its content is held. nil if it isn't; else the window
  /// under the pointer hears of it.
  public func startDrag(source: UInt32, types: [String]) -> [SceneEffect]? {
    guard drag == nil, let p = press, p.window == source, p.part == .content, !types.isEmpty else { return nil }
    drag = Drag(source: source, types: types)
    add(damage: badgeRect)
    return dragMoved()
  }

  /// The pointer moved in a drag: a window left hears, the one under it
  /// hears where it is.
  func dragMoved() -> [SceneEffect] {
    guard var d = drag else { return [] }
    let t = pointerTarget()
    var out: [SceneEffect] = []
    if t?.window != d.over {
      if let o = d.over { out.append(.dragLeft(window: o)) }
      d.over = t?.window
      d.accepted = []
    }
    if let t { out.append(.dragOver(window: t.window, types: d.types, x: t.x, y: t.y)) }
    drag = d
    return out
  }

  /// Window `id`, under the drag, would take `types` of it.
  public func acceptDrag(_ id: UInt32, types: [String]) {
    guard var d = drag, d.over == id else { return }
    // (Bytes compared: tier 0 has no Unicode tables.)
    let taken = types.filter { t in d.types.contains { $0.utf8.elementsEqual(t.utf8) } }
    guard taken.count != d.accepted.count || !zip(taken, d.accepted).allSatisfy({ $0.utf8.elementsEqual($1.utf8) }) else {
      return
    }
    d.accepted = taken
    drag = d
    add(damage: badgeRect)
  }

  /// The drag ends with no drop (Escape, its window gone).
  public func cancelDrag() -> [SceneEffect] {
    guard let d = drag else { return [] }
    drag = nil
    press = nil
    add(damage: badgeRect)
    return (d.over.map { [SceneEffect.dragLeft(window: $0)] } ?? []) + [.dragEnded(window: d.source, dropped: false)]
  }

  // MARK: The clipboard's read rule

  /// The focused window, once it has been given a key or a press since it
  /// was focused; 0 until then.
  public private(set) var given: UInt32 = 0

  /// Window `id` was given a key or a press: it counts if it is focused.
  public func gave(_ id: UInt32) {
    if id != 0 && id == focused { given = id }
  }

  /// Whether `client` may read the clipboard (D112): its window is
  /// focused and has had input since.
  public func mayRead(client: String) -> Bool {
    guard given != 0, given == focused, let w = window(given) else { return false }
    return same(w.owner, client)
  }

  // MARK: The trusted prompt

  /// The questions asked, the oldest on screen.
  public private(set) var prompts = Prompts()

  /// The output a question is shown on: the one the pointer was on when it was asked, or the screen locked.
  public var promptOutput: SceneOutput { homeOutput.flatMap { h in outputs.first { $0.area.x == h } } ?? outputs[0] }
  var homeOutput: Int?

  /// Where the question on screen is drawn, if one is.
  public var promptLayout: PromptLayout? {
    prompts.showing.map { PromptLayout($0, area: promptOutput.area, ui: promptOutput.scale) }
  }

  public func newPromptID() -> UInt64 { prompts.newID() }

  // MARK: The lock screen (D118)

  /// The screen is locked: black, but for the unlock question, and no
  /// window hears anything or may read the clipboard.
  public var locked: Bool { prompts.locked }

  public func setLocked(_ on: Bool, now: Int64) {
    guard on != locked else { return }
    homeOutput = output(holding: Rect(x: pointer.x, y: pointer.y, width: 1, height: 1)).area.x
    prompts.setLocked(on, now: now)
    press = nil
    given = 0
    damageAll()
  }

  /// The secure attention key while locked: the unlock field emptied.
  public func clearUnlock(now: Int64) { _ = settle(prompts.clearFields(), now) }

  /// Queues `q`. Shown, it dims the screen, and a press under way ends.
  public func ask(_ q: PromptQuestion, now: Int64) {
    if prompts.showing == nil { homeOutput = output(holding: Rect(x: pointer.x, y: pointer.y, width: 1, height: 1)).area.x }
    guard prompts.ask(q, now: now) else { return }
    press = nil
    damageAll()
  }

  /// Takes question `id` away (its asker closed it, or it was answered).
  public func withdraw(_ id: UInt64, now: Int64) {
    if prompts.withdraw(id, now: now) { damageAll() }
  }

  /// The left button, over the prompt.
  public func promptButton(down: Bool, now: Int64) -> Prompts.Outcome {
    guard let l = promptLayout else { return .none }
    return settle(down ? prompts.press(pointer.x, pointer.y, now: now, l) : prompts.release(pointer.x, pointer.y, l), now)
  }

  /// A rune typed, to the prompt.
  public func promptTyped(_ rune: UInt32, now: Int64) -> Prompts.Outcome {
    settle(prompts.typed(rune, now: now), now)
  }

  func settle(_ o: Prompts.Outcome, _ now: Int64) -> Prompts.Outcome {
    switch o {
    case .none: break
    case .redraw: if let l = promptLayout { add(damage: l.panel) }
    case .answered(let id, let reply):
      if let q = prompts.showing, q.id == id, case .choose = q.kind, reply.starts(with: "once".utf8) {
        if let l = promptLayout { add(damage: l.panel) }
      } else {
        withdraw(id, now: now)
      }
    }
    return o
  }

  // MARK: Composing

  /// The cursors' sheet: each a `cursorMax` square cell, one under the next, in the order
  /// of `CursorKind`: the arrow, then a pointer's resize shapes, left-right, up-down, and the two diagonals.
  static let cursorWidth = 16, cursorHeight = 16, cursorKinds = 5
  /// The cell of the sheet, room for the cursor at 300%: at a scale the cursor is drawn in its top left, as many
  /// device pixels square as the scale makes 16 logical pixels, each pixel of the base shape repeated to fill it.
  static let cursorMax = 3 * cursorWidth
  /// Where each cursor's point is in its cell: the arrow's at its tip, a resize's at its middle.
  static func cursorHotspot(_ kind: Int, cell: Int = cursorWidth) -> (x: Int, y: Int) {
    kind == 0 ? (0, 0) : (7 * cell / cursorWidth, 7 * cell / cursorWidth)
  }
  /// 1 outline, 2 fill, 0 clear.
  static let cursorBase: [UInt8] = {
    let w = cursorWidth, h = cursorHeight
    var sheet = [UInt8](repeating: 0, count: w * h * cursorKinds)
    // The arrow.
    for y in 0..<h {
      let span = y < 11 ? y + 1 : max(0, 11 - (y - 10) * 2)
      for x in 0..<min(span, 11) { sheet[y * w + x] = (x == 0 || x == span - 1 || y == 10) ? 1 : 2 }
    }
    // The resize shapes: a double arrow's fill, then its outline where an empty pixel touches it.
    func shape(_ kind: Int, _ filled: (Int, Int) -> Bool) {
      var fill = [Bool](repeating: false, count: w * h)
      for y in 0..<h { for x in 0..<w { fill[y * w + x] = filled(x, y) } }
      for y in 0..<h {
        for x in 0..<w {
          if fill[y * w + x] {
            sheet[kind * w * h + y * w + x] = 2
            continue
          }
          var near = false
          for dy in -1...1 { for dx in -1...1 where x + dx >= 0 && x + dx < w && y + dy >= 0 && y + dy < h {
            if fill[(y + dy) * w + x + dx] { near = true }
          } }
          if near { sheet[kind * w * h + y * w + x] = 1 }
        }
      }
    }
    // Along the x axis, rows 7 and 8: a shaft and a head at each end, 4 columns long.
    func across(_ x: Int, _ y: Int) -> Bool {
      guard y >= 3 && y <= 12 else { return false }
      if x >= 5 && x <= 10 { return y == 7 || y == 8 }
      let d = x < 8 ? x - 1 : 14 - x
      guard d >= 0 && d <= 3 else { return false }
      return y >= 7 - d && y <= 8 + d
    }
    shape(1) { x, y in across(x, y) }
    shape(2) { x, y in across(y, x) }
    // The diagonal, a head at each end in a corner.
    func slant(_ x: Int, _ y: Int) -> Bool {
      if abs(x - y) <= 1 && x >= 3 && x <= 12 { return true }
      let nw = x >= 1 && y >= 1 && x + y <= 7
      let se = x <= 14 && y <= 14 && x + y >= 23
      return nw || se
    }
    shape(3) { x, y in slant(x, y) }
    shape(4) { x, y in slant(15 - x, y) }
    return sheet
  }()
  /// The cursor's size in device pixels: 16 logical pixels at the scale of the output the pointer is on (D203).
  public internal(set) var cursorCell = Scene.cursorWidth
  /// Its sheet at that size, `cursorMax` pixels a row (the GPU's texture, and the CPU's source).
  public internal(set) var cursorSheet: [UInt8] = Scene.cursorSheet(cell: Scene.cursorWidth)
  /// The sheet at `cell` pixels: the base shape's pixels repeated, nearest first, so that an arrow's one-pixel
  /// outline is as wide as the scale makes a logical pixel.
  static func cursorSheet(cell: Int) -> [UInt8] {
    var sheet = [UInt8](repeating: 0, count: cursorMax * cursorMax * cursorKinds)
    for kind in 0..<cursorKinds {
      for y in 0..<cell {
        for x in 0..<cell {
          sheet[(kind * cursorMax + y) * cursorMax + x] =
            cursorBase[(kind * cursorHeight + y * cursorHeight / cell) * cursorWidth + x * cursorWidth / cell]
        }
      }
    }
    return sheet
  }
  /// The cursor at the scale of the output the pointer is on; its old and new places damaged.
  func updateCursorSize() {
    let cell = min(Scene.cursorMax, UIScale.device(Scene.cursorWidth, pointerScale))
    guard cell != cursorCell else { return }
    add(damage: cursorRect)
    cursorCell = cell
    cursorSheet = Scene.cursorSheet(cell: cell)
    add(damage: cursorRect)
  }
  /// Which cursor shows: 0 the arrow, 1 left-right, 2 up-down, 3 and 4 the diagonals (`\` and `/`).
  public internal(set) var cursorKind = 0
  var cursorRect: Rect {
    let h = Scene.cursorHotspot(cursorKind, cell: cursorCell)
    return Rect(x: pointer.x - h.x, y: pointer.y - h.y, width: cursorCell, height: cursorCell)
  }
  /// The quad that draws the cursor over `r`.
  func cursorQuad(_ r: Rect) -> Quad? {
    let c = cursorRect, cr = c.intersection(r)
    guard !cr.isEmpty else { return nil }
    return Quad(cr, sx: cr.x - c.x, sy: cursorKind * Scene.cursorMax + cr.y - c.y, kind: Quad.cursor)
  }
  /// The cursor's kind at the pointer: a resize shape over a border that resizes, and while one is dragged.
  func cursorKindNow() -> Int {
    guard prompts.showing == nil, !prompts.locked, drag == nil else { return 0 }
    var edges: Edges?
    if let p = press {
      if case .resize(let e) = p.part { edges = e }
    } else if let (_, part) = hit(pointer.x, pointer.y), case .resize(let e) = part {
      edges = e
    }
    guard let e = edges else { return 0 }
    switch (e.horizontal, e.vertical) {
    case (true, true): return e.contains(.left) == e.contains(.top) ? 3 : 4
    case (true, false): return 1
    default: return 2
    }
  }
  /// The cursor's shape follows the pointer and a press: damaged where it was and is.
  func updateCursor() {
    let k = cursorKindNow()
    guard k != cursorKind else { return }
    add(damage: cursorRect)
    cursorKind = k
    add(damage: cursorRect)
  }

  /// Window `id`'s frame, drawn by the theme (nil: the scene's own); its
  /// place, old and new, damaged.
  public func setChrome(_ id: UInt32, _ c: WindowChrome?) {
    guard let w = window(id) else { return }
    add(damage: w.painted)
    if let c {
      // New pixels for a renderer that keeps a copy (`needsUpload`).
      chromesSet += 1
      c.source = 1 << 63 | chromesSet
    }
    w.chrome = c
    add(damage: w.painted)
  }

  // MARK: The frame-rate meter (D211)

  /// Window `id` shows `lines` as its meter (none: no meter).
  public func setMeter(_ id: UInt32, _ lines: [String]) {
    guard let w = window(id) else { return }
    if let r = meterRect(w), w.shows { add(damage: r) }
    w.meter = lines
    if let r = meterRect(w), w.shows { add(damage: r) }
  }

  /// Where window `w`'s meter is on screen: the top right of its content, 8 pixels in, clipped to it.
  func meterRect(_ w: SceneWindow) -> Rect? {
    guard !w.meter.isEmpty else { return nil }
    var chars = 0
    for l in w.meter { chars = max(chars, l.utf8.count) }
    let width = chars * 8 + 12, height = w.meter.count * 16 + 8
    let r = Rect(x: w.content.maxX - width - 8, y: w.content.y + 8, width: width, height: height).intersection(w.content)
    return r.isEmpty ? nil : r
  }

  // MARK: The clock (D114)

  /// The time the clocks show (`ClockText`'s); a change damages each.
  public var clockText: (minuteOfDay: Int64, set: Bool) = (0, false) {
    didSet { if clockText != oldValue { damageClocks() } }
  }

  /// Window `id` shows the clock in `area` of its content (nil: none).
  public func setClock(_ id: UInt32, area: Rect?, hours24: Bool) {
    guard let w = window(id) else { return }
    damageClocks(of: w)
    w.clock = area.map { ($0, hours24) }
    if w.clock == nil { w.clockFace = nil }
    damageClocks(of: w)
  }

  /// Window `id`'s clock's face, drawn for the time it shows now.
  public func setClockFace(_ id: UInt32, _ face: ClockFace?) {
    guard let w = window(id) else { return }
    if let face {
      clockFacesSet += 1
      face.source = 1 << 62 | clockFacesSet
    }
    w.clockFace = face
    damageClocks(of: w)
  }

  /// What window `w`'s clock shows.
  public func clockString(_ w: SceneWindow) -> String {
    ClockText.text(minuteOfDay: clockText.minuteOfDay, hours24: w.clock?.hours24 ?? true)
  }

  /// Where window `w`'s clock is on screen, clipped to its content.
  func clockRect(_ w: SceneWindow) -> Rect? {
    guard let c = w.clock, clockText.set else { return nil }
    let r = Rect(x: w.content.x + c.area.x, y: w.content.y + c.area.y, width: c.area.width, height: c.area.height)
      .intersection(w.content)
    return r.isEmpty ? nil : r
  }

  func damageClocks(of w: SceneWindow? = nil) {
    for v in windows where w == nil || v === w {
      if let r = clockRect(v), v.shows { add(damage: r) }
    }
  }

  /// What the decorations are drawn in, from the theme; changing it
  /// damages the screen.
  public var decorations = Decorations.base {
    didSet { if decorations != oldValue { damageAll() } }
  }

  /// What of `rects` lies outside every one of `holes`, as rectangles.
  static func subtracting(_ holes: [Rect], from rects: [Rect]) -> [Rect] {
    var out = rects.filter { !$0.isEmpty }
    for h in holes {
      var next: [Rect] = []
      for p in out { p.pieces(outside: h) { next.append($0) } }
      out = next
    }
    return out
  }

  /// What composing `region` draws, in order (M5j), into `list`:
  /// background, windows bottom to top with their decorations and layers,
  /// the cursor; each clipped to the region (and an image to its own
  /// size), and only where it shows. A renderer, the CPU's (`render`) or the GPU's (Radharc's,
  /// natively), draws it.
  public func displayList(_ region: Rect, into list: inout DrawList) {
    list.quads.removeAll(keepingCapacity: true)
    list.images.removeAll(keepingCapacity: true)
    let r = region.intersection(Rect(x: 0, y: 0, width: width, height: height))
    guard !r.isEmpty else { return }
    func fill(_ rect: Rect, _ color: UInt32) {
      let c = rect.intersection(r)
      if !c.isEmpty { list.quads.append(Quad(c, kind: Quad.fill, color: color)) }
    }
    // Locked (D118): nothing of the desk, the unlock question, the cursor.
    if locked {
      fill(r, 0)
      if let q = prompts.showing, let l = promptLayout {
        l.draw(q, pressed: prompts.pressed, field: prompts.field, screen: Rect(x: 0, y: 0, width: width, height: height),
               clip: r, into: &list)
      }
      if let q = cursorQuad(r) { list.quads.append(q) }
      return
    }
    // What each window shows of the region: what it paints, less the
    // contents of the windows above it. A content is drawn whole by its
    // window, its ground or a layer that hides it first, so nothing under
    // it shows. The desk shows outside them all.
    let shown = windows.filter { !$0.isView && $0.shows }
    var visible = [[Rect]](repeating: [], count: shown.count)
    var above: [Rect] = []
    for i in shown.indices.reversed() {
      visible[i] = Scene.subtracting(above, from: [shown[i].painted.intersection(r)])
      let c = shown[i].content.intersection(r)
      if !c.isEmpty { above.append(c) }
    }
    for d in Scene.subtracting(above, from: [r]) { fill(d, decorations.desk) }
    // A window's layers at `at` (its content's top left), clipped to `clip`:
    // a buffer drawn for another size is shown at its own size, cropped.
    func layers(_ w: SceneWindow, at: (x: Int, y: Int), clip: Rect) {
      for layer in w.layers {
        let origin = (x: at.x + layer.rect.x, y: at.y + layer.rect.y)
        var lr = Rect(x: origin.x, y: origin.y, width: layer.rect.width, height: layer.rect.height).intersection(clip)
        guard !lr.isEmpty else { continue }
        if layer.image == 0 {
          list.quads.append(Quad(lr, kind: Quad.fill, color: layer.color))
          continue
        }
        guard let image = w.images.first(where: { $0.id == layer.image })?.pixels else { continue }
        lr = lr.intersection(Rect(x: origin.x, y: origin.y, width: image.width, height: image.height))
        guard !lr.isEmpty else { continue }
        var index = list.images.firstIndex { $0.window == w.id && $0.image == layer.image }
        if index == nil {
          list.images.append((w.id, layer.image))
          index = list.images.count - 1
        }
        list.quads.append(Quad(lr, sx: lr.x - origin.x, sy: lr.y - origin.y, texture: UInt32(index!), kind: Quad.image,
                               color: UInt32(image.alpha.rawValue)))
      }
    }
    // The largest of a window's layers that hides what's under it (a
    // colour, or an image without alpha), where `layers` draws it: the
    // ground needn't be drawn there.
    func cover(_ w: SceneWindow, at: (x: Int, y: Int), clip: Rect) -> Rect {
      var best = Rect(x: 0, y: 0, width: 0, height: 0)
      for layer in w.layers {
        let origin = (x: at.x + layer.rect.x, y: at.y + layer.rect.y)
        var lr = Rect(x: origin.x, y: origin.y, width: layer.rect.width, height: layer.rect.height).intersection(clip)
        if layer.image != 0 {
          guard let image = w.images.first(where: { $0.id == layer.image })?.pixels, image.alpha == .opaque else {
            continue
          }
          lr = lr.intersection(Rect(x: origin.x, y: origin.y, width: image.width, height: image.height))
        }
        if !lr.isEmpty, lr.width * lr.height > best.width * best.height { best = lr }
      }
      return best
    }
    // Window `w`, bottom to top, where it shows: once for each rectangle
    // of it, `r`, that does.
    func draw(_ w: SceneWindow, _ r: Rect) {
      func fill(_ rect: Rect, _ color: UInt32) {
        let c = rect.intersection(r)
        if !c.isEmpty { list.quads.append(Quad(c, kind: Quad.fill, color: color)) }
      }
      let focused = w.id == self.focused
      // Its content's ground, the body's colour, where no layer hides it.
      let content = w.content.intersection(r)
      let covered = cover(w, at: (w.content.x, w.content.y), clip: content)
      // The theme's frame: the ground under its content, then the frame's
      // edges over it.
      if !w.undecorated, let c = w.chrome {
        content.pieces(outside: covered) { fill($0, decorations.body) }
        // (Only its edges: the inside is the body's fill, above.)
        let f = w.painted
        for s in c.strips {
          let cr = Rect(x: f.x + s.x, y: f.y + s.y, width: s.width, height: s.height).intersection(r)
          guard !cr.isEmpty else { continue }
          var index = list.images.firstIndex { $0.window == w.id && $0.image == Scene.chromeImage }
          if index == nil {
            list.images.append((w.id, Scene.chromeImage))
            index = list.images.count - 1
          }
          list.quads.append(Quad(cr, sx: cr.x - f.x, sy: cr.y - f.y, texture: UInt32(index!), kind: Quad.image,
                                 color: UInt32(RadharcIPC.PixelAlpha.premultiplied.rawValue)))
        }
      } else if !w.undecorated {
        // Border, tab, title, the scene's own (none: fullscreen, the desktop).
        let body = Rect(x: w.content.x - w.border, y: w.content.y - w.border,
                        width: w.content.width + 2 * w.border, height: w.content.height + 2 * w.border)
        // (Only the border: the content's ground is drawn below.)
        body.pieces(outside: w.content) { fill($0, focused ? decorations.edgeFocused : decorations.edge) }
        let tab = w.tab
        fill(tab, focused ? decorations.tabFocused : decorations.tab)
        let text = focused ? decorations.tabInkFocused : decorations.tabInk
        // Be's boxes: the close box a square, the zoom box a small square
        // over a large one's corner; 1-pixel strokes in the title's colour.
        func stroke(_ b: Rect) {
          fill(Rect(x: b.x, y: b.y, width: b.width, height: 1), text)
          fill(Rect(x: b.x, y: b.maxY - 1, width: b.width, height: 1), text)
          fill(Rect(x: b.x, y: b.y, width: 1, height: b.height), text)
          fill(Rect(x: b.maxX - 1, y: b.y, width: 1, height: b.height), text)
        }
        let cb = w.closeBox, zb = w.zoomBox
        if cb.width > 0 {
          stroke(cb)
          stroke(Rect(x: zb.x + 3, y: zb.y + 3, width: zb.width - 3, height: zb.height - 3))
          stroke(Rect(x: zb.x, y: zb.y, width: 6, height: 6))
        }
        var tx = tab.x + (cb.width > 0 ? Scene.titleInset : 12)
        let titleEnd = zb.width > 0 ? zb.x - 4 : tab.maxX - 4
        for scalar in w.title.unicodeScalars where tx + 8 <= titleEnd {
          let cell = Rect(x: tx, y: tab.y + 2, width: 8, height: 16)
          let c = cell.intersection(r)
          if !c.isEmpty {
            list.quads.append(Quad(c, sx: c.x - cell.x, sy: c.y - cell.y, texture: scalar.value, kind: Quad.glyph,
                                   color: text))
          }
          tx += 8
        }
      }
      // Content: the ground, then the layers, clipped to it; then its views
      // over them, each at its area.
      if w.chrome == nil || w.undecorated { content.pieces(outside: covered) { fill($0, decorations.body) } }
      layers(w, at: (w.content.x, w.content.y), clip: content)
      for v in views(of: w.id) {
        guard let e = v.embedding, let vr = screenRect(v) else { continue }
        layers(v, at: (w.content.x + e.area.x, w.content.y + e.area.y), clip: vr.intersection(r))
      }
      // Its clock over them: its face if drawn for the time shown, else
      // the time in the scene's glyphs, right-aligned and centred.
      if let cr = clockRect(w) {
        let text = clockString(w)
        if let f = w.clockFace, f.fits(text: text, width: cr.width, height: cr.height, scale: w.scale) {
          let c = cr.intersection(r)
          if !c.isEmpty {
            var index = list.images.firstIndex { $0.window == w.id && $0.image == Scene.clockImage }
            if index == nil {
              list.images.append((w.id, Scene.clockImage))
              index = list.images.count - 1
            }
            list.quads.append(Quad(c, sx: c.x - cr.x, sy: c.y - cr.y, texture: UInt32(index!), kind: Quad.image,
                                   color: UInt32(RadharcIPC.PixelAlpha.premultiplied.rawValue)))
          }
        } else {
          var tx = cr.maxX - text.utf8.count * 8
          let ty = cr.y + (cr.height - 16) / 2
          for scalar in text.unicodeScalars {
            let cell = Rect(x: tx, y: ty, width: 8, height: 16)
            let c = cell.intersection(cr).intersection(r)
            if !c.isEmpty {
              list.quads.append(Quad(c, sx: c.x - cell.x, sy: c.y - cell.y, texture: scalar.value, kind: Quad.glyph,
                                     color: decorations.tabInk))
            }
            tx += 8
          }
        }
      }
      // Its frame-rate meter over all that: the lines in white on black, in the scene's glyphs.
      if let mr = meterRect(w) {
        fill(mr, 0xFF00_0000)
        var ty = mr.y + 4
        for line in w.meter {
          var tx = mr.x + 6
          for scalar in line.unicodeScalars {
            let cell = Rect(x: tx, y: ty, width: 8, height: 16)
            let c = cell.intersection(mr).intersection(r)
            if !c.isEmpty {
              list.quads.append(Quad(c, sx: c.x - cell.x, sy: c.y - cell.y, texture: scalar.value, kind: Quad.glyph,
                                     color: 0xFFFF_FFFF))
            }
            tx += 8
          }
          ty += 16
        }
      }
    }
    for i in shown.indices {
      for p in visible[i] { draw(shown[i], p) }
    }
    // The prompt over them all, the screen dimmed; then the cursor, last.
    if let q = prompts.showing, let l = promptLayout {
      l.draw(q, pressed: prompts.pressed, field: prompts.field, screen: Rect(x: 0, y: 0, width: width, height: height),
             clip: r, into: &list)
      if q.view != 0, let v = window(q.view), let c = l.chooser {
        layers(v, at: (c.x, c.y), clip: c.intersection(r))
      }
    }
    // A drag's badge: filled in the focused tab's colour where it would be
    // taken, the body's where not.
    if let d = drag {
      let b = badgeRect
      for (rect, color) in [(b, decorations.edgeFocused),
                            (Rect(x: b.x + 1, y: b.y + 1, width: b.width - 2, height: b.height - 2),
                             d.accepted.isEmpty ? decorations.body : decorations.tabFocused)] {
        let c = rect.intersection(r)
        if !c.isEmpty { list.quads.append(Quad(c, kind: Quad.fill, color: color)) }
      }
    }
    if let q = cursorQuad(r) { list.quads.append(q) }
  }

  /// Whether a renderer's copy of a window's image, last taken at the window's `takenAt` presents (nil: never), must be
  /// taken again now that the window has made `presents`: a client's image whenever its window has presented since; the
  /// frame's chrome and the clock's face only when new, which a renderer sees as new pixels (`Pixels.source`) and keeps no
  /// copy of yet, since they change only by being made again, never in place.
  public static func needsUpload(image: UInt32, takenAt: UInt64?, presents: UInt64) -> Bool {
    guard let takenAt else { return true }
    return image != chromeImage && image != clockImage && takenAt != presents
  }

  /// A window's image's pixels, for a renderer.
  public func pixels(window: UInt32, image: UInt32) -> Pixels? {
    if image == Scene.chromeImage { return self.window(window)?.chrome?.pixels }
    if image == Scene.clockImage { return self.window(window)?.clockFace?.pixels }
    return self.window(window)?.images.first { $0.id == image }?.pixels
  }

  /// What a window's image's top byte is, from its next present on; false
  /// if there is no such image.
  public func tag(window: UInt32, image: UInt32, alpha: RadharcIPC.PixelAlpha) -> Bool {
    guard let w = self.window(window), let i = w.images.firstIndex(where: { $0.id == image }) else { return false }
    w.images[i].pixels.alpha = alpha
    return true
  }

  /// Draws `list` into `target` (32-bit 0x00RRGGBB, `stride` pixels a row):
  /// the CPU's renderer. `glyph` gives a title's glyph once for each quad:
  /// a code point's sixteen rows, 8 pixels wide, the leftmost the high bit.
  public func render(_ list: DrawList, into target: UnsafeMutablePointer<UInt32>, stride: Int,
                     glyph: (UInt32) -> InlineArray<16, UInt8>)
  {
    for q in list.quads {
      let c = q.rect
      switch q.kind {
      case Quad.fill:
        for y in c.y..<c.maxY { unsafe PixelKernels.fill(target + y * stride + c.x, c.width, q.color) }
      case Quad.glyph:
        let rows = glyph(q.texture)
        for y in c.y..<c.maxY {
          // The row's bits from the quad's left edge, in the high bit; drawn
          // until none is left or the quad ends.
          var bits = rows[Int(q.sy) + y - c.y] &<< UInt8(q.sx)
          let to = unsafe target + y * stride + c.x
          var x = 0
          while bits != 0, x < c.width {
            if bits & 0x80 != 0 { unsafe to[x] = q.color }
            bits &<<= 1
            x &+= 1
          }
        }
      case Quad.image:
        let ref = list.images[Int(q.texture)]
        guard let pixels = pixels(window: ref.window, image: ref.image) else { continue }
        for y in c.y..<c.maxY {
          let from = unsafe pixels.span(Int(q.sx), Int(q.sy) + y - c.y), to = unsafe target + y * stride + c.x
          switch q.color {
          case UInt32(RadharcIPC.PixelAlpha.premultiplied.rawValue):
            unsafe PixelKernels.over(premultiplied: from, to, c.width)
          case UInt32(RadharcIPC.PixelAlpha.straight.rawValue):
            unsafe PixelKernels.over(straight: from, to, c.width)
          default: unsafe PixelKernels.copyOpaque(to, from, c.width)
          }
        }
      case Quad.dim:
        let t = Trusted.dimming
        for y in c.y..<c.maxY {
          for x in c.x..<c.maxX {
            let p = unsafe target[y * stride + x]
            unsafe target[y * stride + x] = UInt32(t[Int(p >> 16 & 0xFF)]) << 16 | UInt32(t[Int(p >> 8 & 0xFF)]) << 8
              | UInt32(t[Int(p & 0xFF)])
          }
        }
      case Quad.seal:
        for y in c.y..<c.maxY {
          for x in c.x..<c.maxX {
            if let s = Trusted.seal(Int(q.sx) + x - c.x, Int(q.sy) + y - c.y) { unsafe target[y * stride + x] = s }
          }
        }
      default:  // the cursor
        for y in c.y..<c.maxY {
          for x in c.x..<c.maxX {
            let s = cursorSheet[(Int(q.sy) + y - c.y) * Scene.cursorMax + Int(q.sx) + x - c.x]
            if s != 0 { unsafe target[y * stride + x] = s == 1 ? decorations.cursorOutline : decorations.cursorFill }
          }
        }
      }
    }
  }

  /// Composes `region` into `target` with the CPU's renderer.
  public func compose(_ region: Rect, into target: UnsafeMutablePointer<UInt32>, stride: Int,
                      glyph: (UInt32) -> InlineArray<16, UInt8>)
  {
    var list = DrawList()
    displayList(region, into: &list)
    unsafe render(list, into: target, stride: stride, glyph: glyph)
  }

  /// The cursor's pixels: 0 clear, 1 its outline, 2 its body.
  /// The cursor's sheet as the GPU holds it: its size, and the pixels at the scale now (`cursorCell`).
  public static var cursorTexture: (width: Int, height: Int) { (cursorMax, cursorMax * cursorKinds) }

  /// The prompt's seal (D121's GPU renderer draws it from a texture): its
  /// radius, and its pixel at (dx, dy) from its centre, if it has one.
  public static var sealRadius: Int { PromptLayout.sealRadius }

  /// The 8 by 16 face's rows of a character, a set bit a pixel from the high one: the trusted prompt's text, where it is drawn
  /// larger than the face's own size, is made of its pixels. The service sets it at its start.
  nonisolated(unsafe) public static var glyphRows: ((UInt32) -> InlineArray<16, UInt8>)?
  public static func sealPixel(_ dx: Int, _ dy: Int) -> UInt32? { Trusted.seal(dx, dy) }
}
