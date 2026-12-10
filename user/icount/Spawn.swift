import CroiRuntime

/// bin/icount's second process, for the workloads that need a server (A9,
/// A14, A14r): the same program started again from bootfs, as userboot starts
/// the first (user/lib/loader's Program.load: a static PIE at a random place,
/// its RELRO read only, a stack), with `icount server` as its arguments. It
/// gets its own process, thread and root VMAR handles, a debuglog as stdout,
/// and the caller's `passed` handles as PA_USER0 with arguments 0..<count, in
/// one processargs message; the caller's handles are consumed either way.
enum Spawn {
    static func call(_ what: StaticString, _ status: Int64) throws(LoadFailure) {
        guard status == 0 else { throw LoadFailure(what: what, status: status) }
    }

    static func address<T>(_ value: inout T) -> UInt64 {
        withUnsafeMutablePointer(to: &value) { UInt64(UInt(bitPattern: $0)) }
    }

    /// Starts `icount <argument>` with `passed` as its PA_USER0 handles: the new process's handle,
    /// or why not. The handles are closed on a failure too.
    static func start(argument: [UInt8], handles passed: [UInt32]) -> Result<UInt32, LoadFailure> {
        do throws(LoadFailure) {
            return .success(try load(argument: argument, handles: passed))
        } catch {
            for handle in passed { _ = croi_handle_close(handle) }
            return .failure(error)
        }
    }

    static func load(argument: [UInt8], handles passed: [UInt32]) throws(LoadFailure) -> UInt32 {
        let name: [UInt8] = Array("bin/icount".utf8)
        let job = td_startup_peek(croi_pa_hnd(UInt32(CROI_PA_JOB_DEFAULT), 0))
        let bootfs = td_startup_peek(croi_pa_hnd(UInt32(CROI_PA_VMO_BOOTFS), 0))
        guard job != 0, bootfs != 0 else { throw LoadFailure(what: "finding the job and bootfs", status: CROI_ERR_BAD_HANDLE) }
        var size: UInt64 = 0
        try call("sizing bootfs", unsafe croi_vmo_size(bootfs, &size))
        var base: UInt64 = 0
        try call("mapping bootfs", unsafe croi_vmar_map(td_runtime_vmar_root, UInt32(CROI_VM_PERM_READ), 0, bootfs, 0,
                                                        size, &base))
        defer { _ = croi_vmar_unmap(td_runtime_vmar_root, base, size) }
        let image = unsafe RawSpan(_unsafeStart: UnsafeRawPointer(bitPattern: UInt(base))!, byteCount: Int(size))
        let file: Bootfs.File
        do throws(Bootfs.Error) {
            file = try Bootfs.find(name.span, in: image)
        } catch {
            throw LoadFailure(what: "finding bin/icount", status: CROI_ERR_NOT_FOUND)
        }
        let fileBytes = image.extracting(Int(file.offset)..<Int(file.offset + file.length))
        let elf: ElfImage
        do throws(ElfImage.Error) {
            elf = try ElfImage(parsing: fileBytes)
        } catch {
            throw LoadFailure(what: "reading its ELF", status: CROI_ERR_INVALID_ARGS)
        }

        let processName: [UInt8] = Array("icount-server".utf8)
        var process: UInt32 = 0
        var vmar: UInt32 = 0
        try call("creating its process", processName.span.withUnsafeBytes { bytes in
            croi_syscall6(UInt64(CROI_SYS_PROCESS_CREATE), UInt64(job), UInt64(UInt(bitPattern: bytes.baseAddress)),
                          UInt64(bytes.count), 0, address(&process), address(&vmar))
        })
        let loaded = try Program.load(elf, file: file, fileBytes: fileBytes, source: bootfs, sourceBase: base,
                                      into: vmar)
        var thread: UInt32 = 0
        try call("creating its thread", processName.span.withUnsafeBytes { bytes in
            croi_syscall6(UInt64(CROI_SYS_THREAD_CREATE), UInt64(process), UInt64(UInt(bitPattern: bytes.baseAddress)),
                          UInt64(bytes.count), 0, address(&thread), 0)
        })
        var processCopy: UInt32 = 0
        var threadCopy: UInt32 = 0
        try call("duplicating its process", unsafe croi_handle_duplicate(process, UInt32(CROI_RIGHT_SAME_RIGHTS),
                                                                         &processCopy, 0))
        try call("duplicating its thread", unsafe croi_handle_duplicate(thread, UInt32(CROI_RIGHT_SAME_RIGHTS),
                                                                        &threadCopy, 0))
        var log: UInt32 = 0
        try call("creating its stdout", croi_syscall6(UInt64(CROI_SYS_DEBUGLOG_CREATE), 0, 0, address(&log), 0, 0, 0))

        var handles: [UInt32] = [processCopy, threadCopy, vmar, log]
        var infos: [UInt32] = [
            croi_pa_hnd(UInt32(CROI_PA_PROC_SELF), 0), croi_pa_hnd(UInt32(CROI_PA_THREAD_SELF), 0),
            croi_pa_hnd(UInt32(CROI_PA_VMAR_ROOT), 0), croi_pa_hnd(UInt32(CROI_PA_FD), 1),
        ]
        for (i, handle) in passed.enumerated() {
            handles.append(handle)
            infos.append(croi_pa_hnd(UInt32(CROI_PA_USER0), UInt32(i)))
        }
        let message = Program.processArgs(infos: infos, args: [name, argument], environment: [], names: [])
        var ours: UInt32 = 0
        var theirs: UInt32 = 0
        try call("creating its bootstrap channel", croi_syscall6(UInt64(CROI_SYS_CHANNEL_CREATE), 0, address(&ours),
                                                                 address(&theirs), 0, 0, 0))
        try call("writing its bootstrap message", message.span.withUnsafeBytes { bytes in
            handles.span.withUnsafeBytes { values in
                unsafe croi_channel_write(ours, 0, bytes.baseAddress, UInt32(bytes.count),
                                          values.baseAddress?.assumingMemoryBound(to: UInt32.self),
                                          UInt32(handles.count))
            }
        })
        _ = croi_handle_close(ours)
        try call("starting it", croi_syscall6(UInt64(CROI_SYS_PROCESS_START), UInt64(process), UInt64(thread), loaded.entry,
                                              loaded.stack, UInt64(theirs), loaded.handover))
        _ = croi_handle_close(thread)
        return process
    }
}
