# D209. Every log record has a severity and the console shows info and above; detail is debug-level and compiled out of a release build; tests print failures, summaries and budgets and keep their detail for a failure; the self-tests are separate sources that only a debug build links; one switch, `CROI_DEBUG`, and one run-time knob, `croi.log=` (accepted by the owner, 2026-12-04; extends D38, D49, D81, D125; the owner's request "look at the logging, comprehensively")

Status: accepted (the owner, 2026-12-04: the console at INFO, the budgets judged on the release build, writers paced in debug and test builds only, the release build and boot in every `vx ci`; points 3 and 5 as recommended). Built so far: slices 1 to 9 of section 7 (see "Built"); the rest is the survey and the plan, with the numbers that
justify it. The owner asked for two things: look at the logging "in a more comprehensive manner", with
feature toggles so that "much of the noise is only in a debug build", and "isolate self-tests and keep
them mostly out of the production code".

## Built

Slices 1 and 2 (the severity, `croi.log=` and `LOG`), as the text above says, with these particulars:

- `debuglog_write`'s `options`: the flags in the low byte, the severity in bits 8-15 (`CROI_LOG_SEVERITY_SHIFT`); 0 is INFO, a value log.h lacks is `INVALID_ARGS`. The dumper (and the panic tail, and the console service's `kprint`) print WARNING as `pid:tid W> text` and ERROR and FATAL as `E>`.
- The kernel filters its own records only (`LogLevels.kernel`, from `kernel=` or the default; `KernelLog.write` does not build the line below it). The syscall never filters: the floor does, so a program's level can differ from the kernel's.
- The floor holds the level and the write (`system/sys/floor/Log.swift`: `td_log_level`, `td_log_set_level`, `td_log_enabled`, `td_log_write`, in C's names). It has no String (`-no-allocations`), so the autoclosure `Log.error/warning/info/debug/trace` are Sys's (`system/sys/api/Log.swift`), not the floor's as section 1 says; tier 1's programs call the C functions. `print` is an INFO record and a level above INFO drops it as well, which is what makes `croi.log=warning` a silent boot.
- `LOG` travels in the processargs environment (`Startup.environment`, which `Process.start` writes), not in `/env`: the floor reads it before any namespace exists, and `/env` stays the program's own. The launcher maps `croi.log=` to `LOG` by service name (`LogSpec`); a program nothing names gets the list's default, and without a list no `LOG`. The launcher sets its own level from the name `launcher`. Programs the kernel or userboot starts run at INFO; every suite gets `LOG=debug`.
- Unknown level names and items are ignored, silently; the pages say so. No clamp in a release build: there is no `CROI_DEBUG` yet (slice 8).
- Readers of the line format audited: `vx bench` (`firstRange(of: "budget name=")`), `vx hardware` (`userboot: ... exited with` as a substring), `vx install`'s log filter (`[` and the time, and `> cpu: session `), board-run's `board-test: passed` and `FAILED`, qemu.sh's `--test` text and the ctest regexes (substrings, none anchored on `> `), `vx remote` and brimstone-run.sh, services/board-test's judges: none depended on the prefix. Changed: `ports/vk-cts/report.sh` strips a continued line's prefix and now takes the letter; the tests of `vx hardware` and `vx install` got a `W>` and an `E>` line.
- Tests: the `debuglog` suite (severity round trip, refusals, the floor's level at DEBUG, INFO and WARNING), `LogLevelsSelfTest` (the kernel's parser and filter, in `croi.test=kernel`), `LaunchTests` (`LogSpec`, and `LOG` in a hosted program's Startup) and `boot-log`, `boot-log-debug`, `boot-log-component` (`bin/log-test`: the level the launcher gave it, read back from the ring). Pages: logging(2) (new), debuglog(2), log(1), console(4), launcher(8), sys-startup(2).

Slices 3 and 4 (the shared test report; status files instead of dumps):

- The report is `user/test/report/Report.swift` (`TestReport`: the counts, the failed names, the buffer of the last 128 lines, and a sink it writes through) with `user/test/native/Check.swift` as its wrapper over Sys's `Log` (`check`, `note`, `finish`, `checkTag`, `within`). A program compiles both in (`_native_check`, kernel/CMakeLists.txt and tier 1's) and keeps no `check` of its own: a check that passes is a DEBUG line `name: ok: what`, one that fails an ERROR line `name: FAILED: what` after the buffer's lines (unless DEBUG showed them already), and `finish()` is the one INFO summary, `name: passed (N checks)` or `name: FAILED, N checks`, and the exit code. A detail line is `note`, which keeps it and says it at DEBUG. `budget` lines, `qemu:` lines for the host, the skips that say the test did not run, and `exited with` stay `print`.
- Moved: board-test, vpu-test, npu-test, gpu-test, loinnir-test (its three-fold reprints of lines are gone: they were for a console that dropped lines, and a failure now ends in the buffer and the repeated FAILED lines), and the programs that printed `ok:` lines: video-test, usb-test, sd-test, disk-test, audio-test, audio-service-test, fat-test, dt-test, install-check, compose-test; the programs that already used `Check.swift` (tls-test, display-test, compose-cpu, lock-test, guide-test, kit-test, kit-gpu-test, rio-test, vt-test, tracker-test, deskbar-test, settings-test, notices-test) end in `finish()`. Not moved: the programs that print only their failures and a count (pci-test, acpi-test, irq-test, trace-test, dl-test, link-test, launch-test, ipc-test, node-test, fdio-test, sys-test, sdk-test, workspaces-test, desktop-test, and tier 1's three), which print nothing at INFO that the report would save.
- board-test keeps each status file it reads (devmgr's lines, the IOMMUs, each disk's `ctl`, the interface, power, the stick, the sound device, and each driver's `status` at the end) as a dump that is printed at the end, at ERROR for a driver or area a failed check names (a check's name holds the host's or area's name), at DEBUG otherwise. The launcher's status listing is DEBUG at the start, and at the end ERROR if the exit code is not 0 and DEBUG otherwise.
- Judges read: ctest's `userboot: bin/... exited with 0` (exit codes), `log-test: passed at` (not a report program), `tls-test: passed` (qemu.sh `--test` is a substring, so `tls-test: passed (N checks)` matches), `install: passed` and `install-check: passed` (boot-install.sh, substrings), board-run.sh's `board-test: passed` and `board-test: FAILED` (regexes, substrings), `spawn-test: passed` (tier 1's C program, untouched), `vx bench`'s `budget name=`, `vx hardware`'s `exited with`, `vx install`'s log filter, ports/vk-cts/report.sh (not our lines), board-test's own judges of the other tests (the launcher status's `exited 0`, not their lines). Changed: boot-tls.sh no longer greps for the `tls-test: ok` lines, which the INFO console does not carry.
- After the first failure, a note prints at ERROR as it is made: a board run whose H.264 encoder returned no bitstream (once, at an earlier commit of the branch, not seen again) showed the notes before the failure but not the encoder's status read after it. board-test's checks of a test program name the driver it ran on (`check(_:_:on:)`: `vpu-`, `zhouyi-`, `mali-`), since the check's name holds the program's and not the host's.
- On the board (main d8f3f961 against the merge's b3717967, the default INFO console): 1730 lines with 17 drop notices (677 records lost) became 646 lines with none.
- Tests: `TestReportTests` (the host: the pass line and summary, the failure's buffer and ERROR line, the buffer not repeated, the 128-line bound, the failed names). Plus a note after a failure at ERROR. The boots that run the programs are in docs/risk.tsv's rows for `user/test/`.

Slice 5 (pacing and `log.dropped`):

- The floor paces (`LogPace`, `system/sys/floor/Log.swift`): before every 32nd debuglog record, a paced process reads `CROI_INFO_DEBUGLOG` (as m2's trace export does) and waits, 1 ms at a time on a futex nothing wakes, while 384 or more records are unprinted. It gives up if `printed` stands still for 1 s and doesn't wait again until it moves. A stdout ring's writes and the kernel's are not paced.
- `log.pace=on` in the environment turns it on. The launcher gives it to every program it starts, and paces itself (`Log.pace`, `td_log_pace`). Until slice 8 there is no debug build to limit this to, so every build paces. What the launcher didn't start isn't paced.
- `croi_info_debuglog_t` gained a third word, `dropped`, the records the dumper never saw (16 to 24 bytes): the dumper's count was nowhere to be read.
- The launcher, after stopping its services, waits up to 2 s for the console and prints `budget name=log.dropped value=<n> unit=count limit=0`; `tools/bench/lib/Rules.swift` has its rule (no tolerance). `tools/qemu.sh` fails a test run whose value isn't 0, whatever `croi.enforce_budgets` says: with pacing it is 0 by mechanism. The self-tests' boots don't run the launcher, so the `debuglog` suite's deliberate lap isn't judged. board-run.sh fails a board run the same way. QEMU's console keeps up with its writers (a 612-record lap there dropped nothing), so a QEMU run's 0 says little: the board is where the pacing is tried.
- Tests: `LogLevelsSelfTest` holds the dumper, writes a ring and 100 records and checks they are counted (then takes them back from the count; a boot with the kernel's self-tests prints the 512 that survive, about 14 KB, an estimated 1.2 s more at 115200 baud, not yet measured on a board); the `debuglog` suite writes two rings' worth of records paced and checks that it never gets more than 432 ahead of the console and that none is dropped; `LaunchTests` for the environment. Pages: logging(2), debuglog(2), object(2), launcher(8), sys-system(2).
- On the board (2026-12-05, b12d0c0a): board-test passed (108 checks) with `log.dropped` 0 and no drop notices in 656 console lines, ending 17.5 s after boot. The board had dropped nothing since slices 3 and 4, so the run shows the budget holding, not pacing under pressure: a boot at `croi.log=debug` has not been tried. brimstone's host, amd64 (70) and arm64 (72) passed at the same commit.

Slice 6 (the drivers' chatter):

- scmi: a command carried out and a CPPC register written are DEBUG; a command that failed and a refused `cppc` line are WARNING. On the Orange Pi 6 Plus a passing board-test carries two warnings of this slice that gpu-test causes: it asks for performance domain 0's limits, which firmware denies, and it reads an unmapped address (0x70000000) to get mali's MMU fault line.
- devmgr: the `acpi` and `iommus` files' lines, `firmware smc ...` and each device's power going up, down or quiesced are DEBUG. What failed in loading the namespace (`ACPIResult.failures`, new, with its host test), an IOMMU unit refused, no IOMMU, a refused SMC and a power change left stuck or late are WARNING; a power-up before first start that failed is ERROR. `no IOMMU: DMA is passthrough` lost its `(WARNING)`, in the file too (section 1). The counts, `bound <n>` and `quiesced in <n> ms` stay INFO.
- The driver host's `supply ending: releasing` and mali's halt line are DEBUG (the latter WARNING if the MCU did not halt or the stop had a problem); mali's MMU fault line is WARNING and its failed start ERROR; the command stream fault lines (`lib/Link.swift`) stay INFO.
- sky1-audss's dump of its block's words is DEBUG (the status file has it).
- xhci, linlon and dptx are unchanged: each already says one line for each instance, and their volume in the survey was board-test's dumps, which slice 4 ended. cdns-i2c and cdns-gpio likewise; their errors got a severity.
- Slices 1 to 5 never gave a driver its level: devmgr starts drivers with a launcher of its own, which had no list. The launcher now hands the `croi.log=` words, in the startup environment, to a program with `programs`, devmgr gives them to its launcher, and a component also names the program a service runs, so `vpu=debug` is the vpu driver (section 3's example). The first debug run on the board, before this, showed devmgr's lines back and none of a driver's.
- On the board at the default level: `board-test` passed (108 checks), `log.dropped` 0, and the debuglog's lines went from 398 (slice 5's tree with known issue 12's fix) to 318. Without BTI's warnings (81, then 85; slice 7) they went from 317 to 233: scmi 51 to 2, devmgr 32 to 3. With `croi.log=info,devmgr=debug,scmi=debug,mali=debug,sky1-audss=debug` the drivers' lines came back (scmi's clock and CPPC writes, the supply endings, the audio block's words), `board-test` passed, and `log.dropped` was 0 in 387 lines. A boot with everything at debug (`croi.log=debug`) has not been tried.
- The merge gate, at be3f99fc: brimstone's host targets and the amd64 (21) and arm64 (23) tests the change risks passed, and the board's default `board-test` (108 checks) with `log.dropped` 0 and 303 debuglog lines, BTI's warnings 72 of them.

Slice 7 (BTI's repeats):

- Of the three warnings only one repeated for one BTI: a BTI without an IOMMU said at each ending supply that its DMA can't be stopped, so mali's, bound to seven, said it seven times a power cut. It says it once, with the pins it keeps; the kernel's `supply` self-test ends two supplies of one BTI and counts one.
- The other two were already once for a BTI: the creation's `no-IOMMU BTI ... for process ...`, a trust record for each device without an IOMMU (37 distinct ones in a board boot, which the survey counted as repeats), and `went with <n> quarantined PMTs`, which has its count. The owner then asked for the noise to go: a line that has been said isn't said again.
- A BTI without an IOMMU is recorded as a warning once a boot, the later ones at DEBUG. The C test's check for one such record (`usertest.c`) moved to the kernel's `supply` self-test.
- `went with <n> quarantined PMTs` is not written where the same BTI's abort line already gave n pins.
- `Launcher.stop` waits (up to 2 s) to see every service end, so the `exited` lines no longer depend on timing, and the ends its own kill made are DEBUG.
- On the board, at the first commits of the branch: BTI's warnings went from 72 lines to 15 (1 trust record, 4 of the abort, 10 with quarantined PMTs), and with the launcher at DEBUG every service's end is reported at shutdown (17 `exited` lines, against 5 to 14 after `shutting down` in six earlier board logs, where `Launcher.stop` queued its supervisor's end right after killing the job). The first board gate there (a2f4a582) failed one check on vpu-test's H.264 encoder, the roadmap's known issue 11, which isn't this slice's; its fix went to main first (c401d370).
- Gate (merged 4aad6a1b): at a0b56c0f brimstone's `vx test --changed amd64 arm64` (DmaLifeCheckTests and LaunchTests; 17 tests on amd64 and 16 on arm64; man and hardware checks) and the board's `board-test` (108 checks, `log.dropped` 0, 235 debuglog lines, 15 of them BTI's) passed.

After slice 7, the C tests' and UIGPU's lines (gl-test, vulkan-test, compose-test):

- A tier 1 C test reports through `user/tier1/report.h`, section 4's form in C: a passing check and a note are DEBUG, the first failure prints the last 128 of them at ERROR, and the end is one summary line. UIGPU's check notes through the shared report.
- At dc980fd8 brimstone's host targets and the amd64 (14) and arm64 (13) tests the change risks passed, and the board's `board-test` (108 checks, `log.dropped` 0): 174 debuglog records, against 238 before (vulkan-test 36 to 1, gl-test 24 to 4, compose-test 14 to 5).
- The first board boot with everything at debug (`croi.log=debug`), at the same commit: `board-test` passed (108 checks), `log.dropped` 0 and no drop notices in 2096 records (2354 console lines), ending 31.4 s after boot against 17.7 s at the default level. Pacing held it, the self-tests' lines included.

Slice 8 (`CROI_DEBUG`):

- The option is on by default; `amd64-release`, `arm64-release` and `rv64-release` turn it off. It reaches the kernel, the tier 0 floor and Sys, tier 1's Sys and the hosted Sys (always on there). Behind it: `Log.debug` and `Log.trace`'s bodies, and pacing. A release process whose `LOG` asks below INFO starts at INFO, and the kernel clamps its own level and says so once. The tier 1 C tests' notes are not behind it: they are tests, which slice 9 and the release image's list leave out.
- `boot-release` is the release tree's one test: the loader, the kernel and boot-log's image, asked for `croi.log=debug`, which must report INFO. `vx ci` builds that much of each arch's release and boots it; `vx test --changed` does it where a row names the new check `release`.
- `vx bench` and `vx bench --zircon` build and boot the amd64 release (owner's answer 2), but for the `full` profile (and, from slice 9, `services`), which boots the debug build: its self-tests and suites are debug-only from slice 9, and its `debuglog` suite already fails in a release (it wants DEBUG and pacing). So the budgets only the self-tests report are judged on the debug build. `--compare` with a commit from before the preset builds that one as `amd64`. `bench/history` is not yet re-recorded.
- On the arm64 release tree whole, `boot-lean`, `boot-launch`, `boot-cpu`, `boot-tracker` and `boot-swift-hello` passed; `boot-smoke` fails in the `debuglog` suite, as said.
- At 502dba2e brimstone's host targets, the amd64 (29) and arm64 (30) tests the change risks and both arches' `boot-release` passed, and the board's `board-test` (108 checks, `log.dropped` 0, 174 debuglog records).
- Tier 1's three scripts work in the tree that runs them (`CROI_TREE`), so a release tree has its own sysroot, standard library and shared runtime.

Slice 9 (the self-tests behind it):

- 9a: the 27 `*SelfTest*` files, `Main.swift`'s fourteen inline boot tests, `Smp.swift`'s SMP test and the `croi.test=` parser are in `kernel/Kernel/Tests/`. Production calls `KernelTests`: ten calls along the boot and two questions (whether anything is tested, whether the debugging syscalls are allowed). `kernel/Kernel/Release/Stages.swift` is the empty form. `Random.selfTest`, the ChaCha20 known answer every boot checks, stays: it is a production check.
- 9b: `usertest.S`, the C test's flat binary and the two Swift test programs the kernel carries (now `kernel/testprograms.S`, split from `userprogram.S`) are built only in a debug build.
- 9c: the one test verb found is zhouyi's: `ctl`'s `noop` (npu-test sends it) and `probe` (nothing does). They and the segment MMU probes are in `drivers/accel/zhouyi/debug/` (`Tests/` would be the host tests' `tests/` on a Mac), with `release/Verbs.swift` the empty form, so a release has no `ctl`. xhci's `poll`, dptx's `train` and rge's `speed` are controls a person writes, not verbs only a test sends, and stay.
- 9d: `cmake/CheckNoSelfTests.cmake` fails a release kernel's link that holds a `...SelfTest` symbol or a carried test program; run against the debug kernel it fails. `cmake/CheckKernelSize.cmake`, at the same link, is the size budget (`docs/performance.md`, "Size"): the stripped file at most 800 KiB on amd64 and arm64 and 768 KiB on rv64. Measured when set: arm64 752,072 bytes (debug 2,612,512), amd64 739,808 (debug 2,506,008, from slice 8's tree), rv64 715,320 (debug 3,181,976), so the margins are 9% to 11%. It is a link check and not `vx loc`'s, which counts the sources and runs before a release is built.
- 9b saved nothing in the release image: once 9a had removed the code that used them, `--gc-sections` was already dropping the carried programs' sections (the release ELF went from 5,835,232 to 5,835,064 bytes). It saves their build.
- A release allows the debugging syscalls with `croi.debug_syscalls=on`, as a debug build does (section 2; the owner, 2026-12-05), and `boot-release` writes a process's memory to show it. The test hooks stay refused there however it is booted: null's `test` (reboot, eviction, the kernel key's signature) and `TEST_PANIC`. So `launch-test`'s page-cache checks, which evict through a test hook, fail on a release, and `vx bench` boots `services` on the debug build too and judges the `fs.`, `node.`, `services.` and `crypto.` budgets there.
- The test hooks themselves (`TestHooks`, `Reclaim.testHook`) are still in their production files, unreachable in a release.
- Not done: section 8's allow list for a release bootfs. Nothing builds an installed system's image from a release tree yet.
- Reading section 8's "a release image has no `m2`" as the installed image: the release tree still builds the boots with `bin/m2`, which `vx bench` and `--zircon` need.
- At 27d60614 brimstone's host targets, the amd64 (29) and arm64 (30) tests the change risks and both arches' `boot-release` passed, and the board's `board-test` (108 checks, `log.dropped` 0, `npu-test` 25 checks through the moved verbs). The release kernels measured 739,808 bytes on amd64 and 752,072 on arm64 there.
- The bench's boots of the release tree were tried once on brimstone at 27d60614 (every profile booted; nothing recorded, and its timings, on a shared machine, are not evidence). It had no `tracker.list_100k`: slices 3 and 4 had made nine `budget` lines of the test programs DEBUG, by printing them with `note`, against section 4; the branch `budget-lines` prints them again and adds a host check. `services.rss` read higher than in the history of 2026-10-24 and has not been compared with main.

Beside the slices, a suite's checks (`user/test/swift/Suite.swift`) follow section 4 in their own form: a check that passes is silent, with no DEBUG echo, since every suite runs at `LOG=debug`; one that fails says the values the suite noted and then one ERROR line `swift: FAILED: file:line: what`, with got and want for a value. The kernel looks for leftovers (processes, address spaces, objects, futex records) after each suite, so a leak names its suite.

## What is there

**The path.** A user program's `print` goes through putchar into the floor's `Stdout` (D49,
`system/sys/floor/Stdout.swift`): a program its parent gave stdio writes into its stdout ring; any other
program writes each line as one `debuglog_write` (syscall 111) record. The kernel writes its own lines through
`KernelLog.write` (nine call sites, in `Object/Dma.swift` and a few others) and the self-tests through the console
directly. All of it lands in the debuglog ring (D38: overwrite mode, 512 slots of 256 bytes, at most 216 bytes
of text), which `dlog-dumper` copies to the UART as `[sssss.mmm] pid:tid> text`, and prints
`[dlog: n records dropped]` when it was lapped.

**What a record already has.** `croi_log_record_t` (`kernel/include/log.h`, Zircon's layout) carries
`severity` (TRACE 0x10, DEBUG 0x20, INFO 0x30, WARNING 0x40, ERROR 0x50, FATAL 0x60) and `flags`. Two things
waste it: `debuglog_write` stores `CROI_LOG_INFO` for every user record (`DebugLog.swift`, syscall 111; its
`options` may carry only `CROI_LOG_LOCAL`), and the dumper neither prints nor filters on it. The kernel's
`KernelLog.write(severity)` is used with WARNING six times and INFO three times, and the ring and the console
ignore the difference.

**Switches that exist.** `croi.test=` (D125) decides what a boot tests, at run time; `croi.debug_syscalls=on`
gates the debugging syscalls; `croi.show_memory=`, `croi.watchdog=` and a few more are one-off. There is no
level, no build-time elision, and one build type per arch (CMakePresets: RelWithDebInfo, `-Osize`).

**What a board run prints** (the Orange Pi 6 Plus, board-test with the VP9 branch,
`vp9-board.log`, 1726 lines in 17.4 s; 279 of them are firmware's before the kernel starts, 1448 are the
debuglog's):

| Measure | Value |
|---|---|
| Records printed | 1448, 156,629 bytes (108 bytes a line) |
| Records dropped | 679 in 18 `[dlog:` lines (two of them, 227 and 320, at the GPU test's compile and probe burst) |
| Records written | about 2127, about 230 KB |
| Serial capacity | 115200 baud, 8N1: 11.5 KB/s, so 200 KB in the 17.4 s |
| Offered load | 230 KB / 17.4 s = 13.2 KB/s: more than the line carries |
| Ring | 512 records, about 55 KB: 4.8 s of the line |

So the ring is not too small: the line is too slow for what is offered, and every extra slot only delays
the drop. Volume has to fall below the line's rate by a margin, and bursts above 512 records need pacing.

Printed lines by source (the sample's own counts; "bytes" are console bytes):

| Source | Lines | Bytes | Of which |
|---|---|---|---|
| board-test | 640 | 66,952 | 91 `ok:` check lines; 549 status and detail lines it prints from drivers' files |
| vpu-test | 310 | 33,888 | 94 `ok:`; 216 detail (`encoder` 85, `device` 36, `vp9` 20, `caps` 20, ...) |
| gpu-test | 90 | 12,825 | 3 `ok:`; 68 `probe`, 10 `compiled`, ... |
| launcher | 81 | 5,280 | 50 are the status listing printed twice (`launcher: ` plus two spaces) |
| bti (kernel) | 70 | 8,077 | 37 + 21 + 12 repeats of three warnings |
| loinnir-test | 62 | 9,804 | 31 `ok:` |
| scmi | 43 | 2,748 | per-clock and per-CPPC "done" lines |
| devmgr | 29 | 2,364 | acpi summary and bind lines |
| npu-test | 15 | 1,907 | per-interrupt chain dumps |
| xhci, cdns-i2c, cdns-gpio, linlon, dptx, net, mali, ... | about 60 | about 6,000 | status lines once each |

Self-tests, as they live today:

| Where | What | Size | Gate today |
|---|---|---|---|
| `kernel/Kernel/**/*SelfTest*.swift` | the kernel's self-tests (scheduler, deadline, mutex, ports, process, supply, SMMU, aspace, VMOs, trace, PMU, shootdown, ...), 26 files | 4,701 of 40,915 lines of kernel Swift (11.5%) | run time: `croi.test=` (D125); compiled into every kernel |
| `kernel/Kernel/Main.swift`, `Smp.swift` | boot checks between boot stages (16 `SelfTests.*` branches, `pmmSelfTest`, ...) | in the same files as boot | run time |
| `user/test/usertest.c` | the C user test, embedded in the kernel image (`usertest.S`) and started by it | 4,113 lines | run time; closed to additions (D20, D21) |
| `user/test/swift/*Suite.swift` | 25 files of suites run by `ProgramSelfTest.runSuites` | 5,243 lines | run time; a program the kernel starts |
| `user/m2` | the kernel's bench program (`bin/m2`) | a program | in the test images; the board image already filters it out (`kernel/CMakeLists.txt`, `_board_entries` EXCLUDE) |
| 31 `*-test` programs (`board-test`, `vpu-test`, `gpu-test`, `npu-test`, `loinnir-test`, ...) | each checks one area on its own bootfs entry | programs | separate programs; images pick them (`bootfs-board*`) |
| drivers | `zhouyi`'s `ctl probe` and `ctl noop` (`drivers/accel/zhouyi/Probes.swift`, `Main.swift:145-155`), the status text those append (the "driver's own run" lines), `mali`'s and `vpu`'s ping and answers steps | a file and a verb in a production driver | none: shipped |
| `devmgr` | `power` and `ctl` (CPU level, a GPU power cycle) used by board-test | a real control, not a test | none |

The test programs are already separate programs and the board image already leaves some of them out; the
kernel's tests, the embedded C test and a driver's test verbs are the ones that ship.

## The decision

### 1. Every record has a severity, set by the writer; the console shows INFO and above

Reuse the record's `severity`; add nothing to the ABI's size. `debuglog_write`'s `options` word carries the
flags in its low byte (`CROI_LOG_FLAGS_MASK`, today `CROI_LOG_LOCAL`); the severity takes bits 8 to 15 (0 means
INFO, as every caller sends today). No new syscall (the audit's 91 stays). The kernel's `KernelLog.write`
already passes one.

- The floor gets `Log`: `Log.error`, `.warning`, `.info`, `.debug`, `.trace`, each taking the line (an
  autoclosure, so that a filtered or compiled-out line costs nothing), in `system/sys/floor`, over the same
  `Stdout` line writer. `print` stays: it is INFO on stdout, which tests and tools match on. A program with
  a stdout ring has no severity per line (a ring carries bytes, D46); the program that relays them (rc, the
  console) is a process like any other and writes INFO.
- The dumper prints WARNING and above with the letter after the tid: `[00012.055] 00000:00000 W> bti: ...`,
  `E>` for ERROR and FATAL. INFO and below keep `pid:tid>`, so every match on today's lines still holds.
  Slice 1 audits the readers of that format (`tools/qemu.sh`, `vx bench`, the boot tests, board-test's
  judge) before WARNING lines change.
- The console level defaults to INFO: TRACE and DEBUG records never reach the serial line unless asked.
  Filtering happens at the writer (the kernel's `DebugLog.write`, the floor for user programs): a record
  below the level is not written, so it takes no slot. The ring, the dumper and the panic tail (D191) keep
  their one format.
- A repeat of the same record (BTI's three warnings printed 37, 21 and 12 times) is a bug in the writer, not
  a feature of the dumper: a writer says it once, with a count, as `KernelLog` does for others.

Rejected: a severity in the text (`"warning: "` prefixes, which tools would parse and writers would forget); a
second ring for detail (principle 1: the debuglog is the one ring); a console filter in the dumper alone
(the records would still take slots and cause the drops this decision is about).

### 2. One build switch, `CROI_DEBUG`; a release build compiles out detail, self-tests and test verbs

One CMake option `CROI_DEBUG` (a Swift `-D CROI_DEBUG` and a C `-DCROI_DEBUG` through the places
`cmake/CroiUser.cmake` already forwards defines). When it is on: TRACE and DEBUG records are compiled in,
the kernel's self-tests and the embedded C test are linked, the test hooks (null's `test`, `TEST_PANIC`)
answer, and drivers install their test-only ctl verbs. When it is off, none of that exists in the image, and
the test hooks are refused. The debugging syscalls (writing a process's memory, the debug registers,
single-step) are not tests: both builds allow them with `croi.debug_syscalls=on`. They are how a machine's
owner looks at what it runs (the owner, 2026-12-05).

- **Presets.** The existing `amd64`, `arm64` and `rv64` presets keep `RelWithDebInfo` and `-Osize` and
  turn `CROI_DEBUG` on: they are the builds `vx test`, board-test and the boot tests use, so nothing they
  judge changes. New `amd64-release`, `arm64-release` and `rv64-release` presets turn it off; they are what
  an installed system is built from (V6g's stick). "Debug" does not mean `-Onone`: the optimiser and the
  symbols are the same, so a debug build behaves as the release does except for the code behind the switch.
- **How the code is kept out.** `#if CROI_DEBUG` inside `Log.debug` and `Log.trace` (one place) removes the
  call and its closure. Everything else is kept out by file, not by `#if` in the middle of a function
  (section 8): a directory the CMake list adds only when the switch is on, behind an interface that has
  one stub for the release. `cmake/CheckNoSelfTests.cmake` (in the family of `CheckNoArc` and
  `CheckNoOptionSet`) fails a release link that still has a `SelfTest` or `usertest` symbol, so the
  isolation is enforced, not hoped for.
- **What it must not change.** Debug-only code observes: it may add lines and add test entry points, never
  change a state, an ordering or a branch a production path takes. A release build is tested by a boot
  (`boot-release`: to `launcher.until` with the budgets' lines printed and `userboot: ... exited with 0`) in
  every arch's `vx ci`, so a release that boots differently fails there.
- Budgets (principle 13) are always on: a `budget name=...` line is an always-level line in both builds
  (section 4). Which build judges them is for the owner (question 2).

Rejected: Swift `#if` per component (a dozen spellings of one decision, none checked); two kernels from one
tree by `-Onone` (changes timing, and what tests judge); a runtime-only switch (what `croi.test=` is today:
the code ships and costs size and review surface).

### 3. One run-time knob: `croi.log=`, carried to every process by its environment

The kernel command line takes `croi.log=<level>[,<component>=<level>...]`, for example
`croi.log=info,vpu=debug,kernel=trace`. Its default is `info`. In a release build the levels debug and trace
are accepted and clamped to info, with one line saying so.

- **The kernel** reads it for its own records (`kernel=`, the level of `KernelLog`).
- **Every program** gets it by the path the environment already takes (D81; userboot gets the command
  line's words as its environment, and the launcher serves `/env`): the launcher sets `LOG` in a program's
  environment to the level the list gives its name (its manifest name, `vpu`, `board-test`), else the
  default. The floor reads `LOG` once at start. A driver that must change it restarts, as the launcher
  restarts anything.
- Principle 1: this reuses the command line (D125's `croi.test=` style) and `/env`; it adds no ctl verb to any
  driver and no `/dev/log`. A level that changes without a restart is not offered; a board boots in seconds
  and a boot entry (D204) can carry the line.

Rejected: a `log` ctl in each driver (N copies of one verb, each to be paged and tested); a `/dev/log` control
node (a second state to keep in step with the process's own); a syscall to set a level (the audit's 91, and
a level is policy).

### 4. Tests print failures, summaries and budgets; the passing detail is debug-level, and a failure dumps it

Today every check prints `name: ok: text` (board-test 91, vpu-test 94, loinnir-test 31) and then each
test prints what it learned. Each test program has its own copy of `check` (`board-test/Main.swift:27`,
`vpu-test/native/Main.swift:19`, and others).

- **One shared test report** in a small library the test programs link (`user/test`'s side, not the floor):
  `Test.check(condition, name)`, `Test.note(line)`, `Test.finish(name)`. `check` records the name and the
  result; a passing check prints at DEBUG, a failing one at ERROR as `name: FAILED: text`. `note` keeps the
  line in a bounded buffer (the last 128 lines, in the process: no allocation after start) and prints it at
  DEBUG. On the first failure the buffer is printed, at ERROR, before the failing line; on later failures
  only the failing line. `finish` prints one INFO line, `name: passed N checks` or `name: FAILED n of N
  checks`, and exits with the code the callers already judge. A run that fails therefore still shows what
  it was doing, and a run that passes shows one line.
- **Always at INFO or above**: the `FAILED` lines, the summary, `budget name=...` lines (vx bench), devmgr's
  `bound`, the launcher's `started` and `exited with` lines (QEMU's `--test` waits for
  `userboot: bin/launcher exited with 0`, and board runs judge the exit code), and every WARNING and ERROR.
  The boot tests and `vx bench` keep working because nothing they match on is detail.
- `vx test --verbose` and `vx boot ... croi.log=debug` give the old output, for a person reading a run.

Rejected: leaving `ok:` lines at INFO and shortening them (still 91 + 94 + 31 lines of nothing a person acts
on); printing the buffer on every run (the volume again); the check in the floor (a test helper does not
belong in the one runtime every program links).

### 5. The drops: volume first, then pacing for runs; the ring and the baud rate stay

The arithmetic above says 13.2 KB/s offered against 11.5 KB/s carried. The ledger's removals (the inventory
below) take the sample from about 2127 records to about 700 and about 230 KB to about 75 KB: 4.3 KB/s, a
third of the line.

- That leaves bursts: a test can write more than 512 records in a millisecond (gpu-test's 227 and 320). The
  floor already can see how far the dumper is: `CROI_INFO_DEBUGLOG` (`written`, `printed`), which m2's trace
  export paces itself by. A program started with `log.pace` in its environment (the launcher sets it in a
  debug build, for every program) checks every 32 lines and waits until `written - printed` is under 384
  before its next write. The kernel never waits: its writers (interrupt context among them) are unchanged,
  and D38's "the producer never waits" holds.
- A new always-on budget, `log.dropped` (value: records dropped in the boot, limit 0) is printed with the
  other budgets by the launcher's end, from the dumper's count, so a run that dropped something says so on
  one line a tool can read, and `vx bench` rules (`tools/bench/lib/Rules.swift`) and the boot tests fail on
  it. Every drop in a test boot was a hidden check; now it is a failure (principle 13: every promise is a
  budget with a running check).
- **Rejected for now**: a bigger ring (the line's 11.5 KB/s drains 55 KB in 4.8 s whatever the ring; a ring
  of 2048 only moves the point of loss, and costs 384 KiB more of contiguous memory); a faster UART (the
  board's firmware and its adapter set 115200; the Mac and brimstone captures depend on it); backpressure
  in the kernel (a second behaviour for the ring, against D38).

### 6. Driver status is read on demand, not printed

Principle 19: every service describes itself in its status file. board-test's `print("board-test: \(h):
\(l)")` for each driver's status (`Main.swift:503`), for devmgr (`:67`), iommu (`:79`), disks (`:90`, `:201`),
power (`:267`, `:394`), net (`:137`) and audio (`:546`) makes the console carry 549 lines the files already
hold.

- board-test prints a driver's status only when a check about that driver failed, at ERROR, with the failing
  check (the shared report's buffer does it) and at DEBUG otherwise. Nothing is lost: after any board run
  the same text is `cat /svc/*/status` over the link (V2's exit test, D103), which is where a person reads it.
- A status file stays what it is. A driver's one start-up line (`xhci: ... up`) is INFO; its per-port,
  per-clock, per-CPPC-register lines move to the status file or to DEBUG (inventory).
- The launcher's status listing, printed at start and at exit (`Main.swift:225`, `:238`, 50 lines of 81),
  is the same file: it is printed once, at exit, and only on a failed exit; at DEBUG otherwise.

### 7. Migration: a table and slices that each land and test on their own

The ledger of the top talkers. "Always" is kept at INFO and above (or a budget line); "info" is one line a
component prints when it comes up; "debug" is DEBUG-level; "remove" goes.

| Source (file:lines) | Lines in the sample | Category | Becomes |
|---|---|---|---|
| `services/board-test/Main.swift:503` per-driver status | about 400 (zhouyi 62, scmi 37, vpu 36, mali 36, xhci 135, linlon 19, dptx 13, i2c 35, ...) | debug, and error on a failed check | read the status file; printed at ERROR for a failing check |
| `services/board-test/Main.swift:27-31` `ok:` | 91 | debug | the shared report; summary line |
| `services/board-test/Main.swift:67, 79, 90, 201, 267, 394, 546, 137` devmgr, iommu, disks, power, audio, net | 106 | debug | same |
| `drivers/video/vpu/native/Main.swift:19` `ok:` and `:129` details | 94 + 216 | debug | the shared report |
| `drivers/gpu/tests/native/*` (`Ceiling.swift` 33 prints, `Textured.swift` 24, `Main.swift` 14, probes) | 90 | debug (3 `ok:`: the same) | the shared report |
| `graphics/loinnir/tests/native/*` | 62 (31 `ok:`) | debug | the shared report |
| `drivers/accel/tests/native/Main.swift` (npu-test) | 15 | debug | the shared report |
| `system/launch/launcher/Main.swift:225, 238` | 50 of 81 | debug; once, at ERROR, on a failed exit | status read on demand |
| `kernel/Kernel/Object/Dma.swift:186, 294, 533` bti warnings | 70 | warning, said once per BTI with a count | one line each |
| `drivers/power/scmi/Main.swift:234, 250, 295` per-clock and per-CPPC | 43 | debug; failures stay | status file |
| `drivers/devmgr/Main.swift:546` acpi summary | 29 | info (one line) and debug | one line |
| drivers' start-up lines (xhci, cdns-i2c, cdns-gpio, linlon, dptx, net, mali, ...) | about 60 | info (one line each) | unchanged, with the severity |
| `userboot:`, `launcher: started`, `exited with`, `budget name=` | 8 | always | unchanged |
| `memory-pressure: ...` and other kernel notices | few | info or warning, with the severity | |
| 31 `ok:`-style check lines of the other `*-test` programs (usb, display, disk, tls, kit, ...) | a boot's worth | debug | the shared report |

By the numbers, the sample's 1448 lines become about 120: about 40 start-up and milestone lines, 9
summaries, the budget lines, and the warnings.

Slices, in order, each small enough to land and run alone:

1. **Severity.** `debuglog_write` takes the severity in `options` bits 8-15; `Log` in the floor; the dumper
   prints `W>`/`E>` and filters by the level; `croi.log=` is parsed and `kernel=` applied. The `debuglog`
   suite (D38's checks) gets the severity round trip; readers of the line format are audited first; pages:
   the debuglog pages, the boot options' page. Nothing in the output changes at INFO.
2. **The environment's `LOG`.** The launcher sets it per program; the floor reads it. Test: a program prints
   at each level under three `croi.log=` lines.
3. **The shared test report.** One library; move `board-test` and `vpu-test` first (the two biggest), then
   `gpu-test`, `loinnir-test`, `npu-test`. Each move is one program and its manifest; `vx test --changed`
   covers it. A failing check shows the buffer (a test with a deliberate failure, in the suite).
4. **Status files instead of dumps.** board-test (`:503` and the rest), the launcher's listing.
5. **Pacing and `log.dropped`.** The floor's pace check; the budget line and its rule in
   `tools/bench/lib/Rules.swift`; a board run's `[dlog:` count is zero. This is the slice that proves the
   volume work.
6. **The drivers' own chatter**, one driver at a time (scmi, xhci, devmgr, mali, cdns-*, linlon, dptx): one
   line at INFO, the rest at DEBUG or in the status file.
7. **BTI's repeats**: once per BTI, with a count.
8. **`CROI_DEBUG`.** The option; the release presets; `Log.debug` compiled out; `boot-release` in `vx ci`.
   Nothing else is behind the switch yet, so the first release image is the same code with less logging.
9. **The self-tests behind it** (section 8's slices).

### 8. The self-tests are separate sources, linked only into a debug build

The owner's second request. The kernel's tests are 11.5% of its source in files that sit among the code
they test and are reached by `SelfTests.boot` branches in `Main.swift` and `Smp.swift`; the C test is embedded
in the kernel; a driver's tests are verbs and probes in the production file. A release image should have
none of it.

**What stays in production.** A bring-up step a driver needs to know its hardware works (mali's `ping`,
vpu's firmware answering, zhouyi's `probe` at attach: they are steps of `status`, D207's and D208's start-up
reports), the status files (principle 19), budgets, and the kernel's cheap invariants that a panic needs
(`precondition`, the no-ARC link check). `devmgr`'s `power` and `ctl` are real controls, not tests, and stay
(board-test is a client of them). A test is code that exists to be run by a test, or a verb only a test
sends.

**How they are isolated**, one rule: **a test is in its own file or directory, behind an interface that has a
real and an empty form, and the CMake source list picks the form.** No `#if CROI_DEBUG` in the middle of a
function, except the one in `Log.debug`.

- **Kernel.** The 26 `*SelfTest*.swift` files move to `kernel/Kernel/Tests/` (a directory, so that the
  risk map `docs/risk.tsv` and `vx loc` see them as one unit). `Main.swift` and `Smp.swift` call
  `KernelTests.stage(.afterPmm)`, `.beforeScheduler`, ... (named stages, one call each, 16 today). In a
  debug build `Tests/Stages.swift` runs the tests the stage names (`SelfTests.configure` and D125's
  `croi.test=` unchanged); in a release build `Release/Stages.swift` has the same enum with empty bodies, which
  the optimiser deletes. `croi.test=` in a release is ignored with one line. The embedded C test
  (`usertest.S`, `usertest.bin`) is added to the kernel's sources only when the switch is on.
- **Programs.** The suites (`user/test/swift`) and the `*-test` programs are programs already, separate from
  what they test; they stay where they are. They are never in a release bootfs: the release image list is
  the board's EXCLUDE regex turned into an allow list, so a new test program cannot reach it by omission.
- **Drivers.** A driver's test-only verbs and probes move to `Tests/` beside it
  (`drivers/accel/zhouyi/Probes.swift` and the `noop` and `probe` branches of the `ctl` write handler,
  `Main.swift:145-155`); the driver calls `DebugVerbs.install(tree, device)`, a function with a real form in
  the debug build and an empty one in the release. The driver's `tests/` directories (the host tests under
  SwiftPM) are not the production target and do not change.
- **A check enforces it**: `cmake/CheckNoSelfTests.cmake` (section 2). A new test goes in the directory or the
  CMake check fails the release link. `vx test --check` (D88) learns the new paths from `docs/risk.tsv`.

**How the tests get the test build.** `vx test`, `vx ci`, board-test's image (`bootfs-board`, the ESP
`board-test`) and every boot test use the existing presets, which are the debug builds, so they judge the
same bytes they judge today. `vx ci` adds each arch's `-release` preset: it builds, passes
`boot-release`, passes `CheckNoSelfTests`, and its image size is a new budget (principle 13): the release
kernel is the debug one less its tests, so the size budget starts with the difference measured in the
slice. The installed system (V6g) and `vx install` use `-release`. A release image has no `board-test`, no
`m2`, no `croi.test=`; the board's QEMU and hardware runs are on debug images, as now.

**Slices:**
- 9a. Kernel: move the 26 files to `Tests/`, the named stages, the empty release form. The debug build
  compiles the same files, so nothing changes under test. `kernel/CMakeLists.txt` picks the directory.
- 9b. The C test: `usertest.S` is added only in a debug build.
- 9c. zhouyi's `Probes.swift` and its `ctl` verbs; then the other drivers that have a test verb (a grep for
  verbs that no production client sends: this slice starts with it and lists them).
- 9d. `CheckNoSelfTests.cmake`, the release presets in `vx ci`, `boot-release`, the size budget.

### Pages and the manual (D86)

Each slice carries its pages in the same commit: the debuglog and `debuglog_write` pages (severity),
the page that lists the kernel command line (`croi.log=`), a page on logging for writers (levels and what
each means: ERROR is a failure someone must act on, WARNING a degradation, INFO a state change a person
reading a boot wants, DEBUG detail), and test(6)'s page for the shared report (a test prints failures and a
summary). Pages do not say which milestone added them.

## For the owner (answered 2026-12-04: each as recommended)

1. **The console's default level is INFO, so a release boot prints each driver's one line and the
   milestones (about 40 lines).** The alternative is WARNING (a silent boot; a driver's "up" line is in
   `status` anyway). I recommend INFO: a person watching a boot on a board wants to see it progress, and the
   volume is a tenth of today's.
2. **Which build judges the budgets.** I recommend the release build, since the promise is for what ships,
   and that `vx bench` moves to `-release` once slice 8 exists, with `bench/history` re-recorded then (one
   quiet-machine run, recorded in the open). Until then the debug (today's) build judges, and debug-only
   code stays off the budgeted paths. The alternative is to keep judging the debug build and run the release
   as a smoke test only: no re-record, but a budget could pass on code that is not what ships.
3. **A level changes at a restart, not live.** `croi.log=` and `/env` reach a driver when it starts. If you
   want to turn a driver's detail on in a running system without a reboot (for a field problem), that needs a
   per-process control; I would add it as one `/svc/<name>/log` file written by the floor in every program,
   not by each driver, and not before a case needs it.
4. **Pacing makes a debug run slower when it is bursting, never a release one.** The floor waits in a test
   build only. If you would rather a lost record never be waited for, the `log.dropped` budget still fails
   the run and the test gets rerun on fewer lines; I recommend waiting, because a failed check that is
   hidden is worse than a slow one.
5. **WARNING and ERROR lines get a letter in the console's prefix** (`pid:tid W>`). Any tool that matches
   `pid:tid> ` exactly misses them; slice 1 audits the tools, but if you know of one outside the tree
   (a capture script on the Mac) tell me.
6. **The release presets are three more rows in a CI that is already near its time limits.** `vx ci` builds
   each arch's release kernel and boots it once. I estimate one more boot and one more kernel link a
   host (about 2 to 3 minutes of the 5 an arch may take); say so if the budget cannot take it, and the
   release job moves to the milestone's exit (D88) instead.

## What comes after

- Slice 1 first: nothing in a boot's output changes at INFO, and everything after depends on it.
- A `vx log` on a running system: a reader of the ring that filters by level, process and component, as
  `log -f` (D38) did, for people; it is a client of the severity this decision adds, not a mechanism of its
  own.
- When V10's native applications log, they use `Log` with their manifest name as the component, and need
  nothing more.
- The user-visible half of the severity (a record's component as a field instead of the text's prefix) is
  left alone: a record's `pid` names the process, and the launcher knows the name; a tool that wants the
  component joins the two.
