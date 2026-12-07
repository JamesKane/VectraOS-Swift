// SPDX-License-Identifier: BSD-3-Clause

// A cascaded menu is an overlay for each level (a platform shows each in a popup of its own, so the ground between two
// levels is nobody's), and its keys are Be's (BMenu::KeyDown): Up and Down move the selection, wrapping and passing the
// dimmed items; Right opens a submenu and selects its first item; Left closes the deepest; Enter and Space choose;
// Escape closes it all. The bar's Left and Right, where the menu has no use for them, move to its next menu.

import Testing
import UICore

/// A menu of Alpha, More (a submenu: Beta one, Beta two), Gamma (dimmed) and Delta, in a UI that declares them.
struct KeyMenu {
  var u: UI
  var closed = false
  var invoked: [String] = []

  init() throws {
    u = try ui(500, 300)
    u.declare(Action("alpha", label: "Alpha"))
    u.declare(Action("beta1", label: "Beta one"))
    u.declare(Action("beta2", label: "Beta two"))
    u.declare(Action("gamma", label: "Gamma"))
    u.declare(Action("delta", label: "Delta"))
  }

  static var entries: [MenuItem] {
    [MenuItem("alpha"),
     MenuItem.submenu("More", holds: ["beta1", "beta2"]) { [MenuItem("beta1"), MenuItem("beta2")] },
     MenuItem("gamma", dimmed: true),
     MenuItem("delta")]
  }

  /// One frame with `keys`, and then the frames it asks for.
  mutating func frame(_ input: FrameInput = FrameInput(), shown: Bool = true) {
    var n = 0
    var input = input
    repeat {
      u.begin(input)
      closed = u.menu("m", shown: shown, at: (10, 10), entries: KeyMenu.entries, hasDefault: false) || closed
      for name in ["alpha", "beta1", "beta2", "gamma", "delta"] where u.take(name) != nil { invoked.append(name) }
      u.end()
      // (The same input again would be the key again: the frames it asks for have none.)
      input = FrameInput(pointerX: input.pointerX, pointerY: input.pointerY)
      n += 1
    } while u.pending && n < 5
  }

  mutating func press(_ keys: Key...) {
    for k in keys { frame(FrameInput(keys: [KeyPress(k)])) }
  }

  /// The labels of the menu rows shown.
  var labels: [String] { u.access.filter { $0.role == .menuItem }.map { $0.label } }
}

@Test func eachLevelOfACascadedMenuIsAnOverlayOfItsOwn() throws {
  var m = try KeyMenu()
  m.frame()
  #expect(m.u.overlayAreas.count == 1)
  // Resting the pointer on More opens its submenu beside it: a second overlay, and its place not the first's.
  let more = try #require(m.u.access.first { $0.label == "More" })
  m.frame(FrameInput(pointerX: more.x + 8, pointerY: more.y + 4))
  #expect(m.u.overlayAreas.count == 2)
  let (parent, child) = (m.u.overlayAreas[0], m.u.overlayAreas[1])
  #expect(child.x < parent.x + parent.width && child.x > parent.x, "beside its parent")
  // The submenu starts at its item, below the parent's top: above it, beside the parent, is nobody's, though the one
  // rectangle round both holds it.
  let gap = (x: parent.x + parent.width + 3, y: parent.y + 4)
  #expect(!parent.contains(gap.x, gap.y) && !child.contains(gap.x, gap.y))
  let all = try #require(m.u.overlayArea)
  #expect(all.contains(gap.x, gap.y), "what one popup round both levels would have shown")
  // Closed, none.
  m.frame(shown: false)
  #expect(m.u.overlayAreas.isEmpty && m.u.overlayArea == nil)
}

@Test func theArrowsMoveTheSelectionAndEnterChooses() throws {
  var m = try KeyMenu()
  m.frame()
  // Down from nothing takes the first; Down again, the submenu's item; the dimmed one is passed; and past the last it
  // wraps to the first, which Enter chooses.
  m.press(.down, .down, .down, .down, .enter)
  #expect(m.invoked == ["alpha"] && m.closed)
}

@Test func upFromNothingTakesTheLastAndSkipsTheDimmed() throws {
  var m = try KeyMenu()
  m.frame()
  m.press(.up, .enter)
  #expect(m.invoked == ["delta"], "Up from nothing is the last; and up from it, past Gamma, More")
  var n = try KeyMenu()
  n.frame()
  n.press(.up, .up, .right)
  // Delta, then Gamma passed, then More; Right opens it.
  #expect(n.labels.contains("Beta one") && n.labels.contains("Beta two"))
}

@Test func rightOpensASubmenuAndSelectsItsFirstItemLeftClosesIt() throws {
  var m = try KeyMenu()
  m.frame()
  m.press(.down, .down)
  #expect(!m.labels.contains("Beta one"), "selected, not opened")
  m.press(.right)
  #expect(m.labels.contains("Beta one") && m.u.overlayAreas.count == 2)
  // The first item of the submenu is selected: Down takes the second, Enter chooses it.
  m.press(.down, .enter)
  #expect(m.invoked == ["beta2"] && m.closed)
  // Left closes the submenu, More staying selected: Right opens it again; Enter on the first chooses it.
  var n = try KeyMenu()
  n.frame()
  n.press(.down, .down, .right)
  #expect(n.u.overlayAreas.count == 2)
  n.press(.left)
  #expect(n.u.overlayAreas.count == 1 && !n.labels.contains("Beta one") && !n.closed)
  n.press(.right, .space)
  #expect(n.invoked == ["beta1"] && n.closed, "Space chooses as Enter does")
}

@Test func enterOnASubmenuOpensItAndADimmedItemIsNotChosen() throws {
  var m = try KeyMenu()
  m.frame()
  m.press(.down, .down, .enter)
  #expect(m.labels.contains("Beta one") && !m.closed && m.invoked.isEmpty)
  m.press(.left, .down, .enter)
  // Down from More passes dimmed Gamma, to Delta.
  #expect(m.invoked == ["delta"])
}

@Test func theKeysAreTheMenusAndEscapeClosesItAll() throws {
  var m = try KeyMenu()
  m.frame()
  m.press(.down, .down, .right)
  #expect(m.u.overlayAreas.count == 2)
  m.press(.escape)
  #expect(m.closed && m.invoked.isEmpty)
}

@Test func aPointerAtRestDoesNotUndoTheKeys() throws {
  var m = try KeyMenu()
  m.frame()
  // The pointer moves onto Alpha, and stays there while the keys open More: its submenu stays open.
  let alpha = try #require(m.u.access.first { $0.label == "Alpha" })
  let at = (x: alpha.x + 8, y: alpha.y + 4)
  m.frame(FrameInput(pointerX: at.x, pointerY: at.y))
  m.frame(FrameInput(pointerX: at.x, pointerY: at.y, keys: [KeyPress(.down), KeyPress(.right)]))
  m.frame(FrameInput(pointerX: at.x, pointerY: at.y))
  m.frame(FrameInput(pointerX: at.x, pointerY: at.y))
  #expect(m.labels.contains("Beta one"))
}

@Test func aBarsMenuLeavesToItsNeighbourOnLeftAndRight() throws {
  var u = try ui(500, 300)
  for n in ["a1", "b1", "c1"] { u.declare(Action(n, label: n.uppercased())) }
  func frame(_ keys: [KeyPress] = [], pointer: (Float, Float) = (-1, -1)) {
    var input = FrameInput(pointerX: pointer.0, pointerY: pointer.1, keys: keys)
    var n = 0
    repeat {
      u.begin(input)
      u.menuBar("bar", [MenuSpec("File", ["a1"]), MenuSpec("Edit", ["b1"]), MenuSpec("View", ["c1"])])
      u.end()
      input = FrameInput(pointerX: pointer.0, pointerY: pointer.1)
      n += 1
    } while u.pending && n < 5
  }
  frame()
  // Open File by a press on its title.
  let file = try #require(u.access.first { $0.label == "File" })
  let p = (file.x + 4, file.y + 4)
  frame(pointer: p)
  u.begin(FrameInput(pointerX: p.0, pointerY: p.1, down: true, pressed: true))
  u.menuBar("bar", [MenuSpec("File", ["a1"]), MenuSpec("Edit", ["b1"]), MenuSpec("View", ["c1"])])
  u.end()
  frame(pointer: p)
  #expect(u.access.contains { $0.label == "A1" } && !u.access.contains { $0.label == "B1" })
  // Right, with nothing selected, goes to the next menu; Left comes back, and past the first wraps to the last.
  frame([KeyPress(.right)], pointer: p)
  #expect(u.access.contains { $0.label == "B1" } && !u.access.contains { $0.label == "A1" })
  frame([KeyPress(.left)], pointer: p)
  #expect(u.access.contains { $0.label == "A1" })
  frame([KeyPress(.left)], pointer: p)
  #expect(u.access.contains { $0.label == "C1" })
}

@Test func aMenuClosesWhenItsWindowIsDeactivated() throws {
  var m = try KeyMenu()
  m.frame()
  #expect(!m.closed)
  var lost = FrameInput()
  lost.deactivated = true
  m.frame(lost)
  #expect(m.closed && m.invoked.isEmpty)
}
