import CKernel
import Synchronization

/// A process's handles (Zircon's handle table; processes come in K7):
/// slots of (object, rights). A handle value names a slot and its
/// generation, so a stale value is caught after the slot is reused: bits
/// 31:10 slot + 1, 9:2 generation, 1:0 set (Zircon's fixed bits).
struct HandleTableRecord: ~Copyable {
    struct Slot {
        var object: UInt64 = 0
        var rights = Rights(rawValue: 0)
        var generation: UInt32 = 0
    }

    let lock = SpinLock()
    /// A heap array of `capacity` slots, the first `used` of them in use or
    /// freed; 0 while there are none. (Not a UniqueArray, which traps when
    /// it can't grow.)
    var array: UInt64 = 0
    var used = 0
    var capacity = 0
    var count = 0
    /// No slot below this is free.
    var firstFree = 0
}

typealias HandleTablePointer = Record<HandleTableRecord>

extension Record where Pointee == HandleTableRecord {
    /// Slot `i`, below `used`. Lock held.
    subscript(_ i: Int) -> HandleTableRecord.Slot {
        @inline(__always) unsafeAddress {
            precondition(i >= 0 && i < pointee.used)
            return unsafe UnsafePointer<HandleTableRecord.Slot>(bitPattern: UInt(pointee.array))! + i
        }
        @inline(__always) nonmutating unsafeMutableAddress {
            precondition(i >= 0 && i < pointee.used)
            return unsafe UnsafeMutablePointer<HandleTableRecord.Slot>(bitPattern: UInt(pointee.array))! + i
        }
    }

    /// One more slot, empty; false with no memory. Lock held.
    func addSlot() -> Bool {
        if pointee.used == pointee.capacity {
            let capacity = max(8, pointee.capacity * 2)
            let stride = MemoryLayout<HandleTableRecord.Slot>.stride
            guard let raw = unsafe heap.allocate(size: capacity * stride, alignment: 16) else { return false }
            let slots = unsafe raw.bindMemory(to: HandleTableRecord.Slot.self, capacity: capacity)
            unsafe slots.initialize(repeating: HandleTableRecord.Slot(), count: capacity)
            if let old = unsafe UnsafeMutablePointer<HandleTableRecord.Slot>(bitPattern: UInt(pointee.array)) {
                unsafe slots.update(from: old, count: pointee.used)
                unsafe heap.free(UnsafeMutableRawPointer(old))
            }
            pointee.array = UInt64(UInt(bitPattern: raw))
            pointee.capacity = capacity
        }
        pointee.used += 1
        return true
    }
}

private typealias Table = HandleLife<KernelHandles>

/// The kernel's tables and objects as lib/handletable's world.
enum KernelHandles: HandleWorld {
    static var maxHandles: Int { HandleTable.maxHandles }
    static var generationMask: UInt32 { 0xFF }
    static var sameRights: UInt32 { Rights.sameRights.rawValue }
    static var duplicateRight: UInt32 { Rights.duplicate.rawValue }

    @inline(__always) static func withLock<R>(_ table: HandleTablePointer,
                            _ body: () throws(HandleError) -> R) throws(HandleError) -> R {
        try table.pointee.lock.withLock(body)
    }
    @inline(__always) static func precedes(_ a: HandleTablePointer, _ b: HandleTablePointer) -> Bool { a.address < b.address }
    @inline(__always) static func slotCount(_ table: HandleTablePointer) -> Int { table.pointee.used }
    @inline(__always) static func addSlot(_ table: HandleTablePointer) -> Bool { table.addSlot() }
    @inline(__always) static func object(_ table: HandleTablePointer, _ slot: Int) -> ObjectPointer? {
        let address = table[slot].object
        return address == 0 ? nil : ObjectPointer(address: address)
    }
    @inline(__always) static func rights(_ table: HandleTablePointer, _ slot: Int) -> UInt32 { table[slot].rights.rawValue }
    @inline(__always) static func generation(_ table: HandleTablePointer, _ slot: Int) -> UInt32 { table[slot].generation }
    @inline(__always) static func fill(_ table: HandleTablePointer, _ slot: Int, _ object: ObjectPointer, _ rights: UInt32) {
        table[slot].object = object.address
        table[slot].rights = Rights(rawValue: rights)
    }
    @inline(__always) static func empty(_ table: HandleTablePointer, _ slot: Int, generation: UInt32) {
        table[slot].object = 0
        table[slot].generation = generation
    }
    @inline(__always) static func firstFree(_ table: HandleTablePointer) -> Int { table.pointee.firstFree }
    @inline(__always) static func setFirstFree(_ table: HandleTablePointer, _ slot: Int) { table.pointee.firstFree = slot }
    @inline(__always) static func addCount(_ table: HandleTablePointer, _ delta: Int) { table.pointee.count += delta }

    static func withTable<R>(of process: ObjectPointer,
                             _ body: (HandleTablePointer?) throws(HandleError) -> R) throws(HandleError) -> R {
        try process.header.lock.withLock { () throws(HandleError) -> R in
            let address = ProcessPointer(object: process).pointee.handles?.address
            return try body(address.map { HandleTablePointer(address: $0) })
        }
    }

    @inline(__always) static func kind(_ object: ObjectPointer) -> ObjectType { object.header.type }
    @inline(__always) static func retain(_ object: ObjectPointer) { object.retain() }
    @inline(__always) static func release(_ object: ObjectPointer) { object.release() }
    @inline(__always) static func addHandleCount(_ object: ObjectPointer, _ delta: Int) {
        if delta > 0 {
            object.header.handleCount.wrappingAdd(1, ordering: .relaxed)
        } else {
            object.header.handleCount.wrappingSubtract(1, ordering: .relaxed)
        }
    }
    static func closed(_ table: HandleTablePointer, _ value: UInt32, _ object: ObjectPointer) {
        Observers.handleClosed(object, table: table.address, handle: value)
        object.handleGone()
        object.release()
    }
    static func taken(_ table: HandleTablePointer, _ value: UInt32, _ object: ObjectPointer) {
        Observers.handleClosed(object, table: table.address, handle: value)
    }
}

struct HandleTable: ~Copyable {
    private let table: HandleTablePointer

    static var maxHandles: Int { 1 << 20 }

    init() throws(Status) {
        guard let raw = unsafe heap.allocate(size: MemoryLayout<HandleTableRecord>.size,
                                             alignment: max(16, MemoryLayout<HandleTableRecord>.alignment)) else {
            throw .noMemory
        }
        unsafe raw.bindMemory(to: HandleTableRecord.self, capacity: 1).initialize(to: HandleTableRecord())
        table = HandleTablePointer(address: UInt64(UInt(bitPattern: raw)))
    }

    /// A non-owning view of a table that someone else owns and keeps alive
    /// (threads of one process share its table; K7). `forget()` it.
    static func borrowing(address: UInt64) -> HandleTable {
        HandleTable(view: HandleTablePointer(address: address))
    }

    private init(view: HandleTablePointer) {
        table = view
    }

    /// Ends a borrowed view without closing anything.
    @export(interface)
    consuming func forget() {
        discard self
    }

    /// Runs `body` with a borrowed view of the table at `address`.
    static func withBorrowed<R>(_ address: UInt64, _ body: (borrowing HandleTable) throws(Status) -> R) throws(Status) -> R {
        let table = borrowing(address: address)
        let result: R
        do throws(Status) {
            result = try body(table)
        } catch {
            table.forget()
            throw error
        }
        table.forget()
        return result
    }

    /// Identifies the table to observers (for cancellation on close).
    var address: UInt64 { table.address }

    var count: Int { table.pointee.lock.withLock { table.pointee.count } }

    /// The logic's error as the call's status.
    private static func status<R>(_ body: () throws(HandleError) -> R) throws(Status) -> R {
        do throws(HandleError) {
            return try body()
        } catch {
            switch error {
            case .badHandle: throw .badHandle
            case .wrongType: throw .wrongType
            case .accessDenied: throw .accessDenied
            case .invalidArgs: throw .invalidArgs
            case .noResources: throw .noResources
            case .noMemory: throw .noMemory
            case .badState: throw .badState
            }
        }
    }

    /// Adds a handle owning one reference to `object` (the caller's).
    func add(_ object: ObjectPointer, rights: Rights) throws(Status) -> UInt32 {
        try Self.status { () throws(HandleError) -> UInt32 in
            try Table.add(table, object, rights: rights.rawValue)
        }
    }

    /// A reference to the object behind `handle`, if it has `rights` (and,
    /// with `type`, is of that type). Zircon's order of errors: bad handle,
    /// wrong type, access denied.
    func get(_ handle: UInt32, type: ObjectType? = nil, rights: Rights = Rights()) throws(Status) -> ObjectRef {
        var have = Rights()
        return try get(handle, type: type, rights: rights, have: &have)
    }

    /// `get`, with the handle's rights in `have` from the same lookup
    /// (review fix: `get` then `rights(of:)` took the lock twice, and a
    /// slot reused in between paired one object with another's rights).
    func get(_ handle: UInt32, type: ObjectType? = nil, rights: Rights = Rights(),
             have: inout Rights) throws(Status) -> ObjectRef {
        let (object, held) = try Self.status { () throws(HandleError) -> (ObjectPointer, UInt32) in
            try Table.get(table, handle, kind: type, need: rights.rawValue)
        }
        have = Rights(rawValue: held)
        return ObjectRef(object: object)
    }

    /// A handle's rights alone (no object to pair them with).
    func rights(of handle: UInt32) throws(Status) -> Rights {
        Rights(rawValue: try Self.status { () throws(HandleError) -> UInt32 in try Table.rights(table, handle) })
    }

    /// Closes `handle`; waits through it are canceled.
    func close(_ handle: UInt32) throws(Status) {
        try Self.status { () throws(HandleError) -> Void in try Table.close(table, handle) }
    }

    /// Removes `handle` like `close`, but hands its reference and rights to
    /// the caller instead of dropping them.
    func take(_ handle: UInt32) throws(Status) -> (object: ObjectPointer, rights: Rights) {
        let (object, rights) = try Self.status { () throws(HandleError) -> (ObjectPointer, UInt32) in
            try Table.take(table, handle)
        }
        return (object, Rights(rawValue: rights))
    }

    /// A second handle to the same object with `rights` (a subset of the
    /// original's, or sameRights). Needs the duplicate right.
    func duplicate(_ handle: UInt32, rights: Rights) throws(Status) -> UInt32 {
        try Self.status { () throws(HandleError) -> UInt32 in
            try Table.duplicate(table, handle, rights: rights.rawValue)
        }
    }

    /// Replaces `handle` with a new one with `rights` (a subset); the old
    /// handle is gone even if this fails.
    func replace(_ handle: UInt32, rights: Rights) throws(Status) -> UInt32 {
        try Self.status { () throws(HandleError) -> UInt32 in
            try Table.replace(table, handle, rights: rights.rawValue)
        }
    }

    /// Moves `handle` (needs TRANSFER) into `process`'s table; its value
    /// there.
    func move(_ handle: UInt32, into process: ObjectPointer) throws(Status) -> UInt32 {
        try Self.status { () throws(HandleError) -> UInt32 in
            try Table.move(handle, from: table, into: process, need: Rights.transfer.rawValue)
        }
    }

    typealias Entry = (value: UInt32, object: UInt64, rights: Rights)

    /// Every live handle of the table at `address` (a process's, read
    /// under its lock so it can't go): value, object (retained: the caller
    /// releases), rights (ZX_INFO_HANDLE_TABLE, PROCESS_VMOS; K13e).
    static func snapshot(address: UInt64, into entries: inout UniqueArray<Entry>) {
        let table = HandleTablePointer(address: address)
        table.pointee.lock.withLock {
            for i in 0..<table.pointee.used where table[i].object != 0 {
                let slot = table[i]
                ObjectPointer(address: slot.object).retain()
                entries.append((Table.value(i, slot.generation), slot.object, slot.rights))
            }
        }
    }

    /// What a handle names, for the stuck report: it takes the table's lock
    /// only if it is free, and takes no reference.
    enum Peek {
        case found(type: ObjectType, koid: UInt64)
        case closed
        case busy
    }

    static func peek(address: UInt64, _ handle: UInt32) -> Peek {
        let record = HandleTablePointer(address: address)
        guard let saved = record.pointee.lock.tryAcquire() else { return .busy }
        defer { record.pointee.lock.release(saved) }
        let index: Int
        do throws(HandleError) { index = try Table.slot(record, handle) } catch { return .closed }
        let object = ObjectPointer(address: record[index].object)
        return .found(type: object.header.type, koid: object.header.koid)
    }

    /// `handle` of the table at `address` still names `object`. The caller
    /// keeps both alive.
    static func names(address: UInt64, _ handle: UInt32, _ object: ObjectPointer) -> Bool {
        let record = HandleTablePointer(address: address)
        return record.pointee.lock.withLock { () -> Bool in
            do throws(HandleError) {
                return record[try Table.slot(record, handle)].object == object.address
            } catch {
                return false
            }
        }
    }

    deinit {
        var handles = UniqueArray<UInt32>()
        table.pointee.lock.withLock {
            for i in 0..<table.pointee.used where table[i].object != 0 {
                handles.append(Table.value(i, table[i].generation))
            }
        }
        for i in 0..<handles.count { try? close(handles[i]) }
        if let slots = unsafe UnsafeMutableRawPointer(bitPattern: UInt(table.pointee.array)) { unsafe heap.free(slots) }
        let raw = unsafe UnsafeMutablePointer<HandleTableRecord>(bitPattern: UInt(table.address))!
        unsafe raw.deinitialize(count: 1)
        unsafe heap.free(UnsafeMutableRawPointer(raw))
    }
}
