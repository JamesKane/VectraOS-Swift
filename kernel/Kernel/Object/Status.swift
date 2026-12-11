import CroiAbi

/// Status codes, rights, signals and object types, with Zircon's values
/// (zircon/errors.h, rights.h, types.h), since croi keeps its ABI. The
/// values are the ABI headers' (object.h, D45): the enums need literals,
/// so a host test (kernel/tests/Abi) checks them against the header.
enum Status: Int32, Error, Equatable {
    case internalError = -1
    case notSupported = -2
    case noResources = -3
    case noMemory = -4
    case invalidArgs = -10
    case badHandle = -11
    case wrongType = -12
    case outOfRange = -14
    case bufferTooSmall = -15
    case badState = -20
    case timedOut = -21
    case shouldWait = -22
    case canceled = -23
    case peerClosed = -24
    case notFound = -25
    case alreadyExists = -26
    case alreadyBound = -27
    case unavailable = -28
    case accessDenied = -30
    case io = -40
    case ioDataIntegrity = -42
    case fileBig = -53
    case noSpace = -54
}

/// Option-set bit flags for the kernel, without OptionSet's array-literal
/// syntax: `[.read, .write]` builds an Array (a heap allocation, and with
/// it Swift's refcounting runtime, which the kernel can't have) unless the
/// optimizer folds it to a constant, and whether it does depends on
/// unrelated code around it: three changes in a row failed the no-ARC
/// link check that way. Combine with `|` (a constant expression); `init()`
/// is the empty set.
protocol BitFlags: Equatable {
    associatedtype RawValue: FixedWidthInteger
    var rawValue: RawValue { get }
    init(rawValue: RawValue)
}

extension BitFlags {
    @inline(__always) init() { self.init(rawValue: 0) }

    @inline(__always) static func | (a: Self, b: Self) -> Self { Self(rawValue: a.rawValue | b.rawValue) }

    var isEmpty: Bool { rawValue == 0 }
    func contains(_ other: Self) -> Bool { rawValue & other.rawValue == other.rawValue }
    func isSuperset(of other: Self) -> Bool { contains(other) }
    func union(_ other: Self) -> Self { self | other }
    func intersection(_ other: Self) -> Self { Self(rawValue: rawValue & other.rawValue) }
    func subtracting(_ other: Self) -> Self { Self(rawValue: rawValue & ~other.rawValue) }
    mutating func insert(_ other: Self) { self = self | other }
    mutating func remove(_ other: Self) { self = subtracting(other) }
    mutating func formUnion(_ other: Self) { self = self | other }
    mutating func subtract(_ other: Self) { self = subtracting(other) }
}

struct Rights: BitFlags {
    let rawValue: UInt32
    static var duplicate: Rights { Rights(rawValue: CROI_RIGHT_DUPLICATE) }
    static var transfer: Rights { Rights(rawValue: CROI_RIGHT_TRANSFER) }
    static var read: Rights { Rights(rawValue: CROI_RIGHT_READ) }
    static var write: Rights { Rights(rawValue: CROI_RIGHT_WRITE) }
    static var execute: Rights { Rights(rawValue: CROI_RIGHT_EXECUTE) }
    static var map: Rights { Rights(rawValue: CROI_RIGHT_MAP) }
    static var getProperty: Rights { Rights(rawValue: CROI_RIGHT_GET_PROPERTY) }
    static var setProperty: Rights { Rights(rawValue: CROI_RIGHT_SET_PROPERTY) }
    static var enumerate: Rights { Rights(rawValue: CROI_RIGHT_ENUMERATE) }
    static var destroy: Rights { Rights(rawValue: CROI_RIGHT_DESTROY) }
    static var getPolicy: Rights { Rights(rawValue: CROI_RIGHT_GET_POLICY) }
    static var setPolicy: Rights { Rights(rawValue: CROI_RIGHT_SET_POLICY) }
    static var signal: Rights { Rights(rawValue: CROI_RIGHT_SIGNAL) }
    /// croi's (D87): post notes to a process.
    static var note: Rights { Rights(rawValue: CROI_RIGHT_NOTE) }
    static var wait: Rights { Rights(rawValue: CROI_RIGHT_WAIT) }
    static var inspect: Rights { Rights(rawValue: CROI_RIGHT_INSPECT) }
    static var manageJob: Rights { Rights(rawValue: CROI_RIGHT_MANAGE_JOB) }
    static var manageProcess: Rights { Rights(rawValue: CROI_RIGHT_MANAGE_PROCESS) }
    static var manageThread: Rights { Rights(rawValue: CROI_RIGHT_MANAGE_THREAD) }
    static var applyProfile: Rights { Rights(rawValue: CROI_RIGHT_APPLY_PROFILE) }
    static var opChildren: Rights { Rights(rawValue: CROI_RIGHT_OP_CHILDREN) }
    static var resize: Rights { Rights(rawValue: CROI_RIGHT_RESIZE) }
    static var attachVmo: Rights { Rights(rawValue: CROI_RIGHT_ATTACH_VMO) }
    static var manageVmo: Rights { Rights(rawValue: CROI_RIGHT_MANAGE_VMO) }
    /// croi's (K15a): VMOs may be charged to this memory account.
    static var charge: Rights { Rights(rawValue: CROI_RIGHT_CHARGE) }
    /// duplicate/replace: keep the source handle's rights.
    static var sameRights: Rights { Rights(rawValue: CROI_RIGHT_SAME_RIGHTS) }

    static var basic: Rights { Rights(rawValue: CROI_RIGHTS_BASIC) }
}

/// Signal bits (zx_signals_t).
enum Signals {
    /// Event: signaled. (Bit 3, __ZX_OBJECT_SIGNALED.)
    static var signaled: UInt32 { CROI_SIGNAL_SIGNALED }
    /// Process/thread/job terminated (ZX_TASK_TERMINATED, signal 3).
    static var taskTerminated: UInt32 { CROI_SIGNAL_TASK_TERMINATED }
    /// Thread running (ZX_THREAD_RUNNING, signal 4).
    static var threadRunning: UInt32 { CROI_SIGNAL_THREAD_RUNNING }
    /// Job: no child jobs (signal 4) / no child processes (signal 5).
    static var jobNoJobs: UInt32 { CROI_SIGNAL_JOB_NO_JOBS }
    static var jobNoProcesses: UInt32 { CROI_SIGNAL_JOB_NO_PROCESSES }
    /// Process: a note waits to be taken (croi's, D87; signal 5).
    static var processNote: UInt32 { CROI_SIGNAL_PROCESS_NOTE }
}

/// zx_obj_type_t.
enum ObjectType: UInt32 {
    case none = 0
    case process = 1
    case thread = 2
    case vmo = 3
    case channel = 4
    case port = 6
    case interrupt = 9
    case log = 12
    case resource = 15
    case pager = 28
    case suspendToken = 27
    case job = 17
    case vmar = 18
    case iommu = 23
    case bti = 24
    case pmt = 26
    case profile = 25
    case exception = 29
    case msi = 32
    case counter = 34
    case memoryAccount = 49  // croi's (K15a)
    case msiFrame = 64  // croi's (D156)
    case supply = 65  // croi's (D169)
}
