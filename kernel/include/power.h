// Power control (K10e): the ABI shared by the kernel and user space
// (user/include/croi/syscall.h includes it). Zircon's system_powerctl
// (zircon/syscalls/system.h): commands, and zx_system_powerctl_arg_t's
// layout, under the power system resource (CROI_RSRC_SYSTEM_POWER_BASE)
// or the root resource.
//
// SHUTDOWN and REBOOT stop every other CPU, wait (up to 100 ms) for the
// debuglog to reach the console, and turn the machine off or reset it;
// they return only on failure. arm64: PSCI SYSTEM_OFF / SYSTEM_RESET.
// rv64: SBI SRST (cold reboot). amd64 reboots through the FADT's reset
// register (then port 0xCF9, then the 8042); it shuts down only with
// ACPI_TRANSITION_S_STATE to S5, whose sleep-type values come from the
// DSDT's \_S5 object, which only user space's AML interpreter can read
// (SHUTDOWN is NOT_SUPPORTED there). Other S-states (suspend) and the CPU
// hotplug, power-limit and bootloader/recovery commands are NOT_SUPPORTED.
#pragma once
#include <stdint.h>

enum : uint32_t {
  CROI_SYSTEM_POWERCTL_ENABLE_ALL_CPUS = 1,
  CROI_SYSTEM_POWERCTL_DISABLE_ALL_CPUS_BUT_PRIMARY = 2,
  CROI_SYSTEM_POWERCTL_ACPI_TRANSITION_S_STATE = 3,  // amd64; arg.acpi_transition_s_state
  CROI_SYSTEM_POWERCTL_X86_SET_PKG_PL1 = 4,
  CROI_SYSTEM_POWERCTL_REBOOT = 5,
  CROI_SYSTEM_POWERCTL_REBOOT_BOOTLOADER = 6,
  CROI_SYSTEM_POWERCTL_REBOOT_RECOVERY = 7,
  CROI_SYSTEM_POWERCTL_SHUTDOWN = 8,
  CROI_SYSTEM_POWERCTL_ACK_KERNEL_INITIATED_REBOOT = 9,
  // croi's (D101): a warm boot into the kernel ELF and bootfs held in the
  // VMOs arg.warmboot names, each as long as its content size; a command
  // line VMO of 0 (or an empty one) keeps the running kernel's. Returns
  // only on a refusal (a bad ELF, no memory for the copies).
  CROI_SYSTEM_POWERCTL_WARMBOOT = 10,
  // croi's (D191): the crash-log region is cleared once its record is
  // published (the power resource); it returns 0, with or without a record.
  CROI_SYSTEM_POWERCTL_CLEAR_CRASHLOG = 11,
  // A kernel panic on purpose, for the tests of the panic record: only
  // with croi.debug_syscalls=on (or a croi.test=); NOT_SUPPORTED otherwise.
  CROI_SYSTEM_POWERCTL_TEST_PANIC = 12,
  // croi's (D196): the panic quiesce list. arg.quiesce_set: a device's writes
  // and polls, which a panic with croi.panic=warmboot replays before the jump
  // (the power resource; the set's own MMIO resource grants every address).
  CROI_SYSTEM_POWERCTL_QUIESCE_SET = 13,
};

// The list's bounds (lib/quiesce): a set's operations, the sets, and how long
// one poll, and all the polls together, may wait in a panic.
enum : uint32_t {
  CROI_QUIESCE_OPS_PER_SET = 8,
  CROI_QUIESCE_SETS = 128,
  CROI_QUIESCE_POLL_US = 1000,
  CROI_QUIESCE_POLL_TOTAL_US = 20000,
};

// croi_quiesce_op_t: one access of one device register, 32 bytes.
enum : uint8_t {
  CROI_QUIESCE_WRITE = 1,   // store value
  CROI_QUIESCE_UPDATE = 2,  // read, store (old & ~mask) | (value & mask)
  CROI_QUIESCE_POLL = 3,    // read until (read & mask) == value, up to timeout_us
};

typedef struct {
  uint8_t kind;          // CROI_QUIESCE_*
  uint8_t width;         // 1, 2, 4 or 8, the address aligned to it, inside one page
  uint16_t reserved;     // 0
  uint32_t timeout_us;   // POLL: 1..CROI_QUIESCE_POLL_US; else 0
  uint64_t address;      // physical, in the set's resource
  uint64_t mask;         // UPDATE and POLL: nonzero, within the width
  uint64_t value;        // within mask (UPDATE, POLL) and the width
} croi_quiesce_op_t;

// QUIESCE_SET replaces the set `key` names with `count` operations at `ops` (a
// user address); count 0 removes it. All or nothing: a refusal leaves the old
// set. INVALID_ARGS for a malformed operation or more than
// CROI_QUIESCE_OPS_PER_SET, ACCESS_DENIED where `resource` (an MMIO resource
// handle) doesn't grant an address, NO_RESOURCES when the sets or the polls'
// waits are all used, NO_MEMORY if a register can't be mapped.
typedef struct {
  uint32_t key;
  uint32_t count;
  uint32_t resource;
  uint32_t reserved;
  uint64_t ops;
} croi_quiesce_set_t;

// zx_system_powerctl_arg_t: 12 bytes, 4-aligned.
typedef struct {
  union {
    struct {
      uint8_t target_s_state;  // 5 (soft off) is the only one croi enters
      uint8_t sleep_type_a;    // \_S5's first value: PM1a's SLP_TYP (0-7)
      uint8_t sleep_type_b;    // its second: PM1b's
    } acpi_transition_s_state;
    struct {
      uint32_t power_limit;
      uint32_t time_window;
      uint8_t clamp;
      uint8_t enable;
    } x86_power_limit;
    struct {
      uint32_t kernel_vmo;   // READ
      uint32_t bootfs_vmo;   // READ
      uint32_t cmdline_vmo;  // READ, or 0
    } warmboot;
  };
} croi_system_powerctl_arg_t;

// cpu_set_info(resource, topic, items, count, cpu) = syscall 245 (D068,
// D216; Zircon's zx_system_set_performance_info): the CPU system resource
// (base 4) or root.
//   CROI_CPU_INFO_CAPACITY: `count` croi_cpu_capacity_t, `cpu` 0. Each says
//   how fast a CPU (or every one, CROI_CPU_ALL) runs now, in 1024ths of its
//   own speed, 1 to 1024; deadline budgets and admitted work are counted at
//   it from then on. All are checked before any is applied (INVALID_ARGS).
//   CROI_CPU_INFO_IDLE_STATES: `cpu`'s idle table, below.
enum : uint32_t {
  CROI_CPU_INFO_IDLE_STATES = 1,
  CROI_CPU_INFO_CAPACITY = 2,
  CROI_CPU_ALL = 0xFFFFFFFFu,
  CROI_CPU_SCALE_ONE = 1024,
  CROI_CPU_CAPACITY_MAX = 64,  // items a call
};

typedef struct {
  uint32_t cpu;
  uint32_t scale;
} croi_cpu_capacity_t;

// Idle states (K15c; Todhchai ext 11, its item 11: deadline-aware idle).
// croi's: the power service installs each CPU's table from what devmgr
// evaluated (_CST, _LPI), with CROI_CPU_INFO_IDLE_STATES: `count`
// croi_idle_state_t, at most CROI_IDLE_STATES_MAX, exit latency
// non-decreasing (INVALID_ARGS); a method the CPU lacks NOT_SUPPORTED;
// count 0 back to halt only. A new table replaces the old at once.
// At each idle the kernel enters the deepest state whose target residency
// fits before the CPU's next timer and whose exit latency fits its
// wake-latency bound (the tightest admitted deadline on it, or of an
// interrupt routed to it with a deadline profile); deterministic, no
// prediction. States flagged TIMER_STOPS or CONTEXT_LOST are kept but not
// entered yet (no wake timer, no resume path): `skipped` counts them.
enum : uint32_t {
  CROI_IDLE_METHOD_HALT = 0,   // hlt / wfi with its own latency figures
  CROI_IDLE_METHOD_MWAIT = 1,  // amd64: param = the MWAIT hint (_CST FFixedHW)
  CROI_IDLE_METHOD_PSCI = 2,   // arm64: param = CPU_SUSPEND's power_state (_LPI)
  CROI_IDLE_FLAG_TIMER_STOPS = 1u << 0,
  CROI_IDLE_FLAG_CONTEXT_LOST = 1u << 1,
  CROI_IDLE_STATES_MAX = 8,
  CROI_IDLE_STATE_DEFAULT = 0xFFFFFFFFu,  // stats: the plain halt
  CROI_INFO_CPU_IDLE_STATES = 0x10005,    // croi_idle_state_stats_t[] (INFO resource or root)
};

typedef struct {
  uint64_t exit_latency_ns;
  uint64_t target_residency_ns;
  uint64_t param;
  uint32_t method;  // CROI_IDLE_METHOD_*
  uint32_t flags;   // CROI_IDLE_FLAG_*
} croi_idle_state_t;

typedef struct {
  uint32_t cpu;
  uint32_t state;         // the table index, or CROI_IDLE_STATE_DEFAULT
  uint64_t entries;
  uint64_t residency_ns;
  uint64_t demoted;       // idles that left this state for a shallower one: its exit latency was over the bound
  uint64_t skipped;       // idles it fitted but couldn't be entered (its flags)
} croi_idle_state_stats_t;
