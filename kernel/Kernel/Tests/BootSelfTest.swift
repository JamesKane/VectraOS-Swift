// SPDX-License-Identifier: BSD-3-Clause

import CHandoff
import CKernel
import Fmt
import PageTables

#if arch(arm64)
extension BranchTargets {
    /// A branch to an instruction that isn't a landing pad is refused (the
    /// exception handler sends it on to the probe's recovery point).
    static func selfTest() -> Bool {
        arch_bti_probe() == (enabled ? 1 : 0)
    }
}

extension PointerAuth {
    /// Signing changes a pointer, and another key (a random one, as a
    /// process gets: loaded for the moment, interrupts masked) signs it
    /// differently.
    static func selfTest() -> Bool {
        let pointer = kernel_image_start() + 0x40, modifier: UInt64 = 0x1234
        let kernel = arch_pac_sign(pointer, modifier)
        guard enabled else { return kernel == pointer }
        let saved = arch_interrupts_save()
        arch_pac_set_key(Random.word(), Random.word())
        let user = arch_pac_sign(pointer, modifier)
        arch_pac_load_kernel_key()
        arch_interrupts_restore(saved)
        return kernel != pointer && user != pointer && user != kernel && arch_pac_sign(pointer, modifier) == kernel
    }
}
#endif

/// Allocates, touches and frees pages through every PMM entry point, and
/// checks the books balance.
func pmmSelfTest() {
    let before = pmm.freePages
    guard let a = pmm.allocatePage(), let b = pmm.allocatePage(), a != b,
          pmm.state(of: a) == .alloc, pmm.state(of: b) == .alloc
    else { panic("pmm self-test: single page allocation") }

    let runPages: UInt64 = 16
    guard let run = pmm.allocateContiguous(runPages, alignLog2: 16), run % 0x1_0000 == 0 else {
        panic("pmm self-test: contiguous allocation")
    }
    for i in 0..<runPages {
        let phys = run + i * KernelLayout.pageSize
        guard pmm.state(of: phys) == .alloc else { panic("pmm self-test: contiguous page state") }
        // The page must be reachable and writable through the physmap.
        let word = unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(KernelLayout.physmap(phys)))!
        unsafe word.pointee = phys ^ 0x5A5A_5A5A
        guard unsafe word.pointee == phys ^ 0x5A5A_5A5A else { panic("pmm self-test: physmap write") }
    }
    guard pmm.freePages == before - 2 - runPages else { panic("pmm self-test: free count") }

    pmm.free(a)
    pmm.free(b)
    pmm.free(run, count: runPages)
    guard pmm.freePages == before, pmm.state(of: a) == .free else { panic("pmm self-test: free") }
}

/// Exercises the heap directly: every size class, large sizes, large
/// alignments; checks alignment, independence of allocations, and that
/// everything (including emptied slabs) is returned.
func heapSelfTest() {
    guard MemoryLayout<Page>.stride == 32 else { panic("Page record is not 32 bytes") }
    let bytesBefore = heap.bytesInUse
    let pagesBefore = pmm.freePages

    // (size, alignment) cases: classes, class edges, large, aligned.
    var cases = InlineArray<12, (size: Int, alignment: Int)>(repeating: (0, 16))
    cases[0] = (1, 16); cases[1] = (16, 16); cases[2] = (17, 16); cases[3] = (48, 16)
    cases[4] = (100, 16); cases[5] = (2048, 16); cases[6] = (2049, 16); cases[7] = (10_000, 16)
    cases[8] = (48, 64); cases[9] = (100, 4096); cases[10] = (5000, 0x1_0000); cases[11] = (0, 16)

    var pointers = InlineArray<12, UInt>(repeating: 0)
    for i in 0..<cases.count {
        guard let p = unsafe heap.allocate(size: cases[i].size, alignment: cases[i].alignment) else {
            panic("heap self-test: allocation failed")
        }
        let address = UInt(bitPattern: p)
        guard address % UInt(cases[i].alignment) == 0 else { panic("heap self-test: misaligned") }
        unsafe p.initializeMemory(as: UInt8.self, repeating: UInt8(i), count: max(cases[i].size, 1))
        pointers[i] = address
    }
    // No allocation overwrote another.
    for i in 0..<cases.count {
        let p = unsafe UnsafeRawPointer(bitPattern: pointers[i])!
        for b in 0..<max(cases[i].size, 1) where unsafe p.load(fromByteOffset: b, as: UInt8.self) != UInt8(i) {
            panic("heap self-test: allocations overlap")
        }
    }
    for i in 0..<cases.count {
        unsafe heap.free(UnsafeMutableRawPointer(bitPattern: pointers[i])!)
    }
    guard heap.bytesInUse == bytesBefore, pmm.freePages == pagesBefore else {
        panic("heap self-test: memory not returned")
    }
}

/// Ownership-based allocation (no refcounting) must allocate on the heap
/// and give everything back when values are consumed or go out of scope.
/// Refcounted storage (classes, Array, String, Dictionary) does not work in
/// the kernel: see the no-ARC rule in CLAUDE.md "Conventions".
func swiftAllocationSelfTest() {
    let bytesBefore = heap.bytesInUse
    do {
        var box = UniqueBox(41)
        box.value += 1
        var numbers = UniqueArray<Int>(capacity: 8)
        for i in 0..<1000 {
            numbers.append(i)
        }
        var sum = 0
        for i in 0..<numbers.count {
            sum += numbers[i]
        }
        guard box.value == 42, numbers.count == 1000, sum == 499_500 else {
            panic("Swift allocation self-test: wrong values")
        }
        guard heap.bytesInUse > bytesBefore else { panic("Swift allocation self-test: nothing allocated") }
    }
    guard heap.bytesInUse == bytesBefore else { panic("Swift allocation self-test: leak") }
}

private enum SpinLockProbe: Error { case thrown }

/// SpinLock: held state, interrupt masking and restore, nesting of
/// distinct locks, and release when the body throws.
func spinLockSelfTest() {
    let lock = SpinLock()
    let other = SpinLock()
    let interruptsBefore = arch_interrupts_enabled()
    var steps = 0
    lock.withLock {
        guard lock.isHeldByCurrentCpu, !arch_interrupts_enabled() else {
            panic("spinlock self-test: not held, or interrupts not masked")
        }
        other.withLock {
            guard other.isHeldByCurrentCpu else { panic("spinlock self-test: nested lock not held") }
            steps += 1
        }
        guard !other.isHeldByCurrentCpu, lock.isHeldByCurrentCpu else {
            panic("spinlock self-test: nested release")
        }
        steps += 1
    }
    do throws(SpinLockProbe) {
        try lock.withLock { () throws(SpinLockProbe) in throw .thrown }
    } catch {
        steps += 1
    }
    guard steps == 3, !lock.isHeldByCurrentCpu, arch_interrupts_enabled() == interruptsBefore else {
        panic("spinlock self-test: release or interrupt restore")
    }
    guard !heapLock.isHeldByCurrentCpu, !pmmLock.isHeldByCurrentCpu else {
        panic("spinlock self-test: pmm or heap lock left held")
    }
}

/// Kernel address space: guarded allocations, attributes, protect, a large
/// page split by a partial unmap, and full reclamation (pages, tables and
/// regions) when everything is freed.
func vmSelfTest() {
    do throws(VmError) {
        try vmSelfTestBody()
    } catch {
        panic("vm self-test: unexpected VmError")
    }
}

private func vmSelfTestBody() throws(VmError) {
    let page = KernelLayout.pageSize
    let freeBefore = pmm.freePages
    let regionsBefore = kernelAspace.regionCount
    let data = MapAttributes(writable: true, global: true)

    // Guarded allocations.
    let a = try kernelAspace.allocate(pages: 4)
    let b = try kernelAspace.allocate(pages: 2)
    guard b >= a + 4 * page + KernelAspace.guardSize else { panic("vm self-test: no guard gap") }
    guard kernelAspace.query(a - page) == nil, kernelAspace.query(a + 4 * page) == nil else {
        panic("vm self-test: guard page mapped")
    }
    for (base, count) in [(a, UInt64(4)), (b, UInt64(2))] as InlineArray<2, (UInt64, UInt64)> {
        for i in 0..<count {
            let virt = base + i * page
            guard let t = kernelAspace.query(virt), t.attributes == data, t.pageSize == page else {
                panic("vm self-test: allocation not mapped as expected")
            }
            unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(virt))!.pointee = virt ^ 0xC401
            let viaPhysmap = unsafe UnsafePointer<UInt64>(bitPattern: UInt(KernelLayout.physmap(t.physical)))!.pointee
            guard viaPhysmap == virt ^ 0xC401 else { panic("vm self-test: mapping points at the wrong page") }
        }
    }

    // Protect.
    try kernelAspace.withArch { (arch) throws(VmError) in
        try arch.protect(virt: a, size: page, MapAttributes(global: true))
    }
    guard kernelAspace.query(a)?.attributes.writable == false else { panic("vm self-test: protect") }
    try kernelAspace.withArch { (arch) throws(VmError) in try arch.protect(virt: a, size: page, data) }

    // A 2 MiB block, then a 4 KiB hole punched in it.
    let block: UInt64 = 2 << 20
    guard let run = pmm.allocateContiguous(block / page, alignLog2: 21) else { panic("vm self-test: no 2 MiB run") }
    let window = try kernelAspace.reserve(size: block, alignment: block)
    try kernelAspace.withArch { (arch) throws(VmError) in try arch.map(virt: window, phys: run, size: block, data) }
    guard kernelAspace.query(window)?.pageSize == block else { panic("vm self-test: no large page") }
    try kernelAspace.withArch { (arch) throws(VmError) in try arch.unmap(virt: window + 7 * page, size: page) }
    guard kernelAspace.query(window + 7 * page) == nil,
          let after = kernelAspace.query(window + 8 * page), after.physical == run + 8 * page, after.pageSize == page,
          kernelAspace.query(window)?.physical == run
    else { panic("vm self-test: large page split") }
    try kernelAspace.free(window)
    pmm.free(run, count: block / page)

    try kernelAspace.free(a)
    try kernelAspace.free(b)
    guard kernelAspace.regionCount == regionsBefore, pmm.freePages == freeBefore else {
        panic("vm self-test: pages, tables or regions not reclaimed")
    }
}

/// We are running on the boot thread's KernelStack; a second stack gets the
/// alignment exception entry relies on, guard pages on both sides, and is
/// fully reclaimed when dropped.
func kernelStackSelfTest() {
    var marker: UInt8 = 0
    let sp = withUnsafeMutablePointer(to: &marker) { UInt64(UInt(bitPattern: $0)) }
    guard bootThreadStack.contains(sp) else { panic("stack self-test: not running on the boot thread stack") }

    let freeBefore = pmm.freePages
    do throws(VmError) {
        let stack = try KernelStack()
        guard stack.base % (2 * KernelStack.size) == 0 else { panic("stack self-test: misaligned stack") }
        guard kernelAspace.query(stack.base - KernelLayout.pageSize) == nil,
              kernelAspace.query(stack.top) == nil,
              kernelAspace.query(stack.base) != nil, kernelAspace.query(stack.top - 1) != nil
        else { panic("stack self-test: guard pages") }
    } catch {
        panic("stack self-test: allocation failed")
    }
    guard pmm.freePages == freeBefore else { panic("stack self-test: stack not reclaimed") }
}

/// Maps the GOP framebuffer write-combining, draws a pattern and reads it
/// back: background (16, 48, 96), and a
/// (240, 192, 32) block at (16, 16) sized 64x32.
func framebufferSelfTest(_ console: Uart) {
    let framebuffer: Framebuffer?
    do throws(VmError) {
        framebuffer = try Framebuffer(bootHandoff.framebuffer)
    } catch {
        panic("framebuffer: can't map it")
    }
    guard let framebuffer else {
        console.write("  fb:     none\n")
        return
    }
    #if arch(riscv64)
    let expected: CachePolicy = PageTableFormat.svpbmt ? .writeCombining : .cached  // else the PMAs decide
    #else
    let expected = CachePolicy.writeCombining
    #endif
    guard kernelAspace.query(framebuffer.pixels)?.attributes.cache == expected else {
        panic("framebuffer: not mapped write-combining")
    }
    #if arch(x86_64)
    guard arch_rdmsr(0x277) == 0x0007_0106_0007_0106 else { panic("framebuffer: PAT has no WC entry") }
    #endif
    // Never cached: the loader typed it CROI_MEM_FRAMEBUFFER, so it is in no
    // PMM arena and not in the (cached) physmap, even when it is RAM (ramfb).
    let fbPhys = bootHandoff.framebuffer.base
    guard pmm.state(of: fbPhys) == nil, kernelAspace.query(KernelLayout.physmap(fbPhys)) == nil else {
        panic("framebuffer: also reachable as cached RAM")
    }
    let background = framebuffer.pixel(red: 16, green: 48, blue: 96)
    let block = framebuffer.pixel(red: 240, green: 192, blue: 32)
    framebuffer.fill(x: 0, y: 0, width: framebuffer.width, height: framebuffer.height, background)
    framebuffer.fill(x: 16, y: 16, width: 64, height: 32, block)
    guard framebuffer.read(x: 40, y: 30) == block, framebuffer.read(x: 0, y: 0) == background,
          framebuffer.read(x: 100, y: 100) == background, framebuffer.read(x: 16, y: 16) == block,
          framebuffer.read(x: 79, y: 47) == block, framebuffer.read(x: 80, y: 48) == background else {
        panic("framebuffer: pixels did not stick")
    }
    console.write("  fb:     ")
    console.write(decimal: UInt64(framebuffer.width))
    console.write("x")
    console.write(decimal: UInt64(framebuffer.height))
    console.write(", format ")
    console.write(decimal: UInt64(bootHandoff.framebuffer.format))
    console.write(", mapped write-combining at ")
    console.write(hex: framebuffer.pixels)
    console.write(", unmapped (user space owns it)\n")
    // The kernel draws nothing more: a driver maps it through a physical
    // VMO (K9b), so no second mapping may linger with another memory type.
    do throws(VmError) {
        try framebuffer.unmap()
    } catch {
        panic("framebuffer: can't unmap it")
    }
}
