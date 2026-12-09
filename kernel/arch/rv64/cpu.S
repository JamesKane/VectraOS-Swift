// rv64 CPU primitives Swift can't express: interrupt masking and the
// spin-wait hint. See kernel.h.

#define SSTATUS_SIE 0x2

.section .text.arch_cpu, "ax", %progbits

// uint64_t arch_interrupts_save(void): sstatus before clearing SIE.
.globl arch_interrupts_save
.type arch_interrupts_save, %function
arch_interrupts_save:
    csrrci  a0, sstatus, SSTATUS_SIE
    ret
.size arch_interrupts_save, . - arch_interrupts_save

// void arch_interrupts_restore(uint64_t state): only SIE is restored.
.globl arch_interrupts_restore
.type arch_interrupts_restore, %function
arch_interrupts_restore:
    andi    a0, a0, SSTATUS_SIE
    csrs    sstatus, a0
    ret
.size arch_interrupts_restore, . - arch_interrupts_restore

// bool arch_interrupts_enabled(void)
.globl arch_interrupts_enabled
.type arch_interrupts_enabled, %function
arch_interrupts_enabled:
    csrr    a0, sstatus
    srli    a0, a0, 1
    andi    a0, a0, 1
    ret
.size arch_interrupts_enabled, . - arch_interrupts_enabled

// void arch_spin_pause(void): Zihintpause `pause`, a FENCE hint (no-op)
// on harts without the extension.
.globl arch_spin_pause
.type arch_spin_pause, %function
arch_spin_pause:
    .insn i 0x0f, 0, x0, x0, 0x010
    ret
.size arch_spin_pause, . - arch_spin_pause

// void arch_tlb_invalidate_page(uint64_t va): this hart, all levels for va.
// Local, so arch_tlb_invalidate_page_start is the same; and without
// Svvptc a hart may cache an invalid entry, so arch_tlb_publish_page is
// too.
.globl arch_tlb_invalidate_page
.type arch_tlb_invalidate_page, %function
.globl arch_tlb_invalidate_page_start
.type arch_tlb_invalidate_page_start, %function
.globl arch_tlb_publish_page
.type arch_tlb_publish_page, %function
arch_tlb_invalidate_page:
arch_tlb_invalidate_page_start:
arch_tlb_publish_page:
    sfence.vma a0, zero
    ret
.size arch_tlb_invalidate_page, . - arch_tlb_invalidate_page
.size arch_tlb_invalidate_page_start, . - arch_tlb_invalidate_page_start
.size arch_tlb_publish_page, . - arch_tlb_publish_page

// void arch_tlb_invalidate_wait(void): nothing to wait for.
.globl arch_tlb_invalidate_wait
.type arch_tlb_invalidate_wait, %function
arch_tlb_invalidate_wait:
    ret
.size arch_tlb_invalidate_wait, . - arch_tlb_invalidate_wait

// void arch_store_barrier(void)
.globl arch_store_barrier
.type arch_store_barrier, %function
arch_store_barrier:
    fence   w, w
    ret
.size arch_store_barrier, . - arch_store_barrier

// void arch_zero_page(uint64_t va): no Zicboz assumed (RVA22 leaves it
// optional), so stores.
.globl arch_zero_page
.type arch_zero_page, %function
arch_zero_page:
    li      t0, 4096
    add     t0, a0, t0
1:  sd      zero, 0(a0)
    sd      zero, 8(a0)
    sd      zero, 16(a0)
    sd      zero, 24(a0)
    sd      zero, 32(a0)
    sd      zero, 40(a0)
    sd      zero, 48(a0)
    sd      zero, 56(a0)
    addi    a0, a0, 64
    bltu    a0, t0, 1b
    ret
.size arch_zero_page, . - arch_zero_page

// void arch_set_percpu(uint64_t percpu): tp holds it in the kernel.
.globl arch_set_percpu
.type arch_set_percpu, %function
arch_set_percpu:
    mv      tp, a0
    ret
.size arch_set_percpu, . - arch_set_percpu

// uint64_t arch_percpu(void)
.globl arch_percpu
.type arch_percpu, %function
arch_percpu:
    mv      a0, tp
    ret
.size arch_percpu, . - arch_percpu

// uint64_t arch_cpu_hardware_id(void): unknowable in S-mode.
.globl arch_cpu_hardware_id
.type arch_cpu_hardware_id, %function
arch_cpu_hardware_id:
    li      a0, 0
    ret
.size arch_cpu_hardware_id, . - arch_cpu_hardware_id

// Caches are coherent with uncached accesses on RISC-V platforms we run on.
.globl arch_clean_dcache
.type arch_clean_dcache, %function
arch_clean_dcache:
    ret
.size arch_clean_dcache, . - arch_clean_dcache

// void arch_idle(void): interrupts on, wait for one, forever.
.globl arch_idle
.type arch_idle, %function
arch_idle:
    csrsi   sstatus, 0x2            // SIE
1:  wfi
    j       1b
.size arch_idle, . - arch_idle

// void arch_wait_for_interrupt(void): wfi wakes on a pending enabled
// interrupt whatever sstatus.SIE says; setting SIE then takes it.
.globl arch_wait_for_interrupt
.type arch_wait_for_interrupt, %function
arch_wait_for_interrupt:
    wfi
    csrsi   sstatus, 0x2
    csrci   sstatus, 0x2
    ret
.size arch_wait_for_interrupt, . - arch_wait_for_interrupt

// void arch_tlb_invalidate_all(void): this hart.
.globl arch_tlb_invalidate_all
.type arch_tlb_invalidate_all, %function
arch_tlb_invalidate_all:
    sfence.vma
    ret
.size arch_tlb_invalidate_all, . - arch_tlb_invalidate_all

// AIA's IMSIC registers (K12i), by CSR number (siselect 0x150, sireg
// 0x151, stopei 0x15C: the assembler may not know the names).
.globl arch_rv_imsic_read
.type arch_rv_imsic_read, %function
arch_rv_imsic_read:
    csrw    0x150, a0
    csrr    a0, 0x151
    ret
.size arch_rv_imsic_read, . - arch_rv_imsic_read

.globl arch_rv_imsic_write
.type arch_rv_imsic_write, %function
arch_rv_imsic_write:
    csrw    0x150, a0
    csrw    0x151, a1
    ret
.size arch_rv_imsic_write, . - arch_rv_imsic_write

.globl arch_rv_imsic_claim
.type arch_rv_imsic_claim, %function
arch_rv_imsic_claim:
    csrrw   a0, 0x15C, zero
    ret
.size arch_rv_imsic_claim, . - arch_rv_imsic_claim

// void arch_rv_sie_set(uint64_t mask) / void arch_rv_sie_clear(uint64_t mask)
// void arch_rv_sip_clear(uint64_t mask)
.globl arch_rv_sie_set
.type arch_rv_sie_set, %function
arch_rv_sie_set:
    csrs    sie, a0
    ret
.size arch_rv_sie_set, . - arch_rv_sie_set

.globl arch_rv_sie_clear
.type arch_rv_sie_clear, %function
arch_rv_sie_clear:
    csrc    sie, a0
    ret
.size arch_rv_sie_clear, . - arch_rv_sie_clear

.globl arch_rv_sip_clear
.type arch_rv_sip_clear, %function
arch_rv_sip_clear:
    csrc    sip, a0
    ret
.size arch_rv_sip_clear, . - arch_rv_sip_clear

// void arch_rv_stimecmp_write(uint64_t deadline): Sstc's stimecmp (0x14D);
// STIP follows time >= stimecmp, so a deadline ahead of time disarms.
.globl arch_rv_stimecmp_write
.type arch_rv_stimecmp_write, %function
arch_rv_stimecmp_write:
    csrw    0x14D, a0
    ret
.size arch_rv_stimecmp_write, . - arch_rv_stimecmp_write

// void arch_interrupts_enable(void)
.globl arch_interrupts_enable
.type arch_interrupts_enable, %function
arch_interrupts_enable:
    csrsi   sstatus, 0x2
    ret
.size arch_interrupts_enable, . - arch_interrupts_enable

// uint64_t arch_counter_read(void): the time CSR.
.globl arch_counter_read
.type arch_counter_read, %function
arch_counter_read:
    fence   iorw, iorw
    rdtime  a0
    ret
.size arch_counter_read, . - arch_counter_read

// uint32_t arch_cpu_core_type(void): nothing to tell cores apart by yet.
.globl arch_cpu_core_type
.type arch_cpu_core_type, %function
arch_cpu_core_type:
    li      a0, 0
    ret
.size arch_cpu_core_type, . - arch_cpu_core_type

// uint64_t arch_rv_vlenb(void): sstatus.VS (bits 10:9) Initial for the
// read, then Off again.
.globl arch_rv_vlenb
.type arch_rv_vlenb, %function
arch_rv_vlenb:
    li      t0, (1 << 9)
    csrs    sstatus, t0
    csrr    a0, 0xc22                   // vlenb
    li      t0, (3 << 9)
    csrc    sstatus, t0
    ret
.size arch_rv_vlenb, . - arch_rv_vlenb

// --- User address spaces (aspace.h) --------------------------------------

// satp = MODE Sv39 (8) | ASID | root PPN.
.globl arch_switch_user_tables
.type arch_switch_user_tables, %function
arch_switch_user_tables:
    srli    a0, a0, 12
    slli    a1, a1, 44
    or      a0, a0, a1
    li      t0, 8
    slli    t0, t0, 60
    or      a0, a0, t0
    csrw    satp, a0
    beqz    a2, 1f
    sfence.vma
1:  ret
.size arch_switch_user_tables, . - arch_switch_user_tables

.globl arch_tlb_invalidate_asid
.type arch_tlb_invalidate_asid, %function
arch_tlb_invalidate_asid:
    sfence.vma zero, a0
    ret
.size arch_tlb_invalidate_asid, . - arch_tlb_invalidate_asid

.globl arch_user_access_begin
.type arch_user_access_begin, %function
arch_user_access_begin:
    li      t0, (1 << 18)               // sstatus.SUM
    csrs    sstatus, t0
    ret
.size arch_user_access_begin, . - arch_user_access_begin

.globl arch_user_access_end
.type arch_user_access_end, %function
arch_user_access_end:
    li      t0, (1 << 18)
    csrc    sstatus, t0
    ret
.size arch_user_access_end, . - arch_user_access_end

// uint64_t arch_user_protection_enable(void): SUM is clear except inside
// the accessors, so S-mode can't touch U pages anyway; and never execute
// them (U pages can't be executed in S-mode at all).
.globl arch_user_protection_enable
.type arch_user_protection_enable, %function
arch_user_protection_enable:
    li      t0, (1 << 18)
    csrc    sstatus, t0
    li      a0, 1
    ret
.size arch_user_protection_enable, . - arch_user_protection_enable

// ASIDLEN: write all ones to satp.ASID and count what sticks (the spec's
// probe), then put satp back.
.globl arch_asid_bits
.type arch_asid_bits, %function
arch_asid_bits:
    csrr    t0, satp
    li      t1, 0xffff
    slli    t1, t1, 44
    or      t2, t0, t1
    csrw    satp, t2
    csrr    t2, satp
    csrw    satp, t0
    sfence.vma
    and     t2, t2, t1
    srli    t2, t2, 44
    li      a0, 0
2:  beqz    t2, 3f
    addi    a0, a0, 1
    srli    t2, t2, 1
    j       2b
3:  ret
.size arch_asid_bits, . - arch_asid_bits

// --- Cache maintenance (cache.h) -----------------------------------------

// void arch_cache_op(a0 addr, a1 size, a2 op, a3 line): Zicbom cbo.clean /
// cbo.inval / cbo.flush on (a0), as raw encodings (rs1 = a0).
.globl arch_cache_op
.type arch_cache_op, %function
arch_cache_op:
    beqz    a3, 9f
    add     a1, a0, a1                  // end
    addi    t0, a3, -1
    not     t0, t0
    and     a0, a0, t0                  // first line
    fence   rw, rw
    li      t0, 1
    beq     a2, t0, 1f
    li      t0, 2
    beq     a2, t0, 2f
3:  .4byte  0x0025200f                  // cbo.flush (a0)
    add     a0, a0, a3
    bltu    a0, a1, 3b
    j       8f
1:  .4byte  0x0015200f                  // cbo.clean (a0)
    add     a0, a0, a3
    bltu    a0, a1, 1b
    j       8f
2:  .4byte  0x0005200f                  // cbo.inval (a0)
    add     a0, a0, a3
    bltu    a0, a1, 2b
8:  fence   rw, rw
9:  ret
.size arch_cache_op, . - arch_cache_op

// void arch_device_write_barrier(void): memory stores before device
// stores (fence w, o).
.globl arch_device_write_barrier
.type arch_device_write_barrier, %function
arch_device_write_barrier:
    fence   w, o
    ret
.size arch_device_write_barrier, . - arch_device_write_barrier

.globl arch_cache_line
.type arch_cache_line, %function
arch_cache_line:
    li      a0, 0
    ret
.size arch_cache_line, . - arch_cache_line

// void arch_sync_icache(addr, size, dline, iline): fence.i on this hart
// (others: an SBI remote fence.i, see Vmo.syncInstructions).
.globl arch_sync_icache
.type arch_sync_icache, %function
arch_sync_icache:
    fence.i
    ret
.size arch_sync_icache, . - arch_sync_icache

// uint64_t arch_icache_line(void): 0, fence.i has no line.
.globl arch_icache_line
.type arch_icache_line, %function
arch_icache_line:
    li      a0, 0
    ret
.size arch_icache_line, . - arch_icache_line

// void arch_user_counter_enable(void): scounteren.TM (bit 1): U-mode may
// read `time` (firmware's mcounteren must allow it too; OpenSBI does).
.globl arch_user_counter_enable
.type arch_user_counter_enable, %function
arch_user_counter_enable:
    csrsi   scounteren, 2
    ret
.size arch_user_counter_enable, . - arch_user_counter_enable

// void arch_user_cache_enable(uint64_t zicbom): senvcfg.CBCFE (bit 6):
// U-mode may use cbo.clean/cbo.flush. Only where every hart has Zicbom
// (senvcfg exists there; firmware's menvcfg.CBCFE must allow it too).
.globl arch_user_cache_enable
.type arch_user_cache_enable, %function
arch_user_cache_enable:
    beqz    a0, 1f
    li      t0, 1 << 6
    csrs    0x10A, t0               // senvcfg
1:  ret
.size arch_user_cache_enable, . - arch_user_cache_enable

// --- User extended state (xstate.h) ---------------------------------------
// Layout: f0-f31, fcsr (264 bytes); with V (vlenb bytes per register):
// v0-v31, then vstart, vl, vtype, vcsr (8 bytes each). The kernel turns FS
// and VS on to save and restore; user threads run with them on.

.option push
.option arch, +d, +v

#define SSTATUS_FS_DIRTY (3 << 13)
#define SSTATUS_VS_DIRTY (3 << 9)

// void arch_xstate_enable(void): nothing per hart beyond FS/VS, which
// save/restore and user entry set.
.globl arch_xstate_enable
.type arch_xstate_enable, %function
arch_xstate_enable:
    ret
.size arch_xstate_enable, . - arch_xstate_enable

// void arch_xstate_save(void *area)
.globl arch_xstate_save
.type arch_xstate_save, %function
arch_xstate_save:
    li      t0, SSTATUS_FS_DIRTY | SSTATUS_VS_DIRTY
    csrs    sstatus, t0
    .irp n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31
    fsd     f\n, (\n * 8)(a0)
    .endr
    frcsr   t1
    sd      t1, 256(a0)
    la      t2, croi_xstate_config
    ld      t2, 0(t2)                       // vlenb, or 0
    beqz    t2, 1f
    csrr    t3, vstart
    csrr    t4, vl
    csrr    t5, vtype
    csrr    t6, vcsr
    addi    a1, a0, 264
    vs8r.v  v0, (a1)
    slli    t0, t2, 3
    add     a1, a1, t0
    vs8r.v  v8, (a1)
    add     a1, a1, t0
    vs8r.v  v16, (a1)
    add     a1, a1, t0
    vs8r.v  v24, (a1)
    add     a1, a1, t0
    sd      t3, 0(a1)
    sd      t4, 8(a1)
    sd      t5, 16(a1)
    sd      t6, 24(a1)
1:  ret
.size arch_xstate_save, . - arch_xstate_save

// void arch_xstate_restore(const void *area)
.globl arch_xstate_restore
.type arch_xstate_restore, %function
arch_xstate_restore:
    li      t0, SSTATUS_FS_DIRTY | SSTATUS_VS_DIRTY
    csrs    sstatus, t0
    .irp n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31
    fld     f\n, (\n * 8)(a0)
    .endr
    ld      t1, 256(a0)
    fscsr   t1
    la      t2, croi_xstate_config
    ld      t2, 0(t2)
    beqz    t2, 1f
    addi    a1, a0, 264
    slli    t0, t2, 3
    vl8re8.v v0, (a1)
    add     a1, a1, t0
    vl8re8.v v8, (a1)
    add     a1, a1, t0
    vl8re8.v v16, (a1)
    add     a1, a1, t0
    vl8re8.v v24, (a1)
    add     a1, a1, t0
    ld      t4, 8(a1)                       // vl
    ld      t5, 16(a1)                      // vtype
    vsetvl  zero, t4, t5
    ld      t3, 0(a1)
    csrw    vstart, t3
    ld      t6, 24(a1)
    csrw    vcsr, t6
1:  ret
.size arch_xstate_restore, . - arch_xstate_restore

.option pop

// --- PMU (pmu.h) -----------------------------------------------------------

// uint64_t arch_rv_counter_read(uint32_t csr): csrr needs the CSR number
// as an immediate, so a table of 32 reads (8 bytes each).
.globl arch_rv_counter_read
.type arch_rv_counter_read, %function
arch_rv_counter_read:
    li      t0, 0xC00
    sub     t0, a0, t0
    li      t1, 32
    bgeu    t0, t1, 9f
    lla     t1, 1f
    slli    t0, t0, 3
    add     t1, t1, t0
    jr      t1
.option push
.option norvc
1:
    .irp n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31
    csrr    a0, 0xC00 + \n
    ret
    .endr
.option pop
9:  li      a0, 0
    ret
.size arch_rv_counter_read, . - arch_rv_counter_read

// long arch_sbi_call5(eid, fid, arg0..arg4, uint64_t *value): the SBI
// error; *value gets a1. SBI preserves everything but a0 and a1.
.globl arch_sbi_call5
.type arch_sbi_call5, %function
arch_sbi_call5:
    mv      t0, a7                          // value pointer
    mv      t1, a0                          // EID
    mv      t2, a1                          // FID
    mv      a0, a2
    mv      a1, a3
    mv      a2, a4
    mv      a3, a5
    mv      a4, a6
    mv      a7, t1
    mv      a6, t2
    ecall
    sd      a1, 0(t0)
    ret
.size arch_sbi_call5, . - arch_sbi_call5

// uint64_t arch_rv_scountovf(void)
.globl arch_rv_scountovf
.type arch_rv_scountovf, %function
arch_rv_scountovf:
    csrr    a0, 0xDA0
    ret
.size arch_rv_scountovf, . - arch_rv_scountovf

// void arch_rv_lcofi_enable(void): sie.LCOFIE (Sscofpmf's overflow interrupt)
.globl arch_rv_lcofi_enable
.type arch_rv_lcofi_enable, %function
arch_rv_lcofi_enable:
    li      t0, 1 << 13
    csrs    sie, t0
    ret
.size arch_rv_lcofi_enable, . - arch_rv_lcofi_enable

// int arch_hw_random(uint64_t *out): 0. Zkr's seed CSR traps in S-mode
// unless M-mode set mseccfg.SSEED, which S-mode can't check.
.section .text.arch_hw_random, "ax", @progbits
.globl arch_hw_random
.type arch_hw_random, @function
arch_hw_random:
    li      a0, 0
    ret
.size arch_hw_random, . - arch_hw_random

// Hardware debug (K13g): rv64 has none to offer user space (Zircon's
// neither); stubs.
.globl arch_debug_read
.type arch_debug_read, @function
arch_debug_read:
    li      a0, 0
    ret
.size arch_debug_read, . - arch_debug_read
.globl arch_debug_write
.type arch_debug_write, @function
arch_debug_write:
    ret
.size arch_debug_write, . - arch_debug_write
.globl arch_debug_cpu_init
.type arch_debug_cpu_init, @function
arch_debug_cpu_init:
    ret
.size arch_debug_cpu_init, . - arch_debug_cpu_init
.globl arch_debug_load
.type arch_debug_load, @function
arch_debug_load:
    ret
.size arch_debug_load, . - arch_debug_load
.globl arch_debug_features
.type arch_debug_features, @function
arch_debug_features:
    li      a0, 0
    ret
.size arch_debug_features, . - arch_debug_features

// --- Warm boot (D101) ---------------------------------------------------------

// [[noreturn]] void arch_warmboot_enter(root=a0, root_high=a1, entry=a2,
//                                       handoff=a3, physical=a4)
// The loader's croi_arch_enter_kernel from inside the kernel: interrupts
// masked, the new boot page tables (Sv39, one root for both halves) in
// satp with every old translation flushed, the new kernel's text, written
// as data, made visible to this hart's fetches, and the new kernel entered
// with the handoff's physical address in a0. Alone in a page-aligned
// section, which the new tables map at this same address, so the
// instructions after the satp write are still there.
.section .text.arch_warmboot_enter, "ax", %progbits
.balign 4096
.globl arch_warmboot_enter
.type arch_warmboot_enter, %function
arch_warmboot_enter:
    csrci   sstatus, SSTATUS_SIE
    csrw    sie, zero
    srli    t0, a0, 12
    li      t1, (8 << 60)           // Sv39, ASID 0
    or      t0, t0, t1
    sfence.vma
    csrw    satp, t0
    sfence.vma
    fence.i
    mv      a0, a3
    jr      a2
.size arch_warmboot_enter, . - arch_warmboot_enter

// uint64_t arch_warmboot_address(void): where arch_warmboot_enter is, its
// page's start, for the new tables to map.
.section .text.arch_warmboot_address, "ax", %progbits
.globl arch_warmboot_address
.type arch_warmboot_address, %function
arch_warmboot_address:
    lla     a0, arch_warmboot_enter
    ret
.size arch_warmboot_address, . - arch_warmboot_address
