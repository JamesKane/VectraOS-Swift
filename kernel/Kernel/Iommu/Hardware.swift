import _Volatile
import CKernel
import Fmt
import PageTables

/// A unit's registers, mapped at `registers`.
protocol RegisterBlock {
    var registers: UInt64 { get }
}

extension RegisterBlock {
    func read32(_ offset: UInt64) -> UInt32 {
        unsafe VolatileMappedRegister<UInt32>(unsafeBitPattern: UInt(registers + offset)).load()
    }
    func write32(_ offset: UInt64, _ value: UInt32) {
        unsafe VolatileMappedRegister<UInt32>(unsafeBitPattern: UInt(registers + offset)).store(value)
    }
    func read64(_ offset: UInt64) -> UInt64 {
        unsafe VolatileMappedRegister<UInt64>(unsafeBitPattern: UInt(registers + offset)).load()
    }
    func write64(_ offset: UInt64, _ value: UInt64) {
        unsafe VolatileMappedRegister<UInt64>(unsafeBitPattern: UInt(registers + offset)).store(value)
    }
}

/// Registers before there is a unit record to reach them through.
struct Registers: RegisterBlock {
    let registers: UInt64

    /// Maps `size` bytes of device registers at physical `base`.
    static func map(_ base: UInt64, size: UInt64) throws(Status) -> Registers {
        do throws(VmError) {
            return Registers(registers: try kernelAspace.mapPhysical(
                base, size: size, .device))
        } catch {
            throw .noMemory
        }
    }
}

/// A unit's domain ids (ASIDs, PSCIDs) in use, a bit each; ids above 1023
/// aren't used.
struct DomainIds {
    private var words = InlineArray<16, UInt64>(repeating: 0)

    /// The `kept` lowest ids (under 64) are never handed out.
    init(kept: Int) { words[0] = 1 << UInt64(kept) - 1 }

    /// The lowest free id in `range`, now in use.
    mutating func claim(_ range: Range<Int>) throws(Status) -> UInt16 {
        for id in range where words[id / 64] & (1 << UInt64(id % 64)) == 0 {
            words[id / 64] |= 1 << UInt64(id % 64)
            return UInt16(id)
        }
        throw .noResources
    }

    mutating func release(_ id: UInt16) {
        words[Int(id) / 64] &= ~(1 << UInt64(id % 64))
    }
}

/// What the drivers share around their hardware.
extension Iommus {
    /// Polls until `done`, one second at most.
    static func wait(until done: () -> Bool) throws(Status) {
        let giveUp = Clock.now() + 1_000_000_000
        while !done() {
            guard Clock.now() < giveUp else { throw .timedOut }
            arch_spin_pause()
        }
    }

    /// Whether a command and its wait finished.
    static func completed(_ command: () throws(Status) -> Void) -> Bool {
        do throws(Status) {
            try command()
            return true
        } catch {
            return false
        }
    }

    /// A heap record holding `value` (a unit or a domain), or nil.
    static func allocateRecord<T: ~Copyable>(_ value: consuming T) -> UInt64? {
        guard let raw = unsafe heap.allocate(size: MemoryLayout<T>.size, alignment: 64) else { return nil }
        unsafe raw.bindMemory(to: T.self, capacity: 1).initialize(to: value)
        return UInt64(UInt(bitPattern: raw))
    }

    /// Keeps a heap copy of an iommu_create descriptor in place of the one
    /// at `address` (0: none).
    static func keep(_ descriptor: RawSpan, at address: inout UInt64, size: inout Int) throws(Status) {
        guard let copy = unsafe heap.allocate(size: descriptor.byteCount) else { throw .noMemory }
        descriptor.withUnsafeBytes { unsafe copy.copyMemory(from: $0.baseAddress!, byteCount: $0.count) }
        if address != 0 { unsafe heap.free(UnsafeMutableRawPointer(bitPattern: UInt(address))!) }
        address = UInt64(UInt(bitPattern: copy))
        size = descriptor.byteCount
    }

    /// A PCI requester id, as bus:device.function.
    static func write(requester id: UInt16, to console: Uart) {
        console.write(hex: UInt64(id >> 8))
        console.write(":")
        console.write(hex: UInt64((id >> 3) & 0x1F))
        console.write(".")
        console.write(decimal: UInt64(id & 7))
    }

    /// The line after a batch whose first four records were logged.
    static func logUnshown(_ count: Int, _ what: StaticString) {
        guard count > 4, let console = panicConsole else { return }
        console.write("iommu: ")
        console.write(decimal: UInt64(count - 4))
        console.write(" more ")
        console.write(what)
        console.write("\n")
    }
}
