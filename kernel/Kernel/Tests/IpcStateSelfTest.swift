// SPDX-License-Identifier: BSD-3-Clause

import CKernel
import Fmt
import Synchronization

/// Boot self-test: what happens to channels and ports when their state
/// changes under a message or a binding: a call request dropped unread, an
/// endpoint whose last handle closes while a call holds it, a packet source
/// that can't be made, a chain of endpoints each queued in the one before.
/// Each check reports on its own; any failure panics once all have run. The
/// chain is last: freed by recursion, it overflows the kernel stack.
enum IpcStateSelfTest {
    static func run(_ console: Uart) {
        var failed = false
        func report(_ what: StaticString, _ ok: Bool) {
            console.write("  ipc:    ")
            console.write(what)
            console.write(ok ? " ok\n" : " FAILED\n")
            if !ok { failed = true }
        }
        do throws(Status) {
            report("a call request dropped by MAY_DISCARD lends the caller's profile to no one", try discardLendsNothing())
            report("closing an endpoint's last handle raises PEER_CLOSED though a call still holds it",
                   try lastHandleClosesThePair())
            let left = try sourceWithoutMemory()
            if left != 0 {
                console.write("  ipc:    heap bytes left: ")
                console.write(decimal: UInt64(bitPattern: Int64(left)))
                console.write(" (a PacketSource's class: ")
                console.write(decimal: UInt64(MemoryLayout<PacketSource>.size))
                console.write(" bytes)\n")
            }
            report("a packet source that can't get its packet leaves no heap behind", left == 0)
            report("a chain's free takes no more stack for 24 links than for 4", measureChain(console))
            // The lengths that overflowed the stack when the free recursed
            // (256 bytes a link on arm64: 62 freed, 63 didn't).
            var flat = true
            for links in 56...72 where freeChainMeasured(links).depth > 1024 { flat = false }
            report("chains of 56 to 72 links are freed in the stack a short one takes", flat)
            report("a chain of endpoints and a never-started process, each queued in the one before, is freed",
                   try chainOfEndpoints())
        } catch {
            panic("ipc state self-test: no memory")
        }
        guard !failed else { panic("ipc state self-test") }
    }

    /// channel_read with MAY_DISCARD frees a message too big for the
    /// reader. When it is a call's request, `Channels.take` has already made
    /// the discarding thread the owner of the caller's queue, so the caller,
    /// which can never get a reply now, lends it its profile until its
    /// deadline (for ever, with none).
    private static func discardLendsNothing() throws(Status) -> Bool {
        let (a, b) = try Channels.create()
        defer {
            a.release()
            b.release()
        }
        guard let call = CallRecordPointer.allocate(txid: 0x8000_0001, flow: 0) else { throw .noMemory }
        guard let message = MessagePointer.allocate(bytes: 8, handles: 0) else {
            call.release()
            throw .noMemory
        }
        message.zero()
        message.firstWord = 0x8000_0001
        message.pointee.txid = 0x8000_0001
        call.retain()  // the message's
        message.pointee.call = call.address
        try Channels.write(a, message, matchingCalls: false)
        guard let dropped = Channels.discard(b, ifLargerThan: (bytes: 0, handles: 0)) else {
            call.release()
            panic("ipc state self-test: nothing discarded")
        }
        dropped.free()
        let owned = Scheduler.locked { () -> Bool in
            let owned = call.queue.pointee.owner != nil
            _ = Scheduler.setOwner(call.queue, nil)
            return owned
        }
        call.release()
        return !owned
    }

    /// A blocked channel_call holds a reference to its endpoint. Zircon
    /// cancels the call and raises PEER_CLOSED on the peer when the
    /// endpoint's last handle closes (on_zero_handles); here the endpoint
    /// lives on until the reference goes, so the server never learns the
    /// client went, and a call with no deadline waits for good.
    private static func lastHandleClosesThePair() throws(Status) -> Bool {
        let table = HandleTable.forTest()
        let (a, b) = try Channels.create()
        a.retain()  // the blocked call's reference
        let handle = try table.add(a, rights: ChannelObject.defaultRights)
        try table.close(handle)
        let closed = b.signals & CROI_SIGNAL_PEER_CLOSED != 0
        a.release()
        b.release()
        _ = consume table
        return closed
    }

    /// object_bind PERSISTENT and the kernel events make a PacketSource:
    /// its record, then its packet. When the packet can't be had, the
    /// record was not freed. The bytes left behind.
    private static func sourceWithoutMemory() throws(Status) -> Int {
        let table = HandleTable.forTest()
        let handle = try table.add(try Ports.create(), rights: PortObject.defaultRights)
        let port = try table.get(handle)
        let bytes = heap.bytesInUse
        HeapFaults.arm(after: 1)
        var made: PacketSourcePointer? = nil
        do throws(Status) {
            made = try PacketSourcePointer.make(port: port, key: 1, type: PortPacket.user)
        } catch {}
        guard HeapFaults.disarm(), made == nil else { panic("ipc state self-test: no failure injected") }
        let after = heap.bytesInUse
        _ = consume port
        return after - bytes
    }

    /// Measures the kernel stack a chain of endpoints takes to free: short
    /// chains, with the stack below this frame painted, then the lowest word
    /// the free touched. Reports the bytes a link takes, the bytes the first
    /// link's frames take besides, and how deep this self-test already
    /// runs; a link must take none (it took 256 bytes on arm64).
    private static func measureChain(_ console: Uart) -> Bool {
        let short = 4, long = 24
        var depth = (short: 0, long: 0)
        var top: UInt64 = 0
        var here: UInt64 = 0
        for pass in 0..<3 {  // the least of three: an interrupt in a pass only deepens it
            let a = freeChainMeasured(short)
            let b = freeChainMeasured(long)
            if pass == 0 || a.depth < depth.short { depth.short = a.depth }
            if pass == 0 || b.depth < depth.long { depth.long = b.depth }
            top = a.top
            here = a.here
        }
        let perLink = (depth.long - depth.short) / (long - short)
        console.write("  ipc:    chain stack: ")
        console.write(decimal: UInt64(depth.short))
        console.write(" bytes for 4 links, ")
        console.write(decimal: UInt64(depth.long))
        console.write(" for 24: ")
        console.write(decimal: UInt64(perLink))
        console.write(" a link, ")
        console.write(decimal: UInt64(depth.short - short * perLink))
        console.write(" fixed; the test runs ")
        console.write(decimal: top - here)
        console.write(" bytes deep of ")
        console.write(decimal: KernelStack.size)
        console.write("\n")
        return depth.long <= depth.short + 64
    }

    /// Builds a chain of `links` endpoints (as `chainOfEndpoints`), then
    /// frees it with the stack below painted. The bytes below `here` the
    /// free touched, the stack's top and `here`.
    @inline(never)
    private static func freeChainMeasured(_ links: Int) -> (depth: Int, top: UInt64, here: UInt64) {
        var ends = UniqueArray<(ObjectPointer, ObjectPointer)>()
        do throws(Status) {
            for _ in 0..<links { ends.append(try Channels.create()) }
            for i in 0..<(links - 1) {
                guard let message = MessagePointer.allocate(bytes: 4, handles: 1) else { throw .noMemory }
                message.zero()
                message.setHandle(0, object: ends[i + 1].0.address, rights: ChannelObject.defaultRights)
                try Channels.write(ends[i].1, message)
            }
        } catch {
            panic("ipc state self-test: no memory for the measured chain")
        }
        for i in 0..<links { ends[i].1.release() }
        let first = ends[0].0
        var marker: UInt64 = 0
        let here = withUnsafeMutablePointer(to: &marker) { UInt64(UInt(bitPattern: $0)) }
        let size = KernelStack.size
        let base = here & ~(2 * size - 1)
        let pattern: UInt64 = 0x5A5A_C3C3_5A5A_C3C3
        let from = base + 64, to = here - 512
        var at = from
        while at < to {
            unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(at))!.pointee = pattern
            at += 8
        }
        releaseOpaque(first)
        at = from
        while at < to, unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(at))!.pointee == pattern { at += 8 }
        _ = marker
        return (Int(here - at), base + size, here)
    }

    @inline(never)
    private static func releaseOpaque(_ object: ObjectPointer) { object.release() }

    /// Endpoint i's queue holds a message carrying endpoint i + 1, and
    /// nothing else holds those. The last reference to the first frees its
    /// queue, which releases the second, which frees its queue, and so on.
    /// Freed by recursion (`release` -> `Objects.destroy` ->
    /// `Channels.destroy` -> `MessagePointer.free` -> `release`), 63 links
    /// overflowed a 16 KiB kernel stack on arm64; a program builds such a
    /// chain with channel_write and handle_close alone. Halfway, the link is a process that never started, its handle table
    /// holding the next endpoint (process_start moves its argument handle
    /// in before it refuses a bad pc): its destroy closes its handles, so
    /// the chain goes on through it.
    private static func chainOfEndpoints() throws(Status) -> Bool {
        let links = 400
        let liveBefore = Objects.live.load(ordering: .relaxed)
        var ends = UniqueArray<(ObjectPointer, ObjectPointer)>()
        for _ in 0..<links { ends.append(try Channels.create()) }
        for i in 0..<(links - 1) {
            guard let message = MessagePointer.allocate(bytes: 4, handles: 1) else { throw .noMemory }
            message.zero()
            if i == links / 2 {
                let made = try Processes.create(job: Processes.rootJob)
                made.vmar.release()
                guard let address = ProcessPointer(object: made.process).pointee.handles?.address else {
                    panic("ipc state self-test: a new process without a table")
                }
                _ = try HandleTable.withBorrowed(address) { (handles: borrowing HandleTable) throws(Status) -> UInt32 in
                    try handles.add(ends[i + 1].0, rights: ChannelObject.defaultRights)
                }
                message.setHandle(0, object: made.process.address, rights: Rights.basic)
            } else {
                message.setHandle(0, object: ends[i + 1].0.address, rights: ChannelObject.defaultRights)
            }
            try Channels.write(ends[i].1, message)  // into ends[i].0's queue; takes our ends[i + 1].0
        }
        for i in 0..<links { ends[i].1.release() }
        ends[0].0.release()  // the chain goes
        return Objects.live.load(ordering: .relaxed) == liveBefore
    }
}
