// The boot self-test's user program (K6b): exercises the object syscalls
// from user mode and exits with 0x600D, or with the number of the first
// check that failed. arg0 selects a mode; arg1 is a handle the kernel
// gave it (mode 1: a tracing resource).

#include <croi/syscall.h>

#include "pmu.h"
#include "ring.h"
#include "shared.h"

// ring.h copies a slot with __builtin_memcpy, which calls memcpy for 256
// bytes, and this program links no C library. Through volatile, so the
// loop doesn't become a call to itself.
void *memcpy(void *to, const void *from, __SIZE_TYPE__ n) {
  volatile uint8_t *t = to;
  const volatile uint8_t *f = from;
  while (n--) *t++ = *f++;
  return to;
}

#define ERR_BAD_HANDLE CROI_ERR_BAD_HANDLE
#define ERR_INVALID_ARGS CROI_ERR_INVALID_ARGS
#define ERR_OUT_OF_RANGE CROI_ERR_OUT_OF_RANGE
#define ERR_TIMED_OUT CROI_ERR_TIMED_OUT
#define ERR_ACCESS_DENIED CROI_ERR_ACCESS_DENIED
#define ERR_BAD_STATE CROI_ERR_BAD_STATE
#define ERR_NOT_SUPPORTED CROI_ERR_NOT_SUPPORTED
#define ERR_BUFFER_TOO_SMALL CROI_ERR_BUFFER_TOO_SMALL
#define ERR_SHOULD_WAIT CROI_ERR_SHOULD_WAIT
#define ERR_PEER_CLOSED CROI_ERR_PEER_CLOSED
#define RIGHT_SAME CROI_RIGHT_SAME_RIGHTS
#define SIGNALED CROI_SIGNAL_SIGNALED
#define RIGHT_READ CROI_RIGHT_READ
#define RIGHT_MAP CROI_RIGHT_MAP
#define RIGHT_DUPLICATE CROI_RIGHT_DUPLICATE
#define RIGHT_TRANSFER CROI_RIGHT_TRANSFER
#define RIGHT_WAIT CROI_RIGHT_WAIT

static inline int64_t sys(uint64_t n, uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t e) {
  return croi_syscall(n, a, b, c, d, e);
}

static inline int64_t sys6(uint64_t n, uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t e, uint64_t f) {
  return croi_syscall6(n, a, b, c, d, e, f);
}

// Monotonic nanoseconds from the vDSO at `base`: V1 cut the clock syscall
// (D26).
static uint64_t vdso_now(uint64_t base) {
  const croi_vdso_header_t *header = (const croi_vdso_header_t *)base;
  return ((uint64_t (*)(void))(base + header->clock_monotonic))();
}

// object_bind of one item (port.h): the item's status, or the call's.
static int64_t bind1(uint32_t port, uint32_t handle, uint32_t options, uint64_t key, uint64_t trigger) {
  croi_bind_item_t item = {.handle = handle, .options = options, .key = key, .trigger = trigger, .status = 1};
  int64_t bound = sys(CROI_SYS_OBJECT_BIND, port, (uint64_t)&item, 1, 0, 0);
  return bound < 0 ? bound : bound == 1 ? 0 : item.status;
}

[[noreturn]] static void exit_with(int64_t code) {
  sys(CROI_SYS_PROCESS_EXIT, (uint64_t)code, 0, 0, 0, 0);
  for (;;) {
  }
}

#define CHECK(n, condition) \
  do {                      \
    if (!(condition)) exit_with(n); \
  } while (0)

// Mode 0: a handle made and closed from the kernel's bare program.
// Events, signals, handles and ports moved to the objects suite
// (user/test/swift/ObjectSuite.swift) when V1 cut events, object_signal
// and object_wait_one (D23); VMO sizes and mappings to the vmo suite when
// it cut vmo_map and debug_write (D28). vmo_read and vmo_write, with
// their bad pointers, went with the calls (D37).
static int64_t objects(void) {
  uint32_t vmo = 0;
  CHECK(16, sys(CROI_SYS_VMO_CREATE, 8192, 0, (uint64_t)&vmo, 0, 0) == 0);
  CHECK(28, croi_handle_close(vmo) == 0);
  return 0x600D;
}

// Mode 1: user marks through trace_configure with the tracing resource.
static int64_t marks(uint32_t resource) {
  CHECK(40, sys(CROI_SYS_TRACE_CONFIGURE, resource, CROI_TRACE_OP_START, 1u << 7 | 1u << 5, 4, 0) == 0);
  CHECK(41, sys(CROI_SYS_TRACE_CONFIGURE, resource, CROI_TRACE_OP_MARK, 0xC401, 0xFEED, 0) == 0);
  CHECK(42, sys(CROI_SYS_TRACE_CONFIGURE, resource, CROI_TRACE_OP_STOP, 0, 0, 0) == 0);
  CHECK(43, sys(CROI_SYS_TRACE_CONFIGURE, 0x7FF, CROI_TRACE_OP_STOP, 0, 0, 0) == ERR_BAD_HANDLE);
  return 0x600D;
}

// Mode 2: the vDSO at `base`: its clock never behind a kernel timer, the
// topology page, timing, and the power page's seqlock under a kernel
// writer (an equal pair must never read torn). Its clock against the
// kernel's both ways is the Swift time suite's (V1 cut the clock syscall,
// D26).
static int64_t vdso(uint64_t base) {
  const croi_vdso_header_t *header = (const croi_vdso_header_t *)base;
  CHECK(50, header->magic == CROI_VDSO_MAGIC);
  uint64_t (*clock)(void) = (uint64_t (*)(void))(base + header->clock_monotonic);
  const croi_topology_page_t *(*topology)(void) = (const croi_topology_page_t *(*)(void))(base + header->topology);
  const croi_power_page_t *(*power)(void) = (const croi_power_page_t *(*)(void))(base + header->power);

  // A futex_wait (no handles here) times out at the kernel's deadline,
  // never early: by then the vDSO's clock must have reached it too.
  uint32_t word = 0;
  uint64_t deadline = clock() + 1000000;
  CHECK(51, sys(CROI_SYS_FUTEX_WAIT, (uint64_t)&word, 0, 0, deadline, 0) == ERR_TIMED_OUT && clock() >= deadline);
  const croi_topology_page_t *t = topology();
  CHECK(52, t->version == CROI_TOPOLOGY_PAGE_VERSION && t->cpu_count >= 1 && t->cpus[0].capacity >= 1);
  // cache_flush (version 2): user cache maintenance is allowed (arm64
  // SCTLR_EL1.UCI; rv64 senvcfg.CBCFE), so these don't trap.
  int32_t (*cache_flush)(const void *, uint64_t, uint32_t) =
      (int32_t (*)(const void *, uint64_t, uint32_t))(base + header->cache_flush);
  uint8_t lines[512];
  CHECK(54, header->version >= 2 && (t->dcache_line == 0 || (t->dcache_line & (t->dcache_line - 1)) == 0) &&
                cache_flush(lines + 3, 300, CROI_CACHE_FLUSH_DATA) == 0 &&
                cache_flush(lines, sizeof lines, CROI_CACHE_FLUSH_DATA | CROI_CACHE_FLUSH_INVALIDATE) == 0 &&
                cache_flush(lines, sizeof lines, CROI_CACHE_FLUSH_DATA | CROI_CACHE_FLUSH_INSN) == 0 &&
                cache_flush(lines, sizeof lines, CROI_CACHE_FLUSH_INVALIDATE) == ERR_INVALID_ARGS &&
                cache_flush(lines, sizeof lines, 0) == ERR_INVALID_ARGS);

  uint64_t t0 = clock();
  for (int i = 0; i < 1000; i++) clock();
  uint64_t t1 = clock();

  const croi_power_page_t *p = power();
  uint64_t torn = 0, distinct = 0, last = 0;
  for (int i = 0; i < 200000; i++) {
    uint64_t s1 = __atomic_load_n(&p->sequence, __ATOMIC_ACQUIRE);
    if (s1 & 1) continue;
    uint64_t a = *(volatile const uint64_t *)&p->test_a;
    uint64_t b = *(volatile const uint64_t *)&p->test_b;
    __atomic_thread_fence(__ATOMIC_ACQUIRE);
    if (__atomic_load_n(&p->sequence, __ATOMIC_RELAXED) != s1) continue;
    if (a != b) torn++;
    if (a != last) {
      distinct++;
      last = a;
    }
  }
  CHECK(53, torn == 0);
  uint64_t vdso_ns = (t1 - t0) / 1000;
  sys(CROI_SYS_TEST, CROI_TEST_REPORT, (vdso_ns & 0xFFFF) | distinct << 32, 0, 0, 0);
  return 0x600D;
}

// Mode 3: FP/SIMD state survives switches. `arg` bits 0-15: a seed;
// bit 16: the vector extension is present (arm64 SVE, rv64 V). Loads seed-derived values into vector/FP
// registers, then 16 times spins (preemptible) and sleeps to the next
// 300 us step (so the other thread on this CPU runs in between,
// whatever the timeslice), and checks them, all in one asm block; then a
// double-precision computation across kernel entries whose result the
// kernel compares between runs. A sleep is a futex_wait that times out:
// this thread has no handles for a port, and V1 cut nanosleep (D25). The
// steps start from the vDSO's clock at `vdso`, read before the asm (V1
// cut the clock syscall, D26).
// Exit: 0x10000000 | hash of the result, or 0x200 + register number.
static int64_t registers(uint64_t seed, uint64_t sve, uint64_t vdso) {
  uint64_t bad = 0;
  uint32_t word = 0;  // never changes: each futex_wait times out
  uint64_t deadline = vdso_now(vdso);
#if defined(__x86_64__)
  __asm__ volatile(
      "mov %[s], %%rax\n"
      ".irp n, 8, 9, 10, 11, 12, 13, 14, 15\n movq %%rax, %%xmm\\n\n add $1, %%rax\n .endr\n"
      "mov $16, %%r12\n"
      "1: mov $50000, %%rcx\n"
      "2: dec %%rcx\n jnz 2b\n"
      "add $300000, %[d]\n"  // sleep until the next step
      "mov %[w], %%rdi\n xor %%esi, %%esi\n xor %%edx, %%edx\n mov %[d], %%r10\n mov $90, %%eax\n syscall\n"
      "dec %%r12\n jnz 1b\n"
      "mov %[s], %%rdx\n xor %[bad], %[bad]\n"
      ".irp n, 8, 9, 10, 11, 12, 13, 14, 15\n movq %%xmm\\n, %%rax\n cmp %%rdx, %%rax\n je 3f\n mov $\\n, %[bad]\n 3: add $1, %%rdx\n .endr\n"
      : [bad] "=&r"(bad), [d] "+r"(deadline)
      : [s] "r"(seed), [w] "r"(&word)
      : "rax", "rcx", "rdx", "rsi", "rdi", "r10", "r11", "r12", "memory", "xmm8", "xmm9", "xmm10", "xmm11", "xmm12", "xmm13", "xmm14",
        "xmm15");
  (void)sve;
#elif defined(__aarch64__)
  uint64_t lanes = 0, last = 0;
  __asm__ volatile(
      "mov x9, %[s]\n"
      ".irp n, 8, 9, 10, 11, 12, 13, 14, 15\n fmov d\\n, x9\n add x9, x9, #1\n .endr\n"
      "cbz %[sve], 4f\n"
      ".arch_extension sve\n"
      "index z16.d, %[s], #1\n"  // every lane: seed + its number
      "4: mov x10, #16\n"
      "1: movz x11, #50000\n"
      "2: subs x11, x11, #1\n b.ne 2b\n"
      "movz x11, #0x93e0\n movk x11, #0x4, lsl #16\n add %[d], %[d], x11\n"  // the next step: + 300000
      "mov x0, %[w]\n mov x1, #0\n mov x2, #0\n mov x3, %[d]\n mov x16, #90\n svc #0\n"
      "subs x10, x10, #1\n b.ne 1b\n"
      "mov x9, %[s]\n mov %[bad], #0\n"
      ".irp n, 8, 9, 10, 11, 12, 13, 14, 15\n fmov x12, d\\n\n cmp x12, x9\n b.eq 3f\n mov %[bad], #\\n\n 3: add x9, x9, #1\n .endr\n"
      "cbz %[sve], 5f\n"
      "cntd %[lanes]\n ptrue p1.d\n lastb %[last], p1, z16.d\n"
      "5:\n"
      : [bad] "=&r"(bad), [lanes] "=&r"(lanes), [last] "=&r"(last), [d] "+r"(deadline)
      : [s] "r"(seed), [sve] "r"(sve), [w] "r"(&word)
      : "x0", "x1", "x2", "x3", "x9", "x10", "x11", "x12", "x16", "p1", "z16", "memory", "d8", "d9", "d10", "d11", "d12", "d13",
        "d14", "d15");
  if (sve && last != seed + lanes - 1) bad = 16;  // the top lane of z16 was lost
#elif defined(__riscv)
  uint64_t last = 0;
  __asm__ volatile(
      "mv t1, %[s]\n"
      ".irp n, 8, 9, 10, 11, 12, 13, 14, 15\n fmv.d.x f\\n, t1\n addi t1, t1, 1\n .endr\n"
      ".option push\n .option arch, +v\n"
      "beqz %[sve], 4f\n"
      "vsetvli t2, zero, e64, m1, ta, ma\n vid.v v8\n vadd.vx v8, v8, %[s]\n"
      "4: li t3, 16\n"
      "1: li t4, 50000\n"
      "2: addi t4, t4, -1\n bnez t4, 2b\n"
      "li t4, 300000\n add %[d], %[d], t4\n"  // the next step
      "mv a0, %[w]\n li a1, 0\n li a2, 0\n mv a3, %[d]\n li a7, 90\n ecall\n"
      "addi t3, t3, -1\n bnez t3, 1b\n"
      "mv t1, %[s]\n li %[bad], 0\n"
      ".irp n, 8, 9, 10, 11, 12, 13, 14, 15\n fmv.x.d t5, f\\n\n beq t5, t1, 3f\n li %[bad], \\n\n 3: addi t1, t1, 1\n .endr\n"
      "beqz %[sve], 5f\n"
      "vsetvli t2, zero, e64, m1, ta, ma\n addi t2, t2, -1\n vslidedown.vx v9, v8, t2\n vmv.x.s %[last], v9\n"
      "add t2, t2, %[s]\n beq %[last], t2, 5f\n li %[bad], 16\n"
      "5:\n .option pop\n"
      : [bad] "=&r"(bad), [last] "=&r"(last), [d] "+r"(deadline)
      : [s] "r"(seed), [sve] "r"(sve), [w] "r"(&word)
      : "t1", "t2", "t3", "t4", "t5", "a0", "a1", "a2", "a3", "a7", "v8", "v9", "memory", "f8", "f9", "f10", "f11", "f12", "f13",
        "f14", "f15");
#endif
  if (bad) return 0x200 + (int64_t)bad;

  double acc = (double)seed;
  for (int i = 0; i < 200000; i++) {
    acc = acc * 1.0000001 + 0.5;
    if (i % 20000 == 0) sys(CROI_SYS_NULL, 0, 0, 0, 0, 0);  // a kernel entry mid-sum
  }
  uint64_t bits;
  __builtin_memcpy(&bits, &acc, sizeof bits);
  return 0x10000000 | (int64_t)((bits ^ bits >> 32) & 0x0FFFFFFF);
}

// Mode 5: pmu_configure from user mode: info, the thread's own cycle
// counter (rising, user code counted), and refusals.
static uint64_t pmu_call(uint64_t op, uint64_t a, uint64_t b) {
  return (uint64_t)sys(CROI_SYS_PMU_CONFIGURE, 0, op, a, b, 0);
}

static int64_t pmu(void) {
  croi_pmu_info_t info = {};
  CHECK(60, pmu_call(CROI_PMU_OP_INFO, (uint64_t)&info, 0) == 0);
  uint32_t cycles[1] = {CROI_PMU_CYCLES};
  if (info.kind == CROI_PMU_KIND_NONE) {
    CHECK(61, pmu_call(CROI_PMU_OP_THREAD_START, 1, (uint64_t)cycles) != 0);
    sys(CROI_SYS_TEST, CROI_TEST_REPORT, 0, 0, 0, 0);
    return 0x600D;
  }
  CHECK(62, pmu_call(CROI_PMU_OP_THREAD_START, 1, (uint64_t)cycles) == 0);
  uint64_t first[4] = {}, second[4] = {};
  for (volatile int i = 0; i < 100000; i++) {}
  CHECK(63, pmu_call(CROI_PMU_OP_THREAD_READ, (uint64_t)first, 0) == 0 && first[0] > 0);
  for (volatile int i = 0; i < 100000; i++) {}
  CHECK(64, pmu_call(CROI_PMU_OP_THREAD_READ, (uint64_t)second, 0) == 0 && second[0] > first[0]);
  CHECK(65, pmu_call(CROI_PMU_OP_SAMPLE_START, CROI_PMU_CYCLES, 1000000) != 0);  // no resource
  uint32_t bogus[1] = {99};
  CHECK(66, pmu_call(CROI_PMU_OP_THREAD_START, 1, (uint64_t)bogus) != 0);
  CHECK(67, pmu_call(CROI_PMU_OP_THREAD_START, 9, (uint64_t)cycles) != 0);
  CHECK(68, pmu_call(CROI_PMU_OP_THREAD_READ, 0x10, 0) != 0);  // bad pointer
  CHECK(69, pmu_call(CROI_PMU_OP_THREAD_STOP, 0, 0) == 0);
  CHECK(70, pmu_call(CROI_PMU_OP_THREAD_READ, (uint64_t)first, 0) != 0);  // stopped
  sys(CROI_SYS_TEST, CROI_TEST_REPORT, second[0] - first[0], 0, 0, 0);
  return 0x600D;
}

// Mode 6: processes (K7a). The kernel starts this program as a process and
// passes a startup block (handles it put in our table). We create children
// running this program: each gets its own process handle (as a transferred
// handle, so a process holding itself must still be torn down), runs one
// submode and ends; we check how. Then a job kill and VMARs.
typedef struct {
  uint32_t job, process, vmar, code_vmo;
  uint64_t code_size;
  uint32_t resource, padding;  // the root resource
  uint32_t bootdata, padding2;  // the boot data VMO (read only)
  uint64_t iommu_base;          // amd64: the first IOMMU's registers (DMAR or IVRS), or 0
  uint32_t iommu_type, padding3;  // its iommu_create type
  uint64_t ecam;                  // the MCFG's first window's first bus, or 0
  uint64_t vdso;                  // the vDSO's base, for now_ns
  uint32_t debuglog, padding4;    // the debuglog ring's VMO, read only (D38)
} startup_t;

// Where the kernel maps the startup block in every process mode.
#define STARTUP_AT 0x3000000ull

#define CHILD_CODE 0x1000000ull
#define CHILD_STACK 0x2000000ull
#define STACK_SIZE 16384ull
// A child's stacks: its main thread's, then its other threads' (children
// have no VMAR handle: V1 cut vmo_map, D28).
#define CHILD_STACKS 5
#define ROOT_VMAR_BASE 0x200000ull
// A thread entered at a C function: on amd64 it expects to have been called.
#if defined(__x86_64__)
#define ENTRY_SP(top) ((top) - 8)
#else
#define ENTRY_SP(top) (top)
#endif

// The time in a process mode. This program has no writable data to keep
// the vDSO's base in, so it reads it from the startup block. Children
// (child()) have no startup block: they use vdso_now with the base they
// start with.
static uint64_t now_ns(void) { return vdso_now(((const startup_t *)STARTUP_AT)->vdso); }

// The signals `handle` has once one of `signals` is asserted, or 0 if none
// is within `ns`. V1 cut object_wait_one (D23): a ONCE binding on a port
// of its own, the one wait. A binding still pending holds its port, so a
// timed-out one is cancelled before the port's handle closes.
static uint32_t wait_for(uint32_t handle, uint32_t signals, uint64_t ns) {
  uint32_t port = 0;
  croi_port_packet_t packet = {0};
  if (sys(CROI_SYS_PORT_CREATE, 0, (uint64_t)&port, 0, 0, 0) != 0) return 0;
  uint32_t observed = 0;
  if (bind1(port, handle, CROI_BIND_SIGNALS, 0, signals) == 0) {
    if (croi_port_wait(port, now_ns() + ns, &packet, 0) == 0)
      observed = (uint32_t)(packet.payload[0] >> 32);
    else
      sys(CROI_SYS_PORT_CANCEL, port, handle, 0, 0, 0);
  }
  croi_handle_close(port);
  return observed;
}

// Sleeps until `deadline`: a port_wait on a port nothing is bound to.
// V1 cut nanosleep (D25). The port is made each time: this program has
// no writable data to keep one in.
static void sleep_until(uint64_t deadline) {
  uint32_t port = 0;
  croi_port_packet_t packet;
  if (sys(CROI_SYS_PORT_CREATE, 0, (uint64_t)&port, 0, 0, 0) != 0) return;
  croi_port_wait(port, deadline, &packet, 0);
  croi_handle_close(port);
}

static void sleep_ns(uint64_t ns) { sleep_until(now_ns() + ns); }

// Waits until the counter `handle` reaches `target`, or
// `deadline`: 0, TIMED_OUT, or the binding's status. V1 cut counter_wait
// (D25): a VALUE binding on a port of its own, cancelled if it didn't fire.
static int64_t wait_value(uint32_t handle, int64_t target, uint64_t deadline) {
  uint32_t port = 0;
  croi_port_packet_t packet;
  if (sys(CROI_SYS_PORT_CREATE, 0, (uint64_t)&port, 0, 0, 0) != 0) return -1;
  int64_t status = bind1(port, handle, CROI_BIND_VALUE, 0, (uint64_t)target);
  if (status == 0) {
    status = croi_port_wait(port, deadline, &packet, 0);
    if (status != 0) sys(CROI_SYS_PORT_CANCEL, port, handle, 0, 0, 0);
  }
  croi_handle_close(port);
  return status;
}

static uint32_t wait_terminated(uint32_t handle) {
  return wait_for(handle, CROI_SIGNAL_TASK_TERMINATED, 5000000000ull);
}

static int64_t return_code(uint32_t process) {
  croi_info_process_t info = {};
  if (sys6(CROI_SYS_OBJECT_GET_INFO, process, CROI_INFO_PROCESS, (uint64_t)&info, sizeof info, 0, 0) != 0) return 0x7777;
  if ((info.flags & (CROI_INFO_PROCESS_FLAG_STARTED | CROI_INFO_PROCESS_FLAG_EXITED)) !=
      (CROI_INFO_PROCESS_FLAG_STARTED | CROI_INFO_PROCESS_FLAG_EXITED))
    return 0x7778;
  return info.return_code;
}

static uint32_t make_child(const startup_t *s, uint32_t job, uint32_t *thread_out) {
  uint32_t process = 0, vmar = 0, thread = 0, stack = 0;
  uint64_t at = 0;
  CHECK(80, sys6(CROI_SYS_PROCESS_CREATE, job, (uint64_t)"child", 5, 0, (uint64_t)&process, (uint64_t)&vmar) == 0);
  uint32_t code = CROI_VM_PERM_READ | CROI_VM_PERM_EXECUTE | CROI_VM_SPECIFIC;
  CHECK(81, croi_vmar_map(vmar, code, CHILD_CODE - ROOT_VMAR_BASE, s->code_vmo, 0, s->code_size, &at)
                    == 0 && at == CHILD_CODE);
  CHECK(82, sys(CROI_SYS_VMO_CREATE, CHILD_STACKS * STACK_SIZE, 0, (uint64_t)&stack, 0, 0) == 0);
  uint32_t data = CROI_VM_PERM_READ | CROI_VM_PERM_WRITE | CROI_VM_SPECIFIC;
  CHECK(83, croi_vmar_map(vmar, data, CHILD_STACK - ROOT_VMAR_BASE, stack, 0, CHILD_STACKS * STACK_SIZE,
                 &at) == 0);
  croi_handle_close(stack);
  croi_handle_close(vmar);
  CHECK(84, sys6(CROI_SYS_THREAD_CREATE, process, (uint64_t)"main", 4, 0, (uint64_t)&thread, 0) == 0);
  *thread_out = thread;
  return process;
}

static void start_child(uint32_t process, uint32_t thread, uint64_t submode) {
  uint32_t self = 0;
  CHECK(85, croi_handle_duplicate(process, RIGHT_SAME, &self, 0) == 0);
  CHECK(86, sys6(CROI_SYS_PROCESS_START, process, thread, CHILD_CODE, CHILD_STACK + STACK_SIZE, self, submode) == 0);
  CHECK(79, sys6(CROI_SYS_PROCESS_START, process, thread, CHILD_CODE, CHILD_STACK + STACK_SIZE, 0, submode) ==
                ERR_BAD_STATE);  // only once
  croi_handle_close(thread);
}

static uint32_t spawn_child(const startup_t *s, uint32_t job, uint64_t submode) {
  uint32_t thread = 0;
  uint32_t process = make_child(s, job, &thread);
  start_child(process, thread, submode);
  return process;
}

// Submodes 4 and 10's threads: each waits in its own way until killed.
static void port_blocker(uint64_t port) {
  croi_port_packet_t packet;
  croi_port_wait(port, ~0ull, &packet, 0);
  sys(CROI_SYS_THREAD_EXIT, 1, 0, 0, 0, 0);
}
static void counter_blocker(uint64_t counter) {
  wait_value((uint32_t)counter, 1000, ~0ull);
  sys(CROI_SYS_THREAD_EXIT, 1, 0, 0, 0, 0);
}
static void user_spinner(uint64_t arg) {
  (void)arg;
  for (;;) {
  }
}
// Retries a call that fails at once, as a client loop does: its way back
// to user mode must notice the kill (amd64's SYSCALL path once didn't).
static void syscall_spinner(uint64_t arg) {
  (void)arg;
  for (;;) croi_handle_close(0x12340003);
}

// A thread of a child, on stack `n` (1 to CHILD_STACKS - 1; 0 is main's).
static int64_t child_thread(uint32_t self, int n, void (*entry)(uint64_t), uint64_t arg) {
  uint32_t thread = 0;
  uint64_t top = CHILD_STACK + (uint64_t)(n + 1) * STACK_SIZE;
  if (sys6(CROI_SYS_THREAD_CREATE, self, (uint64_t)"w", 1, 0, (uint64_t)&thread, 0) != 0) return 93;
  if (sys(CROI_SYS_THREAD_START, thread, (uint64_t)entry, ENTRY_SP(top), arg, 0) != 0) return 94;
  return 0;
}

// A child: `self` is its own process handle, `submode` what to do.
static int64_t child(uint32_t self, uint64_t submode, uint64_t vdso) {
  switch (submode) {
  case 1:  // exit with a code, having found the vDSO
    return sys(CROI_SYS_PROCESS_EXIT, ((const croi_vdso_header_t *)vdso)->magic == CROI_VDSO_MAGIC ? 42 : 99, 0,
               0, 0, 0);
  case 2:  // spin until killed
    for (;;) {
    }
  case 3:  // fault: the exception kills the process
    *(volatile uint64_t *)0x10 = 1;
    return 98;
  case 4: {  // a second thread blocked in a wait; process_exit ends it too
    uint32_t port = 0;
    if (sys(CROI_SYS_PORT_CREATE, 0, (uint64_t)&port, 0, 0, 0) != 0) return 90;
    int64_t failed = child_thread(self, 1, port_blocker, port);
    if (failed) return failed;
    sleep_until(vdso_now(vdso) + 3000000);
    return sys(CROI_SYS_PROCESS_EXIT, 7, 0, 0, 0, 0);
  }
  case 5:  // fault, for a handler to move us (to recovered)
    *(volatile uint64_t *)0x10 = 1;
    return 96;
  case 6: {  // under a job policy: channels denied, bad handles kill
    uint32_t a = 0, b = 0;
    if (sys(CROI_SYS_CHANNEL_CREATE, 0, (uint64_t)&a, (uint64_t)&b, 0, 0) != ERR_ACCESS_DENIED) return 55;
    croi_handle_close(0x12340003);
    return 56;  // survived the kill
  }
  case 7:  // a breakpoint
#if defined(__x86_64__)
    __asm__ volatile("int3");
#elif defined(__aarch64__)
    __asm__ volatile("brk #0");
#elif defined(__riscv)
    __asm__ volatile("ebreak");
#endif
    return 95;
  case 8: {  // NEW_PORT is DENY_EXCEPTION: a handler sees it, the call is denied
    uint32_t port = 0;
    return sys(CROI_SYS_PROCESS_EXIT, sys(CROI_SYS_PORT_CREATE, 0, (uint64_t)&port, 0, 0, 0) == ERR_ACCESS_DENIED ? 60 : 61,
               0, 0, 0, 0);
  }
  case 10: {  // Todhchai's compositor, roughly: threads waiting on a port,
              // a counter and a channel (bound to a port), one spinning;
              // then killed
    uint32_t port = 0, counter = 0, a = 0, b = 0, channel_port = 0;
    if (sys(CROI_SYS_PORT_CREATE, 0, (uint64_t)&port, 0, 0, 0) != 0 ||
        sys(CROI_SYS_COUNTER_CREATE, 0, (uint64_t)&counter, 0, 0, 0) != 0 ||
        sys(CROI_SYS_CHANNEL_CREATE, 0, (uint64_t)&a, (uint64_t)&b, 0, 0) != 0 ||
        sys(CROI_SYS_PORT_CREATE, 0, (uint64_t)&channel_port, 0, 0, 0) != 0 ||
        bind1(channel_port, a, CROI_BIND_SIGNALS, 0, CROI_SIGNAL_READABLE) != 0)
      return 90;
    int64_t failed = child_thread(self, 1, port_blocker, port) | child_thread(self, 2, counter_blocker, counter) |
                     child_thread(self, 3, user_spinner, 0) | child_thread(self, 4, syscall_spinner, 0);
    if (failed) return failed;
    croi_port_packet_t packet;
    croi_port_wait(channel_port, ~0ull, &packet, 0);  // until killed
    return 89;
  }
  case 11: {  // K14s: exit with this process's PAC signature of a fixed value
#if defined(__aarch64__)
    register uint64_t x17 __asm__("x17") = 0x0000000001234560ull;
    register uint64_t x16 __asm__("x16") = 7;
    __asm__ volatile("hint #8" : "+r"(x17) : "r"(x16));  // pacia1716
    return sys(CROI_SYS_PROCESS_EXIT, (int64_t)x17, 0, 0, 0, 0);
#else
    return sys(CROI_SYS_PROCESS_EXIT, 0x0000000001234560ll, 0, 0, 0, 0);
#endif
  }
  case 12: {  // K15a: commits a 2-page VMO (charging its account), then waits to be killed
    uint32_t vmo = 0, port = 0;
    if (sys(CROI_SYS_VMO_CREATE, 2 * 4096, 0, (uint64_t)&vmo, 0, 0) != 0 ||
        croi_syscall6(CROI_SYS_VMO_OP_RANGE, vmo, CROI_VMO_OP_COMMIT, 0, 2 * 4096, 0, 0) != 0 ||
        sys(CROI_SYS_PORT_CREATE, 0, (uint64_t)&port, 0, 0, 0) != 0)
      return 90;
    croi_port_packet_t packet;
    croi_port_wait(port, ~0ull, &packet, 0);
    return 89;
  }
  case 9: {  // in a job with reserved CPUs: exit with the CPUs it ran on
    uint64_t seen = 0;
    for (int i = 0; i < 300; i++) {
      seen |= 1ull << sys(CROI_SYS_TEST, 5, 0, 0, 0, 0);
      if (i % 10 == 0) sleep_until(vdso_now(vdso) + 100000);
    }
    return sys(CROI_SYS_PROCESS_EXIT, (int64_t)seen, 0, 0, 0, 0);
  }
  }
  return 97;
}

// Where a handler moves a faulting child: exits with value + 1.
__attribute__((noinline)) static void recovered(uint64_t value) {
  sys(CROI_SYS_PROCESS_EXIT, value + 1, 0, 0, 0, 0);
  for (;;) {
  }
}

static int64_t processes(const startup_t *s) {
  uint32_t process = spawn_child(s, s->job, 1);
  CHECK(87, wait_terminated(process) & CROI_SIGNAL_TASK_TERMINATED);
  CHECK(88, return_code(process) == 42);
  uint32_t thread = 0;
  CHECK(89, sys6(CROI_SYS_THREAD_CREATE, process, 0, 0, 0, (uint64_t)&thread, 0) == ERR_BAD_STATE);
  croi_handle_close(process);

  process = spawn_child(s, s->job, 2);
  sleep_until(now_ns() + 2000000);
  CHECK(90, sys(CROI_SYS_TASK_KILL, process, 0, 0, 0, 0) == 0);
  CHECK(91, (wait_terminated(process) & CROI_SIGNAL_TASK_TERMINATED) &&
                return_code(process) == CROI_TASK_RETCODE_SYSCALL_KILL);
  croi_handle_close(process);

  process = spawn_child(s, s->job, 3);
  CHECK(92, (wait_terminated(process) & CROI_SIGNAL_TASK_TERMINATED) &&
                return_code(process) == CROI_TASK_RETCODE_EXCEPTION_KILL);
  croi_handle_close(process);

  process = spawn_child(s, s->job, 4);
  CHECK(93, (wait_terminated(process) & CROI_SIGNAL_TASK_TERMINATED) && return_code(process) == 7);
  croi_handle_close(process);

  uint32_t job = 0, vmar = 0;
  CHECK(94, sys(CROI_SYS_JOB_CREATE, s->job, 0, (uint64_t)&job, 0, 0) == 0);
  process = spawn_child(s, job, 2);
  sleep_until(now_ns() + 2000000);
  CHECK(95, sys(CROI_SYS_TASK_KILL, job, 0, 0, 0, 0) == 0);
  CHECK(96, wait_terminated(process) & CROI_SIGNAL_TASK_TERMINATED);
  CHECK(296, return_code(process) == CROI_TASK_RETCODE_SYSCALL_KILL);
  croi_handle_close(process);
  CHECK(97, sys6(CROI_SYS_PROCESS_CREATE, job, 0, 0, 0, (uint64_t)&process, (uint64_t)&vmar) == ERR_BAD_STATE);
  croi_handle_close(job);

  // VMARs: a sub-region that may map read/write, not execute.
  uint32_t sub = 0, vmo = 0;
  uint64_t base = 0, at = 0;
  uint64_t parent = s->vmar | (uint64_t)(CROI_VM_CAN_MAP_READ | CROI_VM_CAN_MAP_WRITE) << 32;
  CHECK(98, sys6(CROI_SYS_VMAR_ALLOCATE, parent, 0, 65536, (uint64_t)&sub, (uint64_t)&base, 0) == 0);
  CHECK(99, sys(CROI_SYS_VMO_CREATE, 8192, 0, (uint64_t)&vmo, 0, 0) == 0);
  uint32_t rw = CROI_VM_PERM_READ | CROI_VM_PERM_WRITE;
  CHECK(100, croi_vmar_map(sub, rw, 0, vmo, 0, 8192, &at) == 0 && at >= base && at < base + 65536);
  *(volatile uint64_t *)at = 0x1234;
  CHECK(101, *(volatile uint64_t *)at == 0x1234);
  uint32_t rx = CROI_VM_PERM_READ | CROI_VM_PERM_EXECUTE;
  CHECK(102, croi_vmar_map(sub, rx, 0, vmo, 0, 8192, &at) == ERR_ACCESS_DENIED);
  CHECK(103, croi_vmar_protect(sub, CROI_VM_PERM_READ, at, 8192) == 0);
  CHECK(104, *(volatile uint64_t *)at == 0x1234);
  CHECK(105, croi_vmar_unmap(sub, at, 8192) == 0);
  CHECK(106, sys(CROI_SYS_VMAR_DESTROY, sub, 0, 0, 0, 0) == 0);
  CHECK(107, croi_vmar_map(sub, rw, 0, vmo, 0, 8192, &at) == ERR_BAD_STATE ||
                 croi_vmar_map(sub, rw, 0, vmo, 0, 8192, &at) < 0);
  croi_handle_close(sub);
  croi_handle_close(vmo);
  return 0x600D;
}

// Mode 7: channels, eventpairs and calls (K7b), as a process. A server
// thread answers calls; the client binds itself to a deadline context the
// kernel provides (test_profile) and checks the server ran on it while
// serving (ext 2). The last call's flow id goes to the kernel, which finds
// it in the ipc trace records.
static int64_t chan_read(uint32_t channel, void *bytes, uint32_t *handles, uint32_t num_bytes, uint32_t num_handles,
                         uint32_t actual[2]) {
  return croi_channel_read(channel, 0, bytes, handles, num_bytes, num_handles, &actual[0], &actual[1]);
}

static int64_t chan_write(uint32_t channel, const void *bytes, uint32_t num_bytes, const uint32_t *handles,
                          uint32_t num_handles) {
  return croi_channel_write(channel, 0, bytes, num_bytes, handles, num_handles);
}

// Answers calls: reply = txid, request + 1, whether it is running on a
// deadline profile now. "quit" ends it.
static void server(uint64_t channel) {
  uint32_t buffer[16];
  uint32_t actual[2];
  for (;;) {
    uint32_t observed = wait_for((uint32_t)channel, CROI_SIGNAL_READABLE | CROI_SIGNAL_PEER_CLOSED, 10000000000ull);
    if (chan_read((uint32_t)channel, buffer, 0, sizeof buffer, 0, actual) != 0) {
      if (observed & CROI_SIGNAL_PEER_CLOSED) break;
      continue;
    }
    if (actual[0] == 8 && buffer[1] == 0x74697571) break;  // "quit"
    // Work for 1 ms, then look, giving it up to 50 ms: the caller lends its
    // profile once it has blocked on the call, which can be just after we
    // read it (or, under emulation, rather later).
    uint64_t until = now_ns() + 1000000, give_up = now_ns() + 50000000;
    while (now_ns() < until) {
    }
    while (sys(CROI_SYS_TEST, 0, 0, 0, 0, 0) != 1 && now_ns() < give_up) {
    }
    uint32_t reply[3] = {buffer[0], buffer[1] + 1, (uint32_t)sys(CROI_SYS_TEST, 0, 0, 0, 0, 0)};
    chan_write((uint32_t)channel, reply, sizeof reply, 0, 0);
  }
  sys(CROI_SYS_THREAD_EXIT, 0, 0, 0, 0, 0);
}

// Calls on a channel nobody answers; its result goes to *(int64_t *)slot.
static void lonely_caller(uint64_t slot) {
  uint64_t *out = (uint64_t *)slot;
  uint32_t request[2] = {0, 1}, reply[4];
  croi_channel_call_args_t args = {(uint64_t)request, 0, (uint64_t)reply, 0, sizeof request, 0, sizeof reply, 0};
  uint32_t bytes = 0, handles = 0;
  out[1] = (uint64_t)sys6(CROI_SYS_CHANNEL_CALL, (uint32_t)out[0], 0, now_ns() + 5000000000ull, (uint64_t)&args,
                          (uint64_t)&bytes, (uint64_t)&handles);
  sys(CROI_SYS_THREAD_EXIT, 0, 0, 0, 0, 0);
}

// A thread stack in a process mode, mapped in its root VMAR: 0 or a
// status (from the VMO's creation, or the mapping's).
static int64_t map_stack(const startup_t *s, uint64_t *at) {
  uint32_t stack = 0;
  int64_t status = sys(CROI_SYS_VMO_CREATE, STACK_SIZE, 0, (uint64_t)&stack, 0, 0);
  if (status != 0) return status;
  status = croi_vmar_map(s->vmar, CROI_VM_PERM_READ | CROI_VM_PERM_WRITE, 0, stack, 0,
                STACK_SIZE, at);
  croi_handle_close(stack);
  return status;
}

static uint32_t start_thread(const startup_t *s, void (*entry)(uint64_t), uint64_t arg) {
  uint32_t thread = 0;
  uint64_t at = 0;
  CHECK(141, map_stack(s, &at) == 0);
  CHECK(142, sys6(CROI_SYS_THREAD_CREATE, s->process, (uint64_t)"t", 1, 0, (uint64_t)&thread, 0) == 0);
  CHECK(143, sys(CROI_SYS_THREAD_START, thread, (uint64_t)entry, ENTRY_SP(at + STACK_SIZE), arg, 0) == 0);
  return thread;
}

// Mode 7: calls to a server thread, and the flow user space computes for
// the kernel's trace check. Channel basics, handle transfer and peer
// closing moved to the channel suite (user/test/swift/ChannelSuite.swift)
// when V1 cut events and eventpairs (D23).
static int64_t ipc(const startup_t *s) {
  uint32_t actual[2] = {0, 0}, handles[4];
  char buffer[64];
  // Calls to a server thread; the client on a deadline profile lends it.
  uint32_t client = 0, served = 0;
  CHECK(131, sys(CROI_SYS_CHANNEL_CREATE, 0, (uint64_t)&client, (uint64_t)&served, 0, 0) == 0);
  uint32_t server_thread = start_thread(s, server, served);
  int donating = sys(CROI_SYS_TEST, 1, 0, 0, 0, 0) == 0;
  CHECK(132, donating && sys(CROI_SYS_TEST, 0, 0, 0, 0, 0) == 1);
  uint32_t request[2] = {0, 41}, reply[4] = {0, 0, 0, 0};
  croi_channel_call_args_t args = {(uint64_t)request, 0, (uint64_t)reply, 0, sizeof request, 0, sizeof reply, 0};
  uint32_t got_bytes = 0, got_handles = 0;
  for (int i = 0; i < 3; i++) {
    request[1] = 41 + (uint32_t)i;
    CHECK(133, sys6(CROI_SYS_CHANNEL_CALL, client, 0, now_ns() + 2000000000ull, (uint64_t)&args, (uint64_t)&got_bytes,
                    (uint64_t)&got_handles) == 0 && got_bytes == 12 && reply[1] == 42 + (uint32_t)i &&
                   (reply[0] & 0x80000000u));
    CHECK(134, reply[2] == 1);  // the server ran on our deadline
  }
  uint32_t last_txid = reply[0];
  CHECK(135, sys(CROI_SYS_TEST, 2, 0, 0, 0, 0) == 0);
  CHECK(136, sys6(CROI_SYS_CHANNEL_CALL, client, 0, now_ns() + 2000000000ull, (uint64_t)&args, (uint64_t)&got_bytes,
                  (uint64_t)&got_handles) == 0 && reply[2] == 0);  // fair caller: nothing lent
  // A call that times out; its reply then arrives as an ordinary message.
  CHECK(137, sys6(CROI_SYS_CHANNEL_CALL, client, 0, now_ns(), (uint64_t)&args, (uint64_t)&got_bytes,
                  (uint64_t)&got_handles) == ERR_TIMED_OUT);
  CHECK(138, (wait_for(client, CROI_SIGNAL_READABLE, 1000000000) & CROI_SIGNAL_READABLE) &&
                 chan_read(client, buffer, handles, sizeof buffer, 4, actual) == 0 && actual[0] == 12);
  uint32_t quit[2] = {0, 0x74697571};
  CHECK(139, chan_write(client, quit, sizeof quit, 0, 0) == 0);
  CHECK(144, wait_for(server_thread, CROI_SIGNAL_TASK_TERMINATED, 2000000000) & CROI_SIGNAL_TASK_TERMINATED);
  croi_info_handle_basic_t ic = {};
  sys(CROI_SYS_OBJECT_GET_INFO, client, CROI_INFO_HANDLE_BASIC, (uint64_t)&ic, sizeof ic, 0);
  uint64_t channel_id = ic.koid < ic.related_koid ? ic.koid : ic.related_koid;
  croi_handle_close(client);
  croi_handle_close(served);
  croi_handle_close(server_thread);

  // A call whose peer closes while it waits.
  uint32_t x = 0, y = 0;
  CHECK(145, sys(CROI_SYS_CHANNEL_CREATE, 0, (uint64_t)&x, (uint64_t)&y, 0, 0) == 0);
  uint64_t slot[2] = {x, 1};
  uint32_t caller = start_thread(s, lonely_caller, (uint64_t)slot);
  sleep_until(now_ns() + 3000000);
  croi_handle_close(y);
  CHECK(146, (wait_for(caller, CROI_SIGNAL_TASK_TERMINATED, 2000000000) & CROI_SIGNAL_TASK_TERMINATED) &&
                 (int64_t)slot[1] == ERR_PEER_CLOSED);
  croi_handle_close(caller);
  croi_handle_close(x);

  sys(CROI_SYS_TEST, CROI_TEST_REPORT, croi_flow_id(channel_id, last_txid), 0, 0, 0);
  return 0x600D;
}

// Mode 8: timers (K7c), as a process. Futexes moved to the futex suite
// (user/test/swift/FutexSuite.swift) when V1 cut requeue,
// wake_single_owner and get_owner (D22).
static uint64_t koid_of(uint32_t handle) {
  croi_info_handle_basic_t info = {};
  sys(CROI_SYS_OBJECT_GET_INFO, handle, CROI_INFO_HANDLE_BASIC, (uint64_t)&info, sizeof info, 0);
  return info.koid;
}

static void join(uint32_t thread) {
  wait_for(thread, CROI_SIGNAL_TASK_TERMINATED, 3000000000ull);
  croi_handle_close(thread);
}

// Mode 9: exceptions and job policy (K7d), as a process.
#define ERR_ALREADY_BOUND CROI_ERR_ALREADY_BOUND
#define ERR_UNAVAILABLE CROI_ERR_UNAVAILABLE
#define ERR_ALREADY_EXISTS CROI_ERR_ALREADY_EXISTS

// Takes one exception from `channel`: checks its type and process, and
// either passes it on (state < 0: TRY_NEXT), or sets `state` (moving the
// thread to recovered(value) when HANDLED).
static void handle_exception(uint32_t channel, uint32_t process, uint32_t type, int state, uint64_t value) {
  croi_exception_info_t info = {};
  uint32_t exception = 0, actual[2] = {0, 0};
  CHECK(185, wait_for(channel, CROI_SIGNAL_READABLE, 5000000000ull) & CROI_SIGNAL_READABLE);
  CHECK(186, chan_read(channel, &info, &exception, sizeof info, 1, actual) == 0 && actual[0] == sizeof info &&
                 actual[1] == 1);
  CHECK(187, info.type == type && info.pid == koid_of(process));
  if (state < 0) {
    croi_handle_close(exception);
    return;
  }
  if (state == CROI_EXCEPTION_STATE_HANDLED) {
    uint32_t thread = 0;
    croi_thread_state_general_regs_t regs;
    CHECK(188, sys(CROI_SYS_EXCEPTION_GET_THREAD, exception, (uint64_t)&thread, 0, 0, 0) == 0 &&
                   sys(CROI_SYS_THREAD_READ_STATE, thread, CROI_THREAD_STATE_GENERAL_REGS, (uint64_t)&regs, sizeof regs, 0) == 0);
#if defined(__x86_64__)
    regs.rip = (uint64_t)recovered;
    regs.rdi = value;
    regs.rsp = (regs.rsp & ~15ull) - 8;
#elif defined(__aarch64__)
    regs.pc = (uint64_t)recovered;
    regs.r[0] = value;
    regs.sp &= ~15ull;
#elif defined(__riscv)
    regs.pc = (uint64_t)recovered;
    regs.x[9] = value;  // a0
    regs.x[1] &= ~15ull;  // sp
#endif
    CHECK(189, sys(CROI_SYS_THREAD_WRITE_STATE, thread, CROI_THREAD_STATE_GENERAL_REGS, (uint64_t)&regs, sizeof regs, 0) == 0);
    croi_handle_close(thread);
  }
  uint32_t value32 = (uint32_t)state;
  CHECK(184, sys(CROI_SYS_OBJECT_SET_PROPERTY, exception, CROI_PROP_EXCEPTION_STATE, (uint64_t)&value32, 4, 0) == 0);
  croi_handle_close(exception);
}

static uint32_t exception_channel(uint32_t task) {
  uint32_t channel = 0;
  CHECK(183, sys(CROI_SYS_TASK_CREATE_EXCEPTION_CHANNEL, task, 0, (uint64_t)&channel, 0, 0) == 0);
  return channel;
}

static int64_t finished(uint32_t process) {
  CHECK(182, wait_for(process, CROI_SIGNAL_TASK_TERMINATED, 5000000000ull) & CROI_SIGNAL_TASK_TERMINATED);
  int64_t code = return_code(process);
  croi_handle_close(process);
  return code;
}

// User TLS registers survive switches: two threads, each with its own
// value (amd64 FS base via object_set_property; arm64 TPIDR_EL0 and rv64
// tp written directly), checked across sleeps.
typedef struct {
  uint32_t self;
  volatile uint32_t ok;
  uint64_t value;
} tls_worker_t;

static uint64_t tls_read(void) {
  uint64_t v;
#if defined(__x86_64__)
  __asm__ volatile("mov %%fs:0, %0" : "=r"(v));  // FS points at the value
#elif defined(__aarch64__)
  __asm__ volatile("mrs %0, tpidr_el0" : "=r"(v));
#else
  __asm__ volatile("mv %0, tp" : "=r"(v));
#endif
  return v;
}

static void tls_worker(uint64_t arg) {
  tls_worker_t *w = (tls_worker_t *)arg;
  int good = 1;
#if defined(__x86_64__)
  uint64_t base = (uint64_t)&w->value, got = 0;
  good = sys(CROI_SYS_OBJECT_SET_PROPERTY, w->self, CROI_PROP_REGISTER_FS, (uint64_t)&base, 8, 0) == 0 &&
         sys(CROI_SYS_OBJECT_GET_PROPERTY, w->self, CROI_PROP_REGISTER_FS, (uint64_t)&got, 8, 0) == 0 &&
         got == base;
#elif defined(__aarch64__)
  __asm__ volatile("msr tpidr_el0, %0" ::"r"(w->value));
#else
  __asm__ volatile("mv tp, %0" ::"r"(w->value));
#endif
  for (int i = 0; i < 20 && good; i++) {
    sleep_until(now_ns() + 200000);
    good = tls_read() == w->value;
  }
  w->ok = good ? 1 : 2;
  sys(CROI_SYS_THREAD_EXIT, 0, 0, 0, 0, 0);
}

static void tls(const startup_t *s) {
  tls_worker_t workers[2] = {{0, 0, 0x1111222233334444ull}, {0, 0, 0x5555666677778888ull}};
  for (int i = 0; i < 2; i++) {
    uint64_t at = 0;
    CHECK(31, map_stack(s, &at) == 0);
    CHECK(32, sys6(CROI_SYS_THREAD_CREATE, s->process, (uint64_t)"tls", 3, 0, (uint64_t)&workers[i].self, 0) == 0 &&
                  sys(CROI_SYS_THREAD_START, workers[i].self, (uint64_t)tls_worker, ENTRY_SP(at + STACK_SIZE),
                      (uint64_t)&workers[i], 0) == 0);
  }
  uint64_t base = 0x10000;
#if defined(__x86_64__)
  // Only the calling thread's own; canonical addresses only.
  CHECK(33, sys(CROI_SYS_OBJECT_SET_PROPERTY, workers[0].self, CROI_PROP_REGISTER_FS, (uint64_t)&base, 8, 0) ==
                ERR_ACCESS_DENIED);
#else
  CHECK(33, sys(CROI_SYS_OBJECT_SET_PROPERTY, workers[0].self, CROI_PROP_REGISTER_FS, (uint64_t)&base, 8, 0) ==
                ERR_NOT_SUPPORTED);
#endif
  for (int i = 0; i < 2; i++) {
    CHECK(34, wait_for(workers[i].self, CROI_SIGNAL_TASK_TERMINATED, 5000000000ull) & CROI_SIGNAL_TASK_TERMINATED);
    CHECK(35, workers[i].ok == 1);
    croi_handle_close(workers[i].self);
  }
}

// A detached thread's end: unmap its own stack, close its own handle and
// exit in one call (Zircon's vmar_unmap_handle_close_thread_exit).
typedef struct {
  uint32_t vmar, self;
  uint64_t stack;
} unmap_exit_t;

static void unmap_exit_worker(uint64_t arg) {
  const unmap_exit_t *u = (const unmap_exit_t *)arg;
  sys(CROI_SYS_VMAR_UNMAP_HANDLE_CLOSE_THREAD_EXIT, u->vmar, u->stack, STACK_SIZE, u->self, 0);
  for (;;) {}  // not reached: the stack is gone
}

static void unmap_exit(const startup_t *s) {
  // Errors are vmar_unmap's, and the caller carries on.
  CHECK(36, sys(CROI_SYS_VMAR_UNMAP_HANDLE_CLOSE_THREAD_EXIT, 0x7FFFFFF0u, 0, 0, 0, 0) == ERR_BAD_HANDLE);
  unmap_exit_t u = {s->vmar, 0, 0};
  uint32_t watch = 0;
  CHECK(37, map_stack(s, &u.stack) == 0);
  CHECK(38, sys6(CROI_SYS_THREAD_CREATE, s->process, (uint64_t)"ux", 2, 0, (uint64_t)&u.self, 0) == 0 &&
                croi_handle_duplicate(u.self, RIGHT_SAME, &watch, 0) == 0 &&
                sys(CROI_SYS_THREAD_START, u.self, (uint64_t)unmap_exit_worker, ENTRY_SP(u.stack + STACK_SIZE),
                    (uint64_t)&u, 0) == 0);
  CHECK(39, (wait_for(watch, CROI_SIGNAL_TASK_TERMINATED, 5000000000ull) & CROI_SIGNAL_TASK_TERMINATED) &&
                croi_handle_close(u.self) == ERR_BAD_HANDLE &&
                croi_vmar_protect(s->vmar, CROI_VM_PERM_READ, u.stack, STACK_SIZE) != 0);
  croi_handle_close(watch);
}

static int64_t exceptions(const startup_t *s) {
  tls(s);
  unmap_exit(s);
  uint32_t thread = 0, channel = 0, other = 0;

  // A process's handler moves the faulting thread on.
  uint32_t process = make_child(s, s->job, &thread);
  channel = exception_channel(process);
  CHECK(190, sys(CROI_SYS_TASK_CREATE_EXCEPTION_CHANNEL, process, 0, (uint64_t)&other, 0, 0) == ERR_ALREADY_BOUND);
  start_child(process, thread, 5);
  handle_exception(channel, process, CROI_EXCP_FATAL_PAGE_FAULT, CROI_EXCEPTION_STATE_HANDLED, 77);
  CHECK(191, finished(process) == 78);
  croi_handle_close(channel);

  // Order: the process's channel passes it on, the job's takes it.
  uint32_t job = 0;
  CHECK(192, sys(CROI_SYS_JOB_CREATE, s->job, 0, (uint64_t)&job, 0, 0) == 0);
  uint32_t job_channel = exception_channel(job);
  process = make_child(s, job, &thread);
  channel = exception_channel(process);
  start_child(process, thread, 5);
  handle_exception(channel, process, CROI_EXCP_FATAL_PAGE_FAULT, -1, 0);
  handle_exception(job_channel, process, CROI_EXCP_FATAL_PAGE_FAULT, CROI_EXCEPTION_STATE_HANDLED, 80);
  CHECK(193, finished(process) == 81);
  croi_handle_close(channel);

  // A breakpoint; then THREAD_EXIT (its only thread: the process ends, 0).
  process = make_child(s, job, &thread);
  channel = exception_channel(process);
  start_child(process, thread, 7);
  handle_exception(channel, process, CROI_EXCP_SW_BREAKPOINT, CROI_EXCEPTION_STATE_HANDLED, 90);
  CHECK(194, finished(process) == 91);
  croi_handle_close(channel);
  process = make_child(s, job, &thread);
  channel = exception_channel(process);
  start_child(process, thread, 5);
  handle_exception(channel, process, CROI_EXCP_FATAL_PAGE_FAULT, -1, 0);  // process: next
  handle_exception(job_channel, process, CROI_EXCP_FATAL_PAGE_FAULT, CROI_EXCEPTION_STATE_THREAD_EXIT, 0);
  CHECK(195, finished(process) == 0);
  croi_handle_close(channel);
  croi_handle_close(job_channel);

  // No handler listening (its channel closed): the exception kills.
  process = make_child(s, job, &thread);
  channel = exception_channel(process);
  croi_handle_close(channel);
  start_child(process, thread, 5);
  CHECK(196, finished(process) == CROI_TASK_RETCODE_EXCEPTION_KILL);
  croi_handle_close(job);

  // Job policy: channels denied, a bad handle kills; inherited by a child
  // job; fixed once the job has children; ABSOLUTE conflicts refused.
  uint32_t strict = 0, inner = 0;
  CHECK(197, sys(CROI_SYS_JOB_CREATE, s->job, 0, (uint64_t)&strict, 0, 0) == 0);
  croi_policy_basic_t policy[2] = {{CROI_POL_NEW_CHANNEL, CROI_POL_ACTION_DENY},
                                   {CROI_POL_BAD_HANDLE, CROI_POL_ACTION_KILL}};
  CHECK(198, sys(CROI_SYS_JOB_SET_POLICY, strict, CROI_JOB_POL_ABSOLUTE, 0, (uint64_t)policy, 2) == 0);
  croi_policy_basic_t conflict = {CROI_POL_NEW_CHANNEL, CROI_POL_ACTION_KILL};
  CHECK(199, sys(CROI_SYS_JOB_SET_POLICY, strict, CROI_JOB_POL_ABSOLUTE, 0, (uint64_t)&conflict, 1) == ERR_ALREADY_EXISTS &&
                 sys(CROI_SYS_JOB_SET_POLICY, strict, CROI_JOB_POL_RELATIVE, 0, (uint64_t)&conflict, 1) == 0);
  CHECK(200, sys(CROI_SYS_JOB_CREATE, strict, 0, (uint64_t)&inner, 0, 0) == 0);
  CHECK(201, sys(CROI_SYS_JOB_SET_POLICY, strict, CROI_JOB_POL_RELATIVE, 0, (uint64_t)policy, 2) == ERR_BAD_STATE);
  process = spawn_child(s, strict, 6);
  CHECK(202, finished(process) == CROI_TASK_RETCODE_POLICY_KILL);
  process = spawn_child(s, inner, 6);
  CHECK(203, finished(process) == CROI_TASK_RETCODE_POLICY_KILL);
  croi_handle_close(inner);
  croi_handle_close(strict);

  // DENY_EXCEPTION: a POLICY_ERROR exception, then the call is denied.
  uint32_t watched = 0;
  CHECK(204, sys(CROI_SYS_JOB_CREATE, s->job, 0, (uint64_t)&watched, 0, 0) == 0);
  croi_policy_basic_t ports = {CROI_POL_NEW_PORT, CROI_POL_ACTION_DENY_EXCEPTION};
  CHECK(205, sys(CROI_SYS_JOB_SET_POLICY, watched, CROI_JOB_POL_ABSOLUTE, 0, (uint64_t)&ports, 1) == 0);
  job_channel = exception_channel(watched);
  process = spawn_child(s, watched, 8);
  uint32_t resume = CROI_EXCEPTION_STATE_HANDLED;
  {
    croi_exception_info_t info = {};
    uint32_t exception = 0, actual[2] = {0, 0};
    CHECK(206, (wait_for(job_channel, CROI_SIGNAL_READABLE, 5000000000ull) & CROI_SIGNAL_READABLE) &&
                   chan_read(job_channel, &info, &exception, sizeof info, 1, actual) == 0 &&
                   info.type == CROI_EXCP_POLICY_ERROR);
    sys(CROI_SYS_OBJECT_SET_PROPERTY, exception, CROI_PROP_EXCEPTION_STATE, (uint64_t)&resume, 4, 0);
    croi_handle_close(exception);
  }
  CHECK(207, finished(process) == 60);
  croi_handle_close(job_channel);
  croi_handle_close(watched);
  return 0x600D;
}

#define ERR_NOT_FOUND CROI_ERR_NOT_FOUND
#define ERR_WRONG_TYPE CROI_ERR_WRONG_TYPE
#define PAGE 4096ull

// V1 cut vmo_read and vmo_write (D37): bytes go in and out through a
// mapping of the pages they span. 0, or the mapping's status; a fault
// (a pager's failure) is the process's exception, as in any reader.
static int64_t vmo_copy(uint32_t vmo, void *buffer, uint64_t offset, uint64_t length, int write) {
  uint32_t vmar = ((const startup_t *)STARTUP_AT)->vmar;
  uint64_t first = offset & ~(PAGE - 1), size = ((offset + length + PAGE - 1) & ~(PAGE - 1)) - first, at = 0;
  uint64_t permissions = CROI_VM_PERM_READ | (write ? CROI_VM_PERM_WRITE : 0);
  int64_t status = croi_vmar_map(vmar, permissions, 0, vmo, first, size, &at);
  if (status != 0) return status;
  volatile uint8_t *mapped = (volatile uint8_t *)(at + offset - first);
  uint8_t *bytes = buffer;
  for (uint64_t i = 0; i < length; i++) {
    if (write)
      mapped[i] = bytes[i];
    else
      bytes[i] = mapped[i];
  }
  croi_vmar_unmap(vmar, at, size);
  return 0;
}

static int64_t vmo_get(uint32_t vmo, void *buffer, uint64_t offset, uint64_t length) {
  return vmo_copy(vmo, buffer, offset, length, 0);
}

static int64_t vmo_set(uint32_t vmo, const void *buffer, uint64_t offset, uint64_t length) {
  return vmo_copy(vmo, (void *)buffer, offset, length, 1);
}

static int64_t resource_create(uint32_t parent, uint32_t options, uint64_t base, uint64_t size, uint32_t *out) {
  return sys6(CROI_SYS_RESOURCE_CREATE, parent | (uint64_t)options << 32, base, size, (uint64_t)"drv", 3,
              (uint64_t)out);
}

// Mode 10 (K9a, K9b) moved to the drivers suite (user/test/swift/DriverSuite.swift),
// whose machine addresses come from the boot data and its environment.

// Mode 11 (K9c) moved to the interrupts suite (user/test/swift/InterruptSuite.swift)
// when V1 cut interrupt_wait, interrupt_destroy and virtual interrupts (D29).
static int64_t port_next(uint32_t port, uint64_t ns, croi_port_packet_t *packet) {
  return croi_port_wait(port, ns == 0 ? 0 : now_ns() + ns, packet, 0);
}

static void join_checked(uint32_t thread) {
  CHECK(251, wait_for(thread, CROI_SIGNAL_TASK_TERMINATED, 5000000000ull) & CROI_SIGNAL_TASK_TERMINATED);
  croi_handle_close(thread);
}

// PCI config space for the IOMMU test (mode 18): bus 0's function-0
// devices through segment 0's ECAM.
#define ECAM 0xE0000000ull  // q35's
// A physical VMO over [base, base + size) under the root resource, and a
// read/write uncached mapping of it.
static uint32_t physical_vmo(const startup_t *s, uint64_t base, uint64_t size, volatile uint8_t **at) {
  uint32_t vmo = 0;
  uint64_t address = 0;
  CHECK(280, sys(CROI_SYS_VMO_CREATE_PHYSICAL, s->resource, base, size, (uint64_t)&vmo, 0) == 0 &&
                 croi_vmar_map(s->vmar, CROI_VM_PERM_READ | CROI_VM_PERM_WRITE, 0, vmo,
                      0, size, &address) == 0);
  *at = (volatile uint8_t *)address;
  return vmo;
}

static uint32_t cfg32(volatile uint8_t *cfg, uint32_t offset) { return *(volatile uint32_t *)(cfg + offset); }
static void cfg32_write(volatile uint8_t *cfg, uint32_t offset, uint32_t value) {
  *(volatile uint32_t *)(cfg + offset) = value;
}

// The offset of capability `id` in a function's config space, or 0.
static uint32_t capability(volatile uint8_t *cfg, uint8_t id) {
  if (!(cfg[6] & 0x10)) return 0;
  for (uint32_t at = cfg[0x34] & 0xFC, n = 0; at != 0 && n < 48; at = cfg[at + 1] & 0xFC, n++) {
    if (cfg[at] == id) return at;
  }
  return 0;
}

// A memory BAR's address (32 or 64-bit).
static uint64_t bar(volatile uint8_t *cfg, uint32_t index) {
  uint32_t low = cfg32(cfg, 0x10 + 4 * index);
  uint64_t address = low & ~0xFull;
  if (((low >> 1) & 3) == 2) address |= (uint64_t)cfg32(cfg, 0x14 + 4 * index) << 32;
  return address;
}

// Bus 0's function-0 device with this ID and capability, or 0.
static uint32_t find_device(volatile uint8_t *bus, uint32_t vendor_mask, uint32_t id, uint8_t cap, uint32_t *at) {
  for (uint32_t device = 0; device < 32; device++) {
    volatile uint8_t *cfg = bus + (device << 15);
    if ((cfg32(cfg, 0) & vendor_mask) == id && (*at = capability(cfg, cap)) != 0) return device << 15;
  }
  return 0;
}

// Mode 12 (K9e): DMA through the stub IOMMU. BTIs, pinning (addresses,
// options, refusals), pinned pages held against decommit and cache policy
// changes, quarantine, contiguous VMOs and croi's BTI properties.
#define ERR_BAD_HANDLE CROI_ERR_BAD_HANDLE
#define ERR_ACCESS_DENIED_ CROI_ERR_ACCESS_DENIED
#define ERR_NO_MEMORY CROI_ERR_NO_MEMORY
static int64_t bti_pin(uint32_t bti, uint32_t options, uint32_t vmo, uint64_t count, uint64_t offset, uint64_t size,
                       uint64_t *addrs, uint32_t *pmt) {
  return sys6(CROI_SYS_BTI_PIN, bti | (uint64_t)options << 32, vmo | count << 32, offset, size, (uint64_t)addrs,
              (uint64_t)pmt);
}

static croi_info_bti_t bti_info(uint32_t bti) {
  croi_info_bti_t info = {};
  CHECK(300, sys(CROI_SYS_OBJECT_GET_INFO, bti, CROI_INFO_BTI, (uint64_t)&info, sizeof info, 0) == 0);
  return info;
}

// Whether a debuglog record holds `text`: the ring (D38), read through a
// read-only mapping from the oldest record still there.
static int log_has(const startup_t *s, const char *text) {
  uint64_t size = croi_ring_size(CROI_LOG_RECORD_MAX, CROI_LOG_RING_SLOTS);
  uint64_t mapped = (size + 4095) & ~4095ull, base = 0;
  croi_ring_t ring;
  CHECK(301, croi_vmar_map(s->vmar, CROI_VM_PERM_READ, 0, s->debuglog, 0, mapped, &base) == 0 &&
                 croi_ring_attach(&ring, (void *)base, size, false, CROI_LOG_RECORD_MAX, CROI_LOG_RING_FORMAT,
                                  CROI_RING_OVERWRITE));
  uint8_t record[CROI_LOG_RECORD_MAX];
  uint64_t dropped = 0;
  int found = 0;
  while (!found && croi_ring_read(&ring, record, &dropped)) {
    const croi_log_record_t *header = (const croi_log_record_t *)record;
    const char *data = (const char *)(record + sizeof *header);
    for (int i = 0; !found && i + 1 <= header->datalen; i++) {
      int j = 0;
      while (text[j] && i + j < header->datalen && data[i + j] == text[j]) j++;
      found = text[j] == 0;
    }
  }
  croi_vmar_unmap(s->vmar, base, mapped);
  return found;
}

static int64_t dma(const startup_t *s) {
  uint32_t iommu = 0, bti = 0, tracing = 0, vmo = 0, readonly = 0, pmt = 0, dup = 0;
  uint8_t desc = 0;
  CHECK(302, resource_create(s->resource, CROI_RSRC_KIND_SYSTEM, CROI_RSRC_SYSTEM_TRACING_BASE, 1, &tracing) == 0 &&
                 sys(CROI_SYS_IOMMU_CREATE, tracing, CROI_IOMMU_TYPE_STUB, (uint64_t)&desc, 1, (uint64_t)&iommu) ==
                     ERR_OUT_OF_RANGE &&
                 sys(CROI_SYS_IOMMU_CREATE, s->resource, CROI_IOMMU_TYPE_INTEL, (uint64_t)&desc, 1, (uint64_t)&iommu) ==
#if defined(__x86_64__)
                     ERR_INVALID_ARGS &&  // shorter than zx_iommu_desc_intel_t
#else
                     ERR_NOT_SUPPORTED &&
#endif
                 sys(CROI_SYS_IOMMU_CREATE, s->resource, 9, (uint64_t)&desc, 1, (uint64_t)&iommu) == ERR_INVALID_ARGS &&
                 sys(CROI_SYS_IOMMU_CREATE, s->resource, CROI_IOMMU_TYPE_STUB, 0, 0, (uint64_t)&iommu) ==
                     ERR_INVALID_ARGS &&
                 sys(CROI_SYS_IOMMU_CREATE, s->resource, CROI_IOMMU_TYPE_STUB, (uint64_t)&desc, 1, (uint64_t)&iommu) ==
                     0);
  croi_handle_close(tracing);
  CHECK(303, sys(CROI_SYS_BTI_CREATE, iommu, 1, 0x1234, (uint64_t)&bti, 0) == ERR_INVALID_ARGS &&
                 sys(CROI_SYS_BTI_CREATE, iommu, 0, 0x1234, (uint64_t)&bti, 0) == 0);
  croi_info_bti_t info = bti_info(bti);
  CHECK(304, info.minimum_contiguity == PAGE && info.pmo_count == 0 && info.quarantine_count == 0);

  // Per page: addresses page aligned; the pages held against decommit and
  // cache policy changes; ZERO still works (in place).
  uint64_t addrs[4] = {0, 0, 0, 0};
  uint32_t rw = CROI_BTI_PERM_READ | CROI_BTI_PERM_WRITE;
  CHECK(305, sys(CROI_SYS_VMO_CREATE, 4 * PAGE, 0, (uint64_t)&vmo, 0, 0) == 0 &&
                 bti_pin(bti, rw, vmo, 3, 0, 4 * PAGE, addrs, &pmt) == ERR_INVALID_ARGS &&
                 bti_pin(bti, rw, vmo, 4, 1, 4 * PAGE, addrs, &pmt) == ERR_INVALID_ARGS &&
                 bti_pin(bti, rw | CROI_BTI_CONTIGUOUS, vmo, 1, 0, 4 * PAGE, addrs, &pmt) == ERR_INVALID_ARGS &&
                 bti_pin(bti, rw | CROI_BTI_CONTIGUOUS | CROI_BTI_COMPRESS, vmo, 4, 0, 4 * PAGE, addrs, &pmt) ==
                     ERR_INVALID_ARGS &&
                 bti_pin(bti, 1u << 7, vmo, 4, 0, 4 * PAGE, addrs, &pmt) == ERR_INVALID_ARGS);
  CHECK(306, croi_handle_duplicate(vmo, 1u << 2 | 1u << 5 | 1u << 1, &readonly, 0) == 0 &&
                 bti_pin(bti, rw, readonly, 4, 0, 4 * PAGE, addrs, &pmt) == ERR_ACCESS_DENIED_ &&
                 bti_pin(bti, CROI_BTI_PERM_READ, readonly, 4, 0, 4 * PAGE, addrs, &pmt) == 0 &&
                 sys(CROI_SYS_PMT_UNPIN, pmt, 0, 0, 0, 0) == 0);
  croi_handle_close(readonly);
  uint8_t bytes[16];
  for (int i = 0; i < 16; i++) bytes[i] = 0x5A;
  CHECK(307, bti_pin(bti, rw, vmo, 4, 0, 4 * PAGE, addrs, &pmt) == 0 && addrs[0] != 0 && addrs[0] % PAGE == 0 &&
                 addrs[3] % PAGE == 0 && bti_info(bti).pmo_count == 1 &&
                 sys(CROI_SYS_VMO_OP_RANGE, vmo, CROI_VMO_OP_DECOMMIT, 0, PAGE, 0) == ERR_BAD_STATE &&
                 sys(CROI_SYS_VMO_SET_CACHE_POLICY, vmo, CROI_CACHE_POLICY_UNCACHED, 0, 0, 0) == ERR_BAD_STATE &&
                 vmo_set(vmo, bytes, PAGE, 16) == 0 &&
                 sys(CROI_SYS_VMO_OP_RANGE, vmo, CROI_VMO_OP_ZERO, 0, 4 * PAGE, 0) == 0 &&
                 vmo_get(vmo, bytes, PAGE, 16) == 0 && bytes[0] == 0 && bytes[15] == 0);
  // The PMT can't be duplicated; unpin consumes its handle and frees the pages.
  CHECK(308, croi_handle_duplicate(pmt, 1u << 31, &dup, 0) == ERR_ACCESS_DENIED_ &&
                 sys(CROI_SYS_PMT_UNPIN, pmt, 0, 0, 0, 0) == 0 &&
                 croi_handle_close(pmt) == ERR_BAD_HANDLE && bti_info(bti).pmo_count == 0 &&
                 sys(CROI_SYS_VMO_OP_RANGE, vmo, CROI_VMO_OP_DECOMMIT, 0, PAGE, 0) == 0);
  // Closed without unpinning: quarantined until released.
  CHECK(309, bti_pin(bti, rw, vmo, 1, PAGE, PAGE, addrs, &pmt) == 0 &&
                 croi_handle_close(pmt) == 0 && bti_info(bti).quarantine_count == 1 &&
                 bti_info(bti).pmo_count == 0 &&
                 sys(CROI_SYS_VMO_OP_RANGE, vmo, CROI_VMO_OP_DECOMMIT, PAGE, PAGE, 0) == ERR_BAD_STATE &&
                 sys(CROI_SYS_BTI_RELEASE_QUARANTINE, bti, 0, 0, 0, 0) == 0 && bti_info(bti).quarantine_count == 0 &&
                 sys(CROI_SYS_VMO_OP_RANGE, vmo, CROI_VMO_OP_DECOMMIT, PAGE, PAGE, 0) == 0);

  // Contiguous VMOs: one address with CONTIGUOUS, consecutive pages without,
  // aligned as asked.
  uint32_t contig = 0;
  CHECK(310, sys(CROI_SYS_VMO_CREATE_CONTIGUOUS, bti, 0, 0, (uint64_t)&contig, 0) == ERR_INVALID_ARGS &&
                 sys(CROI_SYS_VMO_CREATE_CONTIGUOUS, bti, PAGE + 1, 0, (uint64_t)&contig, 0) == ERR_INVALID_ARGS &&
                 sys(CROI_SYS_VMO_CREATE_CONTIGUOUS, bti, PAGE, 11, (uint64_t)&contig, 0) == ERR_INVALID_ARGS &&
                 sys(CROI_SYS_VMO_CREATE_CONTIGUOUS, bti, 3 * PAGE, 16, (uint64_t)&contig, 0) == 0 &&
                 bti_pin(bti, rw | CROI_BTI_CONTIGUOUS, contig, 1, 0, 3 * PAGE, addrs, &pmt) == 0 &&
                 addrs[0] % 0x10000 == 0 && sys(CROI_SYS_PMT_UNPIN, pmt, 0, 0, 0, 0) == 0);
  uint64_t base = addrs[0];
  CHECK(311, bti_pin(bti, rw, contig, 3, 0, 3 * PAGE, addrs, &pmt) == 0 && addrs[0] == base &&
                 addrs[1] == base + PAGE && addrs[2] == base + 2 * PAGE && sys(CROI_SYS_PMT_UNPIN, pmt, 0, 0, 0, 0) == 0);

  // Properties: defaults; only narrowing. The window is exactly the
  // contiguous VMO's pages, so any other memory is outside it.
  croi_bti_properties_t p = {};
  CHECK(312, sys(CROI_SYS_OBJECT_GET_INFO, bti, CROI_INFO_BTI_PROPERTIES, (uint64_t)&p, sizeof p, 0) == 0 &&
                 p.address_bits == 64 && p.memory_type == CROI_BTI_MEMORY_COHERENT && p.window_size == 0);
  uint32_t other = 0, inside = 0;
  CHECK(313, sys(CROI_SYS_VMO_CREATE_CONTIGUOUS, bti, PAGE, 0, (uint64_t)&other, 0) == 0);
  croi_bti_properties_t narrow = {.address_bits = 40, .memory_type = CROI_BTI_MEMORY_COHERENT,
                                  .window_base = base, .window_size = 3 * PAGE};
  croi_bti_properties_t wide = narrow;
  wide.address_bits = 48;
  CHECK(314, sys(CROI_SYS_BTI_SET_PROPERTIES, bti, (uint64_t)&narrow, 0, 0, 0) == 0 &&
                 sys(CROI_SYS_BTI_SET_PROPERTIES, bti, (uint64_t)&wide, 0, 0, 0) == ERR_ACCESS_DENIED_ &&
                 (wide = narrow, wide.window_size = 4 * PAGE,
                  sys(CROI_SYS_BTI_SET_PROPERTIES, bti, (uint64_t)&wide, 0, 0, 0) == ERR_ACCESS_DENIED_) &&
                 (wide = narrow, wide.address_bits = 8,
                  sys(CROI_SYS_BTI_SET_PROPERTIES, bti, (uint64_t)&wide, 0, 0, 0) == ERR_INVALID_ARGS));
  // Inside pins; outside (another contiguous VMO, an anonymous page) doesn't.
  CHECK(315, bti_pin(bti, rw, contig, 3, 0, 3 * PAGE, addrs, &pmt) == 0 && sys(CROI_SYS_PMT_UNPIN, pmt, 0, 0, 0, 0) == 0 &&
                 bti_pin(bti, rw, other, 1, 0, PAGE, addrs, &pmt) == ERR_OUT_OF_RANGE &&
                 bti_pin(bti, rw, vmo, 1, 0, PAGE, addrs, &pmt) == ERR_OUT_OF_RANGE && bti_info(bti).pmo_count == 0);
  // Contiguous allocations land inside: the window's pages, freed, are
  // the only place left.
  CHECK(316, croi_handle_close(contig) == 0 &&
                 sys(CROI_SYS_VMO_CREATE_CONTIGUOUS, bti, 2 * PAGE, 0, (uint64_t)&inside, 0) == 0 &&
                 bti_pin(bti, rw | CROI_BTI_CONTIGUOUS, inside, 1, 0, 2 * PAGE, addrs, &pmt) == 0 && addrs[0] >= base &&
                 addrs[0] + 2 * PAGE <= base + 3 * PAGE);
  // Memory type: fixed while something is pinned; non-coherent memory is
  // uncached.
  croi_bti_properties_t noncoherent = narrow;
  croi_info_vmo_t inside_info;
  noncoherent.memory_type = CROI_BTI_MEMORY_NONCOHERENT;
  CHECK(317, sys(CROI_SYS_BTI_SET_PROPERTIES, bti, (uint64_t)&noncoherent, 0, 0, 0) == ERR_BAD_STATE &&
                 sys(CROI_SYS_PMT_UNPIN, pmt, 0, 0, 0, 0) == 0 && croi_handle_close(inside) == 0 &&
                 sys(CROI_SYS_BTI_SET_PROPERTIES, bti, (uint64_t)&noncoherent, 0, 0, 0) == 0 &&
                 sys(CROI_SYS_VMO_CREATE_CONTIGUOUS, bti, PAGE, 0, (uint64_t)&inside, 0) == 0 &&
                 sys6(CROI_SYS_OBJECT_GET_INFO, inside, CROI_INFO_VMO, (uint64_t)&inside_info, sizeof inside_info, 0, 0) ==
                     0 &&
                 inside_info.cache_policy == CROI_CACHE_POLICY_UNCACHED);
  croi_handle_close(inside);
  croi_handle_close(other);
  // Width: 12 bits reach no RAM, so nothing pins and nothing allocates.
  uint32_t narrow_bti = 0;
  croi_bti_properties_t tiny = {.address_bits = 12, .memory_type = CROI_BTI_MEMORY_COHERENT};
  CHECK(318, sys(CROI_SYS_BTI_CREATE, iommu, 0, 0x5678, (uint64_t)&narrow_bti, 0) == 0 &&
                 sys(CROI_SYS_BTI_SET_PROPERTIES, narrow_bti, (uint64_t)&tiny, 0, 0, 0) == 0 &&
                 bti_pin(narrow_bti, rw, vmo, 1, 0, PAGE, addrs, &pmt) == ERR_OUT_OF_RANGE &&
                 sys(CROI_SYS_VMO_CREATE_CONTIGUOUS, narrow_bti, PAGE, 0, (uint64_t)&inside, 0) == ERR_NO_MEMORY &&
                 croi_handle_close(narrow_bti) == 0);
  croi_handle_close(vmo);
  croi_handle_close(bti);
  croi_handle_close(iommu);
  return 0x600D;
}

#if defined(__x86_64__) || defined(__aarch64__) || defined(__riscv)
// Mode 18, K12: VT-d with QEMU's intel-iommu (its DMAR covers the whole
// segment), AMD-Vi with its amd-iommu (the unit covers its segment) or
// arm64's SMMUv3 (Zircon's ARM_SMMU descriptor, requester ids through the
// IORT) or rv64's RISC-V IOMMU (its base, requester ids through the
// RIMT), whichever the kernel found (it passes the unit's registers and
// type in the startup block, where a driver would read the DMAR or IVRS),
// and edu's DMA engine (00:10.0, a 28-bit DMA mask). Through a pinned page and back; then to a read-only
// IOVA and to an unpinned one, which the IOMMU refuses (the kernel checks
// it counted the faults). 0x600E: no IOMMU or no edu, skipped.
static int edu_dma(volatile uint8_t *regs, uint64_t src, uint64_t dst, uint32_t to_ram) {
  *(volatile uint64_t *)(regs + 0x80) = src;
  *(volatile uint64_t *)(regs + 0x88) = dst;
  *(volatile uint64_t *)(regs + 0x90) = 64;
  *(volatile uint64_t *)(regs + 0x98) = 1 | to_ram << 1;  // start; direction (1: edu to RAM)
  uint64_t give_up = now_ns() + 2000000000ull;            // edu starts it 100 ms later
  while (*(volatile uint64_t *)(regs + 0x98) & 1) {
    if (now_ns() > give_up) return 0;
    sleep_until(now_ns() + 5000000);
  }
  return 1;
}

static int64_t iommu_test(const startup_t *s) {
  if (s->iommu_base == 0 || s->ecam == 0) return 0x600E;
  volatile uint8_t *bus = 0;
  uint32_t bus_vmo = physical_vmo(s, s->ecam, 32 * 0x8000, &bus);
  uint32_t cap = 0;
  uint32_t edu_at = find_device(bus, ~0u, 0x11e81234, 0x05, &cap);
  if (edu_at == 0) {
    croi_handle_close(bus_vmo);
    return 0x600E;
  }
  uint64_t bdf = edu_at >> 15 << 3;  // bus 0, function 0
  volatile uint8_t *edu = bus + edu_at;

  // The unit: its registers must be the firmware's; one object at a time.
  // The x86 descriptors are 16 bytes with the register base first; the
  // SMMU's is the base alone.
  croi_iommu_desc_intel_t intel = {.register_base = s->iommu_base, .pci_segment = 0, .whole_segment = true};
  croi_iommu_desc_amd_t amd = {.register_base = s->iommu_base, .pci_segment = 0};
  void *desc_bytes = s->iommu_type == CROI_IOMMU_TYPE_AMD ? (void *)&amd : (void *)&intel;
  uint32_t type = s->iommu_type;
  uint64_t desc[2];
  __builtin_memcpy(desc, desc_bytes, sizeof desc);
  uint64_t desc_size = type == CROI_IOMMU_TYPE_ARM_SMMU || type == CROI_IOMMU_TYPE_RISCV ? 8 : sizeof desc;
  uint64_t elsewhere[2] = {desc[0] + 0x100000, desc[1]};
  uint32_t iommu = 0, again = 0, bti = 0, bti2 = 0;
  CHECK(400, sys(CROI_SYS_IOMMU_CREATE, s->resource, type, (uint64_t)&elsewhere, desc_size,
                 (uint64_t)&iommu) == ERR_NOT_FOUND &&
                 sys(CROI_SYS_IOMMU_CREATE, s->resource, type, (uint64_t)&desc, desc_size + 8,
                     (uint64_t)&iommu) == ERR_INVALID_ARGS &&
                 sys(CROI_SYS_IOMMU_CREATE, s->resource, type, (uint64_t)&desc, desc_size,
                     (uint64_t)&iommu) == 0 &&
                 sys(CROI_SYS_IOMMU_CREATE, s->resource, type, (uint64_t)&desc, desc_size,
                     (uint64_t)&again) == ERR_ALREADY_BOUND);
  // A device per BTI; no trust-decision record (it is translated).
  CHECK(401, sys(CROI_SYS_BTI_CREATE, iommu, 0, 0x10000, (uint64_t)&bti, 0) == ERR_OUT_OF_RANGE &&
                 sys(CROI_SYS_BTI_CREATE, iommu, 0, bdf, (uint64_t)&bti, 0) == 0 &&
                 sys(CROI_SYS_BTI_CREATE, iommu, 0, bdf, (uint64_t)&bti2, 0) == ERR_ALREADY_BOUND &&
                 !log_has(s, "no-IOMMU BTI 0x80"));
  croi_bti_properties_t p = {};
  CHECK(402, sys(CROI_SYS_OBJECT_GET_INFO, bti, CROI_INFO_BTI_PROPERTIES, (uint64_t)&p, sizeof p, 0) == 0 &&
                 (p.address_bits == 39 || p.address_bits == 48));
  croi_bti_properties_t narrow = {.address_bits = 28, .memory_type = CROI_BTI_MEMORY_COHERENT};
  CHECK(403, sys(CROI_SYS_BTI_SET_PROPERTIES, bti, (uint64_t)&narrow, 0, 0, 0) == 0 &&
                 bti_info(bti).aspace_size == 1ull << 28);

  // Three pages: a source and a destination pinned read/write, a third
  // read only. I/O addresses come from the 28-bit window.
  uint32_t vmo = 0, pmt = 0, pmt_ro = 0;
  uint64_t addrs[2] = {0, 0}, ro = 0;
  CHECK(404, sys(CROI_SYS_VMO_CREATE, 3 * PAGE, 0, (uint64_t)&vmo, 0, 0) == 0 &&
                 bti_pin(bti, CROI_BTI_PERM_READ | CROI_BTI_PERM_WRITE, vmo, 2, 0, 2 * PAGE, addrs, &pmt) == 0 &&
                 bti_pin(bti, CROI_BTI_PERM_READ, vmo, 1, 2 * PAGE, PAGE, &ro, &pmt_ro) == 0 &&
                 addrs[0] % PAGE == 0 && addrs[1] == addrs[0] + PAGE && addrs[0] >= 0x100000 &&
                 ro + PAGE <= 1ull << 28 && addrs[1] + PAGE <= 1ull << 28 && bti_info(bti).pmo_count == 2);
  uint8_t pattern[64], back[64];
  for (int i = 0; i < 64; i++) pattern[i] = (uint8_t)(0xA0 + i);
  volatile uint8_t *regs = 0;
  uint32_t regs_vmo = physical_vmo(s, bar(edu, 0), PAGE, &regs);
  uint32_t command = cfg32(edu, 4) & 0xFFFF;
  cfg32_write(edu, 4, command | 1u << 1 | 1u << 2);  // memory, bus master
  CHECK(405, vmo_set(vmo, pattern, 0, 64) == 0 &&
                 edu_dma(regs, addrs[0], 0x40000, 0) && edu_dma(regs, 0x40000, addrs[1], 1) &&
                 vmo_get(vmo, back, PAGE, 64) == 0 && back[0] == 0xA0 && back[63] == 0xDF);
  // Refused: a write to the read-only page, and to the unpinned pages.
  CHECK(406, edu_dma(regs, 0x40000, ro, 1) && vmo_get(vmo, back, 2 * PAGE, 64) == 0 &&
                 back[0] == 0 && back[63] == 0);
  uint64_t zero[8] = {0};
  CHECK(407, sys(CROI_SYS_PMT_UNPIN, pmt, 0, 0, 0, 0) == 0 &&
                 vmo_set(vmo, zero, PAGE, 64) == 0 &&
                 edu_dma(regs, 0x40000, addrs[1], 1) &&
                 vmo_get(vmo, back, PAGE, 64) == 0 && back[0] == 0 && back[63] == 0);
  // K12j: the claimed device's MSIs still arrive. VT-d and AMD-Vi don't
  // translate interrupt requests; an SMMUv3 domain maps the ITS doorbell;
  // a RISC-V IOMMU context routes MSIs through its MSI page table (or maps
  // the IMSIC files). Where there are no MSIs (rv64's PLIC), skipped.
  uint32_t msi = 0;
  if (sys(CROI_SYS_MSI_ALLOCATE, s->resource, 1, (uint64_t)&msi, 0, 0) == 0) {
    croi_info_msi_t info = {0};
    croi_port_packet_t p;
    uint32_t intr = 0, mport = 0;
    uint16_t control = *(volatile uint16_t *)(edu + cap + 2);
    CHECK(409, sys(CROI_SYS_OBJECT_GET_INFO, msi, CROI_INFO_MSI, (uint64_t)&info, sizeof info, 0) == 0 &&
                   sys6(CROI_SYS_MSI_CREATE, msi, 0, 0, bus_vmo, edu_at + cap, (uint64_t)&intr) == 0 &&
                   sys(CROI_SYS_PORT_CREATE, CROI_PORT_BIND_TO_INTERRUPT, (uint64_t)&mport, 0, 0, 0) == 0 &&
                   bind1(mport, intr, CROI_BIND_INTERRUPT | CROI_BIND_PERSISTENT, 79, 0) == 0);
    cfg32_write(edu, cap + 4, (uint32_t)info.target_addr);
    if (control & (1u << 7)) {
      cfg32_write(edu, cap + 8, (uint32_t)(info.target_addr >> 32));
      *(volatile uint16_t *)(edu + cap + 0xC) = (uint16_t)info.target_data;
    } else {
      *(volatile uint16_t *)(edu + cap + 8) = (uint16_t)info.target_data;
    }
    *(volatile uint16_t *)(edu + cap + 2) = (uint16_t)((control & ~(7u << 4)) | 1);  // one message, enabled
    cfg32_write(edu, 4, command | 1u << 1 | 1u << 2 | 1u << 10);                   // no INTx
    *(volatile uint32_t *)(regs + 0x60) = 8;
    CHECK(410, port_next(mport, 1000000000, &p) == 0 && p.type == CROI_PKT_TYPE_INTERRUPT && p.key == 79);
    *(volatile uint32_t *)(regs + 0x64) = 8;
    *(volatile uint16_t *)(edu + cap + 2) = control;
    croi_handle_close(intr);
    croi_handle_close(mport);
    croi_handle_close(msi);
  }
  cfg32_write(edu, 4, command);
  croi_handle_close(regs_vmo);

  // Quarantined, then the BTI goes: the device is blocked, so the pages
  // come back; the device can be claimed again, and the unit bound again.
  CHECK(408, croi_handle_close(pmt_ro) == 0 && bti_info(bti).quarantine_count == 1 &&
                 croi_handle_close(bti) == 0 &&
                 sys(CROI_SYS_VMO_OP_RANGE, vmo, CROI_VMO_OP_DECOMMIT, 0, 3 * PAGE, 0) == 0 &&
                 sys(CROI_SYS_BTI_CREATE, iommu, 0, bdf, (uint64_t)&bti, 0) == 0 &&
                 croi_handle_close(bti) == 0 && croi_handle_close(iommu) == 0 &&
                 sys(CROI_SYS_IOMMU_CREATE, s->resource, type, (uint64_t)&desc, desc_size,
                     (uint64_t)&iommu) == 0 &&
                 croi_handle_close(iommu) == 0);
  croi_handle_close(vmo);
  croi_handle_close(bus_vmo);
  return 0x600D;
}
#endif

// Mode 13: memory statistics (Todhchai's M3 resident-memory budget):
// ZX_INFO_TASK_STATS on processes, ZX_INFO_KMEM_STATS on the root
// resource. Private and shared move with one VMO mapped here and then in
// two children; this thread's stack may grow meanwhile, so private is
// checked within a few pages.
static int64_t info(uint32_t handle, uint32_t topic, void *buffer, uint64_t size) {
  return sys(CROI_SYS_OBJECT_GET_INFO, handle, topic, (uint64_t)buffer, size, 0);
}

// Scaled shared bytes with their fraction, as one 63-bit fixed-point number.
static unsigned __int128 scaled(const croi_info_task_stats_t *t) {
  return ((unsigned __int128)t->mem_scaled_shared_bytes << 63) + t->mem_fractional_scaled_shared_bytes;
}

static int64_t memory_stats(const startup_t *s) {
  // The children first: every process maps the vDSO, so its pages turn
  // shared as processes appear. Baselines are taken once they all exist.
  uint32_t child = 0, child_vmar = 0, other = 0, other_vmar = 0;
  CHECK(320, sys6(CROI_SYS_PROCESS_CREATE, s->job, (uint64_t)"stats", 5, 0, (uint64_t)&child, (uint64_t)&child_vmar) ==
                     0 &&
                 sys6(CROI_SYS_PROCESS_CREATE, s->job, (uint64_t)"stats", 5, 0, (uint64_t)&other, (uint64_t)&other_vmar) ==
                     0);
  croi_info_task_stats_t a, b, c, mine, theirs, theirs0, other0;
  CHECK(321, info(s->process, CROI_INFO_TASK_STATS, &a, sizeof a) == 0 && a.mem_mapped_bytes > 0 &&
                 a.mem_private_bytes > 0 && info(child, CROI_INFO_TASK_STATS, &theirs0, sizeof theirs0) == 0 &&
                 info(other, CROI_INFO_TASK_STATS, &other0, sizeof other0) == 0);
  // A VMO of 4 pages mapped here, 2 committed: private.
  uint32_t vmo = 0;
  uint64_t at = 0, there = 0;
  CHECK(322, sys(CROI_SYS_VMO_CREATE, 4 * PAGE, 0, (uint64_t)&vmo, 0, 0) == 0 &&
                 croi_vmar_map(s->vmar, CROI_VM_PERM_READ | CROI_VM_PERM_WRITE, 0, vmo,
                      0, 4 * PAGE, &at) == 0);
  *(volatile uint64_t *)at = 1;
  *(volatile uint64_t *)(at + 2 * PAGE) = 1;
  CHECK(323, info(s->process, CROI_INFO_TASK_STATS, &b, sizeof b) == 0 &&
                 b.mem_mapped_bytes == a.mem_mapped_bytes + 4 * PAGE &&
                 b.mem_private_bytes >= a.mem_private_bytes + 2 * PAGE &&
                 b.mem_private_bytes <= a.mem_private_bytes + 6 * PAGE && b.mem_shared_bytes == a.mem_shared_bytes);
  // Mapped into a child too: shared, half of it each.
  CHECK(324, croi_vmar_map(child_vmar, CROI_VM_PERM_READ, 0, vmo, 0, 4 * PAGE,
                  &there) == 0 &&
                 info(s->process, CROI_INFO_TASK_STATS, &mine, sizeof mine) == 0 &&
                 info(child, CROI_INFO_TASK_STATS, &theirs, sizeof theirs) == 0);
  CHECK(325, mine.mem_shared_bytes == a.mem_shared_bytes + 2 * PAGE &&
                 scaled(&mine) == scaled(&a) + ((unsigned __int128)PAGE << 63) &&
                 mine.mem_private_bytes + 2 * PAGE <= b.mem_private_bytes + 4 * PAGE);
  CHECK(326, theirs.mem_shared_bytes == theirs0.mem_shared_bytes + 2 * PAGE &&
                 scaled(&theirs) == scaled(&theirs0) + ((unsigned __int128)PAGE << 63) &&
                 theirs.mem_mapped_bytes == theirs0.mem_mapped_bytes + 4 * PAGE);
  // A third: 8192 / 3 = 2730 and two thirds of a byte, carried as a fraction.
  CHECK(327, croi_vmar_map(other_vmar, CROI_VM_PERM_READ, 0, vmo, 0, 4 * PAGE,
                  &there) == 0 &&
                 info(other, CROI_INFO_TASK_STATS, &c, sizeof c) == 0 &&
                 c.mem_shared_bytes == other0.mem_shared_bytes + 2 * PAGE &&
                 scaled(&c) == scaled(&other0) + ((unsigned __int128)2730 << 63) + 0x5555555555555555ull);
  // Zircon's rules: INSPECT, a process, a big enough buffer.
  uint32_t weak = 0, thread = 0;
  CHECK(328, croi_handle_duplicate(child, 1u << 1, &weak, 0) == 0 &&
                 info(weak, CROI_INFO_TASK_STATS, &c, sizeof c) == ERR_ACCESS_DENIED_ &&
                 info(child, CROI_INFO_TASK_STATS, &c, 32) == ERR_BUFFER_TOO_SMALL &&
                 sys6(CROI_SYS_THREAD_CREATE, child, (uint64_t)"t", 1, 0, (uint64_t)&thread, 0) == 0 &&
                 info(thread, CROI_INFO_TASK_STATS, &c, sizeof c) == ERR_WRONG_TYPE);
  croi_handle_close(weak);
  croi_handle_close(thread);
  croi_handle_close(child);
  croi_handle_close(child_vmar);
  croi_handle_close(other);
  croi_handle_close(other_vmar);
  croi_vmar_unmap(s->vmar, at, 4 * PAGE);
  croi_handle_close(vmo);

  // Kernel memory: needs the INFO resource; the parts add up.
  croi_info_kmem_stats_t k;
  uint32_t tracing = 0;
  CHECK(329, info(s->resource, CROI_INFO_KMEM_STATS, &k, sizeof k) == 0 && k.total_bytes > 0 && k.free_bytes > 0 &&
                 k.vmo_bytes > 0 && k.total_heap_bytes > 0 && k.mmu_overhead_bytes > 0 &&
                 k.free_bytes + k.wired_bytes + k.total_heap_bytes + k.vmo_bytes + k.mmu_overhead_bytes +
                         k.other_bytes <= k.total_bytes &&
                 info(s->resource, CROI_INFO_KMEM_STATS, &k, sizeof k - 8) == ERR_BUFFER_TOO_SMALL &&
                 resource_create(s->resource, CROI_RSRC_KIND_SYSTEM, CROI_RSRC_SYSTEM_TRACING_BASE, 1, &tracing) == 0 &&
                 info(tracing, CROI_INFO_KMEM_STATS, &k, sizeof k) != 0 &&
                 info(s->process, CROI_INFO_KMEM_STATS, &k, sizeof k) == ERR_WRONG_TYPE);
  croi_handle_close(tracing);
  return 0x600D;
}

// Byte by byte, through volatile: a plain loop or `= {0}` becomes a memset
// call, which this program doesn't link.
static void zero_bytes(void *p, uint64_t n) {
  for (volatile uint8_t *b = p; n--; b++) *b = 0;
}

// A deadline profile under `resource`. Mode 16 (K10c, deadline-carrying
// wakeups) moved to the interrupts suite when V1 cut interrupt_wait and
// virtual interrupts (D29).
static int64_t deadline_profile(uint32_t resource, int64_t capacity, int64_t deadline, int64_t period,
                                uint32_t *out) {
  croi_profile_info_t info;
  zero_bytes(&info, sizeof info);
  info.flags = CROI_PROFILE_INFO_FLAG_DEADLINE;
  info.deadline_params.capacity = capacity;
  info.deadline_params.relative_deadline = deadline;
  info.deadline_params.period = period;
  return sys(CROI_SYS_PROFILE_CREATE, resource, 0, (uint64_t)&info, (uint64_t)out, 0);
}

// Mode 17 (K10d): kernel-only extensions reaching user space.
typedef struct {
  volatile uint64_t until;
  volatile uint64_t seen;  // CPUs it ran on
  volatile uint32_t stop;
} spinner_t;

static void spinner(uint64_t arg) {
  spinner_t *p = (spinner_t *)arg;
  // At least one sample: a thread a loaded host starts late still says
  // where it ran.
  do p->seen |= 1ull << sys(CROI_SYS_TEST, 5, 0, 0, 0, 0);
  while (!p->stop && now_ns() < p->until);
  sys(CROI_SYS_THREAD_EXIT, 0, 0, 0, 0, 0);
}

// K13a: SLICE children of a physical VMO (segment 0's ECAM: device 1's
// configuration space reads the same through a slice as through the
// parent), the rights and refusals, cache policies frozen, HANDLE_COUNT
// through a channel, and ZERO_CHILDREN following handles and mappings.
#ifndef ERR_ACCESS_DENIED_
#define ERR_ACCESS_DENIED_ CROI_ERR_ACCESS_DENIED
#endif
// K13d: the user pager. A pager thread serves READ requests from a port:
// each page filled with 'A' + its index, except page 3, which it fails
// with IO; DIRTY requests it grants; it records requests and the
// COMPLETE. slot: [0] port, [1] pager, [2] vmo, [3] reads, [4] last
// read's length, [5] COMPLETE seen, [6] dirty requests, [7] key.
static void pager_server(uint64_t arg) {
  volatile uint64_t *slot = (volatile uint64_t *)arg;
  croi_port_packet_t packet;
  char page[PAGE];
  while (croi_port_wait((uint32_t)slot[0], now_ns() + 5000000000ull, &packet, 0) == 0) {
    uint64_t *req = (uint64_t *)&packet.payload;
    if (packet.type != CROI_PKT_TYPE_PAGE_REQUEST || packet.key != slot[7]) break;
    uint16_t command = (uint16_t)req[0];
    if (command == CROI_PAGER_VMO_COMPLETE) {
      slot[5] = 1;
      break;
    }
    uint64_t offset = req[1], length = req[2];
    if (command == CROI_PAGER_VMO_DIRTY) {
      slot[6]++;
      sys6(CROI_SYS_PAGER_OP_RANGE, (uint32_t)slot[1], CROI_PAGER_OP_DIRTY, (uint32_t)slot[2], offset, length, 0);
      continue;
    }
    slot[3]++;
    slot[4] = length;
    if (offset <= 3 * PAGE && 3 * PAGE < offset + length) {
      sys6(CROI_SYS_PAGER_OP_RANGE, (uint32_t)slot[1], CROI_PAGER_OP_FAIL, (uint32_t)slot[2], 3 * PAGE, PAGE,
           (uint64_t)(int64_t)-40);
      if (offset == 3 * PAGE) continue;
      length = 3 * PAGE - offset;
    }
    uint32_t aux = 0;
    sys(CROI_SYS_VMO_CREATE, length, 0, (uint64_t)&aux, 0, 0);
    for (uint64_t at = 0; at < length; at += PAGE) {
      for (int i = 0; i < PAGE; i++) page[i] = (char)('A' + (offset + at) / PAGE);
      vmo_set(aux, page, at, PAGE);
    }
    sys6(CROI_SYS_PAGER_SUPPLY_PAGES, (uint32_t)slot[1], (uint32_t)slot[2], offset, length, aux, 0);
    croi_handle_close(aux);
  }
  sys(CROI_SYS_THREAD_EXIT, 0, 0, 0, 0, 0);
}

static int64_t pager(const startup_t *s) {
  uint32_t pg = 0, port = 0, vmo = 0, other = 0, child = 0;
  uint64_t size = 0;
  CHECK(470, sys(CROI_SYS_PAGER_CREATE, 1, (uint64_t)&pg, 0, 0, 0) == ERR_INVALID_ARGS &&
                 sys(CROI_SYS_PAGER_CREATE, 0, (uint64_t)&pg, 0, 0, 0) == 0 &&
                 sys(CROI_SYS_PORT_CREATE, 0, (uint64_t)&port, 0, 0, 0) == 0 &&
                 sys6(CROI_SYS_PAGER_CREATE_VMO, pg, CROI_VMO_RESIZABLE | CROI_VMO_UNBOUNDED, port, 77, PAGE,
                      (uint64_t)&vmo) == ERR_INVALID_ARGS &&
                 sys6(CROI_SYS_PAGER_CREATE_VMO, pg, 0, port, 77, 4 * PAGE + 100, (uint64_t)&vmo) == 0 &&
                 croi_vmo_size(vmo, &size) == 0 && size == 5 * PAGE &&
                 sys(CROI_SYS_OBJECT_GET_PROPERTY, vmo, CROI_PROP_VMO_CONTENT_SIZE, (uint64_t)&size, 8, 0) == 0 && size == 4 * PAGE + 100 &&
                 sys(CROI_SYS_VMO_CREATE, PAGE, 0, (uint64_t)&other, 0, 0) == 0);
  // Refusals: misaligned, a status FAIL won't take, a VMO not the pager's.
  CHECK(471, sys6(CROI_SYS_PAGER_SUPPLY_PAGES, pg, vmo, 1, PAGE, other, 0) == ERR_INVALID_ARGS &&
                 sys6(CROI_SYS_PAGER_OP_RANGE, pg, CROI_PAGER_OP_FAIL, vmo, 0, PAGE, (uint64_t)(int64_t)-10) ==
                     ERR_INVALID_ARGS &&
                 sys6(CROI_SYS_PAGER_OP_RANGE, pg, CROI_PAGER_OP_FAIL, vmo, 0, PAGE, 0xFFFFFFD8ull) ==
                     ERR_INVALID_ARGS &&  // -40 zero-extended
                 sys6(CROI_SYS_PAGER_OP_RANGE, pg, CROI_PAGER_OP_FAIL, other, 0, PAGE, (uint64_t)(int64_t)-40) ==
                     ERR_INVALID_ARGS &&
                 sys6(CROI_SYS_PAGER_OP_RANGE, pg, 99, vmo, 0, PAGE, 0) == ERR_NOT_SUPPORTED);
  volatile uint64_t slot[8] = {port, pg, vmo, 0, 0, 0, 0, 77};
  uint32_t server = start_thread(s, pager_server, (uint64_t)slot);
  // A fault: one request, one page.
  uint64_t at = 0;
  CHECK(472, croi_vmar_map(s->vmar, CROI_VM_PERM_READ, 0, vmo, 0, 5 * PAGE,
                  &at) == 0 &&
                 *(volatile char *)at == 'A' && *(volatile char *)(at + PAGE - 1) == 'A' && slot[3] == 1 &&
                 slot[4] == PAGE);
  // A read across pages 1-2: a fault and a request for each (one for
  // both was vmo_read's read-ahead, cut in V1, D37).
  char buf[16];
  CHECK(473, vmo_get(vmo, buf, PAGE + PAGE - 4, 8) == 0 && buf[0] == 'B' &&
                 buf[4] == 'C' && slot[3] == 3 && slot[4] == PAGE &&
                 *(volatile char *)(at + 2 * PAGE) == 'C' && slot[3] == 3);
  // Page 3 fails: a fault's exception carries the pager's status (the
  // vmo suite's faultStatuses, since V1 cut vmo_read, D37).
  // A snapshot child reads page 4 through to the pager.
  CHECK(475, sys6(CROI_SYS_VMO_CREATE_CHILD, vmo, CROI_VMO_CHILD_SNAPSHOT_AT_LEAST_ON_WRITE, 4 * PAGE, PAGE,
                  (uint64_t)&child, 0) == 0 &&
                 vmo_get(child, buf, 0, 4) == 0 && buf[0] == 'E');
  // Dirty tracking (part 2) without TRAP_DIRTY: nothing written yet;
  // writes through two writable mappings (a clean page is mapped read
  // only until then) dirty pages 0 and 1, one range; the stats say
  // modified once.
  uint64_t rw = 0, counts[2] = {0, 0};
  croi_pager_vmo_stats_t stats = {0};
  croi_vmo_dirty_range_t ranges[4];
  CHECK(477, sys6(CROI_SYS_PAGER_QUERY_DIRTY_RANGES, pg | (uint64_t)vmo << 32, 0, 5 * PAGE, (uint64_t)ranges,
                  sizeof ranges, (uint64_t)counts) == 0 && counts[0] == 0 && counts[1] == 0 &&
                 sys(CROI_SYS_PAGER_QUERY_VMO_STATS, pg, vmo, 0, (uint64_t)&stats, sizeof stats) == 0 &&
                 stats.modified == 0 &&
                 croi_vmar_map(s->vmar, CROI_VM_PERM_READ | CROI_VM_PERM_WRITE, 0, vmo, 0,
                      2 * PAGE, &rw) == 0 &&
                 *(volatile char *)rw == 'A' &&
                 sys6(CROI_SYS_PAGER_QUERY_DIRTY_RANGES, pg | (uint64_t)vmo << 32, 0, 5 * PAGE, (uint64_t)ranges,
                      sizeof ranges, (uint64_t)counts) == 0 && counts[1] == 0);  // a read dirties nothing
  *(volatile char *)rw = 'a';
  CHECK(478, vmo_set(vmo, "b", PAGE, 1) == 0 &&
                 sys6(CROI_SYS_PAGER_QUERY_DIRTY_RANGES, pg | (uint64_t)vmo << 32, 0, 5 * PAGE, (uint64_t)ranges,
                      sizeof ranges, (uint64_t)counts) == 0 && counts[0] == 1 && counts[1] == 1 &&
                 ranges[0].offset == 0 && ranges[0].length == 2 * PAGE &&
                 sys(CROI_SYS_PAGER_QUERY_VMO_STATS, pg, vmo, CROI_PAGER_RESET_VMO_STATS, (uint64_t)&stats,
                     sizeof stats) == 0 && stats.modified == CROI_PAGER_VMO_STATS_MODIFIED &&
                 sys(CROI_SYS_PAGER_QUERY_VMO_STATS, pg, vmo, 0, (uint64_t)&stats, sizeof stats) == 0 &&
                 stats.modified == 0 && *(volatile char *)at == 'a');
  // Writeback: both await clean; page 0 written meanwhile stays dirty.
  CHECK(479, sys6(CROI_SYS_PAGER_OP_RANGE, pg, CROI_PAGER_OP_WRITEBACK_BEGIN, vmo, 0, 2 * PAGE, 0) == 0 &&
                 sys6(CROI_SYS_PAGER_QUERY_DIRTY_RANGES, pg | (uint64_t)vmo << 32, 0, 5 * PAGE, (uint64_t)ranges,
                      sizeof ranges, (uint64_t)counts) == 0 && counts[1] == 1 && ranges[0].length == 2 * PAGE);
  *(volatile char *)rw = 'x';
  CHECK(480, sys6(CROI_SYS_PAGER_OP_RANGE, pg, CROI_PAGER_OP_WRITEBACK_END, vmo, 0, 2 * PAGE, 0) == 0 &&
                 sys6(CROI_SYS_PAGER_QUERY_DIRTY_RANGES, pg | (uint64_t)vmo << 32, 0, 5 * PAGE, (uint64_t)ranges,
                      sizeof ranges, (uint64_t)counts) == 0 && counts[1] == 1 && ranges[0].offset == 0 &&
                 ranges[0].length == PAGE &&
                 sys6(CROI_SYS_PAGER_OP_RANGE, pg, CROI_PAGER_OP_DIRTY, vmo, 0, PAGE, 0) == ERR_NOT_SUPPORTED &&
                 sys6(CROI_SYS_PAGER_OP_RANGE, pg, CROI_PAGER_OP_WRITEBACK_BEGIN, vmo, 0, PAGE, 2) == ERR_INVALID_ARGS);
  // Detach: COMPLETE; dirty pages stay (a fault on a missing one is
  // BAD_STATE: the vmo suite's faultStatuses).
  CHECK(476, sys(CROI_SYS_PAGER_DETACH_VMO, pg, vmo, 0, 0, 0) == 0 &&
                 wait_for(server, CROI_SIGNAL_TASK_TERMINATED, 3000000000ull) && slot[5] == 1 &&
                 vmo_get(vmo, buf, 0, 4) == 0 && buf[0] == 'x' &&
                 sys6(CROI_SYS_PAGER_SUPPLY_PAGES, pg, vmo, 0, PAGE, other, 0) == ERR_BAD_STATE);
  croi_handle_close(server);
  croi_vmar_unmap(s->vmar, at, 5 * PAGE);
  croi_vmar_unmap(s->vmar, rw, 2 * PAGE);
  // TRAP_DIRTY: writes wait for the pager's DIRTY (one mapping's, then
  // another's); DIRTY of a page not supplied is NOT_FOUND; closing the
  // VMO sends COMPLETE.
  uint32_t trap = 0;
  CHECK(481, sys6(CROI_SYS_PAGER_CREATE_VMO, pg, CROI_VMO_TRAP_DIRTY, port, 78, 2 * PAGE, (uint64_t)&trap) == 0);
  volatile uint64_t tslot[8] = {port, pg, trap, 0, 0, 0, 0, 78};
  server = start_thread(s, pager_server, (uint64_t)tslot);
  CHECK(482, vmo_set(trap, "q", 0, 1) == 0 && tslot[3] == 1 && tslot[6] == 1 &&
                 sys6(CROI_SYS_PAGER_OP_RANGE, pg, CROI_PAGER_OP_DIRTY, trap, PAGE, PAGE, 0) == ERR_NOT_FOUND &&
                 croi_vmar_map(s->vmar, CROI_VM_PERM_READ | CROI_VM_PERM_WRITE, 0, trap, 0,
                      2 * PAGE, &rw) == 0 &&
                 *(volatile char *)(rw + PAGE) == 'B' && tslot[3] == 2 && tslot[6] == 1);
  *(volatile char *)(rw + PAGE) = 'r';
  CHECK(483, tslot[6] == 2 &&
                 sys6(CROI_SYS_PAGER_QUERY_DIRTY_RANGES, pg | (uint64_t)trap << 32, 0, 2 * PAGE, (uint64_t)ranges,
                      sizeof ranges, (uint64_t)counts) == 0 && counts[1] == 1 && ranges[0].length == 2 * PAGE &&
                 croi_vmar_unmap(s->vmar, rw, 2 * PAGE) == 0 &&
                 croi_handle_close(trap) == 0 &&
                 wait_for(server, CROI_SIGNAL_TASK_TERMINATED, 3000000000ull) && tslot[5] == 1);
  croi_handle_close(server);
  croi_handle_close(child);
  croi_handle_close(vmo);
  croi_handle_close(other);
  croi_handle_close(port);
  croi_handle_close(pg);
  return 0;
}

// K13e's small calls (names, handle_close_many, port_cancel_key) moved to
// the objects suite (user/test/swift/ObjectSuite.swift) when V1 cut
// object_wait_many and events (D23).

// K13e part 2: info topics and vmar_op_range. A thread to inspect while
// it waits on a port.
static void port_sleeper(uint64_t port) {
  croi_port_packet_t packet;
  croi_port_wait((uint32_t)port, now_ns() + 5000000000ull, &packet, 0);
  sys(CROI_SYS_THREAD_EXIT, 0, 0, 0, 0, 0);
}

static int get_info(uint32_t handle, uint32_t topic, void *buffer, uint64_t size, uint64_t counts[2]) {
  return (int)sys6(CROI_SYS_OBJECT_GET_INFO, handle, topic, (uint64_t)buffer, size, (uint64_t)&counts[0],
                   (uint64_t)&counts[1]);
}

static int64_t info_topics(const startup_t *s) {
  uint64_t counts[2] = {9, 9};
  croi_info_process_t process = {0};
  CHECK(510, get_info(s->process, CROI_INFO_PROCESS, &process, 8, counts) == ERR_BUFFER_TOO_SMALL &&
                 counts[0] == 0 && counts[1] == 1 &&
                 get_info(s->process, CROI_INFO_PROCESS, &process, sizeof process, counts) == 0 &&
                 counts[0] == 1 && counts[1] == 1 && process.flags == CROI_INFO_PROCESS_FLAG_STARTED &&
                 process.start_time > 0 && process.start_time <= (int64_t)now_ns());
  // A thread waiting on a port: BLOCKED_PORT; its process's thread list
  // has it; once it exits DEAD, and THREAD_STATS BAD_STATE.
  uint32_t port = 0;
  CHECK(511, sys(CROI_SYS_PORT_CREATE, 0, (uint64_t)&port, 0, 0, 0) == 0);
  uint32_t sleeper = start_thread(s, port_sleeper, port);
  croi_info_thread_t thread;  // filled by the kernel (a zero initializer would need memset on rv64)
  thread.state = 0;
  uint64_t give_up = now_ns() + 2000000000ull;
  do {
    get_info(sleeper, CROI_INFO_THREAD, &thread, sizeof thread, counts);
  } while (thread.state != CROI_THREAD_STATE_BLOCKED_PORT && now_ns() < give_up);
  uint64_t koids[64];
  int listed = 0;
  CHECK(512, thread.state == CROI_THREAD_STATE_BLOCKED_PORT && thread.cpu_affinity_mask[0] != 0 &&
                 get_info(s->process, CROI_INFO_PROCESS_THREADS, koids, sizeof koids, counts) == 0 &&
                 counts[0] == counts[1] && counts[1] >= 2);
  for (uint64_t i = 0; i < counts[0]; i++) listed |= koids[i] == koid_of(sleeper);
  croi_info_thread_stats_t stats = {0};
  croi_port_packet_t wake = {0};
  CHECK(513, listed && get_info(sleeper, CROI_INFO_THREAD_STATS, &stats, sizeof stats, counts) == 0 &&
                 stats.last_scheduled_cpu != CROI_INFO_INVALID_CPU &&
                 croi_port_queue(port, &wake) == 0 &&
                 (wait_for(sleeper, CROI_SIGNAL_TASK_TERMINATED, 3000000000ull) & CROI_SIGNAL_TASK_TERMINATED) &&
                 get_info(sleeper, CROI_INFO_THREAD, &thread, sizeof thread, counts) == 0 &&
                 thread.state == CROI_THREAD_STATE_DEAD &&
                 get_info(sleeper, CROI_INFO_THREAD_STATS, &stats, sizeof stats, counts) == ERR_BAD_STATE);
  croi_handle_close(sleeper);
  croi_handle_close(port);
  // Runtime: ours, and the job's at least as much.
  croi_info_task_runtime_t mine, jobs;
  CHECK(514, get_info(s->process, CROI_INFO_TASK_RUNTIME, &mine, sizeof mine, counts) == 0 && mine.cpu_time > 0 &&
                 get_info(s->job, CROI_INFO_TASK_RUNTIME, &jobs, sizeof jobs, counts) == 0 &&
                 jobs.cpu_time >= mine.cpu_time);
  // Jobs: a child job listed, ZX_INFO_JOB not exited.
  uint32_t child = 0;
  croi_info_job_t job = {0};
  CHECK(515, sys(CROI_SYS_JOB_CREATE, s->job, 0, (uint64_t)&child, 0, 0) == 0 &&
                 get_info(s->job, CROI_INFO_JOB_CHILDREN, koids, sizeof koids, counts) == 0 && counts[1] >= 1 &&
                 get_info(child, CROI_INFO_JOB, &job, sizeof job, counts) == 0 && job.exited == 0 &&
                 get_info(child, CROI_INFO_JOB_PROCESSES, koids, 0, counts) == 0 && counts[0] == 0 && counts[1] == 0);
  listed = 0;
  get_info(s->job, CROI_INFO_JOB_CHILDREN, koids, sizeof koids, counts);
  for (uint64_t i = 0; i < counts[0]; i++) listed |= koids[i] == koid_of(child);
  CHECK(516, listed && sys(CROI_SYS_TASK_KILL, child, 0, 0, 0, 0) == 0 &&
                 get_info(child, CROI_INFO_JOB, &job, sizeof job, counts) == 0 && job.exited == 1 &&
                 job.return_code == -1024);
  croi_handle_close(child);
  // A VMO: koid, name, size, committed bytes, flags, rights; its older
  // topic version refused.
  uint32_t vmo = 0;
  uint64_t at = 0;
  croi_info_vmo_t v;
  CHECK(517, sys(CROI_SYS_VMO_CREATE, 2 * PAGE, 0, (uint64_t)&vmo, 0, 0) == 0 &&
                 sys(CROI_SYS_OBJECT_SET_PROPERTY, vmo, CROI_PROP_NAME, (uint64_t)"inspected", 9, 0) == 0 &&
                 vmo_set(vmo, "x", 0, 1) == 0 &&
                 get_info(vmo, CROI_INFO_VMO, &v, sizeof v, counts) == 0 && v.koid == koid_of(vmo) &&
                 v.name[0] == 'i' && v.name[8] == 'd' && v.size_bytes == 2 * PAGE && v.committed_bytes == PAGE &&
                 v.flags == (CROI_INFO_VMO_TYPE_PAGED | CROI_INFO_VMO_VIA_HANDLE) && v.handle_rights != 0 &&
                 v.num_mappings == 0 && v.cache_policy == CROI_CACHE_POLICY_CACHED &&
                 get_info(vmo, CROI_INFO_VMO & 0x0FFFFFFFu, &v, sizeof v, counts) == ERR_NOT_SUPPORTED);
  // Mapped: vmar_op_range commits and decommits through the mapping; the
  // maps list it under the root VMAR; PROCESS_VMOS lists it twice.
  CHECK(518, croi_vmar_map(s->vmar, CROI_VM_PERM_READ | CROI_VM_PERM_WRITE, 0, vmo, 0,
                  2 * PAGE, &at) == 0 &&
                 sys6(CROI_SYS_VMAR_OP_RANGE, s->vmar, 99, at, PAGE, 0, 0) == ERR_INVALID_ARGS &&
                 sys6(CROI_SYS_VMAR_OP_RANGE, s->vmar, CROI_VMAR_OP_COMMIT, at + 1, PAGE, 0, 0) == ERR_INVALID_ARGS &&
                 sys6(CROI_SYS_VMAR_OP_RANGE, s->vmar, CROI_VMAR_OP_COMMIT, at, PAGE, 1, 0) == ERR_INVALID_ARGS &&
                 sys6(CROI_SYS_VMAR_OP_RANGE, s->vmar, CROI_VMAR_OP_COMMIT, at, 3 * PAGE, 0, 0) == ERR_BAD_STATE &&
                 sys6(CROI_SYS_VMAR_OP_RANGE, s->vmar, CROI_VMAR_OP_COMMIT, at, 2 * PAGE - 5, 0, 0) == 0 &&
                 get_info(vmo, CROI_INFO_VMO, &v, sizeof v, counts) == 0 && v.committed_bytes == 2 * PAGE &&
                 v.num_mappings == 1 && v.share_count == 1 &&
                 sys6(CROI_SYS_VMAR_OP_RANGE, s->vmar, CROI_VMAR_OP_DECOMMIT, at, PAGE, 0, 0) == 0 &&
                 get_info(vmo, CROI_INFO_VMO, &v, sizeof v, counts) == 0 && v.committed_bytes == PAGE &&
                 *(volatile char *)at == 0 &&
                 sys6(CROI_SYS_VMAR_OP_RANGE, s->vmar, CROI_VMAR_OP_DONT_NEED, at, 2 * PAGE, 0, 0) == 0 &&
                 sys6(CROI_SYS_VMAR_OP_RANGE, s->vmar, CROI_VMAR_OP_MAP_RANGE, at, 2 * PAGE, 0, 0) == 0);
  // Big buffers in a scratch mapping (no writable statics here).
  uint32_t scratch_vmo = 0;
  uint64_t scratch = 0;
  CHECK(523, sys(CROI_SYS_VMO_CREATE, 16 * PAGE, 0, (uint64_t)&scratch_vmo, 0, 0) == 0 &&
                 croi_vmar_map(s->vmar, CROI_VM_PERM_READ | CROI_VM_PERM_WRITE, 0,
                      scratch_vmo, 0, 16 * PAGE, &scratch) == 0);
  croi_info_maps_t *maps = (croi_info_maps_t *)scratch;
  int found = 0;
  CHECK(519, get_info(s->process, CROI_INFO_PROCESS_MAPS, maps, 16 * PAGE, counts) == 0 && counts[0] >= 3 &&
                 maps[0].type == CROI_INFO_MAPS_TYPE_ASPACE && maps[0].depth == 0 &&
                 maps[1].type == CROI_INFO_MAPS_TYPE_VMAR && maps[1].depth == 1 && maps[1].name[0] == 'r');
  for (uint64_t i = 0; i < counts[0]; i++) {
    if (maps[i].type == CROI_INFO_MAPS_TYPE_MAPPING && maps[i].base == at) {
      found = maps[i].size == 2 * PAGE && maps[i].depth == 2 && maps[i].name[0] == 'i' &&
              maps[i].u.mapping.vmo_koid == koid_of(vmo) &&
              maps[i].u.mapping.mmu_flags == (CROI_VM_PERM_READ | CROI_VM_PERM_WRITE);
    }
  }
  croi_info_vmo_t *vmos = (croi_info_vmo_t *)scratch;
  int via_handle = 0, via_mapping = 0;
  CHECK(520, found && get_info(s->process, CROI_INFO_PROCESS_VMOS, vmos, 16 * PAGE, counts) == 0);
  for (uint64_t i = 0; i < counts[0]; i++) {
    if (vmos[i].koid != koid_of(vmo)) continue;
    via_handle += (vmos[i].flags & CROI_INFO_VMO_VIA_HANDLE) != 0;
    via_mapping += (vmos[i].flags & CROI_INFO_VMO_VIA_MAPPING) != 0;
  }
  // The handle table: our VMO's handle with its koid and rights.
  croi_info_handle_extended_t *handles = (croi_info_handle_extended_t *)scratch;
  found = 0;
  CHECK(521, via_handle == 1 && via_mapping == 1 &&
                 get_info(s->process, CROI_INFO_HANDLE_TABLE, handles, 16 * PAGE, counts) == 0 && counts[1] >= 4);
  for (uint64_t i = 0; i < counts[0]; i++) {
    found |= handles[i].handle_value == vmo && handles[i].koid == koid_of(vmo) && handles[i].type == 3;
  }
  CHECK(522, found);
  croi_vmar_unmap(s->vmar, at, 2 * PAGE);
  croi_vmar_unmap(s->vmar, scratch, 16 * PAGE);
  croi_handle_close(vmo);
  croi_handle_close(scratch_vmo);
  return 0;
}

// K13g: debugging. A thread that counts, to be suspended and resumed.
static void counting(uint64_t arg) {
  volatile uint64_t *count = (volatile uint64_t *)arg;
  for (;;) *count += 1;
}

static int64_t debugging(const startup_t *s) {
  // A running thread: suspended (SUSPENDED, its count stops, registers
  // readable, state SUSPENDED), then resumed by closing the token.
  volatile uint64_t count = 0;
  uint32_t worker = start_thread(s, counting, (uint64_t)&count);
  uint32_t token = 0;
  uint64_t give_up = now_ns() + 2000000000ull;
  while (count == 0 && now_ns() < give_up) {
  }
  croi_thread_state_general_regs_t regs;
  croi_info_thread_t thread;
  uint64_t counts[2];
  CHECK(540, sys(CROI_SYS_THREAD_READ_STATE, worker, CROI_THREAD_STATE_GENERAL_REGS, (uint64_t)&regs, sizeof regs, 0) ==
                 ERR_BAD_STATE &&
                 sys(CROI_SYS_TASK_SUSPEND, s->process, (uint64_t)&token, 0, 0, 0) == ERR_NOT_SUPPORTED &&
                 sys(CROI_SYS_TASK_SUSPEND, worker, (uint64_t)&token, 0, 0, 0) == 0 &&
                 (wait_for(worker, CROI_THREAD_SUSPENDED, 2000000000ull) & CROI_THREAD_SUSPENDED));
  uint64_t frozen = count;
  sleep_until(now_ns() + 20000000ull);
  CHECK(541, count == frozen &&
                 sys(CROI_SYS_THREAD_READ_STATE, worker, CROI_THREAD_STATE_GENERAL_REGS, (uint64_t)&regs, sizeof regs, 0) == 0 &&
                 sys6(CROI_SYS_OBJECT_GET_INFO, worker, CROI_INFO_THREAD, (uint64_t)&thread, sizeof thread,
                      (uint64_t)&counts[0], (uint64_t)&counts[1]) == 0 &&
                 thread.state == CROI_THREAD_STATE_SUSPENDED &&
                 croi_handle_close(token) == 0 &&
                 (wait_for(worker, CROI_THREAD_RUNNING, 2000000000ull) & CROI_THREAD_RUNNING));
  give_up = now_ns() + 2000000000ull;
  while (count == frozen && now_ns() < give_up) {
  }
  CHECK(542, count != frozen && sys(CROI_SYS_TASK_KILL, worker, 0, 0, 0, 0) == 0);
  join(worker);
  // A thread blocked in port_wait: suspended (the wait ends and is made
  // again once resumed), then it still gets the packet.
  uint32_t port = 0;
  CHECK(543, sys(CROI_SYS_PORT_CREATE, 0, (uint64_t)&port, 0, 0, 0) == 0);
  uint32_t sleeper = start_thread(s, port_sleeper, port);
  give_up = now_ns() + 2000000000ull;
  do {
    sys6(CROI_SYS_OBJECT_GET_INFO, sleeper, CROI_INFO_THREAD, (uint64_t)&thread, sizeof thread, (uint64_t)&counts[0],
         (uint64_t)&counts[1]);
  } while (thread.state != CROI_THREAD_STATE_BLOCKED_PORT && now_ns() < give_up);
  CHECK(544, thread.state == CROI_THREAD_STATE_BLOCKED_PORT &&
                 sys(CROI_SYS_TASK_SUSPEND, sleeper, (uint64_t)&token, 0, 0, 0) == 0 &&
                 (wait_for(sleeper, CROI_THREAD_SUSPENDED, 2000000000ull) & CROI_THREAD_SUSPENDED) &&
                 croi_handle_close(token) == 0);
  give_up = now_ns() + 2000000000ull;
  do {
    sys6(CROI_SYS_OBJECT_GET_INFO, sleeper, CROI_INFO_THREAD, (uint64_t)&thread, sizeof thread, (uint64_t)&counts[0],
         (uint64_t)&counts[1]);
  } while (thread.state != CROI_THREAD_STATE_BLOCKED_PORT && now_ns() < give_up);
  croi_port_packet_t wake = {0};
  CHECK(545, thread.state == CROI_THREAD_STATE_BLOCKED_PORT &&
                 croi_port_queue(port, &wake) == 0 &&
                 (wait_for(sleeper, CROI_SIGNAL_TASK_TERMINATED, 3000000000ull) & CROI_SIGNAL_TASK_TERMINATED));
  croi_handle_close(sleeper);
  croi_handle_close(port);
  // Memory: read our own; an unmapped address NOT_FOUND; a write into a
  // read-only mapping lands in a private copy (the VMO keeps its bytes).
  uint64_t secret = 0x5EC12E7, got = 0, actual = 0, at = 0;
  uint32_t vmo = 0;
  char byte = 0;
  CHECK(546, sys(CROI_SYS_PROCESS_READ_MEMORY, s->process, (uint64_t)&secret, (uint64_t)&got, 8, (uint64_t)&actual) == 0 &&
                 got == secret && actual == 8 &&
                 sys(CROI_SYS_PROCESS_READ_MEMORY, s->process, 0x10, (uint64_t)&got, 8, 0) == ERR_NOT_FOUND &&
                 sys(CROI_SYS_PROCESS_READ_MEMORY, s->process, (uint64_t)&secret, (uint64_t)&got, 0, 0) == ERR_INVALID_ARGS &&
                 sys(CROI_SYS_VMO_CREATE, PAGE, 0, (uint64_t)&vmo, 0, 0) == 0 &&
                 vmo_set(vmo, "A", 0, 1) == 0 &&
                 croi_vmar_map(s->vmar, CROI_VM_PERM_READ, 0, vmo, 0, PAGE, &at) == 0 &&
                 sys(CROI_SYS_PROCESS_WRITE_MEMORY, s->process, at, (uint64_t)"B", 1, (uint64_t)&actual) == 0 &&
                 actual == 1 && *(volatile char *)at == 'B' &&
                 vmo_get(vmo, &byte, 0, 1) == 0 && byte == 'A');
  croi_vmar_unmap(s->vmar, at, PAGE);
  croi_handle_close(vmo);
  return 0;
}

// K13g part 2: a debugger channel on our own process. A thread that hits
// a breakpoint.
static void breaker(uint64_t arg) {
  (void)arg;
#if defined(__x86_64__)
  __asm__ volatile("int3");
#elif defined(__aarch64__)
  __asm__ volatile("brk #0");
#else
  __asm__ volatile(".4byte 0x00100073");  // ebreak (uncompressed)
#endif
  sys(CROI_SYS_THREAD_EXIT, 0, 0, 0, 0, 0);
}

static void quiet(uint64_t arg) {
  (void)arg;
  sys(CROI_SYS_THREAD_EXIT, 0, 0, 0, 0, 0);
}

// The next exception on `channel`: its type, thread koid and handle.
static int next_exception(uint32_t channel, croi_exception_info_t *info, uint32_t *exception) {
  uint32_t actual[2];
  if (!(wait_for(channel, CROI_SIGNAL_READABLE, 3000000000ull) & CROI_SIGNAL_READABLE)) return 0;
  return chan_read(channel, info, exception, sizeof *info, 1, actual) == 0 && actual[1] == 1;
}

// The checks, with the debugger channel made (`channel`, our own
// process's), which the caller closes. (A failed CHECK exits the process,
// whose exit doesn't wait for its debugger: K13g's exitProcess.)
static int64_t debugger_checks(const startup_t *s, uint32_t *channel_out);

static int64_t debugger(const startup_t *s) {
  uint32_t channel = 0;
  int64_t result = debugger_checks(s, &channel);
  if (channel != 0) croi_handle_close(channel);
  return result;
}

static int64_t debugger_checks(const startup_t *s, uint32_t *channel_out) {
  uint32_t channel = 0, second = 0, exception = 0, job = 0, jobchannel = 0;
  croi_exception_info_t info;
  croi_info_process_t process;
  uint64_t counts[2];
  CHECK(550, sys(CROI_SYS_TASK_CREATE_EXCEPTION_CHANNEL, s->process, 2, (uint64_t)&channel, 0, 0) == ERR_INVALID_ARGS &&
                 sys(CROI_SYS_TASK_CREATE_EXCEPTION_CHANNEL, s->process, CROI_EXCEPTION_CHANNEL_DEBUGGER, (uint64_t)&channel,
                     0, 0) == 0 && (*channel_out = channel) &&
                 sys(CROI_SYS_TASK_CREATE_EXCEPTION_CHANNEL, s->process, CROI_EXCEPTION_CHANNEL_DEBUGGER, (uint64_t)&second,
                     0, 0) == ERR_ALREADY_BOUND &&
                 sys6(CROI_SYS_OBJECT_GET_INFO, s->process, CROI_INFO_PROCESS, (uint64_t)&process, sizeof process,
                      (uint64_t)&counts[0], (uint64_t)&counts[1]) == 0 &&
                 (process.flags & CROI_INFO_PROCESS_FLAG_DEBUGGER_ATTACHED));
  // A thread starting: THREAD_STARTING, its entry registers readable, the
  // report's type; then exiting: THREAD_EXITING, no registers.
  uint32_t thread = start_thread(s, quiet, 0);
  croi_thread_state_general_regs_t regs;
  croi_exception_report_t report;
  croi_info_thread_t state;
  uint32_t handled = CROI_EXCEPTION_STATE_HANDLED;
  CHECK(551, next_exception(channel, &info, &exception) && info.type == CROI_EXCP_THREAD_STARTING &&
                 info.tid == koid_of(thread) &&
                 sys(CROI_SYS_THREAD_READ_STATE, thread, CROI_THREAD_STATE_GENERAL_REGS, (uint64_t)&regs, sizeof regs, 0) == 0 &&
#if defined(__x86_64__)
                 regs.rip == (uint64_t)quiet &&
#elif defined(__aarch64__)
                 regs.pc == (uint64_t)quiet &&
#else
                 regs.pc == (uint64_t)quiet &&
#endif
                 sys6(CROI_SYS_OBJECT_GET_INFO, thread, CROI_INFO_THREAD_EXCEPTION_REPORT, (uint64_t)&report, sizeof report,
                      (uint64_t)&counts[0], (uint64_t)&counts[1]) == 0 &&
                 report.header.type == CROI_EXCP_THREAD_STARTING && report.header.size == sizeof report &&
                 sys6(CROI_SYS_OBJECT_GET_INFO, thread, CROI_INFO_THREAD, (uint64_t)&state, sizeof state, (uint64_t)&counts[0],
                      (uint64_t)&counts[1]) == 0 &&
                 state.state == CROI_THREAD_STATE_BLOCKED_EXCEPTION &&
                 state.wait_exception_channel_type == CROI_EXCEPTION_CHANNEL_TYPE_DEBUGGER &&
                 sys(CROI_SYS_OBJECT_SET_PROPERTY, exception, CROI_PROP_EXCEPTION_STATE, (uint64_t)&handled, 4, 0) == 0 &&
                 croi_handle_close(exception) == 0);
  CHECK(552, next_exception(channel, &info, &exception) && info.type == CROI_EXCP_THREAD_EXITING &&
                 sys(CROI_SYS_THREAD_READ_STATE, thread, CROI_THREAD_STATE_GENERAL_REGS, (uint64_t)&regs, sizeof regs, 0) ==
                     ERR_NOT_SUPPORTED &&
                 croi_handle_close(exception) == 0);
  join(thread);
  // A breakpoint: the debugger first (the report's arch part); it asks
  // for a second chance and gets it back after the thread's and process's
  // turns (no channels), then ends the thread.
  uint32_t second_chance = CROI_EXCEPTION_STRATEGY_SECOND_CHANCE, exit_state = CROI_EXCEPTION_STATE_THREAD_EXIT;
  thread = start_thread(s, breaker, 0);
  CHECK(553, next_exception(channel, &info, &exception) && info.type == CROI_EXCP_THREAD_STARTING &&
                 sys(CROI_SYS_OBJECT_SET_PROPERTY, exception, CROI_PROP_EXCEPTION_STATE, (uint64_t)&handled, 4, 0) == 0 &&
                 croi_handle_close(exception) == 0 &&
                 next_exception(channel, &info, &exception) && info.type == CROI_EXCP_SW_BREAKPOINT &&
                 sys6(CROI_SYS_OBJECT_GET_INFO, thread, CROI_INFO_THREAD_EXCEPTION_REPORT, (uint64_t)&report, sizeof report,
                      (uint64_t)&counts[0], (uint64_t)&counts[1]) == 0 &&
#if defined(__x86_64__)
                 report.context.arch.vector == 3 &&
#elif defined(__aarch64__)
                 (report.context.arch.esr >> 26) == 0x3C &&
#else
                 report.context.arch.cause == 3 &&
#endif
                 sys(CROI_SYS_OBJECT_SET_PROPERTY, exception, CROI_PROP_EXCEPTION_STRATEGY, (uint64_t)&second_chance, 4, 0) == 0 &&
                 croi_handle_close(exception) == 0 &&
                 next_exception(channel, &info, &exception) && info.type == CROI_EXCP_SW_BREAKPOINT &&
                 sys(CROI_SYS_OBJECT_SET_PROPERTY, exception, CROI_PROP_EXCEPTION_STATE, (uint64_t)&exit_state, 4, 0) == 0 &&
                 croi_handle_close(exception) == 0 &&
                 next_exception(channel, &info, &exception) && info.type == CROI_EXCP_THREAD_EXITING &&
                 croi_handle_close(exception) == 0);
  join(thread);
  // Refusals: a thread can't have a debugger channel; jobs take several.
  CHECK(554, sys(CROI_SYS_TASK_CREATE_EXCEPTION_CHANNEL, s->vmar, 0, (uint64_t)&second, 0, 0) == ERR_ACCESS_DENIED &&
                 sys(CROI_SYS_JOB_CREATE, s->job, 0, (uint64_t)&job, 0, 0) == 0 &&
                 sys(CROI_SYS_TASK_CREATE_EXCEPTION_CHANNEL, job, CROI_EXCEPTION_CHANNEL_DEBUGGER, (uint64_t)&jobchannel, 0, 0) == 0 &&
                 sys(CROI_SYS_TASK_CREATE_EXCEPTION_CHANNEL, job, CROI_EXCEPTION_CHANNEL_DEBUGGER, (uint64_t)&second, 0, 0) == 0);
  croi_info_job_t jinfo;
  CHECK(555, sys6(CROI_SYS_OBJECT_GET_INFO, job, CROI_INFO_JOB, (uint64_t)&jinfo, sizeof jinfo, (uint64_t)&counts[0],
                  (uint64_t)&counts[1]) == 0 && jinfo.debugger_attached == 1 &&
                 croi_handle_close(channel) == 0 && (*channel_out = 0, 1) &&
                 sys6(CROI_SYS_OBJECT_GET_INFO, s->process, CROI_INFO_PROCESS, (uint64_t)&process, sizeof process,
                      (uint64_t)&counts[0], (uint64_t)&counts[1]) == 0 &&
                 !(process.flags & CROI_INFO_PROCESS_FLAG_DEBUGGER_ATTACHED));
  uint32_t rest[3] = {jobchannel, second, job};
  sys(CROI_SYS_HANDLE_CLOSE, (uint64_t)rest, 3, 0, 0, 0);
  return 0;
}

// K13g part 3: single-step and a hardware breakpoint, from a software
// breakpoint the debugger catches (whose frame is the thread's own).
static void __attribute__((noinline)) watched_call(void) {
  __asm__ volatile("");
}

static void stepper(uint64_t arg) {
  (void)arg;
#if defined(__x86_64__)
  __asm__ volatile("int3; nop; nop; nop");
#elif defined(__aarch64__)
  __asm__ volatile("brk #0; nop; nop; nop");
#else
  __asm__ volatile(".4byte 0x00100073; nop; nop; nop");
#endif
  watched_call();
  sys(CROI_SYS_THREAD_EXIT, 0, 0, 0, 0, 0);
}

static int64_t stepping_checks(const startup_t *s, uint32_t *channel_out);

static int64_t stepping(const startup_t *s) {
  uint32_t channel = 0;
  int64_t result = stepping_checks(s, &channel);
  if (channel != 0) croi_handle_close(channel);
  return result;
}

static int resume(uint32_t exception) {
  uint32_t handled = CROI_EXCEPTION_STATE_HANDLED;
  return sys(CROI_SYS_OBJECT_SET_PROPERTY, exception, CROI_PROP_EXCEPTION_STATE, (uint64_t)&handled, 4, 0) == 0 &&
         croi_handle_close(exception) == 0;
}

static int64_t stepping_checks(const startup_t *s, uint32_t *channel_out) {
  uint32_t channel = 0, exception = 0, on = 1, off = 0;
  croi_exception_info_t info;
  croi_thread_state_general_regs_t regs;
  croi_thread_state_debug_regs_t debug_regs;
  CHECK(560, sys(CROI_SYS_TASK_CREATE_EXCEPTION_CHANNEL, s->process, CROI_EXCEPTION_CHANNEL_DEBUGGER, (uint64_t)&channel,
                 0, 0) == 0 && (*channel_out = channel));
  uint32_t thread = start_thread(s, stepper, 0);
  CHECK(561, next_exception(channel, &info, &exception) && info.type == CROI_EXCP_THREAD_STARTING && resume(exception) &&
                 next_exception(channel, &info, &exception) && info.type == CROI_EXCP_SW_BREAKPOINT &&
                 sys(CROI_SYS_THREAD_READ_STATE, thread, CROI_THREAD_STATE_GENERAL_REGS, (uint64_t)&regs, sizeof regs, 0) == 0);
#if defined(__x86_64__)
  uint64_t after = regs.rip;  // past the int3
#else
  regs.pc += 4;  // past brk / ebreak
  uint64_t after = regs.pc;
  CHECK(562, sys(CROI_SYS_THREAD_WRITE_STATE, thread, CROI_THREAD_STATE_GENERAL_REGS, (uint64_t)&regs, sizeof regs, 0) == 0);
#endif
  for (unsigned i = 0; i < sizeof debug_regs; i++) ((volatile char *)&debug_regs)[i] = 0;
#if defined(__x86_64__)
  debug_regs.dr[0] = (uint64_t)watched_call;
  debug_regs.dr7 = 1;  // L0, execute, one byte
#elif defined(__aarch64__)
  debug_regs.hw_bps[0].dbgbcr = 1;
  debug_regs.hw_bps[0].dbgbvr = (uint64_t)watched_call;
#endif
#if defined(__x86_64__) || defined(__aarch64__)
  CHECK(563, sys(CROI_SYS_THREAD_WRITE_STATE, thread, CROI_THREAD_STATE_SINGLE_STEP, (uint64_t)&on, 4, 0) == 0 &&
                 sys(CROI_SYS_THREAD_WRITE_STATE, thread, CROI_THREAD_STATE_DEBUG_REGS, (uint64_t)&debug_regs,
                     sizeof debug_regs, 0) == 0 &&
                 resume(exception) &&
                 next_exception(channel, &info, &exception) && info.type == CROI_EXCP_HW_BREAKPOINT &&
                 sys(CROI_SYS_THREAD_READ_STATE, thread, CROI_THREAD_STATE_GENERAL_REGS, (uint64_t)&regs, sizeof regs, 0) == 0);
#if defined(__x86_64__)
  CHECK(564, regs.rip == after + 1 &&  // one nop
                 sys(CROI_SYS_THREAD_READ_STATE, thread, CROI_THREAD_STATE_DEBUG_REGS, (uint64_t)&debug_regs, sizeof debug_regs,
                     0) == 0 && (debug_regs.dr6 & (1u << 14)));  // BS
#else
  CHECK(564, regs.pc == after + 4);
#endif
  CHECK(565, sys(CROI_SYS_THREAD_WRITE_STATE, thread, CROI_THREAD_STATE_SINGLE_STEP, (uint64_t)&off, 4, 0) == 0 &&
                 resume(exception) &&
                 next_exception(channel, &info, &exception) && info.type == CROI_EXCP_HW_BREAKPOINT &&
                 sys(CROI_SYS_THREAD_READ_STATE, thread, CROI_THREAD_STATE_GENERAL_REGS, (uint64_t)&regs, sizeof regs, 0) == 0 &&
                 sys(CROI_SYS_THREAD_READ_STATE, thread, CROI_THREAD_STATE_DEBUG_REGS, (uint64_t)&debug_regs, sizeof debug_regs,
                     0) == 0);
#if defined(__x86_64__)
  CHECK(566, regs.rip == (uint64_t)watched_call && (debug_regs.dr6 & 1u));  // B0
#else
  CHECK(566, regs.pc == (uint64_t)watched_call && debug_regs.hw_bps_count >= 1);
#endif
  for (unsigned i = 0; i < sizeof debug_regs; i++) ((volatile char *)&debug_regs)[i] = 0;
  CHECK(567, sys(CROI_SYS_THREAD_WRITE_STATE, thread, CROI_THREAD_STATE_DEBUG_REGS, (uint64_t)&debug_regs,
                 sizeof debug_regs, 0) == 0 && resume(exception));
#else
  CHECK(563, sys(CROI_SYS_THREAD_WRITE_STATE, thread, CROI_THREAD_STATE_SINGLE_STEP, (uint64_t)&on, 4, 0) ==
                 ERR_NOT_SUPPORTED &&
                 sys(CROI_SYS_THREAD_WRITE_STATE, thread, CROI_THREAD_STATE_DEBUG_REGS, (uint64_t)&debug_regs,
                     sizeof debug_regs, 0) == 0 &&
                 resume(exception));
  (void)after;
  (void)off;
#endif
  CHECK(568, next_exception(channel, &info, &exception) && info.type == CROI_EXCP_THREAD_EXITING &&
                 croi_handle_close(exception) == 0);
  join(thread);
  return 0;
}

// K13h: resizable VMOs.
static int64_t resizing(const startup_t *s) {
  uint32_t vmo = 0, plain = 0, weak = 0, child = 0, fixed = 0;
  uint64_t size = 0, at = 0, counts[2];
  croi_info_handle_basic_t basic;
  croi_info_vmo_t info;
  char byte = 1;
  // Created resizable: RESIZE on its handle, the info flag, the content
  // size the unaligned size; refusals.
  CHECK(570, sys(CROI_SYS_VMO_CREATE, 2 * PAGE + 100, CROI_VMO_CREATE_RESIZABLE | CROI_VMO_CREATE_UNBOUNDED,
                 (uint64_t)&vmo, 0, 0) == ERR_INVALID_ARGS &&
                 sys(CROI_SYS_VMO_CREATE, 2 * PAGE + 100, CROI_VMO_CREATE_RESIZABLE, (uint64_t)&vmo, 0, 0) == 0 &&
                 sys(CROI_SYS_OBJECT_GET_INFO, vmo, CROI_INFO_HANDLE_BASIC, (uint64_t)&basic, sizeof basic, 0) == 0 &&
                 (basic.rights & CROI_RIGHT_RESIZE) &&
                 sys6(CROI_SYS_OBJECT_GET_INFO, vmo, CROI_INFO_VMO, (uint64_t)&info, sizeof info, (uint64_t)&counts[0],
                      (uint64_t)&counts[1]) == 0 && (info.flags & CROI_INFO_VMO_RESIZABLE) && info.size_bytes == 3 * PAGE &&
                 sys(CROI_SYS_OBJECT_GET_PROPERTY, vmo, CROI_PROP_VMO_CONTENT_SIZE, (uint64_t)&size, 8, 0) == 0 && size == 2 * PAGE + 100 &&
                 sys(CROI_SYS_VMO_CREATE, PAGE, 0, (uint64_t)&plain, 0, 0) == 0 &&
                 sys(CROI_SYS_VMO_SET_SIZE, plain, 2 * PAGE, 0, 0, 0) == ERR_UNAVAILABLE &&
                 croi_handle_duplicate(vmo, RIGHT_READ | (1u << 3) | RIGHT_DUPLICATE, &weak, 0) == 0 &&
                 sys(CROI_SYS_VMO_SET_SIZE, weak, PAGE, 0, 0, 0) == ERR_ACCESS_DENIED);
  // Mapped past its end; shrunk to 10 bytes (the tail zeroed; a fault
  // past the end is OUT_OF_RANGE, the vmo suite's faultStatuses), then
  // grown and written through the mapping.
  CHECK(571, croi_vmar_map(s->vmar, CROI_VM_PERM_READ | CROI_VM_PERM_WRITE, 0, vmo, 0,
                  4 * PAGE, &at) == 0 &&
                 croi_vmar_map(s->vmar, CROI_VM_PERM_READ | CROI_VM_REQUIRE_NON_RESIZABLE, 0,
                      vmo, 0, PAGE, &size) == ERR_NOT_SUPPORTED);
  ((volatile char *)at)[20] = 'x';
  ((volatile char *)at)[PAGE] = 'y';
  CHECK(572, sys(CROI_SYS_VMO_SET_SIZE, vmo, 10, 0, 0, 0) == 0 &&
                 croi_vmo_size(vmo, &size) == 0 && size == PAGE &&
                 sys(CROI_SYS_OBJECT_GET_PROPERTY, vmo, CROI_PROP_VMO_CONTENT_SIZE, (uint64_t)&size, 8, 0) == 0 && size == 10 &&
                 ((volatile char *)at)[20] == 0 &&
                 sys(CROI_SYS_VMO_SET_SIZE, vmo, 3 * PAGE, 0, 0, 0) == 0 &&
                 vmo_get(vmo, &byte, PAGE, 1) == 0 && byte == 0);
  ((volatile char *)at)[2 * PAGE] = 'z';
  CHECK(573, vmo_get(vmo, &byte, 2 * PAGE, 1) == 0 && byte == 'z');
  // Children: resizable only when asked for.
  CHECK(574, sys6(CROI_SYS_VMO_CREATE_CHILD, vmo, CROI_VMO_CHILD_SNAPSHOT_AT_LEAST_ON_WRITE | CROI_VMO_CHILD_RESIZABLE, 0,
                  PAGE, (uint64_t)&child, 0) == 0 &&
                 sys(CROI_SYS_VMO_SET_SIZE, child, 4 * PAGE, 0, 0, 0) == 0 &&
                 croi_handle_close(child) == 0 &&
                 sys6(CROI_SYS_VMO_CREATE_CHILD, vmo, CROI_VMO_CHILD_SNAPSHOT_AT_LEAST_ON_WRITE, 0, PAGE, (uint64_t)&child,
                      0) == 0 &&
                 sys(CROI_SYS_OBJECT_GET_INFO, child, CROI_INFO_HANDLE_BASIC, (uint64_t)&basic, sizeof basic, 0) == 0 &&
                 !(basic.rights & CROI_RIGHT_RESIZE) &&
                 sys(CROI_SYS_VMO_SET_SIZE, child, 2 * PAGE, 0, 0, 0) == ERR_UNAVAILABLE);
  // A resizable pager VMO grows into zeros nobody is asked for, reported
  // as a dirty zero range until written back.
  uint32_t pg = 0, port = 0, paged = 0;
  croi_vmo_dirty_range_t ranges[4];
  CHECK(575, sys(CROI_SYS_PAGER_CREATE, 0, (uint64_t)&pg, 0, 0, 0) == 0 &&
                 sys(CROI_SYS_PORT_CREATE, 0, (uint64_t)&port, 0, 0, 0) == 0 &&
                 sys6(CROI_SYS_PAGER_CREATE_VMO, pg, CROI_VMO_CREATE_RESIZABLE, port, 1, PAGE, (uint64_t)&paged) == 0 &&
                 sys(CROI_SYS_VMO_SET_SIZE, paged, 3 * PAGE, 0, 0, 0) == 0 &&
                 sys6(CROI_SYS_PAGER_QUERY_DIRTY_RANGES, pg | (uint64_t)paged << 32, 0, 3 * PAGE, (uint64_t)ranges,
                      sizeof ranges, (uint64_t)counts) == 0 && counts[1] == 1 && ranges[0].offset == PAGE &&
                 ranges[0].length == 2 * PAGE && ranges[0].options == CROI_VMO_DIRTY_RANGE_IS_ZERO &&
                 sys6(CROI_SYS_PAGER_OP_RANGE, pg, CROI_PAGER_OP_WRITEBACK_END, paged, PAGE, 2 * PAGE, 0) == 0 &&
                 sys6(CROI_SYS_PAGER_QUERY_DIRTY_RANGES, pg | (uint64_t)paged << 32, 0, 3 * PAGE, (uint64_t)ranges,
                      sizeof ranges, (uint64_t)counts) == 0 && counts[1] == 1 && ranges[0].length == 2 * PAGE &&
                 // (K14k: END without BEGIN cleans nothing; BEGIN then
                 // END hands the zeros back.)
                 sys6(CROI_SYS_PAGER_OP_RANGE, pg, CROI_PAGER_OP_WRITEBACK_BEGIN, paged, PAGE, 2 * PAGE, 0) == 0 &&
                 sys6(CROI_SYS_PAGER_OP_RANGE, pg, CROI_PAGER_OP_WRITEBACK_END, paged, PAGE, 2 * PAGE, 0) == 0 &&
                 sys6(CROI_SYS_PAGER_QUERY_DIRTY_RANGES, pg | (uint64_t)paged << 32, 0, 3 * PAGE, (uint64_t)ranges,
                      sizeof ranges, (uint64_t)counts) == 0 && counts[1] == 0);
  croi_vmar_unmap(s->vmar, at, 4 * PAGE);
  uint32_t rest[8] = {vmo, plain, weak, child, fixed, pg, port, paged};
  sys(CROI_SYS_HANDLE_CLOSE, (uint64_t)rest, 8, 0, 0, 0);
  return 0;
}

// K13i: smc_call. arm64: PSCI_VERSION through a one-function SMC resource
// (QEMU's PSCI answers through the FADT's conduit); a function outside it
// refused; the kernel's PSCI calls (CPU_OFF, SYSTEM_OFF) refused even to
// the root resource. Elsewhere NOT_SUPPORTED.
static int64_t smc(const startup_t *s) {
  croi_smc_parameters_t params;
  croi_smc_result_t result;
  for (unsigned i = 0; i < sizeof params; i++) ((volatile char *)&params)[i] = 0;
  params.func_id = 0x84000000u;  // PSCI_VERSION
  CHECK(580, sys(CROI_SYS_SMC_CALL, s->resource, 0, (uint64_t)&result, 0, 0) == ERR_INVALID_ARGS);
#if defined(__aarch64__)
  uint32_t one = 0, cpu_off = 0;
  CHECK(581, resource_create(s->resource, CROI_RSRC_KIND_SMC, 0x84000000u, 1, &one) == 0 &&
                 sys(CROI_SYS_SMC_CALL, one, (uint64_t)&params, (uint64_t)&result, 0, 0) == 0 &&
                 result.arg0 >= 2 && result.arg0 < 0x80000000u);
  params.func_id = 0x84000004u;  // AFFINITY_INFO: not this resource's
  CHECK(582, sys(CROI_SYS_SMC_CALL, one, (uint64_t)&params, (uint64_t)&result, 0, 0) == ERR_OUT_OF_RANGE &&
                 resource_create(s->resource, CROI_RSRC_KIND_SMC, 0x84000002u, 1, &cpu_off) == ERR_ACCESS_DENIED);
  params.func_id = 0x84000008u;  // SYSTEM_OFF: the kernel's
  CHECK(583, sys(CROI_SYS_SMC_CALL, s->resource, (uint64_t)&params, (uint64_t)&result, 0, 0) == ERR_ACCESS_DENIED);
  croi_handle_close(one);
#else
  CHECK(581, sys(CROI_SYS_SMC_CALL, s->resource, (uint64_t)&params, (uint64_t)&result, 0, 0) == ERR_NOT_SUPPORTED);
#endif
  return 0;
}

// Requirement 19's post-mortem freeze (Fuchsia's "Limbo", user space on
// Zircon's mechanisms): a crashed thread stays in its exception while the
// handler holds the exception handle; meanwhile its registers and the
// process's memory are read, and the handle moves over a channel to
// another holder (a debugger), the thread still frozen, until released.
static void crasher(uint64_t arg) {
  *(volatile uint64_t *)arg = 0xC0FFEE;  // in the caller's frame: no writable statics here
  *(volatile uint64_t *)0x10 = 1;  // a fatal page fault
  sys(CROI_SYS_THREAD_EXIT, 0, 0, 0, 0, 0);
}

static int64_t postmortem_checks(const startup_t *s, uint32_t *channel_out);

static int64_t postmortem(const startup_t *s) {
  uint32_t channel = 0;
  int64_t result = postmortem_checks(s, &channel);
  if (channel != 0) croi_handle_close(channel);
  return result;
}

static int64_t postmortem_checks(const startup_t *s, uint32_t *channel_out) {
  uint32_t channel = 0, exception = 0, a = 0, b = 0, moved = 0, actual[2];
  croi_exception_info_t info;
  croi_thread_state_general_regs_t regs;
  croi_exception_report_t report;
  croi_info_thread_t state;
  uint64_t counts[2], marker = 0;
  volatile uint64_t crash_marker = 0;
  CHECK(590, sys(CROI_SYS_TASK_CREATE_EXCEPTION_CHANNEL, s->process, 0, (uint64_t)&channel, 0, 0) == 0 &&
                 (*channel_out = channel));
  uint32_t thread = start_thread(s, crasher, (uint64_t)&crash_marker);
  CHECK(591, next_exception(channel, &info, &exception) && info.type == CROI_EXCP_FATAL_PAGE_FAULT &&
                 sys(CROI_SYS_THREAD_READ_STATE, thread, CROI_THREAD_STATE_GENERAL_REGS, (uint64_t)&regs, sizeof regs, 0) == 0 &&
                 sys6(CROI_SYS_OBJECT_GET_INFO, thread, CROI_INFO_THREAD_EXCEPTION_REPORT, (uint64_t)&report, sizeof report,
                      (uint64_t)&counts[0], (uint64_t)&counts[1]) == 0 &&
#if defined(__x86_64__)
                 report.context.arch.cr2 == 0x10 &&
#elif defined(__aarch64__)
                 report.context.arch.far == 0x10 &&
#else
                 report.context.arch.tval == 0x10 &&
#endif
                 sys(CROI_SYS_PROCESS_READ_MEMORY, s->process, (uint64_t)&crash_marker, (uint64_t)&marker, 8, 0) == 0 &&
                 marker == 0xC0FFEE);
  // Handed to another holder: still frozen in its exception.
  CHECK(592, sys(CROI_SYS_CHANNEL_CREATE, 0, (uint64_t)&a, (uint64_t)&b, 0, 0) == 0 &&
                 croi_channel_write(a, 0, "pm", 2, &exception, 1) == 0 &&
                 croi_channel_read(b, 0, &marker, &moved, 8, 1, &actual[0], &actual[1]) == 0 && actual[1] == 1);
  sleep_until(now_ns() + 20000000ull);
  uint32_t exit_state = CROI_EXCEPTION_STATE_THREAD_EXIT;
  CHECK(593, sys6(CROI_SYS_OBJECT_GET_INFO, thread, CROI_INFO_THREAD, (uint64_t)&state, sizeof state, (uint64_t)&counts[0],
                  (uint64_t)&counts[1]) == 0 &&
                 state.state == CROI_THREAD_STATE_BLOCKED_EXCEPTION &&
                 sys(CROI_SYS_OBJECT_SET_PROPERTY, moved, CROI_PROP_EXCEPTION_STATE, (uint64_t)&exit_state, 4, 0) == 0 &&
                 croi_handle_close(moved) == 0 &&
                 (wait_for(thread, CROI_SIGNAL_TASK_TERMINATED, 3000000000ull) & CROI_SIGNAL_TASK_TERMINATED));
  croi_handle_close(thread);
  croi_handle_close(a);
  croi_handle_close(b);
  return 0;
}

// Todhchai's report (2026-10-11): a contended futex lock whose waits carry
// a far-future finite deadline (INT64_MAX >> 1) must behave like one
// waiting forever. Drepper's mutex (0 free, 1 locked, 2 contended).
typedef struct {
  volatile uint32_t word;
  volatile uint64_t counter;
  uint64_t deadline;
  uint64_t rounds;
} futex_lock_t;

static void futex_lock(futex_lock_t *l) {
  uint32_t c = 0;
  if (__atomic_compare_exchange_n(&l->word, &c, 1, false, __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) return;
  if (c != 2) c = __atomic_exchange_n(&l->word, 2, __ATOMIC_ACQUIRE);
  while (c != 0) {
    sys(CROI_SYS_FUTEX_WAIT, (uint64_t)&l->word, 2, 0, l->deadline, 0);
    c = __atomic_exchange_n(&l->word, 2, __ATOMIC_ACQUIRE);
  }
}

static void futex_unlock(futex_lock_t *l) {
  if (__atomic_fetch_sub(&l->word, 1, __ATOMIC_RELEASE) != 1) {
    __atomic_store_n(&l->word, 0, __ATOMIC_RELEASE);
    sys(CROI_SYS_FUTEX_WAKE, (uint64_t)&l->word, 1, 0, 0, 0);
  }
}

static void futex_locker(uint64_t arg) {
  futex_lock_t *l = (futex_lock_t *)arg;
  for (uint64_t i = 0; i < l->rounds; i++) {
    futex_lock(l);
    l->counter = l->counter + 1;
    futex_unlock(l);
  }
  sys(CROI_SYS_THREAD_EXIT, 0, 0, 0, 0, 0);
}

static uint64_t contended_futex(const startup_t *s, uint64_t deadline) {
  futex_lock_t l = {0, 0, deadline, 2000};
  uint32_t threads[4];
  uint64_t start = now_ns();
  for (int i = 0; i < 4; i++) threads[i] = start_thread(s, futex_locker, (uint64_t)&l);
  for (int i = 0; i < 4; i++) {
    wait_for(threads[i], CROI_SIGNAL_TASK_TERMINATED, 60000000000ull);
    croi_handle_close(threads[i]);
  }
  return l.counter == 4 * 2000 ? now_ns() - start : ~0ull;
}

static int64_t futex_deadlines(const startup_t *s) {
  // The lock works with waits that never time out and with ones 146 years
  // out (under KVM the latter once took ~2000x longer: the kernel's time
  // self-test checks the cause, a hardware timer armed past what KVM can
  // convert).
  CHECK(620, contended_futex(s, 0x7FFFFFFFFFFFFFFFull) != ~0ull &&
                 contended_futex(s, 0x7FFFFFFFFFFFFFFFull >> 1) != ~0ull);
  return 0;
}

// K14f: page loaning. A contiguous VMO's decommitted pages are lent (free
// loaned memory grows by them, the VMO's committed bytes shrink); a
// mapping over them faults them back, COMMIT takes them back, both zeroed,
// and the VMO's end takes back what it lent. Slices refuse lent pages.
static uint64_t committed_of(uint32_t vmo, uint64_t *events);
static int64_t reclaim_hook(uint64_t op, uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t e);

static int kmem_loaned(const startup_t *s, uint64_t *loaned) {
  croi_info_kmem_stats_t k;
  uint64_t counts[2];
  if (get_info(s->resource, CROI_INFO_KMEM_STATS, &k, sizeof k, counts) != 0) return 0;
  *loaned = k.free_loaned_bytes;
  return 1;
}

static int64_t page_loaning(const startup_t *s) {
  uint32_t iommu = 0, bti = 0, vmo = 0, slice = 0;
  uint8_t desc = 0;
  uint64_t before = 0, created = 0, lent = 0, now = 0;
  CHECK(636, kmem_loaned(s, &before) &&
                 sys(CROI_SYS_IOMMU_CREATE, s->resource, CROI_IOMMU_TYPE_STUB, (uint64_t)&desc, 1, (uint64_t)&iommu) == 0 &&
                 sys(CROI_SYS_BTI_CREATE, iommu, 0, 0, (uint64_t)&bti, 0) == 0 &&
                 sys(CROI_SYS_VMO_CREATE_CONTIGUOUS, bti, 4 * PAGE, 0, (uint64_t)&vmo, 0) == 0 && kmem_loaned(s, &created));
  char page[PAGE];
  for (int i = 0; i < 4; i++) {
    for (int j = 0; j < PAGE; j++) page[j] = (char)('A' + i);
    vmo_set(vmo, page, (uint64_t)i * PAGE, PAGE);
  }
  // Decommit lends pages 1 and 2; a slice can't be made over them, nor a
  // decommit done while one exists.
  CHECK(637, sys6(CROI_SYS_VMO_OP_RANGE, vmo, CROI_VMO_OP_DECOMMIT, PAGE, 2 * PAGE, 0, 0) == 0 &&
                 committed_of(vmo, 0) == 2 * PAGE && kmem_loaned(s, &lent) && lent == created + 2 * PAGE);
  CHECK(638, sys6(CROI_SYS_VMO_CREATE_CHILD, vmo, CROI_VMO_CHILD_SLICE, 0, PAGE, (uint64_t)&slice, 0) == ERR_BAD_STATE);
  // Mapped: the pages kept read as written; touching a lent one takes it
  // back, zeroed.
  uint64_t at = 0;
  CHECK(639, croi_vmar_map(s->vmar, CROI_VM_PERM_READ | CROI_VM_PERM_WRITE, 0, vmo, 0,
                  4 * PAGE, &at) == 0);
  volatile const char *m = (volatile const char *)at;
  CHECK(640, m[0] == 'A' && m[3 * PAGE + 7] == 'D' && m[PAGE + 9] == 0 && committed_of(vmo, 0) == 3 * PAGE &&
                 kmem_loaned(s, &now) && now == created + PAGE);
  // COMMIT takes the other back, zeroed; then all four are its own again.
  CHECK(641, sys6(CROI_SYS_VMO_OP_RANGE, vmo, CROI_VMO_OP_COMMIT, 2 * PAGE, PAGE, 0, 0) == 0 &&
                 vmo_get(vmo, page, 2 * PAGE, PAGE) == 0 && page[0] == 0 &&
                 page[PAGE - 1] == 0 && committed_of(vmo, 0) == 4 * PAGE && kmem_loaned(s, &now) && now == created);
  // With a slice, no decommit; without, lent again and closed while lent:
  // the pages come back to the VMO's end and to wherever it came from.
  CHECK(642, sys6(CROI_SYS_VMO_CREATE_CHILD, vmo, CROI_VMO_CHILD_SLICE, 0, PAGE, (uint64_t)&slice, 0) == 0 &&
                 sys6(CROI_SYS_VMO_OP_RANGE, vmo, CROI_VMO_OP_DECOMMIT, 0, PAGE, 0, 0) == ERR_BAD_STATE &&
                 croi_handle_close(slice) == 0);
  croi_vmar_unmap(s->vmar, at, 4 * PAGE);
  CHECK(643, sys6(CROI_SYS_VMO_OP_RANGE, vmo, CROI_VMO_OP_DECOMMIT, 0, 4 * PAGE, 0, 0) == 0 &&
                 committed_of(vmo, 0) == 0 && croi_handle_close(vmo) == 0 &&
                 kmem_loaned(s, &now) && now == before);
  uint32_t handles[2] = {bti, iommu};
  sys(CROI_SYS_HANDLE_CLOSE, (uint64_t)handles, 2, 0, 0, 0);
  return 0;
}

// K14f, part 2: borrowers. A pager VMO's clean pages move onto lent pages
// at an aging pass (lent memory goes down by them, contents kept); a
// write or a pin swaps one back to an ordinary page; the lender taking
// its pages back evicts the borrowers, whose pager supplies them again.
// With this the only pager VMO, its pages 0 and 1 borrow the contiguous
// VMO's two pages (the loaned list hands out the latest lent first).
static int64_t page_borrowing(const startup_t *s) {
  uint32_t pg = 0, port = 0, vmo = 0, aux = 0, iommu = 0, bti = 0, contig = 0, pmt = 0;
  uint8_t desc = 0;
  char page[PAGE];
  CHECK(644, sys(CROI_SYS_PAGER_CREATE, 0, (uint64_t)&pg, 0, 0, 0) == 0 &&
                 sys(CROI_SYS_PORT_CREATE, 0, (uint64_t)&port, 0, 0, 0) == 0 &&
                 sys6(CROI_SYS_PAGER_CREATE_VMO, pg, 0, port, 92, 4 * PAGE, (uint64_t)&vmo) == 0 &&
                 sys(CROI_SYS_VMO_CREATE, 4 * PAGE, 0, (uint64_t)&aux, 0, 0) == 0 &&
                 sys(CROI_SYS_IOMMU_CREATE, s->resource, CROI_IOMMU_TYPE_STUB, (uint64_t)&desc, 1, (uint64_t)&iommu) == 0 &&
                 sys(CROI_SYS_BTI_CREATE, iommu, 0, 0, (uint64_t)&bti, 0) == 0 &&
                 sys(CROI_SYS_VMO_CREATE_CONTIGUOUS, bti, 2 * PAGE, 0, (uint64_t)&contig, 0) == 0);
  for (uint64_t i = 0; i < 4; i++) {
    for (int j = 0; j < PAGE; j++) page[j] = (char)('p' + i);
    vmo_set(aux, page, i * PAGE, PAGE);
  }
  volatile uint64_t slot[8] = {port, pg, vmo, 0, 0, 0, 0, 92};
  uint64_t lent0 = 0, lent1 = 0, lent2 = 0, lent3 = 0;
  CHECK(645, sys6(CROI_SYS_PAGER_SUPPLY_PAGES, pg, vmo, 0, 4 * PAGE, aux, 0) == 0 &&
                 sys6(CROI_SYS_VMO_OP_RANGE, contig, CROI_VMO_OP_DECOMMIT, 0, 2 * PAGE, 0, 0) == 0 &&
                 kmem_loaned(s, &lent0) && reclaim_hook(6, 1, 0, 0, 0, 0) == 0 && kmem_loaned(s, &lent1) &&
                 lent0 - lent1 == 4 * PAGE);
  uint32_t server = start_thread(s, pager_server, (uint64_t)slot);
  int intact = 1;
  for (uint64_t i = 0; i < 4; i++) {
    intact &= vmo_get(vmo, page, i * PAGE, PAGE) == 0 && page[0] == (char)('p' + i) &&
              page[PAGE - 1] == (char)('p' + i);
  }
  // Borrowed, the pages read as supplied; a write swaps page 2 back to an
  // ordinary page (its lent one free again).
  CHECK(646, intact && slot[3] == 0 && vmo_set(vmo, "X", 2 * PAGE, 1) == 0 &&
                 kmem_loaned(s, &lent2) && lent2 == lent1 + PAGE &&
                 vmo_get(vmo, page, 2 * PAGE, PAGE) == 0 && page[0] == 'X' &&
                 page[1] == 'r');
  // The contiguous VMO takes its pages back: pages 0 and 1 are evicted
  // from the pager VMO, then asked of the pager again; page 3 stays.
  CHECK(647, sys6(CROI_SYS_VMO_OP_RANGE, contig, CROI_VMO_OP_COMMIT, 0, 2 * PAGE, 0, 0) == 0 &&
                 committed_of(contig, 0) == 2 * PAGE && committed_of(vmo, 0) == 2 * PAGE &&
                 kmem_loaned(s, &lent3) && lent3 == lent2 &&
                 vmo_get(contig, page, PAGE, PAGE) == 0 && page[0] == 0);
  CHECK(648, vmo_get(vmo, page, 0, PAGE) == 0 && page[0] == 'A' &&
                 vmo_get(vmo, page, PAGE, PAGE) == 0 && page[0] == 'B' &&
                 slot[3] == 2 && vmo_get(vmo, page, 3 * PAGE, PAGE) == 0 && page[0] == 's');
  // A pin swaps the borrowed page 3 back first.
  uint64_t addr = 0;
  CHECK(649, bti_pin(bti, CROI_BTI_PERM_READ, vmo, 1, 3 * PAGE, PAGE, &addr, &pmt) == 0 && kmem_loaned(s, &lent0) &&
                 lent0 == lent3 + PAGE && sys(CROI_SYS_PMT_UNPIN, pmt, 0, 0, 0, 0) == 0 &&
                 vmo_get(vmo, page, 3 * PAGE, PAGE) == 0 && page[0] == 's');
  sys(CROI_SYS_PAGER_DETACH_VMO, pg, vmo, 0, 0, 0);
  wait_for(server, CROI_SIGNAL_TASK_TERMINATED, 3000000000ull);
  uint32_t handles[] = {server, vmo, aux, port, pg, contig, bti, iommu};
  for (int i = 0; i < 8; i++) croi_handle_close(handles[i]);
  return 0;
}

// K14a: reclamation. A pager VMO's clean pages are evicted oldest first
// (DONT_NEED first, ALWAYS_NEED and dirty pages kept, ALWAYS_NEED given up
// at OOM) and come back from the pager; a discardable VMO's lock states and
// its discard. (The memory-pressure levels moved to the Swift memory
// suite when V1 cut system_get_event, D31.) Test hooks (syscall 6): 6
// aging passes, 7 evict(pages, min age, ignore hints).
static int64_t reclaim_hook(uint64_t op, uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t e) {
  return sys6(CROI_SYS_TEST, op, a, b, c, d, e);
}

static uint64_t committed_of(uint32_t vmo, uint64_t *events) {
  croi_info_vmo_t v;
  uint64_t counts[2] = {0, 0};
  if (get_info(vmo, CROI_INFO_VMO, &v, sizeof v, counts) != 0) return ~0ull;
  if (events) *events = v.committed_change_events;
  return v.committed_bytes;
}

static int64_t reclaim(const startup_t *s) {
  uint32_t pg = 0, port = 0, vmo = 0, aux = 0;
  CHECK(600, sys(CROI_SYS_PAGER_CREATE, 0, (uint64_t)&pg, 0, 0, 0) == 0 &&
                 sys(CROI_SYS_PORT_CREATE, 0, (uint64_t)&port, 0, 0, 0) == 0 &&
                 sys6(CROI_SYS_PAGER_CREATE_VMO, pg, 0, port, 90, 8 * PAGE, (uint64_t)&vmo) == 0 &&
                 sys(CROI_SYS_VMO_CREATE, 8 * PAGE, 0, (uint64_t)&aux, 0, 0) == 0);
  // Supplied up front as 'a' + index; the server supplies 'A' + index
  // later, so a page read again after eviction shows where it came from.
  char page[PAGE];
  for (uint64_t i = 0; i < 8; i++) {
    for (int j = 0; j < PAGE; j++) page[j] = (char)('a' + i);
    vmo_set(aux, page, i * PAGE, PAGE);
  }
  volatile uint64_t slot[8] = {port, pg, vmo, 0, 0, 0, 0, 90};
  uint64_t at = 0, events = 0;
  CHECK(601, sys6(CROI_SYS_PAGER_SUPPLY_PAGES, pg, vmo, 0, 8 * PAGE, aux, 0) == 0 &&
                 croi_vmar_map(s->vmar, CROI_VM_PERM_READ, 0, vmo, 0, 8 * PAGE,
                      &at) == 0);
  uint32_t server = start_thread(s, pager_server, (uint64_t)slot);
  int touched = 1;
  for (uint64_t i = 0; i < 8; i++) touched &= *(volatile char *)(at + i * PAGE) == (char)('a' + i);
  // An aging pass takes the accessed bits (every page age 1); then page 1
  // ALWAYS_NEED, page 2 DONT_NEED, page 3 dirty. The watchdog's eviction
  // (ages 6 and up) takes only page 2.
  CHECK(602, touched && committed_of(vmo, &events) == 8 * PAGE && events == 0 &&
                 reclaim_hook(6, 1, 0, 0, 0, 0) == 0 &&
                 sys6(CROI_SYS_VMO_OP_RANGE, vmo, CROI_VMO_OP_ALWAYS_NEED, PAGE, PAGE, 0, 0) == 0 &&
                 sys6(CROI_SYS_VMO_OP_RANGE, vmo, CROI_VMO_OP_DONT_NEED, 2 * PAGE, PAGE, 0, 0) == 0 &&
                 sys6(CROI_SYS_VMO_OP_RANGE, vmo, CROI_VMO_OP_DONT_NEED, 0, 9 * PAGE, 0, 0) == ERR_OUT_OF_RANGE &&
                 sys6(CROI_SYS_VMO_OP_RANGE, aux, CROI_VMO_OP_DONT_NEED, 0, PAGE, 0, 0) == 0 &&  // ignored
                 vmo_set(vmo, "D", 3 * PAGE, 1) == 0);
  CHECK(603, reclaim_hook(7, 100, 6, 0, 0, 0) == 1 && committed_of(vmo, &events) == 7 * PAGE && events == 1 &&
                 slot[3] == 0);
  // Read again: the pager is asked (one READ) and supplies 'C'.
  CHECK(604, *(volatile char *)(at + 2 * PAGE) == 'C' && slot[3] == 1 && committed_of(vmo, 0) == 8 * PAGE);
  // Six passes untouched: every clean page is old; ALWAYS_NEED and the
  // dirty page stay.
  croi_info_kmem_stats_t k;
  CHECK(605, reclaim_hook(6, 6, 0, 0, 0, 0) == 0 &&
                 info(s->resource, CROI_INFO_KMEM_STATS, &k, sizeof k) == 0 &&
                 k.vmo_reclaim_total_bytes >= 7 * PAGE && k.vmo_reclaim_oldest_bytes >= 7 * PAGE &&
                 reclaim_hook(7, 100, 6, 0, 0, 0) == 6 && committed_of(vmo, &events) == 2 * PAGE && events >= 2 &&
                 *(volatile char *)(at + PAGE) == 'b' && slot[3] == 1);
  // At OOM the hint gives way (ages 2 and up; page 1 was just read, so
  // two passes first); the dirty page stays.
  CHECK(606, reclaim_hook(6, 2, 0, 0, 0, 0) == 0 && reclaim_hook(7, 100, 2, 1, 0, 0) == 1 && committed_of(vmo, 0) == PAGE &&
                 *(volatile char *)(at + 3 * PAGE) == 'D' && *(volatile char *)at == 'A' && slot[3] == 2);
  croi_vmar_unmap(s->vmar, at, 8 * PAGE);
  CHECK(607, sys(CROI_SYS_PAGER_DETACH_VMO, pg, vmo, 0, 0, 0) == 0 &&
                 wait_for(server, CROI_SIGNAL_TASK_TERMINATED, 3000000000ull));
  croi_handle_close(server);
  croi_handle_close(vmo);
  croi_handle_close(port);
  croi_handle_close(pg);

  // Discardable: the whole range only, nested locks, the state LOCK
  // reports; unlocked and old, discarded whole; NOT_FOUND until locked.
  uint32_t d = 0, child = 0;
  croi_vmo_lock_state_t st;
  char buf[4] = {1, 1, 1, 1};
  croi_info_vmo_t v;
  uint64_t counts[2] = {0, 0};
  CHECK(610, sys(CROI_SYS_VMO_CREATE, 4 * PAGE, CROI_VMO_CREATE_DISCARDABLE, (uint64_t)&d, 0, 0) == 0 &&
                 get_info(d, CROI_INFO_VMO, &v, sizeof v, counts) == 0 && (v.flags & CROI_INFO_VMO_DISCARDABLE) &&
                 sys6(CROI_SYS_VMO_OP_RANGE, d, CROI_VMO_OP_UNLOCK, 0, 4 * PAGE, 0, 0) == ERR_BAD_STATE &&
                 sys6(CROI_SYS_VMO_OP_RANGE, d, CROI_VMO_OP_LOCK, 0, PAGE, (uint64_t)&st, sizeof st) ==
                     ERR_OUT_OF_RANGE &&
                 sys6(CROI_SYS_VMO_OP_RANGE, d, CROI_VMO_OP_LOCK, 0, 4 * PAGE, (uint64_t)&st, 8) == ERR_INVALID_ARGS &&
                 sys6(CROI_SYS_VMO_OP_RANGE, d, CROI_VMO_OP_UNLOCK, 0, 4 * PAGE, 0, 0) == ERR_BAD_STATE &&
                 sys6(CROI_SYS_VMO_OP_RANGE, aux, CROI_VMO_OP_LOCK, 0, 8 * PAGE, (uint64_t)&st, sizeof st) ==
                     ERR_NOT_SUPPORTED &&
                 sys6(CROI_SYS_VMO_CREATE_CHILD, d, CROI_VMO_CHILD_SNAPSHOT_AT_LEAST_ON_WRITE, 0, PAGE,
                      (uint64_t)&child, 0) == ERR_NOT_SUPPORTED &&
                 sys(CROI_SYS_VMO_SET_CACHE_POLICY, d, CROI_CACHE_POLICY_UNCACHED, 0, 0, 0) == ERR_BAD_STATE);
  CHECK(611, sys6(CROI_SYS_VMO_OP_RANGE, d, CROI_VMO_OP_LOCK, 0, 4 * PAGE, (uint64_t)&st, sizeof st) == 0 &&
                 st.offset == 0 && st.size == 4 * PAGE && st.discarded_size == 0 &&
                 sys6(CROI_SYS_VMO_OP_RANGE, d, CROI_VMO_OP_TRY_LOCK, 0, 4 * PAGE, 0, 0) == 0 &&
                 vmo_set(d, "xyz", PAGE, 3) == 0 &&
                 sys6(CROI_SYS_VMO_OP_RANGE, d, CROI_VMO_OP_UNLOCK, 0, 4 * PAGE, 0, 0) == 0 &&
                 reclaim_hook(6, 6, 0, 0, 0, 0) == 0 &&
                 reclaim_hook(7, 100, 6, 0, 0, 0) == 0 &&  // still locked once
                 committed_of(d, 0) == PAGE &&
                 sys6(CROI_SYS_VMO_OP_RANGE, d, CROI_VMO_OP_UNLOCK, 0, 4 * PAGE, 0, 0) == 0 &&
                 info(s->resource, CROI_INFO_KMEM_STATS, &k, sizeof k) == 0 &&
                 k.vmo_discardable_unlocked_bytes >= PAGE);
  CHECK(612, reclaim_hook(6, 6, 0, 0, 0, 0) == 0 && reclaim_hook(7, 100, 6, 0, 0, 0) == 1 &&
                 committed_of(d, &events) == 0 && events == 1 &&
                 sys6(CROI_SYS_VMO_OP_RANGE, d, CROI_VMO_OP_TRY_LOCK, 0, 4 * PAGE, 0, 0) == ERR_UNAVAILABLE &&
                 sys6(CROI_SYS_VMO_OP_RANGE, d, CROI_VMO_OP_LOCK, 0, 4 * PAGE, (uint64_t)&st, sizeof st) == 0 &&
                 st.discarded_size == 4 * PAGE &&
                 vmo_get(d, buf, PAGE, 3) == 0 && buf[0] == 0 && buf[2] == 0);
  croi_handle_close(d);
  croi_handle_close(aux);

  return 0;
}

static int64_t vmo_child(uint32_t vmo, uint32_t options, uint64_t offset, uint64_t size, uint32_t *out) {
  return sys(CROI_SYS_VMO_CREATE_CHILD, vmo, options, offset, size, (uint64_t)out);
}

static int64_t vmo_slices(const startup_t *s) {
  if (s->ecam == 0) return 0;
  volatile uint8_t *whole = 0;
  uint32_t parent = physical_vmo(s, s->ecam, 0x10000, &whole);
  uint32_t slice = 0, deeper = 0, ro = 0, ro_slice = 0, nw_slice = 0, anon = 0, bad = 0;
  uint32_t zero = CROI_VMO_ZERO_CHILDREN, slice_option = CROI_VMO_CHILD_SLICE;
  CHECK(430, (wait_for(parent, zero, 0) & zero));
  CHECK(431, sys(CROI_SYS_VMO_CREATE, PAGE, CROI_VMO_CREATE_RESIZABLE, (uint64_t)&anon, 0, 0) == 0 &&
                 vmo_child(anon, slice_option, 0, PAGE, &bad) == ERR_NOT_SUPPORTED &&  // resizable (K14g)
                 vmo_child(parent, slice_option | CROI_VMO_CHILD_SNAPSHOT_AT_LEAST_ON_WRITE, 0, PAGE, &bad) ==
                     ERR_INVALID_ARGS &&
                 vmo_child(parent, slice_option, 8, PAGE, &bad) == ERR_INVALID_ARGS &&
                 vmo_child(parent, slice_option, 0x10000, PAGE, &bad) == ERR_INVALID_ARGS &&
                 vmo_child(parent, slice_option, 0xF000, 2 * PAGE, &bad) == ERR_INVALID_ARGS);
  croi_handle_close(anon);
  // A slice over device 1's page clears ZERO_CHILDREN and reads as the parent.
  uint64_t at = 0, deep_at = 0;
  CHECK(432, vmo_child(parent, slice_option, 0x8000, PAGE, &slice) == 0 &&
                 !(wait_for(parent, zero, 0) & zero) &&
                 croi_vmar_map(s->vmar, CROI_VM_PERM_READ, 0, slice, 0, PAGE,
                      &at) == 0 &&
                 *(volatile uint32_t *)at == *(volatile uint32_t *)(whole + 0x8000));
  // A slice of the slice is one of the parent (counted as the slice's
  // child, K14g); neither side's cache policy can change now.
  CHECK(433, vmo_child(slice, slice_option, 0, PAGE, &deeper) == 0 &&
                 croi_vmar_map(s->vmar, CROI_VM_PERM_READ, 0, deeper, 0, PAGE,
                      &deep_at) == 0 &&
                 *(volatile uint32_t *)deep_at == *(volatile uint32_t *)at &&
                 croi_vmar_unmap(s->vmar, deep_at, PAGE) == 0 &&
                 sys(CROI_SYS_VMO_SET_CACHE_POLICY, deeper, CROI_CACHE_POLICY_UNCACHED_DEVICE, 0, 0, 0) == ERR_BAD_STATE);
  croi_handle_close(deeper);
  // Rights: a slice of a handle without WRITE has none; NO_WRITE takes it.
  uint64_t w = 0;
  uint32_t ro_rights = 1u << 0 | 1u << 1 | 1u << 2 | 1u << 5 | 1u << 14 | 1u << 15;  // dup, transfer, read, map, wait, inspect
  CHECK(434, croi_handle_duplicate(parent, ro_rights, &ro, 0) == 0 &&
                 vmo_child(ro, slice_option, 0, PAGE, &ro_slice) == 0 &&
                 vmo_child(parent, slice_option | CROI_VMO_CHILD_NO_WRITE, 0, PAGE, &nw_slice) == 0 &&
                 croi_vmar_map(s->vmar, CROI_VM_PERM_READ | CROI_VM_PERM_WRITE, 0, ro_slice,
                      0, PAGE, &w) == ERR_ACCESS_DENIED_ &&
                 croi_vmar_map(s->vmar, CROI_VM_PERM_READ | CROI_VM_PERM_WRITE, 0, nw_slice,
                      0, PAGE, &w) == ERR_ACCESS_DENIED_);
  croi_handle_close(ro_slice);
  croi_handle_close(nw_slice);
  // HANDLE_COUNT: two handles; one in flight still counts; back, then closed.
  croi_info_handle_count_t count = {0};
  uint32_t a = 0, b = 0, got = 0, actual[2] = {0, 0};
  CHECK(435, sys(CROI_SYS_OBJECT_GET_INFO, parent, CROI_INFO_HANDLE_COUNT, (uint64_t)&count, sizeof count, 0) == 0 &&
                 count.handle_count == 2 && sys(CROI_SYS_CHANNEL_CREATE, 0, (uint64_t)&a, (uint64_t)&b, 0, 0) == 0 &&
                 chan_write(a, "", 0, &ro, 1) == 0 &&
                 sys(CROI_SYS_OBJECT_GET_INFO, parent, CROI_INFO_HANDLE_COUNT, (uint64_t)&count, sizeof count, 0) == 0 &&
                 count.handle_count == 2 && chan_read(b, 0, &got, 0, 1, actual) == 0 &&
                 sys(CROI_SYS_OBJECT_GET_INFO, parent, CROI_INFO_HANDLE_COUNT, (uint64_t)&count, sizeof count, 0) == 0 &&
                 count.handle_count == 2 && croi_handle_close(got) == 0 &&
                 sys(CROI_SYS_OBJECT_GET_INFO, parent, CROI_INFO_HANDLE_COUNT, (uint64_t)&count, sizeof count, 0) == 0 &&
                 count.handle_count == 1);
  croi_handle_close(a);
  croi_handle_close(b);
  // The last slice's handle goes while it is mapped: still a child. The
  // unmap ends it, and ZERO_CHILDREN comes back.
  CHECK(436, croi_handle_close(slice) == 0 &&
                 !(wait_for(parent, zero, 0) & zero) &&
                 croi_vmar_unmap(s->vmar, at, PAGE) == 0 &&
                 (wait_for(parent, zero, 1000000000ull) & zero) &&
                 sys(CROI_SYS_VMO_SET_CACHE_POLICY, parent, CROI_CACHE_POLICY_UNCACHED_DEVICE, 0, 0, 0) ==
                     ERR_BAD_STATE);
  croi_vmar_unmap(s->vmar, (uint64_t)whole, 0x10000);
  croi_handle_close(parent);
  return 0;
}

// K11a: copy-on-first-touch VMO children. Returns 0 or the failed check.
static int64_t vmo_children(const startup_t *s) {
  enum { P = 4096 };
  uint32_t parent = 0, child = 0, grand = 0, ro = 0, other = 0;
  uint8_t byte = 0, page[64];
  if (sys(CROI_SYS_VMO_CREATE, 3 * P, 0, (uint64_t)&parent, 0, 0) != 0) return 410;
  byte = 'A';
  if (vmo_set(parent, &byte, 0, 1) != 0) return 410;
  byte = 'C';
  if (vmo_set(parent, &byte, 2 * P, 1) != 0) return 410;
  // Refusals: no type, unknown bits, an unaligned offset (the other kinds:
  // K14g's child_kinds).
  if (sys(CROI_SYS_VMO_CREATE_CHILD, parent, 0, 0, P, (uint64_t)&other) != ERR_INVALID_ARGS ||
      sys(CROI_SYS_VMO_CREATE_CHILD, parent, 1u << 9, 0, P, (uint64_t)&other) != ERR_INVALID_ARGS ||
      sys(CROI_SYS_VMO_CREATE_CHILD, parent, CROI_VMO_CHILD_SNAPSHOT_AT_LEAST_ON_WRITE, 100, P, (uint64_t)&other) !=
          ERR_INVALID_ARGS)
    return 411;
  // A child one page longer than its parent.
  if (sys(CROI_SYS_VMO_CREATE_CHILD, parent, CROI_VMO_CHILD_SNAPSHOT_AT_LEAST_ON_WRITE, 0, 4 * P,
          (uint64_t)&child) != 0)
    return 412;
  // Untouched, it reads the parent, including the parent's writes after
  // the child was made (until its first touch copies the page in; a read
  // through a mapping is one, since V1 cut vmo_read, D37).
  byte = 'B';
  if (vmo_set(parent, &byte, 0, 1) != 0) return 413;
  if (vmo_get(child, &byte, 0, 1) != 0 || byte != 'B') return 414;
  // Written, it has its own page; the parent is untouched.
  byte = 'X';
  if (vmo_set(child, &byte, 0, 1) != 0) return 415;
  vmo_get(parent, &byte, 0, 1);
  if (byte != 'B') return 416;
  vmo_get(child, &byte, 0, 1);
  if (byte != 'X') return 416;
  // Beyond the parent: zero; the parent's never-written page: zero; its third: 'C'.
  for (int i = 0; i < 64; i++) page[i] = 0xEE;
  if (vmo_get(child, page, 3 * P, 64) != 0) return 417;
  for (int i = 0; i < 64; i++)
    if (page[i] != 0) return 417;
  vmo_get(child, &byte, P, 1);
  if (byte != 0) return 417;
  vmo_get(child, &byte, 2 * P, 1);
  if (byte != 'C') return 417;
  // A grandchild sees its parent's copy; a decommit of a child is refused.
  if (sys(CROI_SYS_VMO_CREATE_CHILD, child, CROI_VMO_CHILD_SNAPSHOT_AT_LEAST_ON_WRITE, 0, P, (uint64_t)&grand) != 0)
    return 418;
  vmo_get(grand, &byte, 0, 1);
  if (byte != 'X') return 418;
  if (sys6(CROI_SYS_VMO_OP_RANGE, child, CROI_VMO_OP_DECOMMIT, 0, P, 0, 0) != ERR_NOT_SUPPORTED) return 419;
  // Rights: a snapshot can be written and not executed; NO_WRITE can't be written.
  croi_info_handle_basic_t info;
  if (sys(CROI_SYS_OBJECT_GET_INFO, child, CROI_INFO_HANDLE_BASIC, (uint64_t)&info, sizeof info, 0) != 0 ||
      !(info.rights & (1u << 3)) || (info.rights & (1u << 4)))
    return 420;
  if (sys(CROI_SYS_VMO_CREATE_CHILD, parent, CROI_VMO_CHILD_SNAPSHOT_AT_LEAST_ON_WRITE | CROI_VMO_CHILD_NO_WRITE, 0,
          P, (uint64_t)&ro) != 0 ||
      vmo_set(ro, &byte, 0, 1) != ERR_ACCESS_DENIED)
    return 421;
  // Mapped, a child faults its pages in from the parent.
  uint64_t at = 0;
  if (croi_vmar_map(s->vmar, CROI_VM_PERM_READ | CROI_VM_PERM_WRITE, 0, child, 2 * P, P,
           &at) != 0 ||
      *(volatile uint8_t *)at != 'C')
    return 422;
  *(volatile uint8_t *)at = 'Z';
  croi_vmar_unmap(s->vmar, at, P);
  vmo_get(parent, &byte, 2 * P, 1);
  if (byte != 'C') return 422;
  uint32_t handles[] = {parent, child, grand, ro};
  for (int i = 0; i < 4; i++) croi_handle_close(handles[i]);
  return 0;
}

// K14g: the other child kinds. Bytes read and written through a mapping
// (-1 on failure: nothing to map there).
static int vmo_byte(uint32_t vmo, uint64_t offset) {
  uint8_t byte = 0;
  return vmo_get(vmo, &byte, offset, 1) == 0 ? byte : -1;
}

static int vmo_put(uint32_t vmo, uint64_t offset, uint8_t byte) {
  return vmo_set(vmo, &byte, offset, 1) == 0;
}

static int64_t child_kinds(const startup_t *s) {
  uint32_t parent = 0, snap = 0, aow = 0, chain = 0, bad = 0, iommu = 0, bti = 0, pmt = 0, contig = 0;
  uint64_t counts[2] = {0, 0}, addr = 0;
  uint8_t desc = 0;
  croi_info_vmo_t v;
  // SNAPSHOT of an anonymous VMO: what the parent shows now, isolated both
  // ways; a clone of the parent with its pages, decommit refused.
  CHECK(650, sys(CROI_SYS_VMO_CREATE, 3 * PAGE, 0, (uint64_t)&parent, 0, 0) == 0 && vmo_put(parent, 0, 'A') &&
                 vmo_put(parent, 2 * PAGE, 'C') &&
                 vmo_child(parent, CROI_VMO_CHILD_SNAPSHOT, 0, 4 * PAGE, &snap) == 0 && vmo_byte(snap, 0) == 'A' &&
                 vmo_put(parent, 0, 'B') && vmo_byte(snap, 0) == 'A' && vmo_put(snap, 2 * PAGE, 'X') &&
                 vmo_byte(parent, 2 * PAGE) == 'C' &&
                 get_info(snap, CROI_INFO_VMO, &v, sizeof v, counts) == 0 && (v.flags & CROI_INFO_VMO_IS_COW_CLONE) &&
                 v.parent_koid == koid_of(parent) && v.committed_bytes == 2 * PAGE && vmo_byte(snap, 3 * PAGE) == 0 &&
                 sys6(CROI_SYS_VMO_OP_RANGE, snap, CROI_VMO_OP_DECOMMIT, 0, PAGE, 0, 0) == ERR_NOT_SUPPORTED);
  // Through an at-least-on-write child: the parent's later writes show in
  // the child, not in a snapshot of it. Mapped, the snapshot faults in its
  // own copies.
  uint64_t at = 0;
  CHECK(651, vmo_child(parent, CROI_VMO_CHILD_SNAPSHOT_AT_LEAST_ON_WRITE, 0, 3 * PAGE, &aow) == 0 &&
                 vmo_child(aow, CROI_VMO_CHILD_SNAPSHOT, 0, 3 * PAGE, &chain) == 0 && vmo_put(parent, 0, 'D') &&
                 vmo_byte(aow, 0) == 'D' && vmo_byte(chain, 0) == 'B' &&
                 croi_vmar_map(s->vmar, CROI_VM_PERM_READ | CROI_VM_PERM_WRITE, 0, chain, 0,
                      3 * PAGE, &at) == 0 &&
                 *(volatile uint8_t *)(at + 2 * PAGE) == 'C' && (*(volatile uint8_t *)at = 'Y') == 'Y' &&
                 vmo_byte(aow, 0) == 'D' && vmo_byte(parent, 0) == 'D' &&
                 croi_vmar_unmap(s->vmar, at, 3 * PAGE) == 0 && vmo_byte(chain, 0) == 'Y');
  // Refused: pinned pages (BAD_STATE, every kind of an anonymous VMO, as
  // Zircon's), a contiguous VMO (INVALID_ARGS), a pager VMO (full only);
  // SNAPSHOT_MODIFIED of an anonymous VMO is a full snapshot.
  uint32_t pg = 0, port = 0, paged = 0, aux = 0, cow = 0, mod = 0, pmod = 0;
  CHECK(652, sys(CROI_SYS_IOMMU_CREATE, s->resource, CROI_IOMMU_TYPE_STUB, (uint64_t)&desc, 1, (uint64_t)&iommu) == 0 &&
                 sys(CROI_SYS_BTI_CREATE, iommu, 0, 0, (uint64_t)&bti, 0) == 0 &&
                 bti_pin(bti, CROI_BTI_PERM_READ, parent, 1, PAGE, PAGE, &addr, &pmt) == 0 &&
                 vmo_child(parent, CROI_VMO_CHILD_SNAPSHOT, 0, PAGE, &bad) == ERR_BAD_STATE &&
                 vmo_child(parent, CROI_VMO_CHILD_SNAPSHOT_AT_LEAST_ON_WRITE, 0, PAGE, &bad) == ERR_BAD_STATE &&
                 sys(CROI_SYS_PMT_UNPIN, pmt, 0, 0, 0, 0) == 0 &&
                 sys(CROI_SYS_VMO_CREATE_CONTIGUOUS, bti, PAGE, 0, (uint64_t)&contig, 0) == 0 &&
                 vmo_child(contig, CROI_VMO_CHILD_SNAPSHOT, 0, PAGE, &bad) == ERR_INVALID_ARGS &&
                 vmo_child(contig, CROI_VMO_CHILD_REFERENCE, 0, 0, &bad) == ERR_NOT_SUPPORTED &&
                 vmo_child(parent, CROI_VMO_CHILD_SNAPSHOT | CROI_VMO_CHILD_SLICE, 0, PAGE, &bad) == ERR_INVALID_ARGS &&
                 vmo_child(parent, CROI_VMO_CHILD_SNAPSHOT_MODIFIED, 0, PAGE, &mod) == 0 && vmo_put(parent, 0, 'E') &&
                 vmo_byte(mod, 0) == 'D');
  // Under a pager: SNAPSHOT refused; SNAPSHOT_MODIFIED of the pager VMO
  // reads through; of a child, the child's own pages are snapshotted and
  // the rest still read through to the pager VMO.
  CHECK(653, sys(CROI_SYS_PAGER_CREATE, 0, (uint64_t)&pg, 0, 0, 0) == 0 &&
                 sys(CROI_SYS_PORT_CREATE, 0, (uint64_t)&port, 0, 0, 0) == 0 &&
                 sys6(CROI_SYS_PAGER_CREATE_VMO, pg, 0, port, 93, 2 * PAGE, (uint64_t)&paged) == 0 &&
                 sys(CROI_SYS_VMO_CREATE, 2 * PAGE, 0, (uint64_t)&aux, 0, 0) == 0 && vmo_put(aux, 0, 'p') &&
                 vmo_put(aux, PAGE, 'q') && sys6(CROI_SYS_PAGER_SUPPLY_PAGES, pg, paged, 0, 2 * PAGE, aux, 0) == 0 &&
                 vmo_child(paged, CROI_VMO_CHILD_SNAPSHOT, 0, PAGE, &bad) == ERR_NOT_SUPPORTED &&
                 vmo_child(paged, CROI_VMO_CHILD_SNAPSHOT_MODIFIED, 0, 2 * PAGE, &pmod) == 0 &&
                 vmo_byte(pmod, PAGE) == 'q' &&
                 vmo_child(paged, CROI_VMO_CHILD_SNAPSHOT_AT_LEAST_ON_WRITE, 0, 2 * PAGE, &cow) == 0 &&
                 vmo_put(cow, 0, 'M') && vmo_child(cow, CROI_VMO_CHILD_SNAPSHOT_MODIFIED, 0, 2 * PAGE, &bad) == 0 &&
                 vmo_put(cow, 0, 'N') && vmo_byte(bad, 0) == 'M' && vmo_byte(bad, PAGE) == 'q' &&
                 get_info(bad, CROI_INFO_VMO, &v, sizeof v, counts) == 0 && v.parent_koid == koid_of(cow) &&
                 vmo_child(cow, CROI_VMO_CHILD_SNAPSHOT, 0, PAGE, &snap) == ERR_NOT_SUPPORTED);
  croi_handle_close(bad);
  uint32_t closing[] = {chain, aow, mod, pmod, cow, paged, aux, port, pg, contig, bti, iommu};
  for (int i = 0; i < 12; i++) croi_handle_close(closing[i]);

  // A slice of an anonymous VMO: its pages, from the offset, both ways, by
  // syscall and by mapping; its size; nothing attributed to it; the
  // parent's ZERO_CHILDREN cleared while it lives.
  uint32_t big = 0, slice = 0, deeper = 0, zero = CROI_VMO_ZERO_CHILDREN;
  uint64_t size = 0, mapped = 0;
  CHECK(654, sys(CROI_SYS_VMO_CREATE, 4 * PAGE, 0, (uint64_t)&big, 0, 0) == 0 && vmo_put(big, PAGE, 'S') &&
                 vmo_child(big, CROI_VMO_CHILD_SLICE, PAGE, 2 * PAGE, &slice) == 0 && vmo_byte(slice, 0) == 'S' &&
                 vmo_put(slice, PAGE + 5, 'T') && vmo_byte(big, 2 * PAGE + 5) == 'T' &&
                 croi_vmo_size(slice, &size) == 0 && size == 2 * PAGE &&
                 vmo_byte(slice, 2 * PAGE) == -1 &&
                 croi_vmar_map(s->vmar, CROI_VM_PERM_READ | CROI_VM_PERM_WRITE, 0, slice, 0,
                      2 * PAGE, &mapped) == 0 &&
                 *(volatile uint8_t *)mapped == 'S' && (*(volatile uint8_t *)(mapped + PAGE) = 'U') == 'U' &&
                 vmo_byte(big, 2 * PAGE) == 'U' && vmo_put(big, PAGE + 1, 'V') &&
                 *(volatile uint8_t *)(mapped + 1) == 'V' &&
                 croi_vmar_map(s->vmar, CROI_VM_PERM_READ, 0, slice, 0, 3 * PAGE,
                      &at) != 0 &&
                 get_info(slice, CROI_INFO_VMO, &v, sizeof v, counts) == 0 && v.committed_bytes == 0 &&
                 !(v.flags & CROI_INFO_VMO_IS_COW_CLONE) && v.parent_koid == koid_of(big) && v.size_bytes == 2 * PAGE &&
                 !(wait_for(big, zero, 0) & zero));
  // Decommit and ZERO through it reach the parent's pages (and the
  // mapping); a slice of it is the parent's at the summed offset, counted
  // as the slice's child.
  // (The decommitted page is taken by another VMO first: a mapping left
  // on it would read that VMO's byte.)
  uint32_t spare = 0;
  CHECK(655, sys6(CROI_SYS_VMO_OP_RANGE, slice, CROI_VMO_OP_DECOMMIT, 0, PAGE, 0, 0) == 0 &&
                 sys(CROI_SYS_VMO_CREATE, PAGE, 0, (uint64_t)&spare, 0, 0) == 0 && vmo_put(spare, 0, 'J') &&
                 *(volatile uint8_t *)mapped == 0 && vmo_byte(big, PAGE) == 0 &&
                 croi_handle_close(spare) == 0 &&
                 sys6(CROI_SYS_VMO_OP_RANGE, slice, CROI_VMO_OP_ZERO, PAGE, 4, 0, 0) == 0 &&
                 vmo_byte(big, 2 * PAGE) == 0 && vmo_byte(big, 2 * PAGE + 5) == 'T' &&
                 vmo_child(slice, CROI_VMO_CHILD_SLICE, PAGE, PAGE, &deeper) == 0 && vmo_byte(deeper, 5) == 'T' &&
                 !(wait_for(slice, zero, 0) & zero) &&
                 croi_handle_close(deeper) == 0 &&
                 (wait_for(slice, zero, 1000000000ull) & zero));
  // What a slice refuses is VmoSuite's throughSlices (D21).
  uint32_t grow = 0;
  CHECK(656, sys(CROI_SYS_VMO_CREATE, PAGE, CROI_VMO_CREATE_RESIZABLE, (uint64_t)&grow, 0, 0) == 0);
  // The parent's handle goes; the slice (and its mapping) keep the pages.
  CHECK(657, croi_handle_close(big) == 0 && vmo_byte(slice, PAGE + 5) == 'T' &&
                 (*(volatile uint8_t *)mapped = 'W') == 'W' && vmo_byte(slice, 0) == 'W' &&
                 croi_vmar_unmap(s->vmar, mapped, 2 * PAGE) == 0 &&
                 croi_handle_close(slice) == 0);

  // REFERENCE: the whole VMO, its pages and sizes, under its own koid.
  // Refusals in Zircon's order; RESIZABLE needs the parent resizable and
  // its handle's RESIZE; resizing the reference resizes the parent.
  uint32_t ref = 0, weak = 0, rref = 0, rsnap = 0;
  uint32_t no_resize = 1u << 0 | 1u << 1 | 1u << 2 | 1u << 3 | 1u << 5 | 1u << 14 | 1u << 15;
  CHECK(658, vmo_child(grow, CROI_VMO_CHILD_REFERENCE, PAGE, 0, &bad) == ERR_INVALID_ARGS &&
                 vmo_child(grow, CROI_VMO_CHILD_REFERENCE, 0, PAGE, &bad) == ERR_INVALID_ARGS &&
                 vmo_child(grow, CROI_VMO_CHILD_REFERENCE | CROI_VMO_CHILD_NO_WRITE | CROI_VMO_CHILD_RESIZABLE, 0, 0,
                           &bad) == ERR_INVALID_ARGS &&
                 croi_handle_duplicate(grow, no_resize, &weak, 0) == 0 &&
                 vmo_child(weak, CROI_VMO_CHILD_REFERENCE | CROI_VMO_CHILD_RESIZABLE, 0, 0, &bad) == ERR_ACCESS_DENIED_ &&
                 vmo_child(weak, CROI_VMO_CHILD_REFERENCE, 0, 0, &ref) == 0 &&
                 vmo_child(grow, CROI_VMO_CHILD_REFERENCE | CROI_VMO_CHILD_RESIZABLE, 0, 0, &rref) == 0 &&
                 vmo_put(grow, 7, 'R') && vmo_byte(ref, 7) == 'R' && vmo_put(rref, 8, 'Q') && vmo_byte(grow, 8) == 'Q' &&
                 koid_of(ref) != koid_of(grow) && sys(CROI_SYS_VMO_SET_SIZE, ref, 3 * PAGE, 0, 0, 0) ==
                     ERR_ACCESS_DENIED_ &&
                 sys(CROI_SYS_VMO_SET_SIZE, rref, 3 * PAGE, 0, 0, 0) == 0 &&
                 croi_vmo_size(grow, &size) == 0 && size == 3 * PAGE &&
                 croi_vmo_size(ref, &size) == 0 && size == 3 * PAGE &&
                 vmo_put(ref, 2 * PAGE, 'G') && vmo_byte(grow, 2 * PAGE) == 'G');
  // A snapshot through a reference is of the parent, counted as the
  // reference's child; info names the parent. (The shared content size is
  // VmoSuite's.)
  CHECK(659, vmo_child(ref, CROI_VMO_CHILD_SNAPSHOT, 0, PAGE, &rsnap) == 0 && vmo_byte(rsnap, 7) == 'R' &&
                 !(wait_for(ref, zero, 0) & zero) &&
                 get_info(rsnap, CROI_INFO_VMO, &v, sizeof v, counts) == 0 && v.parent_koid == koid_of(ref) &&
                 get_info(ref, CROI_INFO_VMO, &v, sizeof v, counts) == 0 && v.parent_koid == koid_of(grow) &&
                 v.committed_bytes == 0 && (v.flags & CROI_INFO_VMO_RESIZABLE) && v.size_bytes == 3 * PAGE);
  uint32_t last[] = {rsnap, ref, rref, weak, grow, snap, parent};
  for (int i = 0; i < 7; i++) croi_handle_close(last[i]);
  return 0;
}

// K14i: UNBOUNDED VMOs, Zircon's MAX_SIZE long with the requested size as
// their content size. Range operations over all of one cost what is
// present: each of these would take hours page by page.
static int64_t unbounded(const startup_t *s) {
  const uint64_t max = 0xFFFFFFFFFFFF0000ull, far = 1ull << 60;
  uint32_t vmo = 0, bad = 0, child = 0, slice = 0, st = 0;
  uint64_t size = 0, counts[2] = {0, 0}, mapped = 0, actual = 0;
  croi_info_vmo_t v;
  CHECK(663, sys(CROI_SYS_VMO_CREATE, max + 1, 0, (uint64_t)&bad, 0, 0) == ERR_OUT_OF_RANGE &&
                 sys(CROI_SYS_VMO_CREATE, max + 1, CROI_VMO_CREATE_UNBOUNDED, (uint64_t)&bad, 0, 0) ==
                     ERR_OUT_OF_RANGE &&
                 sys(CROI_SYS_VMO_CREATE, 4 * PAGE + 100, CROI_VMO_CREATE_UNBOUNDED, (uint64_t)&vmo, 0, 0) == 0 &&
                 croi_vmo_size(vmo, &size) == 0 && size == max &&
                 sys(CROI_SYS_OBJECT_GET_PROPERTY, vmo, CROI_PROP_VMO_CONTENT_SIZE, (uint64_t)&size, 8, 0) == 0 && size == 4 * PAGE + 100 &&
                 get_info(vmo, CROI_INFO_VMO, &v, sizeof v, counts) == 0 && v.size_bytes == max &&
                 v.committed_bytes == 0 && sys(CROI_SYS_VMO_SET_SIZE, vmo, PAGE, 0, 0, 0) == ERR_UNAVAILABLE);
  // A page far out: written, read, mapped, a child's and a slice's.
  CHECK(664, vmo_put(vmo, far, 'U') && vmo_byte(vmo, far) == 'U' && committed_of(vmo, 0) == PAGE &&
                 croi_vmar_map(s->vmar, CROI_VM_PERM_READ, 0, vmo, far - PAGE, 2 * PAGE,
                      &mapped) == 0 &&
                 *(volatile uint8_t *)(mapped + PAGE) == 'U' &&
                 croi_vmar_unmap(s->vmar, mapped, 2 * PAGE) == 0 &&
                 vmo_child(vmo, CROI_VMO_CHILD_SNAPSHOT_AT_LEAST_ON_WRITE, far, PAGE, &child) == 0 &&
                 vmo_byte(child, 0) == 'U' && vmo_child(vmo, CROI_VMO_CHILD_SLICE, far - PAGE, 2 * PAGE, &slice) == 0 &&
                 vmo_byte(slice, PAGE) == 'U');
  croi_handle_close(child);
  croi_handle_close(slice);
  // The whole VMO at once: cache clean, ZERO, DECOMMIT.
  CHECK(665, vmo_put(vmo, max - 1, 'Z') &&
                 sys6(CROI_SYS_VMO_OP_RANGE, vmo, CROI_VMO_OP_CACHE_CLEAN, 0, max, 0, 0) == 0 &&
                 sys6(CROI_SYS_VMO_OP_RANGE, vmo, CROI_VMO_OP_ZERO, 1, max - 2, 0, 0) == 0 &&
                 vmo_byte(vmo, far) == 0 && vmo_byte(vmo, max - 1) == 'Z' && committed_of(vmo, 0) == 2 * PAGE &&
                 sys6(CROI_SYS_VMO_OP_RANGE, vmo, CROI_VMO_OP_DECOMMIT, 0, max, 0, 0) == 0 &&
                 committed_of(vmo, 0) == 0);
  croi_handle_close(vmo);
  // A pager VMO: refusals, sizes, a page supplied far out, dirty ranges
  // and writeback over the whole VMO, detach.
  uint32_t pg = 0, port = 0, aux = 0;
  croi_vmo_dirty_range_t ranges[4];
  CHECK(667, sys(CROI_SYS_PAGER_CREATE, 0, (uint64_t)&pg, 0, 0, 0) == 0 &&
                 sys(CROI_SYS_PORT_CREATE, 0, (uint64_t)&port, 0, 0, 0) == 0 &&
                 sys6(CROI_SYS_PAGER_CREATE_VMO, pg, CROI_VMO_UNBOUNDED, port, 94, max + 1, (uint64_t)&bad) ==
                     ERR_OUT_OF_RANGE &&
                 sys6(CROI_SYS_PAGER_CREATE_VMO, pg, CROI_VMO_UNBOUNDED, port, 94, 100, (uint64_t)&vmo) == 0 &&
                 croi_vmo_size(vmo, &size) == 0 && size == max &&
                 sys(CROI_SYS_OBJECT_GET_PROPERTY, vmo, CROI_PROP_VMO_CONTENT_SIZE, (uint64_t)&size, 8, 0) == 0 && size == 100 &&
                 sys(CROI_SYS_VMO_CREATE, PAGE, 0, (uint64_t)&aux, 0, 0) == 0 && vmo_put(aux, 0, 'P') &&
                 sys6(CROI_SYS_PAGER_SUPPLY_PAGES, pg, vmo, far, PAGE, aux, 0) == 0 && vmo_byte(vmo, far) == 'P' &&
                 sys6(CROI_SYS_PAGER_QUERY_DIRTY_RANGES, pg | (uint64_t)vmo << 32, 0, max, (uint64_t)ranges,
                      sizeof ranges, (uint64_t)counts) == 0 && counts[0] == 0 && counts[1] == 0);
  CHECK(668, vmo_put(vmo, far, 'W') &&
                 sys6(CROI_SYS_PAGER_QUERY_DIRTY_RANGES, pg | (uint64_t)vmo << 32, 0, max, (uint64_t)ranges,
                      sizeof ranges, (uint64_t)counts) == 0 && counts[0] == 1 && ranges[0].offset == far &&
                 ranges[0].length == PAGE &&
                 sys6(CROI_SYS_PAGER_OP_RANGE, pg, CROI_PAGER_OP_WRITEBACK_BEGIN, vmo, 0, max, 0) == 0 &&
                 sys6(CROI_SYS_PAGER_OP_RANGE, pg, CROI_PAGER_OP_WRITEBACK_END, vmo, 0, max, 0) == 0 &&
                 sys6(CROI_SYS_PAGER_QUERY_DIRTY_RANGES, pg | (uint64_t)vmo << 32, 0, max, (uint64_t)ranges,
                      sizeof ranges, (uint64_t)counts) == 0 && counts[0] == 0 &&
                 sys(CROI_SYS_PAGER_DETACH_VMO, pg, vmo, 0, 0, 0) == 0 && committed_of(vmo, 0) == 0);
  uint32_t handles[] = {vmo, aux, port, pg};
  for (int i = 0; i < 4; i++) croi_handle_close(handles[i]);
  return 0;
}

// K14k: zero intervals. Every page is supplied up front, so nothing here
// waits for a pager; a page the pager is asked for again is supplied.
static int dirty_ranges(uint32_t pg, uint32_t vmo, uint64_t end, croi_vmo_dirty_range_t *ranges, uint64_t *count) {
  uint64_t counts[2] = {0, 0};
  if (sys6(CROI_SYS_PAGER_QUERY_DIRTY_RANGES, pg | (uint64_t)vmo << 32, 0, end, (uint64_t)ranges,
           8 * sizeof *ranges, (uint64_t)counts) != 0)
    return 0;
  *count = counts[0];
  return 1;
}

static int range_is(const croi_vmo_dirty_range_t *r, uint64_t offset, uint64_t length, uint64_t options) {
  return r->offset == offset && r->length == length && r->options == options;
}

static int64_t zero_intervals(const startup_t *s) {
  const uint64_t Z = CROI_VMO_DIRTY_RANGE_IS_ZERO;
  uint32_t pg = 0, port = 0, vmo = 0, aux = 0, iommu = 0, bti = 0, pmt = 0;
  uint64_t n = 0, addr = 0, mapped = 0;
  uint8_t desc = 0;
  croi_vmo_dirty_range_t r[8];
  CHECK(669, sys(CROI_SYS_PAGER_CREATE, 0, (uint64_t)&pg, 0, 0, 0) == 0 &&
                 sys(CROI_SYS_PORT_CREATE, 0, (uint64_t)&port, 0, 0, 0) == 0 &&
                 sys6(CROI_SYS_PAGER_CREATE_VMO, pg, 0, port, 95, 8 * PAGE, (uint64_t)&vmo) == 0 &&
                 sys(CROI_SYS_VMO_CREATE, 8 * PAGE, 0, (uint64_t)&aux, 0, 0) == 0);
  for (int i = 0; i < 8; i++) vmo_put(aux, (uint64_t)i * PAGE, (uint8_t)('a' + i)), vmo_put(aux, (uint64_t)i * PAGE + 99, 'q');
  // ZERO from inside page 1 to page 6: page 1's tail zeroed in place (dirty),
  // pages 2-5 a dirty zero interval, dropped (a read there is a fault,
  // which commits a page: 671; V1 cut vmo_read, D37).
  CHECK(670, sys6(CROI_SYS_PAGER_SUPPLY_PAGES, pg, vmo, 0, 8 * PAGE, aux, 0) == 0 &&
                 croi_handle_close(aux) == 0 &&  // emptied: a fresh one for later supplies
                 sys(CROI_SYS_VMO_CREATE, 8 * PAGE, 0, (uint64_t)&aux, 0, 0) == 0 &&
                 sys6(CROI_SYS_VMO_OP_RANGE, vmo, CROI_VMO_OP_ZERO, PAGE + 100, 5 * PAGE - 100, 0, 0) == 0 &&
                 vmo_byte(vmo, PAGE + 99) == 'q' && vmo_byte(vmo, PAGE + 100) == 0 &&
                 vmo_byte(vmo, 6 * PAGE) == 'g' && committed_of(vmo, 0) == 4 * PAGE &&
                 dirty_ranges(pg, vmo, 8 * PAGE, r, &n) && n == 2 && range_is(&r[0], PAGE, PAGE, 0) &&
                 range_is(&r[1], 2 * PAGE, 4 * PAGE, Z));
  // A write and a read fault inside it commit dirty zero pages, splitting it.
  CHECK(671, vmo_put(vmo, 4 * PAGE, 'W') && vmo_byte(vmo, 4 * PAGE) == 'W' &&
                 croi_vmar_map(s->vmar, CROI_VM_PERM_READ, 0, vmo, 3 * PAGE, PAGE,
                      &mapped) == 0 &&
                 *(volatile uint8_t *)mapped == 0 && croi_vmar_unmap(s->vmar, mapped, PAGE) == 0 &&
                 dirty_ranges(pg, vmo, 8 * PAGE, r, &n) && n == 4 && range_is(&r[0], PAGE, PAGE, 0) &&
                 range_is(&r[1], 2 * PAGE, PAGE, Z) && range_is(&r[2], 3 * PAGE, 2 * PAGE, 0) &&
                 range_is(&r[3], 5 * PAGE, PAGE, Z));
  // Written back as zeros (IS_ZERO): the intervals go, the pages stay
  // dirty; the pager owns pages 2 and 5 again (a supply lands).
  CHECK(672, sys6(CROI_SYS_PAGER_OP_RANGE, pg, CROI_PAGER_OP_WRITEBACK_BEGIN, vmo, 0, 8 * PAGE, Z) == 0 &&
                 sys6(CROI_SYS_PAGER_OP_RANGE, pg, CROI_PAGER_OP_WRITEBACK_END, vmo, 0, 8 * PAGE, 0) == 0 &&
                 dirty_ranges(pg, vmo, 8 * PAGE, r, &n) && n == 2 && range_is(&r[0], PAGE, PAGE, 0) &&
                 range_is(&r[1], 3 * PAGE, 2 * PAGE, 0) && vmo_put(aux, 2 * PAGE, 'C') && vmo_put(aux, 5 * PAGE, 'F') &&
                 sys6(CROI_SYS_PAGER_SUPPLY_PAGES, pg, vmo, 2 * PAGE, PAGE, aux, 2 * PAGE) == 0 &&
                 sys6(CROI_SYS_PAGER_SUPPLY_PAGES, pg, vmo, 5 * PAGE, PAGE, aux, 5 * PAGE) == 0 &&
                 vmo_byte(vmo, 2 * PAGE) == 'C' && vmo_byte(vmo, 5 * PAGE) == 'F');
  // A content size cut: zeroed up to its page end (dirty), past it an
  // untracked interval (page 7 dropped, never reported).
  uint64_t content = 6 * PAGE + 10;
  CHECK(673, sys(CROI_SYS_OBJECT_SET_PROPERTY, vmo, CROI_PROP_VMO_CONTENT_SIZE, (uint64_t)&content, 8, 0) == 0 &&
                 vmo_byte(vmo, 6 * PAGE) == 'g' && vmo_byte(vmo, 6 * PAGE + 99) == 0 &&
                 dirty_ranges(pg, vmo, 8 * PAGE, r, &n) && n == 3 && range_is(&r[2], 6 * PAGE, PAGE, 0));
  // A pinned page in a ZERO is zeroed in place, stays, and is dirty.
  CHECK(674, sys(CROI_SYS_IOMMU_CREATE, s->resource, CROI_IOMMU_TYPE_STUB, (uint64_t)&desc, 1, (uint64_t)&iommu) == 0 &&
                 sys(CROI_SYS_BTI_CREATE, iommu, 0, 0, (uint64_t)&bti, 0) == 0 &&
                 bti_pin(bti, CROI_BTI_PERM_READ, vmo, 1, 0, PAGE, &addr, &pmt) == 0 &&
                 sys6(CROI_SYS_VMO_OP_RANGE, vmo, CROI_VMO_OP_ZERO, 0, PAGE, 0, 0) == 0 && vmo_byte(vmo, 0) == 0 &&
                 dirty_ranges(pg, vmo, 8 * PAGE, r, &n) && n == 3 && range_is(&r[0], 0, 2 * PAGE, 0) &&
                 sys(CROI_SYS_PMT_UNPIN, pmt, 0, 0, 0, 0) == 0);
  sys(CROI_SYS_PAGER_DETACH_VMO, pg, vmo, 0, 0, 0);
  croi_handle_close(vmo);
  // All of an UNBOUNDED pager VMO zeroed at once: one interval.
  const uint64_t max = 0xFFFFFFFFFFFF0000ull;
  CHECK(675, sys6(CROI_SYS_PAGER_CREATE_VMO, pg, CROI_VMO_UNBOUNDED, port, 96, 0, (uint64_t)&vmo) == 0 &&
                 sys6(CROI_SYS_PAGER_SUPPLY_PAGES, pg, vmo, 1ull << 50, PAGE, aux, 0) == 0 &&
                 sys6(CROI_SYS_VMO_OP_RANGE, vmo, CROI_VMO_OP_ZERO, 0, max, 0, 0) == 0 && committed_of(vmo, 0) == 0 &&
                 dirty_ranges(pg, vmo, max, r, &n) && n == 1 && range_is(&r[0], 0, max, Z) &&
                 sys6(CROI_SYS_PAGER_OP_RANGE, pg, CROI_PAGER_OP_WRITEBACK_BEGIN, vmo, 0, max, 0) == 0 &&
                 sys6(CROI_SYS_PAGER_OP_RANGE, pg, CROI_PAGER_OP_WRITEBACK_END, vmo, 0, max, 0) == 0 &&
                 dirty_ranges(pg, vmo, max, r, &n) && n == 0);
  sys(CROI_SYS_PAGER_DETACH_VMO, pg, vmo, 0, 0, 0);
  uint32_t handles[] = {vmo, aux, port, pg, bti, iommu};
  for (int i = 0; i < 6; i++) croi_handle_close(handles[i]);
  return 0;
}

// K14p: user code's pointer authentication key isn't the kernel's. User
// code signs a value with PACIA1716 (hint-space: unchanged where PAC is off)
// and asks the kernel for its own key's signature of the same value.
// Review fixes: a mapping's rights never grow past what its VMO handle
// allowed (the vDSO's code and a read-only handle's mapping can't be
// protected writable), and a physical range that wraps is refused.
static int64_t mapping_ceilings(const startup_t *s, uint64_t vdso_base) {
  uint32_t vmo = 0, readOnly = 0, physical = 0;
  uint64_t at = 0;
  CHECK(686, sys(CROI_SYS_VMO_CREATE, PAGE, 0, (uint64_t)&vmo, 0, 0) == 0 &&
                 croi_handle_duplicate(vmo, RIGHT_READ | RIGHT_MAP, &readOnly, 0) == 0 &&
                 croi_vmar_map(s->vmar, CROI_VM_PERM_READ, 0, readOnly, 0, PAGE,
                      &at) == 0 &&
                 croi_vmar_protect(s->vmar, CROI_VM_PERM_READ | CROI_VM_PERM_WRITE, at,
                     PAGE) == ERR_ACCESS_DENIED &&
                 croi_vmar_protect(s->vmar, CROI_VM_PERM_READ, at, PAGE) == 0);
  CHECK(687, croi_vmar_protect(s->vmar, CROI_VM_PERM_READ | CROI_VM_PERM_WRITE,
                 vdso_base, PAGE) == ERR_ACCESS_DENIED &&
                 croi_vmar_protect(s->vmar, CROI_VM_PERM_READ | CROI_VM_PERM_EXECUTE,
                     vdso_base, PAGE) == 0);
  CHECK(688, sys(CROI_SYS_VMO_CREATE_PHYSICAL, s->resource, PAGE, 0ull - PAGE, (uint64_t)&physical, 0) != 0);
  croi_vmar_unmap(s->vmar, at, PAGE);
  croi_handle_close(readOnly);
  croi_handle_close(vmo);
  return 0;
}

// Review round 1, part 2: what used to panic the kernel or reach freed or
// live kernel memory now fails cleanly.
static uint32_t unstarted_thread(const startup_t *s, uint64_t *sp) {
  uint32_t thread = 0;
  uint64_t at = 0;
  CHECK(141, map_stack(s, &at) == 0);
  CHECK(142, sys6(CROI_SYS_THREAD_CREATE, s->process, (uint64_t)"t", 1, 0, (uint64_t)&thread, 0) == 0);
  *sp = ENTRY_SP(at + STACK_SIZE);
  return thread;
}

typedef struct {
  uint32_t word, other;
} futex_cycle_t;

static void futex_cycle_waiter(uint64_t arg) {
  futex_cycle_t *c = (futex_cycle_t *)arg;
  sys(CROI_SYS_FUTEX_WAIT, (uint64_t)&c->word, 0, c->other, now_ns() + 50000000ull, 0);
  sys(CROI_SYS_THREAD_EXIT, 0, 0, 0, 0, 0);
}

static void nap_then_exit(uint64_t ns) {
  sleep_until(now_ns() + ns);
  sleep_until(now_ns() + 1000000);
  sys(CROI_SYS_THREAD_EXIT, 0, 0, 0, 0, 0);
}

static int ended(uint32_t thread) {
  int done = (wait_for(thread, CROI_SIGNAL_TASK_TERMINATED, 3000000000ull) & CROI_SIGNAL_TASK_TERMINATED) != 0;
  croi_handle_close(thread);
  return done;
}

static int64_t review_fixes(const startup_t *s) {
  // Two futex waits naming each other's thread as owner: the second is a
  // cycle through its own waiter (inheritance looped until a panic).
  futex_cycle_t cycle[2] = {{0, 0}, {0, 0}};
  uint64_t sp0 = 0, sp1 = 0;
  uint32_t t0 = unstarted_thread(s, &sp0), t1 = unstarted_thread(s, &sp1);
  cycle[0].other = t1;
  cycle[1].other = t0;
  CHECK(689, sys(CROI_SYS_THREAD_START, t0, (uint64_t)futex_cycle_waiter, sp0, (uint64_t)&cycle[0], 0) == 0 &&
                 sys(CROI_SYS_THREAD_START, t1, (uint64_t)futex_cycle_waiter, sp1, (uint64_t)&cycle[1], 0) == 0 &&
                 ended(t0) && ended(t1));
  // A thread suspended before its first entry has no user registers yet
  // (its kernel stack top was live kernel frames).
  uint64_t sp = 0;
  uint32_t parked = unstarted_thread(s, &sp), token = 0;
  croi_thread_state_general_regs_t regs;
  CHECK(690, sys(CROI_SYS_TASK_SUSPEND, parked, (uint64_t)&token, 0, 0, 0) == 0 &&
                 sys(CROI_SYS_THREAD_START, parked, (uint64_t)nap_then_exit, sp, 1000, 0) == 0 &&
                 (wait_for(parked, CROI_THREAD_SUSPENDED, 2000000000ull) & CROI_THREAD_SUSPENDED) &&
                 sys(CROI_SYS_THREAD_READ_STATE, parked, CROI_THREAD_STATE_GENERAL_REGS, (uint64_t)&regs, sizeof regs,
                     0) == ERR_BAD_STATE &&
                 sys(CROI_SYS_THREAD_WRITE_STATE, parked, CROI_THREAD_STATE_GENERAL_REGS, (uint64_t)&regs,
                     sizeof regs, 0) == ERR_BAD_STATE);
  croi_handle_close(token);
  CHECK(690, ended(parked));
  // Offsets that wrap past 2^64: out of range, not a trap.
  uint32_t vmo = 0, slice = 0;
  CHECK(691, sys(CROI_SYS_VMO_CREATE, 2 * PAGE, 0, (uint64_t)&vmo, 0, 0) == 0 &&
                 sys(CROI_SYS_VMO_CREATE_CHILD, vmo, CROI_VMO_CHILD_SLICE, PAGE, PAGE, (uint64_t)&slice) == 0 &&
                 sys6(CROI_SYS_VMO_OP_RANGE, slice, CROI_VMO_OP_COMMIT, 0ull - PAGE, 0, 0, 0) == ERR_OUT_OF_RANGE);
  croi_handle_close(slice);
  croi_handle_close(vmo);
  CHECK(692, sys6(CROI_SYS_TRACE_CONFIGURE, s->resource, CROI_TRACE_OP_START, 0, 1ull << 63, 0, 0) == ERR_INVALID_ARGS);
  // A 2 s budget every 10 s, waking with budget left (its CBS products
  // passed 2^64).
  uint32_t profile = 0, napper = 0, refusal = 0;
  CHECK(693, deadline_profile(s->resource, 2000000000ll, 10000000000ll, 10000000000ll, &profile) == 0 &&
                 (napper = start_thread(s, nap_then_exit, 20000000)) != 0 &&
                 sys(CROI_SYS_OBJECT_SET_PROFILE, napper, profile, 0, (uint64_t)&refusal, 0) == 0 && ended(napper));
  croi_handle_close(profile);
  return 0;
}

// Review round 1, the medium items.
typedef struct {
  uint32_t channel, tag;
  int64_t result;
  uint32_t reply[2];
} crossed_call_t;

static void crossed_caller(uint64_t arg) {
  crossed_call_t *c = (crossed_call_t *)arg;
  uint32_t request[2] = {0, c->tag};
  croi_channel_call_args_t args = {(uint64_t)request, 0, (uint64_t)c->reply, 0, sizeof request, 0, sizeof c->reply, 0};
  uint32_t bytes = 0, handles = 0;
  c->result = sys6(CROI_SYS_CHANNEL_CALL, c->channel, 0, now_ns() + 3000000000ull, (uint64_t)&args, (uint64_t)&bytes,
                   (uint64_t)&handles);
  sys(CROI_SYS_THREAD_EXIT, 0, 0, 0, 0, 0);
}

// Answers the call waiting in `channel` with tag + 100.
static int answer(uint32_t channel) {
  uint32_t message[2] = {0, 0}, actual[2] = {0, 0};
  if (!(wait_for(channel, CROI_SIGNAL_READABLE, 2000000000ull) & CROI_SIGNAL_READABLE) ||
      chan_read(channel, message, 0, sizeof message, 0, actual) != 0 || actual[0] != sizeof message)
    return 0;
  message[1] += 100;
  return chan_write(channel, message, sizeof message, 0, 0) == 0;
}

typedef struct {
  uint32_t channel, port;
  volatile int32_t refusedAt;
} flood_t;

static void flood(uint64_t arg) {
  flood_t *f = (flood_t *)arg;
  uint64_t message = 0;
  for (int i = 0; i < 3501; i++) chan_write(f->channel, &message, sizeof message, 0, 0);
  croi_port_packet_t packet = {};
  for (int i = 0; i < 5000; i++) {
    if (croi_port_queue(f->port, &packet) == ERR_SHOULD_WAIT) {
      f->refusedAt = i;
      break;
    }
  }
  sys(CROI_SYS_THREAD_EXIT, 0, 0, 0, 0, 0);
}

// The next exception is a POLICY_ERROR with `code`; resumed.
static int policy_exception(uint32_t channel, uint32_t code) {
  croi_exception_info_t info = {};
  uint32_t exception = 0, thread = 0, handled = CROI_EXCEPTION_STATE_HANDLED;
  croi_exception_report_t report = {};
  uint64_t counts[2];
  int ok = next_exception(channel, &info, &exception) && info.type == CROI_EXCP_POLICY_ERROR &&
           sys(CROI_SYS_EXCEPTION_GET_THREAD, exception, (uint64_t)&thread, 0, 0, 0) == 0 &&
           sys6(CROI_SYS_OBJECT_GET_INFO, thread, CROI_INFO_THREAD_EXCEPTION_REPORT, (uint64_t)&report, sizeof report,
                (uint64_t)&counts[0], (uint64_t)&counts[1]) == 0 &&
           report.context.synth_code == code &&
           sys(CROI_SYS_OBJECT_SET_PROPERTY, exception, CROI_PROP_EXCEPTION_STATE, (uint64_t)&handled, 4, 0) == 0;
  croi_handle_close(thread);
  croi_handle_close(exception);
  return ok;
}

static int64_t review_medium(const startup_t *s) {
  // Both ends call at once: each request reaches the other end's queue
  // (their first txids are equal, and B's request was taken as A's reply).
  uint32_t a = 0, b = 0;
  CHECK(695, sys(CROI_SYS_CHANNEL_CREATE, 0, (uint64_t)&a, (uint64_t)&b, 0, 0) == 0);
  crossed_call_t x = {a, 1, 1, {0, 0}}, y = {b, 2, 1, {0, 0}};
  uint32_t tx = start_thread(s, crossed_caller, (uint64_t)&x);
  sleep_ns(20000000);
  uint32_t ty = start_thread(s, crossed_caller, (uint64_t)&y);
  sleep_ns(20000000);
  CHECK(695, answer(b) && answer(a) && ended(tx) && ended(ty) && x.result == 0 && x.reply[1] == 101 &&
                 y.result == 0 && y.reply[1] == 102);
  croi_handle_close(a);
  croi_handle_close(b);
  // Zircon's limits: a channel's 3501st queued message and a port's user
  // packets past 4096 raise policy exceptions (here handled and resumed).
  flood_t f = {0, 0, -1};
  uint32_t reader = 0;
  uint64_t sp = 0;
  CHECK(696, sys(CROI_SYS_CHANNEL_CREATE, 0, (uint64_t)&f.channel, (uint64_t)&reader, 0, 0) == 0 &&
                 sys(CROI_SYS_PORT_CREATE, 0, (uint64_t)&f.port, 0, 0, 0) == 0);
  uint32_t flooder = unstarted_thread(s, &sp), channel = exception_channel(flooder);
  CHECK(696, sys(CROI_SYS_THREAD_START, flooder, (uint64_t)flood, sp, (uint64_t)&f, 0) == 0 &&
                 policy_exception(channel, CROI_EXCP_POLICY_CODE_CHANNEL_FULL_WRITE));
  CHECK(697, policy_exception(channel, CROI_EXCP_POLICY_CODE_PORT_TOO_MANY_PACKETS) && ended(flooder) &&
                 f.refusedAt == 4097);
  uint32_t handles[] = {channel, f.channel, reader, f.port};
  for (int i = 0; i < 4; i++) croi_handle_close(handles[i]);
  return 0;
}

// Review round 1, the entry/exit code.
#if defined(__x86_64__)
static void far_return_to_32bit(uint64_t unused) {
  (void)unused;
  __asm__ volatile("pushq $0x1b\n"
                   "leaq 1f(%%rip), %%rax\n"
                   "pushq %%rax\n"
                   "lretq\n"
                   "1: ud2\n" ::: "rax", "memory");
}
#endif

#if defined(__aarch64__)
// Leaves `marker` in this CPU's TPIDR_EL0 (spinning a while so that the
// markers spread over every CPU).
static void mark_tls_and_exit(uint64_t marker) {
  __asm__ volatile("msr tpidr_el0, %0" ::"r"(marker));
  uint64_t until = now_ns() + 30000000;
  while (now_ns() < until) {
  }
  sys(CROI_SYS_THREAD_EXIT, 0, 0, 0, 0, 0);
}

static void read_tls_and_exit(uint64_t slot) {
  uint64_t tls;
  __asm__ volatile("mrs %0, tpidr_el0" : "=r"(tls));
  *(volatile uint64_t *)slot = tls;
  sys(CROI_SYS_THREAD_EXIT, 0, 0, 0, 0, 0);
}
#endif

#if defined(__x86_64__)
typedef struct {
  uint32_t self;
  int64_t result;
} fs_probe_t;

// Asks for a kernel-half FS base for itself.
static void kernel_fs_base(uint64_t arg) {
  fs_probe_t *p = (fs_probe_t *)arg;
  uint64_t base = 0xffff800000001000ull;
  p->result = sys(CROI_SYS_OBJECT_SET_PROPERTY, p->self, CROI_PROP_REGISTER_FS, (uint64_t)&base, 8, 0);
  sys(CROI_SYS_THREAD_EXIT, 0, 0, 0, 0, 0);
}
#endif

// The low items: FS/GS bases in user space only, PSCI 1.3's SYSTEM_OFF2
// the kernel's.
static int64_t review_low(const startup_t *s) {
#if defined(__x86_64__)
  uint64_t sp = 0;
  fs_probe_t probe = {0, 1};
  probe.self = unstarted_thread(s, &sp);
  CHECK(701, sys(CROI_SYS_THREAD_START, probe.self, (uint64_t)kernel_fs_base, sp, (uint64_t)&probe, 0) == 0 &&
                 ended(probe.self) && probe.result == ERR_INVALID_ARGS);
#elif defined(__aarch64__)
  uint32_t off2 = 0;
  CHECK(702, resource_create(s->resource, CROI_RSRC_KIND_SMC, 0xC4000015u, 1, &off2) == ERR_ACCESS_DENIED &&
                 resource_create(s->resource, CROI_RSRC_KIND_SMC, 0x84000015u, 1, &off2) == ERR_ACCESS_DENIED);
#else
  (void)s;
#endif
  return 0;
}

static int64_t review_entry(const startup_t *s) {
  // An entry point outside user space is refused (amd64's iretq faulted
  // in ring 0 on a non-canonical one).
  uint64_t sp = 0;
  uint32_t bad = unstarted_thread(s, &sp);
  CHECK(698, sys(CROI_SYS_THREAD_START, bad, 0x0000800000000000ull, sp, 0, 0) == ERR_INVALID_ARGS);
  croi_handle_close(bad);
#if defined(__x86_64__)
  // The 32-bit user code segment isn't present: a far return to it faults
  // on the segment (it reached 32-bit mode, whose SYSCALL went to an unset
  // CSTAR on AMD).
  uint32_t far = unstarted_thread(s, &sp), channel = exception_channel(far), exception = 0, thread = 0;
  uint32_t exit = CROI_EXCEPTION_STATE_THREAD_EXIT;
  croi_exception_info_t info = {};
  croi_exception_report_t report = {};
  uint64_t counts[2];
  CHECK(699, sys(CROI_SYS_THREAD_START, far, (uint64_t)far_return_to_32bit, sp, 0, 0) == 0 &&
                 next_exception(channel, &info, &exception) && info.type == CROI_EXCP_GENERAL &&
                 sys(CROI_SYS_EXCEPTION_GET_THREAD, exception, (uint64_t)&thread, 0, 0, 0) == 0 &&
                 sys6(CROI_SYS_OBJECT_GET_INFO, thread, CROI_INFO_THREAD_EXCEPTION_REPORT, (uint64_t)&report,
                      sizeof report, (uint64_t)&counts[0], (uint64_t)&counts[1]) == 0 &&
                 report.context.arch.vector == 11 &&  // #NP
                 sys(CROI_SYS_OBJECT_SET_PROPERTY, exception, CROI_PROP_EXCEPTION_STATE, (uint64_t)&exit, 4, 0) == 0);
  croi_handle_close(thread);
  croi_handle_close(exception);
  CHECK(699, ended(far));
  croi_handle_close(channel);
#endif
#if defined(__aarch64__)
  // A new thread starts with its own TLS register (0), not the one the
  // last user thread on its CPU left (ours, here).
  // Spinners leave a marker in every CPU's register first.
  uint64_t saved, slots[8];
  const uint64_t marker = 0x5a5a5a5a00000000ull;
  __asm__ volatile("mrs %0, tpidr_el0" : "=r"(saved));
  __asm__ volatile("msr tpidr_el0, %0" ::"r"(marker));
  uint32_t spinners[8];
  int all = 1;
  for (int i = 0; i < 8; i++) spinners[i] = start_thread(s, mark_tls_and_exit, marker);
  for (int i = 0; i < 8; i++) all &= ended(spinners[i]);
  for (int i = 0; i < 8; i++) {
    slots[i] = 1;
    all &= ended(start_thread(s, read_tls_and_exit, (uint64_t)&slots[i])) && slots[i] == 0;
  }
  __asm__ volatile("msr tpidr_el0, %0" ::"r"(saved));
  CHECK(700, all);
#endif
  return 0;
}

// Negative tests from the second review (pager, VMO ops).
// 740: a pager answering every READ with 'P' pages until told to stop.
// r[0] port, [1] pager, [2] vmo, [3] stop, [4] supplies.
static void race_pager(uint64_t arg) {
  volatile uint64_t *r = (volatile uint64_t *)arg;
  croi_port_packet_t packet;
  char page[PAGE];
  for (int i = 0; i < PAGE; i++) page[i] = 'P';
  while (!r[3]) {
    if (croi_port_wait((uint32_t)r[0], now_ns() + 50000000ull, &packet, 0) != 0) continue;
    uint64_t *req = (uint64_t *)&packet.payload;
    if (packet.type != CROI_PKT_TYPE_PAGE_REQUEST || (uint16_t)req[0] != CROI_PAGER_VMO_READ) continue;
    uint32_t aux = 0;
    sys(CROI_SYS_VMO_CREATE, req[2], 0, (uint64_t)&aux, 0, 0);
    for (uint64_t at = 0; at < req[2]; at += PAGE) vmo_set(aux, page, at, PAGE);
    sys6(CROI_SYS_PAGER_SUPPLY_PAGES, (uint32_t)r[1], (uint32_t)r[2], req[1], req[2], aux, 0);
    croi_handle_close(aux);
    r[4]++;
  }
  sys(CROI_SYS_THREAD_EXIT, 0, 0, 0, 0, 0);
}

// 740: reads page 0 until told to stop, keeping the slowest read and any
// failure. q[0] vmo, [1] stop, [2] reads, [3] slowest ns, [4] first error,
// [5] a read's start (0 between reads).
static void race_reader(uint64_t arg) {
  volatile uint64_t *q = (volatile uint64_t *)arg;
  char c = 0;
  while (!q[1]) {
    uint64_t start = now_ns();
    q[5] = start;
    int64_t result = vmo_get((uint32_t)q[0], &c, 0, 1);
    q[5] = 0;
    uint64_t took = now_ns() - start;
    if (took > q[3]) q[3] = took;
    if (result != 0 && q[4] == 0) q[4] = (uint64_t)result;
    if (result == 0 && c != 'P' && c != 0 && q[4] == 0) q[4] = 1;
    q[2]++;
  }
  sys(CROI_SYS_THREAD_EXIT, 0, 0, 0, 0, 0);
}

// K15d: object_get_child (Zircon's), for Todhchai's Inspector.
static uint32_t handle_rights(uint32_t handle) {
  croi_info_handle_basic_t info;
  zero_bytes(&info, sizeof info);
  sys(CROI_SYS_OBJECT_GET_INFO, handle, CROI_INFO_HANDLE_BASIC, (uint64_t)&info, sizeof info, 0);
  return info.rights;
}

static int64_t get_child(const startup_t *s) {
  const uint32_t enumerate = 1u << 8, destroy = 1u << 9, inspect = 1u << 15;
  uint32_t job = 0, thread = 0, process = 0, found = 0, sub = 0, worker = 0, weak = 0, port = 0, none = 0;
  CHECK(746, sys(CROI_SYS_JOB_CREATE, s->job, 0, (uint64_t)&job, 0, 0) == 0);
  process = make_child(s, job, &thread);
  uint64_t jk = koid_of(job), pk = koid_of(process), tk = koid_of(thread);
  start_child(process, thread, 2);  // spins until killed
  // A job's process and child job, by koid; a process's thread with fewer rights.
  CHECK(746, sys(CROI_SYS_OBJECT_GET_CHILD, job, pk, RIGHT_SAME, (uint64_t)&found, 0) == 0 && koid_of(found) == pk &&
                 handle_rights(found) == handle_rights(job));
  CHECK(747, sys(CROI_SYS_OBJECT_GET_CHILD, s->job, jk, RIGHT_SAME, (uint64_t)&sub, 0) == 0 && koid_of(sub) == jk);
  CHECK(748, sys(CROI_SYS_OBJECT_GET_CHILD, found, tk, RIGHT_READ | inspect, (uint64_t)&worker, 0) == 0 &&
                 koid_of(worker) == tk && handle_rights(worker) == (RIGHT_READ | inspect));
  // Refusals, in Zircon's order: a bad handle, no ENUMERATE, rights beyond
  // the parent's, not a child (a grandchild, a thread of a job, nothing).
  CHECK(749, croi_handle_duplicate(job, inspect | enumerate, &weak, 0) == 0 &&
                 croi_handle_duplicate(job, inspect, &none, 0) == 0 &&
                 sys(CROI_SYS_PORT_CREATE, 0, (uint64_t)&port, 0, 0, 0) == 0 &&
                 sys(CROI_SYS_OBJECT_GET_CHILD, 0x12340003, pk, RIGHT_SAME, (uint64_t)&found, 0) == ERR_BAD_HANDLE &&
                 sys(CROI_SYS_OBJECT_GET_CHILD, none, pk, RIGHT_SAME, (uint64_t)&found, 0) == ERR_ACCESS_DENIED &&
                 sys(CROI_SYS_OBJECT_GET_CHILD, port, pk, RIGHT_SAME, (uint64_t)&found, 0) == ERR_ACCESS_DENIED &&
                 sys(CROI_SYS_OBJECT_GET_CHILD, weak, pk, inspect | destroy, (uint64_t)&found, 0) == ERR_ACCESS_DENIED &&
                 sys(CROI_SYS_OBJECT_GET_CHILD, weak, pk, RIGHT_SAME | inspect, (uint64_t)&found, 0) == ERR_ACCESS_DENIED);
  uint32_t got = 0;
  CHECK(750, sys(CROI_SYS_OBJECT_GET_CHILD, weak, pk, RIGHT_SAME, (uint64_t)&got, 0) == 0 &&
                 handle_rights(got) == (inspect | enumerate) &&
                 sys(CROI_SYS_OBJECT_GET_CHILD, s->job, pk, RIGHT_SAME, (uint64_t)&found, 0) == ERR_NOT_FOUND &&
                 sys(CROI_SYS_OBJECT_GET_CHILD, job, tk, RIGHT_SAME, (uint64_t)&found, 0) == ERR_NOT_FOUND &&
                 sys(CROI_SYS_OBJECT_GET_CHILD, job, 1, RIGHT_SAME, (uint64_t)&found, 0) == ERR_NOT_FOUND);
  // Dead children aren't found, though handles to them are still open.
  uint32_t process2 = 0;
  CHECK(751, sys(CROI_SYS_OBJECT_GET_CHILD, job, pk, RIGHT_SAME, (uint64_t)&process2, 0) == 0 &&
                 sys(CROI_SYS_TASK_KILL, process, 0, 0, 0, 0) == 0 &&
                 (wait_terminated(process) & CROI_SIGNAL_TASK_TERMINATED) &&
                 sys(CROI_SYS_OBJECT_GET_CHILD, job, pk, RIGHT_SAME, (uint64_t)&found, 0) == ERR_NOT_FOUND &&
                 sys(CROI_SYS_OBJECT_GET_CHILD, process2, tk, RIGHT_SAME, (uint64_t)&found, 0) == ERR_NOT_FOUND);
  // found is still 746's handle: refused calls write nothing.
  uint32_t handles[] = {job, thread, process, sub, worker, weak, port, none, got, process2, found};
  for (int i = 0; i < 11; i++) croi_handle_close(handles[i]);
  return 0;
}

static int64_t review_open(const startup_t *s) {
  // 737, 738 and 745 (a VMO's size lock) are VmoSuite's.
  // 739: op DIRTY over a dirty zero interval (a TRAP_DIRTY VMO's grown
  // space) commits zero pages there, dirty (Zircon's; it was NOT_FOUND).
  uint32_t tp = 0, tport = 0, tv = 0;
  croi_vmo_dirty_range_t ranges[4];
  uint64_t counts[2] = {0, 0};
  croi_info_vmo_t info;
  zero_bytes(&info, sizeof info);
  char byte = 1;
  CHECK(739, sys(CROI_SYS_PAGER_CREATE, 0, (uint64_t)&tp, 0, 0, 0) == 0 &&
                 sys(CROI_SYS_PORT_CREATE, 0, (uint64_t)&tport, 0, 0, 0) == 0 &&
                 sys6(CROI_SYS_PAGER_CREATE_VMO, tp, CROI_VMO_TRAP_DIRTY | CROI_VMO_RESIZABLE, tport, 9, PAGE,
                      (uint64_t)&tv) == 0 &&
                 sys(CROI_SYS_VMO_SET_SIZE, tv, 3 * PAGE, 0, 0, 0) == 0 &&
                 sys6(CROI_SYS_PAGER_OP_RANGE, tp, CROI_PAGER_OP_DIRTY, tv, PAGE, 2 * PAGE, 0) == 0 &&
                 sys6(CROI_SYS_PAGER_QUERY_DIRTY_RANGES, tp | (uint64_t)tv << 32, 0, 3 * PAGE, (uint64_t)ranges,
                      sizeof ranges, (uint64_t)counts) == 0 &&
                 counts[0] == 1 && ranges[0].offset == PAGE && ranges[0].length == 2 * PAGE && ranges[0].options == 0 &&
                 sys6(CROI_SYS_OBJECT_GET_INFO, tv, CROI_INFO_VMO, (uint64_t)&info, sizeof info, 0, 0) == 0 &&
                 info.committed_bytes == 2 * PAGE &&
                 vmo_get(tv, &byte, 2 * PAGE + 7, 1) == 0 && byte == 0);
  croi_handle_close(tv);
  croi_handle_close(tport);
  croi_handle_close(tp);

  // 740: a reader racing ZEROs: each round ZERO makes page 0 a zero
  // interval and a writeback hands it back to the pager. A read that saw
  // the gap just before a ZERO used to wait for a supply that never comes
  // (it skips zero intervals): 300 s. Every read here finishes promptly.
  uint32_t rp = 0, rport = 0, rv = 0;
  CHECK(740, sys(CROI_SYS_PAGER_CREATE, 0, (uint64_t)&rp, 0, 0, 0) == 0 &&
                 sys(CROI_SYS_PORT_CREATE, 0, (uint64_t)&rport, 0, 0, 0) == 0 &&
                 sys6(CROI_SYS_PAGER_CREATE_VMO, rp, 0, rport, 3, PAGE, (uint64_t)&rv) == 0);
  volatile uint64_t r[5] = {rport, rp, rv, 0, 0}, q[6] = {rv, 0, 0, 0, 0, 0};
  uint32_t server = start_thread(s, race_pager, (uint64_t)r), reader = start_thread(s, race_reader, (uint64_t)q);
  int stuck = 0;
  for (int round = 0; round < 3000 && !stuck; round++) {
    sys6(CROI_SYS_VMO_OP_RANGE, rv, CROI_VMO_OP_ZERO, 0, PAGE, 0, 0);
    sys6(CROI_SYS_PAGER_OP_RANGE, rp, CROI_PAGER_OP_WRITEBACK_BEGIN, rv, 0, PAGE, 0);
    sys6(CROI_SYS_PAGER_OP_RANGE, rp, CROI_PAGER_OP_WRITEBACK_END, rv, 0, PAGE, 0);
    uint64_t since = q[5];
    if (since != 0 && now_ns() - since > 1000000000ull) stuck = 1;
  }
  for (int i = 0; i < 100 && !stuck; i++) {  // the last read, if any, finishes
    uint64_t since = q[5];
    if (since == 0) break;
    if (now_ns() - since > 1000000000ull) stuck = 1;
    sleep_ns(20000000);
  }
  uint64_t reads = q[2], slowest = q[3], error = q[4];
  q[1] = 1;
  r[3] = 1;
  sys6(CROI_SYS_PAGER_OP_RANGE, rp, CROI_PAGER_OP_FAIL, rv, 0, PAGE, (uint64_t)(int64_t)-40);  // frees a stuck reader
  join(reader);
  join(server);
  CHECK(741, !stuck);
  CHECK(742, reads > 100);
  CHECK(743, slowest < 1000000000ull);
  CHECK(744, error == 0);
  croi_handle_close(rv);
  croi_handle_close(rport);
  croi_handle_close(rp);
  return 0;
}

static int64_t review_pager(const startup_t *s) {
  (void)s;
  uint32_t big = 0, anon = 0, ro = 0;
  croi_info_vmo_t info;
  zero_bytes(&info, sizeof info);  // (= {} calls memset, which this program lacks)
  uint64_t counts[2];
  CHECK(707, sys(CROI_SYS_VMO_CREATE, PAGE, CROI_VMO_RESIZABLE, (uint64_t)&big, 0, 0) == 0 &&
                 sys(CROI_SYS_VMO_SET_SIZE, big, 0xFFFFFFFFFFFFF000ull, 0, 0, 0) == ERR_OUT_OF_RANGE &&
                 sys(CROI_SYS_VMO_SET_SIZE, big, 0xFFFFFFFFFFFF0001ull, 0, 0, 0) == ERR_OUT_OF_RANGE);
  // PREFETCH of an anonymous VMO commits nothing (through a READ handle).
  CHECK(708, sys(CROI_SYS_VMO_CREATE, 4 * PAGE, 0, (uint64_t)&anon, 0, 0) == 0 &&
                 croi_handle_duplicate(anon, RIGHT_READ, &ro, 0) == 0 &&
                 sys6(CROI_SYS_VMO_OP_RANGE, ro, CROI_VMO_OP_PREFETCH, 0, 4 * PAGE, 0, 0) == 0 &&
                 sys6(CROI_SYS_OBJECT_GET_INFO, anon, CROI_INFO_VMO, (uint64_t)&info, sizeof info, (uint64_t)&counts[0],
                      (uint64_t)&counts[1]) == 0 &&
                 info.committed_bytes == 0);
  // Hints on a VMO no pager backs are ignored, range and all; no
  // invalidate (NOT_SUPPORTED before rights).
  CHECK(709, sys6(CROI_SYS_VMO_OP_RANGE, anon, CROI_VMO_OP_DONT_NEED, 8 * PAGE, PAGE, 0, 0) == 0 &&
                 sys6(CROI_SYS_VMO_OP_RANGE, anon, CROI_VMO_OP_ALWAYS_NEED, 0, ~0ull, 0, 0) == 0);
  CHECK(710, sys6(CROI_SYS_VMO_OP_RANGE, ro, CROI_VMO_OP_CACHE_INVALIDATE, 0, PAGE, 0, 0) == ERR_NOT_SUPPORTED);
  // A supply far past the pager VMO is refused before anything is taken
  // (it listed every page of the 1 TiB range); DIRTY's range before TRAP_DIRTY.
  uint32_t pg = 0, port = 0, paged = 0, aux = 0;
  CHECK(711, sys(CROI_SYS_PAGER_CREATE, 0, (uint64_t)&pg, 0, 0, 0) == 0 &&
                 sys(CROI_SYS_PORT_CREATE, 0, (uint64_t)&port, 0, 0, 0) == 0 &&
                 sys6(CROI_SYS_PAGER_CREATE_VMO, pg, 0, port, 1, 4 * PAGE, (uint64_t)&paged) == 0 &&
                 sys(CROI_SYS_VMO_CREATE, 1ull << 40, 0, (uint64_t)&aux, 0, 0) == 0 &&
                 sys6(CROI_SYS_PAGER_SUPPLY_PAGES, pg, paged, 0, 1ull << 40, aux, 0) == ERR_OUT_OF_RANGE);
  CHECK(712, sys6(CROI_SYS_PAGER_OP_RANGE, pg, CROI_PAGER_OP_DIRTY, paged, 8 * PAGE, PAGE, 0) == ERR_OUT_OF_RANGE &&
                 sys6(CROI_SYS_PAGER_OP_RANGE, pg, CROI_PAGER_OP_DIRTY, paged, 0, PAGE, 0) == ERR_NOT_SUPPORTED);
  uint32_t handles[] = {big, anon, ro, pg, port, paged, aux};
  for (int i = 0; i < 7; i++) croi_handle_close(handles[i]);
  return 0;
}

// K15a: memory accounts (account.h).
static croi_info_memory_account_t account_info(uint32_t account) {
  croi_info_memory_account_t info;
  zero_bytes(&info, sizeof info);
  uint64_t counts[2];
  sys6(CROI_SYS_OBJECT_GET_INFO, account, CROI_INFO_MEMORY_ACCOUNT, (uint64_t)&info, sizeof info, (uint64_t)&counts[0],
       (uint64_t)&counts[1]);
  return info;
}

static int pressure_packet(uint32_t port, uint64_t level, uint64_t charged) {
  croi_port_packet_t packet;
  zero_bytes(&packet, sizeof packet);
  return croi_port_wait(port, now_ns() + 1000000000ull, &packet, 0) == 0 &&
         packet.type == CROI_PKT_TYPE_MEMORY_PRESSURE && packet.key == 0xACC && packet.payload[3] == level &&
         packet.payload[1] == charged && packet.payload[0] == 8 * PAGE;
}

static int64_t memory_accounts(const startup_t *s) {
  uint32_t account = 0, port = 0, vmo = 0;
  // 8 pages; warning at 50% (4 pages), critical at 75% (6), left below 80%.
  CHECK(713, sys(CROI_SYS_ACCOUNT_CREATE, s->resource, 8 * PAGE, 50 | 75ull << 32, (uint64_t)&account, 0) == 0 &&
                 sys(CROI_SYS_ACCOUNT_CREATE, s->resource, PAGE, 101, (uint64_t)&port, 0) == ERR_INVALID_ARGS &&
                 account_info(account).limit == 8 * PAGE && account_info(account).warning_bytes == 4 * PAGE &&
                 account_info(account).critical_bytes == 6 * PAGE && account_info(account).charged == 0);
  // Charged as pages commit, to the account CHARGE_TO names; NO_MEMORY past it.
  CHECK(714, sys(CROI_SYS_PORT_CREATE, 0, (uint64_t)&port, 0, 0, 0) == 0 &&
                 bind1(port, account, CROI_BIND_PRESSURE | CROI_BIND_PERSISTENT, 0xACC, 0) == 0 &&
                 sys(CROI_SYS_VMO_CREATE, 16 * PAGE, CROI_VMO_CHARGE_TO, (uint64_t)&vmo, account, 0) == 0 &&
                 sys6(CROI_SYS_VMO_OP_RANGE, vmo, CROI_VMO_OP_COMMIT, 0, 3 * PAGE, 0, 0) == 0 &&
                 account_info(account).charged == 3 * PAGE && account_info(account).level == 0 &&
                 sys6(CROI_SYS_VMO_OP_RANGE, vmo, CROI_VMO_OP_COMMIT, 0, 9 * PAGE, 0, 0) == ERR_NO_MEMORY);
  // The levels, each change a packet: up to warning and critical, then
  // down to normal (decommitted to 2 pages, below 80% of both).
  sys6(CROI_SYS_VMO_OP_RANGE, vmo, CROI_VMO_OP_DECOMMIT, 0, 16 * PAGE, 0, 0);
  // The failed commit crossed both levels on its way to the limit: drain
  // that packet first.
  croi_port_packet_t stale;
  while (croi_port_wait(port, 0, &stale, 0) == 0) {}
  CHECK(715, sys6(CROI_SYS_VMO_OP_RANGE, vmo, CROI_VMO_OP_COMMIT, 0, 4 * PAGE, 0, 0) == 0 &&
                 pressure_packet(port, CROI_MEMORY_LEVEL_WARNING, 4 * PAGE));
  CHECK(719, sys6(CROI_SYS_VMO_OP_RANGE, vmo, CROI_VMO_OP_COMMIT, 0, 6 * PAGE, 0, 0) == 0 &&
                 pressure_packet(port, CROI_MEMORY_LEVEL_CRITICAL, 6 * PAGE));
  // Two entries into pressure: the failed commit's, and this one.
  CHECK(720, sys6(CROI_SYS_VMO_OP_RANGE, vmo, CROI_VMO_OP_DECOMMIT, 2 * PAGE, 4 * PAGE, 0, 0) == 0 &&
                 pressure_packet(port, CROI_MEMORY_LEVEL_NORMAL, 2 * PAGE) &&
                 account_info(account).pressure_events == 2);
  // The limit never drops below what is charged.
  CHECK(716, sys(CROI_SYS_ACCOUNT_SET_LIMIT, account, PAGE, 0, 0, 0) == ERR_BAD_STATE &&
                 sys(CROI_SYS_ACCOUNT_SET_LIMIT, account, 8 * PAGE, 0, 0, 0) == 0);
  croi_handle_close(vmo);
  CHECK(716, account_info(account).charged == 0);
  // A snapshot charges the pages it copies in, and gives them back.
  uint32_t source = 0, copy = 0;
  CHECK(721, sys(CROI_SYS_VMO_CREATE, 2 * PAGE, 0, (uint64_t)&source, 0, 0) == 0 &&
                 sys6(CROI_SYS_VMO_OP_RANGE, source, CROI_VMO_OP_COMMIT, 0, 2 * PAGE, 0, 0) == 0 &&
                 sys6(CROI_SYS_VMO_CREATE_CHILD, source, CROI_VMO_CHILD_SNAPSHOT | CROI_VMO_CHARGE_TO, 0, 2 * PAGE,
                      (uint64_t)&copy, account) == 0 &&
                 account_info(account).charged == 2 * PAGE &&
                 croi_handle_close(copy) == 0 && account_info(account).charged == 0);
  croi_handle_close(source);
  // A process charges the account it was given (before it starts).
  uint32_t thread = 0, child = make_child(s, s->job, &thread);
  CHECK(717, sys(CROI_SYS_PROCESS_SET_ACCOUNT, child, account, 0, 0, 0) == 0);
  start_child(child, thread, 12);
  uint64_t until = now_ns() + 3000000000ull;
  while (account_info(account).charged != 2 * PAGE && now_ns() < until) sleep_ns(1000000);
  CHECK(717, account_info(account).charged == 2 * PAGE &&
                 sys(CROI_SYS_PROCESS_SET_ACCOUNT, child, account, 0, 0, 0) == ERR_BAD_STATE &&
                 sys(CROI_SYS_TASK_KILL, child, 0, 0, 0, 0) == 0 &&
                 (wait_terminated(child) & CROI_SIGNAL_TASK_TERMINATED));
  croi_handle_close(child);
  croi_handle_close(thread);
  until = now_ns() + 3000000000ull;
  while (account_info(account).charged != 0 && now_ns() < until) sleep_ns(1000000);
  CHECK(717, account_info(account).charged == 0);
  // Device-local: a physical VMO's slice charged in full, until it goes; a
  // reference takes no account.
  if (s->ecam) {
    uint32_t physical = 0, slice = 0, anon = 0, reference = 0;
    CHECK(718, sys(CROI_SYS_VMO_CREATE_PHYSICAL, s->resource, s->ecam, 4 * PAGE, (uint64_t)&physical, 0) == 0 &&
                   sys6(CROI_SYS_VMO_CREATE_CHILD, physical, CROI_VMO_CHILD_SLICE | CROI_VMO_CHARGE_TO, 0, 2 * PAGE,
                        (uint64_t)&slice, account) == 0 &&
                   account_info(account).charged == 2 * PAGE &&
                   croi_handle_close(slice) == 0 && account_info(account).charged == 0 &&
                   sys(CROI_SYS_VMO_CREATE, PAGE, 0, (uint64_t)&anon, 0, 0) == 0 &&
                   sys6(CROI_SYS_VMO_CREATE_CHILD, anon, CROI_VMO_CHILD_REFERENCE | CROI_VMO_CHARGE_TO, 0, 0,
                        (uint64_t)&reference, account) == ERR_INVALID_ARGS);
    croi_handle_close(physical);
    croi_handle_close(anon);
  }
  croi_handle_close(port);
  croi_handle_close(account);
  return 0;
}

// K15b: reservations, atomic views and the JIT (ext 7).
static croi_info_vmar_jit_t vmar_jit_info(uint32_t vmar) {
  croi_info_vmar_jit_t info = {0, 0, 0, 0};
  uint64_t counts[2];
  sys6(CROI_SYS_OBJECT_GET_INFO, vmar, CROI_INFO_VMAR_JIT, (uint64_t)&info, sizeof info, (uint64_t)&counts[0],
       (uint64_t)&counts[1]);
  return info;
}

#if defined(__x86_64__)
static uint32_t read_pkru(void) {
  uint32_t eax, edx;
  __asm__ volatile("rdpkru" : "=a"(eax), "=d"(edx) : "c"(0));
  return eax;
}
static void write_pkru(uint32_t value) { __asm__ volatile("wrpkru" ::"a"(value), "c"(0), "d"(0) : "memory"); }

static void pkru_reader(uint64_t slot) {
  *(volatile uint32_t *)slot = read_pkru();
  sys(CROI_SYS_THREAD_EXIT, 0, 0, 0, 0, 0);
}
#endif

// A function returning 42, as each arch encodes it.
#if defined(__x86_64__)
static const uint8_t answer_code[] = {0xb8, 0x2a, 0x00, 0x00, 0x00, 0xc3};  // mov $42, %eax; ret
#elif defined(__aarch64__)
static const uint32_t answer_code[] = {0x52800540, 0xd65f03c0};  // mov w0, #42; ret
#else
static const uint32_t answer_code[] = {0x02a00513, 0x00008067};  // li a0, 42; ret
#endif

static int64_t jit_views(const startup_t *s) {
  const uint32_t all = CROI_VM_CAN_MAP_READ | CROI_VM_CAN_MAP_WRITE | CROI_VM_CAN_MAP_EXECUTE;
  const uint32_t rw = CROI_VM_PERM_READ | CROI_VM_PERM_WRITE, rx = CROI_VM_PERM_READ | CROI_VM_PERM_EXECUTE;
  uint32_t reservation = 0, a = 0, b = 0;
  uint64_t base = 0, at = 0;
  // A reservation: views only.
  CHECK(722, sys6(CROI_SYS_VMAR_ALLOCATE, s->vmar | (uint64_t)(all | CROI_VM_RESERVATION) << 32, 0, 16 * PAGE,
                  (uint64_t)&reservation, (uint64_t)&base, 0) == 0 &&
                 vmar_jit_info(reservation).flags == CROI_VMAR_JIT_FLAG_RESERVATION &&
                 vmar_jit_info(reservation).mechanism == CROI_JIT_MECHANISM_VIEWS &&
                 vmar_jit_info(s->vmar).mechanism == CROI_JIT_MECHANISM_NONE &&
                 sys(CROI_SYS_VMO_CREATE, 2 * PAGE, 0, (uint64_t)&a, 0, 0) == 0 &&
                 sys(CROI_SYS_VMO_CREATE, 2 * PAGE, 0, (uint64_t)&b, 0, 0) == 0 &&
                 croi_vmar_map(reservation, rw, 0, a, 0, PAGE, &at) ==
                     ERR_INVALID_ARGS);
  // A view replaced by another VMO's pages.
  uint32_t one = 1, two = 2;
  volatile uint32_t *word = (volatile uint32_t *)base;
  CHECK(723, vmo_set(a, &one, 0, 4) == 0 &&
                 vmo_set(b, &two, 0, 4) == 0 &&
                 sys(CROI_SYS_VMAR_MAP_VIEW, reservation | (uint64_t)rw << 32, 0, a, 0, 2 * PAGE) == 0 &&
                 *word == 1 &&
                 sys(CROI_SYS_VMAR_MAP_VIEW, reservation | (uint64_t)rw << 32, 0, b, 0, 2 * PAGE) == 0 && *word == 2);
  // W^X outside a JIT reservation with a key; protect and commit on views.
  // (an executable VMO, so that it is W^X that refuses, not the rights)
  uint32_t plain = 0, exec = 0;
  CHECK(724, sys(CROI_SYS_VMO_CREATE, PAGE, 0, (uint64_t)&plain, 0, 0) == 0 &&
                 sys(CROI_SYS_VMO_REPLACE_AS_EXECUTABLE, plain, s->resource, (uint64_t)&exec, 0, 0) == 0 &&
                 sys(CROI_SYS_VMAR_MAP_VIEW, reservation | (uint64_t)(rw | CROI_VM_PERM_EXECUTE) << 32, 4 * PAGE, exec,
                     0, PAGE) == ERR_INVALID_ARGS &&
                 sys(CROI_SYS_VMAR_MAP_VIEW, reservation | (uint64_t)rx << 32, 4 * PAGE, exec, 0, PAGE) == 0);
  croi_handle_close(exec);
  CHECK(727, sys6(CROI_SYS_VMAR_OP_RANGE, reservation, CROI_VMO_OP_COMMIT, base, 2 * PAGE, 0, 0) == 0 &&
                 croi_vmar_protect(reservation, CROI_VM_PERM_READ, base, 2 * PAGE) == 0 &&
                 *word == 2);
  sys(CROI_SYS_VMAR_DESTROY, reservation, 0, 0, 0, 0);
  croi_handle_close(reservation);
  // A reservation at a chosen place.
  uint32_t fixed = 0;
  uint64_t fixed_base = 0, offset = 0x40000000ull;
  CHECK(728, sys6(CROI_SYS_VMAR_ALLOCATE, s->vmar | (uint64_t)(all | CROI_VM_RESERVATION | CROI_VM_SPECIFIC) << 32,
                  offset, 4 * PAGE, (uint64_t)&fixed, (uint64_t)&fixed_base, 0) == 0);
  croi_info_vmar_t root = {0, 0};
  uint64_t counts[2];
  CHECK(728, sys6(CROI_SYS_OBJECT_GET_INFO, s->vmar, CROI_INFO_VMAR, (uint64_t)&root, sizeof root, (uint64_t)&counts[0],
                  (uint64_t)&counts[1]) == 0 &&
                 fixed_base == root.base + offset);
  sys(CROI_SYS_VMAR_DESTROY, fixed, 0, 0, 0, 0);
  croi_handle_close(fixed);
  // A JIT by dual views: written through RW, called through RX, one
  // executable VMO (VMEX).
  uint32_t jit = 0, raw = 0, code = 0;
  uint64_t jit_base = 0;
  CHECK(725, sys6(CROI_SYS_VMAR_ALLOCATE, s->vmar | (uint64_t)(all | CROI_VM_JIT) << 32, 0, 8 * PAGE, (uint64_t)&jit,
                  (uint64_t)&jit_base, 0) == 0 &&
                 (vmar_jit_info(jit).flags & CROI_VMAR_JIT_FLAG_JIT) &&
                 sys(CROI_SYS_VMO_CREATE, PAGE, 0, (uint64_t)&raw, 0, 0) == 0 &&
                 sys(CROI_SYS_VMO_REPLACE_AS_EXECUTABLE, raw, s->resource, (uint64_t)&code, 0, 0) == 0 &&
                 sys(CROI_SYS_VMAR_MAP_VIEW, jit | (uint64_t)rw << 32, 0, code, 0, PAGE) == 0 &&
                 sys(CROI_SYS_VMAR_MAP_VIEW, jit | (uint64_t)rx << 32, 4 * PAGE, code, 0, PAGE) == 0);
  volatile uint8_t *writable = (volatile uint8_t *)jit_base;
  for (unsigned i = 0; i < sizeof answer_code; i++) writable[i] = ((const uint8_t *)answer_code)[i];
  CHECK(725, sys6(CROI_SYS_VMO_OP_RANGE, code, CROI_VMO_OP_CACHE_SYNC, 0, PAGE, 0, 0) == 0 &&
                 ((uint64_t (*)(void))(jit_base + 4 * PAGE))() == 42);
#if defined(__x86_64__)
  // With protection keys: an RWX view; writes open for this thread alone
  // (WRPKRU), kept across a switch; another thread's stay closed.
  if (vmar_jit_info(jit).mechanism == CROI_JIT_MECHANISM_PROTECTION_KEYS) {
    uint32_t key = vmar_jit_info(jit).key, closed = read_pkru();
    uint32_t open = closed & ~(3u << (2 * key));
    volatile uint32_t other = 0;
    CHECK(726, key >= 1 && key <= 15 && (closed & (2u << (2 * key))) &&
                   sys(CROI_SYS_VMAR_MAP_VIEW, jit | (uint64_t)(rw | CROI_VM_PERM_EXECUTE) << 32, 2 * PAGE, code, 0,
                       PAGE) == 0);
    write_pkru(open);
    sleep_ns(2000000);  // switched out and back: the PKRU it set comes back
    uint32_t after = read_pkru();
    uint32_t reader = start_thread(s, pkru_reader, (uint64_t)&other);
    int reader_ok = ended(reader);
    write_pkru(closed);
    CHECK(726, after == open && reader_ok && (other & (2u << (2 * key))) != 0);
  }
#endif
  sys(CROI_SYS_VMAR_DESTROY, jit, 0, 0, 0, 0);
  uint32_t handles[] = {jit, code, a, b};
  for (int i = 0; i < 4; i++) croi_handle_close(handles[i]);
  return 0;
}

// K15c's idle-state checks (729-736) moved to the Swift `idle` suite.

static uint64_t pac_sign(uint64_t value, uint64_t modifier) {
#if defined(__aarch64__)
  register uint64_t x17 __asm__("x17") = value;
  register uint64_t x16 __asm__("x16") = modifier;
  __asm__ volatile("hint #8" : "+r"(x17) : "r"(x16));  // pacia1716
  return x17;
#else
  (void)modifier;
  return value;
#endif
}

static void pac_signer(uint64_t out) {
  *(volatile uint64_t *)out = pac_sign(0x0000000001234560ull, 7);
  sys(CROI_SYS_THREAD_EXIT, 0, 0, 0, 0, 0);
}

static int64_t pointer_auth(const startup_t *s) {
#if defined(__aarch64__)
  const uint64_t value = 0x0000000001234560ull, modifier = 7;
  uint64_t mine = pac_sign(value, modifier);
  uint64_t kernel = (uint64_t)sys6(CROI_SYS_TEST, 11, value, modifier, 0, 0, 0);
  if (kernel == value) return 0;  // PAC off (croi.pac=off, or not implemented)
  CHECK(676, mine != value && mine != kernel);
  // K14s: a key per process: another thread of ours signs alike, a child
  // process differently (its exit code is its signature).
  volatile uint64_t theirs = 0;
  uint32_t thread = start_thread(s, pac_signer, (uint64_t)&theirs);
  uint32_t child = spawn_child(s, s->job, 11);
  CHECK(684, (wait_for(thread, CROI_SIGNAL_TASK_TERMINATED, 3000000000ull) & CROI_SIGNAL_TASK_TERMINATED));
  CHECK(685, theirs == mine);
  CHECK(683, (wait_terminated(child) & CROI_SIGNAL_TASK_TERMINATED) &&
                 (uint64_t)return_code(child) != mine && (uint64_t)return_code(child) != value &&
                 (uint64_t)return_code(child) != kernel);
  croi_handle_close(thread);
  croi_handle_close(child);
#else
  (void)s;
#endif
  return 0;
}

// K14r: guarded user pages (BTI). Two routines in a page: one starting
// with a NOP (no landing pad), one with BTI C. Through a guarded mapping an
// indirect call reaches only the second; through a plain one, either.
__attribute__((noinline)) static uint64_t bti_call(uint64_t routine) {
  return ((uint64_t (*)(void))routine)();  // blr
}

static void bti_stray(uint64_t routine) {
  bti_call(routine);
  sys(CROI_SYS_THREAD_EXIT, 0, 0, 0, 0, 0);
}

static int64_t guarded_pages(const startup_t *s) {
#if defined(__aarch64__)
  if (sys6(CROI_SYS_TEST, 12, 0, 0, 0, 0, 0) != 1) return 0;  // no BTI (croi.bti=off, or none)
  const uint32_t code[8] = {0xd503201f, 0xd2800020, 0xd65f03c0, 0xd503201f,   // nop; mov x0, #1; ret
                            0xd503245f, 0xd2800040, 0xd65f03c0, 0xd503201f};  // bti c; mov x0, #2; ret
  uint32_t vmo = 0;
  uint64_t guarded = 0, plain = 0;
  const uint32_t rx = CROI_VM_PERM_READ | CROI_VM_PERM_EXECUTE;
  uint32_t raw = 0;
  CHECK(677, sys(CROI_SYS_VMO_CREATE, PAGE, 0, (uint64_t)&raw, 0, 0) == 0 &&
                 vmo_set(raw, code, 0, sizeof code) == 0 &&
                 sys6(CROI_SYS_VMO_OP_RANGE, raw, CROI_VMO_OP_CACHE_SYNC, 0, sizeof code, 0, 0) == 0 &&
                 sys(CROI_SYS_VMO_REPLACE_AS_EXECUTABLE, raw, s->resource, (uint64_t)&vmo, 0, 0) == 0 &&
                 croi_vmar_map(s->vmar, rx | CROI_VM_PERM_GUARDED, 0, vmo, 0, PAGE,
                      &guarded) == 0 &&
                 croi_vmar_map(s->vmar, rx, 0, vmo, 0, PAGE, &plain) == 0 &&
                 bti_call(guarded + 16) == 2 && bti_call(plain) == 1 && bti_call(plain + 16) == 2);
  // The stray call into the guarded copy: the thread's exception, ended.
  uint32_t channel = exception_channel(s->process), exception = 0;
  croi_exception_info_t info = {};
  uint32_t thread = start_thread(s, bti_stray, guarded);
  uint32_t exit = CROI_EXCEPTION_STATE_THREAD_EXIT;
  CHECK(678, next_exception(channel, &info, &exception) && info.type == CROI_EXCP_GENERAL &&
                 sys(CROI_SYS_OBJECT_SET_PROPERTY, exception, CROI_PROP_EXCEPTION_STATE, (uint64_t)&exit, 4, 0) == 0 &&
                 croi_handle_close(exception) == 0 &&
                 (wait_for(thread, CROI_SIGNAL_TASK_TERMINATED, 3000000000ull) & CROI_SIGNAL_TASK_TERMINATED));
  uint32_t handles[] = {thread, channel, vmo};
  for (int i = 0; i < 3; i++) croi_handle_close(handles[i]);
  croi_vmar_unmap(s->vmar, guarded, PAGE);
  croi_vmar_unmap(s->vmar, plain, PAGE);
#endif
  return 0;
}

// K11b: the kernel's CPRNG.
static int64_t cprng_checks(void) {
  uint8_t a[256], b[256];
  for (int i = 0; i < 256; i++) a[i] = b[i] = 0;
  if (sys(CROI_SYS_CPRNG_DRAW, (uint64_t)a, 256, 0, 0, 0) != 0 ||
      sys(CROI_SYS_CPRNG_DRAW, (uint64_t)b, 32, 0, 0, 0) != 0)
    return 430;
  int same = 0, zero = 0;
  for (int i = 0; i < 32; i++) {
    same += a[i] == b[i];
    zero += a[i] == 0;
  }
  if (same > 8 || zero > 8) return 431;  // two draws alike, or mostly zero
  if (sys(CROI_SYS_CPRNG_DRAW, (uint64_t)a, 257, 0, 0, 0) != ERR_INVALID_ARGS ||
      sys(CROI_SYS_CPRNG_DRAW, 0x10, 16, 0, 0, 0) != ERR_INVALID_ARGS ||
      sys(CROI_SYS_CPRNG_ADD_ENTROPY, (uint64_t)b, 64, 0, 0, 0) != 0 ||
      sys(CROI_SYS_CPRNG_ADD_ENTROPY, (uint64_t)b, 257, 0, 0, 0) != ERR_INVALID_ARGS ||
      sys(CROI_SYS_CPRNG_DRAW, (uint64_t)a, 0, 0, 0, 0) != 0)
    return 432;
  return 0;
}

static int64_t extensions(const startup_t *s, uint64_t vdso_base) {
  // A thread's trace id: task << 12 | index, distinct per thread.
  // They spin until told to stop (5 s at most): on a slow emulator a fixed
  // 20 ms ran out before the deadline profile below could overrun.
  spinner_t one = {.until = now_ns() + 5000000000ull}, two = {.until = now_ns() + 5000000000ull};
  uint32_t a = start_thread(s, spinner, (uint64_t)&one), b = start_thread(s, spinner, (uint64_t)&two);
  croi_info_thread_trace_t ta, tb;
  CHECK(390, info(a, CROI_INFO_THREAD_TRACE, &ta, sizeof ta) == 0 && info(b, CROI_INFO_THREAD_TRACE, &tb, sizeof tb) == 0 &&
                 ta.trace_id != tb.trace_id && (ta.trace_id >> 12) == (tb.trace_id >> 12) && (ta.trace_id & 0xFFF) != 0 &&
                 info(s->process, CROI_INFO_THREAD_TRACE, &ta, sizeof ta) == ERR_WRONG_TYPE);
  // Overruns to a port: a deadline thread spinning past its budget.
  uint32_t port = 0, deadline = 0, refusal = 0;
  croi_profile_info_t profile;
  zero_bytes(&profile, sizeof profile);
  profile.flags = CROI_PROFILE_INFO_FLAG_DEADLINE;
  profile.deadline_params.capacity = 1000000;
  profile.deadline_params.relative_deadline = 5000000;
  profile.deadline_params.period = 5000000;
  CHECK(391, sys(CROI_SYS_PORT_CREATE, 0, (uint64_t)&port, 0, 0, 0) == 0 &&
                 bind1(port, a, CROI_BIND_OVERRUN | CROI_BIND_PERSISTENT, 7, 0) == ERR_BAD_STATE &&  // no profile yet
                 sys(CROI_SYS_PROFILE_CREATE, s->resource, 0, (uint64_t)&profile, (uint64_t)&deadline, 0) == 0 &&
                 sys(CROI_SYS_OBJECT_SET_PROFILE, a, deadline, 0, (uint64_t)&refusal, 0) == 0 &&
                 bind1(port, a, CROI_BIND_OVERRUN | CROI_BIND_PERSISTENT, 7, 0) == 0);
  croi_port_packet_t p;
  CHECK(392, port_next(port, 100000000, &p) == 0 && p.type == CROI_PKT_TYPE_BUDGET_OVERRUN && p.key == 7 &&
                 p.payload[1] >= 1 && p.payload[2] >= 1);
  one.stop = two.stop = 1;
  join_checked(a);
  join_checked(b);
  // The debuglog's dumper catches up with what was written.
  uint32_t log = 0;
  croi_info_debuglog_t d;
  CHECK(393, sys(CROI_SYS_DEBUGLOG_CREATE, 0, 0, (uint64_t)&log, 0, 0) == 0 &&
                 sys(CROI_SYS_DEBUGLOG_WRITE, log, 0, (uint64_t)"k10d: paced", 11, 0) == 0 &&
                 info(log, CROI_INFO_DEBUGLOG, &d, sizeof d) == 0 && d.written >= 1 && d.printed <= d.written);
  uint64_t target = d.written, give_up = now_ns() + 2000000000;
  while (now_ns() < give_up && info(log, CROI_INFO_DEBUGLOG, &d, sizeof d) == 0 && d.printed < target) sleep_ns(1000000);
  CHECK(394, d.printed >= target);
  // CPU 3 reserved for a job: its process runs there only, nobody else does.
  uint32_t job = 0, other = 0, tracing = 0;
  CHECK(395, sys(CROI_SYS_JOB_CREATE, s->job, 0, (uint64_t)&job, 0, 0) == 0 &&
                 sys(CROI_SYS_JOB_CREATE, s->job, 0, (uint64_t)&other, 0, 0) == 0 &&
                 resource_create(s->resource, CROI_RSRC_KIND_SYSTEM, CROI_RSRC_SYSTEM_TRACING_BASE, 1, &tracing) == 0 &&
                 sys(CROI_SYS_JOB_SET_CPU_RESERVATION, job, tracing, 1u << 3, 0, 0) == ERR_OUT_OF_RANGE &&
                 sys(CROI_SYS_JOB_SET_CPU_RESERVATION, job, s->resource, 1u << 0 | 1u << 3, 0, 0) == ERR_INVALID_ARGS &&
                 sys(CROI_SYS_JOB_SET_CPU_RESERVATION, job, s->resource, 1u << 3, 0, 0) == 0 &&
                 sys(CROI_SYS_JOB_SET_CPU_RESERVATION, other, s->resource, 1u << 3, 0, 0) == ERR_ALREADY_BOUND);
  spinner_t loads[3];
  uint32_t workers[3];
  for (int i = 0; i < 3; i++) {
    loads[i].until = now_ns() + 30000000;
    loads[i].seen = 0;
    loads[i].stop = 0;
    workers[i] = start_thread(s, spinner, (uint64_t)&loads[i]);
  }
  uint32_t process = spawn_child(s, job, 9);
  CHECK(396, (wait_terminated(process) & CROI_SIGNAL_TASK_TERMINATED) && return_code(process) == 1 << 3);
  for (int i = 0; i < 3; i++) {
    join_checked(workers[i]);
    CHECK(397, loads[i].seen != 0 && !(loads[i].seen & 1 << 3));
  }
  // A job with children can't change it; its end releases the CPU.
  CHECK(398, sys(CROI_SYS_JOB_SET_CPU_RESERVATION, job, s->resource, 0, 0, 0) == ERR_BAD_STATE);
  croi_handle_close(process);
  croi_handle_close(job);
  int64_t taken = -1;
  for (uint64_t until = now_ns() + 2000000000; now_ns() < until; sleep_ns(1000000)) {
    taken = sys(CROI_SYS_JOB_SET_CPU_RESERVATION, other, s->resource, 1u << 3, 0, 0);
    if (taken != ERR_ALREADY_BOUND) break;
  }
  CHECK(399, taken == 0 && sys(CROI_SYS_JOB_SET_CPU_RESERVATION, other, s->resource, 0, 0, 0) == 0);
  // Killing a process whose threads wait in different ways (one spins)
  // ends it promptly (Todhchai's compositor kill, M4).
  for (int round = 0; round < 30; round++) {
    uint32_t victim = spawn_child(s, s->job, 10);
    sleep_until(now_ns() + 2000000 + (uint64_t)round * 100000);
    uint64_t killed = now_ns();
    CHECK(404, sys(CROI_SYS_TASK_KILL, victim, 0, 0, 0, 0) == 0);
    uint64_t now = now_ns();
    CHECK(405, wait_for(victim, CROI_SIGNAL_TASK_TERMINATED, killed + 500000000ull > now ? killed + 500000000ull - now : 0) &
                   CROI_SIGNAL_TASK_TERMINATED);
    croi_handle_close(victim);
  }

  int64_t children = vmo_children(s);
  if (children != 0) return children;
  int64_t slices = vmo_slices(s);
  if (slices != 0) return slices;
  int64_t kinds = child_kinds(s);
  if (kinds != 0) return kinds;
  int64_t unbound = unbounded(s);
  if (unbound != 0) return unbound;
  int64_t zeroed = zero_intervals(s);
  if (zeroed != 0) return zeroed;
  int64_t ceilings = mapping_ceilings(s, vdso_base);
  if (ceilings != 0) return ceilings;
  int64_t fixes = review_fixes(s);
  if (fixes != 0) return fixes;
  int64_t medium = review_medium(s);
  if (medium != 0) return medium;
  int64_t entry = review_entry(s);
  if (entry != 0) return entry;
  int64_t low = review_low(s);
  if (low != 0) return low;
  int64_t pagerReview = review_pager(s);
  if (pagerReview != 0) return pagerReview;
  int64_t open = review_open(s);
  if (open != 0) return open;
  int64_t child_by_koid = get_child(s);
  if (child_by_koid != 0) return child_by_koid;
  int64_t accounts = memory_accounts(s);
  if (accounts != 0) return accounts;
  int64_t views = jit_views(s);
  if (views != 0) return views;
  int64_t signedPointers = pointer_auth(s);
  if (signedPointers != 0) return signedPointers;
  int64_t guardedCode = guarded_pages(s);
  if (guardedCode != 0) return guardedCode;
  int64_t pg = pager(s);
  if (pg != 0) return pg;
  int64_t topics = info_topics(s);
  if (topics != 0) return topics;
  int64_t dbg = debugging(s);
  if (dbg != 0) return dbg;
  int64_t attached = debugger(s);
  if (attached != 0) return attached;
  int64_t stepped = stepping(s);
  if (stepped != 0) return stepped;
  int64_t resized = resizing(s);
  if (resized != 0) return resized;
  int64_t smcs = smc(s);
  if (smcs != 0) return smcs;
  int64_t frozen = postmortem(s);
  if (frozen != 0) return frozen;
  int64_t futexes = futex_deadlines(s);
  if (futexes != 0) return futexes;
  int64_t loaning = page_loaning(s);
  if (loaning != 0) return loaning;
  int64_t borrowing = page_borrowing(s);
  if (borrowing != 0) return borrowing;
  int64_t reclaimed = reclaim(s);
  if (reclaimed != 0) return reclaimed;
  int64_t random = cprng_checks();
  if (random != 0) return random;

  // system_powerctl's refusals (K10e; the real thing ends the boot, under
  // userboot.shutdown=): the resource, then the command, then its argument.
  uint32_t power = 0;
  CHECK(400, resource_create(s->resource, CROI_RSRC_KIND_SYSTEM, CROI_RSRC_SYSTEM_POWER_BASE, 1, &power) == 0 &&
                 sys(CROI_SYS_SYSTEM_POWERCTL, tracing, CROI_SYSTEM_POWERCTL_REBOOT, 0, 0, 0) == ERR_OUT_OF_RANGE &&
                 sys(CROI_SYS_SYSTEM_POWERCTL, power, 0, 0, 0, 0) == ERR_INVALID_ARGS &&
                 sys(CROI_SYS_SYSTEM_POWERCTL, s->resource, 10, 0, 0, 0) == ERR_INVALID_ARGS &&
                 sys(CROI_SYS_SYSTEM_POWERCTL, power, CROI_SYSTEM_POWERCTL_ENABLE_ALL_CPUS, 0, 0, 0) == ERR_NOT_SUPPORTED &&
                 sys(CROI_SYS_SYSTEM_POWERCTL, power, CROI_SYSTEM_POWERCTL_REBOOT_BOOTLOADER, 0, 0, 0) ==
                     ERR_NOT_SUPPORTED);
  croi_system_powerctl_arg_t s_state;
  zero_bytes(&s_state, sizeof s_state);
  s_state.acpi_transition_s_state.target_s_state = 3;
#if defined(__x86_64__)
  // amd64 needs \_S5's values: SHUTDOWN alone can't, suspend isn't there.
  CHECK(401, sys(CROI_SYS_SYSTEM_POWERCTL, power, CROI_SYSTEM_POWERCTL_SHUTDOWN, 0, 0, 0) == ERR_NOT_SUPPORTED &&
                 sys(CROI_SYS_SYSTEM_POWERCTL, power, CROI_SYSTEM_POWERCTL_ACPI_TRANSITION_S_STATE, 0x10, 0, 0) ==
                     ERR_INVALID_ARGS &&
                 sys(CROI_SYS_SYSTEM_POWERCTL, power, CROI_SYSTEM_POWERCTL_ACPI_TRANSITION_S_STATE,
                     (uint64_t)&s_state, 0, 0) == ERR_NOT_SUPPORTED);
  s_state.acpi_transition_s_state.target_s_state = 5;
  s_state.acpi_transition_s_state.sleep_type_b = 8;
  CHECK(402, sys(CROI_SYS_SYSTEM_POWERCTL, power, CROI_SYSTEM_POWERCTL_ACPI_TRANSITION_S_STATE,
                 (uint64_t)&s_state, 0, 0) == ERR_INVALID_ARGS);
  s_state.acpi_transition_s_state.target_s_state = 6;
  s_state.acpi_transition_s_state.sleep_type_b = 0;
  CHECK(403, sys(CROI_SYS_SYSTEM_POWERCTL, power, CROI_SYSTEM_POWERCTL_ACPI_TRANSITION_S_STATE,
                 (uint64_t)&s_state, 0, 0) == ERR_INVALID_ARGS);
#else
  CHECK(401, sys(CROI_SYS_SYSTEM_POWERCTL, power, CROI_SYSTEM_POWERCTL_ACPI_TRANSITION_S_STATE,
                 (uint64_t)&s_state, 0, 0) == ERR_NOT_SUPPORTED);
#endif
  uint32_t handles[] = {port, deadline, log, other, tracing, power};
  for (int i = 0; i < 6; i++) croi_handle_close(handles[i]);
  return 0x600D;
}

// Mode 4: something to sample. Three frames deep, spin until the kernel
// sets the word at `stop`, with a null syscall every 64 iterations (so
// some samples land in the kernel and must continue into these frames).
// Not a clock: the vDSO is outside the program, so a sample in it would
// count as foreign.
__attribute__((noinline)) static uint64_t spin3(uint64_t stop) {
  uint64_t n = 0;
  for (;;) {
    for (int i = 0; i < 64; i++) __asm__ volatile("" ::: "memory");
    n++;
    sys(CROI_SYS_NULL, 0, 0, 0, 0, 0);
    if (*(volatile const uint64_t *)stop != 0) return n;
  }
}
__attribute__((noinline)) static uint64_t spin2(uint64_t stop) { return spin3(stop) + 1; }
__attribute__((noinline)) static uint64_t spin1(uint64_t stop) { return spin2(stop) + 1; }

// Entered straight from the kernel with a 16-byte aligned stack. On amd64
// a C function expects to have been called (8 off), so _start is a stub
// that calls test_main, as a crt0 would.
#if defined(__x86_64__)
__asm__(".section .text.start, \"ax\"\n"
        ".globl _start\n"
        "_start:\n"
        "  xor %ebp, %ebp\n"
        "  call test_main\n"
        "  ud2\n"
        ".text\n");
[[noreturn]] __attribute__((used)) void test_main(uint64_t mode, uint64_t handle, uint64_t vdso_base) {
#else
__attribute__((section(".text.start"))) [[noreturn]] void _start(uint64_t mode, uint64_t handle, uint64_t vdso_base) {
#endif
  exit_with(mode == 1   ? marks((uint32_t)handle)
            : mode == 2 ? vdso(handle)
            : mode == 3 ? registers(handle & 0xFFFF, handle >> 16 & 1, vdso_base)
            : mode == 4 ? (spin1(handle) > 2 ? 0x600D : 1)
            : mode == 5 ? pmu()
            : mode == 6 ? processes((const startup_t *)handle)
            : mode == 7 ? ipc((const startup_t *)handle)
            : mode == 9 ? exceptions((const startup_t *)handle)
            : mode == 12 ? dma((const startup_t *)handle)
            : mode == 13 ? memory_stats((const startup_t *)handle)
            : mode == 17 ? extensions((const startup_t *)handle, vdso_base)
#if defined(__x86_64__) || defined(__aarch64__) || defined(__riscv)
            : mode == 18 ? iommu_test((const startup_t *)handle)
#endif
            : mode >= 0x400 ? child((uint32_t)mode, handle, vdso_base)
                        : objects());
}
