// Kernel entry points shared between assembly, C and Swift. Functions marked
// "Swift" are implemented with `@c @implementation`, so the compiler checks
// them against these declarations.

#pragma once

#include <stdint.h>

#include "stack.h"

// Swift (Kernel/Main.swift). Entered from arch/<arch>/start.S on the boot
// stack with the physical address of the loader's croi_handoff_t (see
// lib/handoff), identity mapped.
[[noreturn]] void kernel_main(uint64_t handoff);

// Swift (Kernel/Main.swift). The rest of boot, on a guarded KernelStack.
[[noreturn]] void kernel_main_continue(void);

// Assembly (arch/<arch>/start.S). Masks interrupts and idles the CPU forever.
[[noreturn]] void arch_halt(void);

// The current frame pointer (C: Swift can't read it), for backtraces in
// lockup checks.
static inline uint64_t croi_frame_address(void) { return (uint64_t)__builtin_frame_address(0); }

// Assembly (arch/<arch>/start.S). Switches to the stack whose top is `top`
// and calls kernel_main_continue; the old stack is abandoned.
[[noreturn]] void arch_continue_on_stack(uint64_t top);

// Assembly (arch/<arch>/cpu.S). This CPU's core type: amd64 hybrid core
// type (CPUID 0x1A EAX[31:24]) or 0; arm64 MIDR implementer << 16 | part
// number; rv64 0.
uint32_t arch_cpu_core_type(void);

// Assembly (arch/<arch>/start.S). Switches to new kernel page tables and
// flushes the TLB. The kernel image must be mapped identically in the old
// and new tables. amd64/rv64 use `root`; arm64 loads `root` into TTBR0 and
// `root_high` into TTBR1.
void arch_load_page_tables(uint64_t root, uint64_t root_high);

// Assembly (arch/<arch>/cpu.S): warm boot's jump (D101), the loader's
// croi_arch_enter_kernel contract from inside the kernel. `root` and
// `root_high` are the new kernel's boot page tables, which must map this
// function's page where it is now; `entry` the new kernel's entry, and
// `handoff` the physical address of its handoff; `physical` this
// function's physical address (arm64 runs it there, identity mapped, to
// turn the MMU off; amd64 ignores it). Interrupts are masked.
[[noreturn]] void arch_warmboot_enter(uint64_t root, uint64_t root_high, uint64_t entry, uint64_t handoff,
                                      uint64_t physical);
// Where arch_warmboot_enter is: the start of its page, which holds it alone.
uint64_t arch_warmboot_address(void);

// --- CPU ----------------------------------------------------------------------
//
// Assembly (arch/<arch>/cpu.S).

// Masks interrupts on this CPU and returns the previous state, to be passed
// to arch_interrupts_restore. Nests: restore puts back exactly what was saved.
// Inline, not assembly: each is one to three instructions the spinlocks and
// Scheduler.current run on every syscall, and a call to assembly cost more
// than the instructions did. Swift imports the inline functions and, under
// -Osize, inlines them.
#if defined(__x86_64__)
static inline uint64_t arch_interrupts_save(void) {
  uint64_t flags;
  __asm__ volatile("pushfq; popq %0; cli" : "=r"(flags)::"memory");  // RFLAGS before masking
  return flags;
}
static inline void arch_interrupts_restore(uint64_t state) {
  if (state & (1 << 9)) __asm__ volatile("sti" ::: "memory");  // RFLAGS.IF
}
#elif defined(__aarch64__)
static inline uint64_t arch_interrupts_save(void) {
  uint64_t daif;
  __asm__ volatile("mrs %0, daif; msr daifset, #3" : "=r"(daif)::"memory");  // I and F
  return daif;
}
static inline void arch_interrupts_restore(uint64_t state) {
  __asm__ volatile("msr daif, %0" ::"r"(state) : "memory");
}
#elif defined(__riscv)
static inline uint64_t arch_interrupts_save(void) {
  uint64_t sstatus;
  __asm__ volatile("csrrci %0, sstatus, 2" : "=r"(sstatus)::"memory");  // SIE
  return sstatus;
}
static inline void arch_interrupts_restore(uint64_t state) {
  state &= 2;  // only SIE is restored
  __asm__ volatile("csrs sstatus, %0" ::"r"(state) : "memory");
}
#endif
bool arch_interrupts_enabled(void);

// Spin-wait hint (x86 pause, arm64 yield, RISC-V Zihintpause pause).
void arch_spin_pause(void);

// The per-CPU register (amd64 GS base, arm64 TPIDR_EL1, rv64 tp): holds
// this CPU's PerCpu record, 0 until set. Zeroed at kernel entry.
void arch_set_percpu(uint64_t percpu);
// Inline for the reason above; volatile, so a read is not reused across a
// point where the thread may have moved to another CPU.
#if defined(__x86_64__)
static inline uint64_t arch_percpu(void) {
  uint64_t record;
  __asm__ volatile("movq %%gs:%c1, %0" : "=r"(record) : "i"(CROI_PERCPU_SELF));  // the record's `self`
  return record;
}
#elif defined(__aarch64__)
static inline uint64_t arch_percpu(void) {
  uint64_t record;
  __asm__ volatile("mrs %0, tpidr_el1" : "=r"(record));
  return record;
}
#elif defined(__riscv)
static inline uint64_t arch_percpu(void) {
  uint64_t record;
  __asm__ volatile("mv %0, tp" : "=r"(record));
  return record;
}
#endif

// This CPU's hardware ID: local APIC ID (amd64), MPIDR affinity (arm64).
// rv64 S-mode can't read its hart ID; returns 0 (the loader passes it).
uint64_t arch_cpu_hardware_id(void);

// Cleans data cache lines for [va, va+size) to the point of coherency, for
// data read with the MMU off (arm64; no-op where caches are coherent).
void arch_clean_dcache(uint64_t va, uint64_t size);

// Invalidates TLB (and page-walk cache) entries for va after its page-table
// entry changed. amd64 and rv64: this CPU only (shootdowns come with SMP);
// arm64: broadcast to all CPUs.
void arch_tlb_invalidate_page(uint64_t va);

// arch_tlb_invalidate_page in two halves, for a range of entries: each
// entry's invalidation started, then one wait for them all. arm64: the
// broadcast TLBIs, then one `dsb ish` (every CPU's acknowledgement)
// instead of one per page. amd64 and rv64: the local invalidation, and a
// wait that does nothing.
void arch_tlb_invalidate_page_start(uint64_t va);
void arch_tlb_invalidate_wait(void);

// Makes a new entry for va (not present before) visible to the page-table
// walkers. amd64 and arm64 cache no entry that faults, so nothing is
// invalidated (arm64: the store ordered before later walks); rv64 without
// Svvptc may cache invalid entries, so this hart's are dropped.
void arch_tlb_publish_page(uint64_t va);

// Orders earlier stores to normal memory before later ones, as the page-table
// walkers see them (arm64 dmb ishst, rv64 fence w,w, amd64 nothing): a new
// table's contents before the entry pointing at it.
void arch_store_barrier(void);

// Zeroes the 4 KiB page at va (page aligned, Normal memory: the physmap).
// arm64: `dc zva` a block at a time (stores where DCZID_EL0 prohibits it);
// amd64: `rep stosq`; rv64: 64-byte runs of stores.
void arch_zero_page(uint64_t va);

// --- Exceptions ---------------------------------------------------------------
//
// Each arch's vectors (arch/<arch>/exceptions.S) save the interrupted state
// as an arch_exception_frame_t on the current stack and call
// arch_exception. Whatever the handler leaves in the frame is restored on
// return, so it can resume past an instruction or redirect execution.

#if defined(__x86_64__)
typedef struct {
  uint64_t r15, r14, r13, r12, r11, r10, r9, r8;
  uint64_t rbp, rdi, rsi, rdx, rcx, rbx, rax;
  uint64_t vector;
  uint64_t error_code;  // 0 for vectors where the CPU pushes none
  uint64_t rip, cs, rflags, rsp, ss;  // pushed by the CPU
} arch_exception_frame_t;
static_assert(sizeof(arch_exception_frame_t) == 22 * 8);
#elif defined(__aarch64__)
typedef struct {
  uint64_t x[31];
  uint64_t sp;     // at the time of the exception
  uint64_t elr;
  uint64_t spsr;
  uint64_t esr;
  uint64_t far;
  uint64_t slot;   // vector table entry, 0..15; +16 if taken on the
                   // emergency stack because the stack had overflowed
  uint64_t reserved;
} arch_exception_frame_t;
static_assert(sizeof(arch_exception_frame_t) == 38 * 8);
#elif defined(__riscv)
typedef struct {
  uint64_t x[32];  // x[0] unused; x[2] is sp at the time of the trap
  uint64_t sepc;
  uint64_t sstatus;
  uint64_t scause;
  uint64_t stval;
  uint64_t overflow;  // nonzero: taken on the emergency stack (stack overflow)
  uint64_t reserved;
} arch_exception_frame_t;
static_assert(sizeof(arch_exception_frame_t) == 38 * 8);
#endif

// Swift (Kernel/Exceptions.swift). Every exception lands here.
void arch_exception(arch_exception_frame_t *_Nonnull frame);

// Assembly (arch/<arch>/exceptions.S). Installs the exception vectors (and
// on amd64 the IDT and a TSS with a separate stack for #DF/NMI/#MC).
void arch_init_exceptions(void);

// Assembly (arch/<arch>/exceptions.S). Executes a breakpoint instruction;
// used to check the exception path round-trips.
void arch_breakpoint(void);

#if defined(__aarch64__)
// Assembly (arch/arm64/start.S). The current exception level.
uint64_t arch_current_el(void);

// Pointer authentication (K14p, arch/arm64/cpu.S): the kernel's APIA key,
// loaded at every entry from EL0, and whether arch_pac_enable sets
// SCTLR_EL1.EnIA. Written once, by the boot CPU, before any CPU enables it.
// User keys are per process (K14s): the running one's in this CPU's
// croi_percpu_arch_t, loaded at every return to EL0.
typedef struct {
  uint64_t kernel_lo, kernel_hi;
  uint32_t enabled;
  uint32_t reserved;
} croi_pac_keys_t;
extern croi_pac_keys_t croi_pac_keys;
uint64_t arch_pac_supported(void);
void arch_pac_load_kernel_key(void);
void arch_pac_load_user_key(void);
// The APIA key set to (lo, hi), for the self-test (interrupts masked).
void arch_pac_set_key(uint64_t lo, uint64_t hi);
uint64_t arch_pac_sign(uint64_t pointer, uint64_t modifier);
uint64_t arch_pac_strip(uint64_t pointer);

// Branch target identification (K14q, arch/arm64/cpu.S).
uint64_t arch_bti_supported(void);
void arch_bti_enable(void);
uint64_t arch_bti_probe(void);
uint64_t arch_bti_probe_target(void);
uint64_t arch_bti_probe_recovery(void);
#endif

#if defined(__x86_64__)
// Assembly (arch/amd64/start.S). Port I/O, which Swift cannot express.
uint8_t arch_inb(uint16_t port);
void arch_outb(uint16_t port, uint8_t value);
uint16_t arch_inw(uint16_t port);
void arch_outw(uint16_t port, uint16_t value);

// Assembly (arch/amd64/exceptions.S). The page-fault linear address.
uint64_t arch_read_cr2(void);

// Assembly (arch/amd64/exceptions.S). Loads this CPU's own GDT (64 bytes at
// `gdt`, copied from the boot GDT) and TSS (104 bytes at `tss`, IST1 =
// `ist1_top`). Both must stay mapped forever.
void arch_install_cpu_descriptors(void *_Nonnull gdt, void *_Nonnull tss, uint64_t ist1_top);
// IST1 of the TSS this CPU has loaded.
uint64_t arch_ist1_top(void);
#endif

// Kernel image segment bounds (virtual), from ld/image.ld. Inline C because
// Swift cannot take the address of a linker-defined symbol.
#define CROI_IMAGE_SYMBOL(name)                                    \
  static inline uint64_t kernel_##name(void) {                    \
    extern const char __##name[] __attribute__((visibility("hidden"))); \
    return (uint64_t)(uintptr_t)__##name;                         \
  }
CROI_IMAGE_SYMBOL(image_start)
CROI_IMAGE_SYMBOL(text_end)
CROI_IMAGE_SYMBOL(rodata_start)
CROI_IMAGE_SYMBOL(rodata_end)
CROI_IMAGE_SYMBOL(data_start)
CROI_IMAGE_SYMBOL(image_end)
#undef CROI_IMAGE_SYMBOL

// --- Heap ---------------------------------------------------------------------
//
// Swift (Kernel/Heap.swift). The C allocation interface; the Embedded Swift
// runtime allocates through posix_memalign and free. Usable once the heap
// is up (after the PMM); before that, allocation fails.
#include <stddef.h>
int posix_memalign(void *_Nullable *_Nonnull memptr, size_t alignment, size_t size);
void *_Nullable malloc(size_t size);
void free(void *_Nullable ptr);
