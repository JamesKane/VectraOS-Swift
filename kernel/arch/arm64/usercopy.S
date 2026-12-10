// arm64 user access with fault recovery (usercopy.h). Assembly so that the
// faulting instruction's address is known and listed in .croi_fixups.
// ldtr/sttr access as EL0 would, so user permissions apply.

.macro FIXUP insn, recovery
    .pushsection .croi_fixups, "a"
    .balign 4
    .long \insn - .
    .long \recovery - .
    .popsection
.endm

.section .text.usercopy, "ax", %progbits

// int arch_user_load_u64(uint64_t addr, uint64_t *out)
.globl arch_user_load_u64
.type arch_user_load_u64, %function
arch_user_load_u64:
1:  ldtr    x2, [x0]
    str     x2, [x1]
    mov     w0, #0
    ret
2:  mov     w0, #-1
    ret
FIXUP 1b, 2b
.size arch_user_load_u64, . - arch_user_load_u64

// int arch_user_store_u64(uint64_t addr, uint64_t value)
.globl arch_user_store_u64
.type arch_user_store_u64, %function
arch_user_store_u64:
1:  sttr    x1, [x0]
    mov     w0, #0
    ret
2:  mov     w0, #-1
    ret
FIXUP 1b, 2b
.size arch_user_store_u64, . - arch_user_store_u64

// int arch_copy_from_user(void *dst, uint64_t src, uint64_t len): ldtr, so
// the access is checked as EL0's. Eight bytes at a time, then the tail by
// bytes (a faulting word may leave bytes of it uncopied: the call fails).
.globl arch_copy_from_user
.type arch_copy_from_user, %function
arch_copy_from_user:
    cmp     x2, #8
    b.lo    5f
1:  ldtr    x3, [x1]
    str     x3, [x0], #8
    add     x1, x1, #8
    sub     x2, x2, #8
    cmp     x2, #8
    b.hs    1b
5:  cbz     x2, 3f
6:  ldtrb   w3, [x1]
    strb    w3, [x0], #1
    add     x1, x1, #1
    subs    x2, x2, #1
    b.ne    6b
3:  mov     w0, #0
    ret
2:  mov     w0, #-1
    ret
FIXUP 1b, 2b
FIXUP 6b, 2b
.size arch_copy_from_user, . - arch_copy_from_user

// int arch_copy_to_user(uint64_t dst, const void *src, uint64_t len)
.globl arch_copy_to_user
.type arch_copy_to_user, %function
arch_copy_to_user:
    cmp     x2, #8
    b.lo    5f
4:  ldr     x3, [x1], #8
1:  sttr    x3, [x0]
    add     x0, x0, #8
    sub     x2, x2, #8
    cmp     x2, #8
    b.hs    4b
5:  cbz     x2, 3f
7:  ldrb    w3, [x1], #1
6:  sttrb   w3, [x0]
    add     x0, x0, #1
    subs    x2, x2, #1
    b.ne    7b
3:  mov     w0, #0
    ret
2:  mov     w0, #-1
    ret
FIXUP 1b, 2b
FIXUP 6b, 2b
.size arch_copy_to_user, . - arch_copy_to_user

// int arch_user_probe_unprotected(uint64_t addr): a privileged load (ldr,
// not ldtr) from a user address, for the self-test: PAN makes it fault.
.globl arch_user_probe_unprotected
.type arch_user_probe_unprotected, %function
arch_user_probe_unprotected:
1:  ldr     x1, [x0]
    mov     w0, #0
    ret
2:  mov     w0, #-1
    ret
FIXUP 1b, 2b
.size arch_user_probe_unprotected, . - arch_user_probe_unprotected
