// SPDX-License-Identifier: BSD-3-Clause

// A window's presents (radharc(4), D184): those queued for a vblank, the one
// on the screen, and what each image's release counter reaches once nothing
// reads it. Radharc's latch thread holds one of these a window, under its
// lock; it reads the images' acquire counters and raises their release
// counters, this decides which present goes where.
//
// FIFO takes the oldest present at a vblank once it is drawn, one a vblank,
// in order, and a window queues at most its latency. Mailbox keeps the
// newest present and, until that one is drawn, the newest drawn one before
// it: at a present and at each latch, every queued present before the
// newest drawn one is replaced, never shown, and a vblank shows the newest
// drawn. A present is replaced only by a drawn one, so a client whose GPU
// runs a frame behind still has a frame shown at every vblank; one that
// queues presents faster than it draws them fills the queue's 3 and is
// refused (`noCredit`) until one is drawn.
//
// A present's damage is what changed since the one before it, so a
// replaced present's damage is added to the next one's, which then names
// what changed since the present on the screen.
//
// An image is free, its release counter raised to the number of the last
// present that used it, once neither the present on screen nor any queued
// one reads it: at the latch that takes another's place on the screen, or
// at once, for a replaced present's.

/// A present waiting for a vblank.
public struct QueuedPresent: Sendable {
  public var seq: UInt64
  public var size: (width: Int, height: Int)
  public var layers: [Layer]
  public var damage: Rect?
  /// The value each image's acquire counter reaches once drawn.
  public var acquire: Int64
  public var number: Int64
  /// The images its layers read.
  public var used: [UInt32]
  /// The theme generation it is drawn in (D119; 0: the window never said).
  public var theme: UInt64 = 0
  public init(seq: UInt64, size: (width: Int, height: Int), layers: [Layer], damage: Rect?, acquire: Int64,
              number: Int64, used: [UInt32], theme: UInt64 = 0)
  {
    self.seq = seq
    self.size = size
    self.layers = layers
    self.damage = damage
    self.acquire = acquire
    self.number = number
    self.used = used
    self.theme = theme
  }
}

/// An image's release counter, to be raised to `value`.
public struct ImageRelease: Equatable, Sendable {
  public var image: UInt32
  public var value: Int64
  public init(image: UInt32, value: Int64) {
    self.image = image
    self.value = value
  }
}

public struct WindowPresents: Sendable {
  /// The presents a mailbox window may have queued.
  public static let mailboxDepth = 3
  public var mode: RadharcIPC.PresentMode = .fifo
  /// FIFO's presents queued at most, 1 to 3.
  public var latency = 1
  /// Not yet latched, oldest first.
  public private(set) var queue: [QueuedPresent] = []
  /// The present on the screen: its number and the images it reads.
  public private(set) var shown: (number: Int64, used: [UInt32])?
  /// Presents replaced (mailbox), never shown.
  public private(set) var replaced = 0
  /// Presents taken.
  public private(set) var taken = 0
  /// Presents latched: taken to the screen at a vblank (the frame-rate meter's `shown`).
  public private(set) var latched = 0
  /// The last present taken that read each image.
  var lastUse: [(image: UInt32, number: Int64)] = []

  public init() {}

  /// Presents the window may queue now (a `frame`'s credits).
  public var credits: Int { max(0, (mode == .mailbox ? Self.mailboxDepth : latency) - queue.count) }

  /// Takes a present, or refuses it (false, nothing changed) for want of room. A mailbox window's queued presents
  /// before the newest drawn, this one counted, are replaced first; `drawn` reads a present's acquire counters.
  public mutating func take(_ p: QueuedPresent, drawn: (QueuedPresent) -> Bool, releases: inout [ImageRelease]) -> Bool {
    guard mode == .mailbox else {
      guard queue.count < latency else { return false }
      append(p)
      return true
    }
    // The newest drawn of those queued and this one: everything before it goes.
    let gone = drawn(p) ? queue.count : (queue.lastIndex(where: drawn) ?? 0)
    guard queue.count - gone + 1 <= Self.mailboxDepth else { return false }
    let replacedNow = Array(queue[0..<gone])
    queue.removeFirst(gone)
    replaced += gone
    var p = p
    if queue.isEmpty { Self.merge(replacedNow, into: &p) } else { Self.merge(replacedNow, into: &queue[0]) }
    append(p)
    free(replacedNow.flatMap { $0.used }, &releases)
    return true
  }

  /// The present a vblank takes, if any: FIFO's oldest, once drawn; mailbox's newest drawn, which replaces those before
  /// it. What the present it takes the place of read, and nothing does now, is released.
  public mutating func latch(drawn: (QueuedPresent) -> Bool, releases: inout [ImageRelease]) -> QueuedPresent? {
    let k: Int
    switch mode {
    case .fifo:
      guard let first = queue.first, drawn(first) else { return nil }
      k = 0
    case .mailbox:
      guard let i = queue.lastIndex(where: drawn) else { return nil }
      k = i
    }
    var p = queue[k]
    let replacedNow = Array(queue[0..<k])
    Self.merge(replacedNow, into: &p)
    queue.removeFirst(k + 1)
    replaced += k
    let before = shown?.used ?? []
    shown = (p.number, p.used)
    latched += 1
    free(before + replacedNow.flatMap { $0.used }, &releases)
    return p
  }

  /// Image `id` is taken back: if the present on screen read it, it is free from that present on.
  public mutating func remove(image id: UInt32) -> ImageRelease? {
    lastUse.removeAll { $0.image == id }
    guard let s = shown, s.used.contains(id) else { return nil }
    return ImageRelease(image: id, value: s.number)
  }

  /// Adds the damage of presents replaced to that of the one after them: nil, all of it, if any had none.
  static func merge(_ replaced: [QueuedPresent], into p: inout QueuedPresent) {
    for r in replaced {
      guard let d = r.damage, let mine = p.damage else {
        p.damage = nil
        return
      }
      p.damage = mine.union(d)
    }
  }

  mutating func append(_ p: QueuedPresent) {
    queue.append(p)
    taken += 1
    for id in p.used {
      if let i = lastUse.firstIndex(where: { $0.image == id }) {
        lastUse[i].number = p.number
      } else {
        lastUse.append((id, p.number))
      }
    }
  }

  /// Releases each of `ids` that nothing shown or queued reads, to the last present that read it.
  func free(_ ids: [UInt32], _ releases: inout [ImageRelease]) {
    for id in ids where !releases.contains(where: { $0.image == id }) {
      if shown?.used.contains(id) ?? false { continue }
      if queue.contains(where: { $0.used.contains(id) }) { continue }
      guard let last = lastUse.first(where: { $0.image == id }) else { continue }
      releases.append(ImageRelease(image: id, value: last.number))
    }
  }
}
