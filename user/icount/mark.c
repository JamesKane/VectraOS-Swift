// SPDX-License-Identifier: BSD-3-Clause
//
// icount_mark: the mark `vx icount` counts instructions between. Embedded
// Swift has no inline assembly, so this is the one C function the bench
// program (Main.swift) calls just outside each timed loop. `hint #0x7f` is
// an unallocated hint, which executes as a NOP; tools/icount/insn.c, the
// QEMU plugin, reports the instructions counted so far each time it runs in
// user space. On arches `vx icount` doesn't measure it does nothing.

void icount_mark(void) {
#if defined(__aarch64__)
  __asm__ volatile("hint #0x7f" : : : "memory");
#endif
}
