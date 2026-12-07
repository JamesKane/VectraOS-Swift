// SPDX-License-Identifier: BSD-3-Clause

// Actions, declared once (M6i part 4, sdk.md §10): an action has a name,
// a label, an optional default key binding and its arguments' types, and
// from that one declaration the kit gives
//
// - a control (`button(action:)`) or a menu item (`menu`) for the
//   pointer, labelled with the action's label, the item showing its key;
// - its key binding, matched against the frame's keys (rebindable:
//   `rebind`);
// - keyboard focus for its control: Tab and Shift-Tab move focus through
//   every focusable box in the order built, and Enter or Space activates
//   the focused control;
// - an entry in the app's scripting schema (`actions`, `perform` with
//   typed arguments);
// - an action in the accessibility tree (Accessibility.swift).
//
// Every route ends in an invocation, taken once by whoever handles it
// (`take`; a control takes its own). One made during a frame's build (a
// click) after its handler already looked is kept for the next frame, and
// `pending` says to run one at once; one nobody takes in a whole frame is
// dropped.
//
// An action with neither a control nor a menu item is reported
// (`unreachable`, the SDK's debug builds print it) unless it names the
// pointer gesture that reaches the same result. A menu's items count as
// reached while it is closed: the menu is built with its items either
// way.

import AccessTree

/// An argument's type, in the scripting schema.
public enum ArgumentType: UInt8, Sendable {
  case bool, int, double, string
}

/// An argument's value.
public enum ActionValue: Equatable, Sendable {
  case bool(Bool)
  case int(Int64)
  case double(Double)
  case string(String)

  public var type: ArgumentType {
    switch self {
    case .bool: .bool
    case .int: .int
    case .double: .double
    case .string: .string
    }
  }
}

public struct ActionArgument: Equatable, Sendable {
  public var name: String
  public var type: ArgumentType
  public init(_ name: String, _ type: ArgumentType) {
    self.name = name
    self.type = type
  }
}

public struct Action: Sendable {
  /// Its name in scripts and the accessibility tree ("file.save").
  public var name: String
  /// What its control and menu item say ("Save").
  public var label: String
  /// Its default key binding.
  public var key: KeyPress?
  public var arguments: [ActionArgument]
  /// The pointer gesture that reaches the same result, for an action with
  /// no control or menu item ("drag the tab to the screen's edge").
  public var gesture: String?

  public init(_ name: String, label: String, key: KeyPress? = nil, arguments: [ActionArgument] = [],
              gesture: String? = nil)
  {
    self.name = name
    self.label = label
    self.key = key
    self.arguments = arguments
    self.gesture = gesture
  }
}

/// Where an invocation came from.
public enum InvocationSource: UInt8, Sendable {
  case key, pointer, script, accessibility
}

public struct Invocation: Sendable {
  public var action: String
  public var arguments: [ActionValue]
  public var source: InvocationSource
  /// The frame it's for.
  var frame: UInt64
}

public enum PerformError: Error, Equatable, Sendable {
  case noSuchAction
  case arguments
}

extension KeyPress {
  /// As a menu shows it: "Ctrl+Shift+S", "F5".
  public var description: String {
    var s = ""
    if control { s += "Ctrl+" }
    if alt { s += "Alt+" }
    if shift { s += "Shift+" }
    switch key {
    case .left: s += "Left"
    case .right: s += "Right"
    case .up: s += "Up"
    case .down: s += "Down"
    case .home: s += "Home"
    case .end: s += "End"
    case .pageUp: s += "PgUp"
    case .pageDown: s += "PgDn"
    case .backspace: s += "Backspace"
    case .delete: s += "Del"
    case .enter: s += "Enter"
    case .tab: s += "Tab"
    case .escape: s += "Esc"
    case .space: s += "Space"
    case .function(let n): s += "F\(n)"
    case .character(let c):
      // Letters as the key's cap shows them.
      let u = c >= 0x61 && c <= 0x7A ? c - 0x20 : c
      if let scalar = Unicode.Scalar(u) { s.unicodeScalars.append(scalar) }
    }
    return s
  }
}

extension UI {
  // MARK: Declaring

  /// Declares an action (again: replaces it, keeping a rebinding).
  public mutating func declare(_ action: Action) {
    if let i = actionIndex(action.name) {
      actions[i] = action
    } else {
      actions.append(action)
      bindings.append(action.key)
      reached.append(false)
    }
  }

  /// The declared actions: the app's scripting schema.
  public var declared: [Action] { actions }

  func actionIndex(_ name: String) -> Int? { actions.firstIndex { $0.name == name } }

  /// An action's key binding now (the user's, else its default).
  public func binding(_ name: String) -> KeyPress? { actionIndex(name).flatMap { bindings[$0] } }

  /// Binds an action to another key (nil: none).
  public mutating func rebind(_ name: String, to key: KeyPress?) {
    if let i = actionIndex(name) { bindings[i] = key }
  }

  /// Declared actions no pointer reaches: no control or menu item built
  /// for them yet, and no gesture named.
  public func unreachable() -> [String] {
    var out: [String] = []
    for (i, a) in actions.enumerated() where !reached[i] && a.gesture == nil { out.append(a.name) }
    return out
  }

  // MARK: Invoking

  /// Invokes an action from a script or an assistive client, with typed
  /// arguments (checked against its declaration); seen by the next frame.
  public mutating func perform(_ name: String, _ arguments: [ActionValue] = [],
                               from source: InvocationSource = .script) throws(PerformError)
  {
    guard let i = actionIndex(name) else { throw .noSuchAction }
    let want = actions[i].arguments
    guard want.count == arguments.count else { throw .arguments }
    for (a, v) in zip(want, arguments) where a.type != v.type { throw .arguments }
    requests.append(Invocation(action: name, arguments: arguments, source: source, frame: 0))
  }

  /// Takes this frame's invocation of an action, if there is one.
  public mutating func take(_ name: String) -> Invocation? {
    guard let i = invocations.firstIndex(where: { $0.action == name }) else { return nil }
    return invocations.remove(at: i)
  }

  /// An invocation is waiting for the next frame, or the next frame shows
  /// what this one changed: run it now.
  public var pending: Bool { !requests.isEmpty || !invocations.isEmpty || settling || again }

  /// An invocation, for this frame and (made during its build) the next.
  mutating func invoke(_ name: String, _ arguments: [ActionValue], _ source: InvocationSource, building: Bool) {
    invocations.append(Invocation(action: name, arguments: arguments, source: source,
                                  frame: building ? frame + 1 : frame))
  }

  /// The keys the focused text field edits with, which bindings don't see.
  static func fieldTakes(_ k: KeyPress) -> Bool {
    if case .function = k.key { return false }
    if k.key == .tab || k.key == .escape { return false }
    if k.alt { return false }
    if !k.control { return true }
    switch k.key {
    case .left, .right, .home, .end, .backspace, .delete, .character(0x61): return true
    default: return false
    }
  }

  /// Routes a frame's keys, before it's built: Tab moves focus; Enter or
  /// Space activates the focused control; a binding invokes its action;
  /// the focused text field keeps its keys. What's left stays in the
  /// frame's input.
  mutating func routeKeys() {
    var kept: [KeyPress] = []
    menuKeys.removeAll(keepingCapacity: true)
    menuStep = 0
    // A focused box that takes keys raw gets them all, as they came.
    if focus != 0, let s = slot(focus), slots[s].flags.contains(.rawKeys) { return }
    for k in input.keys {
      // An open menu takes the arrows, Enter and Space, whatever has focus.
      if submenus.menu != 0, !k.control, !k.alt {
        switch k.key {
        case .up, .down, .left, .right, .enter, .space:
          menuKeys.append(k)
          continue
        default: break
        }
      }
      // (Tab may have moved focus since the last key.)
      let focused = focus != 0 ? slot(focus) : nil
      let editing = focused.map { slots[$0].flags.contains(.editable) } ?? false
      if k.key == .tab && !k.control && !k.alt {
        moveFocus(back: k.shift)
        continue
      }
      if editing && UI.fieldTakes(k) {
        kept.append(k)
        continue
      }
      if !editing, k.key == .enter || k.key == .space, !k.control, !k.alt, let s = focused,
         slots[s].flags.contains(.clickable)
      {
        activate = focus
        continue
      }
      if let i = bindings.firstIndex(where: { $0 == k }) {
        invoke(actions[i].name, [], .key, building: false)
        continue
      }
      kept.append(k)
    }
    input.keys = kept
  }

  /// Moves focus to the next (or previous) focusable box of the last
  /// frame, wrapping; shows it.
  mutating func moveFocus(back: Bool) {
    guard !focusOrder.isEmpty else { return }
    let n = focusOrder.count
    if let i = focusOrder.firstIndex(of: focus) {
      focus = focusOrder[back ? (i + n - 1) % n : (i + 1) % n]
    } else {
      focus = back ? focusOrder[n - 1] : focusOrder[0]
    }
    focusVisible = true
  }

  // MARK: Controls

  /// A button for a declared action, labelled with its label: the
  /// invocation it was given this frame (clicked, its key, Enter or Space
  /// on it focused, a script), taken.
  @discardableResult
  public mutating func button(action name: String, class style: String = "button",
                              arguments: [ActionValue] = []) -> Invocation?
  {
    let i = actionIndex(name)
    if let i { reached[i] = true }
    let key = UI.hash(parentKey, name)
    let s = box(name, class: pressing(key) ? style + ".held" : style, text: i.map { actions[$0].label } ?? name,
                flags: [.clickable, .background, .text, .centred, .focusable])
    boxes[boxes.count - 1].role = .button
    boxes[boxes.count - 1].action = i.map { Int32($0) } ?? -1
    if s.clicked { invoke(name, arguments, .pointer, building: true) }
    return take(name)
  }

  /// A popup menu of declared actions at a point (logical pixels), drawn
  /// over what was built before it; the first item is its default. Its
  /// items count as reachable whether it's open or not. Whether it closed
  /// this frame: an item chosen (its invocation waits in `take`), Escape,
  /// or a press outside it. `rules` puts a rule before those items (M6l);
  /// `dimmed` items are shown but can't be chosen (Deskbar's "No
  /// windows").
  public mutating func menu(_ id: String, shown: Bool, at position: (Float, Float), items: [String],
                            hasDefault: Bool = true, labels: [String] = [], arguments: [[ActionValue]] = [],
                            rules: [Int] = [], dimmed: [Int] = []) -> Bool
  {
    let entries = items.enumerated().map { n, name in
      MenuItem(name, label: n < labels.count ? labels[n] : nil, arguments: n < arguments.count ? arguments[n] : [],
               dimmed: dimmed.contains(n), ruleBefore: rules.contains(n))
    }
    return menu(id, shown: shown, at: position, entries: entries, hasDefault: hasDefault)
  }

  /// A menu of entries (M6l): actions, and submenus Be's way, opened by
  /// the pointer resting on their item (or a press on it) beside it, each
  /// built only while it's open. Whether it closed this frame.
  /// With `leftward`, the submenus open to the left of their parents from
  /// the first (a menu beside a window's left edge).
  public mutating func menu(_ id: String, shown: Bool, at position: (Float, Float), entries: [MenuItem],
                            hasDefault: Bool = true, leftward startsLeft: Bool = false) -> Bool
  {
    let key = UI.hash(parentKey, id)
    // Every action it holds is reachable, open or not.
    func reach(_ es: [MenuItem]) {
      for e in es {
        if let i = actionIndex(e.action) { reached[i] = true }
        for h in e.holds { if let i = actionIndex(h) { reached[i] = true } }
      }
    }
    reach(entries)
    guard shown else {
      if submenus.menu == key { submenus = (0, [], -1) }
      return false
    }
    if submenus.menu != key {
      submenus = (key, [], -1)
      if selectFirstOnOpen {
        selectFirstOnOpen = false
        submenus.sel = firstEnabled(entries)
      }
    }
    var closed = false
    if !menuKeys.isEmpty {
      if takeMenuKeys(entries) { closed = true }
      menuKeys.removeAll(keepingCapacity: true)
    }
    var rects: [Rect] = []
    var level = entries
    var at = position
    var depth = 0
    // A cascade keeps going the way it turned (Be's): once a level opens
    // to the left, the deeper ones do too.
    var leftward = startsLeft
    while true {
      let (opened, rect) = menuLevel(depth == 0 ? id : id + ".sub\(depth)", level, depth: depth, at: at,
                                     hasDefault: hasDefault && depth == 0, closed: &closed)
      rects.append(rect)
      guard let n = opened, depth < submenus.path.count, n < level.count, let children = level[n].submenu?() else { break }
      reach(children)
      // Beside the item that opened it: right, or left where there's no room.
      let item = slot(UI.hash(UI.hash(parentKey, depth == 0 ? id : id + ".sub\(depth)"), level[n].itemID(n, in: level)))
        .map { slots[$0].rect }
      let width = menuWidth(children)
      let right = rect.x + rect.width - 2, left = rect.x - width + 2
      let room = overlayRoom
      if leftward ? left >= -room.left : right + width > self.width + room.right {
        leftward = left >= -room.left || leftward
      }
      let x = leftward && left >= -room.left ? left
        : right + width <= self.width + room.right ? right : max(-room.left, left)
      at = (x, (item?.y ?? rect.y) - theme.style("menu").padding.top)
      level = children
      depth += 1
    }
    if input.deactivated || input.keys.contains(where: { $0.key == .escape }) { closed = true }
    // A press outside it (once it's been laid out: the press that opened
    // it isn't).
    let placed = rects.filter { $0.width > 0 }
    if input.pressed && !placed.isEmpty && !placed.contains(where: { $0.contains(input.pointerX, input.pointerY) }) {
      closed = true
    }
    // (Drawn this frame; gone from the next, which it asks for: Escape
    // left it on screen until other input came, M6m.)
    if closed {
      submenus = (0, [], -1)
      settling = true
    }
    return closed
  }

  /// Whether `e` can be chosen or opened: not dimmed, and an action or a
  /// submenu.
  func selectable(_ e: MenuItem) -> Bool { !(e.dimmed || (actionIndex(e.action) == nil && e.submenu == nil)) }

  /// The first item a key can select (-1: none).
  func firstEnabled(_ entries: [MenuItem]) -> Int { entries.firstIndex { selectable($0) } ?? -1 }

  /// The keys of the frame in an open menu, Be's way (BMenu::KeyDown):
  /// Up and Down move the selection through the open level's items,
  /// wrapping and passing the dimmed ones (from none, Down takes the first
  /// and Up the last); Right opens the selected item's submenu and selects
  /// its first item, or, with no submenu at the first level, asks the bar
  /// for its next menu; Left closes the deepest submenu, its item staying
  /// selected, or, at the first level, asks the bar for its previous menu;
  /// Enter and Space choose the selected item, or open its submenu. Whether
  /// an item was chosen (the whole menu closes; Escape does that too).
  mutating func takeMenuKeys(_ entries: [MenuItem]) -> Bool {
    func level(_ path: [Int]) -> [MenuItem] {
      var items = entries
      for n in path {
        guard n < items.count, let children = items[n].submenu?() else { break }
        items = children
      }
      return items
    }
    func reach(_ es: [MenuItem]) {
      for e in es {
        if let i = actionIndex(e.action) { reached[i] = true }
        for h in e.holds { if let i = actionIndex(h) { reached[i] = true } }
      }
    }
    var chosen = false
    for k in menuKeys {
      menuByKeys = true
      let items = level(submenus.path)
      let sel = submenus.sel >= 0 && submenus.sel < items.count ? submenus.sel : -1
      switch k.key {
      case .up, .down:
        guard !items.isEmpty else { continue }
        var i = sel
        for _ in 1..<max(items.count, 2) {
          i += k.key == .down ? 1 : -1
          if i < 0 { i = items.count - 1 } else if i >= items.count { i = 0 }
          if selectable(items[i]) {
            submenus.sel = i
            break
          }
        }
      case .right, .enter, .space:
        guard sel >= 0, selectable(items[sel]) else {
          if k.key == .right && submenus.path.isEmpty { menuStep = 1 }
          continue
        }
        if let children = items[sel].submenu?() {
          reach(children)
          submenus.path.append(sel)
          submenus.sel = firstEnabled(children)
          again = true
        } else if k.key == .right {
          if submenus.path.isEmpty { menuStep = 1 }
        } else if let i = actionIndex(items[sel].action) {
          invoke(actions[i].name, items[sel].arguments, .key, building: true)
          chosen = true
        }
      case .left:
        if let top = submenus.path.popLast() {
          submenus.sel = top
        } else {
          menuStep = -1
        }
      default: break
      }
    }
    return chosen
  }

  /// A separator between a menu's groups: Be's two lines, the style's ink
  /// over its fill (a darker line over a lighter one), inset by its
  /// side padding and apart from the rows by its top and bottom. A style
  /// whose fill is its ink, or none, is the one line of that ink.
  mutating func menuRule(_ id: String) {
    let s = theme.style("menu.rule")
    let double = s.fill != s.ink && s.fill >> 24 != 0
    let thickness: Float = double ? 2 : 1
    let inset = double ? s.padding.left : 0, above = double ? s.padding.top : 0, below = double ? s.padding.bottom : 0
    let dark = s.ink, light = s.fill
    custom(id, class: "menu.rule", width: .percent(1), height: .pixels(above + thickness + below)) {
      p, r in
      let x = r.x + inset, w = r.width - inset - (double ? s.padding.right : 0), y = r.y + above
      p.fill(x, y, w, 1, dark)
      if double { p.fill(x, y + 1, w, 1, light) }
    }
  }

  /// An item's icon: its size, and the room before its label (a gap at the left, then the icon; the label
  /// has its own padding after it).
  static var menuIconSize: Float { Theme.cqw(1.35) }
  static var menuIconRoom: Float { Theme.cqw(0.6) + menuIconSize }

  /// A menu's width: the widest item's label and key, at least 12cqw.
  public func menuWidth(_ entries: [MenuItem]) -> Float {
    let item = theme.style("menu.item"), keyStyle = theme.style("menu.key")
    var width = Theme.cqw(12)
    for e in entries {
      let i = actionIndex(e.action)
      let label = e.label ?? i.map { actions[$0].label } ?? e.action
      let k = i.flatMap { bindings[$0] }.map { painter.measure($0.description, keyStyle) + keyStyle.padding.right } ?? 0
      let arrow = e.submenu != nil ? painter.measure(" ▸", keyStyle) + keyStyle.padding.right : 0
      let icon = e.icon == nil ? 0 : UI.menuIconRoom
      width = max(width, icon + item.padding.left + painter.measure(label, item) + max(k, arrow) + item.padding.right + 2)
    }
    return width
  }

  /// One level of a menu: its box, at `at`, and its items; the item whose
  /// submenu is open (after this frame's pointer), and the level's
  /// rectangle (last frame's).
  mutating func menuLevel(_ id: String, _ entries: [MenuItem], depth: Int, at position: (Float, Float),
                          hasDefault: Bool, closed: inout Bool) -> (Int?, Rect)
  {
    // Kept inside the window (its size from last frame): moved up and left
    // as far as it must.
    let levelKey = UI.hash(parentKey, id)
    var at = position
    if let s = slot(levelKey) {
      let r = slots[s].rect
      at.0 = max(-overlayRoom.left, min(at.0, width + overlayRoom.right - r.width))
      at.1 = max(-overlayRoom.top, min(at.1, height + overlayRoom.bottom - r.height))
    }
    open(id, class: "menu", width: .pixels(menuWidth(entries)), height: .children(), axis: .vertical,
         flags: [.background, .overlay], at: at)
    boxes[boxes.count - 1].role = .menu
    let menuKey = boxes[boxes.count - 1].key
    let rect = slot(menuKey).map { slots[$0].rect } ?? Rect(x: 0, y: 0, width: 0, height: 0)
    for (n, e) in entries.enumerated() {
      let i = actionIndex(e.action)
      let itemID = e.itemID(n, in: entries)
      let key = UI.hash(menuKey, itemID)
      if e.ruleBefore {
        menuRule("rule.\(n)")
      }
      let open = depth < submenus.path.count && submenus.path[depth] == n
      let dim = e.dimmed || (i == nil && e.submenu == nil)
      let selected = depth == submenus.path.count && submenus.sel == n
      let lit = ((hot == key && !menuByKeys) || open || selected) && !dim
      let cls = dim ? "menu.item.dimmed" : lit ? "menu.item.hot" : n == 0 && hasDefault ? "menu.item.default" : "menu.item"
      let s = self.open(itemID, class: lit ? "menu.row.hot" : "menu.row", width: .percent(1), height: .children(),
                        axis: .horizontal, flags: dim ? [.clickable, .background] : [.clickable, .background, .focusable])
      boxes[boxes.count - 1].role = .menuItem
      // (A dimmed item has no action: a reader sees it can't be chosen.)
      boxes[boxes.count - 1].action = dim ? -1 : i.map { Int32($0) } ?? -1
      let label = e.label ?? i.map { actions[$0].label } ?? e.action
      boxes[boxes.count - 1].label = label
      if let icon = e.icon {
        let size = UI.menuIconSize, room = UI.menuIconRoom
        custom("icon", width: .pixels(room), height: .percent(1)) { p, r in
          p.icon(icon, r.x + room - size, r.y + (r.height - size) / 2, size: size)
        }
      }
      box("label", class: cls, text: label, width: .grow(), flags: [.text])
      if e.submenu != nil {
        // A small triangle pointing right (the type has no ▸).
        let ink = theme.style(cls).ink, size = Theme.cqw(0.7)
        custom("arrow", width: .pixels(size + theme.style("menu.key").padding.right), height: .percent(1)) { p, r in
          let n = Int(size / 2), cy = r.y + r.height / 2
          for k in 0..<max(n, 1) {
            let half = Float(n - k)
            p.fill(r.x + Float(k), cy - half, 1, 2 * half, ink)
          }
        }
      } else if let i, let k = bindings[i] {
        box("key", class: lit ? "menu.key.hot" : "menu.key", text: k.description, flags: [.text, .end])
      }
      close()
      // The pointer resting on an item opens its submenu, or closes a
      // deeper one, a dimmed item's too (it opens none); a press on a
      // submenu's item does too. Built from the next frame, which it asks
      // for, so it shows without the pointer moving again.
      // (Only as the pointer moves or presses: one at rest doesn't undo
      // what the keys chose.)
      if s.hovered && !menuByKeys || s.pressed {
        let path = Array(submenus.path.prefix(depth)) + (e.submenu != nil && !dim ? [n] : [])
        if path != submenus.path {
          submenus.path = path
          again = true
        }
        // It selects the item it is on, where no submenu is open beside it.
        submenus.sel = path.count == depth && !dim ? n : -1
      }
      // (A dimmed item is hovered, to close a submenu, never chosen.)
      if s.clicked, let i, !dim {
        invoke(actions[i].name, e.arguments, .pointer, building: true)
        closed = true
      }
      if n == 0 && hasDefault && entries.count > 1 {
        menuRule("rule")
      }
    }
    close()
    let opened = depth < submenus.path.count ? submenus.path[depth] : nil
    return (opened, rect)
  }
}
