// SPDX-License-Identifier: BSD-3-Clause
//
// A second QEMU TCG plugin for `vx icount --attribute`. It is C because
// QEMU's plugin API is: a plugin is a shared object QEMU loads, and it calls
// the API by its C symbols. The host's cc builds it (vx icount,
// IcountCommand.swift), like insn.c, which counts totals; this one says where
// the kernel's instructions went.
//
// It counts each instruction executed in the kernel (address top bit set)
// inside chosen timed loops of bin/icount, by address, in a table kept here
// (one line for each distinct address, not for each instruction executed),
// separately for each loop. bin/icount brackets each timed loop with `hint
// #0x7f` in user space (see insn.c), so loop k (from 0) runs between the
// (2k+1)th and (2k+2)th marks. Arguments:
//
//   from=K,to=L   profile loops K to L inclusive (at most MAX_LOOPS)
//   out=PATH      where to write the table
//
// The table is written when loop L's closing mark runs (or at exit if QEMU
// is left to finish), as
//
//   # marks <marks> loops <from> <to>
//   <hex address> <count in loop from> <count in loop from+1> ...
//
// the addresses as the kernel ran them: the host takes off the KASLR slide the
// kernel logs, and maps what is left to its symbols (tools/bench/lib/Icount.swift).
// A callback runs for every kernel instruction whether or not a loop is open,
// so it is slow: -smp 1 and one boot.

#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <glib.h>
#include <qemu-plugin.h>

QEMU_PLUGIN_EXPORT int qemu_plugin_version = QEMU_PLUGIN_VERSION;

enum : uint32_t { MARK = 0xD5032FFFu };  // hint #0x7f
enum { MAX_LOOPS = 8 };

typedef struct {
  uint64_t address;
  uint64_t count[MAX_LOOPS];
} Site;

static GHashTable *sites;  // address -> Site*, kept across retranslations
static uint64_t marks, from, to = UINT64_MAX;
static bool armed, written;
static unsigned current;  // the open loop's column
static char out[4096] = "profile.txt";

static void dump(void) {
  if (written) return;
  written = true;
  FILE *f = fopen(out, "w");
  if (!f) return;
  fprintf(f, "# marks %" PRIu64 " loops %" PRIu64 " %" PRIu64 "\n", marks, from, to);
  GHashTableIter it;
  gpointer key, value;
  g_hash_table_iter_init(&it, sites);
  while (g_hash_table_iter_next(&it, &key, &value)) {
    const Site *s = value;
    uint64_t total = 0;
    for (unsigned i = 0; i < MAX_LOOPS; i++) total += s->count[i];
    if (!total) continue;
    fprintf(f, "%" PRIx64, s->address);
    for (unsigned i = 0; i <= to - from && i < MAX_LOOPS; i++) fprintf(f, " %" PRIu64, s->count[i]);
    fprintf(f, "\n");
  }
  fclose(f);
}

static void marked(unsigned int, void *) {
  marks += 1;
  uint64_t loop = (marks - 1) / 2;
  armed = (marks & 1) && loop >= from && loop <= to;
  if (armed) current = (unsigned)(loop - from);
  if (!(marks & 1) && loop == to) dump();
}

static void executed(unsigned int, void *udata) {
  if (armed) ((Site *)udata)->count[current] += 1;
}

static Site *site(uint64_t address) {
  Site *s = g_hash_table_lookup(sites, &address);
  if (!s) {
    s = calloc(1, sizeof *s);
    s->address = address;
    g_hash_table_insert(sites, &s->address, s);
  }
  return s;
}

static void translated(struct qemu_plugin_tb *tb, void *) {
  size_t n = qemu_plugin_tb_n_insns(tb);
  for (size_t i = 0; i < n; i++) {
    struct qemu_plugin_insn *insn = qemu_plugin_tb_get_insn(tb, i);
    uint64_t address = qemu_plugin_insn_vaddr(insn);
    if (address >> 63) {
      qemu_plugin_register_vcpu_insn_exec_cb(insn, executed, QEMU_PLUGIN_CB_NO_REGS, site(address));
      continue;
    }
    uint32_t word = 0;
    if (qemu_plugin_insn_size(insn) == 4 && qemu_plugin_insn_data(insn, &word, 4) == 4 && word == MARK)
      qemu_plugin_register_vcpu_insn_exec_cb(insn, marked, QEMU_PLUGIN_CB_NO_REGS, nullptr);
  }
}

static void finished(void *) { dump(); }

QEMU_PLUGIN_EXPORT int qemu_plugin_install(qemu_plugin_id_t id, const qemu_info_t *, int argc, char **argv) {
  for (int i = 0; i < argc; i++) {
    if (!strncmp(argv[i], "from=", 5)) from = strtoull(argv[i] + 5, nullptr, 0);
    else if (!strncmp(argv[i], "to=", 3)) to = strtoull(argv[i] + 3, nullptr, 0);
    else if (!strncmp(argv[i], "out=", 4)) snprintf(out, sizeof out, "%s", argv[i] + 4);
  }
  if (to < from || to - from >= MAX_LOOPS) return -1;
  sites = g_hash_table_new(g_int64_hash, g_int64_equal);
  qemu_plugin_register_vcpu_tb_trans_cb(id, translated, nullptr);
  qemu_plugin_register_atexit_cb(id, finished, nullptr);
  return 0;
}
