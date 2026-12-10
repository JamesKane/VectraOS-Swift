// SPDX-License-Identifier: BSD-3-Clause
//
// A QEMU TCG plugin for `vx icount`. It is C because QEMU's plugin API is: a
// plugin is a shared object QEMU loads, and it calls the API by its C
// symbols. The host's cc builds it (vx icount, IcountCommand.swift); Homebrew's
// QEMU ships the API header (include/qemu-plugin.h) but none of QEMU's own
// plugins.
//
// It counts the instructions each vCPU executes, split by address (the top
// bit set: the kernel's, EL1; clear: user space, EL0), and at each `hint
// #0x7f` executed in user space (user/icount/mark.c puts one just outside each
// timed loop) writes the running totals to QEMU's log as
//
//   CROIINSN <vcpu> <user instructions> <kernel instructions>
//
// vx icount takes the differences between each pair of lines. Arm64's
// instruction is the one the mark's word is looked for in.

#include <inttypes.h>
#include <stddef.h>
#include <stdio.h>

#include <qemu-plugin.h>

QEMU_PLUGIN_EXPORT int qemu_plugin_version = QEMU_PLUGIN_VERSION;

enum : uint32_t { MARK = 0xD5032FFFu };  // hint #0x7f

typedef struct {
  uint64_t user;
  uint64_t kernel;
} Counts;

static struct qemu_plugin_scoreboard *counts;
static qemu_plugin_u64 user_count, kernel_count;

static void marked(unsigned int vcpu, void *) {
  char line[96];
  snprintf(line, sizeof line, "CROIINSN %u %" PRIu64 " %" PRIu64 "\n", vcpu,
           qemu_plugin_u64_get(user_count, vcpu), qemu_plugin_u64_get(kernel_count, vcpu));
  qemu_plugin_outs(line);
}

static void translated(struct qemu_plugin_tb *tb, void *) {
  size_t n = qemu_plugin_tb_n_insns(tb);
  for (size_t i = 0; i < n; i++) {
    struct qemu_plugin_insn *insn = qemu_plugin_tb_get_insn(tb, i);
    bool kernel = qemu_plugin_insn_vaddr(insn) >> 63;
    qemu_plugin_register_vcpu_insn_exec_inline_per_vcpu(insn, QEMU_PLUGIN_INLINE_ADD_U64,
                                                        kernel ? kernel_count : user_count, 1);
    uint32_t word = 0;
    if (!kernel && qemu_plugin_insn_size(insn) == 4 && qemu_plugin_insn_data(insn, &word, 4) == 4 &&
        word == MARK) {
      qemu_plugin_register_vcpu_insn_exec_cb(insn, marked, QEMU_PLUGIN_CB_NO_REGS, nullptr);
    }
  }
}

QEMU_PLUGIN_EXPORT int qemu_plugin_install(qemu_plugin_id_t id, const qemu_info_t *, int, char **) {
  counts = qemu_plugin_scoreboard_new(sizeof(Counts));
  user_count = qemu_plugin_scoreboard_u64_in_struct(counts, Counts, user);
  kernel_count = qemu_plugin_scoreboard_u64_in_struct(counts, Counts, kernel);
  qemu_plugin_register_vcpu_tb_trans_cb(id, translated, nullptr);
  return 0;
}
