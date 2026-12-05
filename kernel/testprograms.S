// SPDX-License-Identifier: BSD-3-Clause
//
// The self-tests' programs, built by CMake and carried in a debug build's
// kernel as data (D209). Assembly only to .incbin them.

// The K6b self-test's user program (user/test, a flat binary).
.section .rodata.user_program, "a"
.balign 16
.globl croi_user_program_start
croi_user_program_start:
    .incbin CROI_USER_PROGRAM
.globl croi_user_program_end
croi_user_program_end:

// The K8a self-test's Embedded Swift program (user/test/swift), an ELF.
.section .rodata.swift_test, "a"
.balign 16
.globl croi_swift_test_start
croi_swift_test_start:
    .incbin CROI_SWIFT_TEST
.globl croi_swift_test_end
croi_swift_test_end:

// The same program as an ET_EXEC with a relocation-free dynamic section.
.section .rodata.swift_test_exec, "a"
.balign 16
.globl croi_swift_test_exec_start
croi_swift_test_exec_start:
    .incbin CROI_SWIFT_TEST_EXEC
.globl croi_swift_test_exec_end
croi_swift_test_exec_end:
