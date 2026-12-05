import CKernel
import Fmt
import Synchronization

/// Boot self-test for K5c: VMO objects and their mapping rights, resources
/// (root mints; the tracing resource gates trace_configure), and the trace
/// rings as read-only VMOs mapped into an address space. Panics on failure.
enum ResourceSelfTest {
    nonisolated(unsafe) static var aspace: UInt64 = 0
    nonisolated(unsafe) static var ringAt: UInt64 = 0
    static let frequencySeen = Atomic<UInt64>(0)

    static func run(_ console: Uart) {
        let liveBefore = Objects.live.load(ordering: .relaxed)
        var rings = 0
        do throws(Status) {
            let table = HandleTable()
            Resources.root.retain()
            let root = try table.add(Resources.root, rights: ResourceObject.defaultRights)
            let tracing = try Resources.create(table, parent: root, system: UInt64(CROI_RSRC_SYSTEM_TRACING_BASE))
            let other = try Resources.create(table, parent: root, system: 1)
            let event = try table.add(try Counters.create(), rights: CounterObject.defaultRights)
            guard status({ () throws(Status) in _ = try Resources.create(table, parent: tracing, system: 1) }) == .accessDenied,
                  status({ () throws(Status) in try TraceControl.stop(table, event) }) == .wrongType,
                  status({ () throws(Status) in try TraceControl.stop(table, other) }) == .outOfRange else {
                panic("resource self-test: trace gate")
            }

            // MMIO exclusivity is by the page (D167): registers in two halves of
            // one page, exclusive or not, are one holder's.
            let mmioKind = UInt32(CROI_RSRC_KIND_MMIO), exclusiveFlag = UInt32(CROI_RSRC_FLAG_EXCLUSIVE)
            let page: UInt64 = 0xE0_0000_0000
            func mmio(_ base: UInt64, _ size: UInt64, exclusive: Bool) -> Status? {
                status({ () throws(Status) in
                    let none = InlineArray<1, UInt8>(repeating: 0)
                    let made = try Resources.create(table, parent: root, options: mmioKind | (exclusive ? exclusiveFlag : 0),
                                                    base: base, size: size, name: none.span.extracting(0..<0))
                    try table.close(made)
                })
            }
            let none = InlineArray<1, UInt8>(repeating: 0)
            let firstHalf = try Resources.create(table, parent: root, options: mmioKind | exclusiveFlag, base: page,
                                                 size: 0x800, name: none.span.extracting(0..<0))
            guard mmio(page + 0x800, 0x100, exclusive: true) == .notFound,
                  mmio(page + 0x800, 0x100, exclusive: false) == .notFound,
                  mmio(page + 0xFFF, 2, exclusive: true) == .notFound,
                  mmio(page - 0x100, 0x200, exclusive: false) == .notFound else {
                panic("resource self-test: MMIO pages shared with an exclusive resource")
            }
            guard mmio(page + 0x1000, 0x100, exclusive: true) == nil, mmio(page - 0x1000, 0x1000, exclusive: true) == nil,
                  mmio(page + 0x2000, 0x1000, exclusive: false) == nil else {
                panic("resource self-test: MMIO disjoint pages refused")
            }
            try table.close(firstHalf)
            guard mmio(page + 0x800, 0x100, exclusive: true) == nil else {
                panic("resource self-test: MMIO page not freed")
            }

            // Start, mark, stop; the rings come back read-only.
            try TraceControl.start(table, tracing, categories: CROI_TRACE_MARK, pages: 1, mode: UInt32(CROI_TRACE_ONESHOT),
                                   sampleHz: 0)
            try TraceControl.mark(table, tracing, 0x1234, 0x5678)
            try TraceControl.stop(table, tracing)
            var marked = false
            for cpu in 0..<Smp.count {
                Trace.forEachRecord(cpu) { r in if r.kind == UInt16(CROI_TK_MARK), r.a == 0x1234, r.b == 0x5678 { marked = true } }
            }
            guard marked else { panic("resource self-test: mark not recorded") }
            var handles = try TraceControl.rings(table, tracing)
            rings = handles.count
            guard rings == Smp.count, try !table.rights(of: handles[0]).contains(.write),
                  status({ () throws(Status) in _ = try VmoObject.forMapping(table, handles[0], (.read | .write)) }) == .accessDenied else {
                panic("resource self-test: rings writable")
            }

            // Map CPU 0's ring read-only and read its header from "user".
            let vmo = try VmoObject.forMapping(table, handles[0], .read)
            do throws(VmError) {
                let space = try UserAspace()
                aspace = space.record.address
                let borrowed = Vmo.borrowing(vmo)
                ringAt = try space.map(borrowed, size: borrowed.size, rights: .read)
                _ = borrowed.keep()
                guard run(readHeader) == 0, frequencySeen.load(ordering: .relaxed) == Clock.frequency else {
                    panic("resource self-test: ring not readable through a mapping")
                }
            } catch {
                panic("resource self-test: out of memory")
            }
            vmo.release()
            try TraceControl.rewind(table, tracing)
            guard Trace.header(0)?.head == 0 else { panic("resource self-test: rewind") }
            while let handle = handles.popLast() { try table.close(handle) }
            Trace.release()
        } catch {
            panic("resource self-test: unexpected status")
        }
        guard Objects.live.load(ordering: .relaxed) == liveBefore else { panic("resource self-test: objects leaked") }
        console.write("  rsrc:   root mints, tracing resource gates trace_configure (start, mark, stop, rewind), ")
        console.write(decimal: UInt64(rings))
        console.write(" ring VMOs read-only and mapped, MMIO exclusive by the page\n")
    }

    private static let readHeader: Thread.Entry = { _ in
        Scheduler.setAspace(UserAspacePointer(address: aspace))
        defer { Scheduler.setAspace(nil) }
        var value: UInt64 = 0
        guard unsafe arch_user_load_u64(ringAt, &value) == 0 else { return 1 }  // croi_trace_ring_t.frequency
        frequencySeen.store(value, ordering: .relaxed)
        return arch_user_store_u64(ringAt, 0) == -1 ? 0 : 2  // read-only
    }

    private static func run(_ entry: Thread.Entry) -> Int {
        do throws(VmError) {
            return try Scheduler.spawn("rsrc", entry, 0).join()
        } catch {
            panic("resource self-test: spawn failed")
        }
    }

    private static func status(_ body: () throws(Status) -> Void) -> Status? {
        do throws(Status) {
            try body()
            return nil
        } catch {
            return error
        }
    }
}
