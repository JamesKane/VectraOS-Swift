import CKernel

/// The user state a CPU holds for the running thread outside its trap frame:
/// address space, TLS, protection keys and the kernel stack it enters on.
extension Scheduler {
    /// Runs the calling thread in `aspace` from now on (nil: kernel only).
    /// A user address space starts it with JIT writes closed.
    static func setAspace(_ aspace: UserAspacePointer?) {
        locked {
            let me = Int(Cpu.current)
            let thread = cpus[me].current!
            thread.pointee.aspace?.pointee.threads -= 1
            thread.pointee.aspace = aspace
            aspace?.pointee.threads += 1
            if aspace != cpus[me].activeAspace {
                UserAspaces.activate(aspace, replacing: cpus[me].activeAspace)
                cpus[me].activeAspace = aspace
            }
            thread.pointee.pkru = aspace == nil ? 0 : Jit.defaultUserPkru
            loadPkru(thread.pointee.pkru, me)
            if let aspace { loadPacKey(aspace) }  // a new thread's first entry
            // Its own TLS (review fix: the switch to a new thread, which has
            // no address space yet, loaded none, so it started with the
            // last user thread's on this CPU).
            if aspace != nil { loadUserTls(thread, me) }
        }
    }

    /// arm64 (K14s): `aspace`'s pointer authentication key, for this CPU's
    /// next return to EL0 (cpu.S `arch_pac_load_user_key`). At each switch
    /// to a user thread and when a thread takes its address space.
    static func loadPacKey(_ aspace: UserAspacePointer) {
        #if arch(arm64)
        let percpu = Cpu.here
        percpu.pointee.arch.pac_user_lo = aspace.pointee.pacKeyLo
        percpu.pointee.arch.pac_user_hi = aspace.pointee.pacKeyHi
        #endif
    }

    /// Opens or closes writes to JIT key `key` for the running thread only
    /// (PKU; what user space will do with WRPKRU).
    static func setJitWritable(_ key: UInt8, _ writable: Bool) {
        locked {
            let me = Int(Cpu.current)
            let thread = cpus[me].current!
            let bit: UInt32 = 1 << UInt32(2 * Int(key) + 1)  // WD
            if writable { thread.pointee.pkru &= ~bit } else { thread.pointee.pkru |= bit }
            loadPkru(thread.pointee.pkru, me)
        }
    }

    /// Where this CPU enters the kernel from user mode: the running
    /// thread's kernel stack top (per-CPU; amd64 also the TSS's RSP0).
    static func setKernelStack(_ top: UInt64) {
        let percpu = Cpu.here
        percpu.pointee.arch.kernel_sp = top
        #if arch(x86_64)
        if percpu.pointee.arch.tss != 0 {
            unsafe UnsafeMutableRawPointer(bitPattern: UInt(percpu.pointee.arch.tss + 4))!.storeBytes(of: top, as: UInt64.self)
        }
        #endif
    }

    /// User TLS registers at a switch (see Thread.tls). Kernel threads
    /// never use them, so they leave whatever is loaded alone.
    static func switchUserTls(from current: ThreadPointer, to next: ThreadPointer, _ me: Int) {
        #if arch(arm64)
        if current.pointee.aspace != nil { current.pointee.tls = arch_user_tls_read() }
        #endif
        if next.pointee.aspace != nil { loadUserTls(next, me) }
    }

    /// rv64's is among the user registers the trap frame holds.
    private static func loadUserTls(_ thread: ThreadPointer, _ me: Int) {
        #if arch(x86_64)
        let fs = thread.pointee.tls, gs = thread.pointee.gs
        if cpus[me].tls != fs {
            arch_wrmsr(0xC000_0100, fs)  // FS_BASE
            cpus[me].tls = fs
        }
        if cpus[me].gs != gs {
            arch_wrmsr(0xC000_0102, gs)  // KERNEL_GS_BASE: the user's GS while in the kernel
            cpus[me].gs = gs
        }
        #elseif arch(arm64)
        arch_user_tls_write(thread.pointee.tls)
        #endif
    }

    /// Sets the running thread's user FS or GS base (amd64,
    /// object_set_property's REGISTER_FS/GS), loaded at once.
    static func setUserTls(fs: UInt64? = nil, gs: UInt64? = nil) {
        #if arch(x86_64)
        locked {
            let me = Int(Cpu.current)
            let thread = cpus[me].current!
            if let fs { thread.pointee.tls = fs }
            if let gs { thread.pointee.gs = gs }
            loadUserTls(thread, me)
        }
        #endif
    }

    static func loadPkru(_ value: UInt32, _ me: Int) {
        #if arch(x86_64)
        guard Jit.mechanism == .protectionKeys, cpus[me].pkru != value else { return }
        arch_write_pkru(value)
        cpus[me].pkru = value
        #endif
    }
}
