add_library(kernel-swift OBJECT
  Kernel/Acpi/AcpiTables.swift
  Kernel/Acpi/Madt.swift
  Kernel/Acpi/Pptt.swift
  Kernel/Acpi/Rhct.swift
  Kernel/Acpi/Mcfg.swift
  Kernel/BootAllocator.swift
  Kernel/BootOptions.swift
  Kernel/BoardRules.swift
  Kernel/Cpuid.swift
  Kernel/Exceptions.swift
  Kernel/Framebuffer.swift
  Kernel/Heap.swift
  Kernel/Irq/Interrupts.swift
  Kernel/Irq/Ipi.swift
  Kernel/Irq/DeviceIrqs.swift
  Kernel/Irq/Its.swift
  Kernel/Irq/Aia.swift
  Kernel/KernelLayout.swift
  Kernel/KernelPageTables.swift
  Kernel/KernelStack.swift
  Kernel/Main.swift
  Kernel/Panic.swift
  Kernel/PanicQuiesce.swift
  Kernel/PanicRecord.swift
  Kernel/Power.swift
  Kernel/WarmBoot.swift
  Kernel/Random.swift
  Kernel/Pmm.swift
  Kernel/Smp.swift
  Kernel/User/Syscalls.swift
  Kernel/User/TaskSyscalls.swift
  Kernel/User/IpcSyscalls.swift
  Kernel/User/PagerSyscalls.swift
  Kernel/User/InfoTopics.swift
  Kernel/User/DebugSyscalls.swift
  Kernel/User/SmcSyscalls.swift
  Kernel/User/DriverSyscalls.swift
  Kernel/User/DmaSyscalls.swift
  Kernel/User/CounterSyscalls.swift
  Kernel/User/SupplySyscalls.swift
  Kernel/User/IoPorts.swift
  Kernel/User/SyncSyscalls.swift
  Kernel/User/ExceptionSyscalls.swift
  Kernel/User/Vdso.swift
  Kernel/User/ProgramLoader.swift
  Kernel/User/Userboot.swift
  Kernel/User/BootData.swift
  Kernel/Object/Status.swift
  Kernel/Object/KernelObject.swift
  Kernel/Object/Wait.swift
  Kernel/Object/Bind.swift
  Kernel/Object/HandleTable.swift
  Kernel/Object/Port.swift
  Kernel/Object/Process.swift
  Kernel/Object/Channel.swift
  Kernel/Object/ContentSize.swift
  Kernel/Object/Pager.swift
  Kernel/Object/Names.swift
  Kernel/Object/Notes.swift
  Kernel/Object/KillWatch.swift
  Kernel/Object/Debug.swift
  Kernel/Object/HardwareDebug.swift
  Kernel/Object/Futex.swift
  Kernel/Object/Exception.swift
  Kernel/Object/DebugLog.swift
  ${PROJECT_SOURCE_DIR}/lib/ring/Ring/Ring.swift  # the debuglog's ring (D38)
  ${PROJECT_SOURCE_DIR}/lib/ring/Ring/RingMemory.swift
  ${PROJECT_SOURCE_DIR}/lib/dmalife/DmaLife.swift  # a BTI and its PMTs lifetimes (D166)
  ${PROJECT_SOURCE_DIR}/lib/cbs/Cbs/CbsRule.swift  # the CBS wakeup rule, host-tested (CbsRuleTests)
  ${PROJECT_SOURCE_DIR}/lib/supplylife/SupplyLife.swift  # a supply and what is bound to it (D169)
  ${PROJECT_SOURCE_DIR}/lib/tasklife/TaskLife.swift
  ${PROJECT_SOURCE_DIR}/lib/handletable/HandleLife.swift
  ${PROJECT_SOURCE_DIR}/lib/portlife/BindLife.swift
  ${PROJECT_SOURCE_DIR}/lib/portlife/PacketLife.swift
  ${PROJECT_SOURCE_DIR}/lib/channellife/ChannelLife.swift
  ${PROJECT_SOURCE_DIR}/lib/tlblife/TlbLife.swift
  ${PROJECT_SOURCE_DIR}/lib/tlblife/IpiLife.swift
  ${PROJECT_SOURCE_DIR}/lib/mutexlife/MutexLife.swift  # the kernel Mutex's protocol (D221)
  Kernel/Object/ProfileObject.swift
  Kernel/Object/Resource.swift
  Kernel/Object/InterruptObject.swift
  Kernel/Object/MsiObject.swift
  Kernel/Object/Supply.swift
  Kernel/Object/MsiFrame.swift
  Kernel/Object/Dma.swift
  Kernel/Iommu/Hardware.swift
  Kernel/Iommu/IoDomain.swift
  Kernel/Iommu/IntelIommu.swift
  Kernel/Iommu/InterruptRemapping.swift
  Kernel/Iommu/AmdIommu.swift
  Kernel/Iommu/SmmuV3.swift
  Kernel/Iommu/SmmuV2.swift
  Kernel/Iommu/RiscvIommu.swift
  Kernel/Object/KernelMemory.swift
  Kernel/Object/Counter.swift
  Kernel/Object/AccountObject.swift
  Kernel/Object/VmoObject.swift
  Kernel/Time/Clock.swift
  Kernel/Time/Timers.swift
  Kernel/Time/Watchdog.swift
  Kernel/Time/StuckReport.swift
  Kernel/Sched/Profile.swift
  Kernel/Sched/ExtendedState.swift
  Kernel/Sched/Thread.swift
  Kernel/Sched/Mutex.swift
  Kernel/Sched/Scheduler.swift
  Kernel/Sched/Waiting.swift
  Kernel/Sched/Inheritance.swift
  Kernel/Sched/Contexts.swift
  Kernel/Sched/Capacity.swift
  Kernel/Sched/SchedulerDump.swift
  Kernel/Sched/UserRegisters.swift
  Kernel/Sched/Idle.swift
  Kernel/SpinLock.swift
  Kernel/Trace/Trace.swift
  Kernel/Trace/Budgets.swift
  Kernel/Trace/Sampler.swift
  Kernel/Trace/Pmu.swift
  Kernel/Uart.swift
  Kernel/Vm/ArchAspace.swift
  Kernel/Vm/KernelAspace.swift
  Kernel/Vm/UserAspace.swift
  Kernel/Vm/Vmo.swift
  Kernel/Vm/PageList.swift
  Kernel/Vm/Reclaim.swift
  Kernel/Vm/Loans.swift
  Kernel/Vm/MemoryAccount.swift
  Kernel/Vm/Jit.swift
  Kernel/Vm/ContiguousPool.swift)
# The boot's tests (D209): a debug build links them, a release only the
# stages' empty form.
if(CROI_DEBUG)
  set(_kernel_tests)
  foreach(_t Stages SelfTests BootSelfTest CpuSelfTest SmpSelfTest
             SmmuV2SelfTest SmmuV3SelfTest ProcessSelfTest ObjectSelfTest PortSelfTest LogLevelsSelfTest
             ResourceSelfTest SupplySelfTest ExtendedStateSelfTest SchedulerSelfTest MutexSelfTest DeadlineSelfTest PlacementSelfTest TaskStateSelfTest IpcStateSelfTest
             ProgramSelfTest UserSpaceSelfTest VdsoSelfTest FpSelfTest UserSelfTest SyscallSelfTest PmuSelfTest SamplerSelfTest
             TraceSelfTest AspaceSelfTest VmoSelfTest RegionSelfTest ShootdownSelfTest PageTableAudit PhysicalSelfTest
             AccountSelfTest JitSelfTest HeapFaultSelfTest DeviceObjectsReviewSelfTest VmoReviewSelfTest AspaceReviewSelfTest
             AspaceMutexSelfTest)
    list(APPEND _kernel_tests Kernel/Tests/${_t}.swift)
  endforeach()
else()
  set(_kernel_tests Kernel/Release/Stages.swift)
endif()
target_sources(kernel-swift PRIVATE ${_kernel_tests})
set_target_properties(kernel-swift PROPERTIES Swift_MODULE_NAME Kernel)
target_include_directories(kernel-swift PRIVATE include)
# The module reads kernel/include through its module map, which Ninja can't
# see, and CMake gives Swift's whole-module compile no per-source
# dependencies: a changed header (a resource range in resource.h) left a
# stale kernel until a Swift file was touched. An empty source, made again
# whenever a header changes, recompiles the module.
file(GLOB _kernel_headers CONFIGURE_DEPENDS ${CMAKE_CURRENT_SOURCE_DIR}/include/*.h
     ${CMAKE_CURRENT_SOURCE_DIR}/include/module.modulemap)
add_custom_command(OUTPUT ${CMAKE_CURRENT_BINARY_DIR}/KernelHeaders.swift
  COMMAND ${CMAKE_COMMAND} -E touch ${CMAKE_CURRENT_BINARY_DIR}/KernelHeaders.swift
  DEPENDS ${_kernel_headers}
  COMMENT "kernel/include changed: the Kernel module is compiled again")
target_sources(kernel-swift PRIVATE ${CMAKE_CURRENT_BINARY_DIR}/KernelHeaders.swift)
target_link_libraries(kernel-swift PRIVATE croi-fmt croi-handoff croi-pagetables croi-elf croi-acpi croi-crashlog croi-quiesce)

# Flag types are BitFlags, never OptionSet (cmake/CheckNoOptionSet.cmake).
get_target_property(_kernel_sources kernel-swift SOURCES)
list(TRANSFORM _kernel_sources PREPEND ${CMAKE_CURRENT_SOURCE_DIR}/ REGEX "^[^/]")
add_custom_command(OUTPUT ${CMAKE_CURRENT_BINARY_DIR}/no-optionset.stamp
  COMMAND ${CMAKE_COMMAND} "-DSOURCES=${_kernel_sources}" -DSTAMP=${CMAKE_CURRENT_BINARY_DIR}/no-optionset.stamp
          -P ${PROJECT_SOURCE_DIR}/cmake/CheckNoOptionSet.cmake
  DEPENDS ${_kernel_sources} ${PROJECT_SOURCE_DIR}/cmake/CheckNoOptionSet.cmake
  COMMENT "Checking the kernel declares no OptionSet"
  VERBATIM)
add_custom_target(kernel-no-optionset DEPENDS ${CMAKE_CURRENT_BINARY_DIR}/no-optionset.stamp)
add_dependencies(kernel-swift kernel-no-optionset)

# K14p/K14q: arm64 return addresses signed (pac-ret) and landing pads for
# indirect branches (bti). Hint-space instructions, NOPs where the CPU
# lacks the feature or it is off.
if(CROI_ARCH STREQUAL "arm64")
  target_compile_options(kernel-swift PRIVATE "SHELL:-Xcc -mbranch-protection=pac-ret+bti")
endif()

add_executable(kernel
  arch/${CROI_ARCH}/start.S
  arch/${CROI_ARCH}/cpu.S
  arch/${CROI_ARCH}/exceptions.S
  arch/${CROI_ARCH}/smp.S
  arch/${CROI_ARCH}/thread.S
  arch/${CROI_ARCH}/usercopy.S
  userprogram.S
  trace.c
  console.c)
target_include_directories(kernel PRIVATE include)
if(CROI_ARCH STREQUAL "arm64")
  target_compile_options(kernel PRIVATE $<$<COMPILE_LANGUAGE:C>:-mbranch-protection=pac-ret+bti>)
endif()
target_link_libraries(kernel PRIVATE kernel-swift croi-rt)
set_target_properties(kernel PROPERTIES OUTPUT_NAME kernel.elf)
croi_image(kernel ENTRY _start BASE ${CROI_KERNEL_BASE})

# The kernel is ownership-only: refuse images that pull in Swift's
# refcounting runtime (see cmake/CheckNoArc.cmake).
add_custom_command(TARGET kernel POST_BUILD
  COMMAND ${CMAKE_COMMAND} -DNM=${CROI_TOOLCHAIN_DIR}/usr/bin/llvm-nm -DIMAGE=$<TARGET_FILE:kernel>
          -P ${PROJECT_SOURCE_DIR}/cmake/CheckNoArc.cmake
  COMMENT "Checking kernel is free of Swift refcounting")
# A release kernel has no self-tests (D209, cmake/CheckNoSelfTests.cmake).
if(NOT CROI_DEBUG)
  add_custom_command(TARGET kernel POST_BUILD
    COMMAND ${CMAKE_COMMAND} -DNM=${CROI_TOOLCHAIN_DIR}/usr/bin/llvm-nm -DIMAGE=$<TARGET_FILE:kernel>
            -P ${PROJECT_SOURCE_DIR}/cmake/CheckNoSelfTests.cmake
    COMMAND ${CMAKE_COMMAND} -DOBJCOPY=${CMAKE_OBJCOPY} -DIMAGE=$<TARGET_FILE:kernel> -DARCH=${CROI_ARCH}
            -P ${PROJECT_SOURCE_DIR}/cmake/CheckKernelSize.cmake
    COMMENT "Checking the release kernel holds no self-test and is within its size budget")
endif()

# User binaries the kernel carries (cmake/CroiUser.cmake): the vDSO,
# userboot, and in a debug build the self-tests' programs.
include(${PROJECT_SOURCE_DIR}/cmake/CroiUser.cmake)
set(_user_dir ${PROJECT_SOURCE_DIR}/user)
set(_vdso_bin ${CMAKE_CURRENT_BINARY_DIR}/vdso.bin)
croi_user_binary(${_vdso_bin} PIC
  SOURCES ${_user_dir}/vdso/header.S ${_user_dir}/vdso/vdso.c
  LINKER_SCRIPT ${_user_dir}/vdso/vdso.ld
  INCLUDES ${CMAKE_CURRENT_SOURCE_DIR}/include)
croi_user_floor()
# The crypto (D89), whose suite checks it as Embedded Swift on the target.
file(GLOB _crypto_sources CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/crypto/lib/*.swift)
# Its AES in the CPU's instructions (crypto/accel, D153), C.
set(_crypto_accel ${PROJECT_SOURCE_DIR}/crypto/accel/aes.c)
# 9gate's codec and Noise IK (D77, D78), the same for theirs.
file(GLOB _gate_sources CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/services/9gate/p9/*.swift
     ${PROJECT_SOURCE_DIR}/services/9gate/noise/*.swift)
# PixelKernels (D129) and Light under it, the same as crypto's.
file(GLOB _pixel_kernel_sources CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/ui/kernels/lib/*.swift
     ${PROJECT_SOURCE_DIR}/ui/light/lib/*.swift)
# Its suites (Suite.swift): one file each, run with swift.suite=<name>.
set(_swift_test_sources ${_user_dir}/test/swift/Main.swift ${_user_dir}/test/swift/Suite.swift
    ${_user_dir}/test/swift/BindSuite.swift ${_user_dir}/test/swift/VmoSuite.swift
    ${_user_dir}/test/swift/FutexSuite.swift ${_user_dir}/test/swift/ChannelSuite.swift
    ${_user_dir}/test/swift/ObjectSuite.swift
    ${_user_dir}/test/swift/PrecedenceSuite.swift ${_user_dir}/test/swift/LifecycleSuite.swift
    ${_user_dir}/test/swift/HandleSuite.swift ${_user_dir}/test/swift/PortRaceSuite.swift
    ${_user_dir}/test/swift/ProcessLimitSuite.swift
    ${_user_dir}/test/swift/CounterSuite.swift ${_user_dir}/test/swift/TimeSuite.swift
    ${_user_dir}/test/swift/InterruptSuite.swift ${_user_dir}/test/swift/DmaSuite.swift
    ${_user_dir}/test/swift/DriverSuite.swift
    ${_user_dir}/test/swift/MemorySuite.swift
    ${_user_dir}/test/swift/IdleSuite.swift ${_user_dir}/test/swift/RingSuite.swift
    ${_user_dir}/test/swift/DebuglogSuite.swift ${_user_dir}/test/swift/PortRingSuite.swift
    ${_user_dir}/test/swift/FloorSuite.swift ${_user_dir}/test/swift/LibcSuite.swift
    ${_user_dir}/test/swift/NoteSuite.swift ${_user_dir}/test/swift/BoundarySuite.swift
    ${_user_dir}/test/swift/CryptoSuite.swift ${_crypto_sources}
    ${_user_dir}/test/swift/GateSuite.swift ${_gate_sources}
    ${_user_dir}/test/swift/PixelsSuite.swift ${_pixel_kernel_sources}
    ${_user_dir}/lib/image/Image.swift
    ${PROJECT_SOURCE_DIR}/lib/ring/Ring/Ring.swift ${PROJECT_SOURCE_DIR}/lib/ring/Ring/RingMemory.swift)
# The self-tests' programs (D209: a debug build's only), carried in the
# kernel (testprograms.S, arch's usertest.S): the C test, the K6b flat
# binary, and the Swift suites.
if(CROI_DEBUG)
set(_user_bin ${CMAKE_CURRENT_BINARY_DIR}/usertest.bin)
croi_user_binary(${_user_bin}
  SOURCES ${_user_dir}/test/usertest.c
  LINKER_SCRIPT ${_user_dir}/test/user.ld
  INCLUDES ${CMAKE_CURRENT_SOURCE_DIR}/include ${PROJECT_SOURCE_DIR}/lib/ring)
set(_swift_test ${CMAKE_CURRENT_BINARY_DIR}/swifttest.elf)
croi_user_program(${_swift_test} PIE SOURCES ${_user_dir}/test/swift/LibcSuite.c ${_user_dir}/test/swift/LibcSuiteText.c ${_crypto_accel}
  INCLUDES ${PROJECT_SOURCE_DIR}/crypto/accel/include SWIFT ${_swift_test_sources})
# The same as a fixed-address program with a dynamic section and no
# relocations (Todhchai's dlopen hosts, linked --export-dynamic).
set(_swift_test_exec ${CMAKE_CURRENT_BINARY_DIR}/swifttestexec.elf)
croi_user_program(${_swift_test_exec} EXPORT_DYNAMIC SOURCES ${_user_dir}/test/swift/LibcSuite.c ${_user_dir}/test/swift/LibcSuiteText.c ${_crypto_accel}
  INCLUDES ${PROJECT_SOURCE_DIR}/crypto/accel/include SWIFT ${_swift_test_sources})
set_source_files_properties(testprograms.S PROPERTIES
  OBJECT_DEPENDS "${_user_bin};${_swift_test};${_swift_test_exec}"
  COMPILE_DEFINITIONS "CROI_USER_PROGRAM=\"${_user_bin}\";CROI_SWIFT_TEST=\"${_swift_test}\";CROI_SWIFT_TEST_EXEC=\"${_swift_test_exec}\"")
target_sources(kernel PRIVATE arch/${CROI_ARCH}/usertest.S testprograms.S)
endif()
# userboot (K8b), carried in the kernel image like Zircon's; it shares
# lib/elf's sources with the kernel and loader, and user/lib/loader's
# (bootfs, segments, programs, linked programs) and system/ld's core with
# Sys (its Loader module).
set(_userboot ${CMAKE_CURRENT_BINARY_DIR}/userboot.elf)
croi_user_program(${_userboot} PIE
  SWIFT ${_user_dir}/userboot/Main.swift ${_user_dir}/userboot/Power.swift
        ${_user_dir}/lib/loader/Bootfs.swift ${_user_dir}/lib/loader/Segments.swift ${_user_dir}/lib/loader/Program.swift
        ${_user_dir}/lib/loader/Linked.swift ${PROJECT_SOURCE_DIR}/system/ld/lib/Dynamic.swift
        ${PROJECT_SOURCE_DIR}/system/ld/lib/Link.swift ${PROJECT_SOURCE_DIR}/lib/elf/Elf/ElfImage.swift)
set_source_files_properties(userprogram.S PROPERTIES
  OBJECT_DEPENDS "${_vdso_bin};${_userboot}"
  COMPILE_DEFINITIONS "CROI_VDSO=\"${_vdso_bin}\";CROI_USERBOOT=\"${_userboot}\"")

# bootfs (K8b): the programs userboot can start, in Zircon's bootfs format
# (vx mkbootfs), served on the ESP as \croi\bootfs.img.
set(_m2 ${CMAKE_CURRENT_BINARY_DIR}/m2.elf)
croi_user_program(${_m2} PIE SWIFT ${_user_dir}/m2/Main.swift ${_user_dir}/m2/Sys.swift ${_user_dir}/m2/Bench.swift
                  ${_user_dir}/m2/RingBench.swift ${_user_dir}/lib/image/Image.swift ${PROJECT_SOURCE_DIR}/lib/ring/Ring/Ring.swift
                  ${PROJECT_SOURCE_DIR}/lib/ring/Ring/RingMemory.swift)
# bin/sys-test (V2): Sys over the kernel, as SysTests checks it hosted; the
# boot-sys test starts it.
croi_user_sys()
set(_sys_test ${CMAKE_CURRENT_BINARY_DIR}/systest.elf)
croi_user_program(${_sys_test} PIE SYS SWIFT ${PROJECT_SOURCE_DIR}/system/sys/tests/native/Main.swift)
# bin/dl-test (V2): dlopen, a dlopen host loading lib/libdltest.so (C) and
# lib/libdlswift.so (Embedded Swift over Sys); the boot-dl test starts it.
set(_ld_tests ${PROJECT_SOURCE_DIR}/system/ld/tests/native)
set(_dl_test ${CMAKE_CURRENT_BINARY_DIR}/dltest.elf)
croi_user_program(${_dl_test} EXPORT_DYNAMIC SYS SWIFT ${_ld_tests}/Main.swift)
set(_dl_c ${CMAKE_CURRENT_BINARY_DIR}/libdltest.so)
croi_user_library(${_dl_c} SOURCES ${_ld_tests}/dltest.c)
set(_dl_swift ${CMAKE_CURRENT_BINARY_DIR}/libdlswift.so)
croi_user_library(${_dl_swift} SYS SWIFT ${_ld_tests}/DlSwift.swift)
# bin/link-test (D124): a program linked against lib/liblinkb.so and
# lib/liblinka.so, which needs liblinkb.so too; dl-test starts it. liblinkb
# is named first, so it loads first and liblinka last, and liblinka's
# initializers must still run after liblinkb's.
set(_link_b ${CMAKE_CURRENT_BINARY_DIR}/liblinkb.so)
croi_user_library(${_link_b} SOURCES ${_ld_tests}/linkb.c)
set(_link_a ${CMAKE_CURRENT_BINARY_DIR}/liblinka.so)
croi_user_library(${_link_a} SOURCES ${_ld_tests}/linka.c NEEDS ${_link_b})
set(_link_test ${CMAKE_CURRENT_BINARY_DIR}/linktest.elf)
croi_user_program(${_link_test} PIE SYS SWIFT ${PROJECT_SOURCE_DIR}/system/ld/tests/linked/Main.swift
                  NEEDS ${_link_b} ${_link_a})
# bin/link-stale: linked against another build of liblinkb.so, which
# bootfs doesn't have; dl-test checks it is refused.
set(_link_b_stale ${CMAKE_CURRENT_BINARY_DIR}/stale/liblinkb.so)
croi_user_library(${_link_b_stale} SOURCES ${_ld_tests}/linkb.c DEFINES LINKB_STALE)
set(_link_stale ${CMAKE_CURRENT_BINARY_DIR}/linkstale.elf)
croi_user_program(${_link_stale} PIE SOURCES ${_ld_tests}/stale.c NEEDS ${_link_b_stale})
# bin/trace-test (V2, D50): a recording, the kernel's and its own, checked
# and exported; the boot-trace test starts it.
set(_trace_test ${CMAKE_CURRENT_BINARY_DIR}/tracetest.elf)
croi_user_program(${_trace_test} PIE SYS SWIFT ${PROJECT_SOURCE_DIR}/system/trace/tests/native/Main.swift)
# bin/ipc-test (V2): IPC over the kernel, Echo's server and clients in
# Swift and C (idlc's test_ipc.h) and the dispatcher; the boot-ipc test
# starts it.
set(_ipc_tests ${PROJECT_SOURCE_DIR}/system/ipc/tests)
set(_ipc_test ${CMAKE_CURRENT_BINARY_DIR}/ipctest.elf)
croi_user_program(${_ipc_test} PIE SYS IPC SWIFT ${_ipc_tests}/native/Main.swift ${_ipc_tests}/echo/Echo.swift
                  SOURCES ${_ipc_tests}/c/idl_c_tests.c
                  INCLUDES ${_ipc_tests}/c/include ${_ipc_tests}/c/generated)
# bin/node-test (V2): Node over the kernel, batches, mounts, watches,
# namespaces and /srv; the boot-node test starts it.
set(_node_test ${CMAKE_CURRENT_BINARY_DIR}/nodetest.elf)
croi_user_program(${_node_test} PIE SYS SWIFT ${PROJECT_SOURCE_DIR}/system/node/tests/native/Main.swift)
# bin/acpi-test (V2 item 7a, D74): the AML interpreter on this boot's own
# firmware tables; the boot-acpi test starts it.
set(_acpi_test ${CMAKE_CURRENT_BINARY_DIR}/acpitest.elf)
croi_user_program(${_acpi_test} PIE SYS SWIFT ${PROJECT_SOURCE_DIR}/drivers/bus/acpi/tests/native/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/bus/acpi/tests/native/Firmware.swift)
# bin/irq-test: a device's interrupt (a spare PL011 in loopback, or edu's INTx
# as _PRT routes it), from user mode; the boot-irq test starts it (arm64).
set(_irq_test ${CMAKE_CURRENT_BINARY_DIR}/irqtest.elf)
croi_user_program(${_irq_test} PIE SYS SWIFT ${PROJECT_SOURCE_DIR}/drivers/bus/acpi/tests/native/irq/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/bus/acpi/tests/native/Firmware.swift)
# bin/warmboot-test (D101): a warm boot into this build's kernel, which
# boot-warmboot's bootfs (bootfs-warmboot.img, below) holds at
# lib/warm/kernel.elf.
set(_warmboot_test ${CMAKE_CURRENT_BINARY_DIR}/warmboottest.elf)
croi_user_program(${_warmboot_test} PIE SYS SWIFT ${PROJECT_SOURCE_DIR}/system/sys/tests/warmboot/Main.swift)
# Every native test program's report (D209: check, note, finish, within; user/test/native, user/test/report).
set(_native_check ${PROJECT_SOURCE_DIR}/user/test/native/Check.swift ${PROJECT_SOURCE_DIR}/user/test/report/Report.swift)
# bin/pci-test (V2 item 7b, D74): PCI over this boot's ECAM; the boot-pci
# test starts it.
# bin/wedge: never ends, to wedge a run on purpose (the stuck report's test).
set(_wedge ${CMAKE_CURRENT_BINARY_DIR}/wedge.elf)
croi_user_program(${_wedge} PIE SYS SWIFT ${PROJECT_SOURCE_DIR}/services/board-test/wedge/Main.swift)
set(_pci_test ${CMAKE_CURRENT_BINARY_DIR}/pcitest.elf)
croi_user_program(${_pci_test} PIE SYS SWIFT ${PROJECT_SOURCE_DIR}/drivers/bus/pci/tests/native/Main.swift)
# bin/launcher (V2): bootfs's programs started by bootfs's manifests;
# with them, the launcher's boot test: bin/launch-service (services a and
# b) and bin/launch-test, its client (the boot-launch test).
set(_launch ${PROJECT_SOURCE_DIR}/system/launch)
set(_launcher ${CMAKE_CURRENT_BINARY_DIR}/launcher.elf)
croi_user_program(${_launcher} PIE SYS SWIFT ${_launch}/launcher/Main.swift ${_launch}/launcher/Volume.swift ${PROJECT_SOURCE_DIR}/lib/bootslot/BootSlot/BootSlot.swift)
set(_launch_service ${CMAKE_CURRENT_BINARY_DIR}/launchservice.elf)
croi_user_program(${_launch_service} PIE SYS SWIFT ${_launch}/tests/native/Service.swift
                  ${_launch}/tests/TreeService.swift)
# bin/launch-app: the program the boot test installs on the volume (D188).
set(_launch_app ${CMAKE_CURRENT_BINARY_DIR}/launchapp.elf)
croi_user_program(${_launch_app} PIE SYS IPC SWIFT ${_launch}/tests/native/App.swift)
# boot-devloop's apps (sdk/tests/install): two builds of one tier 0 program, which the
# test puts on a node's volume with vx install, one over the other. Not in any image.
set(_devloop ${PROJECT_SOURCE_DIR}/sdk/tests/install)
set(_devloop_apps)
foreach(_v 1 2)
  set(_o ${CMAKE_CURRENT_BINARY_DIR}/devloop${_v}.elf)
  croi_user_program(${_o} PIE SYS SWIFT ${_devloop}/App.swift ${_devloop}/Version${_v}.swift)
  list(APPEND _devloop_apps ${_o})
endforeach()
add_custom_target(devloop-apps ALL DEPENDS ${_devloop_apps})
# bin/log-test: the level croi.log= gives a program, read back from the debuglog (boot-log).
set(_log_test ${CMAKE_CURRENT_BINARY_DIR}/logtest.elf)
croi_user_program(${_log_test} PIE SYS SWIFT ${_launch}/tests/native/LogTest.swift)
set(_launch_test ${CMAKE_CURRENT_BINARY_DIR}/launchtest.elf)
croi_user_program(${_launch_test} PIE SYS IPC SWIFT ${_launch}/tests/native/Main.swift ${_launch}/tests/native/Apps.swift)
# bin/board-test: the board image's client, what a stable board shows.
set(_board_test ${CMAKE_CURRENT_BINARY_DIR}/boardtest.elf)
croi_user_program(${_board_test} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/board-test/Main.swift ${_native_check})
# bin/dt-test: devmgr on a devicetree machine (D154), rv64's.
set(_dt_test ${CMAKE_CURRENT_BINARY_DIR}/dttest.elf)
croi_user_program(${_dt_test} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/bus/dt/tests/native/Main.swift ${_native_check})
set(_manifests ${_launch}/tests/native/manifests)
# bin/time (D48): UTC from the RTC, on amd64, which alone has the CMOS's
# ports; elsewhere it publishes nothing, so only amd64's bootfs runs it.
set(_time ${CMAKE_CURRENT_BINARY_DIR}/time.elf)
croi_user_program(${_time} PIE SYS SWIFT ${PROJECT_SOURCE_DIR}/services/time/Main.swift
                  ${PROJECT_SOURCE_DIR}/services/time/lib/RTC.swift)
set(_time_bootfs bin/time=${_time})
# bin/bootfs (D71): the boot image as a tree, on every arch; manifests
# mount its bin/ at /bin.
set(_bootfs_service ${CMAKE_CURRENT_BINARY_DIR}/bootfs.elf)
croi_user_program(${_bootfs_service} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/bootfs/Main.swift)
# bin/devmgr and its drivers (V2 item 7c, D74): every arch. etc/drivers is
# every drivers/**/driver.manifest, in path order (DevMgrTests checks the
# same set has no two drivers sharing a rule).
set(_devmgr ${CMAKE_CURRENT_BINARY_DIR}/devmgr.elf)
croi_user_program(${_devmgr} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/devmgr/Main.swift)
set(_edu ${CMAKE_CURRENT_BINARY_DIR}/edu.elf)
croi_user_program(${_edu} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/test/edu/Main.swift)
# bin/proc (V3, D79): /proc, a directory a process, every arch.
set(_proc ${CMAKE_CURRENT_BINARY_DIR}/proc.elf)
croi_user_program(${_proc} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/proc/Main.swift)
# bin/crashd (D191): crash records, and bin/crash-victim, which crashes for its tests; every arch.
set(_crashd_service ${CMAKE_CURRENT_BINARY_DIR}/crashd.elf)
croi_user_program(${_crashd_service} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/crashd/Main.swift)
set(_crash_victim ${CMAKE_CURRENT_BINARY_DIR}/crashvictim.elf)
croi_user_program(${_crash_victim} PIE SYS SWIFT ${PROJECT_SOURCE_DIR}/services/crashd/victim/Main.swift)
# bin/plumber (V2 item 8, D85): plumber(4)'s files, every arch.
set(_plumber ${CMAKE_CURRENT_BINARY_DIR}/plumber.elf)
croi_user_program(${_plumber} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/plumber/Main.swift)
# bin/console (V2 item 8): the log on the framebuffer, every arch.
set(_console ${CMAKE_CURRENT_BINARY_DIR}/console.elf)
croi_user_program(${_console} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/console/Main.swift)
# bin/kbdfs (D83): the keyboard and the console, every arch.
set(_kbdfs ${CMAKE_CURRENT_BINARY_DIR}/kbdfs.elf)
croi_user_program(${_kbdfs} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/kbdfs/Main.swift)
# bin/power (D130): CPPC's highest level and the thermal zones' trips, every arch.
set(_power ${CMAKE_CURRENT_BINARY_DIR}/power.elf)
croi_user_program(${_power} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/power/Main.swift
                  ${PROJECT_SOURCE_DIR}/services/power/lib/Power.swift)
# bin/drive (drive(1)): a user's input from a script, and what each step cost.
set(_drive ${CMAKE_CURRENT_BINARY_DIR}/drive.elf)
croi_user_program(${_drive} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/shell/drive/Main.swift
                  ${PROJECT_SOURCE_DIR}/shell/drive/lib/Script.swift ${PROJECT_SOURCE_DIR}/shell/drive/lib/Png.swift)
# bin/mouse (D83): the pointer, every arch.
set(_mouse ${CMAKE_CURRENT_BINARY_DIR}/mouse.elf)
croi_user_program(${_mouse} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/mouse/Main.swift)
# bin/radharc (D107): the compositor on the boot framebuffer, and
# bin/desktop-test, its first clients (boot-desktop). Only in the
# desktop's images, below.
set(_radharc ${CMAKE_CURRENT_BINARY_DIR}/radharc.elf)
croi_user_program(${_radharc} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/radharc/Main.swift
  ${PROJECT_SOURCE_DIR}/services/radharc/Desk.swift ${PROJECT_SOURCE_DIR}/services/radharc/Display.swift
  ${PROJECT_SOURCE_DIR}/services/radharc/Capture.swift
  INCLUDES ${PROJECT_SOURCE_DIR}/graphics/vulkan/c/include ${PROJECT_SOURCE_DIR}/graphics/venus/c/include)
# bin/tls-test (D190): the TLS 1.3 client against openssl s_server on the
# host, the roots and the other root it is told to distrust in lib/tls (boot-tls).
set(_tls_tests ${PROJECT_SOURCE_DIR}/system/tls/tests)
set(_tls_test ${CMAKE_CURRENT_BINARY_DIR}/tlstest.elf)
croi_user_program(${_tls_test} PIE SYS IPC SWIFT ${_tls_tests}/native/Main.swift ${_native_check})
set(_desktop_test ${CMAKE_CURRENT_BINARY_DIR}/desktoptest.elf)
croi_user_program(${_desktop_test} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/radharc/tests/native/Main.swift)
# bin/minimal, the SDK's reference app, and bin/sdk-test (boot-sdk).
set(_minimal ${CMAKE_CURRENT_BINARY_DIR}/minimal.elf)
croi_user_program(${_minimal} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/sdk/examples/minimal/Main.swift)
# Hot reload (hotreload(2), D122): bin/minimal-hot, minimal hot reloading
# its frame, and the frame's images: version 1, version 2, one whose state
# has another layout, and version 4 beside 10,000 generated lines (boot-reload).
set(_minimal_hot ${CMAKE_CURRENT_BINARY_DIR}/minimalhot.elf)
croi_user_program(${_minimal_hot} PIE SYS IPC EXPORT_DYNAMIC SWIFT ${PROJECT_SOURCE_DIR}/sdk/examples/minimal/hot/Main.swift)
set(_hot_frame ${PROJECT_SOURCE_DIR}/sdk/examples/minimal/hot/Frame.swift)
croi_user_library(${CMAKE_CURRENT_BINARY_DIR}/libminimalframe.so SYS IPC ONONE SWIFT ${_hot_frame})
croi_user_library(${CMAKE_CURRENT_BINARY_DIR}/libminimalframe2.so SYS IPC ONONE SWIFT ${_hot_frame} DEFINES HOT_V2)
croi_user_library(${CMAKE_CURRENT_BINARY_DIR}/libminimalframe3.so SYS IPC ONONE SWIFT ${_hot_frame} DEFINES HOT_LAYOUT2)
# The 10,000 lines: ordinary code (a struct, an enum and a switch over it,
# eighteen lines a time), generated once into the build tree.
set(_hot10k_filler ${CMAKE_CURRENT_BINARY_DIR}/hot10k/Module.swift)
if(NOT EXISTS ${_hot10k_filler})
  set(_filler "// Generated by kernel/CMakeLists.txt: 10,000 lines for reload.module_10k.\n")
  foreach(_i RANGE 1 555)
    string(APPEND _filler "struct Item${_i} {\n  var name: String\n  var count: Int\n  var weight: Double\n"
           "  func total(_ other: Item${_i}) -> Int {\n    let sum: Int = count + other.count\n    return sum\n  }\n}\n"
           "enum Kind${_i} { case a, b, c }\nfunc describe${_i}(_ k: Kind${_i}, _ item: Item${_i}) -> String {\n"
           "  switch k {\n  case .a: return item.name\n  case .b: return \"b\"\n  case .c: return \"c\"\n  }\n}\n\n")
  endforeach()
  file(WRITE ${_hot10k_filler} "${_filler}")
endif()
croi_user_library(${CMAKE_CURRENT_BINARY_DIR}/libhot10k.so SYS IPC ONONE SWIFT ${_hot_frame} ${_hot10k_filler}
                  DEFINES HOT_10K)
add_custom_target(hot-images ALL DEPENDS ${CMAKE_CURRENT_BINARY_DIR}/libminimalframe.so
                  ${CMAKE_CURRENT_BINARY_DIR}/libminimalframe2.so ${CMAKE_CURRENT_BINARY_DIR}/libminimalframe3.so)
add_custom_target(hot10k DEPENDS ${CMAKE_CURRENT_BINARY_DIR}/libhot10k.so)
set(_sdk_test ${CMAKE_CURRENT_BINARY_DIR}/sdktest.elf)
croi_user_program(${_sdk_test} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/sdk/tests/native/Main.swift)
set(_virtio_input ${CMAKE_CURRENT_BINARY_DIR}/virtioinput.elf)
croi_user_program(${_virtio_input} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/input/virtio-input/Main.swift)
# bin/virtio-blk (D106): the block class over virtio-blk, sd(3)'s directory.
# virtio-gpu (D120): the display class over virtio's 2D commands.
set(_virtio_gpu ${CMAKE_CURRENT_BINARY_DIR}/virtiogpu.elf)
croi_user_program(${_virtio_gpu} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/display/virtio-gpu/Main.swift
  ${PROJECT_SOURCE_DIR}/drivers/display/virtio-gpu/Context3D.swift)
# bin/linlon: a Linlon-D6 display engine, the display class by flipping only (linlon(3)).
set(_linlon ${CMAKE_CURRENT_BINARY_DIR}/linlon.elf)
croi_user_program(${_linlon} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/display/linlon/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/display/linlon/lib/Linlon.swift)
# bin/dptx: the Sky1's DisplayPort transmitter, its link and stream (dptx(3), D146).
set(_dptx ${CMAKE_CURRENT_BINARY_DIR}/dptx.elf)
croi_user_program(${_dptx} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/display/dptx/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/display/dptx/lib/DPTX.swift
                  ${PROJECT_SOURCE_DIR}/drivers/display/dptx/lib/PHY.swift
                  ${PROJECT_SOURCE_DIR}/drivers/display/dptx/lib/Stream.swift)
set(_virtio_blk ${CMAKE_CURRENT_BINARY_DIR}/virtioblk.elf)
croi_user_program(${_virtio_blk} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/block/virtio-blk/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/block/virtio-blk/lib/Block.swift
                  ${PROJECT_SOURCE_DIR}/drivers/block/virtio-blk/lib/Disk.swift)
# bin/virtio-snd: the audio class over a virtio sound device, audio(3)'s
# directory (D179, D180).
set(_virtio_snd ${CMAKE_CURRENT_BINARY_DIR}/virtiosnd.elf)
croi_user_program(${_virtio_snd} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/audio/virtio-snd/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/audio/virtio-snd/lib/Sound.swift
                  ${PROJECT_SOURCE_DIR}/drivers/audio/virtio-snd/lib/Engine.swift)
# bin/hda: the audio class over an HD Audio controller and its codec (D179).
file(GLOB _hda_lib CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/drivers/audio/hda/lib/*.swift)
set(_hda ${CMAKE_CURRENT_BINARY_DIR}/hda.elf)
croi_user_program(${_hda} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/audio/hda/Main.swift ${_hda_lib})
# The video class's library (drivers/video/lib, D207), compiled into each program that serves it.
file(GLOB _video_lib CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/drivers/video/lib/*.swift)
# bin/vpu: the Sky1's video engine: its bring-up and its firmware's boot handshake (vpu(3)), and the video
# class's files for it (video(3)).
file(GLOB _vpu_lib CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/drivers/video/vpu/lib/*.swift)
set(_vpu ${CMAKE_CURRENT_BINARY_DIR}/vpu.elf)
croi_user_program(${_vpu} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/video/vpu/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/video/vpu/Device.swift ${PROJECT_SOURCE_DIR}/drivers/video/vpu/Boot.swift
                  ${PROJECT_SOURCE_DIR}/drivers/video/vpu/Codec.swift ${_vpu_lib}
                  ${_video_lib})
# bin/vpu-test (vpu-test(8)): the engine decoding H.264 and HEVC streams of our own writing through the video class, and encoding.
set(_vpu_test ${CMAKE_CURRENT_BINARY_DIR}/vputest.elf)
file(GLOB _vpu_test_h264 CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/drivers/video/h264/*.swift ${PROJECT_SOURCE_DIR}/drivers/video/hevc/*.swift
     ${PROJECT_SOURCE_DIR}/drivers/video/stream/*.swift ${PROJECT_SOURCE_DIR}/drivers/video/vp9/*.swift)
croi_user_program(${_vpu_test} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/video/vpu/native/Main.swift ${_video_lib}
                  ${_vpu_test_h264} ${_native_check})
# bin/video-soft: the video class served by a process, with the software test codec behind it (video-soft(8)).
set(_video_soft ${CMAKE_CURRENT_BINARY_DIR}/videosoft.elf)
croi_user_program(${_video_soft} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/video/soft/Main.swift ${_video_lib})
# The accelerator class's library (drivers/accel/lib, D208), compiled into each program that serves or drives it.
file(GLOB _accel_lib CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/drivers/accel/lib/*.swift)
# bin/zhouyi: the Sky1's NPU: its identification, reset, no-op jobs and models (zhouyi(3)), and the accelerator class's
# files for it (accel(3)).
file(GLOB _zhouyi_lib CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/drivers/accel/zhouyi/lib/*.swift)
# Its test verbs (D209): a debug build's `ctl`, nothing in a release.
if(CROI_DEBUG)
  set(_zhouyi_verbs ${PROJECT_SOURCE_DIR}/drivers/accel/zhouyi/debug/Verbs.swift
                    ${PROJECT_SOURCE_DIR}/drivers/accel/zhouyi/debug/Probes.swift)
else()
  set(_zhouyi_verbs ${PROJECT_SOURCE_DIR}/drivers/accel/zhouyi/release/Verbs.swift)
endif()
set(_zhouyi ${CMAKE_CURRENT_BINARY_DIR}/zhouyi.elf)
croi_user_program(${_zhouyi} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/accel/zhouyi/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/accel/zhouyi/Device.swift ${PROJECT_SOURCE_DIR}/drivers/accel/zhouyi/Jobs.swift ${_zhouyi_verbs} ${PROJECT_SOURCE_DIR}/drivers/accel/zhouyi/Model.swift ${_zhouyi_lib} ${_accel_lib})
# bin/npu-test: the no-op jobs on the NPU through zhouyi(3)'s ctl, and a model run through the accelerator class (npu-test(8)).
set(_npu_test ${CMAKE_CURRENT_BINARY_DIR}/nputest.elf)
croi_user_program(${_npu_test} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/accel/tests/native/Main.swift ${_accel_lib} ${_native_check})
# bin/nvme: the block class over an NVMe controller, sd(3)'s directory.
set(_nvme ${CMAKE_CURRENT_BINARY_DIR}/nvme.elf)
croi_user_program(${_nvme} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/block/nvme/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/block/nvme/lib/Controller.swift)
# bin/sdhci: the block class over an SD host controller and its card, sd(3)'s directory.
set(_sdhci ${CMAKE_CURRENT_BINARY_DIR}/sdhci.elf)
croi_user_program(${_sdhci} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/block/sdhci/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/block/sdhci/lib/Sdhci.swift ${PROJECT_SOURCE_DIR}/drivers/block/sdhci/lib/Host.swift)
# bin/xhci: an xHCI host controller, its hubs and HID boot devices (xhci(3)).
set(_xhci ${CMAKE_CURRENT_BINARY_DIR}/xhci.elf)
croi_user_program(${_xhci} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/usb/xhci/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/usb/xhci/lib/Controller.swift
                  ${PROJECT_SOURCE_DIR}/drivers/usb/xhci/lib/Host.swift ${PROJECT_SOURCE_DIR}/drivers/usb/bus/Bus.swift
                  ${PROJECT_SOURCE_DIR}/drivers/usb/bus/Pages.swift ${PROJECT_SOURCE_DIR}/drivers/usb/bus/Storage.swift
                  ${PROJECT_SOURCE_DIR}/drivers/usb/lib/Descriptors.swift ${PROJECT_SOURCE_DIR}/drivers/usb/lib/DWC3.swift
                  ${PROJECT_SOURCE_DIR}/drivers/usb/lib/Mass.swift)
# bin/ehci: an EHCI host controller, its hubs and HID boot devices (ehci(3)).
set(_ehci ${CMAKE_CURRENT_BINARY_DIR}/ehci.elf)
croi_user_program(${_ehci} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/usb/ehci/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/usb/ehci/lib/Controller.swift ${PROJECT_SOURCE_DIR}/drivers/usb/bus/Bus.swift
                  ${PROJECT_SOURCE_DIR}/drivers/usb/bus/Pages.swift ${PROJECT_SOURCE_DIR}/drivers/usb/bus/Storage.swift
                  ${PROJECT_SOURCE_DIR}/drivers/usb/lib/Descriptors.swift ${PROJECT_SOURCE_DIR}/drivers/usb/lib/Mass.swift)
# bin/scmi: the SCMI agent, the power class (scmi(3)).
set(_scmi ${CMAKE_CURRENT_BINARY_DIR}/scmi.elf)
croi_user_program(${_scmi} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/power/scmi/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/power/scmi/lib/SCMI.swift
                  ${PROJECT_SOURCE_DIR}/drivers/power/scmi/lib/CPPC.swift)
# bin/k1-syscon: the SpacemiT K1's APBC and APMU clocks and resets, and its PLL unit, read (k1-syscon(3)).
set(_k1_syscon ${CMAKE_CURRENT_BINARY_DIR}/k1syscon.elf)
croi_user_program(${_k1_syscon} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/clock/k1-syscon/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/clock/k1-syscon/lib/K1Syscon.swift
                  ${PROJECT_SOURCE_DIR}/drivers/clock/k1-syscon/lib/Plls.swift)
# bin/sky1-reset: the CIX Sky1's two reset controllers, the one owner of each's page (sky1-reset(3)).
set(_sky1_reset ${CMAKE_CURRENT_BINARY_DIR}/sky1reset.elf)
croi_user_program(${_sky1_reset} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/clock/sky1-reset/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/clock/sky1-reset/lib/Sky1Reset.swift)
# bin/sky1-audss: the CIX Sky1's audio clock and reset unit, the one owner of the CRU's page (sky1-audss(3)).
set(_sky1_audss ${CMAKE_CURRENT_BINARY_DIR}/sky1audss.elf)
croi_user_program(${_sky1_audss} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/clock/sky1-audss/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/clock/sky1-audss/lib/Audss.swift)
# bin/mali: an Arm Mali CSF GPU's driver host: probe, reset, firmware boot (mali(3)).
set(_mali ${CMAKE_CURRENT_BINARY_DIR}/mali.elf)
croi_user_program(${_mali} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/gpu/mali/Main.swift ${PROJECT_SOURCE_DIR}/drivers/gpu/mali/Device.swift
                  ${PROJECT_SOURCE_DIR}/drivers/gpu/mali/Backend.swift
                  ${PROJECT_SOURCE_DIR}/drivers/gpu/mali/lib/Link.swift ${PROJECT_SOURCE_DIR}/drivers/gpu/mali/lib/MMU.swift
                  ${PROJECT_SOURCE_DIR}/drivers/gpu/mali/lib/Mali.swift ${PROJECT_SOURCE_DIR}/drivers/gpu/mali/lib/Firmware.swift
                  ${PROJECT_SOURCE_DIR}/drivers/gpu/mali/lib/CSF.swift ${PROJECT_SOURCE_DIR}/drivers/gpu/mali/lib/CSFHost.swift
                  ${PROJECT_SOURCE_DIR}/drivers/gpu/mali/lib/Ring.swift ${PROJECT_SOURCE_DIR}/drivers/gpu/mali/lib/VARange.swift
                  ${PROJECT_SOURCE_DIR}/drivers/gpu/mali/lib/ASSlots.swift ${PROJECT_SOURCE_DIR}/drivers/gpu/mali/lib/Scheduler.swift
                  ${PROJECT_SOURCE_DIR}/drivers/gpu/mali/lib/Control.swift ${PROJECT_SOURCE_DIR}/drivers/gpu/mali/lib/InterfaceText.swift
                  ${PROJECT_SOURCE_DIR}/drivers/gpu/mali/lib/EventLog.swift ${PROJECT_SOURCE_DIR}/drivers/gpu/mali/lib/GPUIRQ.swift
                  # The GPU's page tables are lib/pagetables' (D173 section 4), compiled into the host.
                  ${PROJECT_SOURCE_DIR}/lib/pagetables/PageTables/PageTableFormat.swift
                  ${PROJECT_SOURCE_DIR}/lib/pagetables/PageTables/PageTableBuilder.swift
                  ${PROJECT_SOURCE_DIR}/lib/pagetables/PageTables/GPUPageTable.swift
                  ${PROJECT_SOURCE_DIR}/drivers/gpu/mali/Service.swift ${PROJECT_SOURCE_DIR}/drivers/gpu/mali/ServiceIPC.swift)
# bin/gpu-test (gpu-test(8), D173, D174): a client of the GPU class's csf capset. Its command streams, descriptors
# and compute dispatch are MaliCore's (graphics/mali), compiled in, as are its render pass recipe, tiler and
# framebuffer descriptors, draw state and the triangle's two hand-assembled shaders (Triangle.swift draws it).
set(_gpu_test ${CMAKE_CURRENT_BINARY_DIR}/gputest.elf)
# The compiler (graphics/compiler: the front end, the Valhall ISA and its backend) is compiled in too, on the device
# as at the host: one module here, so the libraries guard their sibling imports with canImport.
file(GLOB _gpu_test_mali CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/graphics/mali/lib/*.swift)
file(GLOB _gpu_test_compiler CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/graphics/compiler/spirv/*.swift
     ${PROJECT_SOURCE_DIR}/graphics/compiler/ir/*.swift ${PROJECT_SOURCE_DIR}/graphics/compiler/passes/*.swift
     ${PROJECT_SOURCE_DIR}/graphics/compiler/valhall/*.swift ${PROJECT_SOURCE_DIR}/graphics/compiler/valhall/backend/lib/*.swift)
croi_user_program(${_gpu_test} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/gpu/tests/native/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/gpu/tests/native/Triangle.swift
                  ${PROJECT_SOURCE_DIR}/drivers/gpu/tests/native/Compiled.swift
                  ${PROJECT_SOURCE_DIR}/drivers/gpu/tests/native/Probes.swift
                  ${PROJECT_SOURCE_DIR}/drivers/gpu/tests/native/HardwareProbes.swift
                  ${PROJECT_SOURCE_DIR}/drivers/gpu/tests/native/Textured.swift
                  ${PROJECT_SOURCE_DIR}/drivers/gpu/tests/native/Ceiling.swift
                  ${PROJECT_SOURCE_DIR}/drivers/gpu/tests/native/generated/CeilingShaders.swift
                  ${PROJECT_SOURCE_DIR}/drivers/gpu/tests/native/generated/TexturedShaders.swift
                  ${PROJECT_SOURCE_DIR}/drivers/gpu/tests/native/generated/HandProbes.swift
                  ${_native_check}
                  ${PROJECT_SOURCE_DIR}/drivers/gpu/tests/native/generated/ProbeShaders.swift
                  ${PROJECT_SOURCE_DIR}/drivers/gpu/tests/native/generated/CompilerShaders.swift
                  ${_gpu_test_mali} ${_gpu_test_compiler}
                  STACK 1048576)
# bin/loinnir-test (loinnir(2), D121, D174 section 5): Loinnir's draw tests on the core of the GPU offered. boot-venus
# runs it on Venus's Vulkan; the board's images start it on the Mali driver (board-test does), where it says
# `ok: Loinnir drew a triangle on the core`.
set(_loinnir_test ${CMAKE_CURRENT_BINARY_DIR}/loinnirtest.elf)
croi_user_program(${_loinnir_test} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/graphics/loinnir/tests/native/Main.swift
  ${PROJECT_SOURCE_DIR}/graphics/loinnir/tests/native/CoreCases.swift
  ${PROJECT_SOURCE_DIR}/graphics/loinnir/tests/native/generated/LoinnirShaders.swift
  ${PROJECT_SOURCE_DIR}/graphics/loinnir/tests/native/CoreFeatures.swift
  ${PROJECT_SOURCE_DIR}/graphics/loinnir/tests/native/CoreFrames.swift
  ${PROJECT_SOURCE_DIR}/graphics/loinnir/tests/native/CoreBeside.swift
  ${PROJECT_SOURCE_DIR}/graphics/loinnir/tests/native/ResourceCases.swift
  ${PROJECT_SOURCE_DIR}/graphics/loinnir/tests/native/TransferCases.swift
  ${PROJECT_SOURCE_DIR}/graphics/loinnir/tests/native/CoreTexelBuffers.swift
  ${PROJECT_SOURCE_DIR}/graphics/loinnir/tests/native/CoreIntegers.swift
  ${PROJECT_SOURCE_DIR}/graphics/loinnir/tests/native/CorePacked.swift
  ${PROJECT_SOURCE_DIR}/graphics/loinnir/tests/native/CoreArrays.swift
  ${PROJECT_SOURCE_DIR}/graphics/loinnir/tests/native/ElsewhereCases.swift
  ${PROJECT_SOURCE_DIR}/graphics/loinnir/tests/native/PipelineCases.swift
  ${PROJECT_SOURCE_DIR}/graphics/loinnir/tests/native/PipelineCases2.swift
  ${PROJECT_SOURCE_DIR}/graphics/loinnir/tests/native/ExtendedStateCases.swift
  ${PROJECT_SOURCE_DIR}/graphics/loinnir/tests/native/CoreIncremental.swift
  ${_native_check}
  INCLUDES ${PROJECT_SOURCE_DIR}/graphics/vulkan/c/include ${PROJECT_SOURCE_DIR}/graphics/venus/c/include)
set(_loinnir_tests ${PROJECT_SOURCE_DIR}/graphics/loinnir/tests/native)
# bin/virtio-net (D82): the net class over virtio-net, ether(3)'s directory.
set(_virtio_net ${CMAKE_CURRENT_BINARY_DIR}/virtionet.elf)
croi_user_program(${_virtio_net} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/net/virtio-net/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/net/virtio-net/lib/NetBackend.swift)
# bin/rge: the net class over the Realtek RTL8126, ether(3)'s directory.
set(_rge ${CMAKE_CURRENT_BINARY_DIR}/rge.elf)
croi_user_program(${_rge} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/net/rge/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/net/rge/lib/Chip.swift ${PROJECT_SOURCE_DIR}/drivers/net/rge/lib/Rings.swift
                  ${PROJECT_SOURCE_DIR}/drivers/net/rge/lib/RTL8126Code.swift)
# bin/k1-pinctrl: the SpacemiT K1's pin controller, a provider of pin states.
set(_k1_pinctrl ${CMAKE_CURRENT_BINARY_DIR}/k1pinctrl.elf)
croi_user_program(${_k1_pinctrl} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/pinctrl/k1-pinctrl/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/pinctrl/k1-pinctrl/lib/K1Pinctrl.swift)
# bin/k1-gpio: the SpacemiT K1's GPIO controller, a provider of GPIOs.
set(_k1_gpio ${CMAKE_CURRENT_BINARY_DIR}/k1gpio.elf)
croi_user_program(${_k1_gpio} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/gpio/k1-gpio/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/gpio/k1-gpio/lib/K1Gpio.swift)
# bin/cdns-gpio: the CIX Sky1's Cadence GPIO controllers, providers of GPIOs.
set(_cdns_gpio ${CMAKE_CURRENT_BINARY_DIR}/cdnsgpio.elf)
croi_user_program(${_cdns_gpio} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/gpio/cdns-gpio/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/gpio/cdns-gpio/lib/CdnsGpio.swift)
# bin/k1-pcie: a SpacemiT K1 PCIe host, its bus given to devmgr.
set(_k1_pcie ${CMAKE_CURRENT_BINARY_DIR}/k1pcie.elf)
croi_user_program(${_k1_pcie} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/bus/k1-pcie/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/bus/k1-pcie/lib/K1Pcie.swift)
# bin/k1-pcie-phy: the SpacemiT K1's PCIe PHYs, providers of PHYs.
set(_k1_pcie_phy ${CMAKE_CURRENT_BINARY_DIR}/k1pciephy.elf)
croi_user_program(${_k1_pcie_phy} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/phy/k1-pcie-phy/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/phy/k1-pcie-phy/lib/K1PciePhy.swift)
# bin/k1-usb2-phy: the SpacemiT K1's USB 2 PHY, a provider of a PHY.
set(_k1_usb2_phy ${CMAKE_CURRENT_BINARY_DIR}/k1usb2phy.elf)
croi_user_program(${_k1_usb2_phy} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/phy/k1-usb2-phy/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/phy/k1-usb2-phy/lib/K1Usb2Phy.swift)
# bin/k1-i2c: a SpacemiT K1 I2C controller, its bus served (D158).
set(_k1_i2c ${CMAKE_CURRENT_BINARY_DIR}/k1i2c.elf)
croi_user_program(${_k1_i2c} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/i2c/k1-i2c/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/i2c/k1-i2c/lib/K1I2C.swift)
# bin/cdns-i2c: a CIX Sky1 I2C controller (Cadence r1p14), its bus served (D158).
set(_cdns_i2c ${CMAKE_CURRENT_BINARY_DIR}/cdnsi2c.elf)
croi_user_program(${_cdns_i2c} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/i2c/cdns-i2c/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/i2c/cdns-i2c/lib/CdnsI2C.swift)
# bin/cdns-spi: a CIX Sky1 SPI controller (Cadence r1p6), its bus served (D212).
set(_cdns_spi ${CMAKE_CURRENT_BINARY_DIR}/cdnsspi.elf)
croi_user_program(${_cdns_spi} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/spi/cdns-spi/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/spi/cdns-spi/lib/CdnsSPI.swift)
# bin/p1: the SpacemiT P1 PMIC, on an I2C bus: regulators, RTC, power off.
set(_p1 ${CMAKE_CURRENT_BINARY_DIR}/p1.elf)
croi_user_program(${_p1} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/power/p1/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/power/p1/lib/P1.swift)

# bin/rx8900: the Epson RX8900 real-time clock, on an I2C bus (the Orange Pi 6 Plus's).
set(_rx8900 ${CMAKE_CURRENT_BINARY_DIR}/rx8900.elf)
croi_user_program(${_rx8900} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/rtc/rx8900/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/rtc/rx8900/lib/RX8900.swift)
# bin/rts5453: a Realtek RTS5453H USB-C PD controller, on an I2C bus (the Orange Pi 6 Plus's two).
set(_rts5453 ${CMAKE_CURRENT_BINARY_DIR}/rts5453.elf)
croi_user_program(${_rts5453} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/typec/rts5453/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/typec/rts5453/lib/RTS5453.swift)
# bin/k1-tsensor: the SpacemiT K1's thermal sensor, read for the tree's zones (D160).
set(_k1_tsensor ${CMAKE_CURRENT_BINARY_DIR}/k1tsensor.elf)
croi_user_program(${_k1_tsensor} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/thermal/k1-tsensor/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/thermal/k1-tsensor/lib/K1Tsensor.swift)
# bin/regulator-fixed: a fixed regulator, a provider of a supply.
set(_regulator_fixed ${CMAKE_CURRENT_BINARY_DIR}/regulatorfixed.elf)
croi_user_program(${_regulator_fixed} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/power/regulator-fixed/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/power/regulator-fixed/lib/FixedRegulator.swift)
# bin/k1-emac: the net class over the SpacemiT K1's Ethernet MAC, ether(3)'s directory.
set(_k1_emac ${CMAKE_CURRENT_BINARY_DIR}/k1emac.elf)
croi_user_program(${_k1_emac} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/net/k1-emac/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/net/k1-emac/lib/Emac.swift ${PROJECT_SOURCE_DIR}/drivers/net/k1-emac/lib/Mac.swift
                  ${PROJECT_SOURCE_DIR}/drivers/net/k1-emac/lib/Rings.swift)
# bin/net (D79): the network stack, /net's protocols, every arch.
set(_net ${CMAKE_CURRENT_BINARY_DIR}/net.elf)
croi_user_program(${_net} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/net/Main.swift)
# bin/cs and bin/dns (D79): names, /net/cs and /net/dns, with the database
# at lib/ndb.
set(_cs ${CMAKE_CURRENT_BINARY_DIR}/cs.elf)
croi_user_program(${_cs} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/ndb/cs/Main.swift)
set(_dns ${CMAKE_CURRENT_BINARY_DIR}/dns.elf)
croi_user_program(${_dns} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/ndb/dns/Main.swift)
set(_ndb ${PROJECT_SOURCE_DIR}/services/ndb)
# bin/9gate (D77, D78): 9P2000 between nodes, over Noise IK.
set(_9gate ${CMAKE_CURRENT_BINARY_DIR}/gate.elf)  # a module named gate: 9gate is no identifier
croi_user_program(${_9gate} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/9gate/9gate/Main.swift)
set(_9gate_manifest ${PROJECT_SOURCE_DIR}/services/9gate/9gate/9gate.manifest)
# bin/factotum (D75): keys, and the protocols run with them.
set(_factotum ${CMAKE_CURRENT_BINARY_DIR}/factotum.elf)
croi_user_program(${_factotum} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/factotum/Main.swift)
set(_factotum_manifest ${PROJECT_SOURCE_DIR}/services/factotum/factotum.manifest)
# bin/ramdisk (ramdisk(4)): a disk in memory, sd(3)'s directory; and
# bin/fs (fs(4)), a Taisce volume on it (D8).
set(_ramdisk ${CMAKE_CURRENT_BINARY_DIR}/ramdisk.elf)
croi_user_program(${_ramdisk} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/ramdisk/Main.swift)
set(_ramdisk_manifest ${PROJECT_SOURCE_DIR}/services/ramdisk/ramdisk.manifest)
set(_fs ${CMAKE_CURRENT_BINARY_DIR}/fsservice.elf)  # its module's name, fs, would differ from Fs only by case
croi_user_program(${_fs} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/fs/Main.swift)
set(_fs_manifest ${PROJECT_SOURCE_DIR}/services/fs/fs.manifest)
# bin/send (send(1), D153): a snapshot's stream from fs's send to a receive.
set(_send ${CMAKE_CURRENT_BINARY_DIR}/sendcmd.elf)
croi_user_program(${_send} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/fs/send/Main.swift)
# bin/disk (disk(1), D185): a disk's partitions, listed and changed through sd(3).
set(_disk ${CMAKE_CURRENT_BINARY_DIR}/diskcmd.elf)
croi_user_program(${_disk} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/block/disk/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/block/disk/lib/DiskTool.swift ${_native_check})
# bin/crash-test (crash-test(8)): Taisce through power cuts, in the board's desktop image.
set(_crash_test ${CMAKE_CURRENT_BINARY_DIR}/crashtest.elf)
croi_user_program(${_crash_test} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/fs/crash-test/Main.swift
                  ${PROJECT_SOURCE_DIR}/services/fs/crash-test/lib/CrashPlan.swift)
# The board tools (D79): rc scripts over ctl files.
set(_scripts ${PROJECT_SOURCE_DIR}/shell/scripts)
# bin/cpu (D77): the cpu server, only in the cpu images below.
set(_cpu ${CMAKE_CURRENT_BINARY_DIR}/cpu.elf)
croi_user_program(${_cpu} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/cpu/Main.swift)
# bin/swarm (D152): the swarm file and this node's roles, in the cpu images.
set(_swarm ${CMAKE_CURRENT_BINARY_DIR}/swarm.elf)
croi_user_program(${_swarm} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/swarm/swarm/Main.swift)
file(GLOB_RECURSE _driver_manifests CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/drivers/*/driver.manifest)
list(SORT _driver_manifests)
set(_drivers_index ${CMAKE_CURRENT_BINARY_DIR}/drivers.index)
add_custom_command(OUTPUT ${_drivers_index}
  COMMAND ${CMAKE_COMMAND} -E cat ${_driver_manifests} > ${_drivers_index}
  DEPENDS ${_driver_manifests}
  COMMENT "Collecting the drivers' match records")
set(CROI_DEVMGR_IOPORT "")
set(CROI_DEVMGR_SMC "")
if(CROI_ARCH STREQUAL amd64)
  set(CROI_DEVMGR_IOPORT "resource ioport")
elseif(CROI_ARCH STREQUAL arm64)
  set(CROI_DEVMGR_SMC "resource smc")
endif()
set(_devmgr_manifest ${CMAKE_CURRENT_BINARY_DIR}/devmgr.manifest)
configure_file(${PROJECT_SOURCE_DIR}/drivers/devmgr/devmgr.manifest.in ${_devmgr_manifest} @ONLY)
set(CROI_LAUNCH_TEST_USES "")
if(CROI_ARCH STREQUAL amd64)
  list(APPEND _time_bootfs etc/manifests/time.manifest=${_manifests}/time.manifest)
  set(CROI_LAUNCH_TEST_USES "use time")
elseif(CROI_ARCH STREQUAL arm64 OR CROI_ARCH STREQUAL rv64)
  # arm64 and rv64: the clock is a driver's (time(8)).
  list(APPEND _time_bootfs etc/manifests/time.manifest=${PROJECT_SOURCE_DIR}/services/time/time-devmgr.manifest)
endif()
set(_launch_test_manifest ${CMAKE_CURRENT_BINARY_DIR}/launch-test.manifest)
configure_file(${_manifests}/launch-test.manifest.in ${_launch_test_manifest} @ONLY)
# The manual (D86): man/'s pages at lib/man/, with the index vx writes
# from them; manifests mount it at /lib/man.
file(GLOB _man_pages RELATIVE ${PROJECT_SOURCE_DIR}/man CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/man/[1-8]/*)
list(SORT _man_pages)
set(_man_bootfs)
set(_man_files)
foreach(_p ${_man_pages})
  list(APPEND _man_bootfs lib/man/${_p}=${PROJECT_SOURCE_DIR}/man/${_p})
  list(APPEND _man_files ${PROJECT_SOURCE_DIR}/man/${_p})
endforeach()
set(_man_index ${CMAKE_CURRENT_BINARY_DIR}/man.index)
add_custom_command(OUTPUT ${_man_index}
  COMMAND ${VX} man --index ${_man_index}
  WORKING_DIRECTORY ${PROJECT_SOURCE_DIR}
  DEPENDS ${_man_files} vx ${VX}
  COMMENT "Indexing the manual")
# Tier 1's programs (D47), when the *-vectraos toolchain has been built.
include(${PROJECT_SOURCE_DIR}/cmake/Tier1.cmake)
croi_tier1(_tier1_bootfs _tier1_files)
# vulkan-test (user/tier1/vulkan-test.c, D174 step 5), where tier 1 is built: the Vulkan layer's check, which boot-venus
# runs as a service and the board's images start as an app. Without tier 1 (a Mac's board images) these stay empty.
get_property(_vulkan_test GLOBAL PROPERTY CROI_TIER1_VULKAN_TEST)
set(_vulkan_test_entries)
set(_vulkan_test_board_entries)
set(_vulkan_present_entries)
set(_vulkan_present_board_entries)
if(_vulkan_test)
  set(_vulkan_test_entries bin/vulkan-test=${_vulkan_test}
      etc/manifests/vulkan-test.manifest=${PROJECT_SOURCE_DIR}/user/tier1/vulkan-test.manifest)
  get_property(_vulkan_present GLOBAL PROPERTY CROI_TIER1_VULKAN_PRESENT)
  if(_vulkan_present)
    list(APPEND _vulkan_test_entries bin/vulkan-present=${_vulkan_present}
         etc/manifests/vulkan-present.manifest=${PROJECT_SOURCE_DIR}/user/tier1/vulkan-present.manifest)
    set(_vulkan_present_board_entries bin/vulkan-present=${_vulkan_present}
        etc/manifests/vulkan-present.manifest=${PROJECT_SOURCE_DIR}/user/tier1/vulkan-present-board.manifest)
  endif()
  set(_vulkan_test_board_entries bin/vulkan-test=${_vulkan_test}
      etc/manifests/vulkan-test.manifest=${PROJECT_SOURCE_DIR}/user/tier1/vulkan-test-board.manifest)
  # gl-test (user/tier1/gl-test.c, D183): OpenGL ES and EGL's check, beside vulkan-test in both.
  get_property(_gl_test GLOBAL PROPERTY CROI_TIER1_GL_TEST)
  if(_gl_test)
    list(APPEND _vulkan_test_entries bin/gl-test=${_gl_test}
         etc/manifests/gl-test.manifest=${PROJECT_SOURCE_DIR}/user/tier1/gl-test.manifest)
    list(APPEND _vulkan_test_board_entries bin/gl-test=${_gl_test}
         etc/manifests/gl-test.manifest=${PROJECT_SOURCE_DIR}/user/tier1/gl-test-board.manifest)
  endif()
endif()
# glmark2 (D183, cmake/Glmark2.cmake), where tier 1 and its port are built: the program, its data at lib/glmark2
# and its manifest, in the board's desktop image only, which runs it.
get_property(_glmark2 GLOBAL PROPERTY CROI_TIER1_GLMARK2)
set(_glmark2_entries)
if(_glmark2)
  get_property(_glmark2_data GLOBAL PROPERTY CROI_TIER1_GLMARK2_DATA)
  set(_glmark2_entries bin/glmark2-es2-vectraos=${_glmark2} ${_glmark2_data}
      etc/manifests/glmark2.manifest=${PROJECT_SOURCE_DIR}/ports/glmark2/glmark2.manifest)
endif()
# vkmark (vkmark(8), cmake/Vkmark.cmake), where tier 1, the Vulkan layer and its port are built: the program, its data at
# lib/vkmark and its manifest, in the board's desktop image, which runs it as an app.
get_property(_vkmark GLOBAL PROPERTY CROI_TIER1_VKMARK)
set(_vkmark_entries)
if(_vkmark)
  get_property(_vkmark_data GLOBAL PROPERTY CROI_TIER1_VKMARK_DATA)
  set(_vkmark_entries bin/vkmark=${_vkmark} ${_vkmark_data}
      etc/manifests/vkmark.manifest=${PROJECT_SOURCE_DIR}/ports/vkmark/vkmark.manifest)
endif()
set(CROI_BOOTFS_IMAGE ${CMAKE_BINARY_DIR}/bootfs.img PARENT_SCOPE)
set(_bootfs_entries bin/m2=${_m2} bin/sys-test=${_sys_test} bin/dl-test=${_dl_test}
          lib/libdltest.so=${_dl_c} lib/libdlswift.so=${_dl_swift} bin/link-test=${_link_test} bin/link-stale=${_link_stale}
          lib/liblinka.so=${_link_a} lib/liblinkb.so=${_link_b} bin/trace-test=${_trace_test} bin/ipc-test=${_ipc_test}
          bin/node-test=${_node_test} bin/acpi-test=${_acpi_test} bin/irq-test=${_irq_test} bin/pci-test=${_pci_test} bin/warmboot-test=${_warmboot_test} bin/wedge=${_wedge}
          bin/launcher=${_launcher} etc/launcher/apps=${_launch}/launcher/apps
          bin/launch-service=${_launch_service} bin/launch-app=${_launch_app}
          bin/launch-test=${_launch_test} etc/manifests/a.manifest=${_manifests}/a.manifest
          etc/manifests/b.manifest=${_manifests}/b.manifest
          etc/manifests/launch-test.manifest=${_launch_test_manifest} ${_time_bootfs}
          bin/bootfs=${_bootfs_service} etc/manifests/bootfs.manifest=${_manifests}/bootfs.manifest
          bin/devmgr=${_devmgr} bin/edu=${_edu} bin/virtio-input=${_virtio_input} bin/virtio-net=${_virtio_net} bin/rge=${_rge} bin/virtio-blk=${_virtio_blk} bin/virtio-snd=${_virtio_snd} bin/hda=${_hda} bin/nvme=${_nvme} bin/sdhci=${_sdhci} bin/xhci=${_xhci} bin/ehci=${_ehci} bin/scmi=${_scmi} bin/k1-syscon=${_k1_syscon} bin/sky1-reset=${_sky1_reset} bin/sky1-audss=${_sky1_audss} bin/k1-emac=${_k1_emac} bin/k1-pinctrl=${_k1_pinctrl} bin/k1-gpio=${_k1_gpio} bin/cdns-gpio=${_cdns_gpio} bin/k1-pcie=${_k1_pcie} bin/k1-pcie-phy=${_k1_pcie_phy} bin/k1-usb2-phy=${_k1_usb2_phy} bin/k1-i2c=${_k1_i2c} bin/cdns-i2c=${_cdns_i2c} bin/cdns-spi=${_cdns_spi} bin/p1=${_p1} bin/rx8900=${_rx8900} bin/rts5453=${_rts5453} bin/k1-tsensor=${_k1_tsensor} bin/regulator-fixed=${_regulator_fixed} bin/mali=${_mali} bin/virtio-gpu=${_virtio_gpu} bin/linlon=${_linlon} bin/dptx=${_dptx} bin/vpu=${_vpu} bin/zhouyi=${_zhouyi} etc/drivers=${_drivers_index}
          etc/manifests/devmgr.manifest=${_devmgr_manifest}
          bin/kbdfs=${_kbdfs} etc/manifests/kbdfs.manifest=${PROJECT_SOURCE_DIR}/services/kbdfs/kbdfs.manifest
          bin/mouse=${_mouse} etc/manifests/mouse.manifest=${PROJECT_SOURCE_DIR}/services/mouse/mouse.manifest
          bin/power=${_power} etc/manifests/power.manifest=${PROJECT_SOURCE_DIR}/services/power/power.manifest
          bin/drive=${_drive}
          bin/console=${_console} etc/manifests/console.manifest=${PROJECT_SOURCE_DIR}/services/console/console.manifest
          bin/plumber=${_plumber} etc/manifests/plumber.manifest=${PROJECT_SOURCE_DIR}/services/plumber/plumber.manifest
          ${_man_bootfs} lib/man/index=${_man_index}
          bin/proc=${_proc} etc/manifests/proc.manifest=${PROJECT_SOURCE_DIR}/services/proc/proc.manifest
          bin/crashd=${_crashd_service} etc/manifests/crashd.manifest=${PROJECT_SOURCE_DIR}/services/crashd/crashd.manifest
          bin/crash-victim=${_crash_victim}
          bin/net=${_net} etc/manifests/net.manifest=${PROJECT_SOURCE_DIR}/services/net/net.manifest
          bin/cs=${_cs} etc/manifests/cs.manifest=${_ndb}/cs/cs.manifest
          bin/dns=${_dns} etc/manifests/dns.manifest=${_ndb}/dns/dns.manifest
          lib/ndb/local=${_ndb}/db/local lib/ndb/common=${_ndb}/db/common
          bin/9gate=${_9gate} etc/manifests/9gate.manifest=${_9gate_manifest}
          bin/factotum=${_factotum} etc/manifests/factotum.manifest=${_factotum_manifest}
          lib/factotum/keys=${PROJECT_SOURCE_DIR}/services/factotum/keys
          bin/ramdisk=${_ramdisk}
          bin/fs=${_fs} etc/manifests/fs.manifest=${_fs_manifest} bin/send=${_send} bin/disk=${_disk}
          bin/log=${_scripts}/log bin/restart=${_scripts}/restart bin/reboot=${_scripts}/reboot
          bin/poweroff=${_scripts}/poweroff bin/warmboot=${_scripts}/warmboot bin/trace=${_scripts}/trace
          ${_tier1_bootfs})
# <name>.img, a bootfs image (vx mkbootfs) of `entries` (path=file): it is
# rebuilt when vx or any file it holds changes; target <name>.
# Each image's etc/release (about(4)): the commit and its date, the kernel, the
# arch, and the machine the image is for: the Orange Pi 6 Plus for the board's
# images, QEMU's otherwise. Rewritten when HEAD moves.
execute_process(COMMAND git rev-parse --git-path logs/HEAD WORKING_DIRECTORY ${PROJECT_SOURCE_DIR}
                OUTPUT_VARIABLE _head_log OUTPUT_STRIP_TRAILING_WHITESPACE ERROR_QUIET)
if(_head_log AND NOT IS_ABSOLUTE "${_head_log}")
  set(_head_log ${PROJECT_SOURCE_DIR}/${_head_log})
endif()
set(_head_log_dep)
if(_head_log AND EXISTS "${_head_log}")
  set(_head_log_dep ${_head_log})
endif()
function(croi_bootfs name comment)
  set(_files)
  foreach(_entry ${ARGN})
    string(FIND "${_entry}" "=" _at)
    math(EXPR _at "${_at} + 1")
    string(SUBSTRING "${_entry}" ${_at} -1 _file)
    list(APPEND _files ${_file})
  endforeach()
  if(name MATCHES "^bootfs-board")
    set(_machine "Orange Pi 6 Plus")
    set(_soc "CIX Sky1")
  else()
    set(_machine "QEMU virtual machine")
    set(_soc "")
  endif()
  set(_release ${CMAKE_BINARY_DIR}/release/${name})
  add_custom_command(OUTPUT ${_release}
    COMMAND ${CMAKE_COMMAND} -DOUT=${_release} -DSRC=${PROJECT_SOURCE_DIR} -DARCH=${CROI_ARCH}
            "-DMACHINE=${_machine}" "-DSOC=${_soc}" -P ${PROJECT_SOURCE_DIR}/cmake/WriteRelease.cmake
    DEPENDS ${PROJECT_SOURCE_DIR}/cmake/WriteRelease.cmake ${_head_log_dep}
    COMMENT "Writing ${name}'s etc/release")
  add_custom_command(OUTPUT ${CMAKE_BINARY_DIR}/${name}.img
    COMMAND ${VX} mkbootfs ${CMAKE_BINARY_DIR}/${name}.img ${ARGN} etc/release=${_release}
    DEPENDS ${_files} ${_release} vx ${VX}
    COMMENT "${comment}")
  add_custom_target(${name} DEPENDS ${CMAKE_BINARY_DIR}/${name}.img)
endfunction()
croi_bootfs(bootfs "Building bootfs"
  ${_bootfs_entries})
# boot-tls's (D190): bootfs and bin/tls-test with the test PKI's roots in
# lib/tls. Only this image has them: the roots' keys are in the tree
# (system/tls/tests/pki), and an image ships no roots (tls(2)).
croi_bootfs(bootfs-tls "Building bootfs for boot-tls"
  ${_bootfs_entries}
  bin/tls-test=${_tls_test} etc/manifests/tls-test.manifest=${_tls_tests}/native/tls-test.manifest
  lib/tls/roots.pem=${_tls_tests}/pki/roots.pem lib/tls/other-root.pem=${_tls_tests}/pki/other-root.pem)
# glmark2 started by userboot in QEMU (glmark2(8)): how far it gets without a GPU's EGL.
if(_glmark2_entries)
  croi_bootfs(bootfs-glmark2 "Building bootfs for glmark2 in QEMU" ${_bootfs_entries} ${_glmark2_entries})
endif()
# boot-warmboot's (D101): bootfs and this build's kernel at
# lib/warm/kernel.elf, which bin/warmboot-test warm-boots into.
croi_bootfs(bootfs-warmboot "Building bootfs for boot-warmboot"
  ${_bootfs_entries}
  lib/warm/kernel.elf=$<TARGET_FILE:kernel>)
# The cpu images (D77): bootfs and the cpu server, its manifest and the
# keys of the terminals it answers (lib/cpu/terminal). A node's own key
# is no image's: factotum makes it on first boot (D152).
# bootfs-cpu-test.img has the tests' keys, the node's pinned too
# (boot-cpu); bootfs-cpu.img the ones vx boot --cpu writes to cpu/terminal.
# Without the launcher's own test and its services, which judge a normal
# image.
set(_cpu_image_entries ${_bootfs_entries})
list(FILTER _cpu_image_entries EXCLUDE REGEX "^(bin/launch-test|etc/manifests/(launch-test|a|b|fs)\\.manifest|lib/factotum/keys)=")
# fs with a daily snapshot (D153).
list(APPEND _cpu_image_entries etc/manifests/fs.manifest=${PROJECT_SOURCE_DIR}/services/fs/fs-cpu.manifest)
# bin/update (update(8), D202): the installed system's files replaced on its ESP, from a cpu session.
set(_update ${CMAKE_CURRENT_BINARY_DIR}/update.elf)
croi_user_program(${_update} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/system/update/Main.swift ${PROJECT_SOURCE_DIR}/system/update/lib/UpdatePlan.swift ${PROJECT_SOURCE_DIR}/lib/bootslot/BootSlot/BootSlot.swift)
set(_cpu_entries bin/update=${_update} bin/cpu=${_cpu} etc/manifests/cpu.manifest=${PROJECT_SOURCE_DIR}/services/cpu/cpu.manifest
          bin/swarm=${_swarm} etc/manifests/swarm.manifest=${PROJECT_SOURCE_DIR}/services/swarm/swarm/swarm.manifest
          etc/launcher/push=${PROJECT_SOURCE_DIR}/system/launch/launcher/push
          bin/minimal-hot=${_minimal_hot}
          etc/manifests/minimal-hot.manifest=${PROJECT_SOURCE_DIR}/sdk/examples/minimal/hot/minimal-hot.manifest)
set(_cpu_test_key ${PROJECT_SOURCE_DIR}/services/cpu/tests/terminal.pub)
set(_cpu_test_node ${PROJECT_SOURCE_DIR}/services/cpu/tests/node.keys)
croi_bootfs(bootfs-cpu-test "Building bootfs for boot-cpu"
  ${_cpu_image_entries} ${_cpu_entries}
  lib/cpu/terminal=${_cpu_test_key} lib/factotum/keys=${_cpu_test_node})
# vx boot --cpu's image has D127's rows too (tools/peer-bench, where tier 1
# is built), run from a cpu session: on amd64 under KVM, the column beside
# Fuchsia's in the same VM (tools/peer-bench/README.md).
get_property(_peer_bench GLOBAL PROPERTY CROI_TIER1_PEER_BENCH)
croi_bootfs(bootfs-cpu "Building bootfs for vx boot --cpu"
  ${_cpu_image_entries} ${_cpu_entries} ${_peer_bench}
  lib/cpu/terminal=${CMAKE_BINARY_DIR}/cpu/terminal lib/factotum/keys=${PROJECT_SOURCE_DIR}/services/factotum/keys)
# The faces Kit's programs choose from (data/fonts, with their licences):
# lib/fonts/<family>/<file>.
file(GLOB _font_files RELATIVE ${PROJECT_SOURCE_DIR}/data/fonts CONFIGURE_DEPENDS
     ${PROJECT_SOURCE_DIR}/data/fonts/*/*.ttf ${PROJECT_SOURCE_DIR}/data/fonts/*/*.otf
     ${PROJECT_SOURCE_DIR}/data/fonts/*/OFL.txt ${PROJECT_SOURCE_DIR}/data/fonts/*/LICENSE.md)
list(FILTER _font_files EXCLUDE REGEX "^spleen/")
set(_font_entries)
foreach(_f ${_font_files})
  list(APPEND _font_entries lib/fonts/${_f}=${PROJECT_SOURCE_DIR}/data/fonts/${_f})
endforeach()
# The apps' icons (ui/icons/files, iconsgen(1)): lib/icons/<file>, which manifests' `icon` names
# and Deskbar reads.
file(GLOB _icon_files RELATIVE ${PROJECT_SOURCE_DIR}/ui/icons/files CONFIGURE_DEPENDS
     ${PROJECT_SOURCE_DIR}/ui/icons/files/*.icon)
set(_icon_entries)
foreach(_f ${_icon_files})
  list(APPEND _icon_entries lib/icons/${_f}=${PROJECT_SOURCE_DIR}/ui/icons/files/${_f})
endforeach()
# The board images: every service, the console and its shell among them,
# with fs on an NVMe disk's taisce partition
# (services/fs/fs-nvme.manifest), and without the test programs or the
# launcher's own test and its services. bootfs-board.img runs until
# bin/board-test ends; bootfs-board-cpu.img is the board's V3 link, with
# a cpu server for this terminal (the keys `vx cpu-keys` writes), which
# vx remote boot --image board-cpu sends.
set(_board_entries ${_bootfs_entries})
list(FILTER _board_entries EXCLUDE REGEX "^(bin/(m2|sys-test|dl-test|link-test|link-stale|trace-test|ipc-test|node-test|acpi-test|irq-test|pci-test|warmboot-test|launch-service|launch-app|launch-test)|lib/lib(dltest|dlswift|linka|linkb)\\.so|lib/factotum/keys|etc/manifests/(launch-test|a|b|fs)\\.manifest)=")
list(APPEND _board_entries etc/manifests/fs.manifest=${PROJECT_SOURCE_DIR}/services/fs/fs-nvme.manifest
  bin/gpu-test=${_gpu_test} etc/manifests/gpu-test.manifest=${PROJECT_SOURCE_DIR}/drivers/gpu/tests/native/gpu-test.manifest
  bin/vpu-test=${_vpu_test} etc/manifests/vpu-test.manifest=${PROJECT_SOURCE_DIR}/drivers/video/vpu/native/vpu-test.manifest
  lib/video/vp9-lossless.ivf=${PROJECT_SOURCE_DIR}/drivers/video/vpu/native/vp9-lossless.ivf
  bin/npu-test=${_npu_test} etc/manifests/npu-test.manifest=${PROJECT_SOURCE_DIR}/drivers/accel/tests/native/npu-test.manifest
  bin/loinnir-test=${_loinnir_test} etc/manifests/loinnir-test.manifest=${_loinnir_tests}/loinnir-test-board.manifest
  ${_vulkan_test_board_entries})
# The firmware packages of this arch (D164, firmware/packages/*.pkg), from
# the cache `vx firmware fetch` fills: lib/firmware/PATH in the board images
# only. A file the cache lacks is left out (the driver says `no firmware`);
# one whose SHA-256 isn't its record's stops the configure.
file(GLOB _firmware_packages CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/firmware/packages/*.pkg)
set(_firmware_entries)
foreach(_pkg ${_firmware_packages})
  set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${_pkg})
  file(STRINGS ${_pkg} _pkg_arch REGEX "^arch ")
  if(NOT _pkg_arch STREQUAL "arch ${CROI_ARCH}")
    continue()
  endif()
  file(STRINGS ${_pkg} _pkg_files REGEX "^file ")
  foreach(_line ${_pkg_files})
    string(REPLACE " " ";" _words "${_line}")
    list(GET _words 1 _path)
    list(GET _words 2 _sha)
    # The compiler's own graph (.cix) is the host's: the image holds the model container derived from it (a .vxm).
    if(_path MATCHES "\\.cix$")
      continue()
    endif()
    set(_cached ${PROJECT_SOURCE_DIR}/.cache/firmware/${_path})
    if(NOT EXISTS ${_cached})
      message(STATUS "firmware ${_path}: not cached (vx firmware fetch), left out of the board images")
      continue()
    endif()
    file(SHA256 ${_cached} _actual)
    if(NOT _actual STREQUAL _sha)
      message(FATAL_ERROR "firmware ${_cached}: SHA-256 ${_actual}, ${_pkg} says ${_sha}")
    endif()
    list(APPEND _firmware_entries lib/firmware/${_path}=${_cached})
  endforeach()
endforeach()
list(APPEND _board_entries ${_firmware_entries})
# D127's rows (tools/peer-bench) in the board's cpu and desktop images,
# where tier 1 is built (_peer_bench, above), and in the cpu image
# launch-test, for `launch-test page-cache` (D131's budgets) from a cpu
# session.
# compose-test (Radharc's GPU renderer, D174 section 6 step 4) is an app of this image, started by board-test after
# loinnir-test, with the themes it composes (the program is built below, with boot-venus's; the image depends on
# its file).
set(_compose_test ${CMAKE_CURRENT_BINARY_DIR}/composetest.elf)
croi_bootfs(bootfs-board "Building bootfs for the board"
  ${_board_entries}
  lib/factotum/keys=${PROJECT_SOURCE_DIR}/services/factotum/keys bin/board-test=${_board_test}
  etc/manifests/board-test.manifest=${PROJECT_SOURCE_DIR}/services/board-test/board-test.manifest
  bin/compose-test=${_compose_test}
  etc/manifests/compose-test.manifest=${PROJECT_SOURCE_DIR}/services/radharc/tests/gpu/compose-test-board.manifest
  lib/theme/platinum-indigo=${PROJECT_SOURCE_DIR}/ui/theme/themes/platinum-indigo
  lib/theme/neon-tab=${PROJECT_SOURCE_DIR}/ui/theme/themes/neon-tab
  ${_font_entries})
# The board image with bin/wedge and its manifest, run until the wedge ends (it
# never does): a board run wedged on purpose, which croi.watchdog_limit= ends.
croi_bootfs(bootfs-board-wedge "Building bootfs for a wedged board run"
  ${_board_entries}
  lib/factotum/keys=${PROJECT_SOURCE_DIR}/services/factotum/keys bin/board-test=${_board_test}
  etc/manifests/board-test.manifest=${PROJECT_SOURCE_DIR}/services/board-test/board-test.manifest
  etc/manifests/wedge.manifest=${PROJECT_SOURCE_DIR}/services/board-test/wedge/wedge.manifest)
# bootfs-devicetree.img: devmgr and the services its manifest mounts,
# run until bin/dt-test ends: devmgr on a devicetree machine (D154),
# rv64's boot-devicetree-bus in QEMU and the Orange Pi RV2's, where
# there is no network yet for the board image's net.
if(CROI_ARCH STREQUAL rv64)
  set(_devicetree_entries ${_bootfs_entries})
  list(FILTER _devicetree_entries INCLUDE REGEX "^(bin/(launcher|devmgr|edu|virtio-.*|hda|rge|nvme|sdhci|xhci|ehci|scmi|k1-syscon|sky1-reset|sky1-audss|k1-emac|k1-pinctrl|k1-gpio|k1-pcie|k1-pcie-phy|k1-usb2-phy|k1-i2c|p1|k1-tsensor|regulator-fixed|mali|linlon|dptx|vpu|zhouyi|kbdfs|mouse|console|proc)|etc/drivers|etc/manifests/(devmgr|kbdfs|mouse|console|proc)\\.manifest)=")
  croi_bootfs(bootfs-devicetree "Building bootfs for boot-devicetree-bus"
    ${_devicetree_entries} bin/dt-test=${_dt_test}
    etc/manifests/dt-test.manifest=${PROJECT_SOURCE_DIR}/drivers/bus/dt/tests/native/dt-test.manifest)
endif()
# bootfs-sdhci-test.img: devmgr, its drivers and the services its
# manifest mounts, run until bin/sd-test ends: boot-sdhci, an SD card in
# QEMU's sdhci-pci.
set(_sd_test ${CMAKE_CURRENT_BINARY_DIR}/sdtest.elf)
croi_user_program(${_sd_test} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/block/sdhci/tests/native/Main.swift ${_native_check})
set(_sdhci_entries ${_bootfs_entries})
list(FILTER _sdhci_entries INCLUDE REGEX "^(bin/(launcher|devmgr|edu|virtio-.*|hda|rge|nvme|sdhci|xhci|ehci|scmi|k1-syscon|sky1-reset|sky1-audss|k1-emac|k1-pinctrl|k1-gpio|k1-pcie|k1-pcie-phy|k1-usb2-phy|k1-i2c|p1|k1-tsensor|regulator-fixed|mali|linlon|dptx|vpu|zhouyi|kbdfs|mouse|console|proc)|etc/drivers|etc/manifests/(devmgr|kbdfs|mouse|console|proc)\\.manifest)=")
croi_bootfs(bootfs-sdhci-test "Building bootfs for boot-sdhci"
  ${_sdhci_entries} bin/sd-test=${_sd_test}
  etc/manifests/sd-test.manifest=${PROJECT_SOURCE_DIR}/drivers/block/sdhci/tests/native/sd-test.manifest)
# bootfs-usb-storage-test.img: the same, run until bin/usb-test ends:
# boot-usb-storage, a stick in QEMU's usb-storage on a qemu-xhci.
set(_usb_test ${CMAKE_CURRENT_BINARY_DIR}/usbtest.elf)
croi_user_program(${_usb_test} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/usb/tests/native/Main.swift ${_native_check})
croi_bootfs(bootfs-usb-storage-test "Building bootfs for boot-usb-storage"
  ${_sdhci_entries} bin/usb-test=${_usb_test}
  etc/manifests/usb-test.manifest=${PROJECT_SOURCE_DIR}/drivers/usb/tests/native/usb-test.manifest)
# bin/fatfs (fatfs(4), D132, D186): a FAT32 volume on a disk's partition,
# fs/fat32's engine (its sources built into the program) served as Node;
# bootfs-fat-test.img: devmgr, its drivers, bin/fatfs and bin/fat-test, run
# until bin/fat-test ends: boot-fat, an ESP holding other systems' files on
# the virtio disk, VectraOS's added beside them (the disk is made by
# services/fatfs/tests/make-disk.sh).
file(GLOB _fat32_lib CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/fs/fat32/lib/*.swift)
set(_fatfs ${CMAKE_CURRENT_BINARY_DIR}/fatfs.elf)
croi_user_program(${_fatfs} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/fatfs/Main.swift
                  ${PROJECT_SOURCE_DIR}/services/fatfs/server/Server.swift ${PROJECT_SOURCE_DIR}/services/fatfs/server/NodeFatDevice.swift ${_fat32_lib})
# The esp service (esp.manifest, D202): the installed system's ESP, in the images that have a cpu server and an installed system's disk.
set(_esp_entries bin/fatfs=${_fatfs} etc/manifests/esp.manifest=${PROJECT_SOURCE_DIR}/services/fatfs/esp.manifest)
set(_fat_test ${CMAKE_CURRENT_BINARY_DIR}/fattest.elf)
croi_user_program(${_fat_test} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/fatfs/tests/native/Main.swift ${_native_check})
croi_bootfs(bootfs-fat-test "Building bootfs for boot-fat"
  ${_sdhci_entries} bin/fatfs=${_fatfs} etc/manifests/fatfs.manifest=${PROJECT_SOURCE_DIR}/services/fatfs/fatfs.manifest
  bin/fat-test=${_fat_test}
  etc/manifests/fat-test.manifest=${PROJECT_SOURCE_DIR}/services/fatfs/tests/native/fat-test.manifest)
# bootfs-disk-test.img: the same, run until bin/disk-test ends: boot-disk, disk(1)
# on the virtio-blk disk given another system's partition table (D185).
set(_disk_test ${CMAKE_CURRENT_BINARY_DIR}/disktest.elf)
croi_user_program(${_disk_test} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/block/disk/tests/native/Main.swift
                  ${PROJECT_SOURCE_DIR}/drivers/block/disk/lib/DiskTool.swift ${_native_check})
croi_bootfs(bootfs-disk-test "Building bootfs for boot-disk"
  ${_sdhci_entries} bin/disk-test=${_disk_test}
  etc/manifests/disk-test.manifest=${PROJECT_SOURCE_DIR}/drivers/block/disk/tests/native/disk-test.manifest)
# bin/install (install(8), D192): the installer's program: its plan, its work, disk(1)'s table editing, and the
# FAT32 engine and device the fatfs service has.
set(_install ${CMAKE_CURRENT_BINARY_DIR}/install.elf)
set(_install_dir ${PROJECT_SOURCE_DIR}/system/install)
croi_user_program(${_install} PIE SYS IPC SWIFT ${_install_dir}/Main.swift ${_install_dir}/Installer.swift
                  ${_install_dir}/lib/Plan.swift ${PROJECT_SOURCE_DIR}/drivers/block/disk/lib/DiskTool.swift
                  ${PROJECT_SOURCE_DIR}/services/fatfs/server/NodeFatDevice.swift ${_fat32_lib})
# The installer images and their payload (boot-install, arm64: the Orange Pi 6 Plus's stick is the same
# program, built below). lib/install/files says what the stick carries and where each file goes.
if(CROI_ARCH STREQUAL arm64)
  set(_install_files ${CMAKE_BINARY_DIR}/install-files)
  file(WRITE ${_install_files}
    "loader.efi EFI/vectra/${CROI_EFI_BOOT_NAME}\nkernel.elf croi/kernel.elf\nbootfs.img croi/bootfs.img\ncmdline croi/cmdline\n")
  # The system boot-install installs: fs on the NVMe disk's taisce partition, and bin/install-check, which says it is up.
  set(_install_check ${CMAKE_CURRENT_BINARY_DIR}/installcheck.elf)
  croi_user_program(${_install_check} PIE SYS IPC SWIFT ${_install_dir}/tests/native/Main.swift ${_native_check})
  # The installed system also has what an update needs (update(8), D202): a cpu server for the test's terminal, the
  # network and keys it uses, and the esp service over the ESP it booted from. Two builds of it, which differ in a
  # marker file and in their command lines: boot-install installs the first and updates it to the second.
  set(_payload_entries ${_cpu_image_entries} ${_cpu_entries})
  list(FILTER _payload_entries INCLUDE REGEX "^(bin/(launcher|devmgr|edu|virtio-.*|hda|rge|nvme|sdhci|xhci|ehci|scmi|k1-syscon|sky1-reset|k1-emac|k1-pinctrl|k1-gpio|k1-pcie|k1-pcie-phy|k1-usb2-phy|k1-i2c|p1|k1-tsensor|regulator-fixed|mali|linlon|dptx|vpu|zhouyi|kbdfs|mouse|console|proc|bootfs|net|cs|dns|factotum|plumber|cpu|update|rc|ls|cat|mkdir|rm|mv|cp|touch|man|lookman|sig|ps|kill|sleep|plumb)|lib/lib(Rc|SysABI|Sys|IPC|Node|Fs|swiftVectraOSLibc|swiftCore|Commands|Loader|Ring|swiftSynchronization|IPCWire|Trace|Guide|TraceFormat|Directives)\\.so|etc/drivers|etc/launcher/(apps|push)|lib/ndb/|lib/man/|etc/manifests/(devmgr|kbdfs|mouse|console|proc|bootfs|net|cs|dns|factotum|plumber|cpu)\\.manifest)")
  set(_update_marker1 ${CMAKE_BINARY_DIR}/update-marker-1)
  set(_update_marker2 ${CMAKE_BINARY_DIR}/update-marker-2)
  set(_update_marker3 ${CMAKE_BINARY_DIR}/update-marker-3)
  set(_update_marker4 ${CMAKE_BINARY_DIR}/update-marker-4)
  file(WRITE ${_update_marker1} "build 1\n")
  file(WRITE ${_update_marker2} "build 2\n")
  file(WRITE ${_update_marker3} "build 3\n")
  file(WRITE ${_update_marker4} "build 4\n")
  foreach(_n 1 2 3 4)
    set(_name bootfs-install-payload${_n})
    if(_n EQUAL 1)
      set(_name bootfs-install-payload)
    endif()
    croi_bootfs(${_name} "Building bootfs ${_n} of the system boot-install installs"
      ${_payload_entries} ${_esp_entries}
      bin/fs=${_fs} etc/manifests/fs.manifest=${PROJECT_SOURCE_DIR}/services/fs/fs-nvme.manifest
      bin/install-check=${_install_check}
      etc/manifests/install-check.manifest=${_install_dir}/tests/native/install-check.manifest
      lib/cpu/terminal=${_cpu_test_key} lib/factotum/keys=${_cpu_test_node}
      lib/update/marker=${_update_marker${_n}})
  endforeach()
  # The stick: the drivers, bootfs's tree and the installer, with the system to install in lib/install.
  croi_bootfs(bootfs-install-test "Building bootfs for boot-install's stick"
    ${_sdhci_entries} bin/bootfs=${_bootfs_service} etc/manifests/bootfs.manifest=${_manifests}/bootfs.manifest
    bin/install=${_install} etc/manifests/install.manifest=${_install_dir}/install.manifest
    lib/install/files=${_install_files} lib/install/loader.efi=$<TARGET_PROPERTY:loader-efi,CROI_EFI_FILE>
    lib/install/kernel.elf=$<TARGET_FILE:kernel> lib/install/bootfs.img=${CMAKE_BINARY_DIR}/bootfs-install-payload.img
    lib/install/cmdline=${CMAKE_BINARY_DIR}/cmdline-install-payload)
  add_dependencies(bootfs-install-test bootfs-install-payload bootfs-install-payload2 loader-efi kernel)
endif()
# bootfs-audio-test.img: devmgr, its drivers and the services its manifest
# mounts, run until bin/audio-test ends: boot-audio, a sound device in
# QEMU's virtio-sound-pci (D179).
set(_audio_test ${CMAKE_CURRENT_BINARY_DIR}/audiotest.elf)
croi_user_program(${_audio_test} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/audio/virtio-snd/tests/native/Main.swift ${_native_check})
croi_bootfs(bootfs-audio-test "Building bootfs for boot-audio"
  ${_sdhci_entries} bin/audio-test=${_audio_test}
  etc/manifests/audio-test.manifest=${PROJECT_SOURCE_DIR}/drivers/audio/virtio-snd/tests/native/audio-test.manifest)
# bootfs-audio-service-test.img: as the audio image, with the audio service
# (bin/audio, D179): boot-audio-service, push streams mixed into the
# virtio-sound-pci it leases.
set(_audio_service ${CMAKE_CURRENT_BINARY_DIR}/audio.elf)
croi_user_program(${_audio_service} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/audio/Main.swift)
set(_audio_service_test ${CMAKE_CURRENT_BINARY_DIR}/audioservicetest.elf)
croi_user_program(${_audio_service_test} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/audio/tests/native/Main.swift ${_native_check})
croi_bootfs(bootfs-audio-service-test "Building bootfs for boot-audio-service"
  ${_sdhci_entries} bin/audio=${_audio_service}
  etc/manifests/audio.manifest=${PROJECT_SOURCE_DIR}/services/audio/audio.manifest
  bin/audio-service-test=${_audio_service_test}
  etc/manifests/audio-service-test.manifest=${PROJECT_SOURCE_DIR}/services/audio/tests/native/audio-service-test.manifest)
# bootfs-audio-hda-test.img: the audio image again, for boot-audio-hda: the
# same bin/audio-test through bin/hda on QEMU's ich9-intel-hda.
croi_bootfs(bootfs-audio-hda-test "Building bootfs for boot-audio-hda"
  ${_sdhci_entries} bin/audio-test=${_audio_test}
  etc/manifests/audio-test.manifest=${PROJECT_SOURCE_DIR}/drivers/audio/virtio-snd/tests/native/audio-test.manifest)
# bootfs-audio-service-hda-test.img: the audio service's image again, for
# boot-audio-service-hda: the service over bin/hda.
croi_bootfs(bootfs-audio-service-hda-test "Building bootfs for boot-audio-service-hda"
  ${_sdhci_entries} bin/audio=${_audio_service}
  etc/manifests/audio.manifest=${PROJECT_SOURCE_DIR}/services/audio/audio.manifest
  bin/audio-service-test=${_audio_service_test}
  etc/manifests/audio-service-test.manifest=${PROJECT_SOURCE_DIR}/services/audio/tests/native/audio-service-test.manifest)
# bootfs-log-test.img: the launcher and bin/log-test, run until it ends: boot-log, boot-log-debug and
# boot-log-component, which give the kernel command line three `croi.log=`s.
set(_log_entries ${_bootfs_entries})
list(FILTER _log_entries INCLUDE REGEX "^bin/launcher=")
croi_bootfs(bootfs-log-test "Building bootfs for boot-log"
  ${_log_entries} bin/log-test=${_log_test}
  etc/manifests/log-test.manifest=${_launch}/tests/native/manifests/log-test.manifest)
# bootfs-icount.img: bin/icount alone, which userboot starts (vx icount, esp-icount, boot-icount).
# arm64: its marks are an arm64 instruction.
if(CROI_ARCH STREQUAL arm64)
  set(_icount ${CMAKE_CURRENT_BINARY_DIR}/icount.elf)
  # Spawn.swift starts the server (A9, A14, A14r) with userboot's loader; the rings are lib/ring's.
  croi_user_program(${_icount} PIE SOURCES ${_user_dir}/icount/mark.c
    SWIFT ${_user_dir}/icount/Main.swift ${_user_dir}/icount/Spawn.swift
          ${_user_dir}/lib/loader/Bootfs.swift ${_user_dir}/lib/loader/Segments.swift ${_user_dir}/lib/loader/Program.swift
          ${_user_dir}/lib/loader/Linked.swift ${PROJECT_SOURCE_DIR}/system/ld/lib/Dynamic.swift
          ${PROJECT_SOURCE_DIR}/system/ld/lib/Link.swift ${PROJECT_SOURCE_DIR}/lib/elf/Elf/ElfImage.swift
          ${PROJECT_SOURCE_DIR}/lib/ring/Ring/Ring.swift ${PROJECT_SOURCE_DIR}/lib/ring/Ring/RingMemory.swift)
  croi_bootfs(bootfs-icount "Building bootfs for vx icount" bin/icount=${_icount})
endif()
# bootfs-video-test.img: the launcher and bin/video-soft, run until bin/video-test ends:
# boot-video, the video class's sessions of the test codec (no device in QEMU).
set(_video_test ${CMAKE_CURRENT_BINARY_DIR}/videotest.elf)
croi_user_program(${_video_test} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/video/soft/tests/native/Main.swift
                  ${_video_lib} ${_native_check})
croi_bootfs(bootfs-video-test "Building bootfs for boot-video"
  ${_sdhci_entries} bin/video-soft=${_video_soft}
  etc/manifests/video-soft.manifest=${PROJECT_SOURCE_DIR}/drivers/video/soft/video-soft.manifest
  bin/video-test=${_video_test}
  etc/manifests/video-test.manifest=${PROJECT_SOURCE_DIR}/drivers/video/soft/tests/native/video-test.manifest)
add_custom_target(cpu-keys
  COMMAND ${VX} cpu-keys ${CMAKE_BINARY_DIR}/cpu ${CROI_CPU_PEERS}
  BYPRODUCTS ${CMAKE_BINARY_DIR}/cpu/terminal ${CMAKE_BINARY_DIR}/cpu/node.keys ${CMAKE_BINARY_DIR}/cpu/node.pub
  DEPENDS vx
  COMMENT "Writing the cpu image's keys")
# The Orange Pi RV2's volume is its card's taisce partition until it has
# an NVMe drive (fs-nvme.manifest): rv64's has fs, but not the swarm or
# the bench's services, and carries this build's node key (cpu/node.keys,
# vx cpu-keys), which factotum takes before a key on the volume, so its
# boots and warm boots are one node whatever its card holds.
set(_board_cpu_entries ${_board_entries} ${_cpu_entries} ${_peer_bench})
set(_board_cpu_keys ${PROJECT_SOURCE_DIR}/services/factotum/keys)
if(CROI_ARCH STREQUAL rv64)
  list(FILTER _board_cpu_entries EXCLUDE REGEX "^etc/manifests/(swarm|minimal-hot|peer-bench)\\.manifest=")
  set(_board_cpu_keys ${CMAKE_BINARY_DIR}/cpu/node.keys)
endif()
croi_bootfs(bootfs-board-cpu "Building bootfs for the board's cpu server"
  ${_board_cpu_entries} bin/launch-test=${_launch_test}
  lib/cpu/terminal=${CMAKE_BINARY_DIR}/cpu/terminal lib/factotum/keys=${_board_cpu_keys})
add_dependencies(bootfs-board-cpu cpu-keys)
# The desktop's images (D107): bootfs and Radharc, which takes the
# framebuffer from the console and /dev/kbd from its shell, without the
# launcher's own test and its services. bootfs-desktop-test.img has
# desktop-test (boot-desktop); bootfs-desktop.img is vx boot --desktop's.
# Radharc, its themes and its faces: the desktop's images', and the board's.
set(_radharc_entries bin/radharc=${_radharc} etc/manifests/radharc.manifest=${PROJECT_SOURCE_DIR}/services/radharc/radharc.manifest
          lib/theme/platinum-indigo=${PROJECT_SOURCE_DIR}/ui/theme/themes/platinum-indigo
          lib/theme/neon-tab=${PROJECT_SOURCE_DIR}/ui/theme/themes/neon-tab ${_font_entries})
set(_desktop_entries ${_cpu_image_entries} lib/factotum/keys=${PROJECT_SOURCE_DIR}/services/factotum/keys ${_radharc_entries})
croi_bootfs(bootfs-desktop-test "Building bootfs for boot-desktop"
  ${_desktop_entries}
  bin/desktop-test=${_desktop_test}
  etc/manifests/desktop-test.manifest=${PROJECT_SOURCE_DIR}/services/radharc/tests/native/desktop-test.manifest)
# The workspaces (D116): master-stack, the first layout for `tile`, and
# chords, which holds Radharc's shortcuts. Only in vx boot --desktop's
# image and boot-workspaces': chords asks on the trusted prompt as it
# starts, which other desktop tests would see.
set(_master_stack ${CMAKE_CURRENT_BINARY_DIR}/masterstack.elf)
croi_user_program(${_master_stack} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/shell/layouts/master-stack/Main.swift
  ${PROJECT_SOURCE_DIR}/shell/layouts/master-stack/lib/MasterStack.swift)
set(_chords ${CMAKE_CURRENT_BINARY_DIR}/chords.elf)
croi_user_program(${_chords} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/shell/chords/Main.swift
  ${PROJECT_SOURCE_DIR}/shell/chords/lib/ChordMap.swift)
set(_workspaces_test ${CMAKE_CURRENT_BINARY_DIR}/workspacestest.elf)
croi_user_program(${_workspaces_test} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/shell/layouts/tests/native/Main.swift)
set(_workspaces_entries bin/master-stack=${_master_stack}
    etc/manifests/master-stack.manifest=${PROJECT_SOURCE_DIR}/shell/layouts/master-stack/master-stack.manifest
    bin/chords=${_chords} etc/manifests/chords.manifest=${PROJECT_SOURCE_DIR}/shell/chords/chords.manifest)
set(_workspaces_tests ${PROJECT_SOURCE_DIR}/shell/layouts/tests/native)
croi_bootfs(bootfs-workspaces-test "Building bootfs for boot-workspaces"
  ${_desktop_entries} ${_workspaces_entries}
  bin/workspaces-test=${_workspaces_test}
  etc/manifests/workspaces-test.manifest=${_workspaces_tests}/workspaces-test.manifest
  etc/manifests/master-stack-next.manifest=${_workspaces_tests}/master-stack-next.manifest)
# boot-display's (D120): the desktop with display-test; QEMU adds a
# virtio GPU (CMakeLists.txt).
set(_display_test ${CMAKE_CURRENT_BINARY_DIR}/displaytest.elf)
croi_user_program(${_display_test} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/drivers/display/tests/native/Main.swift ${_native_check})
set(_display_tests ${PROJECT_SOURCE_DIR}/drivers/display/tests/native)
croi_bootfs(bootfs-display-test "Building bootfs for boot-display"
  ${_desktop_entries}
  bin/display-test=${_display_test} etc/manifests/display-test.manifest=${_display_tests}/display-test.manifest)
set(_compose_test ${CMAKE_CURRENT_BINARY_DIR}/composetest.elf)
croi_user_program(${_compose_test} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/radharc/tests/gpu/Main.swift
  ${PROJECT_SOURCE_DIR}/services/radharc/tests/gpu/LoinnirPresent.swift ${PROJECT_SOURCE_DIR}/services/radharc/tests/gpu/ImportedWindow.swift
  ${PROJECT_SOURCE_DIR}/ui/gpu/tests/native/UIGPUCheck.swift
  ${_native_check}
  INCLUDES ${PROJECT_SOURCE_DIR}/graphics/vulkan/c/include ${PROJECT_SOURCE_DIR}/graphics/venus/c/include)
set(_compose_tests ${PROJECT_SOURCE_DIR}/services/radharc/tests/gpu)
# boot-terminal's (D129): Radharc's CPU renderer, a 1080p scene composed and timed.
set(_compose_cpu ${CMAKE_CURRENT_BINARY_DIR}/composecpu.elf)
croi_user_program(${_compose_cpu} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/radharc/tests/cpu/Main.swift ${_native_check})
set(_compose_cpu_manifest ${PROJECT_SOURCE_DIR}/services/radharc/tests/cpu/compose-cpu.manifest)
# The board's (drive(1)'s modeswitch): twenty windows held open.
set(_twenty ${CMAKE_CURRENT_BINARY_DIR}/twenty.elf)
croi_user_program(${_twenty} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/shell/layouts/tests/board/Main.swift)
set(_twenty_manifest ${PROJECT_SOURCE_DIR}/shell/layouts/tests/board/twenty.manifest)
get_property(_kit_gpu_test GLOBAL PROPERTY CROI_TIER1_KIT_GPU_TEST)
set(_kit_gpu_entries)
if(_kit_gpu_test)
  set(_kit_gpu_entries bin/kit-gpu-test=${_kit_gpu_test}
      etc/manifests/kit-gpu-test.manifest=${PROJECT_SOURCE_DIR}/ui/kit/tests/native-gpu/kit-gpu-test.manifest)
endif()
croi_bootfs(bootfs-venus-test "Building bootfs for boot-venus"
  ${_desktop_entries} ${_kit_gpu_entries}
  bin/loinnir-test=${_loinnir_test} etc/manifests/loinnir-test.manifest=${_loinnir_tests}/loinnir-test.manifest
  ${_vulkan_test_entries}
  bin/compose-test=${_compose_test} etc/manifests/compose-test.manifest=${_compose_tests}/compose-test.manifest)
# The Vulkan CTS (vk-cts(8), cmake/VkCts.cmake), where tier 1, the Vulkan layer and its port are built: the runner and
# deqp-vk, the SPIR-V of the cases and the run's manifest, in the venus image's drivers, for boot-vkcts (the smoke
# cases) and for the report's one boot a shard (ports/vk-cts/shards.sh, which makes each shard's bootfs from the
# entries it reads at vkcts-entries).
get_property(_vkcts GLOBAL PROPERTY CROI_TIER1_VKCTS)
if(_vkcts)
  get_property(_vkcts_run GLOBAL PROPERTY CROI_TIER1_VKCTS_RUN)
  get_property(_vkcts_data GLOBAL PROPERTY CROI_TIER1_VKCTS_DATA)
  set(_vkcts_entries ${_desktop_entries} bin/deqp-vk=${_vkcts} bin/vkcts-run=${_vkcts_run} ${_vkcts_data}
      etc/manifests/vkcts.manifest=${PROJECT_SOURCE_DIR}/ports/vk-cts/vkcts.manifest)
  list(JOIN _vkcts_entries "\n" _vkcts_lines)
  file(GENERATE OUTPUT ${CMAKE_BINARY_DIR}/vkcts-entries CONTENT "${_vkcts_lines}\n")
  croi_bootfs(bootfs-vkcts-test "Building bootfs for boot-vkcts"
    ${_vkcts_entries} lib/vk-cts/shard=${CMAKE_BINARY_DIR}/vk-cts-cases/smoke.txt)
endif()
# boot-lock's (D118): the desktop with factotum's keys the login key, and
# lock-test.
set(_lock_test ${CMAKE_CURRENT_BINARY_DIR}/locktest.elf)
croi_user_program(${_lock_test} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/services/radharc/tests/lock/Main.swift ${_native_check})
set(_lock_tests ${PROJECT_SOURCE_DIR}/services/radharc/tests/lock)
set(_lock_entries ${_desktop_entries})
list(FILTER _lock_entries EXCLUDE REGEX "^lib/factotum/keys=")
croi_bootfs(bootfs-lock-test "Building bootfs for boot-lock"
  ${_lock_entries}
  lib/factotum/keys=${_lock_tests}/keys bin/lock-test=${_lock_test}
  etc/manifests/lock-test.manifest=${_lock_tests}/lock-test.manifest)
# boot-sdk's: the desktop with sdk-test and minimal.
croi_bootfs(bootfs-sdk-test "Building bootfs for boot-sdk"
  ${_desktop_entries}
  bin/sdk-test=${_sdk_test} etc/manifests/sdk-test.manifest=${PROJECT_SOURCE_DIR}/sdk/tests/native/sdk-test.manifest
  bin/minimal=${_minimal} etc/manifests/minimal.manifest=${PROJECT_SOURCE_DIR}/sdk/examples/minimal/minimal.manifest)
# boot-kit's, with tier 1: the desktop with kit-test and the sample's
# digests.
get_property(_kit_test GLOBAL PROPERTY CROI_TIER1_KIT_TEST)
if(_kit_test)
  croi_bootfs(bootfs-kit-test "Building bootfs for boot-kit"
    ${_desktop_entries}
    bin/kit-test=${_kit_test} etc/manifests/kit-test.manifest=${PROJECT_SOURCE_DIR}/ui/kit/tests/native/kit-test.manifest
    lib/kit/kit-sample.tsv=${PROJECT_SOURCE_DIR}/ui/kit/tests/kit-sample.tsv)
endif()
# terminal, with tier 1: its windows in vx boot --desktop's image, and in
# boot-terminal's with terminal-test (not in the other tests', whose windows and
# pixels its first window would cover).
get_property(_terminal GLOBAL PROPERTY CROI_TIER1_TERMINAL)
get_property(_terminal_test GLOBAL PROPERTY CROI_TIER1_TERMINAL_TEST)
get_property(_vt GLOBAL PROPERTY CROI_TIER1_VT)
get_property(_vt_test GLOBAL PROPERTY CROI_TIER1_VT_TEST)
get_property(_tracker GLOBAL PROPERTY CROI_TIER1_TRACKER)
get_property(_tracker_test GLOBAL PROPERTY CROI_TIER1_TRACKER_TEST)
get_property(_deskbar GLOBAL PROPERTY CROI_TIER1_DESKBAR)
get_property(_deskbar_test GLOBAL PROPERTY CROI_TIER1_DESKBAR_TEST)
get_property(_preferences GLOBAL PROPERTY CROI_TIER1_PREFERENCES)
get_property(_inspector GLOBAL PROPERTY CROI_TIER1_INSPECTOR)
get_property(_about GLOBAL PROPERTY CROI_TIER1_ABOUT)
get_property(_settings_test GLOBAL PROPERTY CROI_TIER1_SETTINGS_TEST)
get_property(_notices GLOBAL PROPERTY CROI_TIER1_NOTICES)
get_property(_notices_test GLOBAL PROPERTY CROI_TIER1_NOTICES_TEST)
get_property(_guide GLOBAL PROPERTY CROI_TIER1_GUIDE)
set(_terminal_entries)
set(_tracker_entries)
set(_deskbar_entries)
set(_settings_entries)
set(_notices_entries)
set(_guide_entries)
if(_terminal)
  # (vt with it: it runs in terminal's windows.)
  set(_terminal_entries bin/terminal=${_terminal} etc/manifests/terminal.manifest=${PROJECT_SOURCE_DIR}/shell/terminal/terminal.manifest bin/vt=${_vt})
  set(_tracker_entries bin/tracker=${_tracker}
      etc/manifests/tracker.manifest=${PROJECT_SOURCE_DIR}/shell/tracker/tracker.manifest)
  set(_deskbar_entries bin/deskbar=${_deskbar}
      etc/manifests/deskbar.manifest=${PROJECT_SOURCE_DIR}/shell/deskbar/deskbar.manifest ${_icon_entries})
  # The Settings app (D115): a preference app a manifest, and the Inspector.
  set(_settings_entries bin/preferences=${_preferences} bin/inspector=${_inspector}
      etc/manifests/inspector.manifest=${PROJECT_SOURCE_DIR}/shell/inspector/inspector.manifest
      bin/about=${_about} etc/manifests/about.manifest=${PROJECT_SOURCE_DIR}/shell/about/about.manifest)
  # Notices (D117): the slips and the drawer.
  set(_notices_entries bin/notices=${_notices}
      etc/manifests/notices.manifest=${PROJECT_SOURCE_DIR}/shell/notices/notices.manifest)
  # guide (guide(1)): the manual as hypertext, an app.
  set(_guide_entries bin/guide=${_guide} etc/manifests/guide.manifest=${PROJECT_SOURCE_DIR}/shell/guide/guide.manifest)
  foreach(_area appearance keyboard mouse deskbar grants)
    set(_m ${PROJECT_SOURCE_DIR}/shell/preferences/prefs-${_area}.manifest)
    list(APPEND _settings_entries etc/manifests/prefs-${_area}.manifest=${_m})
  endforeach()
  croi_bootfs(bootfs-terminal-test "Building bootfs for boot-terminal"
    ${_desktop_entries} ${_terminal_entries}
    bin/terminal-test=${_terminal_test}
    etc/manifests/terminal-test.manifest=${PROJECT_SOURCE_DIR}/shell/terminal/tests/native/terminal-test.manifest
    bin/minimal=${_minimal} etc/manifests/minimal.manifest=${PROJECT_SOURCE_DIR}/shell/terminal/tests/native/minimal.manifest
    bin/compose-cpu=${_compose_cpu} etc/manifests/compose-cpu.manifest=${_compose_cpu_manifest})
  # boot-vt's: terminal, vt and vt-test, which is also the program vt runs.
  croi_bootfs(bootfs-vt-test "Building bootfs for boot-vt"
    ${_desktop_entries} ${_terminal_entries}
    bin/vt-test=${_vt_test}
    etc/manifests/vt-test.manifest=${PROJECT_SOURCE_DIR}/shell/vt/tests/native/vt-test.manifest)
  # boot-tracker's: Tracker and tracker-test (the desktop, the chooser, and
  # the 100k listing check).
  croi_bootfs(bootfs-tracker-test "Building bootfs for boot-tracker"
    ${_desktop_entries} ${_tracker_entries}
    bin/tracker-test=${_tracker_test}
    etc/manifests/tracker-test.manifest=${PROJECT_SOURCE_DIR}/shell/tracker/tests/native/tracker-test.manifest)
  # boot-deskbar's: Deskbar (saying what it does), minimal as an app, and
  # deskbar-test.
  set(_deskbar_tests ${PROJECT_SOURCE_DIR}/shell/deskbar/tests/native)
  croi_bootfs(bootfs-deskbar-test "Building bootfs for boot-deskbar"
    ${_desktop_entries}
    bin/deskbar=${_deskbar} etc/manifests/deskbar.manifest=${_deskbar_tests}/deskbar.manifest
    bin/minimal=${_minimal} etc/manifests/minimal.manifest=${_deskbar_tests}/minimal.manifest
    bin/deskbar-test=${_deskbar_test} etc/manifests/deskbar-test.manifest=${_deskbar_tests}/deskbar-test.manifest
    ${_icon_entries})
  # boot-settings's: Keyboard's and Grants' preference apps and the
  # Inspector, as plain services settings-test uses.
  set(_settings_tests ${PROJECT_SOURCE_DIR}/shell/preferences/tests/native)
  croi_bootfs(bootfs-settings-test "Building bootfs for boot-settings"
    ${_desktop_entries}
    bin/preferences=${_preferences} etc/manifests/prefs-keyboard.manifest=${_settings_tests}/prefs-keyboard.manifest
    etc/manifests/prefs-grants.manifest=${_settings_tests}/prefs-grants.manifest
    bin/inspector=${_inspector} etc/manifests/inspector.manifest=${_settings_tests}/inspector.manifest
    bin/about=${_about} etc/manifests/about.manifest=${_settings_tests}/about.manifest
    bin/settings-test=${_settings_test} etc/manifests/settings-test.manifest=${_settings_tests}/settings-test.manifest)
  # boot-notices's: notices (saying what it does) and notices-test.
  set(_notices_tests ${PROJECT_SOURCE_DIR}/shell/notices/tests/native)
  croi_bootfs(bootfs-notices-test "Building bootfs for boot-notices"
    ${_desktop_entries}
    bin/notices=${_notices} etc/manifests/notices.manifest=${_notices_tests}/notices.manifest
    bin/notices-test=${_notices_test} etc/manifests/notices-test.manifest=${_notices_tests}/notices-test.manifest)
  # boot-guide's: guide as a plain service, and guide-test.
  set(_guide_test ${CMAKE_CURRENT_BINARY_DIR}/guidetest.elf)
  croi_user_program(${_guide_test} PIE SYS IPC SWIFT ${PROJECT_SOURCE_DIR}/shell/guide/tests/native/Main.swift ${_native_check})
  set(_guide_tests ${PROJECT_SOURCE_DIR}/shell/guide/tests/native)
  croi_bootfs(bootfs-guide-test "Building bootfs for boot-guide"
    ${_desktop_entries}
    bin/guide=${_guide} etc/manifests/guide.manifest=${_guide_tests}/guide.manifest
    bin/guide-test=${_guide_test} etc/manifests/guide-test.manifest=${_guide_tests}/guide-test.manifest)
endif()
croi_bootfs(bootfs-desktop "Building bootfs for vx boot --desktop"
  ${_desktop_entries} ${_terminal_entries} ${_tracker_entries}
  ${_deskbar_entries} ${_settings_entries} ${_workspaces_entries} ${_notices_entries} ${_guide_entries})
# The board's desktop: bootfs-board-cpu.img's services and cpu server, and
# vx boot --desktop's: Radharc on the display driver devmgr binds (the
# Sky1's lit engine), with terminal, its apps and the workspaces, running for
# good; and minimal, compose-cpu and twenty, apps the launcher starts when
# drive(1) or a cpu session asks, for the desktop's budgets
# (desktop.cold_start, ui.compose_cpu.1080p, desktop.mode_switch).
set(_board_desktop_entries
  ${_board_entries} ${_cpu_entries} ${_peer_bench} bin/launch-test=${_launch_test}
  lib/cpu/terminal=${CMAKE_BINARY_DIR}/cpu/terminal lib/factotum/keys=${PROJECT_SOURCE_DIR}/services/factotum/keys
  ${_esp_entries}
  ${_radharc_entries} ${_terminal_entries} ${_tracker_entries} ${_deskbar_entries} ${_settings_entries}
  ${_workspaces_entries} ${_notices_entries} ${_guide_entries}
  bin/minimal=${_minimal} etc/manifests/minimal.manifest=${PROJECT_SOURCE_DIR}/shell/terminal/tests/native/minimal.manifest
  bin/compose-cpu=${_compose_cpu} etc/manifests/compose-cpu.manifest=${_compose_cpu_manifest}
  bin/twenty=${_twenty} etc/manifests/twenty.manifest=${_twenty_manifest}
  bin/crash-test=${_crash_test}
  bin/compose-test=${_compose_test}
  etc/manifests/compose-test.manifest=${PROJECT_SOURCE_DIR}/services/radharc/tests/gpu/compose-test-desktop.manifest
  ${_vulkan_present_board_entries} ${_glmark2_entries} ${_vkmark_entries})
croi_bootfs(bootfs-board-desktop "Building bootfs for the board's desktop" ${_board_desktop_entries})
add_dependencies(bootfs-board-desktop cpu-keys)
# The same with bin/launch-test run as desktop-memory, which reads the idle
# desktop's memory and ends the boot (desktop.rss, vx bench).
croi_bootfs(bootfs-board-idle "Building bootfs for the board's idle desktop" ${_board_desktop_entries}
  etc/manifests/desktop-memory.manifest=${_manifests}/desktop-memory.manifest)
add_dependencies(bootfs-board-idle cpu-keys)
# The Orange Pi 6 Plus's installer stick (install(8), D192): the board image's drivers and console, the keyboard,
# the mouse devmgr mounts, and no service that holds a disk's partition open (fs would) or needs the network; bin/install asks on the
# console, and lib/install carries the board's desktop (bootfs-board-desktop.img, esp-board-desktop's cmdline),
# the kernel and the loader. Run until the installer ends.
if(CROI_ARCH STREQUAL arm64)
  set(_install_stick_entries)
  foreach(_entry ${_board_entries})
    if(_entry MATCHES "^etc/manifests/" AND NOT _entry MATCHES "^etc/manifests/(bootfs|devmgr|kbdfs|mouse|console|proc)\\.manifest=")
      continue()
    endif()
    list(APPEND _install_stick_entries ${_entry})
  endforeach()
  croi_bootfs(bootfs-board-install "Building bootfs for the board's installer stick"
    ${_install_stick_entries}
    bin/install=${_install} etc/manifests/install.manifest=${PROJECT_SOURCE_DIR}/system/install/install.manifest
    lib/install/files=${_install_files} lib/install/loader.efi=$<TARGET_PROPERTY:loader-efi,CROI_EFI_FILE>
    lib/install/kernel.elf=$<TARGET_FILE:kernel> lib/install/bootfs.img=${CMAKE_BINARY_DIR}/bootfs-board-desktop.img
    lib/install/cmdline=${CMAKE_BINARY_DIR}/cmdline-board-desktop)
  add_dependencies(bootfs-board-install bootfs-board-desktop loader-efi kernel)
endif()
# glmark2 off-screen on the board (glmark2(8)): the board image with the port, run until glmark2 ends.
if(_glmark2_entries)
  set(_glmark2_offscreen_entries ${_glmark2_entries})
  list(FILTER _glmark2_offscreen_entries EXCLUDE REGEX "^etc/manifests/glmark2\\.manifest=")
  croi_bootfs(bootfs-board-glmark2 "Building bootfs for glmark2 on the board"
    ${_board_entries} lib/factotum/keys=${PROJECT_SOURCE_DIR}/services/factotum/keys ${_glmark2_offscreen_entries}
    etc/manifests/glmark2-offscreen.manifest=${PROJECT_SOURCE_DIR}/ports/glmark2/glmark2-offscreen.manifest)
  # And in a window of Radharc's on the display, the GPU application the compositor's composing is measured against.
  croi_bootfs(bootfs-board-glmark2-window "Building bootfs for glmark2 in a window on the board"
    ${_board_entries} lib/factotum/keys=${PROJECT_SOURCE_DIR}/services/factotum/keys ${_radharc_entries}
    ${_glmark2_offscreen_entries}
    etc/manifests/glmark2-window.manifest=${PROJECT_SOURCE_DIR}/ports/glmark2/glmark2-window.manifest)
endif()
# vkmark on the board (vkmark(8)): the board image with the port, run off-screen until vkmark ends; and Radharc on the
# display with vkmark in a window of it, until vkmark ends.
if(_vkmark_entries)
  set(_vkmark_run_entries ${_vkmark_entries})
  list(FILTER _vkmark_run_entries EXCLUDE REGEX "^etc/manifests/vkmark\\.manifest=")
  croi_bootfs(bootfs-board-vkmark "Building bootfs for vkmark on the board"
    ${_board_entries} lib/factotum/keys=${PROJECT_SOURCE_DIR}/services/factotum/keys ${_vkmark_run_entries}
    etc/manifests/vkmark-offscreen.manifest=${PROJECT_SOURCE_DIR}/ports/vkmark/vkmark-offscreen.manifest)
  croi_bootfs(bootfs-board-vkmark-window "Building bootfs for vkmark in a window on the board"
    ${_board_entries} lib/factotum/keys=${PROJECT_SOURCE_DIR}/services/factotum/keys ${_radharc_entries}
    ${_vkmark_run_entries} etc/manifests/vkmark-window.manifest=${PROJECT_SOURCE_DIR}/ports/vkmark/vkmark-window.manifest)
  croi_bootfs(bootfs-board-vkmark-two "Building bootfs for two vkmark clients in windows on the board"
    ${_board_entries} lib/factotum/keys=${PROJECT_SOURCE_DIR}/services/factotum/keys ${_radharc_entries}
    ${_vkmark_run_entries} etc/manifests/vkmark-window.manifest=${PROJECT_SOURCE_DIR}/ports/vkmark/vkmark-window.manifest
    etc/manifests/vkmark-second.manifest=${PROJECT_SOURCE_DIR}/ports/vkmark/vkmark-second.manifest)
endif()
# The Vulkan CTS on the board (vk-cts(8)): the board image with deqp-vk, the runner and the cases' SPIR-V, run until
# the runner ends; ports/vk-cts/board-shards.sh makes each shard's bootfs from the entries at vkcts-board-entries.
if(_vkcts)
  set(_vkcts_board_entries ${_board_entries} lib/factotum/keys=${PROJECT_SOURCE_DIR}/services/factotum/keys
      bin/deqp-vk=${_vkcts} bin/vkcts-run=${_vkcts_run} ${_vkcts_data}
      etc/manifests/vkcts.manifest=${PROJECT_SOURCE_DIR}/ports/vk-cts/vkcts.manifest)
  list(JOIN _vkcts_board_entries "\n" _vkcts_board_lines)
  file(GENERATE OUTPUT ${CMAKE_BINARY_DIR}/vkcts-board-entries CONTENT "${_vkcts_board_lines}\n")
  croi_bootfs(bootfs-board-vkcts "Building bootfs for the Vulkan CTS on the board"
    ${_vkcts_board_entries} lib/vk-cts/shard=${CMAKE_BINARY_DIR}/vk-cts-cases/smoke.txt)
endif()

# kit-gpu-test on the board (kit-gpu-test(8)): the board image with Radharc on the display and the test in a window of
# it, run until it ends.
if(_kit_gpu_test)
  croi_bootfs(bootfs-board-kit-gpu "Building bootfs for a Kit window on the GPU, on the board"
    ${_board_entries} lib/factotum/keys=${PROJECT_SOURCE_DIR}/services/factotum/keys ${_radharc_entries}
    bin/kit-gpu-test=${_kit_gpu_test}
    etc/manifests/kit-gpu-test.manifest=${PROJECT_SOURCE_DIR}/ui/kit/tests/native-gpu/kit-gpu-test.manifest)
endif()

# Atomics count with one AMO, never a checked add's LR/SC loop
# (cmake/CheckAtomicsAreAmos.cmake).
add_custom_command(OUTPUT ${CMAKE_CURRENT_BINARY_DIR}/atomics-are-amos.stamp
  COMMAND ${CMAKE_COMMAND} "-DSOURCES=${_kernel_sources}" -DSTAMP=${CMAKE_CURRENT_BINARY_DIR}/atomics-are-amos.stamp
          -P ${PROJECT_SOURCE_DIR}/cmake/CheckAtomicsAreAmos.cmake
  DEPENDS ${_kernel_sources} ${PROJECT_SOURCE_DIR}/cmake/CheckAtomicsAreAmos.cmake
  COMMENT "Checking the kernel's atomics count with AMOs"
  VERBATIM)
add_custom_target(kernel-atomics-are-amos DEPENDS ${CMAKE_CURRENT_BINARY_DIR}/atomics-are-amos.stamp)
