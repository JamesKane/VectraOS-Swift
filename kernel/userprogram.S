// The user images the kernel carries as data: the vDSO and userboot, built
// by CMake. Assembly only to .incbin them.

// The vDSO image (user/vdso), mapped into user address spaces.
.section .rodata.vdso, "a"
.balign 4096
.globl croi_vdso_start
croi_vdso_start:
    .incbin CROI_VDSO
.globl croi_vdso_end
croi_vdso_end:

// userboot (user/userboot), an ELF: the first user process (K8b).
.section .rodata.userboot, "a"
.balign 16
.globl croi_userboot_start
croi_userboot_start:
    .incbin CROI_USERBOOT
.globl croi_userboot_end
croi_userboot_end:
