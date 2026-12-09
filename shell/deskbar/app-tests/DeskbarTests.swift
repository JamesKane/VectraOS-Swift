// SPDX-License-Identifier: BSD-3-Clause

// Deskbar (deskbar(4)), hosted: the launcher's apps read, windows
// grouped into running apps, the VectraOS menu starting one, a running
// app's windows' menu, the panel's height following, the gauges read from
// /proc/cpu and Radharc's pacing, and the clock's place left for Radharc.
// VECTRAOS_DESKBAR_SAMPLE=FILE draws board 01's Deskbar through the app.

import DeskbarApp
import Foundation
import GlyphAtlas
import Kit
import OpenType
import Testing
import TextLayout
import UICore

@MainActor final class Host: DeskbarHost {
  var started: [String] = []
  var raised: [UInt32] = []
  var hidden: [UInt32] = [], shown: [UInt32] = [], closed: [UInt32] = []
  func start(_ service: String) { started.append(service) }
  func top(_ window: UInt32) { raised.append(window) }
  func hide(_ window: UInt32) { hidden.append(window) }
  func show(_ window: UInt32) { shown.append(window) }
  func close(_ window: UInt32) { closed.append(window) }
  var found = 0, opened: [(String, RecentKind)] = []
  func find() { found += 1 }
  func open(recent item: String, kind: RecentKind) { opened.append((item, kind)) }
  var shownWorkspaces: [Int] = []
  func workspace(_ n: Int) { shownWorkspaces.append(n) }
  var drawers = 0, locks = 0, restarts = 0, powerOffs = 0
  func drawer() { drawers += 1 }
  func lock() { locks += 1 }
  func restart() { restarts += 1 }
  func powerOff() { powerOffs += 1 }
}

let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
  .deletingLastPathComponent().deletingLastPathComponent().path

func shipped(_ name: String) throws -> Theme {
  try Theme.resolve(ThemeStack(theme: name, variant: nil)) { n in
    (try? Data(contentsOf: URL(filePath: "\(repository)/ui/theme/themes/\(n)"))).map { [UInt8]($0) }
  }
}

func storyboardFonts() throws -> Fonts {
  var fonts = Fonts()
  for (path, role, weight) in [("barlow-condensed/BarlowCondensed-Medium.ttf", FontRole.ui, 500),
                               ("ibm-plex-sans/IBMPlexSans-Regular.ttf", .body, 400),
                               ("ibm-plex-mono/IBMPlexMono-Regular.ttf", .mono, 400),
                               ("chakra-petch/ChakraPetch-Medium.ttf", .display, 500)] {
    let data = try #require(try? Data(contentsOf: URL(filePath: "\(repository)/data/fonts/\(path)")))
    fonts.add(try Font([UInt8](data)), role: role, weight: weight)
  }
  return fonts
}

/// A Deskbar and its runner, in the top right corner of a 1280 by 800
/// screen, as the host places it, so its menus have the room they have
/// there: to its left.
@MainActor func deskbar(scale: Float = 1, theme: String = "neon-tab") throws -> (Deskbar, Runner, Host) {
  let host = Host()
  let bar = Deskbar(host: host)
  let painter = Painter(theme: try shipped(theme), fonts: try storyboardFonts(), scale: scale,
                        cache: GlyphCache(coverageSize: 1024, fieldSize: 128))
  let width = Int32(Theme.cqw(15))
  let corner = Deskbar.corner(screenWidth: 1280, width: width)
  bar.place = (Float(corner.x), Float(corner.y), Float(width), 400, 1280, 800)
  return (bar, Runner(app: bar, painter: painter, width: Theme.cqw(15), height: 400), host)
}

let windows = [
  WindowItem(id: 1, title: "Taisce", app: "Tracker", focused: false, furniture: true),
  WindowItem(id: 2, title: "home", app: "Tracker", focused: true, furniture: false),
  WindowItem(id: 3, title: "Terminal", app: "Terminal", focused: false, furniture: false),
  WindowItem(id: 4, title: "Music", app: "Tracker", focused: false, furniture: false),
  WindowItem(id: 5, title: "Deskbar", app: "Deskbar", focused: false, furniture: true),
]

/// Presses the node labelled `label`: the first, or the last (a submenu's
/// item named as one of its parent's).
@MainActor func press(_ r: Runner, _ label: String, role: Role? = nil, last: Bool = false) async throws {
  let matches = r.ui.access.filter { $0.label == label && (role == nil || $0.role == role!) }
  let n = try #require(last ? matches.last : matches.first)
  let at = (n.x + n.width / 2, n.y + n.height / 2)
  r.frame(FrameInput(pointerX: at.0, pointerY: at.1))
  r.frame(FrameInput(pointerX: at.0, pointerY: at.1, down: true, pressed: true))
  r.frame(FrameInput(pointerX: at.0, pointerY: at.1, released: true))
  await r.settle()
  r.frame(FrameInput())
}

@Test func theLaunchersAppsAreRead() {
  #expect(AppEntry.parse("terminal\tTerminal\tstopped\ntracker\tTracker\trunning\nbad line\n") == [
    AppEntry(service: "terminal", name: "Terminal", running: false),
    AppEntry(service: "tracker", name: "Tracker", running: true),
  ])
}

@MainActor @Test func windowsAreGroupedIntoRunningApps() throws {
  let (bar, r, _) = try deskbar()
  bar.update(windows)
  #expect(bar.running.map(\.name) == ["Tracker", "Terminal"])
  #expect(bar.running[0].windows.map(\.id) == [2, 4] && bar.running[0].focused && !bar.running[1].focused)
  r.frame(FrameInput())
  #expect(r.ui.access.contains { $0.role == .button && $0.label == "Tracker" && $0.value == "2" })
  // The order apps were first seen in stays as windows come and go.
  bar.update([windows[2], windows[1]])
  #expect(bar.running.map(\.name) == ["Tracker", "Terminal"])
}

@MainActor @Test func theMenuStartsAnAppAndAppsRaiseTheirWindows() async throws {
  let (bar, r, host) = try deskbar()
  bar.apps = [AppEntry(service: "terminal", name: "Terminal", running: false),
              AppEntry(service: "tracker", name: "Tracker", running: true)]
  bar.update(windows)
  r.frame(FrameInput())
  let closed = bar.height(r.ui.painter)
  try await press(r, "VectraOS", role: .menu)
  #expect(bar.open == .apps && bar.height(r.ui.painter) == closed, "the menu is not in the panel")
  try await press(r, "Terminal", role: .menuItem)
  #expect(host.started == ["terminal"] && bar.open == nil)
  // An app's menu (Be's, M6l), its window chosen.
  try await press(r, "Terminal", role: .button)
  #expect(bar.open == .windows("Terminal"))
  try await press(r, "Terminal", role: .menuItem)
  #expect(host.raised == [3])
  try await press(r, "Tracker", role: .button)
  #expect(bar.open == .windows("Tracker"))
  try await press(r, "Music", role: .menuItem)
  #expect(host.raised == [3, 4] && bar.open == nil)
}

@MainActor @Test func theHeightFollowsTheRunningApps() throws {
  let (bar, r, _) = try deskbar()
  let empty = bar.height(r.ui.painter)
  bar.update(windows)
  #expect(bar.height(r.ui.painter) > empty)
}

@MainActor @Test func boardOnesDeskbar() throws {
  let scale: Float = 2
  let (bar, r, _) = try deskbar(scale: scale)
  bar.gauges = [Gauge(name: "Processor", fraction: 0.03, reading: "3%"), Gauge(name: "GPU", fraction: 0.42, reading: "42%")]
  bar.update([WindowItem(id: 2, title: "home", app: "Tracker", focused: true, furniture: false),
              WindowItem(id: 4, title: "Music", app: "Tracker", focused: false, furniture: false),
              WindowItem(id: 3, title: "Terminal", app: "Terminal", focused: false, furniture: false),
              WindowItem(id: 6, title: "Inbox", app: "Mail", focused: false, furniture: false)])
  r.ui.height = bar.height(r.ui.painter)
  r.frame(FrameInput())
  // The clock's place, at the tray's right, wide enough for "12:00 PM":
  // Radharc draws the time there.
  let clock = try #require(r.ui.access.first { $0.label == "Clock" })
  #expect(clock.width == Deskbar.clockWidth(r.ui.painter) && clock.x + clock.width <= Theme.cqw(15))
  #expect(clock.x > Theme.cqw(15) / 2 && clock.height > 0)
  // The gauges take their rows; off, the panel is shorter.
  let withGauges = bar.height(r.ui.painter)
  bar.gauges = []
  #expect(bar.height(r.ui.painter) < withGauges)
  bar.gauges = [Gauge(name: "Processor", fraction: 0.03, reading: "3%"), Gauge(name: "GPU", fraction: 0.42, reading: "42%")]
  guard let path = ProcessInfo.processInfo.environment["VECTRAOS_DESKBAR_SAMPLE"] else { return }
  var canvas = Canvas(width: Int(Theme.cqw(15) * scale), height: Int(r.ui.height * scale), color: 0x0A0A12)
  r.ui.painter.render(into: &canvas)
  var ppm = Array("P6\n\(canvas.width) \(canvas.height)\n255\n".utf8)
  for p in canvas.pixels { ppm += [UInt8(p >> 16 & 0xFF), UInt8(p >> 8 & 0xFF), UInt8(p & 0xFF)] }
  try Data(ppm).write(to: URL(filePath: path))
}

/// The bars don't resize with their readings: where the bar of a full gauge ends (the pixels that differ from an empty
/// one's), with the reading "3%" and with "100%".
@MainActor @Test func theBarsKeepTheirWidthWhateverTheReadings() throws {
  func barEnd(reading: String) throws -> Int {
    var canvases: [Canvas] = []
    for fraction in [Float(0), 1] {
      let (bar, r, _) = try deskbar()
      bar.gauges = [Gauge(name: "Processor", fraction: fraction, reading: reading)]
      r.ui.height = bar.height(r.ui.painter)
      r.frame(FrameInput())
      var canvas = Canvas(width: Int(Theme.cqw(15)), height: Int(r.ui.height), color: 0x0A0A12)
      r.ui.painter.render(into: &canvas)
      canvases.append(canvas)
    }
    var end = -1
    for i in canvases[0].pixels.indices where canvases[0].pixels[i] != canvases[1].pixels[i] {
      end = max(end, i % canvases[0].width)
    }
    return end
  }
  let narrow = try barEnd(reading: "3%"), wide = try barEnd(reading: "100%")
  #expect(narrow > 0 && narrow == wide, "a full bar ends in the same column for 3% and 100%")
}

// The gauges (D114), read from the files answered on change.

@Test func theGaugesReadTheirFiles() {
  #expect(Gauges.cpu("busy 3\n") == Gauge(name: "Processor", fraction: 0.03, reading: "3%"))
  #expect(Gauges.cpu("busy 100\n").fraction == 1 && Gauges.cpu("").reading == "—")
  // Memory: the share of the total that isn't free.
  #expect(Gauges.memory("total 1000\nfree 750\nwired 5\n") == Gauge(name: "Memory", fraction: 0.25, reading: "25%"))
  #expect(Gauges.memory("").reading == "—" && Gauges.memory("total 0\nfree 0\n").reading == "—" && Gauges.memory("total 10\nfree 30\n").fraction == 0)
  // The GPU's: a share of the time between two readings of its `load`.
  #expect(Gauges.gpu("busy 42\n") == Gauge(name: "GPU", fraction: 0.42, reading: "42%"))
  #expect(Gauges.gpu("").name == "GPU" && Gauges.gpu("").reading == "—" && Gauges.gpu("busy 250\n").fraction == 1)
  let first = try? #require(Gauges.load("busy 1000000000\nat 5000000000\n"))
  #expect(first?.busy == 1_000_000_000 && first?.at == 5_000_000_000)
  #expect(Gauges.load("busy 5\n") == nil && Gauges.load("") == nil)
  let a = (busy: Int64(1_000_000_000), at: Int64(5_000_000_000))
  #expect(Gauges.share(from: a, to: (busy: 1_250_000_000, at: 6_000_000_000)) == 25)
  #expect(Gauges.share(from: a, to: (busy: 2_000_000_000, at: 6_000_000_000)) == 100)
  #expect(Gauges.share(from: a, to: (busy: 1_000_000_000, at: 6_000_000_000)) == 0)
  // Time that didn't move, or a count that went back (the driver restarted): no share.
  #expect(Gauges.share(from: a, to: (busy: 2, at: 5_000_000_000)) == nil && Gauges.share(from: a, to: (busy: 7, at: 9_000_000_000)) == nil)
}

/// Preference apps (6b, as Be's): under the menu's Preferences submenu.
@MainActor @Test func preferenceAppsAreASubmenu() async throws {
  let (bar, r, host) = try deskbar()
  bar.apps = AppEntry.parse("terminal\tTerminal\tstopped\tapp\nprefs-keyboard\tKeyboard\tstopped\tpreferences\n"
    + "prefs-mouse\tMouse\tstopped\tpreferences\n")
  #expect(bar.ordinaryApps.map(\.name) == ["Terminal"] && bar.preferenceApps.map(\.name) == ["Keyboard", "Mouse"])
  r.frame(FrameInput())
  try await press(r, "VectraOS", role: .menu)
  #expect(r.ui.access.filter { $0.role == .menuItem }.map(\.label)
            == ["Find…", "Drawer", "Lock", "Recent documents", "Recent folders", "Recent applications", "Terminal",
                "Preferences", "Restart", "Shut down"])
  // A submenu cascades beside the menu, which stays.
  try await press(r, "Preferences", role: .menuItem)
  r.frame(FrameInput())
  #expect(bar.open == .apps)
  let items = r.ui.access.filter { $0.role == .menuItem }.map(\.label)
  #expect(items.suffix(2) == ["Keyboard", "Mouse"] && items.contains("Shut down"))
  try await press(r, "Mouse", role: .menuItem)
  #expect(host.started == ["prefs-mouse"] && bar.open == nil)
}

/// A test or a benchmark (manifest(6)'s `test`) is not in the menu, though
/// the launcher lists it; the rest are in order by name, letters' case aside.
@MainActor @Test func aTestAppIsNotInTheMenuAndTheRestAreSorted() async throws {
  let (bar, r, host) = try deskbar()
  bar.apps = AppEntry.parse("zed\tZed\tstopped\tapp\ngpu-test\tgpu-test\tstopped\ttest\nalpha\talpha\tstopped\tapp\n"
    + "Twenty\tTwenty\tstopped\ttest\nbeta\tBeta\tstopped\tapp\nprefs-b\tMouse\tstopped\tpreferences\n"
    + "prefs-a\tAppearance\tstopped\tpreferences\nvkmark\tvkmark\tstopped\ttest\n")
  #expect(bar.apps.filter(\.test).map(\.name) == ["gpu-test", "Twenty", "vkmark"])
  #expect(bar.ordinaryApps.map(\.name) == ["alpha", "Beta", "Zed"])
  #expect(bar.preferenceApps.map(\.name) == ["Appearance", "Mouse"])
  r.frame(FrameInput())
  try await press(r, "VectraOS", role: .menu)
  let labels = r.ui.access.filter { $0.role == .menuItem }.map(\.label)
  #expect(labels == ["Find…", "Drawer", "Lock", "Recent documents", "Recent folders", "Recent applications", "alpha", "Beta",
                     "Zed", "Preferences", "Restart", "Shut down"])
  #expect(!labels.contains("gpu-test") && !labels.contains("Twenty") && !labels.contains("vkmark"))
  // Asked for directly, the launcher would still start one: the host is
  // told what the menu doesn't list, by the same action.
  bar.closeMenu()
  r.frame(FrameInput())
  #expect(host.started.isEmpty)
}

/// An app of the volume the launcher refused for the libraries it was linked against (D202) is
/// listed with what to do, and starts nothing.
@MainActor @Test func anAppThatNeedsARebuildSaysSoAndIsDimmed() async throws {
  let (bar, r, host) = try deskbar()
  bar.apps = AppEntry.parse("old\tOld\trebuild\tapp\nok\tOk\tstopped\tapp\n")
  #expect(bar.apps.map(\.rebuild) == [true, false])
  let menu = bar.leafMenu(r.ui.painter.theme).filter { $0.action == "deskbar.start" }
  #expect(menu.map(\.label) == ["Ok", "Old (rebuild needed)"] && menu.map(\.dimmed) == [false, true])
  r.frame(FrameInput())
  try await press(r, "VectraOS", role: .menu)
  let labels = r.ui.access.filter { $0.role == .menuItem }.map(\.label)
  #expect(labels.contains("Old (rebuild needed)") && labels.contains("Ok"))
  #expect(host.started.isEmpty)
}

/// The menu opens beside the panel, at its left, never over it (Haiku's
/// DeskbarMenu): its frame, and each row's, are outside the panel's; its
/// submenus cascade further left, beside their parent.
@MainActor @Test(arguments: ["neon-tab", "platinum-indigo"]) func theMenuOpensBesideThePanel(_ theme: String) async throws {
  let (bar, r, _) = try deskbar(theme: theme)
  bar.apps = AppEntry.parse("terminal\tTerminal\tstopped\tapp\nprefs-mouse\tMouse\tstopped\tpreferences\n")
  bar.recent = [.documents: ["text/markdown\t/data/home/notes.md"], .folders: [], .apps: []]
  r.frame(FrameInput())
  let panel = Rect(x: 0, y: 0, width: Theme.cqw(15), height: r.ui.height)
  try await press(r, "VectraOS", role: .menu)
  func levels() -> [Rect] {
    r.ui.access.filter { $0.role == .menu && $0.label != "VectraOS" }.map { Rect(x: $0.x, y: $0.y, width: $0.width, height: $0.height) }
  }
  let menu = try #require(levels().first)
  #expect(menu.width > 0 && menu.x + menu.width <= panel.x, "the menu is left of the panel")
  #expect(r.ui.overlayArea.map { $0.x + $0.width <= panel.x + 3 } ?? false)
  for n in r.ui.access where n.role == .menuItem { #expect(n.x + n.width <= panel.x, "\(n.label) is outside the panel") }
  // Nothing of the panel is covered: its rows are where they were.
  #expect(r.ui.access.first { $0.label == "VectraOS" && $0.role == .menu }.map { $0.x >= panel.x } ?? false)
  // A submenu opens beside its parent, to the left of it (with Be's 2
  // pixels of overlap), at the height of its item.
  let parentItem = try #require(r.ui.access.first { $0.label == "Preferences" && $0.role == .menuItem })
  try await press(r, "Preferences", role: .menuItem)
  r.frame(FrameInput())
  let child = try #require(levels().dropFirst().first)
  #expect(child.x + child.width <= menu.x + 2 + 0.01, "the submenu is left of its parent")
  #expect(child.x + child.width > menu.x, "and touches it")
  #expect(child.y <= parentItem.y && child.y + child.height >= parentItem.y, "at the item's height")
  // A second level goes on the same way.
  let mouse = try #require(r.ui.access.first { $0.label == "Mouse" && $0.role == .menuItem })
  #expect(mouse.x + mouse.width <= menu.x + 2 + 0.01)
  // Each level is an overlay of its own, so each is a popup of its own (kit(2)): two, the submenu's not the
  // parent's, and what is between them, beside the parent above the submenu's top, is in neither (the one
  // rectangle round both would have shown its chrome).
  #expect(r.ui.overlayAreas.count == 2)
  let (parentArea, childArea) = (r.ui.overlayAreas[0], r.ui.overlayAreas[1])
  #expect(parentArea.x > childArea.x && childArea.y > parentArea.y, "the submenu is beside the parent and lower")
  let between = (x: childArea.x + childArea.width / 2, y: parentArea.y + 1)
  #expect(!parentArea.contains(between.x, between.y) && !childArea.contains(between.x, between.y))
  #expect(r.ui.overlayArea.map { $0.contains(between.x, between.y) } ?? false, "though the union holds it")
}

/// The panel opens flush in the corner: no margin above or at its right.
@MainActor @Test func thePanelSitsInTheCorner() {
  let c = Deskbar.corner(screenWidth: 1280, width: 192)
  #expect(c.x + 192 == 1280 && c.y == 0)
  #expect(Deskbar.corner(screenWidth: 1680, width: 192).x == 1488)
  // Its menu's origin: its own width left of the panel, a little below the top.
  let o = Deskbar.menuOrigin(width: 150)
  #expect(o.x == -150 && o.y == 3)
  #expect(Deskbar.menuOrigin(width: 150, top: 40).y == 43)
}

/// Be's app menu (M6l): an app's windows, a hidden one marked, then Hide
/// all, Show all and Close all; an app with only its desktop (Tracker) is
/// listed, its menu saying "No windows".
@MainActor @Test func anAppsMenuHidesShowsAndClosesItsWindows() async throws {
  let (bar, r, host) = try deskbar()
  bar.update([WindowItem(id: 1, title: "Taisce", app: "Tracker", focused: false, furniture: true, desktop: true),
              WindowItem(id: 3, title: "Terminal", app: "Terminal", focused: true, furniture: false),
              WindowItem(id: 7, title: "Terminal 2", app: "Terminal", focused: false, furniture: false, hidden: true),
              WindowItem(id: 5, title: "Deskbar", app: "Deskbar", focused: false, furniture: true)])
  #expect(bar.running.map(\.name) == ["Tracker", "Terminal"] && bar.running[0].windows.isEmpty)
  r.frame(FrameInput())
  #expect(r.ui.access.contains { $0.role == .button && $0.label == "Tracker" && $0.value == "0" })
  try await press(r, "Terminal", role: .button)
  #expect(r.ui.access.filter { $0.role == .menuItem }.map(\.label)
            == ["Terminal", "Terminal 2 (hidden)", "Hide all", "Show all", "Close all"])
  try await press(r, "Hide all", role: .menuItem)
  #expect(host.hidden == [3] && bar.open == nil)  // the hidden one stays
  try await press(r, "Terminal", role: .button)
  try await press(r, "Show all", role: .menuItem)
  #expect(host.shown == [3, 7])
  try await press(r, "Terminal", role: .button)
  try await press(r, "Close all", role: .menuItem)
  #expect(host.closed == [3, 7])
  // Tracker's: "No windows", which can't be chosen.
  try await press(r, "Tracker", role: .button)
  #expect(r.ui.access.filter { $0.role == .menuItem }.map(\.label) == ["No windows", "Hide all", "Show all", "Close all"])
  #expect(r.ui.access.contains { $0.label == "No windows" && $0.action < 0 })
  try await press(r, "No windows")
  #expect(bar.open == .windows("Tracker"))
}

/// Be's leaf menu (M6l): Find, and the Recent lists, each a submenu.
@MainActor @Test func theLeafMenuFindsAndOpensRecents() async throws {
  let (bar, r, host) = try deskbar()
  bar.apps = AppEntry.parse("terminal\tTerminal\tstopped\tapp\n")
  bar.recent = [.documents: ["text/markdown\t/data/home/notes.md"], .folders: [], .apps: ["terminal"]]
  r.frame(FrameInput())
  try await press(r, "VectraOS", role: .menu)
  try await press(r, "Find…", role: .menuItem)
  #expect(host.found == 1)
  try await press(r, "VectraOS", role: .menu)
  try await press(r, "Drawer", role: .menuItem)
  #expect(host.drawers == 1 && bar.open == nil)
  try await press(r, "VectraOS", role: .menu)
  try await press(r, "Lock", role: .menuItem)
  #expect(host.locks == 1 && bar.open == nil)
  // Restart and Shut down each ask the host once, and only their own.
  try await press(r, "VectraOS", role: .menu)
  try await press(r, "Restart", role: .menuItem)
  #expect(host.restarts == 1 && host.powerOffs == 0 && bar.open == nil)
  try await press(r, "VectraOS", role: .menu)
  try await press(r, "Shut down", role: .menuItem)
  #expect(host.restarts == 1 && host.powerOffs == 1 && bar.open == nil)
  try await press(r, "VectraOS", role: .menu)
  try await press(r, "Recent documents", role: .menuItem)
  r.frame(FrameInput())
  #expect(bar.open == .apps)
  #expect(r.ui.access.filter { $0.role == .menuItem }.last?.label == "notes.md")
  try await press(r, "notes.md", role: .menuItem)
  #expect(host.opened.map(\.0) == ["text/markdown\t/data/home/notes.md"] && bar.open == nil)
  try await press(r, "VectraOS", role: .menu)
  try await press(r, "Recent folders", role: .menuItem)
  r.frame(FrameInput())
  #expect(r.ui.access.contains { $0.label == "Nothing yet" && $0.action < 0 })
  bar.closeMenu()
  r.frame(FrameInput())
  try await press(r, "VectraOS", role: .menu)
  try await press(r, "Recent applications", role: .menuItem)
  r.frame(FrameInput())
  #expect(r.ui.access.filter { $0.role == .menuItem }.last?.label == "Terminal")
  try await press(r, "Terminal", role: .menuItem, last: true)
  #expect(host.opened.last?.0 == "terminal" && host.opened.last?.1 == .apps)
}

@MainActor @Test func theTrayShowsTheWorkspacesAndAClickSwitches() async throws {
  let (bar, r, host) = try deskbar()
  bar.workspaces = [WorkspaceItem(number: 1, tiled: true, current: true), WorkspaceItem(number: 2, tiled: false, current: false),
                    WorkspaceItem(number: 3, tiled: false, current: false), WorkspaceItem(number: 4, tiled: true, current: false)]
  r.frame(FrameInput())
  let buttons = r.ui.access.filter { $0.role == .button && $0.label.hasPrefix("Workspace ") }
  #expect(buttons.map { $0.value } == ["tile", "space", "space", "tile"])
  // Left of the clock, in the tray's row.
  let clock = try #require(r.ui.access.first { $0.label == "Clock" })
  #expect(buttons.allSatisfy { $0.x + $0.width <= clock.x && abs($0.y - clock.y) < 1 })
  try await press(r, "Workspace 2", role: .button)
  #expect(host.shownWorkspaces == [2])
}

// An app's own icon (manifest(6)'s `icon`, DB7): the launcher lists the file, the host reads it, and Deskbar
// draws it in the running apps and the menu; an app with none keeps the cube.

func icon(_ name: String) throws -> IconShape {
  try IconShape(file: [UInt8](try Data(contentsOf: URL(filePath: "\(repository)/ui/icons/files/\(name).icon"))))
}

/// The image quads of the last frame, top to bottom.
@MainActor func pictures(_ r: Runner) -> [UIQuad] {
  r.ui.painter.list.quads.filter { $0.kind == UIQuad.image }.sorted { $0.y < $1.y }
}

/// Where each of those is in the atlas: two quads with one picture share it.
func atlas(_ quads: [UIQuad]) -> [[UInt16]] { quads.map { [$0.atlasX, $0.atlasY] } }

@Test func theLaunchersAppsAreReadWithTheirIcons() {
  #expect(AppEntry.parse("tracker\ttracker\trunning\tservice\t\t/lib/icons/folder.icon\n"
    + "va\tVolume App\tstopped\tapp\t\t/data/apps/va/mine.icon\nplain\tPlain\tstopped\tapp\n") == [
    AppEntry(service: "tracker", name: "tracker", running: true, isService: true, icon: "/lib/icons/folder.icon"),
    AppEntry(service: "va", name: "Volume App", running: false, icon: "/data/apps/va/mine.icon"),
    AppEntry(service: "plain", name: "Plain", running: false),
  ])
}

@MainActor @Test func aRunningAppsRowHasItsOwnIconAndAnAppWithNoneKeepsTheCube() throws {
  let (bar, r, _) = try deskbar()
  bar.update(windows)
  r.frame(FrameInput())
  // No apps listed: the VectraOS menu's own cube, and a cube for each of Tracker and Terminal.
  let plain = atlas(pictures(r))
  #expect(plain.count == 3 && plain[1] == plain[2] && plain[0] != plain[1])
  bar.apps = AppEntry.parse("tracker\ttracker\trunning\tservice\t\t/lib/icons/folder.icon\n"
    + "terminal\tTerminal\tstopped\tapp\n")
  bar.setIcon("/lib/icons/folder.icon", try icon("folder"))
  r.frame(FrameInput())
  let drawn = atlas(pictures(r))
  // Tracker's row (the service `tracker`, its windows' app "Tracker") has the folder; Terminal has no icon and
  // keeps the cube.
  #expect(drawn.count == 3 && drawn[0] == plain[0] && drawn[1] != plain[1] && drawn[2] == plain[1])
  #expect(bar.hasIcon(forApp: "Tracker") && !bar.hasIcon(forApp: "Terminal") && !bar.hasIcon(forApp: "Mail"))
  // Pixels: the row's icon is not the cube's, and it draws something.
  var canvas = Canvas(width: Int(Theme.cqw(15)), height: Int(r.ui.height), color: 0x0A0A12)
  r.ui.painter.render(into: &canvas)
  let rows = pictures(r)
  func block(_ q: UIQuad) -> [UInt32] {
    var out: [UInt32] = []
    for y in Int(q.y)..<Int(q.y + q.height) {
      for x in Int(q.x)..<Int(q.x + q.width) { out.append(canvas.pixels[y * canvas.width + x]) }
    }
    return out
  }
  #expect(block(rows[1]) != block(rows[2]) && block(rows[1]).contains { $0 != 0x0A0A12 })
  // The file read again with the same shape is the same rendering; a changed file is a new one.
  let before = bar.icons[0].id
  bar.setIcon("/lib/icons/folder.icon", try icon("folder"))
  #expect(bar.icons[0].id == before)
  bar.setIcon("/lib/icons/folder.icon", try icon("terminal"))
  #expect(bar.icons[0].id != before)
  r.frame(FrameInput())
  #expect(atlas(pictures(r))[1] != drawn[1])
  // A file that wasn't an icon leaves the cube.
  bar.setIcon("/lib/icons/folder.icon", nil)
  r.frame(FrameInput())
  #expect(atlas(pictures(r)) == plain && !bar.hasIcon(forApp: "Tracker"))
}

@MainActor @Test func theMenuHasEachAppsIconAndAServiceIsNotInIt() async throws {
  let (bar, r, host) = try deskbar()
  bar.apps = AppEntry.parse("tracker\ttracker\trunning\tservice\t\t/lib/icons/folder.icon\n"
    + "inspector\tInspector\tstopped\tapp\t\t/lib/icons/inspector.icon\n"
    + "guide\tGuide\tstopped\tapp\t\t/lib/icons/missing.icon\n"
    + "prefs-mouse\tMouse\tstopped\tpreferences\t\t/lib/icons/preferences.icon\n")
  bar.setIcon("/lib/icons/folder.icon", try icon("folder"))
  bar.setIcon("/lib/icons/inspector.icon", try icon("inspector"))
  bar.setIcon("/lib/icons/preferences.icon", try icon("preferences"))
  #expect(bar.ordinaryApps.map(\.name) == ["Guide", "Inspector"] && bar.preferenceApps.map(\.name) == ["Mouse"])
  bar.update(windows)
  r.frame(FrameInput())
  let closed = atlas(pictures(r))
  #expect(closed.count == 3)
  try await press(r, "VectraOS", role: .menu)
  r.frame(FrameInput())
  let all = pictures(r)
  // The menu, left of the panel, has a picture for each of its apps: Guide (its file is missing: the cube, as
  // the row of an app with none), Inspector (its own).
  let menu = all.filter { $0.x < 0 }
  #expect(all.count == closed.count + 2 && menu.count == 2)
  #expect(atlas(menu)[0] == closed[2] && atlas(menu)[1] != closed[2])
  // Each is in its item's row, at its left.
  let items = r.ui.access.filter { $0.role == .menuItem && ($0.label == "Guide" || $0.label == "Inspector") }
  #expect(items.count == 2)
  for (item, picture) in zip(items, menu) {
    #expect(picture.x >= item.x && picture.x + picture.width <= item.x + item.width)
    #expect(picture.y >= item.y - 1 && picture.y + picture.height <= item.y + item.height + 1)
  }
  // The submenu's apps have theirs, and choosing one starts it.
  try await press(r, "Preferences", role: .menuItem)
  r.frame(FrameInput())
  #expect(pictures(r).count == all.count + 1)
  try await press(r, "Mouse", role: .menuItem)
  #expect(host.started == ["prefs-mouse"])
}

@Test func theCaptureFileNamesItsHolders() {
  #expect(Deskbar.holders("none\n") == [])
  #expect(Deskbar.holders("") == [])
  #expect(Deskbar.holders("shot\n") == ["shot"])
  #expect(Deskbar.holders("shot\nrecorder\n") == ["shot", "recorder"])
  #expect(Deskbar.holders("recorder") == ["recorder"])
}

@MainActor @Test func theCaptureLampShowsWhileSomeoneHoldsCapture() throws {
  let (bar, r, _) = try deskbar(scale: 2)
  r.ui.height = bar.height(r.ui.painter)
  r.frame(FrameInput())
  let without = bar.height(r.ui.painter)
  #expect(!r.ui.access.contains { $0.label == "Capture" })
  bar.capturing = ["shot", "recorder"]
  #expect(bar.lampText == "Capturing: shot, recorder")
  #expect(bar.height(r.ui.painter) > without)
  r.ui.height = bar.height(r.ui.painter)
  r.frame(FrameInput())
  let lamp = try #require(r.ui.access.first { $0.label == "Capture" })
  #expect(lamp.value == "Capturing: shot, recorder")
  bar.capturing = []
  #expect(bar.height(r.ui.painter) == without)
}
