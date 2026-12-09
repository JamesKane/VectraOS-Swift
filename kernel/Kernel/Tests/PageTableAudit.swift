import CKernel
import Fmt

/// Checks a user address space's page tables against its mappings (debug
/// builds). Every address space is checked as it goes, and a boot self-test
/// checks one after the operations that take pages away.
///
/// What holds whenever the address space's lock is held: each entry lies
/// inside a mapping, allows no more than the mapping's rights, and maps no
/// free, page-table or heap page. `strict` adds that it maps the page its
/// VMO has now, which holds only while nothing is removing pages (decommit,
/// eviction and page swaps unmap after the VMO lets the page go). Panics on
/// failure.
enum PageTableAudit {
    /// How many entries were checked. The address space's lock held.
    @discardableResult
    static func check(_ aspace: UserAspacePointer, strict: Bool) -> Int {
        var checked = 0
        aspace.pointee.arch.forEachUserLeaf { virt, phys, size, attributes in
            var found: Mapping? = nil
            for i in 0..<aspace.pointee.mappings.count {
                let m = aspace.pointee.mappings[i]
                if virt >= m.base, virt - m.base < m.size, size <= m.size - (virt - m.base) { found = m }
            }
            guard let mapping = found else { panic("page tables: an entry outside every mapping") }
            guard !attributes.writable || mapping.rights.contains(.write),
                  !attributes.executable || mapping.rights.contains(.execute) else {
                panic("page tables: an entry allows more than its mapping")
            }
            var at: UInt64 = 0
            while at < size {
                switch pmm.state(of: phys + at) {
                case .free, .freeLoaned, .mmu, .heap: panic("page tables: an entry maps a page nobody gave out")
                case .alloc, .wired, .vmo, nil: break  // nil: device memory
                }
                if strict {
                    guard mapping.vmo.lookup(at: mapping.offset + (virt - mapping.base) + at) == phys + at else {
                        panic("page tables: an entry maps a page its VMO no longer has")
                    }
                }
                at += KernelLayout.pageSize
            }
            checked += 1
        }
        return checked
    }

    static func run(_ console: Uart) {
        let page = KernelLayout.pageSize
        var checked = 0
        do throws(VmError) {
            let a = try UserAspace()
            let data = try Vmo(anonymous: 8 * page)
            for i in 0..<8 { data.writeWord(at: UInt64(i) * page, UInt64(i)) }
            let at = try a.map(data, size: 8 * page, rights: .read | .write)
            a.record.mapPresent(at, 8 * page)
            checked += audit(a)
            try data.decommit(offset: page, size: 2 * page)
            checked += audit(a)
            try a.protect(at + 4 * page, size: 2 * page, rights: .read)
            checked += audit(a)
            try a.unmap(at + 6 * page, size: page)
            checked += audit(a)
        } catch {
            panic("page table self-test: out of memory")
        }
        guard checked == 8 + 6 + 6 + 5 else { panic("page table self-test: not the entries it mapped") }
        console.write("  audit:  page tables agree with their mappings after decommit, protect and unmap\n")
    }

    private static func audit(_ aspace: borrowing UserAspace) -> Int {
        aspace.record.pointee.lock.withLock { check(aspace.record, strict: true) }
    }
}
