import CKernel
import Synchronization

/// One object_bind binding on an object (Zircon's SignalObserver): a port
/// packet. Heap records, linked from the object's header, guarded by the
/// object's lock. V1 cut object_wait_one and wait_many (D23), then
/// counter_wait (D25): ports are the one wait, and no thread waits on an
/// object itself.
struct Observer {
    enum Kind {
        /// object_bind ONCE: queue `packet` (allocated up front) to `port`
        /// with `key`, once. Holds a reference to the port.
        case port(port: UInt64, key: UInt64, packet: UInt64, options: UInt32)
        /// object_bind PERSISTENT: `source`'s packet (it holds the port),
        /// queued each time a trigger signal rises and coalesced while it
        /// waits to be read.
        case source(port: UInt64, key: UInt64, source: UInt64, options: UInt32)
    }

    var next: ObserverPointer?
    let kind: Kind
    /// Signals that satisfy it.
    let trigger: UInt32
    /// The handle it was registered through (cancelled when that closes).
    let table: UInt64
    let handle: UInt32
    /// A counter's value wait (K10a): satisfied when the counter's value
    /// is at least `atValue`, whatever the signals.
    var byValue = false
    var atValue: Int64 = 0
    /// A counter's CHANGE binding: fires at every add, whatever
    /// the signals (the ring doorbell).
    var onChange = false
    /// The object it observes.
    var object: UInt64 = 0
    /// Still on the object's list (object lock).
    var onObject = true
    /// Links in its port's list of observers, and whether a cancel from
    /// the port's side (port_cancel by key, the port's last handle) has
    /// taken it off that list and will free it (the port's packets lock).
    var portPrevious: UInt64 = 0
    var portNext: UInt64 = 0
    var canceling = false
}

typealias ObserverPointer = Record<Observer>

/// The kernel's world for BindLife (lib/portlife).
enum KernelBindings: BindWorld {
    struct Binding {
        let object: ObjectPointer
        /// The maker's table, which it keeps alive.
        let table: UInt64
        let handle: UInt32
    }

    static func named(_ binding: Binding) -> Bool {
        HandleTable.names(address: binding.table, binding.handle, binding.object)
    }

    static func cancel(_ binding: Binding) {
        Observers.cancel(binding.object, table: binding.table, handle: binding.handle)
    }
}

enum Observers {
    static var edge: UInt32 { 1 << 1 }       // ZX_WAIT_ASYNC_EDGE
    static var timestamp: UInt32 { 1 << 0 }  // ZX_WAIT_ASYNC_TIMESTAMP

    /// Runs every observer a trigger signal of which rose (is set now and
    /// wasn't in `before`), and every value observer the counter's value
    /// satisfies; port observers fire once and go, persistent ones fire and
    /// stay. A level ONCE binding was registered with its signals clear
    /// (or fired at once), so its first satisfying change is a rise; an
    /// EDGE or PERSISTENT one fires at each rise, not at a write that
    /// leaves a signal as it was (a second channel message). `changed`:
    /// a counter's value was set (CHANGE bindings fire). A counter with a
    /// profile lends it to the thread each packet wakes (K10c, ext 5).
    /// Object lock held.
    static func notify(_ object: ObjectPointer, before: UInt32, changed: Bool = false) {
        guard object.header.observers != nil else { return }  // no one to tell: nothing below changes anything
        let signals = object.header.signals
        let rose = signals & ~before
        guard rose != 0 || changed else { return }  // a clear, or a signal already set
        let type = object.header.type
        let value = type == .counter ? Counters.valueLocked(object) : 0
        let lending = lend(of: object)
        var previous: ObserverPointer? = nil
        var cursor = object.header.observers
        while let observer = cursor {
            cursor = observer.pointee.next
            let satisfied = observer.pointee.byValue ? value >= observer.pointee.atValue
                                                     : observer.pointee.trigger & rose != 0
            if case .source(_, _, let source, let options) = observer.pointee.kind {
                previous = observer
                let packets = PacketSourcePointer(address: source)
                if observer.pointee.onChange {
                    if changed { packets.fire(value: UInt64(bitPattern: value), word3: Clock.now(), lending: lending) }
                } else if satisfied {
                    packets.fireSignal(trigger: observer.pointee.trigger, observed: signals,
                                       timestamp: options & timestamp != 0 ? Clock.now() : 0, lending: lending)
                }
                continue
            }
            guard satisfied else {
                previous = observer
                continue
            }
            switch observer.pointee.kind {
            case .port(let port, _, let packet, let options):
                let (byValue, atValue, trigger) = (observer.pointee.byValue, observer.pointee.atValue,
                                                   observer.pointee.trigger)
                // Off both lists first: the fire drops the port reference,
                // which may be the port's last.
                unlink(object, observer, after: previous)
                release(observer)
                if byValue {
                    fireValuePort(port, QueuedPacketPointer(address: packet), atValue, value, lending: lending)
                } else {
                    firePort(port, QueuedPacketPointer(address: packet), trigger, signals, options, lending: lending)
                }
            case .source:
                break  // handled above
            }
        }
    }

    private static func firePort(_ port: UInt64, _ record: QueuedPacketPointer, _ trigger: UInt32,
                                 _ observed: UInt32, _ options: UInt32, lending: Profile? = nil) {
        record.pointee.packet.payload[0] = UInt64(observed) << 32 | UInt64(trigger)
        record.pointee.packet.payload[1] = 1  // count
        if options & timestamp != 0 { record.pointee.packet.payload[2] = Clock.now() }
        let pointer = ObjectPointer(address: port)
        Ports.enqueue(PortPointer(object: pointer), record, lending: lending)
        pointer.release()  // the observer's reference: the queue holds none, so this may be the port's last
    }

    /// The profile an object lends the threads its packets wake (K10c:
    /// counters that carry one). Object lock held.
    static func lend(of object: ObjectPointer) -> Profile? {
        object.header.type == .counter ? CounterPointer(object: object).pointee.lend : nil
    }

    /// A counter value wait's packet: what was waited for, what the counter
    /// reached, and when.
    static func fireValuePort(_ port: UInt64, _ record: QueuedPacketPointer, _ target: Int64, _ value: Int64,
                              lending: Profile? = nil) {
        record.pointee.packet.payload[0] = UInt64(bitPattern: target)
        record.pointee.packet.payload[1] = UInt64(bitPattern: value)
        record.pointee.packet.payload[2] = Clock.now()
        let pointer = ObjectPointer(address: port)
        Ports.enqueue(PortPointer(object: pointer), record, lending: lending)
        pointer.release()  // the observer's reference: the queue holds none, so this may be the port's last
    }

    /// object_bind SIGNALS ONCE: a one-shot packet to `port` with `key`
    /// when `handle`'s object has any of `signals` (now, unless `edge`).
    static func waitAsync(_ table: borrowing HandleTable, _ handle: UInt32, port: borrowing ObjectRef, key: UInt64,
                          signals: UInt32, options: UInt32) throws(Status) {
        guard options & ~(edge | timestamp) == 0 else { throw .invalidArgs }
        let object = try table.get(handle, rights: .wait)
        let record = try QueuedPacketPointer.allocate(PortPacket(key: key, type: PortPacket.signalOne),
                                                      table: table.address, handle: handle)
        port.object.retain()  // the observer's
        do throws(Status) {
            try bound(object.object, table, handle) { () throws(Status) in
                if options & edge == 0, object.object.header.signals & signals != 0 {
                    firePort(port.object.address, record, signals, object.object.header.signals, options)
                    return
                }
                _ = try add(object.object, Observer(kind: .port(port: port.object.address, key: key,
                                                               packet: record.address, options: options),
                                                   trigger: signals, table: table.address, handle: handle))
            }
        } catch {
            record.free()
            port.object.release()
            throw error
        }
    }

    /// Registers a binding to `object` made through `handle`: `body`, under
    /// the object's lock, by BindLife's rule.
    static func bound(_ object: ObjectPointer, _ table: borrowing HandleTable, _ handle: UInt32,
                      _ body: () throws(Status) -> Void) throws(Status) {
        let binding = KernelBindings.Binding(object: object, table: table.address, handle: handle)
        try BindLife<KernelBindings>.bind(binding) { () throws(Status) in
            try object.header.lock.withLock { () throws(Status) in try body() }
        }
    }

    /// At most this many bindings on one object (NO_RESOURCES past it).
    /// The most a desktop boot makes is far below it; without a cap, every
    /// signal change walks however many a program made, interrupts
    /// masked (the debuglog's counter: every log write, system-wide).
    static let maxPerObject = 64

    /// Adds an observer, refused (NO_RESOURCES) past the object's or the
    /// port's limit. Object lock held.
    static func add(_ object: ObjectPointer, _ observer: Observer) throws(Status) -> ObserverPointer {
        guard Int(object.header.observerCount) < maxPerObject else { throw .noResources }
        guard let raw = unsafe heap.allocate(size: MemoryLayout<Observer>.size) else { throw .noMemory }
        var record = observer
        record.object = object.address
        record.next = object.header.observers
        unsafe raw.bindMemory(to: Observer.self, capacity: 1).initialize(to: record)
        let pointer = ObserverPointer(address: UInt64(UInt(bitPattern: raw)))
        guard Ports.track(pointer) else {
            unsafe heap.free(raw)
            throw .noResources
        }
        object.header.observers = pointer
        object.header.observerCount += 1
        return pointer
    }

    /// Takes `observer` off `object`'s list (`previous` is the one before
    /// it, or nil) and its port's. Object lock held.
    static func unlink(_ object: ObjectPointer, _ observer: ObserverPointer, after previous: ObserverPointer?) {
        if let previous { previous.pointee.next = observer.pointee.next } else { object.header.observers = observer.pointee.next }
        observer.pointee.onObject = false
        object.header.observerCount -= 1
    }

    /// Off its object's list (`unlink`): off its port's and freed, unless a
    /// cancel from the port's side holds it, which frees it then. Object
    /// lock held.
    static func release(_ observer: ObserverPointer) {
        if Ports.untrack(observer) { unsafe heap.free(UnsafeMutableRawPointer(bitPattern: UInt(observer.address))!) }
    }

    /// What a binding of `kind` holds, given up without firing: a ONCE
    /// binding's packet and port, a persistent one's source. After
    /// `release`: the port reference may be the port's last.
    static func drop(_ kind: Observer.Kind) {
        switch kind {
        case .port(let port, _, let packet, _):
            QueuedPacketPointer(address: packet).free()
            ObjectPointer(address: port).release()
        case .source(_, _, let source, _):
            PacketSourcePointer(address: source).retire()
        }
    }

    /// The handle `handle` of `table` closed: its bindings go.
    static func handleClosed(_ object: ObjectPointer, table: UInt64, handle: UInt32) {
        if object.header.type == .pmt {
            Dma.handleClosed(object)  // its only handle: quarantined if still pinned
        }
        cancel(object, table: table, handle: handle)
    }

    /// Drops the bindings to `object` made through `handle` of `table`.
    static func cancel(_ object: ObjectPointer, table: UInt64, handle: UInt32) {
        object.header.lock.withLock {
            var previous: ObserverPointer? = nil
            var cursor = object.header.observers
            while let observer = cursor {
                cursor = observer.pointee.next
                guard observer.pointee.table == table, observer.pointee.handle == handle else {
                    previous = observer
                    continue
                }
                let kind = observer.pointee.kind
                unlink(object, observer, after: previous)
                release(observer)
                drop(kind)
            }
        }
    }

    /// object_bind SIGNALS PERSISTENT, or a counter's CHANGE: `source`'s
    /// packet to `port` each time one of `signals` rises (CHANGE: every
    /// add), coalesced while queued. SIGNALS also fires now if the object
    /// already has one, unless `edge`.
    static func bindPersistent(_ table: borrowing HandleTable, _ handle: UInt32, port: borrowing ObjectRef,
                               key: UInt64, signals: UInt32, onChange: Bool, options: UInt32) throws(Status) {
        guard options & ~(edge | timestamp) == 0 else { throw .invalidArgs }
        let object = onChange ? try table.get(handle, type: .counter, rights: .wait | .read)
                              : try table.get(handle, rights: .wait)
        let type = onChange ? UInt32(CROI_PKT_TYPE_COUNTER_CHANGE) : PortPacket.signalOne
        let source = try PacketSourcePointer.make(port: port, key: key, type: type, countIndex: onChange ? 2 : 1,
                                                  table: table.address, handle: handle)
        do throws(Status) {
            try bound(object.object, table, handle) { () throws(Status) in
                var observer = Observer(kind: .source(port: port.object.address, key: key, source: source.address,
                                                      options: options),
                                        trigger: signals, table: table.address, handle: handle)
                observer.onChange = onChange
                _ = try add(object.object, observer)
                let now = object.object.header.signals
                if !onChange, options & edge == 0, now & signals != 0 {
                    source.fireSignal(trigger: signals, observed: now,
                                      timestamp: options & timestamp != 0 ? Clock.now() : 0)
                }
            }
        } catch {
            source.retire()
            throw error
        }
    }
}

extension Observer.Kind {
    /// The port it reports to.
    var port: UInt64 {
        switch self {
        case .port(let port, _, _, _), .source(let port, _, _, _): port
        }
    }

    /// Its packets' key.
    var key: UInt64 {
        switch self {
        case .port(_, let key, _, _), .source(_, let key, _, _): key
        }
    }
}
