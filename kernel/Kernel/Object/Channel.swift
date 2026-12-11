import CKernel
import Synchronization

/// Channels (K7b; Zircon's ChannelDispatcher). V1 cut eventpairs (D23): a
/// ring's peer death is its negotiating channel's PEER_CLOSED.
///
/// A channel is two endpoint objects sharing one lock (`PeerShared`),
/// each with a FIFO of messages its holder reads. A message owns its bytes
/// and a reference to each object whose handle travelled in it. Closing an
/// endpoint (its last reference) unlinks it from its peer, raises
/// PEER_CLOSED there, ends calls waiting on replies from it, and frees its
/// unread messages (outside the lock: they may hold the other endpoint).
///
/// `channel_call` (ext 2, IPC deadline donation): the caller registers a
/// call record (txid assigned by the kernel, high bit set) and blocks on
/// its wait queue. The thread that reads the call becomes that queue's
/// owner, so the caller's profile is lent to it (a deadline caller's
/// deadline: K3b inheritance) until its reply, matched by txid, wakes the
/// caller. Lock order: channel pair -> object -> scheduler.

// MARK: Shared state

/// The lock and identity two peers share (heap; freed with the second).
struct PeerShared: ~Copyable {
    let lock = SpinLock()
    let references = Atomic<Int>(2)
    /// The channel's id: the smaller endpoint koid (both ends know it).
    var id: UInt64 = 0
}

typealias PeerSharedPointer = Record<PeerShared>

extension Record where Pointee == PeerShared {
    static func allocate() -> PeerSharedPointer? {
        guard let raw = unsafe heap.allocate(size: MemoryLayout<PeerShared>.size, alignment: 16) else { return nil }
        unsafe raw.bindMemory(to: PeerShared.self, capacity: 1).initialize(to: PeerShared())
        return PeerSharedPointer(address: UInt64(UInt(bitPattern: raw)))
    }

    func release() {
        guard pointee.references.wrappingSubtract(1, ordering: .acquiringAndReleasing).newValue == 0 else { return }
        let raw = unsafe UnsafeMutablePointer<PeerShared>(bitPattern: UInt(address))!
        unsafe raw.deinitialize(count: 1)
        unsafe heap.free(UnsafeMutableRawPointer(raw))
    }
}

// MARK: Messages

/// A message's header; its bytes follow (rounded to 16), then its handles
/// (object address, rights), in one heap allocation. A message too big
/// for the heap's largest slab class keeps its bytes in pages of their
/// own instead, listed where the bytes would be (Zircon's BufferChain):
/// the heap would ask the PMM for contiguous pages, which it finds by
/// scanning up through every page in use, interrupts masked.
struct MessageHeader {
    var next: UInt64 = 0
    var bytes: UInt32
    var handles: UInt32
    var txid: UInt32
    /// The call it carries (a reference), or 0.
    var call: UInt64 = 0
    var flow: UInt64 = 0
}

typealias MessagePointer = Record<MessageHeader>

extension Record where Pointee == MessageHeader {
    private static var headerSize: Int { (MemoryLayout<MessageHeader>.size + 15) & ~15 }
    private static func bytesSize(_ count: UInt32) -> Int { (Int(count) + 15) & ~15 }
    private static var pageSize: Int { Int(KernelLayout.pageSize) }
    private static func pageCount(_ bytes: UInt32) -> Int { (Int(bytes) + pageSize - 1) / pageSize }

    private static func isPaged(bytes: UInt32, handles: UInt32) -> Bool {
        headerSize + bytesSize(bytes) + Int(handles) * 16 > Heap.classSize(Heap.classCount - 1)
    }

    /// The room between the header and the handles: the bytes, or the
    /// list of their pages.
    private static func regionSize(bytes: UInt32, handles: UInt32) -> Int {
        isPaged(bytes: bytes, handles: handles) ? (pageCount(bytes) * 8 + 15) & ~15 : bytesSize(bytes)
    }

    /// A message with room for `bytes` and `handles` (handles zeroed; the
    /// bytes not).
    static func allocate(bytes: UInt32, handles: UInt32) -> MessagePointer? {
        let size = headerSize + regionSize(bytes: bytes, handles: handles) + Int(handles) * 16
        guard let raw = unsafe heap.allocate(size: size, alignment: 16) else { return nil }
        unsafe raw.bindMemory(to: MessageHeader.self, capacity: 1)
            .initialize(to: MessageHeader(bytes: bytes, handles: handles, txid: 0))
        let message = MessagePointer(address: UInt64(UInt(bitPattern: raw)))
        for i in 0..<Int(handles) { message.setHandle(i, object: 0, rights: Rights(rawValue: 0)) }
        if isPaged(bytes: bytes, handles: handles) {
            for i in 0..<pageCount(bytes) {
                guard let phys = pmm.allocatePage(.alloc) else {
                    for j in 0..<i { pmm.free(unsafe message.pageList[j]) }
                    unsafe heap.free(raw)
                    return nil
                }
                unsafe message.pageList[i] = phys
            }
        }
        return message
    }

    private var paged: Bool { Self.isPaged(bytes: pointee.bytes, handles: pointee.handles) }
    private var region: UInt64 { address + UInt64(Self.headerSize) }
    private var pageList: UnsafeMutablePointer<UInt64> { unsafe UnsafeMutablePointer(bitPattern: UInt(region))! }

    /// Calls `body` with each piece of bytes `offset..<offset + count`, in
    /// order, and how far into the range it starts, until it returns false.
    /// False if one did.
    private func pieces(_ offset: Int, _ count: Int, _ body: (UnsafeMutableRawPointer, Int, Int) -> Bool) -> Bool {
        guard paged else {
            return unsafe body(UnsafeMutableRawPointer(bitPattern: UInt(region) + UInt(offset))!, 0, count)
        }
        var done = 0
        while done < count {
            let at = offset + done
            let within = at % Self.pageSize
            let length = min(Self.pageSize - within, count - done)
            let page = KernelLayout.physmap(unsafe pageList[at / Self.pageSize])
            guard unsafe body(UnsafeMutableRawPointer(bitPattern: UInt(page) + UInt(within))!, done, length) else {
                return false
            }
            done += length
        }
        return true
    }

    /// Fills its bytes from user memory at `source`; false on a fault.
    func copyIn(from source: UInt64) -> Bool {
        unsafe pieces(0, Int(pointee.bytes)) { at, done, length in
            unsafe UserCopy.from(at, source + UInt64(done), UInt64(length)) == 0
        }
    }

    /// Copies its bytes to user memory at `destination`; false on a fault.
    func copyOut(to destination: UInt64) -> Bool {
        unsafe pieces(0, Int(pointee.bytes)) { at, done, length in
            unsafe UserCopy.to(destination + UInt64(done), UnsafeRawPointer(at), UInt64(length)) == 0
        }
    }

    /// Writes `source` into its bytes at `offset`.
    func store(_ source: UnsafeRawBufferPointer, at offset: Int) {
        guard source.count > 0 else { return }
        _ = unsafe pieces(offset, source.count) { at, done, length in
            unsafe at.copyMemory(from: source.baseAddress! + done, byteCount: length)
            return true
        }
    }

    func store<T>(_ value: T, at offset: Int) {
        withUnsafeBytes(of: value) { unsafe store($0, at: offset) }
    }

    /// Zeroes its bytes.
    func zero() {
        _ = unsafe pieces(0, Int(pointee.bytes)) { at, _, length in
            unsafe at.initializeMemory(as: UInt8.self, repeating: 0, count: length)
            return true
        }
    }

    /// The txid's place: its first four bytes (always in its first piece).
    var firstWord: UInt32 {
        get {
            guard pointee.bytes >= 4 else { return 0 }
            let at = paged ? KernelLayout.physmap(unsafe pageList[0]) : region
            return unsafe UnsafePointer<UInt32>(bitPattern: UInt(at))!.pointee
        }
        nonmutating set {
            let at = paged ? KernelLayout.physmap(unsafe pageList[0]) : region
            unsafe UnsafeMutablePointer<UInt32>(bitPattern: UInt(at))!.pointee = newValue
        }
    }

    func handle(_ i: Int) -> (object: UInt64, rights: Rights) {
        let at = unsafe UnsafePointer<UInt64>(bitPattern: UInt(handleSlot(i)))!
        return unsafe (at[0], Rights(rawValue: UInt32(truncatingIfNeeded: at[1])))
    }

    /// Puts a handle in slot `i` (an object counts it as one in flight:
    /// ZX_INFO_HANDLE_COUNT), or clears it (0: the caller uncounts what it
    /// took out).
    func setHandle(_ i: Int, object: UInt64, rights: Rights) {
        if object != 0 { ObjectPointer(address: object).header.handleCount.wrappingAdd(1, ordering: .relaxed) }
        let at = unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(handleSlot(i)))!
        unsafe at[0] = object
        unsafe at[1] = UInt64(rights.rawValue)
    }

    private func handleSlot(_ i: Int) -> UInt64 {
        region + UInt64(Self.regionSize(bytes: pointee.bytes, handles: pointee.handles)) + UInt64(i) * 16
    }

    /// Frees it, dropping the objects it still holds and its call.
    func free() {
        for i in 0..<Int(pointee.handles) {
            let object = handle(i).object
            if object != 0 {
                ObjectPointer(address: object).handleGone()
                ObjectPointer(address: object).release()
            }
        }
        if pointee.call != 0 { CallRecordPointer(address: pointee.call).release() }
        if paged {
            for i in 0..<Self.pageCount(pointee.bytes) { pmm.free(unsafe pageList[i]) }
        }
        unsafe heap.free(UnsafeMutableRawPointer(bitPattern: UInt(address))!)
    }
}

// MARK: Calls

struct CallRecord: ~Copyable {
    /// `canceled`: the end it was made through lost its last handle.
    enum State { case pending, replied, peerClosed, canceled, abandoned }

    /// The caller waits here (an owned queue while a server holds the
    /// call). First, so the record's address is the queue's: no separate
    /// allocation per call.
    var waiters = QueueHead()
    var txid: UInt32
    var state = State.pending
    var reply: UInt64 = 0
    var flow: UInt64
    /// The caller's trace id (DONATE records name it).
    let callerTraceId: UInt32
    let references = Atomic<Int>(1)
}

typealias CallRecordPointer = Record<CallRecord>

extension Record where Pointee == CallRecord {
    static func allocate(txid: UInt32, flow: UInt64) -> CallRecordPointer? {
        guard let raw = unsafe heap.allocate(size: MemoryLayout<CallRecord>.size, alignment: 16) else { return nil }
        let caller = Scheduler.current.pointee.traceId
        unsafe raw.bindMemory(to: CallRecord.self, capacity: 1)
            .initialize(to: CallRecord(txid: txid, flow: flow, callerTraceId: caller))
        return CallRecordPointer(address: UInt64(UInt(bitPattern: raw)))
    }

    /// The caller's wait queue, inside the record.
    var queue: QueuePointer { QueuePointer(address: address) }

    func retain() { pointee.references.wrappingAdd(1, ordering: .relaxed) }

    func release() {
        guard pointee.references.wrappingSubtract(1, ordering: .acquiringAndReleasing).newValue == 0 else { return }
        if pointee.reply != 0 { MessagePointer(address: pointee.reply).free() }
        let raw = unsafe UnsafeMutablePointer<CallRecord>(bitPattern: UInt(address))!
        unsafe raw.deinitialize(count: 1)
        unsafe heap.free(UnsafeMutableRawPointer(raw))
    }
}

// MARK: Endpoints

struct ChannelObject: ~Copyable {
    var header = ObjectHeader(type: .channel)
    let shared: PeerSharedPointer
    /// The other endpoint (not retained), 0 once it closed.
    var peer: UInt64 = 0
    var peerKoid: UInt64 = 0
    var head: UInt64 = 0
    var tail: UInt64 = 0
    var queued = 0
    /// Calls made through this endpoint, waiting for replies.
    var calls = UniqueArray<UInt64>()
    var nextTxid: UInt32 = 0
    /// Closed (`ChannelLife.close`): its last handle went, or, for an end
    /// that never had one, its last reference.
    var closed = false

    /// ZX_DEFAULT_CHANNEL_RIGHTS: no DUPLICATE (an endpoint has one reader).
    static var defaultRights: Rights { Rights.basic.subtracting(.duplicate).union(.read | .write | .signal) }
}

typealias ChannelPointer = ObjectRecord<ChannelObject>

enum Channels {
    // MARK: Creation and closing

    static func create() throws(Status) -> (ObjectPointer, ObjectPointer) {
        guard let shared = PeerSharedPointer.allocate() else { throw .noMemory }
        guard let a = Objects.allocate(ChannelObject(shared: shared)) else {
            shared.release()
            shared.release()
            throw .noMemory
        }
        guard let b = Objects.allocate(ChannelObject(shared: shared)) else {
            a.release()
            shared.release()
            throw .noMemory
        }
        let ca = ChannelPointer(object: a), cb = ChannelPointer(object: b)
        ca.pointee.peer = b.address
        cb.pointee.peer = a.address
        ca.pointee.peerKoid = b.header.koid
        cb.pointee.peerKoid = a.header.koid
        shared.pointee.id = min(a.header.koid, b.header.koid)
        a.updateSignals(clear: 0, set: CROI_SIGNAL_WRITABLE)
        b.updateSignals(clear: 0, set: CROI_SIGNAL_WRITABLE)
        return (a, b)
    }

    /// The endpoint's last handle is gone (`Objects.lastHandleClosed`,
    /// Zircon's on_zero_handles): it closes, though kernel references (a
    /// call waiting through it) may keep its record. No lock held.
    static func lastHandleClosed(_ object: ObjectPointer) {
        Pairs.close(object)
    }

    /// The endpoint's record is going (Objects.destroy): closed, if no
    /// handle ever closed it, then freed with its unread messages (outside
    /// the lock: they may hold the other endpoint).
    static func destroy(_ object: ObjectPointer) {
        Pairs.close(object)
        let me = ChannelPointer(object: object)
        let shared = me.pointee.shared
        let unread = shared.pointee.lock.withLock { () -> UInt64 in
            let head = me.pointee.head
            me.pointee.head = 0
            me.pointee.tail = 0
            return head
        }
        var cursor = unread
        while cursor != 0 {
            let message = MessagePointer(address: cursor)
            cursor = message.pointee.next
            message.free()
        }
        shared.release()
        Objects.free(object, as: ChannelObject.self)
    }

    /// Wakes a call's caller (its state already decided) and ends any
    /// donation to whoever received it. Drops the reference passed in.
    fileprivate static func finishCall(_ call: CallRecordPointer) {
        Scheduler.locked {
            Scheduler.setOwner(call.queue, nil)
            Scheduler.wakeAll(call.queue)
        }
        call.release()
    }

    // MARK: Writing and reading

    /// Delivers `message` to the peer of `object`: as the reply to a call
    /// waiting there with its txid, or into the peer's queue. Consumes the
    /// message, even on failure (PEER_CLOSED).
    /// Zircon's limit on a channel's queue: a write past it raises a
    /// CHANNEL_FULL_WRITE policy exception on the writer (the message is
    /// still queued). Review fix: queues had no bound.
    static let maxPending = 3500

    /// Queues `message` on the peer, or hands it to a pending call whose
    /// txid it carries (`matchingCalls`; a call's own request never is a
    /// reply: review fix, both ends' first txids are the same). True when
    /// the peer's queue is now past `maxPending`.
    @discardableResult
    static func write(_ object: ObjectPointer, _ message: MessagePointer, matchingCalls: Bool = true) throws(Status)
        -> Bool {
        let me = ChannelPointer(object: object)
        let shared = me.pointee.shared
        message.pointee.flow = croi_flow_id(shared.pointee.id, message.pointee.txid)
        Trace.event(CROI_TRACE_IPC, UInt16(CROI_TK_CHANNEL_WRITE), message.pointee.flow,
                    UInt64(message.pointee.bytes) | UInt64(message.pointee.handles) << 32)
        switch Pairs.write(object, message, matchingCalls: matchingCalls) {
        case .refused:
            message.free()
            throw .peerClosed
        case .replied(let call):
            finishCall(call)
            return false
        case .queued(let depth):
            return depth > maxPending
        }
    }

    /// The next message's size, without taking it: nil if there is none
    /// (with why: SHOULD_WAIT or PEER_CLOSED).
    static func peek(_ object: ObjectPointer) throws(Status) -> (bytes: UInt32, handles: UInt32) {
        let me = ChannelPointer(object: object)
        do throws(Status) {
            return try me.pointee.shared.pointee.lock.withLock { () throws(Status) -> (UInt32, UInt32) in
                guard me.pointee.head != 0 else { throw me.pointee.peer == 0 ? .peerClosed : .shouldWait }
                let first = MessagePointer(address: me.pointee.head)
                return (first.pointee.bytes, first.pointee.handles)
            }
        } catch {
            if error == .shouldWait { Pairs.foundEmpty(object) }
            throw error
        }
    }

    /// Takes the next message if it fits `limit` (the sizes the reader
    /// checked its buffers for), else nil: another reader took the one it
    /// peeked (review fix: it then copied a bigger message into the
    /// smaller buffers). A call's request still carries its record: the
    /// reader takes it with `takeCall`, and lends once it has delivered.
    static func read(_ object: ObjectPointer, ifFits limit: (bytes: UInt32, handles: UInt32)) throws(Status)
        -> MessagePointer? {
        try take(object) { bytes, handles in bytes <= limit.bytes && handles <= limit.handles }
    }

    /// The next message if it doesn't fit `capacity` (MAY_DISCARD), else
    /// nil. Its caller, if it is a call's request, lends to no one.
    static func discard(_ object: ObjectPointer, ifLargerThan capacity: (bytes: UInt32, handles: UInt32)) -> MessagePointer? {
        (try? take(object) { bytes, handles in bytes > capacity.bytes || handles > capacity.handles }) ?? nil
    }

    private static func take(_ object: ObjectPointer, _ accept: (UInt32, UInt32) -> Bool) throws(Status)
        -> MessagePointer? {
        let message: MessagePointer
        switch Pairs.read(object, { accept($0.pointee.bytes, $0.pointee.handles) }) {
        case .peerClosed: throw .peerClosed
        case .shouldWait: throw .shouldWait
        case .refused: return nil
        case .message(let taken): message = taken
        }
        Trace.event(CROI_TRACE_IPC, UInt16(CROI_TK_CHANNEL_READ), message.pointee.flow,
                    UInt64(message.pointee.bytes) | UInt64(message.pointee.handles) << 32)
        return message
    }

    /// The call record a read request carries (its reference, to give to
    /// `lend`), now off the message; nil for a plain message.
    static func takeCall(_ message: MessagePointer) -> CallRecordPointer? {
        guard message.pointee.call != 0 else { return nil }
        let call = CallRecordPointer(address: message.pointee.call)
        message.pointee.call = 0
        return call
    }

    /// The request of `call` reached its reader (the running thread): it
    /// owns the caller's queue, so the caller's profile is lent to it until
    /// the reply (ext 2). Only for a delivered request: one discarded, or
    /// lost to a fault on the way out, would lend to a thread that never
    /// answers. Drops the reference `takeCall` gave.
    static func lend(_ call: CallRecordPointer?) {
        guard let call else { return }
        Scheduler.locked {
            guard call.pointee.state == .pending else { return }
            // The caller may not have blocked yet: it lends once it does.
            if Scheduler.setOwner(call.queue, Scheduler.current) {
                Trace.event(CROI_TRACE_IPC, UInt16(CROI_TK_DONATE), call.pointee.flow,
                            UInt64(call.pointee.callerTraceId))
            }
        }
        call.release()
    }

    /// channel_call: writes `message` as a call (its first four bytes get
    /// a kernel txid) and waits until `deadline` for the reply.
    static func call(_ object: ObjectPointer, _ message: MessagePointer, deadline: UInt64) throws(Status) -> MessagePointer {
        let me = ChannelPointer(object: object)
        let shared = me.pointee.shared
        guard message.pointee.bytes >= 4 else {
            message.free()
            throw .invalidArgs
        }
        guard let call = CallRecordPointer.allocate(txid: 0, flow: 0) else {
            message.free()
            throw .noMemory
        }
        // Its txid and its place among the pending calls in one locked step.
        let txid = shared.pointee.lock.withLock { () -> UInt32 in
            me.pointee.nextTxid = (me.pointee.nextTxid + 1) & 0x7FFF_FFFF
            let txid = me.pointee.nextTxid | 0x8000_0000
            call.pointee.txid = txid
            call.pointee.flow = croi_flow_id(shared.pointee.id, txid)
            me.pointee.calls.append(call.address)
            return txid
        }
        message.firstWord = txid
        message.pointee.txid = txid
        call.retain()  // the message's
        message.pointee.call = call.address
        var failure: Status? = nil
        do throws(Status) {
            // A request never matches a pending call (Zircon writes it with
            // write_self_locked).
            if try write(object, message, matchingCalls: false) {
                Policy.limitException(UInt32(CROI_EXCP_POLICY_CODE_CHANNEL_FULL_WRITE))
            }
        } catch {
            failure = error
        }
        var interrupted = false
        var timedOut = false
        if failure == nil {
            Scheduler.locked {
                while call.pointee.state == .pending {
                    let result = Scheduler.block(on: call.queue, deadline: deadline, interruptible: true)
                    if result == .interrupted {
                        interrupted = true
                        return
                    }
                    if result == .timedOut, call.pointee.state == .pending {
                        timedOut = true
                        return
                    }
                }
            }
        }
        // Done waiting: unregister, end any donation, take the reply.
        let replied = Pairs.endCall(object, call) { $0.pointee.state == .replied }
        _ = Scheduler.locked { Scheduler.setOwner(call.queue, nil) }
        var reply: MessagePointer? = nil
        if replied {
            reply = MessagePointer(address: call.pointee.reply)
            call.pointee.reply = 0
        }
        let canceled = call.pointee.state == .canceled  // its last handle closed meanwhile
        call.release()
        if let failure { throw failure }
        if let reply { return reply }
        if interrupted || canceled { throw .canceled }
        if timedOut { throw .timedOut }
        throw .peerClosed
    }

    /// The koid of a channel's peer, else 0.
    static func relatedKoid(_ object: ObjectPointer) -> UInt64 {
        object.header.type == .channel ? ChannelPointer(object: object).pointee.peerKoid : 0
    }
}

// MARK: The world of lib/channellife

/// Queues, READABLE and replies (lib/channellife/ChannelLife.swift) over the
/// kernel's endpoints.
typealias Pairs = ChannelLife<KernelChannels>

enum KernelChannels: ChannelWorld {
    typealias End = ObjectPointer
    typealias Message = MessagePointer
    typealias Call = CallRecordPointer

    private static func channel(_ end: ObjectPointer) -> ChannelPointer { ChannelPointer(object: end) }

    static func withPairLock<R>(_ end: ObjectPointer, _ body: () -> R) -> R {
        channel(end).pointee.shared.pointee.lock.withLock { body() }
    }
    static func peer(_ end: ObjectPointer) -> ObjectPointer? {
        let peer = channel(end).pointee.peer
        return peer == 0 ? nil : ObjectPointer(address: peer)
    }
    static func unlinkPeer(_ end: ObjectPointer) { channel(end).pointee.peer = 0 }
    static func first(_ end: ObjectPointer) -> MessagePointer? {
        let head = channel(end).pointee.head
        return head == 0 ? nil : MessagePointer(address: head)
    }
    static func append(_ end: ObjectPointer, _ message: MessagePointer) -> Int {
        let them = channel(end)
        if them.pointee.tail != 0 {
            MessagePointer(address: them.pointee.tail).pointee.next = message.address
        } else {
            them.pointee.head = message.address
        }
        them.pointee.tail = message.address
        them.pointee.queued += 1
        return them.pointee.queued
    }
    static func removeFirst(_ end: ObjectPointer) {
        let me = channel(end)
        let first = MessagePointer(address: me.pointee.head)
        me.pointee.head = first.pointee.next
        if me.pointee.head == 0 { me.pointee.tail = 0 }
        me.pointee.queued -= 1
        first.pointee.next = 0
    }
    static func pendingCall(_ end: ObjectPointer, answeredBy message: MessagePointer) -> CallRecordPointer? {
        guard message.pointee.txid != 0 else { return nil }
        let them = channel(end)
        for i in 0..<them.pointee.calls.count {
            let call = CallRecordPointer(address: them.pointee.calls[i])
            if call.pointee.txid == message.pointee.txid, call.pointee.state == .pending { return call }
        }
        return nil
    }
    static func reply(_ call: CallRecordPointer, _ message: MessagePointer) {
        call.pointee.state = .replied
        call.pointee.reply = message.address
        call.retain()
    }
    static func isPending(_ call: CallRecordPointer) -> Bool { call.pointee.state == .pending }
    static func abandon(_ call: CallRecordPointer) { call.pointee.state = .abandoned }
    static func forget(_ end: ObjectPointer, _ call: CallRecordPointer) {
        let me = channel(end)
        for i in 0..<me.pointee.calls.count where me.pointee.calls[i] == call.address {
            _ = me.pointee.calls.remove(at: i)
            break
        }
    }
    static func markClosed(_ end: ObjectPointer) -> Bool {
        let me = channel(end)
        guard !me.pointee.closed else { return false }
        me.pointee.closed = true
        return true
    }
    static func anyPendingCall(_ end: ObjectPointer) -> CallRecordPointer? {
        let me = channel(end)
        for i in 0..<me.pointee.calls.count {
            let call = CallRecordPointer(address: me.pointee.calls[i])
            if call.pointee.state == .pending { return call }
        }
        return nil
    }
    static func end(_ call: CallRecordPointer, _ how: CallEnd) {
        call.pointee.state = how == .canceled ? .canceled : .peerClosed
        call.retain()
    }
    static func finish(_ call: CallRecordPointer) { Channels.finishCall(call) }
    static func showPeerClosed(_ end: ObjectPointer) {
        end.updateSignals(clear: CROI_SIGNAL_WRITABLE, set: CROI_SIGNAL_PEER_CLOSED)
    }
    static func tryRetain(_ end: ObjectPointer) -> Bool { end.tryRetain() }
    static func release(_ end: ObjectPointer) { end.release() }
    static func readableShows(_ end: ObjectPointer) -> Bool { end.signals & CROI_SIGNAL_READABLE != 0 }
    static func showReadable(_ end: ObjectPointer, _ readable: Bool) {
        end.updateSignals(clear: readable ? 0 : CROI_SIGNAL_READABLE, set: readable ? CROI_SIGNAL_READABLE : 0)
    }
}
