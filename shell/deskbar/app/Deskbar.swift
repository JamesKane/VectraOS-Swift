// SPDX-License-Identifier: BSD-3-Clause

// Deskbar (deskbar(4), board 01): the VectraOS menu (Find, the Recent
// lists, the launcher's apps to start, the preference apps), the tray with
// the clock's place, which Radharc draws in (D114), and the workspaces'
// buttons (D116), the gauges, and the running apps (Radharc's windows grouped by the app each says it belongs
// to; the focused app bold), in the storyboard's
// Deskbar styles, as a Kit app in a panel. A click on a running app opens
// Be's menu of its windows. Its host feeds it the window list, the apps
// and the gauges, and sizes the panel to what it shows (`height`); its menus open
// beside it, outside its window (`menuOrigin`).

import Kit
import UICore

/// An app the launcher can start.
public struct AppEntry: Equatable, Sendable {
  public var service: String
  public var name: String
  public var running: Bool
  /// A preference app (the Preferences submenu's, as Be's).
  public var preferences: Bool
  /// A test or a benchmark (manifest(6)'s `test`): not in the menu.
  public var test: Bool
  /// A service that is no app but has an icon (Tracker, terminal): listed for
  /// the icon of its windows, never in a menu.
  public var isService: Bool
  /// Where the icon file is, in Deskbar's namespace; empty for none.
  public var icon: String
  /// The launcher refused its start for the libraries it was linked against (D202): shown, not startable.
  public var rebuild: Bool
  public init(service: String, name: String, running: Bool, preferences: Bool = false, test: Bool = false,
              isService: Bool = false, icon: String = "", rebuild: Bool = false)
  {
    self.rebuild = rebuild
    self.service = service
    self.name = name
    self.running = running
    self.preferences = preferences
    self.test = test
    self.isService = isService
    self.icon = icon
  }

  /// The launcher's `apps` leaf: "SERVICE<TAB>NAME<TAB>running|stopped
  /// <TAB>app|preferences|test|service[<TAB>ADDON[<TAB>ICON]]" a line (an
  /// add-on's label, M6l: Tracker's, empty where the line goes on to the
  /// icon file's path; a `service` is no app, and is listed for its icon).
  public static func parse(_ text: String) -> [AppEntry] {
    text.split(separator: "\n").compactMap { line in
      let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
      guard f.count >= 3 && f.count <= 6 else { return nil }
      return AppEntry(service: f[0], name: f[1], running: f[2] == "running", preferences: f.count >= 4 && f[3] == "preferences",
                      test: f.count >= 4 && f[3] == "test", isService: f.count >= 4 && f[3] == "service",
                      icon: f.count == 6 ? f[5] : "", rebuild: f[2] == "rebuild")
    }
  }
}

/// A window, as Deskbar needs it from Radharc's list.
public struct WindowItem: Equatable, Sendable {
  public var id: UInt32
  public var title: String
  public var app: String
  public var focused: Bool
  /// The desktop's, or a panel's: not a running app's window.
  public var furniture: Bool
  /// The desktop's (M6l): its app is listed even with no window open.
  public var desktop: Bool
  /// Hidden (M6l: Hide all; Radharc's `hidden`).
  public var hidden: Bool
  public init(id: UInt32, title: String, app: String, focused: Bool, furniture: Bool, desktop: Bool = false,
              hidden: Bool = false)
  {
    self.id = id
    self.title = title
    self.app = app
    self.focused = focused
    self.furniture = furniture
    self.desktop = desktop
    self.hidden = hidden
  }
}

/// A workspace, as Deskbar shows it: a button with its mode's letter.
public struct WorkspaceItem: Equatable, Sendable {
  public var number: Int
  public var tiled: Bool
  public var current: Bool
  public init(number: Int, tiled: Bool, current: Bool) {
    self.number = number
    self.tiled = tiled
    self.current = current
  }
}

/// A running app: its name and its windows, topmost last.
public struct RunningApp: Equatable, Sendable {
  public var name: String
  public var windows: [WindowItem]
  public var focused: Bool { windows.contains { $0.focused } }
}

/// What Deskbar asks of its host.
@MainActor public protocol DeskbarHost: AnyObject {
  /// Starts an app (the launcher's `start SERVICE`).
  func start(_ service: String)
  /// Raises and focuses a window (a hidden one shows again).
  func top(_ window: UInt32)
  /// Hides, shows or asks to close a window (M6l: an app's Hide all,
  /// Show all, Close all).
  func hide(_ window: UInt32)
  func show(_ window: UInt32)
  func close(_ window: UInt32)
  /// Be's leaf menu (M6l): Find (Tracker's query window), and a recent
  /// item opened (a document routed by its type, a folder by Tracker, an
  /// app started).
  func find()
  func open(recent item: String, kind: RecentKind)
  /// Shows workspace `n` (Radharc's).
  func workspace(_ n: Int)
  /// Opens or closes the drawer (notices').
  func drawer()
  /// Locks the screen (Radharc's).
  func lock()
  /// Restarts or powers off the machine (the launcher's `machine` grant).
  func restart()
  func powerOff()
}

/// Which Recent list (M6l).
public enum RecentKind: String, Sendable {
  case documents, folders, apps
}

@MainActor public final class Deskbar: App {
  public weak var host: DeskbarHost?
  public var apps: [AppEntry] = []
  /// The icons read from the apps' icon files, by the path in `AppEntry.icon`, each with the number that names
  /// it in the atlas (a changed file has a new one).
  public private(set) var icons: [(path: String, shape: IconShape, id: UInt32)] = []
  var nextIcon: UInt32 = 1 << 16
  public private(set) var running: [RunningApp] = []
  /// The gauges: Processor and GPU; none while they're off.
  public var gauges: [Gauge] = []
  /// Radharc's workspaces, a button each in the tray.
  public var workspaces: [WorkspaceItem] = []
  /// The programs holding `capture` now, in the order they came: the lamp is lit while there is one (D175, D210).
  public var capturing: [String] = []

  /// The names in `/svc/windows/capturing`: a line each, or `none`.
  nonisolated public static func holders(_ text: String) -> [String] {
    var out: [String] = []
    var name = ""
    for c in text.unicodeScalars {
      if c == "\n" {
        if !name.isEmpty, !(out.isEmpty && name == "none") { out.append(name) }
        name = ""
      } else {
        name.unicodeScalars.append(c)
      }
    }
    if !name.isEmpty { out.append(name) }
    return out
  }

  /// The lamp's words: who is capturing.
  public var lampText: String {
    var s = "Capturing: "
    for (i, n) in capturing.enumerated() {
      if i > 0 { s += ", " }
      s += n
    }
    return s
  }

  /// The clock's width: room for the longest time it shows, in its style.
  public static func clockWidth(_ painter: Painter) -> Float {
    painter.measure("12:00 PM", painter.theme.style("deskbar.clock")).rounded(.up)
  }
  /// The menu open: the apps', or a running app's windows'. It opens
  /// beside the panel, at its left (`menuOrigin`), with its submenus
  /// cascading beside it.
  public private(set) var open: Menu?
  public enum Menu: Equatable, Sendable {
    case apps
    case windows(String)
  }

  /// Where the panel is on the screen and how big the screen is, as the
  /// host knows it: how far a menu may go past the panel's edges.
  public var place: (x: Float, y: Float, width: Float, height: Float, screenWidth: Float, screenHeight: Float)?
  public var room: (left: Float, top: Float, right: Float, bottom: Float) {
    guard let p = place else { return (0, 0, 0, 0) }
    return (max(p.x, 0), max(p.y, 0), max(p.screenWidth - p.x - p.width, 0), max(p.screenHeight - p.y - p.height, 0))
  }

  /// The icon read from the file at `path` (`AppEntry.icon`), or none (nil: the file wasn't there or wasn't an icon).
  /// The same shape again keeps its number.
  public func setIcon(_ path: String, _ shape: IconShape?) {
    let at = icons.firstIndex { $0.path == path }
    guard let shape else {
      if let at { icons.remove(at: at) }
      return
    }
    if let at, icons[at].shape == shape { return }
    nextIcon += 1
    let entry = (path: path, shape: shape, id: nextIcon)
    if let at { icons[at] = entry } else { icons.append(entry) }
  }

  /// The entry whose windows are called `name`: an app of that name, else the app or service of that name or
  /// service name in any case (Tracker's windows are "Tracker", its service `tracker`).
  func entry(forApp name: String) -> AppEntry? {
    if let e = apps.first(where: { !$0.isService && $0.name == name }) { return e }
    let lower = name.lowercased()
    return apps.first { $0.name.lowercased() == lower || $0.service.lowercased() == lower }
  }

  /// Whether the app whose windows are called `name` has an icon of its own, read.
  public func hasIcon(forApp name: String) -> Bool {
    guard let e = entry(forApp: name), !e.icon.isEmpty else { return false }
    return icons.contains { $0.path == e.icon }
  }

  /// An app's icon: its own, from its icon file, in the ink with the focus colour for its emblem; the cube
  /// for an app with none (or whose file isn't an icon).
  public func iconRef(forApp name: String, _ t: Theme) -> IconRef {
    if let e = entry(forApp: name), let i = icons.first(where: { $0.path == e.icon }) {
      return IconRef(name, shape: i.shape, id: i.id, color: t.color("ink"), emblem: t.color("focus"))
    }
    return IconRef("cube", color: t.color("ink"))
  }

  /// Where the panel opens: flush in the screen's top right corner, which
  /// is the easiest place to hit (Fitts's law), with no margin round it.
  public static func corner(screenWidth: Int32, width: Int32) -> (x: Int32, y: Int32) {
    (screenWidth - width, 0)
  }

  /// A menu's top left in the panel's coordinates: Haiku's DeskbarMenu
  /// puts the menu at the bar's left edge less its own width, a little
  /// below the bar's top (`ScreenLocation`), never over the bar. `top` is
  /// where the item is, for a running app's menu.
  public static func menuOrigin(width: Float, top: Float = 0) -> (x: Float, y: Float) {
    (-width, top + 3)
  }

  /// What was opened lately (Settings' `Recent`, read by the host):
  /// documents as "TYPE<TAB>PATH", folders as paths, apps as services.
  public var recent: [RecentKind: [String]] = [:]

  /// A recent item's label: a path's last name, an app's name.
  public func label(_ item: String, _ kind: RecentKind) -> String {
    switch kind {
    case .apps: return apps.first { $0.service == item }?.name ?? item
    case .documents, .folders:
      let path = item.split(separator: "\t").last.map(String.init) ?? item
      return path.split(separator: "/").last.map(String.init) ?? path
    }
  }

  /// The VectraOS menu (Be's leaf menu): Find, the drawer, Lock, the
  /// Recent lists (submenus, a rule before them), the apps, Preferences
  /// (a submenu), Restart and Shut down.
  public func leafMenu(_ theme: Theme) -> [MenuItem] {
    var out = [MenuItem("deskbar.find"), MenuItem("deskbar.drawer"), MenuItem("deskbar.lock")]
    for (n, (kind, label)) in [(RecentKind.documents, "Recent documents"), (.folders, "Recent folders"),
                               (.apps, "Recent applications")].enumerated() {
      out.append(.submenu(label, ruleBefore: n == 0, holds: ["deskbar.recent"]) { [self] in recentMenu(kind) })
    }
    for (n, a) in ordinaryApps.enumerated() {
      out.append(MenuItem("deskbar.start", label: a.rebuild ? a.name + " (rebuild needed)" : a.name, arguments: [.string(a.service)],
                          dimmed: a.rebuild, ruleBefore: n == 0, icon: iconRef(forApp: a.name, theme)))
    }
    if !preferenceApps.isEmpty {
      out.append(.submenu("Preferences", ruleBefore: true, holds: ["deskbar.start"]) { [self] in
        preferenceApps.map {
          MenuItem("deskbar.start", label: $0.rebuild ? $0.name + " (rebuild needed)" : $0.name, arguments: [.string($0.service)],
                   dimmed: $0.rebuild, icon: iconRef(forApp: $0.name, theme))
        }
      })
    }
    out.append(MenuItem("deskbar.restart", ruleBefore: true))
    out.append(MenuItem("deskbar.shutdown"))
    return out
  }

  /// A Recent list's items, or "Nothing yet".
  public func recentMenu(_ kind: RecentKind) -> [MenuItem] {
    let items = recent[kind] ?? []
    if items.isEmpty { return [MenuItem("deskbar.recent", label: "Nothing yet", dimmed: true)] }
    return items.map { MenuItem("deskbar.recent", label: label($0, kind), arguments: [.string(kind.rawValue), .string($0)]) }
  }

  /// The menu's apps, and the Preferences submenu's, each by name: a test
  /// or a benchmark (manifest(6)'s `test`) is in neither, though the
  /// launcher starts it when asked.
  public var ordinaryApps: [AppEntry] { Self.byName(apps.filter { !$0.preferences && !$0.test && !$0.isService }) }
  public var preferenceApps: [AppEntry] { Self.byName(apps.filter { $0.preferences && !$0.test && !$0.isService }) }

  /// Names in order, letters' case aside, then as written, then by service.
  static func byName(_ list: [AppEntry]) -> [AppEntry] {
    list.sorted { a, b in
      let x = a.name.lowercased(), y = b.name.lowercased()
      if x != y { return x < y }
      return a.name != b.name ? a.name < b.name : a.service < b.service
    }
  }

  public init(host: DeskbarHost?) { self.host = host }

  public var title: String { "Deskbar" }

  /// Radharc's windows, bottom to top: grouped into running apps, in the
  /// order each first appeared (Deskbar's own and the furniture apart;
  /// windows without an app go under their title). An app whose desktop
  /// is up is running with no window open (M6l: Tracker, "No windows").
  public func update(_ windows: [WindowItem]) {
    var out: [RunningApp] = []
    for w in windows where w.desktop && !w.app.isEmpty && !out.contains(where: { $0.name == w.app }) {
      out.append(RunningApp(name: w.app, windows: []))
    }
    for w in windows where !w.furniture {
      let name = w.app.isEmpty ? w.title : w.app
      if let i = out.firstIndex(where: { $0.name == name }) { out[i].windows.append(w) } else {
        out.append(RunningApp(name: name, windows: [w]))
      }
    }
    // Keep the order apps were first seen in.
    let known = running.map { $0.name }
    out.sort { a, b in
      let ia = known.firstIndex(of: a.name) ?? Int.max, ib = known.firstIndex(of: b.name) ?? Int.max
      return ia < ib
    }
    running = out
    if case .windows(let name)? = open, !running.contains(where: { $0.name == name }) { open = nil }
  }

  public var actions: [ActionHandler] {
    [
      ActionHandler(Action("deskbar.start", label: "Start", arguments: [ActionArgument("service", .string)],
                           gesture: "the VectraOS menu")) { [self] i in
        if case .string(let s)? = i.arguments.first { host?.start(s) }
      },
      // Be's leaf menu (M6l).
      ActionHandler(Action("deskbar.find", label: "Find…", gesture: "the VectraOS menu")) { [self] _ in host?.find() },
      ActionHandler(Action("deskbar.drawer", label: "Drawer", gesture: "the VectraOS menu")) { [self] _ in host?.drawer() },
      ActionHandler(Action("deskbar.lock", label: "Lock", gesture: "the VectraOS menu")) { [self] _ in host?.lock() },
      ActionHandler(Action("deskbar.restart", label: "Restart", gesture: "the VectraOS menu")) { [self] _ in host?.restart() },
      ActionHandler(Action("deskbar.shutdown", label: "Shut down", gesture: "the VectraOS menu")) { [self] _ in host?.powerOff() },
      ActionHandler(Action("deskbar.recent", label: "Open", arguments: [ActionArgument("kind", .string),
                                                                         ActionArgument("item", .string)],
                           gesture: "a Recent menu")) { [self] i in
        guard i.arguments.count == 2, case .string(let k) = i.arguments[0], let kind = RecentKind(rawValue: k),
          case .string(let item) = i.arguments[1]
        else { return }
        host?.open(recent: item, kind: kind)
      },
      ActionHandler(Action("deskbar.top", label: "Show", arguments: [ActionArgument("window", .int)],
                           gesture: "a running app's menu")) { [self] i in
        if case .int(let w)? = i.arguments.first { host?.top(UInt32(w)) }
      },
      // Be's app menu (M6l): every window of the app at once.
      ActionHandler(Action("deskbar.hideAll", label: "Hide all", arguments: [ActionArgument("app", .string)],
                           gesture: "a running app's menu")) { [self] i in
        for w in windows(i) where !w.hidden { host?.hide(w.id) }
      },
      ActionHandler(Action("deskbar.showAll", label: "Show all", arguments: [ActionArgument("app", .string)],
                           gesture: "a running app's menu")) { [self] i in
        for w in windows(i) { host?.show(w.id) }
      },
      ActionHandler(Action("deskbar.closeAll", label: "Close all", arguments: [ActionArgument("app", .string)],
                           gesture: "a running app's menu")) { [self] i in
        for w in windows(i) { host?.close(w.id) }
      },
      ActionHandler(Action("deskbar.workspace", label: "Workspace", arguments: [ActionArgument("number", .int)],
                           gesture: "the tray's workspace buttons")) { [self] i in
        if case .int(let n)? = i.arguments.first { host?.workspace(Int(n)) }
      },
      // "No windows": shown, never chosen.
      ActionHandler(Action("deskbar.noWindows", label: "No windows", gesture: "a running app's menu")) { _ in },
    ]
  }

  /// The windows of the app an invocation names.
  func windows(_ i: Invocation) -> [WindowItem] {
    guard case .string(let name)? = i.arguments.first else { return [] }
    return running.first { $0.name == name }?.windows ?? []
  }

  /// A running app clicked: its menu (Be's: its windows, then Hide all,
  /// Show all, Close all).
  public func pick(_ app: RunningApp) {
    open = open == .windows(app.name) ? nil : .windows(app.name)
  }

  /// A running app's menu: each window (a hidden one marked), or "No
  /// windows", then Hide all, Show all and Close all; the items, their
  /// labels and arguments, and where the rule goes.
  public func appMenu(_ name: String)
    -> (items: [String], labels: [String], arguments: [[ActionValue]], rule: Int, dimmed: [Int])
  {
    let ws = running.first { $0.name == name }?.windows ?? []
    var items = ws.isEmpty ? ["deskbar.noWindows"] : Array(repeating: "deskbar.top", count: ws.count)
    var labels = ws.isEmpty ? ["No windows"] : ws.map { $0.hidden ? $0.title + " (hidden)" : $0.title }
    var arguments: [[ActionValue]] = ws.isEmpty ? [[]] : ws.map { [.int(Int64($0.id))] }
    let rule = items.count
    items += ["deskbar.hideAll", "deskbar.showAll", "deskbar.closeAll"]
    labels += ["Hide all", "Show all", "Close all"]
    arguments += Array(repeating: [.string(name)], count: 3)
    return (items, labels, arguments, rule, ws.isEmpty ? [0] : [])
  }

  public func toggleApps() { open = open == .apps ? nil : .apps }
  public func closeMenu() { open = nil }

  // MARK: Sizes

  static let c = Theme.cqw

  /// The panel's height: its rows. A menu is not in it: it opens beside
  /// the panel, in a popup of its own.
  public func height(_ painter: Painter) -> Float {
    let t = painter.theme
    let menu = t.style("deskbar.menu"), tray = t.style("deskbar.tray"), a = t.style("deskbar.app")
    let menuH = menu.padding.top + painter.lineHeight(menu) + menu.padding.bottom
    let trayH = tray.padding.top + Self.c(1.6) + tray.padding.bottom
    let rowH = a.padding.top + painter.lineHeight(a) + a.padding.bottom
    var h = 2 + menuH + 1 + trayH
    if !capturing.isEmpty { h += 1 + rowH }
    if !gauges.isEmpty { h += 1 + DeskbarView.gaugesHeight(gauges.count, painter) }
    if !running.isEmpty { h += 1 + Float(running.count) * rowH + 2 * Self.c(0.3) }
    return h
  }

  /// A running app's menu as entries: its windows, a rule, Hide all, Show
  /// all and Close all.
  public func appMenuEntries(_ name: String) -> [MenuItem] {
    let m = appMenu(name)
    return m.items.enumerated().map { n, action in
      MenuItem(action, label: m.labels[n], arguments: m.arguments[n], dimmed: m.dimmed.contains(n), ruleBefore: n == m.rule)
    }
  }

  /// The menus' actions, for the frames where no menu is open: each is
  /// reachable (by `holds` where a submenu has it).
  func reachableMenu() -> [MenuItem] {
    ["deskbar.start", "deskbar.find", "deskbar.drawer", "deskbar.lock", "deskbar.restart", "deskbar.shutdown"]
      .map { MenuItem($0) } + [MenuItem.submenu("Recent", holds: ["deskbar.recent"]) { [] }]
  }

  public var body: Group { DeskbarView(bar: self) }
}

struct DeskbarView: View {
  let bar: Deskbar

  @MainActor func build(_ c: inout BuildContext, id: String) {
    let b = bar
    let theme = c.ui.theme
    let cq = Theme.cqw
    // Menus open beside the panel, outside its window.
    c.ui.overlayRoom = b.room
    c.ui.open("bar", class: "deskbar.body", width: .percent(1), height: .children(), axis: .vertical, flags: [.background])
    // VectraOS: the apps' menu.
    let m = c.ui.open("menu", class: "deskbar.menu", width: .percent(1), height: .children(), axis: .horizontal,
                      flags: [.clickable, .focusable])
    c.ui.accessible(.menu, label: "VectraOS")
    let icon = cq(1.6)
    c.ui.custom("cube", width: .pixels(icon + cq(0.6)), height: .pixels(icon)) { p, r in
      p.icon("cube", r.x, r.y, size: icon, color: theme.color("focus"))
    }
    c.ui.box("name", class: "deskbar.menu.text", text: "VectraOS", flags: [.text])
    c.ui.close()
    if m.pressed || (m.clicked && !c.ui.frameInput.released) { b.toggleApps() }
    c.ui.box("rule1", class: "deskbar.rule", width: .percent(1), height: .pixels(1), flags: [.background])
    // The tray: the clock's place, which Radharc draws in (D114): its host
    // gives Radharc where it was laid out (the "Clock" node's place).
    c.ui.open("tray", class: "deskbar.tray", width: .percent(1), height: .children(), axis: .horizontal)
    // The workspaces (D116): a button each, its number and a miniature of
    // its layout (tiled windows, or windows placed freely); the one shown
    // is pressed in.
    for w in b.workspaces {
      let style = theme.style(w.current ? "deskbar.workspace.on" : "deskbar.workspace")
      let number = "\(w.number)", tiled = w.tiled
      let k = c.ui.custom("workspace.\(w.number)", class: w.current ? "deskbar.workspace.on" : "deskbar.workspace",
                          width: .pixels(DeskbarView.workspaceWidth), height: .pixels(icon),
                          flags: [.clickable, .background, .focusable]) { p, r in
        DeskbarView.drawWorkspace(&p, r, number: number, tiled: tiled, style)
      }
      c.ui.accessible(.button, label: "Workspace \(w.number)", value: w.tiled ? "tile" : "space")
      if k.clicked { b.host?.workspace(w.number) }
      c.ui.box("workspace.\(w.number).gap", width: .pixels(2), height: .pixels(0))
    }
    c.ui.spacer("gap")
    c.ui.box("clock", width: .pixels(Deskbar.clockWidth(c.ui.painter)), height: .pixels(icon))
    c.ui.accessible(.label, label: "Clock")
    c.ui.close()
    // The capture lamp (D175): lit while any program holds `capture`, naming it.
    if !b.capturing.isEmpty {
      c.ui.box("rule4", class: "deskbar.rule", width: .percent(1), height: .pixels(1), flags: [.background])
      let style = theme.style("deskbar.app")
      let line = c.ui.painter.lineHeight(style)
      let color = theme.color("alert")
      c.ui.open("lamp", class: "deskbar.app", width: .percent(1), height: .children(), axis: .horizontal)
      c.ui.accessible(.label, label: "Capture", value: b.lampText)
      c.ui.custom("lamp.dot", width: .pixels(cq(0.9)), height: .pixels(line)) { p, r in
        let d = (r.height / 2).rounded()
        p.fill(r.x + 2, r.y + ((r.height - d) / 2).rounded(), d, d, color)
      }
      c.ui.box("lamp.text", class: "deskbar.app.text", text: b.lampText, height: .pixels(line), flags: [.text])
      c.ui.close()
    }
    // The gauges, as Chrome draws board 01's.
    if !b.gauges.isEmpty {
      c.ui.box("rule3", class: "deskbar.rule", width: .percent(1), height: .pixels(1), flags: [.background])
      let gauges = b.gauges
      c.ui.custom("gauges", width: .percent(1), height: .pixels(DeskbarView.gaugesHeight(gauges.count, c.ui.painter))) {
        p, r in DeskbarView.drawGauges(gauges, r, &p)
      }
      for g in gauges { c.ui.accessible(.label, label: g.name, value: g.reading) }
    }
    // The running apps.
    if !b.running.isEmpty {
      c.ui.box("rule2", class: "deskbar.rule", width: .percent(1), height: .pixels(1), flags: [.background])
      c.ui.open("apps", width: .percent(1), height: .children(), axis: .vertical)
      c.ui.box("top", width: .pixels(0), height: .pixels(cq(0.3)))
      for app in b.running {
        let style = app.focused ? "deskbar.app.on" : "deskbar.app"
        let s = c.ui.open("app." + app.name, class: style, width: .percent(1), height: .children(), axis: .horizontal,
                          flags: [.clickable, .focusable])
        c.ui.accessible(.button, label: app.name, value: "\(app.windows.count)")
        // Each part as tall as the row's line, its text centred in it.
        let line = c.ui.painter.lineHeight(c.ui.theme.style(style))
        let ref = b.iconRef(forApp: app.name, theme)
        let size = cq(1.35)
        c.ui.custom("icon", width: .pixels(size + cq(0.4)), height: .pixels(line)) { p, r in
          p.icon(ref, r.x, r.y + (r.height - size) / 2, size: size)
        }
        // (No count: its menu has the windows.)
        c.ui.box("name", class: style + ".text", text: app.name, height: .pixels(line), flags: [.text])
        c.ui.close()
        if s.clicked { b.pick(app) }
      }
      c.ui.box("bottom", width: .pixels(0), height: .pixels(cq(0.3)))
      c.ui.close()
    }
    c.ui.close()
    // The open menu, beside the panel at its left (Haiku's DeskbarMenu):
    // the VectraOS menu at the panel's top, a running app's by its row.
    switch b.open {
    case .apps?:
      let entries = b.leafMenu(theme)
      let at = Deskbar.menuOrigin(width: c.ui.menuWidth(entries))
      let closed = c.ui.menu("appsMenu", shown: true, at: at, entries: entries, hasDefault: false, leftward: true)
      if closed && b.open == .apps { b.closeMenu() }
    case .windows(let name)?:
      let entries = b.appMenuEntries(name)
      let row = c.ui.rect("app." + name, in: UI.key("apps", in: UI.key("bar", in: UI.key("#root"))))
      let at = Deskbar.menuOrigin(width: c.ui.menuWidth(entries), top: row?.y ?? 0)
      let closed = c.ui.menu("windowsMenu", shown: true, at: at, entries: entries, hasDefault: false, leftward: true)
      if closed { b.closeMenu() }
    case nil:
      _ = c.ui.menu("appsMenu", shown: false, at: (0, 0), entries: b.reachableMenu(), hasDefault: false)
      _ = c.ui.menu("windowsMenu", shown: false, at: (0, 0),
                    items: ["deskbar.top", "deskbar.hideAll", "deskbar.showAll", "deskbar.closeAll", "deskbar.noWindows"])
    }
  }

  /// A workspace button's width: its number and the layout's miniature.
  static var workspaceWidth: Float { Theme.cqw(2) }

  /// A workspace's number at the button's left, and at its right a
  /// miniature of its layout: tiled windows (one master, two beside it)
  /// or windows placed freely (two overlapping).
  nonisolated static func drawWorkspace(_ p: inout Painter, _ r: Rect, number: String, tiled: Bool, _ s: Style) {
    let lh = p.lineHeight(s)
    p.text(number, r.x + 4, r.y + (r.height - lh) / 2, s)
    let gx = (r.x + r.width - 11).rounded(), gy = (r.y + (r.height - 9) / 2).rounded()
    let ink = s.ink
    if tiled {
      p.fill(gx, gy, 5, 9, ink)
      p.fill(gx + 6, gy, 4, 4, ink)
      p.fill(gx + 6, gy + 5, 4, 4, ink)
    } else {
      p.fill(gx, gy, 7, 5, (ink & 0x00FF_FFFF) | 0x8000_0000)
      p.fill(gx + 3, gy + 4, 7, 5, ink)
    }
  }

  nonisolated static func gaugesHeight(_ n: Int, _ p: Painter) -> Float {
    let g = p.theme.style("gauge")
    return g.padding.top + Float(n) * p.lineHeight(g) + Float(max(n - 1, 0)) * Theme.cqw(0.35) + g.padding.bottom
  }

  /// Each gauge's name, bar and reading: the name, then the bar (its
  /// height `gauge.bar`'s top padding, or half the line's if the theme
  /// sets none), then the reading at the right.
  nonisolated static func drawGauges(_ gauges: [Gauge], _ r: Rect, _ p: inout Painter) {
    let t = p.theme
    let g = t.style("gauge"), barStyle = t.style("gauge.bar"), value = t.style("gauge.value")
    let rowH = p.lineHeight(g), gap = Theme.cqw(0.35)
    let barH = barStyle.padding.top > 0 ? barStyle.padding.top : (rowH / 2).rounded()
    // The names share one column, as wide as the longest (or what the theme asks).
    var column = barStyle.padding.left
    for gauge in gauges { column = max(column, p.measure(gauge.name, g)) }
    // The readings share one, as wide as the widest of "100%" and any: a reading that grows under load doesn't move the bars.
    var readings = p.measure("100%", value)
    for gauge in gauges { readings = max(readings, p.measure(gauge.reading, value)) }
    var y = r.y + g.padding.top
    for gauge in gauges {
      p.text(gauge.name, r.x + g.padding.left, y, g)
      let w = readings
      let own = p.measure(gauge.reading, value)
      p.text(gauge.reading, r.x + r.width - g.padding.right - own, y, value)
      let bx = r.x + g.padding.left + column + Theme.cqw(0.4)
      let bw = max(0, r.x + r.width - g.padding.right - w - Theme.cqw(0.4) - bx)
      let by = y + ((rowH - barH) / 2).rounded()
      p.fill(bx, by, bw, barH, barStyle.fill)
      p.fill(bx, by, bw * min(max(gauge.fraction, 0), 1), barH, barStyle.ink)
      y += rowH + gap
    }
  }
}
