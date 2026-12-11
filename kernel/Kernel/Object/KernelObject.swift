import CKernel
import Synchronization

/// The start of every kernel object (Zircon's Dispatcher): its type, koid,
/// signal state and observers, and a reference count held by handles and by
/// kernel code using it. Each object type's record has this as its first
/// field, so an `ObjectPointer` reaches both.
struct ObjectHeader: ~Copyable {
    let type: ObjectType
    let koid: UInt64
    let lock = SpinLock()
    var signals: UInt32 = 0
    /// Waits registered on it (intrusive list), and how many
    /// (`Observers.maxPerObject`). While it is being destroyed, `observers`
    /// links it on its thread's deferred list instead (`Objects`).
    var observers: ObserverPointer?
    var observerCount: UInt32 = 0
    let references = Atomic<Int>(1)
    /// Handles to it, in handle tables and in channel messages in flight
    /// (ZX_INFO_HANDLE_COUNT, K13a).
    let handleCount = Atomic<UInt32>(0)

    init(type: ObjectType) {
        self.type = type
        self.koid = Objects.nextKoid()
    }
}

/// A heap record, by address. Owns nothing: whoever holds the record's
/// lifetime rules frees it.
@safe struct Record<Pointee: ~Copyable>: Equatable {
    let address: UInt64

    var pointee: Pointee {
        unsafeAddress { unsafe UnsafePointer<Pointee>(bitPattern: UInt(address))! }
        nonmutating unsafeMutableAddress { unsafe UnsafeMutablePointer<Pointee>(bitPattern: UInt(address))! }
    }
}

/// A kernel object seen as its `Pointee`, whose first member is the header.
/// The type must already have been checked; holds no reference.
@safe struct ObjectRecord<Pointee: ~Copyable> {
    let object: ObjectPointer

    var pointee: Pointee {
        unsafeAddress { unsafe UnsafePointer<Pointee>(bitPattern: UInt(object.address))! }
        nonmutating unsafeMutableAddress { unsafe UnsafeMutablePointer<Pointee>(bitPattern: UInt(object.address))! }
    }
}

@safe struct ObjectPointer: Equatable {
    let address: UInt64

    var header: ObjectHeader {
        unsafeAddress { unsafe UnsafePointer<ObjectHeader>(bitPattern: UInt(address))! }
        nonmutating unsafeMutableAddress { unsafe UnsafeMutablePointer<ObjectHeader>(bitPattern: UInt(address))! }
    }

    func retain() {
        guard header.references.wrappingAdd(1, ordering: .relaxed).newValue > 1 else { panic("object: retained after release") }
    }

    /// Takes a reference unless the object is already on its way out
    /// (count 0): for references found through a non-owning link.
    func tryRetain() -> Bool {
        var current = header.references.load(ordering: .relaxed)
        while current > 0 {
            let (exchanged, original) = header.references.compareExchange(
                expected: current, desired: current + 1, ordering: .acquiring)
            if exchanged { return true }
            current = original
        }
        return false
    }

    /// Drops a reference; the last destroys the object (by type). A
    /// destroy drops references in turn (a channel's unread messages, a
    /// process's handles), and what a program builds can nest those
    /// without limit, so one met while the thread is already destroying
    /// waits on its list, and the outermost release frees them in a loop
    /// (Zircon's DeferredDeleter).
    func release() {
        guard header.references.wrappingSubtract(1, ordering: .acquiringAndReleasing).newValue == 0 else { return }
        guard header.observers == nil else { panic("object: destroyed with waits registered") }
        Objects.destroyDeferring(self)
    }

    /// A handle to it is gone for good (closed, or freed with the message
    /// carrying it): after the last, the type's on_zero_handles (Zircon's).
    /// The caller still holds the handle's reference.
    func handleGone() {
        if header.handleCount.wrappingSubtract(1, ordering: .acquiringAndReleasing).newValue == 0 {
            Objects.lastHandleClosed(self)
        }
    }

    /// A handle `HandleTable.take` handed over still counts until it is
    /// given up here: something else counts it now (a message, a table).
    func landed() {
        header.handleCount.wrappingSubtract(1, ordering: .relaxed)
    }

    /// Drops a taken handle that isn't placed anywhere after all (a refused
    /// channel write).
    func releaseTaken() {
        handleGone()
        release()
    }

    /// Clears then sets signal bits and runs the observers the new state
    /// satisfies. Lock order: object -> scheduler -> port packets.
    func updateSignals(clear: UInt32, set: UInt32) {
        header.lock.withLock { updateSignalsLocked(clear: clear, set: set) }
    }

    /// `updateSignals` with the object's lock held.
    func updateSignalsLocked(clear: UInt32, set: UInt32) {
        let before = header.signals
        header.signals = (before & ~clear) | set
        Observers.notify(self, before: before)
    }

    var signals: UInt32 { header.lock.withLock { header.signals } }
}

/// A reference held by kernel code (from `HandleTable.get`): released when
/// dropped.
struct ObjectRef: ~Copyable {
    let object: ObjectPointer

    var type: ObjectType { object.header.type }
    var koid: UInt64 { object.header.koid }

    deinit {
        object.release()
    }
}

enum Objects {
    static let live = Atomic<Int>(0)
    /// Zircon starts koids above the reserved low values.
    private static let koids = Atomic<UInt64>(1023)

    static func nextKoid() -> UInt64 { koids.wrappingAdd(1, ordering: .relaxed).newValue }

    /// A new object record holding `value` (whose first field is the
    /// header), with one reference.
    static func allocate<T: ~Copyable>(_ value: consuming T) -> ObjectPointer? {
        guard let raw = unsafe heap.allocate(size: MemoryLayout<T>.size,
                                             alignment: max(16, MemoryLayout<T>.alignment)) else { return nil }
        unsafe raw.bindMemory(to: T.self, capacity: 1).initialize(to: value)
        live.wrappingAdd(1, ordering: .relaxed)
        return ObjectPointer(address: UInt64(UInt(bitPattern: raw)))
    }

    /// Zircon's on_zero_handles: the last handle is gone, though kernel
    /// references may remain (a call waiting through a channel, a binding
    /// holding a port). A channel closes; a port's bindings are cancelled,
    /// so the ones holding it let it go. Called with no object or scheduler
    /// lock held, interrupts on: `handleGone`, from a handle's close, a
    /// message freed with the handle in it, or a taken handle dropped.
    static func lastHandleClosed(_ object: ObjectPointer) {
        switch object.header.type {
        case .channel: Channels.lastHandleClosed(object)
        case .port: Ports.lastHandleClosed(object)
        // A supply's reference keeps only their memory (D169): the device
        // side ends with the last handle.
        case .interrupt, .bti: SupplyLife<KernelSupplyWorld>.lastHandleClosed(object)
        default: break
        }
    }

    /// Destroys `object` (its last reference gone), or puts it on the
    /// running thread's list if that thread is destroying already. The list
    /// links through the header's `observers`, which is nil by now. With no
    /// thread yet (early boot) it destroys at once.
    static func destroyDeferring(_ object: ObjectPointer) {
        let saved = arch_interrupts_save()
        guard let me = Scheduler.cpus[Int(Cpu.current)].current else {
            arch_interrupts_restore(saved)
            destroy(object)
            return
        }
        if me.pointee.destroying {
            let head = me.pointee.deferredDestroy
            object.header.observers = head == 0 ? nil : ObserverPointer(address: head)
            me.pointee.deferredDestroy = object.address
            arch_interrupts_restore(saved)
            return
        }
        me.pointee.destroying = true
        arch_interrupts_restore(saved)
        var next: ObjectPointer? = object
        while let current = next {
            destroy(current)
            let again = arch_interrupts_save()
            let head = me.pointee.deferredDestroy
            if head == 0 {
                me.pointee.destroying = false
                next = nil
            } else {
                let popped = ObjectPointer(address: head)
                me.pointee.deferredDestroy = popped.header.observers?.address ?? 0
                popped.header.observers = nil
                next = popped
            }
            arch_interrupts_restore(again)
        }
    }

    private static func destroy(_ object: ObjectPointer) {
        switch object.header.type {
        case .port: Ports.destroy(object)
        case .vmo:
            let vmo = VmoPointer(object: object)
            vmo.pointee.lock.withLock { if vmo.pointee.object == object.address { vmo.pointee.object = 0 } }
            vmo.release()
            free(object, as: VmoObject.self)
        case .resource: Resources.destroy(object)
        case .job: Processes.destroyJob(object)
        case .process: Processes.destroyProcess(object)
        case .thread: Processes.destroyThread(object)
        case .vmar: Processes.destroyVmar(object)
        case .channel: Channels.destroy(object)
        case .pager: Pagers.destroy(object)
        case .suspendToken: Debug.destroyToken(object)
        case .log: DebugLogs.destroy(object)
        case .profile: free(object, as: ProfileObject.self)
        case .exception: Exceptions.destroy(object)
        case .interrupt: InterruptObjects.destroyObject(object)
        case .msi: Msis.destroy(object)
        case .iommu: Dma.destroyIommu(object)
        case .bti: Dma.destroyBti(object)
        case .pmt: Dma.destroyPmt(object)
        case .counter: free(object, as: CounterObject.self)
        case .memoryAccount: Accounts.destroy(object)
        case .msiFrame: MsiFrames.destroy(object)
        case .supply: Supplies.destroy(object)
        case .none: panic("object: destroying an untyped object")
        }
        live.wrappingSubtract(1, ordering: .relaxed)
    }

    static func free<T: ~Copyable>(_ object: ObjectPointer, as type: T.Type) {
        let raw = unsafe UnsafeMutablePointer<T>(bitPattern: UInt(object.address))!
        unsafe raw.deinitialize(count: 1)
        unsafe heap.free(UnsafeMutableRawPointer(raw))
    }
}
