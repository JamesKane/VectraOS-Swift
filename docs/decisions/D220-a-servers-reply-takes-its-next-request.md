# D220. A server's reply takes its next request: channel_write may end with channel_read's items (2026-12-10, rejected by the owner)

On the Orange Pi 6 Plus as it ships, `ipc.channel_call` is 2.03 µs against
a limit of 1.6 and a target of 1 (one boot, 2026-12-10). K14m and V1's
item 6 named a combined reply and wait as a change of structure left to
try. This is its design, what it can save, and whether that is enough.
**It isn't enough:** it should save about 0.13 µs of the 0.43 the limit
needs, and only for a server like the benchmark's. The owner rejected it
on that recommendation; nothing was built.

## What a server does today

| Server | Calls in a round trip | Switches or wakes |
|---|---|---|
| m2's (`ipc.channel_call`) | 3: the client's `channel_call`; the server's `channel_read`, `channel_write` | 2 switches, one CPU |
| icount's A9 | 4: `channel_call`; `port_wait`, `channel_read`, `channel_write` | 2 switches, one CPU |
| fs, through `IPCDispatcher` | 5: `channel_call`; `port_wait`, `channel_read`, `channel_write`, a `channel_read` that finds nothing | a wake each way, two CPUs |

m2's server almost never reaches `port_wait`. Its reply wakes a deadline
client on the same CPU, which runs at once; the server goes on, still
inside `channel_write`, when the client has made its next call and
blocked. The read after it finds that call.

Both m2's server and the dispatcher (`serve`: `outbox.flush()`, then
`Channel.read`) read straight after they reply. That pair is what can be
joined.

## The proposal

    channel_write(writes, write_count, reads, read_count)

1. The writes are done as now (D41): every item, each with its status,
   handles consumed either way.
2. Then the reads are done as `channel_read` does them: one message from
   each item's channel, each with its status. Nothing waits. A channel
   with nothing is SHOULD_WAIT, as now.
3. `read_count` 0 is today's call. `reads` must then be 0 too.
4. Both arrays' counts (1 to 64 writes, 0 to 64 reads) and both arrays'
   memory are checked before the first write, so a call refused for them
   has done nothing. Memory unmapped during the call fails it part way, as
   now.
5. It returns how many writes succeeded, and how many reads in the upper
   32 bits: one total couldn't tell a reply sent with nothing to read from
   a reply that failed and a request read.
6. The replies' bytes are copied in before any read, so a reply and the
   next request may use one buffer.

`channel_read` stays for the first read after a `port_wait`, and
`port_wait` stays the only wait (principle 9). A server still reads a
channel until SHOULD_WAIT, since a PERSISTENT binding fires only when
READABLE rises. The syscall count stays at 94, its ceiling.

Donation doesn't change: the write ends the lend of the call it answers,
and the read starts the next one's. In the kernel it is `writeChannels`
then `readChannels`, so lib/channellife's operations and their order are
the ones the checker already covers. A thread preempted between the two is
where it would be between two calls. channel_write isn't restarted after a
suspension and doesn't wait, so a thread suspended in it stops at its exit,
and a killed one loses what it read, as now.

**Principle 1 and D18.** This joins two calls that D18's server loop makes
back to back; it isn't a queue of mixed calls, which D18 refused. But it
replaces nothing: `channel_read` stays, so there are two ways to read a
channel. The gain has to pay for that.

## What it saves

A kernel entry and exit, and the user code between them. It saves no
switch, no message copy, no allocation and no wakeup.

- **m2, estimated:** one null call, about 130 ns, 6%: 2.03 to about 1.90 µs.
  The trace agrees: 200 ns from the write's exit to the read's entry, less
  about 47 for the trace event in it, is that boot's null call (150 ns,
  before the exit isb went, 030b612c).
- **Instructions:** a null call is about 330 of a round trip's 11,600 to
  12,500 in the kernel (icount A1 and A9), 3%. The time saved is a larger
  share because a null call's cycles are mostly stalls (244 of 346).
- **Only where the reply's wake preempts the server:** the client on the
  server's CPU and outranking it, as m2 arranges. No service is known to
  run that way.
- **fs:** the read that finds nothing joins the reply, 4 server calls to 3.
  That read comes after the reply, while the client already runs on its
  own CPU, so one client's latency shouldn't change. The read was ~1.6 µs
  of fs's time (2026-10-26); joining it saves the entry, not its buffers
  or its look at the queue.

## If it is tried

The kernel's call and m2's server, on a branch, m2 running both loops in
each boot so that they are compared within it. icount's A1 and A9 first,
for a cost to calls that don't use it; then three boots on the board at
full clock. **Kept only if** the joined loop is at least 100 ns faster in
every boot and the others' counts don't rise. Passing says the estimate
was right, not that 6% pays for a second way to read.

If kept, in the same change:

- **`IPCDispatcher.serve`**, which is more than a swap of calls. Failed
  writes now remove their entries before the next reads are made; joined,
  a message read from such a channel is dropped and its handles closed.
  Past 64 writes, the reads go with the last array. Past 64 reads, or a
  message over the 1024-byte slot, it still calls `channel_read`.
- **`Channel.write`'s failure path.** When the call fails it closes the
  handles, taking nothing to have been sent. A fault part way breaks that
  today (the numbers may be another object's by then), and a fault in the
  reads would be a new way to reach it.
- Sys and SysHost; m2's server (the limit stays 1.6 µs, and the roadmap
  says the loop changed); channel(2) and sys-channel(2); objects.md and
  zircon-divergences.md; checks in the channel suite, with its
  `docs/risk.tsv` rows.

## Other shapes

- **Reply, then `port_wait`, in one call** (the true reply and wait). It
  could take fs from 4 calls to 2 or fewer, if the wait also read. It
  doesn't help m2, whose server doesn't wait. `port_wait` is made again
  from the start after a suspension (K13g), so the replies must not be sent
  twice: the kernel could clear their count in the saved frame. Larger, and
  not measured.
- **A read says whether it emptied the channel**, so a server needn't read
  again to find nothing. It would remove fs's whole empty read, not only its
  entry. V1's item 6 tried it on m2's server under KVM and lost 18%, as that
  server then waited on its port each time; it wasn't tried on fs, whose
  server waits anyway. READABLE can be set late, after the read that took
  its message, and today's empty read clears it: lib/channellife's checker
  would have to show no wakeup is lost without it.
- **A new syscall.** It would raise the ceiling, for the same gain.
- **Switching to the client without a wakeup.** m2 already switches
  straight to it. Across CPUs, D139 measured no gain from keeping both
  on one.

## Instead

The second of these was prototyped and dropped (the owner, 2026-12-10): fs
used less CPU, but its clients were slower (the roadmap, "Kernel and
runtime").

- **For the 1.6 µs:** the path itself, on the board, where trimming hasn't
  been tried. Of a round trip's instructions (icount A9, 18b199a8), 21 lock
  acquires and releases are 9%; then the heap's 3 allocations and 3 frees,
  and the switch. K14m and V1's item 6 found this slow work under KVM, and
  nothing here shows it reaches 1.6.
- **For real services:** fs's empty read, by the second shape above, judged
  by fs's CPU time and small_read on the board, not by m2.

Reviewed by Fable (2026-12-10), which corrected the estimate, the rule for
keeping it and the dispatcher's part, and recommended against building it.
