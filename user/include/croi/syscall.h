// croi system calls, as user code makes them (K6b; the vDSO wraps them in
// K6c). Numbers are croi's own; status codes, rights, signals and packets
// follow Zircon's values. Arguments in the ABI's first six integer
// argument registers (amd64: rdi rsi rdx r10 r8 r9), number in rax / x16 /
// a7, result (a status, or a value) in rax / x0 / a0.

#pragma once

#include <stdint.h>

enum : uint64_t {
  CROI_SYS_NULL = 0,
  CROI_SYS_THREAD_EXIT = 2,        // (int64_t code): the calling thread
  CROI_SYS_HANDLE_CLOSE = 10,      // (const uint32_t *handles, count): 0 skipped (D33)
  CROI_SYS_HANDLE_DUPLICATE = 11,  // (croi_handle_duplicate_item_t *items, count): ipc.h (D39)
  CROI_SYS_OBJECT_BIND = 22,       // (port, croi_bind_item_t *items, count): port.h
  CROI_SYS_PORT_CREATE = 31,       // (options, uint32_t *out)
  CROI_SYS_PORT_QUEUE = 32,        // (port, const croi_port_packet_t *packets, count): port.h (D40)
  CROI_SYS_PORT_WAIT = 33,         // (port, deadline, croi_port_packet_t *packets, count, leeway) (D40)
  CROI_SYS_PORT_CANCEL = 34,       // (port, source handle or 0 for every source, key): NOT_FOUND if none
  CROI_SYS_VMO_CREATE = 40,        // (size, options, uint32_t *out)
  // VMOs for drivers (K9a): Zircon's calls, values in vmo.h.
  CROI_SYS_VMO_OP_RANGE = 45,      // (vmo, op, offset, size, buffer, buffer_size)
  CROI_SYS_VMO_SET_CACHE_POLICY = 46,  // (vmo, policy)
  CROI_SYS_VMO_CREATE_PHYSICAL = 47,   // (MMIO resource, paddr, size, uint32_t *out)
  CROI_SYS_VMO_REPLACE_AS_EXECUTABLE = 49,  // (vmo, vmex resource, uint32_t *out), K13b: consumes vmo
  CROI_SYS_VMO_CREATE_CHILD = 48,      // (vmo, options, offset, size, uint32_t *out), K11a
  CROI_SYS_TRACE_CONFIGURE = 50,   // (resource, op, a, b, c, sample_hz)
  CROI_SYS_PMU_CONFIGURE = 51,     // (resource, op, a, b)
  // Jobs, processes, threads (K7a). Zircon's calls; vmar_allocate and
  // vmar_map_view pack the VMAR handle and options into the first argument
  // (handle | options << 32).
  CROI_SYS_JOB_CREATE = 60,        // (parent, options, out)
  CROI_SYS_PROCESS_CREATE = 61,    // (job, name, name_len, options, out_process, out_vmar)
  CROI_SYS_PROCESS_START = 62,     // (process, thread, entry, stack, arg1 handle, arg2)
  CROI_SYS_PROCESS_EXIT = 63,      // (code)
  CROI_SYS_THREAD_CREATE = 64,     // (process, name, name_len, options, out)
  CROI_SYS_THREAD_START = 65,      // (thread, entry, stack, arg1, arg2)
  CROI_SYS_TASK_KILL = 67,         // (task)
  CROI_SYS_VMAR_ALLOCATE = 70,     // (parent | options << 32, offset, size, out_child, out_addr)
  CROI_SYS_VMAR_MAP = 71,          // (vmar, croi_vmar_map_item_t *items, count): task.h (D42)
  CROI_SYS_VMAR_UNMAP = 72,        // (vmar, croi_vmar_range_t *ranges, count): task.h (D42)
  CROI_SYS_VMAR_PROTECT = 73,      // (vmar, croi_vmar_range_t *ranges, count): task.h (D42)
  CROI_SYS_VMAR_DESTROY = 74,      // (vmar)
  CROI_SYS_VMAR_UNMAP_HANDLE_CLOSE_THREAD_EXIT = 75,  // (vmar, addr, len, close_handle): no return on success
  CROI_SYS_VMAR_OP_RANGE = 76,     // (vmar, op, addr, len, buffer 0, buffer_size 0), K13e
  CROI_SYS_OBJECT_GET_CHILD = 78,  // (job or process, koid, rights, uint32_t *out): Zircon's, K15d
  // Channels (K7b): Zircon's, except channel_read packs its
  // capacities (bytes | handles << 32) and writes both actuals (two
  // uint32_t) through one pointer.
  CROI_SYS_CHANNEL_CREATE = 80,    // (options, out0, out1)
  CROI_SYS_CHANNEL_WRITE = 81,     // (croi_channel_write_item_t *items, count): ipc.h (D41)
  CROI_SYS_CHANNEL_READ = 82,      // (croi_channel_read_item_t *items, count): ipc.h (D41)
  CROI_SYS_CHANNEL_CALL = 83,      // (channel, options, deadline, croi_channel_call_args_t *, actual_bytes, actual_handles)
  CROI_SYS_OBJECT_GET_INFO = 86,   // (handle, topic, buffer, buffer_size)
  CROI_SYS_TEST = 6,               // (op, ...) test boots only; CROI_TEST_REPORT (D35)
  // Futexes (K7c): Zircon's.
  CROI_SYS_FUTEX_WAIT = 90,        // (uint32_t *value, current, new_owner thread handle, deadline)
  CROI_SYS_FUTEX_WAKE = 91,        // (uint32_t *value, count)
  // Exceptions and job policy (K7d): Zircon's.
  CROI_SYS_TASK_CREATE_EXCEPTION_CHANNEL = 100,  // (task, options, out)
  CROI_SYS_EXCEPTION_GET_THREAD = 101,   // (exception, out)
  CROI_SYS_EXCEPTION_GET_PROCESS = 102,  // (exception, out)
  CROI_SYS_OBJECT_GET_PROPERTY = 103,    // (handle, property, value, size)
  CROI_SYS_OBJECT_SET_PROPERTY = 104,    // (handle, property, value, size)
  CROI_SYS_THREAD_READ_STATE = 105,      // (thread, kind, buffer, size): while in an exception
  CROI_SYS_THREAD_WRITE_STATE = 106,     // (thread, kind, buffer, size)
  CROI_SYS_JOB_SET_POLICY = 107,         // (job, options, topic 0, croi_policy_basic_t *, count)
  CROI_SYS_JOB_SET_CPU_RESERVATION = 108, // (job, CPU resource, cpu_mask): task.h

  CROI_SYS_DEBUGLOG_CREATE = 110,  // (0, options 0, out): write only (D38)
  CROI_SYS_DEBUGLOG_WRITE = 111,   // (log, options: CROI_LOG_LOCAL, text, length <= 216)
  CROI_SYS_PROFILE_CREATE = 120,     // (resource, options 0, const croi_profile_info_t *, out)
  CROI_SYS_OBJECT_SET_PROFILE = 121, // (thread | interrupt | counter, profile, options,
                                     //  uint32_t *refusal or 0)
  // Resources and IO ports (K9a): Zircon's calls, values in resource.h.
  CROI_SYS_RESOURCE_CREATE = 130,  // (parent | options << 32, base, size, name, name_size, uint32_t *out)
  CROI_SYS_IOPORTS_REQUEST = 131,  // (IOPORT resource, io_addr, len): amd64
  CROI_SYS_IOPORTS_RELEASE = 132,  // (IOPORT resource, io_addr, len): amd64

  // Interrupts (K9c): Zircon's calls, values in interrupt.h.
  CROI_SYS_INTERRUPT_CREATE = 140,   // (IRQ resource, number, options, uint32_t *out)
  CROI_SYS_INTERRUPT_ACK = 142,      // (croi_interrupt_ack_item_t *items, count): interrupt.h (D40)
  CROI_SYS_INTERRUPT_SET_AFFINITY = 146,  // (interrupt, uint64_t cpu mask): croi's
  CROI_SYS_MSI_ALLOCATE = 147,       // (MSI resource or frame, count, uint32_t *out[, desc, desc_size]):
                                     // count 0 makes an MSI frame from a croi_msi_frame_desc_t (D156)
  CROI_SYS_MSI_CREATE = 148,         // (allocation, options, id, vmo, vmo_offset, uint32_t *out)

  // DMA (K9e): Zircon's calls, values in dma.h.
  CROI_SYS_IOMMU_CREATE = 150,          // (IOMMU resource, type, desc, desc_size, uint32_t *out)
  CROI_SYS_BTI_CREATE = 151,            // (iommu, options 0, bti_id, uint32_t *out)
  CROI_SYS_BTI_PIN = 152,               // (bti | options << 32, vmo | addrs_count << 32, offset, size,
                                        //  uint64_t *addrs, uint32_t *pmt)
  CROI_SYS_BTI_RELEASE_QUARANTINE = 153,  // (bti)
  CROI_SYS_PMT_UNPIN = 154,             // (pmt): the handle is consumed
  CROI_SYS_VMO_CREATE_CONTIGUOUS = 155, // (bti, size, alignment_log2, uint32_t *out)
  CROI_SYS_BTI_SET_PROPERTIES = 156,    // (bti, const croi_bti_properties_t *): croi's, narrowing only

  // Counters (K10a): Zircon's calls; waits at a value are object_bind
  // VALUE bindings (counter.h, port.h).
  CROI_SYS_COUNTER_CREATE = 160,        // (options 0, uint32_t *out)
  CROI_SYS_COUNTER_ADD = 161,           // (croi_counter_add_item_t *items, count): counter.h (D40)
  CROI_SYS_COUNTER_READ = 162,          // (counter, int64_t *value)

  // The user pager (K13d; Zircon's), and the small calls that followed it.
  CROI_SYS_PAGER_CREATE = 202,          // (options, out), K13d
  CROI_SYS_PAGER_CREATE_VMO = 203,      // (pager, options, port, key, size, out)
  CROI_SYS_PAGER_DETACH_VMO = 204,      // (pager, vmo)
  CROI_SYS_PAGER_SUPPLY_PAGES = 205,    // (pager, vmo, offset, length, aux_vmo, aux_offset)
  CROI_SYS_PAGER_OP_RANGE = 206,        // (pager, op, vmo, offset, length, data)
  CROI_SYS_PAGER_QUERY_DIRTY_RANGES = 207,  // (pager | vmo << 32, offset, length, buffer, buffer_size, size_t out[2]: actual, avail)
  CROI_SYS_PAGER_QUERY_VMO_STATS = 208, // (pager, vmo, options, buffer, buffer_size)
  CROI_SYS_PROCESS_READ_MEMORY = 230,   // (process, vaddr, buffer, size, size_t *actual), K13g
  CROI_SYS_PROCESS_WRITE_MEMORY = 231,  // (process, vaddr, buffer, size, size_t *actual): croi.debug_syscalls
  CROI_SYS_TASK_SUSPEND = 232,          // (thread or process, uint32_t *token)
  CROI_SYS_VMO_SET_SIZE = 233,          // (vmo, size): K13h, a resizable VMO
  CROI_SYS_SMC_CALL = 234,              // (SMC resource, const croi_smc_parameters_t *, croi_smc_result_t *): arm64
  CROI_SYS_ACCOUNT_CREATE = 240,        // (resource, limit, warning | critical << 32, out): account.h
  CROI_SYS_ACCOUNT_SET_LIMIT = 241,     // (account, limit)
  CROI_SYS_PROCESS_SET_ACCOUNT = 243,   // (process, account)
  CROI_SYS_CPU_SET_INFO = 245,          // (resource, topic, items, count, cpu): power.h, D216
  CROI_SYS_VMAR_MAP_VIEW = 244,         // (vmar | perms << 32, vmar_offset, vmo, vmo_offset, len): task.h, K15b
  CROI_SYS_SYSTEM_POWERCTL = 180,       // (power resource, cmd, const croi_system_powerctl_arg_t *)
  CROI_SYS_SUPPLY_CREATE = 246,         // (MMIO resource, uint32_t *out): supply.h, D169
  CROI_SYS_SUPPLY_BIND = 247,           // (supply, physical VMO, interrupt or BTI)
  CROI_SYS_SUPPLY_END = 248,            // (supply, deadline)

  // The kernel's CPRNG (K11b; Zircon's): at most CROI_CPRNG_MAX_LEN bytes.
  CROI_SYS_CPRNG_DRAW = 181,            // (void *buffer, length)
  CROI_SYS_CPRNG_ADD_ENTROPY = 182,     // (const void *buffer, length)
  CROI_CPRNG_MAX_LEN = 256,
};

// CROI_SYS_TEST's ops are numbers the self-tests share with the kernel's
// TestHooks; REPORT hands the kernel's side a value (test_report until D35).
enum : uint64_t {
  CROI_TEST_REPORT = 14,  // (value)
};

// A new process's first thread starts with arg1 (a handle in the process)
// in the first argument register, arg2 in the second and the vDSO's base
// in the third.

#include "object.h"  // statuses, rights, object types
#include "task.h"  // vmar options, task return codes, signals, info topics
#include "ipc.h"   // channel signals and limits, call args, handle info, flow ids
#include "log.h"   // debuglog records, flags, severities
#include "profile.h"  // profile info, admission refusals
#include "resource.h" // resource kinds, flags, system bases, croi_info_resource_t
#include "vmo.h"      // vmo_op_range ops, cache policies, cache_flush options
#include "zbi.h"      // boot data items (CROI_PA_VMO_BOOTDATA)
#include "interrupt.h" // interrupt options, port binding, packet type
#include "dma.h"      // IOMMU types, bti_pin options, BTI info and properties
#include "counter.h"  // counter signals, value waits
#include "power.h"    // system_powerctl commands, croi_system_powerctl_arg_t
#include "account.h"  // memory accounts (K15a)
#include "port.h"     // object_bind, packet types, port_wait's leeway
#include "supply.h"   // supply leases: signals (D169)

enum : uint64_t {  // CROI_SYS_TRACE_CONFIGURE ops
  CROI_TRACE_OP_START = 0,   // a: categories, b: pages per CPU, c: mode;
                             // sample_hz: the tick sampler's rate (0: 1 kHz)
  CROI_TRACE_OP_STOP = 1,
  CROI_TRACE_OP_REWIND = 2,
  CROI_TRACE_OP_MARK = 3,    // a, b: 16 bytes of the caller's
  CROI_TRACE_OP_RINGS = 4,   // a: uint32_t handles[], b: capacity (>= CPUs); returns the
                             // count: each CPU's ring (croi_trace_ring_t), read/map only
};

enum : uint64_t {  // CROI_SYS_PMU_CONFIGURE ops (events: pmu.h)
  CROI_PMU_OP_INFO = 0,          // a: croi_pmu_info_t out (no resource needed)
  CROI_PMU_OP_SAMPLE_START = 1,  // a: event, b: period (tracing resource)
  CROI_PMU_OP_SAMPLE_STOP = 2,   // (tracing resource)
  CROI_PMU_OP_THREAD_START = 3,  // a: count (1-4), b: uint32_t events[count];
                                 // the calling thread, from zero
  CROI_PMU_OP_THREAD_READ = 4,   // a: uint64_t[4] out
  CROI_PMU_OP_THREAD_STOP = 5,
};

static inline int64_t croi_syscall(uint64_t number, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3,
                                   uint64_t a4) {
#if defined(__x86_64__)
  register uint64_t r10 __asm__("r10") = a3;
  register uint64_t r8 __asm__("r8") = a4;
  int64_t result;
  __asm__ volatile("syscall"
                   : "=a"(result)
                   : "a"(number), "D"(a0), "S"(a1), "d"(a2), "r"(r10), "r"(r8)
                   : "rcx", "r11", "memory");
  return result;
#elif defined(__aarch64__)
  register uint64_t x16 __asm__("x16") = number;
  register uint64_t x0 __asm__("x0") = a0;
  register uint64_t x1 __asm__("x1") = a1;
  register uint64_t x2 __asm__("x2") = a2;
  register uint64_t x3 __asm__("x3") = a3;
  register uint64_t x4 __asm__("x4") = a4;
  __asm__ volatile("svc #0" : "+r"(x0) : "r"(x16), "r"(x1), "r"(x2), "r"(x3), "r"(x4) : "memory");
  return (int64_t)x0;
#elif defined(__riscv)
  register uint64_t a7 __asm__("a7") = number;
  register uint64_t r0 __asm__("a0") = a0;
  register uint64_t r1 __asm__("a1") = a1;
  register uint64_t r2 __asm__("a2") = a2;
  register uint64_t r3 __asm__("a3") = a3;
  register uint64_t r4 __asm__("a4") = a4;
  __asm__ volatile("ecall" : "+r"(r0) : "r"(a7), "r"(r1), "r"(r2), "r"(r3), "r"(r4) : "memory");
  return (int64_t)r0;
#endif
}

// Six arguments (the sixth in r9 / x5 / a5).
static inline int64_t croi_syscall6(uint64_t number, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3,
                                    uint64_t a4, uint64_t a5) {
#if defined(__x86_64__)
  register uint64_t r10 __asm__("r10") = a3;
  register uint64_t r8 __asm__("r8") = a4;
  register uint64_t r9 __asm__("r9") = a5;
  int64_t result;
  __asm__ volatile("syscall"
                   : "=a"(result)
                   : "a"(number), "D"(a0), "S"(a1), "d"(a2), "r"(r10), "r"(r8), "r"(r9)
                   : "rcx", "r11", "memory");
  return result;
#elif defined(__aarch64__)
  register uint64_t x16 __asm__("x16") = number;
  register uint64_t x0 __asm__("x0") = a0;
  register uint64_t x1 __asm__("x1") = a1;
  register uint64_t x2 __asm__("x2") = a2;
  register uint64_t x3 __asm__("x3") = a3;
  register uint64_t x4 __asm__("x4") = a4;
  register uint64_t x5 __asm__("x5") = a5;
  __asm__ volatile("svc #0" : "+r"(x0) : "r"(x16), "r"(x1), "r"(x2), "r"(x3), "r"(x4), "r"(x5) : "memory");
  return (int64_t)x0;
#elif defined(__riscv)
  register uint64_t a7 __asm__("a7") = number;
  register uint64_t r0 __asm__("a0") = a0;
  register uint64_t r1 __asm__("a1") = a1;
  register uint64_t r2 __asm__("a2") = a2;
  register uint64_t r3 __asm__("a3") = a3;
  register uint64_t r4 __asm__("a4") = a4;
  register uint64_t r5 __asm__("a5") = a5;
  __asm__ volatile("ecall" : "+r"(r0) : "r"(a7), "r"(r1), "r"(r2), "r"(r3), "r"(r4), "r"(r5) : "memory");
  return (int64_t)r0;
#endif
}

// Closes one handle: handle_close takes an array (D33).
static inline int64_t croi_handle_close(uint32_t handle) {
  return croi_syscall(CROI_SYS_HANDLE_CLOSE, (uint64_t)&handle, 1, 0, 0, 0);
}

// Duplicates one handle, or replaces it with CONSUME: handle_duplicate
// takes an array (D39). 0, the item's status, or the call's.
static inline int64_t croi_handle_duplicate(uint32_t handle, uint32_t rights, uint32_t *out, uint32_t options) {
  croi_handle_duplicate_item_t item = {handle, rights, options, 0, 0, 0};
  int64_t done = croi_syscall(CROI_SYS_HANDLE_DUPLICATE, (uint64_t)&item, 1, 0, 0, 0);
  if (done < 0) return done;
  if (done == 0) return item.status;
  *out = item.out;
  return 0;
}

// Maps one VMO range: vmar_map takes an array (D42). 0, the item's status,
// or the call's; the address in *addr (if not null) on success.
static inline int64_t croi_vmar_map(uint32_t vmar, uint32_t options, uint64_t vmar_offset, uint32_t vmo,
                                    uint64_t vmo_offset, uint64_t len, uint64_t *addr) {
  croi_vmar_map_item_t item = {vmo, options, vmar_offset, vmo_offset, len, 0, 1, 0};
  int64_t done = croi_syscall(CROI_SYS_VMAR_MAP, vmar, (uint64_t)&item, 1, 0, 0);
  if (done < 0) return done;
  if (item.status == 0 && addr) *addr = item.addr;
  return item.status;
}

// Unmaps one range: vmar_unmap takes an array (D42). 0, the range's
// status, or the call's.
static inline int64_t croi_vmar_unmap(uint32_t vmar, uint64_t addr, uint64_t len) {
  croi_vmar_range_t range = {addr, len, 0, 1};
  int64_t done = croi_syscall(CROI_SYS_VMAR_UNMAP, vmar, (uint64_t)&range, 1, 0, 0);
  return done < 0 ? done : range.status;
}

// Protects one range: vmar_protect takes an array (D42). 0, the range's
// status, or the call's.
static inline int64_t croi_vmar_protect(uint32_t vmar, uint32_t options, uint64_t addr, uint64_t len) {
  croi_vmar_range_t range = {addr, len, options, 1};
  int64_t done = croi_syscall(CROI_SYS_VMAR_PROTECT, vmar, (uint64_t)&range, 1, 0, 0);
  return done < 0 ? done : range.status;
}

// Writes one message: channel_write takes an array (D41). The handles are
// consumed either way. 0, the item's status, or the call's.
static inline int64_t croi_channel_write(uint32_t channel, uint32_t options, const void *bytes, uint32_t num_bytes,
                                         const uint32_t *handles, uint32_t num_handles) {
  croi_channel_write_item_t item = {channel, options, (uint64_t)bytes, (uint64_t)handles, num_bytes, num_handles, 1, 0};
  int64_t done = croi_syscall(CROI_SYS_CHANNEL_WRITE, (uint64_t)&item, 1, 0, 0, 0);
  return done < 0 ? done : item.status;
}

// Reads one message: channel_read takes an array (D41). The actual sizes
// (either pointer may be null) are set on success and BUFFER_TOO_SMALL.
// 0, the item's status, or the call's.
static inline int64_t croi_channel_read(uint32_t channel, uint32_t options, void *bytes, uint32_t *handles,
                                        uint32_t num_bytes, uint32_t num_handles, uint32_t *actual_bytes,
                                        uint32_t *actual_handles) {
  croi_channel_read_item_t item = {channel, options, (uint64_t)bytes, (uint64_t)handles, num_bytes, num_handles,
                                   0, 0, 1, 0};
  int64_t done = croi_syscall(CROI_SYS_CHANNEL_READ, (uint64_t)&item, 1, 0, 0, 0);
  if (done < 0) return done;
  if (actual_bytes) *actual_bytes = item.actual_bytes;
  if (actual_handles) *actual_handles = item.actual_handles;
  return item.status;
}

// Queues one packet: port_queue takes an array (D40). 0 or the status.
static inline int64_t croi_port_queue(uint32_t port, const croi_port_packet_t *packet) {
  int64_t queued = croi_syscall(CROI_SYS_PORT_QUEUE, port, (uint64_t)packet, 1, 0, 0);
  return queued < 0 ? queued : 0;
}

// Waits for one packet: port_wait takes up to a count (D40). 0 or the
// status (TIMED_OUT).
static inline int64_t croi_port_wait(uint32_t port, uint64_t deadline, croi_port_packet_t *packet, uint64_t leeway) {
  int64_t taken = croi_syscall(CROI_SYS_PORT_WAIT, port, deadline, (uint64_t)packet, 1, leeway);
  return taken < 0 ? taken : 0;
}

// Adds to one counter: counter_add takes an array (D40). 0, the item's
// status, or the call's.
static inline int64_t croi_counter_add(uint32_t counter, int64_t amount) {
  croi_counter_add_item_t item = {counter, 1, amount};
  int64_t done = croi_syscall(CROI_SYS_COUNTER_ADD, (uint64_t)&item, 1, 0, 0, 0);
  return done < 0 ? done : item.status;
}

// Acks one interrupt: interrupt_ack takes an array (D40). 0, the item's
// status, or the call's.
static inline int64_t croi_interrupt_ack(uint32_t interrupt) {
  croi_interrupt_ack_item_t item = {interrupt, 1};
  int64_t done = croi_syscall(CROI_SYS_INTERRUPT_ACK, (uint64_t)&item, 1, 0, 0, 0);
  return done < 0 ? done : item.status;
}

// A VMO's size, from its info topic (vmo_get_size until D36).
static inline int64_t croi_vmo_size(uint32_t vmo, uint64_t *size) {
  croi_info_vmo_t info;
  int64_t status = croi_syscall6(CROI_SYS_OBJECT_GET_INFO, vmo, CROI_INFO_VMO, (uint64_t)&info, sizeof info, 0, 0);
  if (status == 0) *size = info.size_bytes;
  return status;
}
