cmake_minimum_required(VERSION 3.29)

if(NOT CMAKE_TOOLCHAIN_FILE)
  message(FATAL_ERROR "Configure with a preset, e.g. `cmake --preset amd64`")
endif()

project(vectraos LANGUAGES C ASM Swift)

set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

# The one build switch (D209): detail records, pacing and, from slice 9, the
# tests. The -release presets turn it off; a release is the same optimised
# build less what is behind it. Swift sees -D CROI_DEBUG, C -DCROI_DEBUG.
option(CROI_DEBUG "Build the debug code (D209)" ON)
set(CROI_DEBUG_SWIFT)
if(CROI_DEBUG)
  set(CROI_DEBUG_SWIFT -D CROI_DEBUG)
  add_compile_definitions(CROI_DEBUG)
endif()

# vx (Package.swift, SwiftPM) runs the build steps (elf2efi, mkbootfs).
# Every build asks SwiftPM for it, which is a
# no-op when it is current; steps that use it rerun only when it changed.
find_program(CROI_SWIFT swift REQUIRED)
set(VX ${CMAKE_SOURCE_DIR}/.build/debug/vx)
add_custom_target(vx
  COMMAND ${CROI_SWIFT} build --product vx
  # @IPCLibrary's plugin (IPCMacros), for the user programs that expand it
  # (croi_user_sys, croi_user_program IPC): building IPC builds it.
  COMMAND ${CROI_SWIFT} build --target IPC
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR}
  BYPRODUCTS ${VX} ${CMAKE_SOURCE_DIR}/.build/debug/IPCMacros
  COMMENT "Building vx and IPCMacros (SwiftPM)")
set(CROI_IPC_PLUGIN ${CMAKE_SOURCE_DIR}/.build/debug/IPCMacros)

if(NOT DEFINED CROI_EDK2_DIR AND NOT EXISTS /usr/share/edk2)
  include(cmake/Edk2.cmake)  # Homebrew's QEMU: its flat images in qemu.sh's layout
endif()
set(CROI_EDK2_DIR /usr/share/edk2 CACHE PATH "edk2 firmware images for QEMU")
set(CROI_CMDLINE "" CACHE STRING "Kernel command line words every ESP's \\croi\\cmdline begins with")
set(CROI_CPU_PEERS "" CACHE STRING "Other nodes' public keys (hex, ;-separated) the board's cpu images answer, beside the terminal's")
if(CROI_CMDLINE STREQUAL "croi.test=1")  # the default before croi.test= named tests (D125)
  set(CROI_CMDLINE "" CACHE STRING "Kernel command line words every ESP's \\croi\\cmdline begins with" FORCE)
endif()
set(CROI_TESTS "all" CACHE STRING
    "What the self-test ESPs test (croi.test=, D125: all, groups, suites); empty boots them as production does")
if(CROI_TESTS)
  set(_tests " croi.test=${CROI_TESTS}")
endif()
set(CROI_USERBOOT_NEXT "bin/m2" CACHE STRING "The bootfs program userboot starts (userboot.next=)")
set(CROI_USERBOOT_SHUTDOWN "poweroff" CACHE STRING
    "What userboot does once that program exits (userboot.shutdown=: poweroff, reboot, or empty to idle)")
if(CROI_USERBOOT_SHUTDOWN)
  set(_shutdown " userboot.shutdown=${CROI_USERBOOT_SHUTDOWN}")
endif()
set(CROI_QEMU ${CMAKE_SOURCE_DIR}/tools/qemu.sh)

# Common ld.lld flags: static PIE, nothing implicit, unused sections dropped.
set(CROI_LINK_FLAGS
  -static -pie --no-dynamic-linker -ztext -znoexecstack
  -zmax-page-size=4096 -zseparate-loadable-segments
  --gc-sections --orphan-handling=error --build-id=sha1)

include(cmake/CroiImage.cmake)

add_subdirectory(lib/rt)
add_subdirectory(lib/handoff)
add_subdirectory(lib/fmt)
add_subdirectory(lib/pagetables)
add_subdirectory(lib/acpi)
add_subdirectory(lib/crashlog)
add_subdirectory(lib/quiesce)
add_subdirectory(lib/fdt)
add_subdirectory(lib/dtacpi)
add_subdirectory(lib/bootentry)
add_subdirectory(lib/bootslot)
add_subdirectory(lib/elf)
add_subdirectory(kernel)
add_subdirectory(boot)

# The devicetrees of this arch's DT boards (D154): each platform in
# docs/hardware/support.tsv whose devicetree column names a source in
# firmware/dts, compiled by vx dtc into the ESP's dtb/<vendor>/<board>.dtb,
# where the loader picks the one firmware's tree names.
file(READ ${CMAKE_SOURCE_DIR}/docs/hardware/support.tsv _support)
string(REPLACE ";" "," _support "${_support}")  # notes, not list separators
string(REPLACE "\n" ";" _support "${_support}")
file(GLOB_RECURSE _dts_sources CONFIGURE_DEPENDS ${CMAKE_SOURCE_DIR}/firmware/dts/*)
set(_dtbs)
set(_dtb_copies)
foreach(_row IN LISTS _support)
  string(REPLACE "\t" ";" _f "${_row}")
  list(LENGTH _f _n)
  if(_n LESS 14)
    continue()
  endif()
  list(GET _f 1 _kind)
  list(GET _f 3 _arch)
  list(GET _f 12 _tree)
  if(NOT _kind STREQUAL "platform" OR NOT _arch STREQUAL CROI_ARCH OR _tree STREQUAL "-")
    continue()
  endif()
  get_filename_component(_vendor ${_tree} DIRECTORY)
  get_filename_component(_vendor ${_vendor} NAME)
  get_filename_component(_board ${_tree} NAME_WE)
  set(_dtb ${CMAKE_BINARY_DIR}/dtb/${_vendor}/${_board}.dtb)
  add_custom_command(OUTPUT ${_dtb}
    COMMAND ${CMAKE_COMMAND} -E make_directory ${CMAKE_BINARY_DIR}/dtb/${_vendor}
    COMMAND ${VX} dtc ${CMAKE_SOURCE_DIR}/firmware/dts/${_tree} -I ${CMAKE_SOURCE_DIR}/firmware/dts/include
            --cc ${CMAKE_C_COMPILER} -o ${_dtb}
    DEPENDS ${_dts_sources} vx ${VX}
    COMMENT "Compiling the devicetree ${_vendor}/${_board}")
  list(APPEND _dtbs ${_dtb})
  list(APPEND _dtb_copies
    COMMAND ${CMAKE_COMMAND} -E make_directory ${CMAKE_BINARY_DIR}/esp/dtb/${_vendor}
    COMMAND ${CMAKE_COMMAND} -E copy_if_different ${_dtb} ${CMAKE_BINARY_DIR}/esp/dtb/${_vendor}/)
  list(APPEND _dtb_release_copies
    COMMAND ${CMAKE_COMMAND} -E make_directory ${CMAKE_BINARY_DIR}/esp-release/dtb/${_vendor}
    COMMAND ${CMAKE_COMMAND} -E copy_if_different ${_dtb} ${CMAKE_BINARY_DIR}/esp-release/dtb/${_vendor}/)
endforeach()
add_custom_target(dtbs DEPENDS ${_dtbs})

# EFI system partition layout, served to QEMU as a virtual FAT drive.
set(CROI_ESP_DIR ${CMAKE_BINARY_DIR}/esp)
file(CONFIGURE OUTPUT ${CMAKE_BINARY_DIR}/cmdline
     CONTENT "${CROI_CMDLINE}${_tests} userboot.next=${CROI_USERBOOT_NEXT}${_shutdown}\n")
add_custom_target(esp ALL
  COMMAND ${CMAKE_COMMAND} -E make_directory ${CROI_ESP_DIR}/EFI/BOOT ${CROI_ESP_DIR}/croi
  COMMAND ${CMAKE_COMMAND} -E copy_if_different
          $<TARGET_PROPERTY:loader-efi,CROI_EFI_FILE> ${CROI_ESP_DIR}/EFI/BOOT/${CROI_EFI_BOOT_NAME}
  COMMAND ${CMAKE_COMMAND} -E copy_if_different
          $<TARGET_FILE:kernel> ${CROI_ESP_DIR}/croi/kernel.elf
  COMMAND ${CMAKE_COMMAND} -E copy_if_different
          ${CMAKE_BINARY_DIR}/cmdline ${CMAKE_BINARY_DIR}/bootfs.img ${CROI_ESP_DIR}/croi/
  ${_dtb_copies}
  DEPENDS loader-efi kernel bootfs dtbs
  COMMENT "Assembling EFI system partition")

add_custom_target(run
  COMMAND ${CROI_QEMU} ${CROI_ARCH} ${CROI_ESP_DIR} ${CMAKE_BINARY_DIR}/qemu ${CROI_EDK2_DIR}
  DEPENDS esp USES_TERMINAL)

# An ESP of its own, esp-<name>: the kernel's, with `cmdline` after
# CROI_CMDLINE and, given BOOTFS, kernel/CMakeLists.txt's <bootfs>.img;
# ALL builds it by default.
function(croi_esp name cmdline)
  cmake_parse_arguments(_e "ALL" "BOOTFS" "" ${ARGN})
  set(_esp ${CMAKE_BINARY_DIR}/esp-${name})
  file(CONFIGURE OUTPUT ${CMAKE_BINARY_DIR}/cmdline-${name} CONTENT "${CROI_CMDLINE} ${cmdline}\n")
  set(_all)
  set(_copy)
  if(_e_ALL)
    set(_all ALL)
  endif()
  if(_e_BOOTFS)
    set(_copy COMMAND ${CMAKE_COMMAND} -E copy ${CMAKE_BINARY_DIR}/${_e_BOOTFS}.img ${_esp}/croi/bootfs.img)
  endif()
  add_custom_target(esp-${name} ${_all}
    COMMAND ${CMAKE_COMMAND} -E copy_directory ${CROI_ESP_DIR} ${_esp}
    COMMAND ${CMAKE_COMMAND} -E copy ${CMAKE_BINARY_DIR}/cmdline-${name} ${_esp}/croi/cmdline
    ${_copy})
  add_dependencies(esp-${name} esp ${_e_BOOTFS})
endfunction()
# The cpu images' ESPs (D77): the launcher and every service, a cpu
# server among them (kernel/CMakeLists.txt's bootfs-cpu*.img). run-cpu is
# vx boot --cpu's, the node's port 17019 on localhost's; boot-cpu, below,
# boots the tests' one.
croi_esp(cpu "userboot.next=bin/launcher croi.debug_syscalls=on" BOOTFS bootfs-cpu)
# The desktop's ESPs (D107): kernel/CMakeLists.txt's bootfs-desktop*.img,
# the launcher run with Radharc. run-desktop is vx boot --desktop's;
# boot-desktop, below, runs desktop-test to its end.
croi_esp(desktop "userboot.next=bin/launcher croi.debug_syscalls=on" BOOTFS bootfs-desktop)
add_custom_target(run-desktop
  COMMAND ${CROI_QEMU} ${CROI_ARCH} ${CMAKE_BINARY_DIR}/esp-desktop ${CMAKE_BINARY_DIR}/qemu ${CROI_EDK2_DIR}
  DEPENDS esp-desktop USES_TERMINAL)
add_custom_target(run-cpu
  COMMAND ${CROI_QEMU} --forward 17019:17019 ${CROI_ARCH} ${CMAKE_BINARY_DIR}/esp-cpu ${CMAKE_BINARY_DIR}/qemu ${CROI_EDK2_DIR}
  DEPENDS esp-cpu USES_TERMINAL)

enable_testing()
# Boot tests wait for userboot to report that the program it started from
# bootfs exited cleanly (userboot starts after the kernel's self-tests and
# "boot complete"); with userboot.shutdown= (K10e) QEMU must then exit by
# itself (--exits), except where the run is inspected at that point.
set(CROI_BOOT_DONE "userboot: ${CROI_USERBOOT_NEXT} exited with 0")
if(CROI_USERBOOT_SHUTDOWN)
  set(CROI_EXITS --exits)
endif()
# Boots through the loader into the kernel, which reports and idles; the
# kernel's self-test draws a pattern on the framebuffer and reads it back.
add_test(NAME boot-smoke
  COMMAND ${CROI_QEMU} --test "${CROI_BOOT_DONE}"
          ${CROI_ARCH} ${CROI_ESP_DIR} ${CMAKE_BINARY_DIR}/qemu ${CROI_EDK2_DIR})
set_tests_properties(boot-smoke PROPERTIES TIMEOUT 120)

# The statuses the user suites saw in that boot are ones recorded for the
# arch (tests/syscall-statuses): a new one is a change of the ABI.
if(CROI_DEBUG)
  set_tests_properties(boot-smoke PROPERTIES FIXTURES_SETUP smoke-boot)
  add_test(NAME syscall-statuses
    COMMAND ${CMAKE_COMMAND} -DLOG=${CMAKE_BINARY_DIR}/qemu/console.log
            -DALLOWED=${CMAKE_SOURCE_DIR}/tests/syscall-statuses/${CROI_ARCH}.txt
            -DHEADER=${CMAKE_SOURCE_DIR}/user/include/croi/syscall.h
            -P ${CMAKE_SOURCE_DIR}/cmake/CheckSyscallStatuses.cmake)
  set_tests_properties(syscall-statuses PROPERTIES FIXTURES_REQUIRED smoke-boot)
endif()

if(CROI_ARCH STREQUAL amd64)
  # No TSC-deadline mode: timers fall back to local APIC one-shot mode.
  add_test(NAME boot-smoke-apic-oneshot
    COMMAND ${CROI_QEMU} --test "${CROI_BOOT_DONE}" ${CROI_EXITS}
            ${CROI_ARCH} ${CROI_ESP_DIR} ${CMAKE_BINARY_DIR}/qemu-apic-oneshot ${CROI_EDK2_DIR}
            -cpu max,-tsc-deadline)
  set_tests_properties(boot-smoke-apic-oneshot PROPERTIES TIMEOUT 120)

  # AMD-Vi instead of VT-d (QEMU takes one IOMMU at a time): the IOMMU
  # self-test's line, which a skipped test wouldn't print (K12b).
  add_test(NAME boot-amd-iommu
    COMMAND ${CROI_QEMU} --iommu amd --test "iommu:  AMD-Vi:"
            ${CROI_ARCH} ${CROI_ESP_DIR} ${CMAKE_BINARY_DIR}/qemu-amd-iommu ${CROI_EDK2_DIR})
  set_tests_properties(boot-amd-iommu PROPERTIES TIMEOUT 120)
  # AMD-Vi with XT (K12g): 128-bit interrupt remapping entries, x2APIC
  # destinations (boot-amd-iommu has the 32-bit ones).
  add_test(NAME boot-amd-iommu-xt
    COMMAND ${CROI_QEMU} --iommu amd-xt --test "iommu:  AMD-Vi:"
            ${CROI_ARCH} ${CROI_ESP_DIR} ${CMAKE_BINARY_DIR}/qemu-amd-iommu-xt ${CROI_EDK2_DIR})
  set_tests_properties(boot-amd-iommu-xt PROPERTIES TIMEOUT 120)
endif()

# The baseline (D51-D53): a CPU at it boots, with every program compiled
# to assume it, and the loader refuses one below it, naming what's missing
# (boot/Loader/Baseline.swift).
set(_baseline_cpu_amd64 IvyBridge)
set(_baseline_cpu_arm64 cortex-a76)
set(_baseline_cpu_rv64 rva22s64)
set(_below_cpu_amd64 Westmere)
set(_below_cpu_arm64 cortex-a72)
set(_below_cpu_rv64 rv64,zba=false)
add_test(NAME boot-baseline
  COMMAND ${CROI_QEMU} --test "${CROI_BOOT_DONE}" ${CROI_EXITS}
          ${CROI_ARCH} ${CROI_ESP_DIR} ${CMAKE_BINARY_DIR}/qemu-baseline ${CROI_EDK2_DIR}
          -cpu ${_baseline_cpu_${CROI_ARCH}})
set_tests_properties(boot-baseline PROPERTIES TIMEOUT 120)
add_test(NAME boot-below-baseline
  COMMAND ${CROI_QEMU} --test "baseline: no "
          ${CROI_ARCH} ${CROI_ESP_DIR} ${CMAKE_BINARY_DIR}/qemu-below-baseline ${CROI_EDK2_DIR}
          -cpu ${_below_cpu_${CROI_ARCH}})
set_tests_properties(boot-below-baseline PROPERTIES TIMEOUT 120)

# The loader's boot entry (D187): six boots of the loader alone on one
# firmware variable store, a request on its ESP each; the entry is added,
# found by a later boot, reused and moved, the firmware's own entries kept.
add_test(NAME boot-entry
  COMMAND ${CMAKE_SOURCE_DIR}/boot/tests/boot-entry.sh ${CROI_QEMU} ${CROI_ARCH}
          $<TARGET_PROPERTY:loader-efi,CROI_EFI_FILE> ${CROI_EFI_BOOT_NAME}
          ${CMAKE_BINARY_DIR}/qemu-entry ${CROI_EDK2_DIR})
set_tests_properties(boot-entry PROPERTIES TIMEOUT 300)

# Self-tests off, as Todhchai boots (K9f): user space must still come up.
set(_esp_lean ${CMAKE_BINARY_DIR}/esp-lean)
croi_esp(lean "userboot.next=${CROI_USERBOOT_NEXT}${_shutdown} croi.debug_syscalls=on" ALL)
add_test(NAME boot-lean
  COMMAND ${CROI_QEMU} --test "${CROI_BOOT_DONE}" ${CROI_EXITS}
          ${CROI_ARCH} ${_esp_lean} ${CMAKE_BINARY_DIR}/qemu-lean ${CROI_EDK2_DIR})
set_tests_properties(boot-lean PROPERTIES TIMEOUT 120)

# The stuck report (croi.watchdog_limit=): bin/wedge never ends, and 6 s into
# the boot the console must name its waiting thread. Neither QEMU machine has
# a watchdog, so the machine isn't reset: the report is all there is.
croi_esp(stuck "userboot.next=bin/wedge croi.watchdog_limit=6" ALL)
add_test(NAME boot-stuck
  COMMAND ${CROI_QEMU} --test "\"wedge-port\": blocked in port_wait on port" --timeout 60
          ${CROI_ARCH} ${CMAKE_BINARY_DIR}/esp-stuck ${CMAKE_BINARY_DIR}/qemu-stuck ${CROI_EDK2_DIR})
set_tests_properties(boot-stuck PROPERTIES TIMEOUT 90)

if(CROI_ARCH STREQUAL rv64)
  # Firmware with only a devicetree, as the Orange Pi RV2's U-Boot (D51):
  # the loader makes the ACPI tables from it (lib/dtacpi), and the kernel
  # and user space run on them. Lean: the tables describe no PCI and no
  # devices, which the drivers suite needs (intro(8)'s BUGS).
  add_test(NAME boot-devicetree
    COMMAND ${CROI_QEMU} --no-acpi --test "${CROI_BOOT_DONE}" ${CROI_EXITS}
            ${CROI_ARCH} ${_esp_lean} ${CMAKE_BINARY_DIR}/qemu-devicetree ${CROI_EDK2_DIR})
  set_tests_properties(boot-devicetree PROPERTIES TIMEOUT 120)
  # devmgr on the same firmware (D154): the tree in the boot data read as
  # a bus, each of its devices in devmgr's status (bin/dt-test).
  croi_esp(devicetree-bus "userboot.next=bin/launcher${_shutdown} launcher.until=dt-test" BOOTFS bootfs-devicetree ALL)
  add_test(NAME boot-devicetree-bus
    COMMAND ${CROI_QEMU} --no-acpi --test "userboot: bin/launcher exited with 0" ${CROI_EXITS}
            ${CROI_ARCH} ${CMAKE_BINARY_DIR}/esp-devicetree-bus ${CMAKE_BINARY_DIR}/qemu-devicetree-bus ${CROI_EDK2_DIR})
  set_tests_properties(boot-devicetree-bus PROPERTIES TIMEOUT 180)
endif()

# A bootfs program's own boot (V2): userboot starts bin/<name> instead of
# m2, self-tests off, and the test passes when it exits with 0. Words after
# the name go on the command line (userboot passes them to the program as
# its environment).
function(croi_boot_program_test test name)
  list(JOIN ARGN " " _extra)
  if(_extra)
    set(_extra " ${_extra}")
  endif()
  croi_esp(${test} "userboot.next=bin/${name}${_shutdown} croi.debug_syscalls=on${_extra}" ALL)
  add_test(NAME boot-${test}
    COMMAND ${CROI_QEMU} --test "userboot: bin/${name} exited with 0" ${CROI_EXITS}
            ${CROI_ARCH} ${CMAKE_BINARY_DIR}/esp-${test} ${CMAKE_BINARY_DIR}/qemu-${test} ${CROI_EDK2_DIR})
  set_tests_properties(boot-${test} PROPERTIES TIMEOUT 120)
endfunction()
# Sys over the kernel (bin/sys-test), dlopen (bin/dl-test), IPC
# (bin/ipc-test), Node (bin/node-test) and a trace session
# (bin/trace-test), whose export vx trace collect then reads from the
# boot's console (qemu.sh keeps it).
croi_boot_program_test(sys sys-test)
croi_boot_program_test(dl dl-test)
croi_boot_program_test(ipc ipc-test)
croi_boot_program_test(node node-test)
croi_boot_program_test(acpi acpi-test)
croi_boot_program_test(pci pci-test)
# A device's interrupt from user mode (bin/irq-test): arm64; on virt, edu's
# INTx as the DSDT's _PRT routes it (on a board, a spare PL011).
if(CROI_ARCH STREQUAL arm64)
  croi_boot_program_test(irq irq-test)
endif()
# Warm boot (D101): bin/warmboot-test warm-boots into this build's kernel
# (bootfs-warmboot.img holds it) with the same bootfs, and its second boot
# exits 0.
croi_esp(warmboot "userboot.next=bin/warmboot-test${_shutdown} croi.debug_syscalls=on" BOOTFS bootfs-warmboot ALL)
add_test(NAME boot-warmboot
  COMMAND ${CROI_QEMU} --test "userboot: bin/warmboot-test exited with 0" ${CROI_EXITS}
          ${CROI_ARCH} ${CMAKE_BINARY_DIR}/esp-warmboot ${CMAKE_BINARY_DIR}/qemu-warmboot ${CROI_EDK2_DIR})
set_tests_properties(boot-warmboot PROPERTIES TIMEOUT 120)
# The launcher (V2's item 4): bootfs's manifests, run until bin/launch-test
# ends; it exits with its code.
croi_boot_program_test(launch launcher launcher.until=launch-test)
# The TLS 1.3 client (D190) against `openssl s_server` on the host: bin/tls-test
# dials 10.0.2.100's 4433 to 4435, which QEMU relays to three servers the
# script starts on these host ports (three per arch) and stops. No openssl
# on the host, no test: it fails, as a missing reference would be a hole.
set(_tls_port_amd64 28100)
set(_tls_port_arm64 28104)
set(_tls_port_rv64 28108)
croi_esp(tls "userboot.next=bin/launcher${_shutdown} croi.debug_syscalls=on launcher.until=tls-test" BOOTFS bootfs-tls ALL)
add_test(NAME boot-tls
  COMMAND ${CMAKE_SOURCE_DIR}/system/tls/tests/boot-tls.sh ${CROI_QEMU} ${_tls_port_${CROI_ARCH}} ${CROI_ARCH}
          ${CMAKE_BINARY_DIR}/esp-tls ${CMAKE_BINARY_DIR}/qemu-tls ${CROI_EDK2_DIR} ${CMAKE_SOURCE_DIR}/system/tls/tests/pki)
set_tests_properties(boot-tls PROPERTIES TIMEOUT 240)
# The board images (kernel/CMakeLists.txt's bootfs-board*.img): bootfs-board run until
# bin/board-test ends: esp-board is the Orange Pi 6 Plus's, rebooting into
# its own OS when done; boot-board runs it in QEMU, which keeps it working.
if(CROI_ARCH STREQUAL arm64)
  croi_esp(board "userboot.next=bin/launcher userboot.shutdown=reboot croi.halt_on_panic=false launcher.until=board-test"
    BOOTFS bootfs-board)
  croi_esp(board-test "userboot.next=bin/launcher${_shutdown} launcher.until=board-test" BOOTFS bootfs-board ALL)
  # The same, wedged on purpose (bin/wedge never ends): the kernel ends the run
  # with croi.watchdog_limit=, after its stuck report, by the watchdog's reset.
  croi_esp(board-wedge "userboot.next=bin/launcher userboot.shutdown=reboot croi.halt_on_panic=false launcher.until=wedge croi.watchdog_limit=150"
    BOOTFS bootfs-board-wedge)
  # The board's V3 link: its cpu server for this terminal, running for good.
  croi_esp(board-cpu "userboot.next=bin/launcher croi.debug_syscalls=on croi.halt_on_panic=false"
    BOOTFS bootfs-board-cpu)
  # The same with the panic warm boot (D191): a forced panic goes into the next kernel, whose
  # record crashd publishes (docs/kernel/design/boot.md, "The panic record").
  croi_esp(board-cpu-panic "userboot.next=bin/launcher croi.debug_syscalls=on croi.panic=warmboot"
    BOOTFS bootfs-board-cpu)
  # glmark2 started by userboot, in QEMU (glmark2(8)): built on request, not a test.
  if(TARGET bootfs-glmark2)
    croi_esp(glmark2 "userboot.next=bin/glmark2-es2-vectraos${_shutdown} croi.debug_syscalls=on" BOOTFS bootfs-glmark2)
  endif()
  # glmark2 off-screen on the board, rebooting into its own OS when done.
  if(TARGET bootfs-board-glmark2)
    croi_esp(board-glmark2 "userboot.next=bin/launcher userboot.shutdown=reboot croi.halt_on_panic=false launcher.until=glmark2-offscreen"
      BOOTFS bootfs-board-glmark2)
  endif()
  if(TARGET bootfs-board-glmark2-window)
    croi_esp(board-glmark2-window "userboot.next=bin/launcher userboot.shutdown=reboot croi.halt_on_panic=false launcher.until=glmark2-window"
      BOOTFS bootfs-board-glmark2-window)
  endif()
  # vkmark on the board (vkmark(8)), off-screen and in a window of Radharc's, rebooting into its own OS when done.
  if(TARGET bootfs-board-vkmark)
    croi_esp(board-vkmark "userboot.next=bin/launcher userboot.shutdown=reboot croi.halt_on_panic=false launcher.until=vkmark-offscreen"
      BOOTFS bootfs-board-vkmark)
    croi_esp(board-vkmark-window "userboot.next=bin/launcher userboot.shutdown=reboot croi.halt_on_panic=false launcher.until=vkmark-window"
      BOOTFS bootfs-board-vkmark-window)
    croi_esp(board-vkmark-two "userboot.next=bin/launcher userboot.shutdown=reboot croi.halt_on_panic=false launcher.until=vkmark-window"
      BOOTFS bootfs-board-vkmark-two)
  endif()
  # The Vulkan CTS on the board (vk-cts(8)), its smoke cases; board-shards.sh puts each shard's list in its bootfs.
  if(TARGET bootfs-board-vkcts)
    croi_esp(board-vkcts "userboot.next=bin/launcher userboot.shutdown=reboot croi.halt_on_panic=false launcher.until=vkcts"
      BOOTFS bootfs-board-vkcts)
  endif()
  # A Kit window drawn on the GPU, on the board (kit-gpu-test(8)): Radharc on the display, the test in a window of it,
  # until it ends, then rebooting into the board's own OS.
  if(TARGET bootfs-board-kit-gpu)
    croi_esp(board-kit-gpu "userboot.next=bin/launcher userboot.shutdown=reboot croi.halt_on_panic=false launcher.until=kit-gpu-test"
      BOOTFS bootfs-board-kit-gpu)
  endif()
  # The board's desktop: Radharc on its display, and the cpu server.
  croi_esp(board-desktop "userboot.next=bin/launcher croi.debug_syscalls=on croi.halt_on_panic=false"
    BOOTFS bootfs-board-desktop)
  # The desktop until its memory is read, 45 s in, then back to the board's own
  # OS: vx bench's second image (desktop.rss).
  croi_esp(board-idle "userboot.next=bin/launcher userboot.shutdown=reboot croi.debug_syscalls=on croi.halt_on_panic=false launcher.until=desktop-memory"
    BOOTFS bootfs-board-idle)
  add_test(NAME boot-board
    COMMAND ${CROI_QEMU} --test "userboot: bin/launcher exited with 0" ${CROI_EXITS}
            --nvme ${CMAKE_BINARY_DIR}/qemu-board/nvme.img --usb
            ${CROI_ARCH} ${CMAKE_BINARY_DIR}/esp-board-test ${CMAKE_BINARY_DIR}/qemu-board ${CROI_EDK2_DIR})
  set_tests_properties(boot-board PROPERTIES TIMEOUT 180)
endif()
# cpu (D77): the tests' terminal (services/cpu/tests/boot-cpu.sh) calls the
# node's cpu server with vx cpu, through a port of its own for each arch,
# and runs rc there, which tier 1 builds.
get_property(_tier1_built GLOBAL PROPERTY CROI_TIER1_PROGRAMS)
if(_tier1_built)
  croi_esp(cpu-test "userboot.next=bin/launcher croi.debug_syscalls=on" BOOTFS bootfs-cpu-test ALL)
  set(_cpu_port_amd64 27019)
  set(_cpu_port_arm64 27020)
  set(_cpu_port_rv64 27021)
  add_test(NAME boot-cpu
    COMMAND ${CROI_QEMU} --test "cpu: listening on" --forward ${_cpu_port_${CROI_ARCH}}:17019 --timeout 240
            --then "${CMAKE_SOURCE_DIR}/services/cpu/tests/boot-cpu.sh ${VX} ${_cpu_port_${CROI_ARCH}} ${CMAKE_BINARY_DIR}/qemu-cpu ${CMAKE_BINARY_DIR}/kernel/plumber.elf ${CROI_ARCH} $<TARGET_FILE:kernel> ${CMAKE_BINARY_DIR}/bootfs-cpu-test.img"
            ${CROI_ARCH} ${CMAKE_BINARY_DIR}/esp-cpu-test ${CMAKE_BINARY_DIR}/qemu-cpu ${CROI_EDK2_DIR})
  set_tests_properties(boot-cpu PROPERTIES TIMEOUT 300)
  # A cold boot keeps /data (D105): the cpu image twice on one virtio disk.
  set(_persist_port_amd64 27022)
  set(_persist_port_arm64 27023)
  set(_persist_port_rv64 27024)
  add_test(NAME boot-persist
    COMMAND ${CMAKE_SOURCE_DIR}/services/cpu/tests/boot-persist.sh ${VX} ${CROI_QEMU} ${_persist_port_${CROI_ARCH}}
            ${CROI_ARCH} ${CMAKE_BINARY_DIR}/esp-cpu-test ${CMAKE_BINARY_DIR}/qemu-persist ${CROI_EDK2_DIR})
  set_tests_properties(boot-persist PROPERTIES TIMEOUT 300)
  # Restart and Shut down (launcher(8)'s `machine`, which Deskbar's menu
  # holds): the cpu image resets and powers off at once after a write, and
  # finds the files after, its volume clean.
  set(_power_port_amd64 27040)
  set(_power_port_arm64 27041)
  set(_power_port_rv64 27042)
  add_test(NAME boot-power
    COMMAND ${CMAKE_SOURCE_DIR}/services/cpu/tests/boot-power.sh ${VX} ${CROI_QEMU} ${_power_port_${CROI_ARCH}}
            ${CROI_ARCH} ${CMAKE_BINARY_DIR}/esp-cpu-test ${CMAKE_BINARY_DIR}/qemu-power ${CROI_EDK2_DIR})
  set_tests_properties(boot-power PROPERTIES TIMEOUT 300)
  # An encrypted volume unlocked at the console's prompt (D153): the cpu
  # image on a disk vx disk --encrypt makes, its keys typed through the
  # monitor.
  set(_unlock_port_amd64 27028)
  set(_unlock_port_arm64 27029)
  set(_unlock_port_rv64 27030)
  add_test(NAME boot-unlock
    COMMAND ${CMAKE_SOURCE_DIR}/services/cpu/tests/boot-unlock.sh ${VX} ${CROI_QEMU} ${_unlock_port_${CROI_ARCH}}
            ${CROI_ARCH} ${CMAKE_BINARY_DIR}/esp-cpu-test ${CMAKE_BINARY_DIR}/qemu-unlock ${CROI_EDK2_DIR})
  set_tests_properties(boot-unlock PROPERTIES TIMEOUT 300)
  # And by a swarm member, nothing typed (D153): two cpu images, the
  # member's unlock port relayed to the node; three ports each, from these.
  set(_swarm_unlock_port_amd64 27031)
  set(_swarm_unlock_port_arm64 27034)
  set(_swarm_unlock_port_rv64 27037)
  add_test(NAME boot-swarm-unlock
    COMMAND ${CMAKE_SOURCE_DIR}/services/cpu/tests/boot-swarm-unlock.sh ${VX} ${CROI_QEMU}
            ${_swarm_unlock_port_${CROI_ARCH}} ${CROI_ARCH} ${CMAKE_BINARY_DIR}/esp-cpu-test
            ${CMAKE_BINARY_DIR}/qemu-swarm-unlock ${CROI_EDK2_DIR})
  set_tests_properties(boot-swarm-unlock PROPERTIES TIMEOUT 300)
  # Crash records (D191): the cpu image on a disk, a program crashes, the kernel
  # panics on purpose and the machine resets (croi.halt_on_panic=false); the
  # records are read through a cpu session (services/crashd/tests/boot-crash.sh).
  croi_esp(crash-test "userboot.next=bin/launcher croi.debug_syscalls=on croi.halt_on_panic=false" BOOTFS bootfs-cpu-test ALL)
  set(_crash_port_amd64 27046)
  set(_crash_port_arm64 27047)
  set(_crash_port_rv64 27048)
  add_test(NAME boot-crash
    COMMAND ${CMAKE_SOURCE_DIR}/services/crashd/tests/boot-crash.sh ${VX} ${CROI_QEMU} ${_crash_port_${CROI_ARCH}}
            ${CROI_ARCH} ${CMAKE_BINARY_DIR}/esp-crash-test ${CMAKE_BINARY_DIR}/qemu-crash ${CROI_EDK2_DIR})
  set_tests_properties(boot-crash PROPERTIES TIMEOUT 300)
  # The same panic with croi.panic=warmboot: no reset, the next kernel from RAM (D191).
  croi_esp(crash-warm-test "userboot.next=bin/launcher croi.debug_syscalls=on croi.panic=warmboot" BOOTFS bootfs-cpu-test ALL)
  set(_crash_warm_port_amd64 27043)
  set(_crash_warm_port_arm64 27044)
  if(NOT CROI_ARCH STREQUAL rv64)  # a warm boot is amd64's and arm64's
    add_test(NAME boot-crash-warm
      COMMAND ${CMAKE_SOURCE_DIR}/services/crashd/tests/boot-crash-warm.sh ${VX} ${CROI_QEMU} ${_crash_warm_port_${CROI_ARCH}}
              ${CROI_ARCH} ${CMAKE_BINARY_DIR}/esp-crash-warm-test ${CMAKE_BINARY_DIR}/qemu-crash-warm ${CROI_EDK2_DIR})
    set_tests_properties(boot-crash-warm PROPERTIES TIMEOUT 300)
  endif()
  # Hot reload (hotreload(2), D122): the tests' terminal reloads minimal's
  # frame in minimal-hot through vx reload (sdk/tests/hot/boot-reload.sh).
  set(_reload_port_amd64 27025)
  set(_reload_port_arm64 27026)
  set(_reload_port_rv64 27027)
  add_test(NAME boot-reload
    COMMAND ${CROI_QEMU} --test "cpu: listening on" --forward ${_reload_port_${CROI_ARCH}}:17019 --timeout 240
            --then "${CMAKE_SOURCE_DIR}/sdk/tests/hot/boot-reload.sh ${VX} ${_reload_port_${CROI_ARCH}} ${CMAKE_BINARY_DIR}/qemu-reload ${CMAKE_BINARY_DIR}"
            ${CROI_ARCH} ${CMAKE_BINARY_DIR}/esp-cpu-test ${CMAKE_BINARY_DIR}/qemu-reload ${CROI_EDK2_DIR})
  set_tests_properties(boot-reload PROPERTIES TIMEOUT 300)
  # The developer loop (vx-install(1), D188): the tests' terminal puts two
  # programs, tier 0 and tier 1, on the node's volume with vx install,
  # starts them with arguments and installs a changed build over each
  # (sdk/tests/install/boot-devloop.sh).
  set(_devloop_port_amd64 27049)
  set(_devloop_port_arm64 27050)
  set(_devloop_port_rv64 27051)
  add_test(NAME boot-devloop
    COMMAND ${CROI_QEMU} --test "cpu: listening on" --forward ${_devloop_port_${CROI_ARCH}}:17019 --timeout 240
            --then "${CMAKE_SOURCE_DIR}/sdk/tests/install/boot-devloop.sh ${VX} ${_devloop_port_${CROI_ARCH}} ${CMAKE_BINARY_DIR}/qemu-devloop ${CMAKE_BINARY_DIR}"
            ${CROI_ARCH} ${CMAKE_BINARY_DIR}/esp-cpu-test ${CMAKE_BINARY_DIR}/qemu-devloop ${CROI_EDK2_DIR})
  set_tests_properties(boot-devloop PROPERTIES TIMEOUT 300)
endif()
# A launcher boot (bootfs-<name>-test.img) run until bin/<UNTIL> ends
# (<name>-test unless said): boot-<name> passes when the launcher exits
# with 0. OPTIONS go to qemu.sh, QEMU to QEMU.
function(croi_launcher_test name)
  cmake_parse_arguments(_t "" "UNTIL;TIMEOUT" "OPTIONS;QEMU" ${ARGN})
  if(NOT _t_UNTIL)
    set(_t_UNTIL ${name}-test)
  endif()
  if(NOT _t_TIMEOUT)
    set(_t_TIMEOUT 240)
  endif()
  croi_esp(${name}-test "userboot.next=bin/launcher${_shutdown} croi.debug_syscalls=on launcher.until=${_t_UNTIL}"
    BOOTFS bootfs-${name}-test ALL)
  # qemu.sh's own limit is the test's, less its last 10 s to report in:
  # its default 90 s was a time bound a loaded host passed (boot-venus took
  # 74 to 90 s), where only a hang should fail.
  math(EXPR _t_qemu_limit "${_t_TIMEOUT} - 10")
  add_test(NAME boot-${name}
    COMMAND ${CROI_QEMU} --test "userboot: bin/launcher exited with 0" --timeout ${_t_qemu_limit} ${CROI_EXITS} ${_t_OPTIONS}
            ${CROI_ARCH} ${CMAKE_BINARY_DIR}/esp-${name}-test ${CMAKE_BINARY_DIR}/qemu-${name} ${CROI_EDK2_DIR}
            ${_t_QEMU})
  set_tests_properties(boot-${name} PROPERTIES TIMEOUT ${_t_TIMEOUT})
endfunction()
# Log levels (D209): the launcher gives bin/log-test the level the kernel command line's `croi.log=`
# names for it, which its floor reads from LOG; it checks the debuglog's ring and says which level it
# ran at. The default is INFO; a bare level is every program's; a component's own beats it.
function(croi_log_test name cmdline level)
  croi_esp(${name} "userboot.next=bin/launcher${_shutdown} croi.debug_syscalls=on launcher.until=log-test ${cmdline}"
    BOOTFS bootfs-log-test ALL)
  add_test(NAME boot-${name}
    COMMAND ${CROI_QEMU} --test "log-test: passed at ${level}" --timeout 110 ${CROI_EXITS}
            ${CROI_ARCH} ${CMAKE_BINARY_DIR}/esp-${name} ${CMAKE_BINARY_DIR}/qemu-${name} ${CROI_EDK2_DIR})
  set_tests_properties(boot-${name} PROPERTIES TIMEOUT 120)
endfunction()
croi_log_test(log "" info)
croi_log_test(log-debug "croi.log=info,log-test=debug" debug)
croi_log_test(log-component "croi.log=debug,log-test=warning" warning)
# The release build (D209, the -release presets): the one boot its tree
# tests, which asks for debug and gets INFO. Its ESP is the loader, the
# kernel and that boot's image, without the tree's main one, so that `vx ci`
# builds no more than the boot needs (not tier 1).
if(NOT CROI_DEBUG)
  set(_esp ${CMAKE_BINARY_DIR}/esp-release)
  file(CONFIGURE OUTPUT ${CMAKE_BINARY_DIR}/cmdline-release CONTENT
       "${CROI_CMDLINE} userboot.next=bin/launcher${_shutdown} launcher.until=log-test croi.log=debug croi.debug_syscalls=on\n")
  add_custom_target(esp-release ALL
    COMMAND ${CMAKE_COMMAND} -E make_directory ${_esp}/EFI/BOOT ${_esp}/croi
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
            $<TARGET_PROPERTY:loader-efi,CROI_EFI_FILE> ${_esp}/EFI/BOOT/${CROI_EFI_BOOT_NAME}
    COMMAND ${CMAKE_COMMAND} -E copy_if_different $<TARGET_FILE:kernel> ${_esp}/croi/kernel.elf
    COMMAND ${CMAKE_COMMAND} -E copy_if_different ${CMAKE_BINARY_DIR}/cmdline-release ${_esp}/croi/cmdline
    COMMAND ${CMAKE_COMMAND} -E copy_if_different ${CMAKE_BINARY_DIR}/bootfs-log-test.img ${_esp}/croi/bootfs.img
    ${_dtb_release_copies}
    COMMENT "Assembling the release boot's EFI system partition")
  add_dependencies(esp-release loader-efi kernel dtbs bootfs-log-test)
  add_test(NAME boot-release
    COMMAND ${CROI_QEMU} --test "log-test: passed at info" --timeout 110 ${CROI_EXITS}
            ${CROI_ARCH} ${_esp} ${CMAKE_BINARY_DIR}/qemu-release ${CROI_EDK2_DIR})
  set_tests_properties(boot-release PROPERTIES TIMEOUT 120)
endif()
# vx icount (docs/kernel/design/user.md): the loader, the kernel and a bootfs
# holding bin/icount alone, which userboot starts. Not a test image: the kernel
# runs no self-tests (no croi.test=) and the command line has no
# croi.debug_syscalls=, so the system calls it counts are production's. The boot
# only checks that the bench's own checks pass; its counts are vx icount's.
if(CROI_ARCH STREQUAL arm64)
  set(_esp_icount ${CMAKE_BINARY_DIR}/esp-icount)
  file(CONFIGURE OUTPUT ${CMAKE_BINARY_DIR}/cmdline-icount CONTENT
       "${CROI_CMDLINE} userboot.next=bin/icount${_shutdown}\n")
  add_custom_target(esp-icount ALL
    COMMAND ${CMAKE_COMMAND} -E make_directory ${_esp_icount}/EFI/BOOT ${_esp_icount}/croi
    COMMAND ${CMAKE_COMMAND} -E copy_if_different
            $<TARGET_PROPERTY:loader-efi,CROI_EFI_FILE> ${_esp_icount}/EFI/BOOT/${CROI_EFI_BOOT_NAME}
    COMMAND ${CMAKE_COMMAND} -E copy_if_different $<TARGET_FILE:kernel> ${_esp_icount}/croi/kernel.elf
    COMMAND ${CMAKE_COMMAND} -E copy_if_different ${CMAKE_BINARY_DIR}/cmdline-icount ${_esp_icount}/croi/cmdline
    COMMAND ${CMAKE_COMMAND} -E copy_if_different ${CMAKE_BINARY_DIR}/bootfs-icount.img ${_esp_icount}/croi/bootfs.img
    COMMENT "Assembling the instruction counts' EFI system partition")
  add_dependencies(esp-icount loader-efi kernel bootfs-icount)
  add_test(NAME boot-icount
    COMMAND ${CROI_QEMU} --test "userboot: bin/icount exited with 0" ${CROI_EXITS}
            ${CROI_ARCH} ${_esp_icount} ${CMAKE_BINARY_DIR}/qemu-icount ${CROI_EDK2_DIR})
  set_tests_properties(boot-icount PROPERTIES TIMEOUT 120)
endif()
# The desktop (D107): Radharc on the boot framebuffer, run until
# bin/desktop-test passes. The test reads the screen back through Radharc's
# `pixel`, from the framebuffer: its window's layers where it placed them
# (its content at 100, 100: a solid 0x336699, and an image at 10, 10 of it,
# its first row red and the rest green), on Platinum Indigo's desk (0x3f5868).
croi_launcher_test(desktop TIMEOUT 180)
# The SDK (sdk(2)): bin/sdk-test's loop, window and routing on Radharc,
# with the reference app, minimal, beside it.
croi_launcher_test(sdk TIMEOUT 180)
# Workspaces (D116): bin/workspaces-test's twenty windows tiled by
# master-stack and put back by chords' Super-Shift-T (desktop.mode_switch),
# chords' grant answered on the prompt and revoked, master-stack killed
# and back, and an app's frame kept for its next window.
croi_launcher_test(workspaces TIMEOUT 180)
# The display class (D120): bin/display-test with a virtio GPU of two
# outputs, one enabled at 1024x768: Radharc composes onto it, not the boot
# framebuffer; the test reads the window's colour (at 150, 150) on Platinum
# Indigo's desk (at 20, 20) back from the image the driver was last given.
croi_launcher_test(display TIMEOUT 180
  QEMU -device virtio-gpu-pci,id=gpu0,iommu_platform=on,disable-legacy=on,max_outputs=2,edid=on,xres=1024,yres=768)
# The GPU stack (D121): bin/loinnir-test draws through our loader, Venus and
# the GPU class on virtio-gpu, rendered by QEMU on the host's GPU (egl-headless).
croi_launcher_test(venus UNTIL compose-test
  QEMU -device virtio-gpu-gl-pci,id=gpu0,iommu_platform=on,disable-legacy=on,blob=on,venus=on,hostmem=1G
       -display egl-headless -object memory-backend-memfd,id=mem,size=512M,share=on -machine memory-backend=mem)
# The host GPU Venus renders on: QEMU's Vulkan drivers, as VK_DRIVER_FILES
# (empty: all the host has). A host whose display GPU is one of them can
# keep Venus off it: brimstone's RTX 5070 Ti drives its desktop, whose
# display re-probes every two minutes, and a boot-venus whose QEMU started
# then printed nothing in 230 s and outlived its kill; brimstone's trees
# name the AMD iGPU's driver (radeon_icd), which egl-headless renders on.
set(CROI_VENUS_VK_DRIVER_FILES "" CACHE STRING "VK_DRIVER_FILES for QEMU in boot-venus (empty: every Vulkan driver)")
if(CROI_VENUS_VK_DRIVER_FILES AND TEST boot-venus)
  set_tests_properties(boot-venus PROPERTIES ENVIRONMENT "VK_DRIVER_FILES=${CROI_VENUS_VK_DRIVER_FILES}")
endif()
# The Vulkan CTS (vk-cts(8), D205), where tier 1 and its port are built: its smoke cases (dEQP-VK.info and
# dEQP-VK.api.smoke) run through Venus by vkcts-run, which ends with them. It judges that the runner runs: the launcher
# exits with 0 when the runner does, whatever the cases' results; they are the report's (ports/vk-cts/report.sh), which
# no test judges.
if(TARGET bootfs-vkcts-test)
  # The QEMU arguments are boot-venus's, and the shards' boots (ports/vk-cts/shards.sh) read them from vkcts-qemu:
  # qemu.sh, the firmware's directory, then one argument a line.
  set(_vkcts_qemu -device virtio-gpu-gl-pci,id=gpu0,iommu_platform=on,disable-legacy=on,blob=on,venus=on,hostmem=1G
      -display egl-headless -object memory-backend-memfd,id=mem,size=512M,share=on -machine memory-backend=mem)
  list(JOIN _vkcts_qemu "\n" _vkcts_qemu_lines)
  file(GENERATE OUTPUT ${CMAKE_BINARY_DIR}/vkcts-qemu CONTENT "${CROI_QEMU}\n${CROI_EDK2_DIR}\n${_vkcts_qemu_lines}\n")
  croi_launcher_test(vkcts UNTIL vkcts TIMEOUT 300 QEMU ${_vkcts_qemu})
  if(CROI_VENUS_VK_DRIVER_FILES)
    set_tests_properties(boot-vkcts PROPERTIES ENVIRONMENT "VK_DRIVER_FILES=${CROI_VENUS_VK_DRIVER_FILES}")
  endif()
endif()
# SD cards and eMMC (sdhci(3)): bin/sd-test's card and eMMC, each in a
# version 3 sdhci-pci host, brought up by bin/sdhci and read and written
# at /dev/sdM0 and /dev/sdM1.
croi_launcher_test(sdhci UNTIL sd-test TIMEOUT 180
  OPTIONS --sd ${CMAKE_BINARY_DIR}/qemu-sdhci/sd.img --emmc ${CMAKE_BINARY_DIR}/qemu-sdhci/emmc.img)
# USB mass storage (xhci(3)): bin/usb-test's stick, a usb-storage drive on a
# qemu-xhci, served by bin/xhci at /dev/sdU0, read, written, pulled out and
# put back, and a write protected one after it.
croi_launcher_test(usb-storage UNTIL usb-test TIMEOUT 180
  OPTIONS --usb-storage ${CMAKE_BINARY_DIR}/qemu-usb-storage/stick.img)
# FAT32 (fatfs(4), D132, D186): bin/fat-test adds VectraOS's files to an ESP
# that holds other systems' files (a disk of the host's making, with an EFI
# system partition, at the virtio disk's slot), has fatfs mounted anew, and
# checks all of it; the host then checks the image: the other files byte for
# byte, and fsck where it has it.
set(_fat_disk ${CMAKE_BINARY_DIR}/fat-disk/esp.img)
add_test(NAME fat-disk-make COMMAND ${CMAKE_SOURCE_DIR}/services/fatfs/tests/make-disk.sh ${VX} ${_fat_disk})
set_tests_properties(fat-disk-make PROPERTIES FIXTURES_SETUP fat-disk)
croi_launcher_test(fat TIMEOUT 180 OPTIONS --disk ${_fat_disk})
set_tests_properties(boot-fat PROPERTIES FIXTURES_REQUIRED fat-disk FIXTURES_SETUP fat-booted)
add_test(NAME fat-disk-check COMMAND ${CMAKE_SOURCE_DIR}/services/fatfs/tests/check-disk.sh ${VX} ${_fat_disk})
set_tests_properties(fat-disk-check PROPERTIES FIXTURES_REQUIRED fat-booted)
# Partitions on the device (disk(1), D185): bin/disk-test gives the virtio-blk
# disk another system's table, and disk makes, renames and deletes partitions
# in the free space beside them.
croi_launcher_test(disk TIMEOUT 180)
# The installer (install(8), D192), arm64: boot-install installs from a usb-storage stick onto an
# NVMe disk that holds another system, and starts the installed system from its own boot entry
# (boot/tests/boot-install.sh). esp-install-test is the stick's files; esp-install-payload's cmdline
# and bootfs are the installed system's; esp-board-install is the Orange Pi 6 Plus's stick
# (docs/boards/orangepi-6-plus/README.md, "The installer stick").
if(CROI_ARCH STREQUAL arm64)
  # The installed system stays up, for the update's terminal (update(8), D202); its second build, which the update
  # puts on the disk, has another bootfs and `update.build=2` on its command line.
  croi_esp(install-payload "userboot.next=bin/launcher${_shutdown} croi.debug_syscalls=on update.build=1"
    BOOTFS bootfs-install-payload)
  croi_esp(install-payload2 "userboot.next=bin/launcher${_shutdown} croi.debug_syscalls=on update.build=2"
    BOOTFS bootfs-install-payload2)
  # The slots' test (D204) boots four builds in turn: the third and fourth are committed by hand, or never
  # (`update.commit=manual`, which the launcher reads), so a trial stays on trial until `update --commit`.
  croi_esp(install-payload3 "userboot.next=bin/launcher${_shutdown} croi.debug_syscalls=on update.build=3 update.commit=manual"
    BOOTFS bootfs-install-payload3 ALL)
  croi_esp(install-payload4 "userboot.next=bin/launcher${_shutdown} croi.debug_syscalls=on update.build=4 update.commit=manual"
    BOOTFS bootfs-install-payload4 ALL)
  croi_esp(install-test "userboot.next=bin/launcher${_shutdown} croi.debug_syscalls=on launcher.until=install"
    BOOTFS bootfs-install-test ALL)
  croi_esp(board-install "userboot.next=bin/launcher userboot.shutdown=reboot croi.halt_on_panic=false launcher.until=install"
    BOOTFS bootfs-board-install)
  add_test(NAME boot-install
    COMMAND ${CMAKE_SOURCE_DIR}/boot/tests/boot-install.sh ${CROI_QEMU} ${VX} ${CROI_ARCH} ${CMAKE_BINARY_DIR}/esp-install-test
            ${CROI_EDK2_DIR} ${CMAKE_BINARY_DIR}/qemu-install ${CMAKE_BINARY_DIR}/bootfs-install-payload.img
            ${CMAKE_BINARY_DIR}/cmdline-install-payload ${CMAKE_BINARY_DIR}/bootfs-install-payload2.img
            ${CMAKE_BINARY_DIR}/cmdline-install-payload2 27052)
  set_tests_properties(boot-install PROPERTIES TIMEOUT 500)
  # The installed system's slots (update(8), D204): trial boots, committing, falling back and going back, on a disk
  # made with the files the installer writes (boot/tests/boot-install-slots.sh), over four builds of the system.
  add_test(NAME boot-install-slots
    COMMAND ${CMAKE_SOURCE_DIR}/boot/tests/boot-install-slots.sh ${CROI_QEMU} ${VX} ${CROI_ARCH} ${CMAKE_BINARY_DIR}/esp-install-test
            ${CROI_EDK2_DIR} ${CMAKE_BINARY_DIR}/qemu-install-slots ${CMAKE_BINARY_DIR} 27053)
  set_tests_properties(boot-install-slots PROPERTIES TIMEOUT 600)
endif()
# Sound (audio(3), D179): bin/audio-test plays and records through bin/virtio-snd
# on a virtio-sound-pci (an output and an input stream) at slot 0x1a, through
# the IOMMU, on QEMU's silent backend, which takes and gives frames at the
# device's rate.
croi_launcher_test(audio TIMEOUT 180
  QEMU -audiodev none,id=snd0 -device virtio-sound-pci,audiodev=snd0,addr=0x1a,iommu_platform=on,disable-legacy=on)
# HD Audio (D179): the same bin/audio-test through bin/hda, on an
# ich9-intel-hda at slot 0x1b with an hda-duplex codec (a line out and a
# line in) on the silent backend.
croi_launcher_test(audio-hda UNTIL audio-test TIMEOUT 180
  QEMU -audiodev none,id=snd0 -device ich9-intel-hda,addr=0x1b -device hda-duplex,audiodev=snd0)
# The audio service (D179, D181): bin/audio-service-test plays two push streams
# at once through bin/audio, which leases the same device.
croi_launcher_test(audio-service TIMEOUT 180
  QEMU -audiodev none,id=snd0 -device virtio-sound-pci,audiodev=snd0,addr=0x1a,iommu_platform=on,disable-legacy=on)
# The same through bin/hda.
croi_launcher_test(audio-service-hda UNTIL audio-service-test TIMEOUT 180
  QEMU -audiodev none,id=snd0 -device ich9-intel-hda,addr=0x1b -device hda-duplex,audiodev=snd0)
# The video class (D207): bin/video-test opens sessions of the test codec through bin/video-soft
# and drives their files, ports, pools and fences.
croi_launcher_test(video TIMEOUT 180)
# The lock screen (D118): bin/lock-test locks, types a wrong and the right
# password, uses Control-Alt-Delete, waits a minute for the lock, and
# kills Radharc while locked.
croi_launcher_test(lock OPTIONS --timeout 200)
# Kit (kit(2)), with tier 1: bin/kit-test's Kit window on Radharc.
get_property(_kit_test GLOBAL PROPERTY CROI_TIER1_KIT_TEST)
if(_kit_test)
  croi_launcher_test(kit)
endif()
# terminal (terminal(1)), with tier 1: bin/terminal-test types into rc's window.
get_property(_terminal_test GLOBAL PROPERTY CROI_TIER1_TERMINAL_TEST)
if(_terminal_test)
  croi_launcher_test(terminal)
  # V5's exit budgets with real timing (D123): the same image under KVM,
  # where terminal-test's terminal.key_draw and desktop.cold_start mean what
  # they say (under TCG they measure the emulator).
  if(CROI_ARCH STREQUAL amd64 AND EXISTS /dev/kvm)
    add_test(NAME boot-terminal-kvm
      COMMAND ${CROI_QEMU} --test "userboot: bin/launcher exited with 0" ${CROI_EXITS}
              ${CROI_ARCH} ${CMAKE_BINARY_DIR}/esp-terminal-test ${CMAKE_BINARY_DIR}/qemu-terminal-kvm ${CROI_EDK2_DIR}
              -accel kvm -cpu host)
    set_tests_properties(boot-terminal-kvm PROPERTIES TIMEOUT 240)
  endif()
  # vt (vt(1)): bin/vt-test runs vt in terminal's window, with itself as the
  # program that wants xterm.
  croi_launcher_test(vt)
  # Tracker (tracker(4)): bin/tracker-test checks the desktop, the file
  # chooser in Radharc's prompt, its plumber ports, and the warm 100k
  # listing budget.
  croi_launcher_test(tracker)
  # Deskbar (deskbar(4), D114): bin/deskbar-test checks its panel and
  # clock, the launcher's apps, and that an idle desktop wakes it not at
  # all.
  croi_launcher_test(deskbar)
  # The Settings app (preferences(4), inspector(4), D115): bin/settings-test
  # presses Keyboard's preferences and Grants' Revoke by keys, and checks
  # that the Inspector reads /proc only while someone is at the desktop.
  croi_launcher_test(settings)
  # guide (guide(1)): bin/guide-test plumbs rc(1) to guide and moves it with
  # Browse, Retrace, the Index and a link.
  croi_launcher_test(guide)
  # Notices (notices(4), D117): bin/notices-test posts, refuses and clicks
  # away slips, keeps, puts back and forgets clips, opens the drawer, and
  # kills notices to see it come back within Settings' limit.
  croi_launcher_test(notices)
endif()
croi_boot_program_test(trace trace-test)
add_test(NAME trace-collect
  COMMAND ${VX} trace collect ${CMAKE_BINARY_DIR}/qemu-trace/console.log ${CMAKE_BINARY_DIR}/trace)
set_tests_properties(boot-trace PROPERTIES FIXTURES_SETUP trace-console)
set_tests_properties(trace-collect PROPERTIES FIXTURES_REQUIRED trace-console)
# Tier 1 (D47): each test program of the *-vectraos toolchain, booted
# (cmake/Tier1.cmake builds them when the toolchain and its builtins are there).
get_property(_tier1_programs GLOBAL PROPERTY CROI_TIER1_PROGRAMS)
foreach(_t1 ${_tier1_programs})
  croi_boot_program_test(${_t1} ${_t1})
endforeach()

if(CROI_ARCH STREQUAL arm64 OR CROI_ARCH STREQUAL rv64)
  # Guest time from instruction counts (QEMU -icount; sleep=off skips idle
  # time), so a loaded host can't stretch it: m2's timed paths run in a
  # time that doesn't depend on the machine. The RTCs follow guest time.
  # Not amd64 (QEMU 10.2 aborts: "Bad icount read" during interrupt
  # controller and clock setup), and not the full boots: icount runs the
  # CPUs in turn, a steady steal the deadline self-tests can't absorb.
  add_test(NAME boot-lean-icount
    COMMAND ${CROI_QEMU} --test "${CROI_BOOT_DONE}" ${CROI_EXITS}
            ${CROI_ARCH} ${_esp_lean} ${CMAKE_BINARY_DIR}/qemu-lean-icount ${CROI_EDK2_DIR}
            -icount shift=auto,sleep=off -rtc clock=vm)
  set_tests_properties(boot-lean-icount PROPERTIES TIMEOUT 120)
endif()

# Reboot (K10e): the machine resets; -no-reboot makes QEMU exit on it. The
# line waited for is the reset's last: on arm64 the PSCI call, made after
# every other CPU is off and the ITS and SMMUs are.
croi_esp(reboot "userboot.next=${CROI_USERBOOT_NEXT} userboot.shutdown=reboot croi.debug_syscalls=on" ALL)
if(CROI_ARCH STREQUAL arm64)
  set(_reboot_last "croi kernel: PSCI SYSTEM_RESET")
else()
  set(_reboot_last "other CPUs stopped; ")
endif()
add_test(NAME boot-reboot
  COMMAND ${CROI_QEMU} --test "${_reboot_last}" --exits
          ${CROI_ARCH} ${CMAKE_BINARY_DIR}/esp-reboot ${CMAKE_BINARY_DIR}/qemu-reboot ${CROI_EDK2_DIR})
set_tests_properties(boot-reboot PROPERTIES TIMEOUT 120)

# Out of memory (K14a): watermarks above all of RAM, so the watchdog finds
# the boot out of memory at once, evicts what it can, signals OOM and
# reboots (Zircon's default) after the timeout; -no-reboot exits QEMU.
croi_esp(oom "userboot.next=${CROI_USERBOOT_NEXT} croi.debug_syscalls=on croi.oom.outofmemory_mb=4000 croi.oom.critical_mb=4100 croi.oom.warning_mb=4200 croi.oom.reboot_timeout_ms=200" ALL)
add_test(NAME boot-oom
  COMMAND ${CROI_QEMU} --test "out of memory; rebooting in 200 ms" --exits
          ${CROI_ARCH} ${CMAKE_BINARY_DIR}/esp-oom ${CMAKE_BINARY_DIR}/qemu-oom ${CROI_EDK2_DIR})
set_tests_properties(boot-oom PROPERTIES TIMEOUT 120)

if(CROI_ARCH STREQUAL amd64)
  # Interrupt remapping off (K12f): TCG boots remap every interrupt, so
  # this keeps the compatibility-format MSI and IOAPIC paths covered.
  set(_esp_intremap ${CMAKE_BINARY_DIR}/esp-intremap-off)
  file(CONFIGURE OUTPUT ${CMAKE_BINARY_DIR}/cmdline-intremap-off
       CONTENT "${CROI_CMDLINE}${_tests} userboot.next=${CROI_USERBOOT_NEXT}${_shutdown} croi.intremap=off\n")
  add_custom_target(esp-intremap-off ALL
    COMMAND ${CMAKE_COMMAND} -E copy_directory ${CROI_ESP_DIR} ${_esp_intremap}
    COMMAND ${CMAKE_COMMAND} -E copy ${CMAKE_BINARY_DIR}/cmdline-intremap-off ${_esp_intremap}/croi/cmdline
    DEPENDS esp)
  add_test(NAME boot-intremap-off
    COMMAND ${CROI_QEMU} --test "${CROI_BOOT_DONE}" ${CROI_EXITS}
            ${CROI_ARCH} ${_esp_intremap} ${CMAKE_BINARY_DIR}/qemu-intremap-off ${CROI_EDK2_DIR})
  set_tests_properties(boot-intremap-off PROPERTIES TIMEOUT 180)
endif()

if(CROI_ARCH STREQUAL rv64)
  # The RISC-V IOMMU without MSI_FLAT: base device contexts in a 2-level
  # directory (the default boot has extended ones in 3 levels; K12e), and
  # with AIA, a claimed device's MSIs through identity-mapped interrupt
  # files alone (no MSI page table; K12j).
  add_test(NAME boot-riscv-iommu-base
    COMMAND ${CROI_QEMU} --iommu base --aia --test "iommu:  RISC-V IOMMU:"
            ${CROI_ARCH} ${CROI_ESP_DIR} ${CMAKE_BINARY_DIR}/qemu-riscv-iommu ${CROI_EDK2_DIR})
  set_tests_properties(boot-riscv-iommu-base PROPERTIES TIMEOUT 180)
  # AIA (K12i): the APLIC and IMSICs instead of the PLIC; the whole boot
  # test, wired interrupts through the APLIC and MSIs through the IMSICs.
  add_test(NAME boot-aia
    COMMAND ${CROI_QEMU} --aia --test "${CROI_BOOT_DONE}" ${CROI_EXITS}
            ${CROI_ARCH} ${CROI_ESP_DIR} ${CMAKE_BINARY_DIR}/qemu-aia ${CROI_EDK2_DIR})
  set_tests_properties(boot-aia PROPERTIES TIMEOUT 240)
endif()

if(CROI_ARCH STREQUAL arm64)
  # The DBG2 console path (QEMU's SPCR can't be turned off): an ESP whose
  # command line makes the loader try DBG2 first.
  set(_esp_dbg2 ${CMAKE_BINARY_DIR}/esp-dbg2)
  add_custom_target(esp-dbg2 ALL
    COMMAND ${CMAKE_COMMAND} -E copy_directory ${CROI_ESP_DIR} ${_esp_dbg2}
    COMMAND ${CMAKE_COMMAND} -E echo "loader.console=dbg2" > ${_esp_dbg2}/croi/cmdline
    DEPENDS esp)
  add_test(NAME boot-dbg2-console
    COMMAND ${CROI_QEMU} --test "at 0x9000000 (DBG2)"
            ${CROI_ARCH} ${_esp_dbg2} ${CMAKE_BINARY_DIR}/qemu-dbg2 ${CROI_EDK2_DIR})
  set_tests_properties(boot-dbg2-console PROPERTIES TIMEOUT 120)

  # Firmware at EL2 with a GICv3: the loader must drop to EL1.
  add_test(NAME boot-smoke-el2
    COMMAND ${CROI_QEMU} --test "${CROI_BOOT_DONE}" ${CROI_EXITS}
            ${CROI_ARCH} ${CROI_ESP_DIR} ${CMAKE_BINARY_DIR}/qemu-el2 ${CROI_EDK2_DIR}
            -machine virtualization=on,gic-version=3)
  set_tests_properties(boot-smoke-el2 PROPERTIES TIMEOUT 120)
endif()
