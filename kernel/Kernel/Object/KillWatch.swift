import CKernel
import Fmt
import Synchronization

extension Processes {
    // MARK: Lockup reports

    /// With `croi.kill_watch=1`: a killed process should be dead within
    /// moments: a kernel thread
    /// holding a reference checks after 1 s and, if it isn't, prints its
    /// threads and the scheduler's state (lockup detection; Todhchai saw
    /// kills finish only when an unrelated interrupt came). A thread, not
    /// a timer: the last reference may go here, and teardown can't run in
    /// interrupt context.
    static func watchKill(_ object: ObjectPointer) {
        object.retain()
        do throws(VmError) {
            let watcher = try Scheduler.spawn("kill-watch", killWatch, object.address)
            _ = consume watcher  // detached
        } catch {
            object.release()
        }
    }

    static func writeSigned(_ value: Int, _ console: Uart) {
        if value < 0 { console.write("-") }
        console.write(decimal: UInt64(value.magnitude))
    }

    /// One live thread of a stuck process: the syscall (or trap) it
    /// entered by, and on amd64 the kernel return addresses from its saved
    /// context (raw, for llvm-symbolizer). Racy: a diagnostic.
    static func describe(_ thread: ThreadPointer, index: UInt32, _ console: Uart) {
        console.write("  thread ")
        console.write(decimal: UInt64(index))
        let user = unsafe UserTraps.userFrame(of: thread)
        if unsafe ExceptionFrame.isSyscall(user.pointee) {
            console.write(" in syscall ")
            console.write(decimal: unsafe ExceptionFrame.syscallNumber(user.pointee))
        } else {
            console.write(" in a trap")
        }
        console.write(" from user pc ")
        console.write(hex: unsafe ExceptionFrame.programCounter(user.pointee))
        #if arch(x86_64)
        if thread != Scheduler.current, thread.pointee.state != .running {
            // arch_context_switch's frame: r15 r14 r13 r12 rbx rbp, return.
            let saved = unsafe UnsafePointer<UInt64>(bitPattern: UInt(thread.pointee.savedSp))!
            var frames = InlineArray<16, UInt64>(repeating: 0)
            frames[0] = unsafe saved[6]
            var count = 1
            unsafe Sampler.walkKernel(saved[5], stack: thread.pointee.savedSp, &frames, &count, encode: false)
            console.write(", kernel frames:")
            for i in 0..<count {
                console.write(" ")
                console.write(hex: frames[i])
            }
        }
        #endif
        console.write("\n")
    }

    static let killWatch: Thread.Entry = { address in
        let object = ObjectPointer(address: address)
        let process = ProcessPointer(object: object)
        Scheduler.sleep(until: Clock.now() + 1_000_000_000)
        let stuck = object.header.lock.withLock { process.pointee.state != .dead }
        if stuck, let console = panicConsole {
            console.write("kill: process ")
            console.write(decimal: object.header.koid)
            console.write(" not terminated 1 s after its kill; running ")
            object.header.lock.withLock {
                console.write(decimal: UInt64(process.pointee.running))
                console.write(", threads:")
                for i in 0..<process.pointee.threads.count {
                    let thread = ThreadObjectPointer(object: ObjectPointer(address: process.pointee.threads[i]))
                    console.write(" ")
                    console.write(decimal: UInt64(thread.pointee.index))
                    console.write("=")
                    console.write(hex: thread.pointee.thread)
                    console.write(thread.pointee.state == .dead ? "(dead)" : "")
                }
            }
            console.write("\n")
            // Where each live one entered the kernel, and (amd64) the
            // kernel frames it switched out in.
            object.header.lock.withLock {
                for i in 0..<process.pointee.threads.count {
                    let thread = ThreadObjectPointer(object: ObjectPointer(address: process.pointee.threads[i]))
                    guard thread.pointee.thread != 0 else { continue }
                    describe(ThreadPointer(address: thread.pointee.thread), index: thread.pointee.index, console)
                }
            }
            // First, before any IPI of ours wakes a CPU and changes it.
            let saved = arch_interrupts_save()  // dump takes the scheduler lock masked
            Scheduler.dump(to: console)
            arch_interrupts_restore(saved)
            console.write("  locks held (cpu, -1 free): heap ")
            writeSigned(heapLock.holderCpu, console)
            console.write(", pmm ")
            writeSigned(pmmLock.holderCpu, console)
            console.write(", vm ")
            writeSigned(vmLock.holderCpu, console)
            console.write(", debuglog ")
            writeSigned(debugLogLock.holderCpu, console)
            console.write("\n")
            // Where every other CPU is (one that doesn't answer is running
            // with interrupts masked).
            let masked = arch_interrupts_save()
            for cpu in 0..<Smp.count where cpu != Int(Cpu.current) && Ipi.isReady(cpu) {
                Ipi.requestReport(cpu)
            }
            arch_interrupts_restore(masked)
            Scheduler.sleep(until: Clock.now() + 50_000_000)  // let them print
        }
        object.release()
        return 0
    }
}
