import CKernel

/// A counter (K10a; Zircon's CounterDispatcher, type 34): a signed 64-bit
/// value with POSITIVE / NON_POSITIVE signals, plus croi's bindings at a
/// value (Todhchai's item 15: the desktop's fences, Vulkan's timeline
/// semaphores later). Value bindings are observers with a threshold
/// (Observer.byValue), so they share the signal bindings' registration,
/// cancellation on handle close, port_cancel and port delivery. V1 cut
/// counter_write and counter_wait (D25): an add, and a port. The header
/// lock guards the value.
struct CounterObject: ~Copyable {
    var header = ObjectHeader(type: .counter)
    var value: Int64 = 0
    /// K10c: a deadline profile lent to the threads its packets wake.
    var lend: Profile? = nil

    /// ZX_DEFAULT_COUNTER_RIGHTS.
    static var defaultRights: Rights { Rights.basic.union(.read | .write | .signal) }
}

typealias CounterPointer = ObjectRecord<CounterObject>

enum Counters {
    static var positive: UInt32 { UInt32(CROI_COUNTER_POSITIVE) }
    static var nonPositive: UInt32 { UInt32(CROI_COUNTER_NON_POSITIVE) }

    static func create() throws(Status) -> ObjectPointer {
        guard let object = Objects.allocate(CounterObject()) else { throw .noMemory }
        object.header.signals = nonPositive  // 0
        return object
    }

    /// The value (object lock held: Observers.notify's view).
    static func valueLocked(_ object: ObjectPointer) -> Int64 {
        CounterPointer(object: object).pointee.value
    }

    static func read(_ object: ObjectPointer) -> Int64 {
        object.header.lock.withLock { valueLocked(object) }
    }

    /// counter_add: OUT_OF_RANGE (and no change) on overflow.
    static func add(_ object: ObjectPointer, _ amount: Int64) throws(Status) {
        try object.header.lock.withLock { () throws(Status) in
            let (sum, overflow) = CounterPointer(object: object).pointee.value.addingReportingOverflow(amount)
            guard !overflow else { throw .outOfRange }
            setLocked(object, sum)
        }
    }

    /// Sets the value and the signals, and runs the observers either
    /// satisfies (signal and value bindings alike). Object lock held.
    @inline(__always)
    private static func setLocked(_ object: ObjectPointer, _ value: Int64) {
        CounterPointer(object: object).pointee.value = value
        let before = object.header.signals
        object.header.signals = (before & ~(positive | nonPositive)) | (value > 0 ? positive : nonPositive)
        Observers.notify(object, before: before, changed: true)
    }

    /// object_bind VALUE: one CROI_PKT_TYPE_COUNTER packet to `port` with
    /// `key` once the value is at least `target` (now, if it is).
    static func waitAsync(_ table: borrowing HandleTable, _ handle: UInt32, port: borrowing ObjectRef, key: UInt64,
                          target: Int64) throws(Status) {
        let object = try table.get(handle, type: .counter, rights: .wait | .read)
        // Zircon raises at its observer limit and still registers (review fix).
        if Ports.overObserverLimit(port.object) {
            Policy.limitException(UInt32(CROI_EXCP_POLICY_CODE_PORT_TOO_MANY_OBSERVERS))
        }
        let record = try QueuedPacketPointer.allocate(PortPacket(key: key, type: UInt32(CROI_PKT_TYPE_COUNTER)),
                                                      table: table.address, handle: handle)
        port.object.retain()  // the observer's
        do throws(Status) {
            try Observers.bound(object.object, table, handle) { () throws(Status) in
                let value = valueLocked(object.object)
                if value >= target {
                    Observers.fireValuePort(port.object.address, record, target, value)
                    return
                }
                var observer = Observer(kind: .port(port: port.object.address, key: key, packet: record.address,
                                                    options: 0),
                                        trigger: 0, table: table.address, handle: handle)
                observer.byValue = true
                observer.atValue = target
                _ = try Observers.add(object.object, observer)
            }
        } catch {
            record.free()
            port.object.release()
            throw error
        }
    }
}
