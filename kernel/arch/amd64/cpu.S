#include "stack.h"
// amd64 CPU primitives Swift can't express: interrupt masking and the
// spin-wait hint. See kernel.h.

.section .text.arch_cpu, "ax", @progbits

// uint64_t arch_interrupts_save(void): RFLAGS before masking.
.globl arch_interrupts_save
.type arch_interrupts_save, @function
arch_interrupts_save:
    pushfq
    popq    %rax
    cli
    ret
.size arch_interrupts_save, . - arch_interrupts_save

// void arch_interrupts_restore(uint64_t state)
.globl arch_interrupts_restore
.type arch_interrupts_restore, @function
arch_interrupts_restore:
    test    $(1 << 9), %edi         // RFLAGS.IF
    jz      1f
    sti
1:  ret
.size arch_interrupts_restore, . - arch_interrupts_restore

// bool arch_interrupts_enabled(void)
.globl arch_interrupts_enabled
.type arch_interrupts_enabled, @function
arch_interrupts_enabled:
    pushfq
    popq    %rax
    shr     $9, %eax
    and     $1, %eax
    ret
.size arch_interrupts_enabled, . - arch_interrupts_enabled

// uint32_t arch_test_and_clear_bit0(uint32_t *word=rdi): one btr, so the
// test and the clear can't be split by a VM exit (KVM's PV EOI contract).
.globl arch_test_and_clear_bit0
.type arch_test_and_clear_bit0, @function
arch_test_and_clear_bit0:
    xor     %eax, %eax
    btrl    $0, (%rdi)
    setc    %al
    ret
.size arch_test_and_clear_bit0, . - arch_test_and_clear_bit0

// void arch_spin_pause(void)
.globl arch_spin_pause
.type arch_spin_pause, @function
arch_spin_pause:
    pause
    ret
.size arch_spin_pause, . - arch_spin_pause

// void arch_tlb_invalidate_page(uint64_t va): this CPU only. invlpg also
// drops paging-structure cache entries used to translate va.
// Local, so arch_tlb_invalidate_page_start is the same and there is
// nothing to wait for.
.globl arch_tlb_invalidate_page
.type arch_tlb_invalidate_page, @function
.globl arch_tlb_invalidate_page_start
.type arch_tlb_invalidate_page_start, @function
arch_tlb_invalidate_page:
arch_tlb_invalidate_page_start:
    invlpg  (%rdi)
    ret
.size arch_tlb_invalidate_page, . - arch_tlb_invalidate_page
.size arch_tlb_invalidate_page_start, . - arch_tlb_invalidate_page_start

// void arch_tlb_invalidate_wait(void), void arch_tlb_publish_page(uint64_t
// va): nothing to do. Not-present entries are never cached (SDM 4.10.2.3,
// 4.10.3.1).
.globl arch_tlb_invalidate_wait
.type arch_tlb_invalidate_wait, @function
.globl arch_tlb_publish_page
.type arch_tlb_publish_page, @function
arch_tlb_invalidate_wait:
arch_tlb_publish_page:
    ret
.size arch_tlb_invalidate_wait, . - arch_tlb_invalidate_wait
.size arch_tlb_publish_page, . - arch_tlb_publish_page

// void arch_store_barrier(void)
.globl arch_store_barrier
.type arch_store_barrier, @function
arch_store_barrier:
    ret
.size arch_store_barrier, . - arch_store_barrier

// void arch_zero_page(uint64_t va)
.globl arch_zero_page
.type arch_zero_page, @function
arch_zero_page:
    xor     %eax, %eax
    mov     $512, %ecx
    rep stosq
    ret
.size arch_zero_page, . - arch_zero_page

#define MSR_GS_BASE 0xc0000101

// void arch_set_percpu(uint64_t percpu): GS base points at the record,
// whose `self` field (CROI_PERCPU_SELF) holds its own address, so
// arch_percpu is one %gs-relative load instead of an rdmsr (~100 cycles,
// on every Cpu.current). 0 points GS at a record whose `self` is 0.
.globl arch_set_percpu
.type arch_set_percpu, @function
arch_set_percpu:
    test    %rdi, %rdi
    jnz     1f
    lea     no_percpu(%rip), %rax
    jmp     2f
1:  mov     %rdi, CROI_PERCPU_SELF(%rdi)
    mov     %rdi, %rax
2:  mov     %rax, %rdx
    shr     $32, %rdx
    mov     $MSR_GS_BASE, %ecx
    wrmsr
    ret
.size arch_set_percpu, . - arch_set_percpu

// uint64_t arch_percpu(void)
.globl arch_percpu
.type arch_percpu, @function
arch_percpu:
    mov     %gs:CROI_PERCPU_SELF, %rax
    ret
.size arch_percpu, . - arch_percpu

// uint64_t arch_cpu_hardware_id(void): x2APIC ID (CPUID 0xB) if
// available, else the xAPIC ID (CPUID 1).
.globl arch_cpu_hardware_id
.type arch_cpu_hardware_id, @function
arch_cpu_hardware_id:
    push    %rbx
    xor     %eax, %eax
    cpuid
    cmp     $0xb, %eax
    jb      1f
    mov     $0xb, %eax
    xor     %ecx, %ecx
    cpuid
    mov     %edx, %eax
    pop     %rbx
    ret
1:  mov     $1, %eax
    cpuid
    mov     %ebx, %eax
    shr     $24, %eax
    pop     %rbx
    ret
.size arch_cpu_hardware_id, . - arch_cpu_hardware_id

// Caches are coherent on x86.
.globl arch_clean_dcache
.type arch_clean_dcache, @function
arch_clean_dcache:
    ret
.size arch_clean_dcache, . - arch_clean_dcache

// void arch_idle(void): interrupts on, halt until one arrives, forever.
.globl arch_idle
.type arch_idle, @function
arch_idle:
1:  sti
    hlt
    jmp     1b
.size arch_idle, . - arch_idle

// void arch_idle_mwait(uint32_t hint) (K15c): a C-state from the power
// service's table, entered as arch_wait_for_interrupt halts: sti's
// one-instruction shadow covers the mwait, so no interrupt slips in
// between, and the one that ends it is taken inside (ECX 0: the
// break-on-masked-interrupt extension isn't needed, and QEMU's TCG raises
// #GP for it whatever CPUID says). The line monitored is this file's own,
// written by nobody. Returns masked.
.globl arch_idle_mwait
.type arch_idle_mwait, @function
arch_idle_mwait:
    mov     %edi, %r8d
    lea     idle_monitor_line(%rip), %rax
    xor     %ecx, %ecx
    xor     %edx, %edx
    monitor
    mov     %r8d, %eax
    sti
    mwait
    cli
    ret
.size arch_idle_mwait, . - arch_idle_mwait

.section .bss.idle_monitor_line, "aw", @nobits
.balign 64
idle_monitor_line:
    .skip   64
.section .text.arch_cpu, "ax", @progbits

// void arch_wait_for_interrupt(void): sti's one-instruction shadow means
// the interrupt can't arrive before hlt.
.globl arch_wait_for_interrupt
.type arch_wait_for_interrupt, @function
arch_wait_for_interrupt:
    sti
    hlt
    cli
    ret
.size arch_wait_for_interrupt, . - arch_wait_for_interrupt

// void arch_tlb_invalidate_all(void): this CPU, global entries included
// (toggling CR4.PGE flushes them; a CR3 reload alone would not).
.globl arch_tlb_invalidate_all
.type arch_tlb_invalidate_all, @function
arch_tlb_invalidate_all:
    mov     %cr4, %rax
    mov     %rax, %rcx
    and     $~(1 << 7), %rcx
    mov     %rcx, %cr4
    mov     %rax, %cr4
    ret
.size arch_tlb_invalidate_all, . - arch_tlb_invalidate_all

// void arch_interrupts_enable(void)
.globl arch_interrupts_enable
.type arch_interrupts_enable, @function
arch_interrupts_enable:
    sti
    ret
.size arch_interrupts_enable, . - arch_interrupts_enable

// void arch_cpuid(uint32_t leaf, uint32_t subleaf, uint32_t out[4]): eax, ebx, ecx, edx.
.globl arch_cpuid
.type arch_cpuid, @function
arch_cpuid:
    push    %rbx
    mov     %rdx, %r8
    mov     %edi, %eax
    mov     %esi, %ecx
    cpuid
    mov     %eax, 0(%r8)
    mov     %ebx, 4(%r8)
    mov     %ecx, 8(%r8)
    mov     %edx, 12(%r8)
    pop     %rbx
    ret
.size arch_cpuid, . - arch_cpuid

// uint64_t arch_counter_read(void): TSC, not reordered with earlier loads.
.globl arch_counter_read
.type arch_counter_read, @function
arch_counter_read:
    lfence
    rdtsc
    shl     $32, %rdx
    or      %rdx, %rax
    ret
.size arch_counter_read, . - arch_counter_read

// uint32_t arch_cpu_core_type(void): CPUID 0x1A EAX[31:24] on hybrid
// parts (CPUID 7 EDX bit 15), else 0.
.globl arch_cpu_core_type
.type arch_cpu_core_type, @function
arch_cpu_core_type:
    push    %rbx
    xor     %eax, %eax
    cpuid
    cmp     $0x1a, %eax
    jb      1f
    mov     $7, %eax
    xor     %ecx, %ecx
    cpuid
    bt      $15, %edx               // hybrid
    jnc     1f
    mov     $0x1a, %eax
    xor     %ecx, %ecx
    cpuid
    shr     $24, %eax
    pop     %rbx
    ret
1:  xor     %eax, %eax
    pop     %rbx
    ret
.size arch_cpu_core_type, . - arch_cpu_core_type

// GS points here until a CPU has its PerCpu record: `self` reads 0.
.section .bss.no_percpu, "aw", @nobits
.balign 16
no_percpu:
    .zero 16

// --- User address spaces (aspace.h) --------------------------------------
.section .text.arch_aspace, "ax", @progbits

.globl arch_switch_user_tables
.type arch_switch_user_tables, @function
arch_switch_user_tables:
    mov     %rdi, %cr3
    ret
.size arch_switch_user_tables, . - arch_switch_user_tables

.globl arch_tlb_invalidate_asid
.type arch_tlb_invalidate_asid, @function
arch_tlb_invalidate_asid:
    ret
.size arch_tlb_invalidate_asid, . - arch_tlb_invalidate_asid

.globl arch_user_access_begin
.type arch_user_access_begin, @function
arch_user_access_begin:
    cmpb    $0, croi_user_protection(%rip)
    je      1f
    stac
1:  ret
.size arch_user_access_begin, . - arch_user_access_begin

.globl arch_user_access_end
.type arch_user_access_end, @function
arch_user_access_end:
    cmpb    $0, croi_user_protection(%rip)
    je      1f
    clac
1:  ret
.size arch_user_access_end, . - arch_user_access_end

// uint64_t arch_user_protection_enable(void): CPUID.7.0:EBX SMEP (7) and
// SMAP (20) -> CR4 bits 20 and 21.
.globl arch_user_protection_enable
.type arch_user_protection_enable, @function
arch_user_protection_enable:
    push    %rbx
    mov     $7, %eax
    xor     %ecx, %ecx
    cpuid
    mov     %cr4, %rax
    test    $(1 << 7), %ebx
    jz      1f
    or      $(1 << 20), %rax        // SMEP
1:  xor     %edx, %edx
    test    $(1 << 20), %ebx
    jz      2f
    or      $(1 << 21), %rax        // SMAP
    mov     $1, %edx
2:  mov     %rax, %cr4
    mov     %rdx, %rax
    pop     %rbx
    ret
.size arch_user_protection_enable, . - arch_user_protection_enable

.globl arch_asid_bits
.type arch_asid_bits, @function
arch_asid_bits:
    xor     %eax, %eax
    ret
.size arch_asid_bits, . - arch_asid_bits

// --- Cache maintenance (cache.h) -----------------------------------------

// void arch_cache_op(addr, size, op, line): clflush writes back and drops,
// so every op is clean+invalidate here.
.globl arch_cache_op
.type arch_cache_op, @function
arch_cache_op:
    test    %rcx, %rcx
    jz      2f
    lea     (%rdi, %rsi), %rsi          // end
    lea     -1(%rcx), %rax
    not     %rax
    and     %rax, %rdi                  // first line
    mfence
1:  clflush (%rdi)
    add     %rcx, %rdi
    cmp     %rsi, %rdi
    jb      1b
    mfence
2:  ret
.size arch_cache_op, . - arch_cache_op

// void arch_device_write_barrier(void): nothing to do (stores are ordered
// before uncached device stores).
.globl arch_device_write_barrier
.type arch_device_write_barrier, @function
arch_device_write_barrier:
    ret
.size arch_device_write_barrier, . - arch_device_write_barrier

// uint64_t arch_cache_line(void): CPUID.1 EBX[15:8] x 8 bytes.
.globl arch_cache_line
.type arch_cache_line, @function
arch_cache_line:
    push    %rbx
    mov     $1, %eax
    xor     %ecx, %ecx
    cpuid
    shr     $8, %ebx
    and     $0xff, %ebx
    lea     (, %rbx, 8), %rax
    pop     %rbx
    ret
.size arch_cache_line, . - arch_cache_line

// void arch_sync_icache(addr, size, dline, iline): nothing (coherent).
.globl arch_sync_icache
.type arch_sync_icache, @function
arch_sync_icache:
    ret
.size arch_sync_icache, . - arch_sync_icache

// uint64_t arch_icache_line(void): 0, instruction fetch is coherent.
.globl arch_icache_line
.type arch_icache_line, @function
arch_icache_line:
    xor     %eax, %eax
    ret
.size arch_icache_line, . - arch_icache_line

// --- Protection keys (jit.h) ----------------------------------------------

// uint64_t arch_pku_enable(void): CPUID.7.0:ECX[3] PKU -> CR4.PKE (bit 22).
.globl arch_pku_enable
.type arch_pku_enable, @function
arch_pku_enable:
    push    %rbx
    mov     $7, %eax
    xor     %ecx, %ecx
    cpuid
    xor     %eax, %eax
    test    $(1 << 3), %ecx
    jz      1f
    mov     %cr4, %rax
    or      $(1 << 22), %rax
    mov     %rax, %cr4
    mov     $1, %eax
1:  pop     %rbx
    ret
.size arch_pku_enable, . - arch_pku_enable

// uint32_t arch_read_pkru(void)
.globl arch_read_pkru
.type arch_read_pkru, @function
arch_read_pkru:
    xor     %ecx, %ecx
    rdpkru
    ret
.size arch_read_pkru, . - arch_read_pkru

// void arch_write_pkru(uint32_t value)
.globl arch_write_pkru
.type arch_write_pkru, @function
arch_write_pkru:
    mov     %edi, %eax
    xor     %ecx, %ecx
    xor     %edx, %edx
    wrpkru
    ret
.size arch_write_pkru, . - arch_write_pkru

// void arch_user_counter_enable(void): CR4.TSD clear, so rdtsc works in user mode.
.globl arch_user_counter_enable
.type arch_user_counter_enable, @function
arch_user_counter_enable:
    mov     %cr4, %rax
    and     $~(1 << 2), %rax
    mov     %rax, %cr4
    ret
.size arch_user_counter_enable, . - arch_user_counter_enable

// void arch_user_cache_enable(uint64_t zicbom): nothing to do (clflush is
// allowed at CPL 3).
.globl arch_user_cache_enable
.type arch_user_cache_enable, @function
arch_user_cache_enable:
    ret
.size arch_user_cache_enable, . - arch_user_cache_enable

// --- User extended state (xstate.h) ---------------------------------------

// void arch_xstate_enable(void): CR4.OSFXSR, OSXMMEXCPT; with a feature
// mask, CR4.OSXSAVE and XCR0 = the mask. CR0.EM off, MP on, TS off.
.globl arch_xstate_enable
.type arch_xstate_enable, @function
arch_xstate_enable:
    mov     %cr0, %rax
    and     $~((1 << 2) | (1 << 3)), %rax  // EM, TS
    or      $(1 << 1), %rax                // MP
    mov     %rax, %cr0
    mov     %cr4, %rax
    or      $((1 << 9) | (1 << 10)), %rax  // OSFXSR, OSXMMEXCPT
    mov     croi_xstate_config(%rip), %rcx
    test    %rcx, %rcx
    jz      1f
    or      $(1 << 18), %rax               // OSXSAVE
    mov     %rax, %cr4
    mov     %ecx, %eax
    shr     $32, %rcx
    mov     %ecx, %edx
    xor     %ecx, %ecx                     // XCR0
    xsetbv
    ret
1:  mov     %rax, %cr4
    ret
.size arch_xstate_enable, . - arch_xstate_enable

// void arch_xstate_save(void *area)
.globl arch_xstate_save
.type arch_xstate_save, @function
arch_xstate_save:
    mov     croi_xstate_config(%rip), %rax
    test    %rax, %rax
    jz      1f
    mov     %rax, %rdx
    shr     $32, %rdx
    cmpb    $0, croi_xstate_saveopt(%rip)
    jne     2f
    xsave64 (%rdi)
    ret
2:  xsaveopt64 (%rdi)
    ret
1:  fxsave64 (%rdi)
    ret
.size arch_xstate_save, . - arch_xstate_save

// void arch_xstate_restore(const void *area)
.globl arch_xstate_restore
.type arch_xstate_restore, @function
arch_xstate_restore:
    mov     croi_xstate_config(%rip), %rax
    test    %rax, %rax
    jz      1f
    mov     %rax, %rdx
    shr     $32, %rdx
    xrstor64 (%rdi)
    ret
1:  fxrstor64 (%rdi)
    ret
.size arch_xstate_restore, . - arch_xstate_restore

// int arch_hw_random(uint64_t *out): 64 bits from RDSEED (preferred: true
// entropy) or RDRAND, retried; 0 if the CPU has neither or they kept failing.
// Assembly: CPUID and the RNG instructions' carry-flag results.
.section .text.arch_hw_random, "ax", @progbits
.globl arch_hw_random
.type arch_hw_random, @function
arch_hw_random:
    push    %rbx
    mov     %rdi, %r8
    mov     $7, %eax
    xor     %ecx, %ecx
    cpuid
    bt      $18, %ebx               // RDSEED
    jnc     2f
    mov     $16, %edx
1:  rdseed  %rax
    jc      4f
    pause
    dec     %edx
    jnz     1b
2:  mov     $1, %eax
    cpuid
    bt      $30, %ecx               // RDRAND
    jnc     5f
    mov     $16, %edx
3:  rdrand  %rax
    jc      4f
    dec     %edx
    jnz     3b
    jmp     5f
4:  mov     %rax, (%r8)
    mov     $1, %eax
    pop     %rbx
    ret
5:  xor     %eax, %eax
    pop     %rbx
    ret
.size arch_hw_random, . - arch_hw_random

// Hardware debug (K13g): DR0-3, DR6, DR7 by number.
.globl arch_debug_read
.type arch_debug_read, @function
arch_debug_read:
    cmp     $0, %rdi
    jne     1f
    mov     %dr0, %rax
    ret
1:  cmp     $1, %rdi
    jne     2f
    mov     %dr1, %rax
    ret
2:  cmp     $2, %rdi
    jne     3f
    mov     %dr2, %rax
    ret
3:  cmp     $3, %rdi
    jne     6f
    mov     %dr3, %rax
    ret
6:  cmp     $6, %rdi
    jne     7f
    mov     %dr6, %rax
    ret
7:  mov     %dr7, %rax
    ret
.size arch_debug_read, . - arch_debug_read

.globl arch_debug_write
.type arch_debug_write, @function
arch_debug_write:
    cmp     $0, %rdi
    jne     1f
    mov     %rsi, %dr0
    ret
1:  cmp     $1, %rdi
    jne     2f
    mov     %rsi, %dr1
    ret
2:  cmp     $2, %rdi
    jne     3f
    mov     %rsi, %dr2
    ret
3:  cmp     $3, %rdi
    jne     6f
    mov     %rsi, %dr3
    ret
6:  cmp     $6, %rdi
    jne     7f
    mov     %rsi, %dr6
    ret
7:  mov     %rsi, %dr7
    ret
.size arch_debug_write, . - arch_debug_write

// arm64's; nothing here.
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
    xor     %eax, %eax
    ret
.size arch_debug_features, . - arch_debug_features

// --- Warm boot (D101) ---------------------------------------------------------

// [[noreturn]] void arch_warmboot_enter(root=%rdi, root_high=%rsi,
//                                       entry=%rdx, handoff=%rcx)
// The loader's croi_arch_enter_kernel from inside the kernel: interrupts
// masked, the new boot page tables loaded, the global TLB entries the old
// kernel left flushed (CR4.PGE toggled), and the new kernel entered with the
// handoff's physical address in %rdi. Alone in a page-aligned section, which
// the new tables map at this same address, so the instructions after the
// CR3 load are still there.
.section .text.arch_warmboot_enter, "ax", @progbits
.balign 4096
.globl arch_warmboot_enter
.type arch_warmboot_enter, @function
arch_warmboot_enter:
    cli
    mov     %rdi, %cr3
    mov     %cr4, %rax
    mov     %rax, %r8
    and     $~(1 << 7), %rax        // PGE off: every global entry goes
    mov     %rax, %cr4
    mov     %r8, %cr4
    mov     %rcx, %rdi
    jmp     *%rdx
.size arch_warmboot_enter, . - arch_warmboot_enter

// uint64_t arch_warmboot_address(void): where arch_warmboot_enter is, its
// page's start, for the new tables to map.
.section .text.arch_warmboot_address, "ax", @progbits
.globl arch_warmboot_address
.type arch_warmboot_address, @function
arch_warmboot_address:
    lea     arch_warmboot_enter(%rip), %rax
    ret
.size arch_warmboot_address, . - arch_warmboot_address
