// SPDX-License-Identifier: BSD-3-Clause

// Radharc's protocol (desktop.md §1, M4c): a client opens windows from the
// compositor, each window its own channel. A window holds images (pixels
// in a VMO the client shares, each with an acquire counter the client
// raises once it has drawn, and a release counter the compositor raises
// once it no longer reads them) and presents a list of layers over them,
// drawn for a configure: a buffer drawn for an older size is shown at its
// own size, never stretched. The window's input comes on a ring of its own
// (the one ring, D43: WindowInput.swift), keys while it has focus and the
// pointer in its content's coordinates, with a counter for its doorbell.
//
// Frames (M4d): the compositor latches presents at its vblanks (synthetic
// on the boot framebuffer, D27: its own deadline, not a timeline), composes
// once and copies the damage out, then sends each window whose present it
// showed a `frame`: when it was shown, the next vblank to aim for, and its
// credit back.
//
// `Windows` (M4f, desktop.md §1's `windows`) is the window list with
// terminal's wctl verbs, typed, for any number of subscribers: a connection
// that asks (`watch`) hears `changed` once, with the list as it is after
// a change.
//
// Spatial windows (M6j): a window may place itself (Tracker opens a folder
// where it was) and then hears `moved` when the user moves it; a window
// whose role is `desktop` is the desktop (Tracker's): undecorated, the
// screen's size, beneath every other window.
//
// View tokens (M6j; desktop.md §1): a client opens a view, a surface that
// presents and takes input as a window does but is shown only inside
// another's window, and holds its token: a channel end, whose peer
// Radharc keeps and knows the view by (D107: event pairs are cut, D23). A
// window embeds a view by its token at an area of its content; the view is
// configured for that area's size, and the pointer over it is the view's.
// Deskbar's replicants are views, each its own process: a crash takes down
// only the replicant, and its embedder hears `viewGone`.
//
// Panels and apps (M6j): a panel (`setPanel`: Deskbar) is undecorated and
// above every other window; a window says which app it belongs to
// (`setApp`), and the window list's `entries` carry it, for Deskbar's
// running apps.
//
// Colour (D110): an image's pixels are 8-bit sRGB, opaque, unless a tag
// says otherwise. A tag names their transfer, primaries and alpha; Radharc
// composes only sRGB with BT.709's primaries, refusing a tag naming
// another with the error that names it, and blends an image with alpha in
// linear light (Light).
//
// The console serves `Handoff`: the compositor gives it a channel to
// itself, and the console moves from the framebuffer into a window
// (decided: Radharc owns the framebuffer; the console is its first client).
//
// Workspaces (D116): each is `space` (free placement) or `tile` (placed by
// a layout), switched with `Windows`'s verbs. A layout is a process that
// registers a `Layout` channel through `LayoutProvider` and holds no
// state: Radharc keeps each workspace's order and parameters and asks.
// `Shortcuts` (from todhchai, D111's first gated service): chords matched
// before focus, for a holder the user allowed.
//
// Plug-ins replaced (D122): a layout registered under a name another has
// takes its place at once, and the other is told to `retire`.
//
// Themes (D119): a window that follows the theme says which generation
// its next present is drawn in (`drawnIn`), so Radharc can time a theme's
// switch over every window that follows it.
//
// Present modes (D184): a window presents FIFO, each present shown in
// order at a vblank of its own, or mailbox, where a present drawn replaces
// those queued before it, whose images are free at once (Presents.swift).
//
// Not here yet: the other gated services (inject, observe) and
// secure surfaces; buffer collections and direct scanout, with the
// display class.

import IPC
import Node

@IPCLibrary(id: "todhchai.radharc", version: 17)
public enum RadharcIPC {
  public enum WindowError: Int32, IPCErrorCode, Sendable {
    case invalid = 1
    case noImage
    case unavailable
    /// A present beyond the window's latency: wait for a `frame`.
    case noCredit
    /// An image tagged with a transfer other than sRGB's.
    case transfer
    /// An image tagged with primaries other than BT.709's.
    case primaries
  }

  /// How a window's presents reach the screen.
  public enum PresentMode: UInt8, Sendable {
    /// Each present shown, in order, one a vblank; a window queues its
    /// latency of them.
    case fifo = 0
    /// The newest drawn present shown at each vblank: it replaces those
    /// queued before it, never shown, their images free at once.
    case mailbox = 1
  }

  /// What a window asks the file chooser for.
  public enum ChooseMode: UInt8, Sendable {
    /// A file to read.
    case open = 0
    /// A file to write, named or chosen.
    case save = 1
  }

  /// An image's pixels' transfer: how a value encodes light.
  public enum Transfer: UInt8, Sendable {
    case srgb = 0
    case linear = 1
    /// SMPTE ST 2084's perceptual quantizer.
    case pq = 2
    /// Hybrid log-gamma.
    case hlg = 3
  }

  /// The colours an image's red, green and blue are.
  public enum Primaries: UInt8, Sendable {
    /// sRGB's.
    case bt709 = 0
    case p3 = 1
    case bt2020 = 2
  }

  /// What an image's top byte is.
  public enum PixelAlpha: UInt8, Sendable {
    /// Nothing: every pixel is opaque.
    case opaque = 0
    /// Alpha, the channels already times it in light.
    case premultiplied = 1
    /// Alpha, the channels as they are.
    case straight = 2
  }

  /// What an image's pixels mean. An image not tagged is sRGB, BT.709,
  /// opaque.
  public struct PixelTag: Equatable, Sendable {
    public var transfer: Transfer
    public var primaries: Primaries
    public var alpha: PixelAlpha
    public init(transfer: Transfer = .srgb, primaries: Primaries = .bt709, alpha: PixelAlpha = .opaque) {
      self.transfer = transfer
      self.primaries = primaries
      self.alpha = alpha
    }
  }

  public struct Area: Equatable, Sendable {
    public var x: Int32
    public var y: Int32
    public var width: Int32
    public var height: Int32
    public init(x: Int32, y: Int32, width: Int32, height: Int32) {
      self.x = x
      self.y = y
      self.width = width
      self.height = height
    }
  }

  /// What a window is to the desktop.
  public enum WindowRole: UInt8, Sendable {
    case normal = 0
    /// The desktop: undecorated, the screen's size, beneath every other
    /// window and never raised over them.
    case desktop = 1
  }

  /// A window in the list, with its app and role.
  public struct WindowEntry: Equatable, Sendable {
    public var id: UInt32
    public var title: String
    /// What it said it belongs to (`setApp`; "" if it didn't).
    public var app: String
    public var area: Area
    public var focused: Bool
    /// The desktop's (`setRole(.desktop)`), or a panel (`setPanel`).
    public var desktop: Bool
    public var panel: Bool
    public init(id: UInt32, title: String, app: String, area: Area, focused: Bool, desktop: Bool, panel: Bool) {
      self.id = id
      self.title = title
      self.app = app
      self.area = area
      self.focused = focused
      self.desktop = desktop
      self.panel = panel
    }
  }

  public struct Layer: Equatable, Sendable {
    /// 0: a solid color.
    public var image: UInt32
    public var color: UInt32
    public var area: Area
    public init(image: UInt32, color: UInt32, area: Area) {
      self.image = image
      self.color = color
      self.area = area
    }
  }

  public struct Configure: Equatable, Sendable {
    /// Draw for this; present it back.
    public var seq: UInt64
    public var width: UInt32
    public var height: UInt32
    public var focused: Bool
    public init(seq: UInt64, width: UInt32, height: UInt32, focused: Bool) {
      self.seq = seq
      self.width = width
      self.height = height
      self.focused = focused
    }
  }

  /// What the pixels of a configure are in the window's own units: `width` by `height` in logical pixels,
  /// at `scale` in 120ths (120 is 100%, 180 is 150%: a logical pixel is `scale / 120` device pixels, snapped to
  /// whole ones), the UI scale of the output that holds the window. `Configure.width` and `height` are the buffer's
  /// size in device pixels.
  public struct Scaling: Equatable, Sendable {
    /// The configure it belongs to: it comes just before it.
    public var seq: UInt64
    public var width: UInt32
    public var height: UInt32
    public var scale: UInt32
    public init(seq: UInt64, width: UInt32, height: UInt32, scale: UInt32) {
      self.seq = seq
      self.width = width
      self.height = height
      self.scale = scale
    }
  }

  /// A frame, after the compositor latched a window's present.
  public struct Frame: Equatable, Sendable {
    /// The present's `number`, and when it reached the screen: the
    /// composed frame's copy to the framebuffer done (monotonic ns).
    public var presented: Int64
    public var presentedAt: Int64
    /// The vblank it was latched at (monotonic ns), and the next one to aim
    /// for.
    public var vblank: Int64
    public var target: Int64
    /// Presents the window may queue now.
    public var credits: UInt32
    public init(presented: Int64, presentedAt: Int64, vblank: Int64, target: Int64, credits: UInt32) {
      self.presented = presented
      self.presentedAt = presentedAt
      self.vblank = vblank
      self.target = target
      self.credits = credits
    }
  }

  public struct ScreenInfo: Equatable, Sendable {
    public var width: UInt32
    public var height: UInt32
    public var windows: UInt32
    public init(width: UInt32, height: UInt32, windows: UInt32) {
      self.width = width
      self.height = height
      self.windows = windows
    }
  }

  /// How a workspace places its windows.
  public enum WorkspaceMode: UInt8, Sendable {
    /// Free placement, each window where it was put.
    case space = 0
    /// Placed by the workspace's layout.
    case tile = 1
  }

  /// A workspace: its number (from 1), mode, layout and windows.
  public struct WorkspaceInfo: Equatable, Sendable {
    public var number: UInt32
    public var mode: WorkspaceMode
    /// The layout `tile` asks (kept in `space` too).
    public var layout: String
    /// Whether it's the one shown.
    public var current: Bool
    /// Its windows, panels and the desktop not counted.
    public var windows: UInt32
    public init(number: UInt32, mode: WorkspaceMode, layout: String, current: Bool, windows: UInt32) {
      self.number = number
      self.mode = mode
      self.layout = layout
      self.current = current
      self.windows = windows
    }
  }

  /// What a layout's verb leaves: the windows' order, the one focused,
  /// and the layout's parameters.
  public struct LayoutChange: Equatable, Sendable {
    public var order: [UInt32]
    public var focused: UInt32
    public var params: String
    public init(order: [UInt32], focused: UInt32, params: String) {
      self.order = order
      self.focused = focused
      self.params = params
    }
  }

  /// A key and the modifiers held with it (InputEvent's), caps lock not
  /// counted.
  public struct Chord: Equatable, Sendable {
    public var code: UInt16
    public var modifiers: UInt16
    public init(code: UInt16, modifiers: UInt16) {
      self.code = code
      self.modifiers = modifiers
    }
  }

  /// A window in the list: its content's place on screen.
  public struct WindowInfo: Equatable, Sendable {
    public var id: UInt32
    public var area: Area
    public var focused: Bool
    public var title: String
    public init(id: UInt32, area: Area, focused: Bool, title: String) {
      self.id = id
      self.area = area
      self.focused = focused
      self.title = title
    }
  }

  public struct Opened: ~Copyable {
    /// The window's channel (Window).
    public var window: Handle
    /// Its input ring's VMO (WindowInput), and the counter Radharc adds to
    /// when the client sleeps on the ring: its doorbell.
    public var input: Handle
    public var doorbell: Handle
    public var first: Configure
    public init(window: consuming Handle, input: consuming Handle, doorbell: consuming Handle, first: Configure) {
      self.window = window
      self.input = input
      self.doorbell = doorbell
      self.first = first
    }
  }

  /// A view: its channel (Window), input and first configure as a
  /// window's, and its token.
  public struct OpenedView: ~Copyable {
    public var window: Handle
    public var input: Handle
    public var doorbell: Handle
    public var first: Configure
    /// What a window embeds it by (`Window.embed`): a channel end, whose
    /// peer Radharc keeps. It can't be duplicated: give it whole.
    public var token: Handle
    public init(window: consuming Handle, input: consuming Handle, doorbell: consuming Handle, first: Configure,
                token: consuming Handle)
    {
      self.window = window
      self.input = input
      self.doorbell = doorbell
      self.first = first
      self.token = token
    }
  }

  public protocol Compositor {
    func screen() -> ScreenInfo
    /// A window whose content is `width` by `height` logical pixels (that many device pixels at 100%, and
    /// as many as the UI scale of the output it opens on makes of them), placed by the screen and not by pixels from
    /// a corner: the first in the middle of what the panels leave of that output, the next ones cascaded.
    func open(title: String, width: UInt32, height: UInt32) throws(WindowError) -> Opened
    /// A view, `width` by `height` device pixels until embedded: a window's
    /// protocol and input, shown only where a window embeds its token.
    func openView(title: String, width: UInt32, height: UInt32) throws(WindowError) -> OpenedView
  }

  public protocol Window {
    func setTitle(_ title: String)
    /// Image `id`: `width` by `height` 32-bit 0x00RRGGBB pixels in `vmo`,
    /// `stride` pixels a row, sRGB, opaque until tagged (`tagImage`).
    func addImage(id: UInt32, vmo: consuming Handle, width: UInt32, height: UInt32, stride: UInt32, acquire: consuming Handle,
                  release: consuming Handle) throws(WindowError)
    func removeImage(id: UInt32)
    /// What image `id`'s pixels mean, from its next present on: with alpha,
    /// their top byte is it. A transfer or primaries other than sRGB's is
    /// refused (`transfer`, `primaries`), and the image keeps its tag.
    @since(2) func tagImage(id: UInt32, tag: PixelTag) throws(WindowError)
    /// Fullscreen: the screen as the window's content, undecorated,
    /// raised and focused, with a configure for the screen's size; or back.
    func setFullscreen(_ on: Bool) throws(WindowError)
    /// `layers` for configure `seq` (drawn at `width` by `height`), shown
    /// at the first vblank after every image's acquire counter reaches
    /// `acquire`, one present a vblank, in order; `damage` in the window's
    /// coordinates (none: all of it). An image's release counter reaches a
    /// present's `number` once a later present stops using it (it is read
    /// until then). Each present takes a credit (`noCredit` if none):
    /// `latency` of them, one back with each `frame`.
    func present(seq: UInt64, width: UInt32, height: UInt32, layers: [Layer], damage: [Area], acquire: Int64,
                 number: Int64) throws(WindowError)
    /// Presents the window may have queued, 1 to 3 (1 at first).
    func setLatency(frames: UInt32) throws(WindowError)
    @event func configure(_ c: Configure)
    /// A present was latched and shown. A hidden window's come about once
    /// a second.
    @event func frame(_ f: Frame)
    /// Its content's top left to (x, y) on the screen, kept where its tab
    /// can still be grabbed (a spatial window opens where it was), or, for
    /// a panel, which has no tab, kept on the screen: at 0 it is flush.
    /// From then on it hears `moved`.
    func place(x: Int32, y: Int32) throws(WindowError)
    /// Its role. `desktop`: undecorated, the screen's size (a
    /// configure follows), beneath every other window; `normal`: back
    /// where it was.
    func setRole(_ role: WindowRole) throws(WindowError)
    /// It moved (its tab dragged, the window list's `move`, or `place`):
    /// its content's top left now. Only to a window that placed itself.
    @event func moved(x: Int32, y: Int32)
    /// Shows the view whose token this is in this window's content at
    /// `area` (its coordinates), as embedding `id` (the caller's; another
    /// view embedded as `id` stops showing); the view is configured for
    /// the area. A token can't be duplicated: `placeEmbedding` moves or
    /// sizes it after.
    func embed(_ token: consuming Handle, id: UInt32, area: Area) throws(WindowError)
    /// Stops showing embedding `id`.
    func unembed(id: UInt32)
    /// Embedding `id`'s view is gone (its client closed it, or ended).
    @event func viewGone(_ id: UInt32)
    /// The app it belongs to, as its user knows it ("Tracker"): the
    /// window list carries it.
    func setApp(_ name: String)
    /// A panel (Deskbar's) or not: undecorated, above every other window,
    /// where it places itself.
    func setPanel(_ on: Bool) throws(WindowError)
    /// The user asked to close it (its tab's close box, or Deskbar's
    /// Close all): its client decides, and closes it or not.
    @event func closeRequested()
    /// A popup of this window (a menu's own surface, shown above every
    /// window, panels too): `width` by `height` at (x, y) in this window's
    /// content, undecorated, following it, shown when it shows and gone
    /// when it goes; a press in it focuses this window, so keys stay here.
    /// A window may have several, each above the one opened before it (a
    /// cascaded menu's levels). `invalid` for a view's or a popup's own.
    func openPopup(title: String, x: Int32, y: Int32, width: UInt32, height: UInt32) throws(WindowError) -> Opened
    /// A popup's place and size again (a configure follows a new size),
    /// taken with its first present of that size: until then it shows
    /// its last present where it was; `invalid` if this isn't a popup.
    func setPopupArea(x: Int32, y: Int32, width: UInt32, height: UInt32) throws(WindowError)
    /// Its id in the window list (Windows), which the list's verbs take:
    /// terminal's wctl sizes, raises and hides its own windows by it.
    @since(3) func listID() -> UInt32
    /// Moves or sizes embedding `id` to `area`, the view configured for
    /// it; `invalid` if this window has no embedding `id`.
    @since(4) func placeEmbedding(id: UInt32, area: Area) throws(WindowError)
    /// Drag and drop: a drag over this window's content, carrying
    /// representations of `types`, the pointer at (x, y) in it; told again
    /// as it moves. The window answers with `acceptDrag`.
    @since(5) @event func dragOver(types: [String], x: Int32, y: Int32)
    /// The drag left this window, or was cancelled over it.
    @since(5) @event func dragLeft()
    /// Dropped here: what the window accepted of `types`, at (x, y). The
    /// window's client may read the entry in its `drop` files until the
    /// window's next input.
    @since(5) @event func drop(types: [String], x: Int32, y: Int32)
    /// The drag this window started ended: dropped where it was accepted,
    /// or not.
    @since(5) @event func dragEnded(dropped: Bool)
    /// What this window would take of the drag over it (none: nothing).
    @since(5) func acceptDrag(types: [String])
    /// The file chooser, on the trusted path: a file of `types` (MIME
    /// types; none: any) to open, or one to save (`name` suggested), given
    /// back as a channel to it (`chosen` then `takeChosen`), never its path.
    @since(6) func choose(mode: ChooseMode, types: [String], name: String) throws(WindowError)
    /// The file chooser finished: `true` if the user chose a file (take its
    /// channel with `takeChosen`), `false` if cancelled.
    @since(7) @event func chosen(_ chosen: Bool)
    /// Takes the channel to the file the user chose (`unavailable` if none
    /// is waiting): a confined `FsIPC.File` channel, read-only for `.open`
    /// and writable for `.save`.
    @since(7) func takeChosen() throws(WindowError) -> Handle
    /// The clock: Radharc draws the time in `area` of the window's
    /// content, right-aligned in the theme's `deskbar.clock` style, as
    /// `HH:MM` or, without `hours24`, `h:MM AM`; it changes at each
    /// minute without the window drawing. An empty area takes it away.
    @since(8) func showClock(area: Area, hours24: Bool) throws(WindowError)
    /// The presents from now on are drawn in the theme of `generation`
    /// (the theme tree's): a window that says so is one that follows the
    /// theme, and a switch of theme is done once each such window shows a
    /// present drawn in it.
    @since(10) func drawnIn(generation: UInt64)
    /// FIFO (at first) or mailbox, from the next present on. Mailbox: at a
    /// present and at each vblank, the queued presents before the newest
    /// drawn one are replaced, never shown and with no `frame`, and their
    /// images' release counters raised at once; a vblank shows the newest
    /// drawn present. Up to 3 may be queued, the latency aside.
    @since(12) func setPresentMode(_ mode: PresentMode)
    /// What the window allows, from now on: `flags` (1: not resizable, no
    /// edge or corner of its border resizes it; 2: not zoomable, its tab has
    /// no zoom box) and the least `minWidth` by `minHeight` its content may be
    /// resized or zoomed to (0: the system's own least, 64 by 32); a window
    /// smaller than its least is made as large. `invalid` for a least no
    /// screen holds. A window that never calls it is resizable and zoomable.
    @since(13) func setLimits(flags: UInt32, minWidth: UInt32, minHeight: UInt32) throws(WindowError)
    /// The client draws at the output's UI scale: from now on a `scaling` comes before each `configure`,
    /// and one now for the configure in force. A window that never calls it is configured as before, `width` by
    /// `height` device pixels of a window at 120, and draws at 1x on an output of any scale; an older Radharc
    /// refuses the call and the window is that.
    @since(14) func acceptScaling()
    /// The scale of the configure that follows: its size in logical pixels and the output's scale (`Scaling`).
    @since(14) @event func scaling(_ s: Scaling)
    /// The client has read `events` more of this window's events. It says so every 64 (`EventFlow.report`): once 256
    /// are unreported Radharc sends no more, keeping the latest configure, frame and move and where a drag is, until told.
    @since(17) @oneway func heard(events: UInt32)
  }

  /// Tracker's registration of the file chooser with Radharc
  /// (`/svc/windows/chooser`, for a client with `grant windows chooser`).
  public protocol ChooserProvider {
    /// Gives Radharc a channel on which Tracker serves `Chooser`.
    func register(chooser: consuming Handle)
  }

  /// Tracker's file chooser, called by Radharc when a window calls `choose`
  /// (D111).
  public protocol Chooser {
    /// Starts chooser `id` in `view` for `mode`, `types` and `name`, on
    /// behalf of `app`.
    @oneway func begin(id: UInt64, view: consuming Opened, mode: ChooseMode, types: [String], name: String, app: String)
    /// Cancels chooser `id` and closes its view.
    @oneway func cancel(id: UInt64)
    /// Confirms the selection or file name in chooser `id` and returns a
    /// confined channel to the file (`invalid` if nothing is chosen).
    func confirm(id: UInt64) throws(WindowError) -> Handle
  }

  /// The window list and its verbs (terminal's wctl, typed).
  public protocol Windows {
    /// Bottom to top.
    func list() -> [WindowInfo]
    /// Its content's top left to (x, y).
    func move(id: UInt32, x: Int32, y: Int32) throws(WindowError)
    /// Asks its client for a new size (a configure).
    func resize(id: UInt32, width: UInt32, height: UInt32) throws(WindowError)
    /// Raised and focused.
    func top(id: UInt32) throws(WindowError)
    /// The list, bottom to top, with each window's app and role (views
    /// aren't windows here).
    func entries() -> [WindowEntry]
    /// Hides a window (Be's minimize; Deskbar's Hide all): not shown,
    /// hit or focused until `show` or `top`.
    func hide(id: UInt32) throws(WindowError)
    /// Shows a hidden window, raised and focused.
    func show(id: UInt32) throws(WindowError)
    /// Asks a window's client to close it (`closeRequested`).
    func close(id: UInt32) throws(WindowError)
    /// Zooms a window (its zoom box): to the screen, or back.
    func zoom(id: UInt32) throws(WindowError)
    /// The hidden windows' ids.
    func hidden() -> [UInt32]
    /// The list changed (a window opened, closed, moved, resized, retitled,
    /// or focus moved, or the workspace shown changed): the list now.
    /// Sent only to a connection that asked (`watch`), once for each ask.
    /// Changes close together come as one.
    @event func changed(_ windows: [WindowInfo])
    /// The workspaces, from 1.
    @since(9) func workspaces() -> [WorkspaceInfo]
    /// Shows workspace `number`.
    @since(9) func workspace(_ number: UInt32) throws(WindowError)
    /// Moves a window to workspace `number`, which it takes the mode of.
    @since(9) func send(id: UInt32, to number: UInt32) throws(WindowError)
    /// Workspace `number`'s mode. Both arrangements are kept: back to
    /// `space`, every window is where it was.
    @since(9) func setMode(_ number: UInt32, _ mode: WorkspaceMode) throws(WindowError)
    /// A verb for the shown workspace's layout (`focus next`, `swap`,
    /// ...), passed on after the reply; `invalid` if the workspace isn't
    /// tiled. A verb the layout refuses is counted in `status`.
    @since(9) func act(_ verb: String) throws(WindowError)
    /// Asks for one `changed`: at once if the list changed since this
    /// connection last heard (or opened), else at the next change.
    @since(16) func watch()
  }

  /// A layout's registration (`/svc/windows/layout`, for a client with
  /// `grant windows layout`).
  public protocol LayoutProvider {
    /// Gives Radharc a channel on which the layout serves `Layout`. One
    /// registered under a name already held replaces it.
    func register(layout: consuming Handle)
  }

  /// A layout for `tile` workspaces, called by Radharc. It holds no
  /// state: each call carries the workspace's windows in their order, the
  /// one focused and the parameters, which Radharc keeps.
  public protocol Layout {
    /// Its name, which workspaces choose it by.
    func name() -> String
    /// A frame (decorations included) for each window, in `area`.
    func arrange(area: Area, windows: [UInt32], focused: UInt32, params: String) -> [Area]
    /// A verb: the order, focus and parameters after it; `invalid` if the
    /// layout doesn't know it.
    func act(verb: String, windows: [UInt32], focused: UInt32, params: String) throws(WindowError) -> LayoutChange
    /// Another layout of its name registered and is used from now on: it
    /// finishes and exits, as a plug-in replaced does (plugin.replace).
    @since(11) func retire()
  }

  /// Global chords (`/svc/windows/shortcuts`, gated: a client with `grant
  /// windows shortcuts` the user allowed), matched by Radharc before
  /// focus and consumed: the focused window never sees them.
  public protocol Shortcuts {
    /// Registers `chord`: its id; `invalid` if another holder has it.
    func register(_ chord: Chord) throws(WindowError) -> UInt32
    func unregister(_ id: UInt32)
    @event func pressed(_ id: UInt32)
    /// As a window's `heard`, for presses: while 256 are unreported, one is kept for each chord.
    @since(17) @oneway func heard(events: UInt32)
  }

  /// Why `Capture` has no frame to give.
  public enum CaptureError: Int32, IPCErrorCode, Sendable {
    /// A trusted surface (the prompt, the lock screen) is up, or is in the
    /// image last presented (D111, D210).
    case secure = 1
    /// The output has presented no image yet.
    case nothing
    /// The channel holds as many frames as it may take.
    case busy
    /// The user revoked the grant.
    case denied
    /// No such output, or Radharc could not make the output's next image.
    case invalid
  }

  /// An output of the screen: its place in the desk, in device pixels.
  public struct CaptureOutput: Equatable, Sendable {
    public var index: UInt32
    public var x: Int32
    public var width: UInt32
    public var height: UInt32
    public init(index: UInt32, x: Int32, width: UInt32, height: UInt32) {
      self.index = index
      self.x = x
      self.width = width
      self.height = height
    }
  }

  /// A frame: the image an output presented, read only.
  public struct CaptureFrame: ~Copyable {
    /// The image's VMO: `stride` bytes a row, 32-bit words whose low 24 bits are 0xRRGGBB (the top byte is not
    /// defined), rows from the top.
    public var image: Handle
    public var width: UInt32
    public var height: UInt32
    public var stride: UInt32
    /// The frames the output had presented when this was, counting from 1.
    public var serial: UInt64
    public init(image: consuming Handle, width: UInt32, height: UInt32, stride: UInt32, serial: UInt64) {
      self.image = image
      self.width = width
      self.height = height
      self.stride = stride
      self.serial = serial
    }
  }

  /// The screen as the user sees it (`/svc/windows/capture`, gated: a client with `grant windows capture` the user
  /// allowed): each output's last presented image, handed over, never copied.
  ///
  /// A frame is read only and never changes: Radharc makes another image for its own use. The output shows it
  /// until its next present. A channel may take eight frames; asked again before the next present, an output
  /// gives the same image. No frame is given while the prompt or the lock screen is up, nor of an image drawn
  /// while one was (`secure`). Where the screen is the boot framebuffer, which has no image of Radharc's to hand
  /// over, the frame is the composed desk copied into pages of its own.
  public protocol Capture {
    /// The outputs, left to right.
    @since(15) func outputs() -> [CaptureOutput]
    /// The image `output` last presented. The output shows it until its next present; Radharc makes another for its
    /// own use, so the image never changes.
    @since(15) func frame(output: UInt32) throws(CaptureError) -> CaptureFrame
  }

  public protocol Handoff {
    /// The console moves into a window of `compositor`.
    func take(compositor: consuming Handle)
  }

  /// A role's colour, 0xAARRGGBB.
  public struct ThemeRole: Sendable {
    public var name: String
    public var color: UInt32
    public init(name: String, color: UInt32) {
      self.name = name
      self.color = color
    }
  }

  /// A material over a part's fill. Lengths and angles are IEEE 754
  /// single-precision bits.
  public struct ThemeMaterial: Sendable {
    /// 1 a gradient (`a` to `b` at angle `x`), 2 a bevel (`style` raised 0,
    /// inset 1 or groove 2, `x` wide), 3 a pattern (`style` stripes 0,
    /// checks 1 or dots 2, of `a` and `b`, `x` apart), 4 a shadow (`a`,
    /// offset by `x` and `y`, blurred over `z`).
    public var kind: UInt8
    public var style: UInt8
    public var a: UInt32
    public var b: UInt32
    public var x: UInt32
    public var y: UInt32
    public var z: UInt32
    public init(kind: UInt8, style: UInt8, a: UInt32, b: UInt32, x: UInt32, y: UInt32, z: UInt32) {
      self.kind = kind
      self.style = style
      self.a = a
      self.b = b
      self.x = x
      self.y = y
      self.z = z
    }
  }

  /// A class's style, resolved. Lengths are logical pixels and, like the
  /// size, line height and tracking, IEEE 754 single-precision bits.
  public struct ThemeStyle: Sendable {
    public var name: String
    public var fill: UInt32
    public var stroke: UInt32
    public var ink: UInt32
    public var border: UInt32
    public var radius: UInt32
    /// Corner cuts, a byte each from the top left, clockwise.
    public var cuts: UInt32
    public var glow: UInt32
    public var glowColor: UInt32
    /// display 0, body 1, mono 2, ui 3.
    public var font: UInt8
    public var weight: UInt16
    public var size: UInt32
    public var lineHeight: UInt32
    public var tracking: UInt32
    public var uppercase: Bool
    /// Top, right, bottom, left.
    public var padding: [UInt32]
    public var materials: [ThemeMaterial]
    public init(name: String, fill: UInt32, stroke: UInt32, ink: UInt32, border: UInt32, radius: UInt32,
                cuts: UInt32, glow: UInt32, glowColor: UInt32, font: UInt8, weight: UInt16, size: UInt32,
                lineHeight: UInt32, tracking: UInt32, uppercase: Bool, padding: [UInt32], materials: [ThemeMaterial])
    {
      self.name = name
      self.fill = fill
      self.stroke = stroke
      self.ink = ink
      self.border = border
      self.radius = radius
      self.cuts = cuts
      self.glow = glow
      self.glowColor = glowColor
      self.font = font
      self.weight = weight
      self.size = size
      self.lineHeight = lineHeight
      self.tracking = tracking
      self.uppercase = uppercase
      self.padding = padding
      self.materials = materials
    }
  }

  /// A typeface, for each font role in its order.
  public struct ThemeFace: Sendable {
    public var family: String
    public var weight: UInt16
    /// The width axis, a percentage of normal.
    public var width: UInt16
    public init(family: String, weight: UInt16, width: UInt16) {
      self.family = family
      self.weight = weight
      self.width = width
    }
  }

  /// A knob of the theme's (D108), as it is set.
  public struct ThemeKnob: Sendable {
    public var name: String
    /// role 0, choice 1, length 2, scale 3.
    public var kind: UInt8
    public var label: String
    public var defaultValue: String
    public var value: String
    public var options: [String]
    /// IEEE 754 double-precision bits.
    public var min: UInt64
    public var max: UInt64
    public init(name: String, kind: UInt8, label: String, defaultValue: String, value: String, options: [String],
                min: UInt64, max: UInt64)
    {
      self.name = name
      self.kind = kind
      self.label = label
      self.defaultValue = defaultValue
      self.value = value
      self.options = options
      self.min = min
      self.max = max
    }
  }

  /// The theme in force, resolved: what radharc(4)'s `theme/resolved`
  /// holds.
  public struct ResolvedTheme: Sendable {
    /// Raised by one at each change.
    public var generation: UInt64
    public var name: String
    public var title: String
    /// "" for none.
    public var variant: String
    /// The type's scale (IEEE 754 single-precision bits).
    public var textScale: UInt32
    public var roles: [ThemeRole]
    public var styles: [ThemeStyle]
    public var faces: [ThemeFace]
    public var knobs: [ThemeKnob]
    public init(generation: UInt64, name: String, title: String, variant: String, textScale: UInt32,
                roles: [ThemeRole], styles: [ThemeStyle], faces: [ThemeFace], knobs: [ThemeKnob])
    {
      self.generation = generation
      self.name = name
      self.title = title
      self.variant = variant
      self.textScale = textScale
      self.roles = roles
      self.styles = styles
      self.faces = faces
      self.knobs = knobs
    }
  }

  /// The resolved theme as it is kept: `theme/resolved` is one message,
  /// this event, read in place by whoever maps the file.
  public protocol ThemeFile {
    @event func resolved(_ theme: ResolvedTheme)
  }
}

// The list's entries compare their names as bytes: String's == needs the
// Unicode tables tier 0 doesn't link.
extension RadharcIPC.WindowInfo {
  public static func == (a: Self, b: Self) -> Bool {
    a.id == b.id && a.area == b.area && a.focused == b.focused && a.title.utf8.elementsEqual(b.title.utf8)
  }
}

extension RadharcIPC.WindowEntry {
  public static func == (a: Self, b: Self) -> Bool {
    a.id == b.id && a.area == b.area && a.focused == b.focused && a.desktop == b.desktop && a.panel == b.panel
      && a.title.utf8.elementsEqual(b.title.utf8) && a.app.utf8.elementsEqual(b.app.utf8)
  }
}

extension RadharcIPC.Opened {
  /// The window's channel, taken out (channels can't be duplicated, and a
  /// field of another module's ~Copyable struct can't be consumed alone).
  /// Duplicate the input ring and doorbell first if you need them.
  public consuming func takeWindow() -> Handle { window }
}

extension RadharcIPC.OpenedView {
  /// A window's opening as a view's, with its token.
  public init(opened: consuming RadharcIPC.Opened, token: consuming Handle) {
    self.init(window: opened.window, input: opened.input, doorbell: opened.doorbell, first: opened.first, token: token)
  }

  /// The view's channel taken out, and its token into `token` (duplicate
  /// the input and doorbell first). Neither can be duplicated, and a
  /// noncopyable tuple can't carry both.
  public consuming func takeWindow(token: inout Handle?) -> Handle {
    token = .some(self.token)
    return window
  }
}

extension RadharcIPC.WorkspaceInfo {
  public static func == (a: Self, b: Self) -> Bool {
    a.number == b.number && a.mode == b.mode && a.current == b.current && a.windows == b.windows
      && a.layout.utf8.elementsEqual(b.layout.utf8)
  }
}

extension RadharcIPC.LayoutChange {
  public static func == (a: Self, b: Self) -> Bool {
    a.order == b.order && a.focused == b.focused && a.params.utf8.elementsEqual(b.params.utf8)
  }
}
