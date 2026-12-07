# User-mode binaries (K6c's kernel/user split): built with the user flag
# set (CROI_USER_CFLAGS from cmake/arch), not the kernel's, by the same
# clang, into flat binaries the kernel includes (.incbin). K8's loader will
# take ELF files instead.
#
#   croi_user_binary(<out.bin> SOURCES ... LINKER_SCRIPT <ld> [PIC] [INCLUDES ...])
function(croi_user_binary output)
  cmake_parse_arguments(U "PIC" "LINKER_SCRIPT" "SOURCES;INCLUDES" ${ARGN})
  get_filename_component(_name ${output} NAME_WE)
  set(_elf ${CMAKE_CURRENT_BINARY_DIR}/${_name}.elf)
  set(_code -fno-pic -fno-pie -Wl,--no-pie)
  if(U_PIC)
    # Position independent without relocations: PIE code, hidden symbols,
    # linked statically at 0 (everything is PC-relative).
    set(_code -fPIE -fvisibility=hidden -Wl,--no-pie)
  endif()
  set(_includes -I${PROJECT_SOURCE_DIR}/user/include)
  foreach(_i ${U_INCLUDES})
    list(APPEND _includes -I${_i})
  endforeach()
  set(_cflags --target=${CROI_CLANG_TRIPLE} ${CROI_USER_CFLAGS} -std=c23 -O2 -fno-omit-frame-pointer -ffreestanding
              -fno-stack-protector -fno-builtin)
  if(CMAKE_HOST_APPLE AND CROI_ARCH STREQUAL "amd64")
    # clang links x86_64-unknown-none-elf through the host's gcc, which on a
    # Mac is Apple's clang with ld64: compile each source and link with
    # ld.lld ourselves.
    get_filename_component(_bindir ${CMAKE_C_COMPILER} DIRECTORY)
    list(FILTER _code EXCLUDE REGEX "^-Wl,")
    set(_cmds)
    set(_objs)
    set(_n 0)
    foreach(_src ${U_SOURCES})
      set(_o ${CMAKE_CURRENT_BINARY_DIR}/${_name}.${_n}.o)
      list(APPEND _cmds COMMAND ${CMAKE_C_COMPILER} ${_cflags} ${_code} ${_includes} -c ${_src} -o ${_o})
      list(APPEND _objs ${_o})
      math(EXPR _n "${_n} + 1")
    endforeach()
    add_custom_command(OUTPUT ${output}
      ${_cmds}
      COMMAND ${_bindir}/ld.lld -static --no-pie -T ${U_LINKER_SCRIPT} ${_objs} -o ${_elf}
      COMMAND ${CMAKE_OBJCOPY} -O binary ${_elf} ${output}
      DEPENDS ${U_SOURCES} ${U_LINKER_SCRIPT} ${U_INCLUDE_DEPENDS}
      COMMENT "Building user binary ${_name}")
    return()
  endif()
  add_custom_command(OUTPUT ${output}
    COMMAND ${CMAKE_C_COMPILER} --target=${CROI_CLANG_TRIPLE} ${CROI_USER_CFLAGS} -std=c23 -O2 -fno-omit-frame-pointer -ffreestanding
            -fno-stack-protector -fno-builtin -nostdlib -static -fuse-ld=lld ${_code}
            -Wl,-T,${U_LINKER_SCRIPT} ${_includes} ${U_SOURCES} -o ${_elf} -MD -MF ${_elf}.d
    COMMAND ${CMAKE_OBJCOPY} -O binary ${_elf} ${output}
    DEPENDS ${U_SOURCES} ${U_LINKER_SCRIPT}
    DEPFILE ${_elf}.d  # the headers it includes
    COMMENT "Building user binary ${_name}")
endfunction()

# User programs (K8a): ELF executables linked at 0x1000000 with the floor
# (system/sys/floor, D49: entry and processargs, stdout over debuglog, the
# heap, threads' blocks and TLS; lib/rt's stack guard and 128-bit
# division) and the libc (system/libc: mem*, stdio, pthreads), from C
# and/or Embedded Swift sources. The kernel loads them
# (ProgramLoader), userboot from bootfs (K8b).
set(CROI_FLOOR_DIR ${PROJECT_SOURCE_DIR}/system/sys/floor)
set(CROI_USER_COMMON_CFLAGS --target=${CROI_CLANG_TRIPLE} ${CROI_USER_CFLAGS} -std=c23 -O2 -ffreestanding
    -fno-omit-frame-pointer -ffunction-sections -fdata-sections -fno-pic -fno-pie
    -I${PROJECT_SOURCE_DIR}/user/include -I${PROJECT_SOURCE_DIR}/system/libc/include
    -I${PROJECT_SOURCE_DIR}/kernel/include -I${CROI_FLOOR_DIR}/include -I${PROJECT_SOURCE_DIR}/lib/ring)

# croi_user_floor(): builds the floor and the libc once per tree:
# ${CROI_USER_FLOOR} (libfloor.a) and ${CROI_USER_LIBC} (libc.a, its
# pthreads in it, as glibc's are). Three Embedded modules, in the order
# they import each other: LibC (system/libc, V2: the functions under their
# C names, with native/'s C), the Floor, which takes getenv from it, and
# PThread, over the Floor's threads and futexes. All three are
# runtime-free (-no-allocations: they run beneath tier 1's full Swift too,
# M6c). The libc is static-PIE code, which fixed-address programs link too.
function(croi_user_floor)
  set(_dir ${CMAKE_BINARY_DIR}/user-floor)
  set(_libc ${PROJECT_SOURCE_DIR}/system/libc)
  set(_c_sources
    ${CROI_FLOOR_DIR}/runtime.c
    ${CROI_FLOOR_DIR}/stdio.c
    ${PROJECT_SOURCE_DIR}/lib/rt/int128.c
    ${PROJECT_SOURCE_DIR}/lib/rt/stack_protector.c)
  set(_entry ${CROI_FLOOR_DIR}/entry/${CROI_ARCH}.S)
  set(_swift_sources
    ${CROI_FLOOR_DIR}/Start.swift ${CROI_FLOOR_DIR}/Stdout.swift ${CROI_FLOOR_DIR}/Log.swift ${CROI_FLOOR_DIR}/Heap.swift
    ${CROI_FLOOR_DIR}/Thread.swift ${CROI_FLOOR_DIR}/Threads.swift ${CROI_FLOOR_DIR}/Posix.swift
    ${CROI_FLOOR_DIR}/Waits.swift)
  set(_libc_swift
    ${_libc}/string/Memory.swift ${_libc}/string/Strings.swift ${_libc}/string/Strerror.swift
    ${_libc}/stdlib/Stdlib.swift ${_libc}/stdlib/Strtod.swift ${_libc}/stdlib/Errno.swift
    ${_libc}/stdio/Format.swift ${_libc}/stdio/Decimal.swift ${_libc}/stdio/Scan.swift ${_libc}/ctype/Ctype.swift
    ${_libc}/time/Strftime.swift
    ${_libc}/math/Exact.swift ${_libc}/math/Transcendental.swift ${_libc}/math/Inverse.swift
    ${_libc}/math/Power.swift ${_libc}/math/generated/Constants.swift
    ${_libc}/native/Exports.swift ${_libc}/native/Streams.swift)
  set(_libc_c ${_libc}/native/errno.c ${_libc}/native/stdio.c ${_libc}/native/stdlib.c ${_libc}/native/files.c
    ${_libc}/native/dispatch.c ${_libc}/native/tiers.c ${_libc}/native/locale.c
    ${_libc}/native/getopt.c ${_libc}/native/resource.c ${_libc}/native/setjmp-${CROI_ARCH}.S)
  set(_pthread_swift
    ${_libc}/pthread/lib/Condition.swift ${_libc}/pthread/lib/Keys.swift ${_libc}/pthread/lib/Mutex.swift
    ${_libc}/pthread/lib/Once.swift ${_libc}/pthread/lib/RWLock.swift ${_libc}/pthread/lib/Threads.swift
    ${_libc}/pthread/lib/Words.swift ${_libc}/pthread/platform/floor/Platform.swift
    ${_libc}/pthread/native/Exports.swift)
  file(GLOB_RECURSE _headers ${CROI_FLOOR_DIR}/include/* ${PROJECT_SOURCE_DIR}/user/include/croi/*.h
       ${PROJECT_SOURCE_DIR}/kernel/include/*.h ${_libc}/include/* ${_libc}/native/include/*
       ${_libc}/pthread/c/include/*)
  set(_swiftc ${CMAKE_Swift_COMPILER} -target ${CROI_SWIFT_TRIPLE}
      -enable-experimental-feature Embedded -enable-experimental-feature Extern
      -parse-as-library -strict-memory-safety -wmo -Osize -Xfrontend -no-allocations
      -Xfrontend -function-sections ${CROI_DEBUG_SWIFT} -I ${_dir})

  # The libc: PIE code, its module beside the floor's.
  set(_xcc)
  foreach(_f ${CROI_USER_CFLAGS} -fPIE -std=c23 -fno-omit-frame-pointer -I${_libc}/native/include
             -I${_libc}/pthread/c/include -I${PROJECT_SOURCE_DIR}/user/include -I${PROJECT_SOURCE_DIR}/kernel/include
             -I${CROI_FLOOR_DIR}/include)
    list(APPEND _xcc -Xcc ${_f})
  endforeach()
  set(_libc_objects ${_dir}/libc-swift.o)
  # No loop in it may become a call to the functions it defines.
  set(_libc_commands COMMAND ${_swiftc} -Xllvm -disable-loop-idiom-all ${_xcc} -module-name LibC
      -emit-module -emit-module-path ${_dir}/LibC.swiftmodule -c ${_libc_swift} -o ${_dir}/libc-swift.o)
  foreach(_source ${_libc_c})
    get_filename_component(_name ${_source} NAME_WE)
    list(APPEND _libc_commands COMMAND ${CMAKE_C_COMPILER} ${CROI_USER_COMMON_CFLAGS} -fPIE -fstack-protector-strong
         -I${_libc}/include -I${_libc}/native/include -c ${_source} -o ${_dir}/libc-${_name}.o)
    list(APPEND _libc_objects ${_dir}/libc-${_name}.o)
  endforeach()
  add_custom_command(OUTPUT ${_dir}/LibC.swiftmodule ${_libc_objects}
    COMMAND ${CMAKE_COMMAND} -E make_directory ${_dir}
    ${_libc_commands}
    DEPENDS ${_libc_swift} ${_libc_c} ${_headers}
    COMMENT "Building the libc")

  # Two flavors of the floor: fixed-address (ET_EXEC programs) and -fPIE
  # (static PIEs, K11b), libfloor.a and libfloor-pie.a. The first emits
  # its module, for PThread.
  foreach(_flavor "" "-pie")
    set(_objects)
    set(_commands)
    set(_code)
    set(_module)
    if(_flavor STREQUAL "-pie")
      set(_code -fPIE)
    else()
      set(_module -emit-module -emit-module-path ${_dir}/Floor.swiftmodule)
    endif()
    foreach(_source ${_c_sources} ${_entry})
      get_filename_component(_name ${_source} NAME_WE)
      set(_object ${_dir}/${_name}${_flavor}.o)
      set(_protect -fstack-protector-strong)
      if(_name STREQUAL stack_protector)
        set(_protect -fno-stack-protector)
      endif()
      list(APPEND _commands COMMAND ${CMAKE_C_COMPILER} ${CROI_USER_COMMON_CFLAGS} ${_code} ${_protect}
                                    -c ${_source} -o ${_object})
      list(APPEND _objects ${_object})
    endforeach()
    set(_xcc)
    foreach(_f ${CROI_USER_CFLAGS} ${_code} -std=c23 -fno-omit-frame-pointer -I${_libc}/native/include -I${PROJECT_SOURCE_DIR}/user/include
               -I${PROJECT_SOURCE_DIR}/kernel/include -I${CROI_FLOOR_DIR}/include)
      list(APPEND _xcc -Xcc ${_f})
    endforeach()
    list(APPEND _commands COMMAND ${_swiftc} ${_xcc} -module-name Floor ${_module}
         -c ${_swift_sources} -o ${_dir}/floor-swift${_flavor}.o)
    list(APPEND _objects ${_dir}/floor-swift${_flavor}.o)
    set(_outputs ${_dir}/libfloor${_flavor}.a)
    if(_module)
      list(APPEND _outputs ${_dir}/Floor.swiftmodule)
    endif()
    add_custom_command(OUTPUT ${_outputs}
      COMMAND ${CMAKE_COMMAND} -E make_directory ${_dir}
      ${_commands}
      COMMAND ${CMAKE_COMMAND} -E rm -f ${_dir}/libfloor${_flavor}.a
      COMMAND ${CMAKE_AR} rcs ${_dir}/libfloor${_flavor}.a ${_objects}
      DEPENDS ${_c_sources} ${_entry} ${_swift_sources} ${_headers} ${_dir}/LibC.swiftmodule
      COMMENT "Building the floor${_flavor}")
  endforeach()

  # The pthreads, over the floor; then libc.a.
  set(_xcc)
  foreach(_f ${CROI_USER_CFLAGS} -fPIE -std=c23 -fno-omit-frame-pointer -I${_libc}/pthread/c/include -I${_libc}/native/include
             -I${PROJECT_SOURCE_DIR}/user/include -I${PROJECT_SOURCE_DIR}/kernel/include -I${CROI_FLOOR_DIR}/include)
    list(APPEND _xcc -Xcc ${_f})
  endforeach()
  add_custom_command(OUTPUT ${_dir}/libc.a
    COMMAND ${_swiftc} ${_xcc} -module-name PThread -c ${_pthread_swift} -o ${_dir}/pthread-swift.o
    COMMAND ${CMAKE_COMMAND} -E rm -f ${_dir}/libc.a
    COMMAND ${CMAKE_AR} rcs ${_dir}/libc.a ${_libc_objects} ${_dir}/pthread-swift.o
    DEPENDS ${_pthread_swift} ${_libc_objects} ${_dir}/Floor.swiftmodule ${_headers}
    COMMENT "Building the pthreads")
  set(CROI_USER_FLOOR ${_dir}/libfloor.a PARENT_SCOPE)
  set(CROI_USER_FLOOR_PIE ${_dir}/libfloor-pie.a PARENT_SCOPE)
  set(CROI_USER_LIBC ${_dir}/libc.a PARENT_SCOPE)
endfunction()

#   croi_user_program(<out.elf> [PIE] [EXPORT_DYNAMIC] [SYS] [IPC] [SOURCES <c>...] [SWIFT <swift>...]
#                     [INCLUDES <dir>...] [STACK <bytes>] [NEEDS <lib.so>...])
# SYS: the program imports Sys (croi_user_sys). IPC: it declares an
# @IPCLibrary (the macro's plugin, CROI_IPC_PLUGIN) or its C includes
# td_wire.h. INCLUDES: more header directories, for C and Swift's clang.
# NEEDS: shared objects (croi_user_library's) it is linked against, each a
# DT_NEEDED entry its starter loads from bootfs's lib/ and binds before it
# runs (D124); it exports its runtime, as EXPORT_DYNAMIC does, and has no
# interpreter. A note of their build IDs (vx library-note) is linked in,
# so the starter refuses a library from another build.
function(croi_user_program output)
  cmake_parse_arguments(U "PIE;EXPORT_DYNAMIC;SYS;IPC" "STACK" "SOURCES;SWIFT;INCLUDES;NEEDS" ${ARGN})
  # PIE: a static PIE (K11b), linked at 0, loaded at a random base by
  # croi's loaders, which apply its R_*_RELATIVE relocations.
  set(_cpie)
  set(_link -static --image-base=0x1000000)
  set(_runtime ${CROI_USER_FLOOR})
  if(U_PIE)
    set(_cpie -fPIE)
    set(_link -static -pie --no-dynamic-linker -ztext)
    set(_runtime ${CROI_USER_FLOOR_PIE})
  endif()
  if(NOT U_STACK)
    set(U_STACK 262144)
  endif()
  set(_sys_flags)
  set(_sys_libs)
  if(U_SYS)
    set(_sys_flags -I ${CROI_USER_SYS_DIR} -Xcc -I${PROJECT_SOURCE_DIR}/system/trace/c/include
        -Xcc -I${PROJECT_SOURCE_DIR}/crypto/accel/include)
    set(_sys_libs ${CROI_USER_SYS})
  endif()
  set(_includes)
  set(_ipc_flags)
  set(_ipc_depends)
  if(U_IPC)
    list(APPEND U_INCLUDES ${PROJECT_SOURCE_DIR}/system/ipc/c/include)
    set(_ipc_flags -load-plugin-executable "${CROI_IPC_PLUGIN}\#IPCMacros")
    set(_ipc_depends vx ${CROI_IPC_PLUGIN})
  endif()
  foreach(_i ${U_INCLUDES})
    list(APPEND _includes -I${_i})
  endforeach()
  get_filename_component(_name ${output} NAME_WE)
  set(_dir ${CMAKE_CURRENT_BINARY_DIR}/${_name}.dir)
  # EXPORT_DYNAMIC: a dynamic section with no relocations (a program that
  # hosts dlopen'd libraries); the loaders take it as a symbol table. Its
  # runtime (the floor and the libc) is linked whole, so a library finds
  # any of it there: one heap, one of everything. Sys and Ld
  # (SYS) are linked as needed and not exported (--exclude-libs): a library
  # compiles in what it uses of Sys, and exported, their unused functions
  # would stay, some needing the Unicode tables (String's ==), which only
  # amd64's Embedded toolchain has, or the hasher's seed.
  # (lld makes a dynamic section for a non-PIC executable only when a
  # shared object is linked: an empty one, --as-needed, so no DT_NEEDED.)
  set(_dynamic_commands)
  set(_dynamic_inputs)
  set(_whole)
  set(_whole_end)
  if(U_EXPORT_DYNAMIC)
    set(_link --image-base=0x1000000 --export-dynamic --exclude-libs=libsys.a --no-dynamic-linker)
    set(_dynamic_commands
        COMMAND ${CMAKE_C_COMPILER} --target=${CROI_CLANG_TRIPLE} -c -x c /dev/null -o ${_dir}/empty.o
        COMMAND ${CMAKE_LINKER} -shared -soname=libempty.so ${_dir}/empty.o -o ${_dir}/libempty.so)
    set(_dynamic_inputs --as-needed ${_dir}/libempty.so)
    set(_whole --whole-archive)
    set(_whole_end --no-whole-archive)
  endif()
  if(U_NEEDS)
    set(_link --export-dynamic --exclude-libs=libsys.a --no-dynamic-linker -ztext)
    if(U_PIE)
      list(PREPEND _link -pie)
    else()
      list(PREPEND _link --image-base=0x1000000)
    endif()
    set(_dynamic_commands)
    set(_dynamic_inputs ${U_NEEDS})
    set(_whole --whole-archive)
    set(_whole_end --no-whole-archive)
  endif()
  set(_objects)
  set(_commands)
  foreach(_source ${U_SOURCES})
    get_filename_component(_base ${_source} NAME_WE)
    list(APPEND _commands COMMAND ${CMAKE_C_COMPILER} ${CROI_USER_COMMON_CFLAGS} ${_cpie} -fstack-protector-strong ${_includes}
                                  -c ${_source} -o ${_dir}/${_base}.o)
    list(APPEND _objects ${_dir}/${_base}.o)
  endforeach()
  croi_library_note(${_dir} "${U_NEEDS}" _commands _objects _note_depends)
  if(U_SWIFT)
    # The user-mode flags (not the kernel's -mno-sse and friends); C
    # declarations come from user/include/module.modulemap (CroiRuntime),
    # the floor's (system/sys/floor/include) and the libc's.
    set(_xcc)
    foreach(_f ${CROI_USER_CFLAGS} ${_cpie} -std=c23 -fno-omit-frame-pointer -I${PROJECT_SOURCE_DIR}/user/include
               -I${PROJECT_SOURCE_DIR}/system/libc/include
               -I${PROJECT_SOURCE_DIR}/kernel/include -I${CROI_FLOOR_DIR}/include ${_includes})
      list(APPEND _xcc -Xcc ${_f})
    endforeach()
    list(APPEND _commands COMMAND ${CMAKE_Swift_COMPILER} -target ${CROI_SWIFT_TRIPLE}
         -enable-experimental-feature Embedded -enable-experimental-feature Lifetimes -enable-experimental-feature Extern
         -parse-as-library -strict-memory-safety -Werror StrictMemorySafety -wmo -Osize
         -Xfrontend -function-sections -module-name ${_name} ${_sys_flags} ${_ipc_flags} ${_xcc}
         -c ${U_SWIFT} -o ${_dir}/${_name}-swift.o)
    list(APPEND _objects ${_dir}/${_name}-swift.o)
  endif()
  add_custom_command(OUTPUT ${output}
    COMMAND ${CMAKE_COMMAND} -E make_directory ${_dir}
    ${_commands}
    ${_dynamic_commands}
    COMMAND ${CMAKE_LINKER} ${_link} -e _start -zseparate-loadable-segments
            -zmax-page-size=4096 -znoexecstack -zstack-size=${U_STACK} --gc-sections --build-id=sha1
            ${_objects} ${_sys_libs} ${_whole} ${_runtime} ${CROI_USER_LIBC} ${_whole_end} ${_dynamic_inputs}
            -o ${output}
    DEPENDS ${U_SOURCES} ${U_SWIFT} ${_sys_libs} ${_runtime} ${CROI_USER_LIBC} ${_ipc_depends} ${U_NEEDS} ${_note_depends}
            ${PROJECT_SOURCE_DIR}/user/include/module.modulemap
    COMMENT "Building user program ${_name}")
endfunction()

#   croi_user_library(<lib<name>.so> [SYS] [IPC] [ONONE] [SOURCES <c>...] [SWIFT <swift>...] [DEFINES <name>...]
#                     [NEEDS <lib.so>...])
# A shared object for bootfs's lib/, which dlopen (system/ld) loads or a
# program is linked against (D124): position-independent code linked with
# only its own sources, its TLS reached by initial-exec (static TLS, all a
# loaded set has). What it uses of the libc, the floor and (SYS) Sys it
# takes from the program it's loaded into, an EXPORT_DYNAMIC or NEEDS one.
# Its Swift module is named after it. IPC: the
# macros (@HotState's, hotreload(2)); DEFINES: compilation conditions;
# ONONE: unoptimized, as a hot image is (a development build, rebuilt
# while the program runs; a release links its code into the program).
# NEEDS: the libraries it needs, each a DT_NEEDED entry, with a note of
# their build IDs, as a program's. Its intermediate files go beside it, so
# two builds of one library can sit in different directories.
function(croi_user_library output)
  cmake_parse_arguments(U "SYS;IPC;ONONE" "" "SOURCES;SWIFT;DEFINES;NEEDS" ${ARGN})
  set(_opt -Osize)
  if(U_ONONE)
    set(_opt -Onone)
  endif()
  get_filename_component(_name ${output} NAME_WE)
  string(REGEX REPLACE "^lib" "" _module ${_name})
  get_filename_component(_out_dir ${output} DIRECTORY)
  set(_dir ${_out_dir}/${_name}.dir)
  set(_sys_flags)
  set(_sys_depends)
  if(U_SYS)
    set(_sys_flags -I ${CROI_USER_SYS_DIR} -Xcc -I${PROJECT_SOURCE_DIR}/system/trace/c/include
        -Xcc -I${PROJECT_SOURCE_DIR}/crypto/accel/include)
    set(_sys_depends ${CROI_USER_SYS})
  endif()
  if(U_IPC)
    list(APPEND _sys_flags -load-plugin-executable "${CROI_IPC_PLUGIN}\#IPCMacros")
    list(APPEND _sys_depends ${CROI_IPC_PLUGIN})
  endif()
  set(_c_defines)
  foreach(_d ${U_DEFINES})
    list(APPEND _sys_flags -D${_d})
    list(APPEND _c_defines -D${_d})
  endforeach()
  set(_objects)
  set(_commands)
  foreach(_source ${U_SOURCES})
    get_filename_component(_base ${_source} NAME_WE)
    list(APPEND _commands COMMAND ${CMAKE_C_COMPILER} ${CROI_USER_COMMON_CFLAGS} -fPIC -ftls-model=initial-exec
                                  -fstack-protector-strong ${_c_defines} -c ${_source} -o ${_dir}/${_base}.o)
    list(APPEND _objects ${_dir}/${_base}.o)
  endforeach()
  croi_library_note(${_dir} "${U_NEEDS}" _commands _objects _note_depends)
  if(U_SWIFT)
    set(_xcc)
    foreach(_f ${CROI_USER_CFLAGS} -fPIC -ftls-model=initial-exec -std=c23 -fno-omit-frame-pointer
               -I${PROJECT_SOURCE_DIR}/user/include -I${PROJECT_SOURCE_DIR}/system/libc/include
               -I${PROJECT_SOURCE_DIR}/kernel/include -I${CROI_FLOOR_DIR}/include)
      list(APPEND _xcc -Xcc ${_f})
    endforeach()
    list(APPEND _commands COMMAND ${CMAKE_Swift_COMPILER} -target ${CROI_SWIFT_TRIPLE}
         -enable-experimental-feature Embedded -enable-experimental-feature Lifetimes -enable-experimental-feature Extern
         -parse-as-library -strict-memory-safety -Werror StrictMemorySafety -wmo ${_opt}
         -Xfrontend -function-sections -module-name ${_module} ${_sys_flags} ${_xcc}
         -c ${U_SWIFT} -o ${_dir}/${_name}-swift.o)
    list(APPEND _objects ${_dir}/${_name}-swift.o)
  endif()
  add_custom_command(OUTPUT ${output}
    COMMAND ${CMAKE_COMMAND} -E make_directory ${_dir}
    ${_commands}
    COMMAND ${CMAKE_LINKER} -shared -soname=${_name}.so -zseparate-loadable-segments -zmax-page-size=4096
            -znoexecstack -ztext --gc-sections --build-id=sha1 ${_objects} ${U_NEEDS} -o ${output}
    DEPENDS ${U_SOURCES} ${U_SWIFT} ${_sys_depends} ${U_NEEDS} ${_note_depends}
            ${PROJECT_SOURCE_DIR}/user/include/module.modulemap
    COMMENT "Building user library ${_name}")
endfunction()

# croi_library_note(<dir> <needs> <commands> <objects> <depends>): for an
# object linked against the libraries <needs> (D124), the commands that
# write their build IDs' note as C (vx library-note) and compile it, added
# to the lists named <commands> and <objects>; <depends> is set to what
# they need. Nothing without libraries.
function(croi_library_note dir needs commands objects depends)
  set(${depends} "" PARENT_SCOPE)
  if(NOT needs)
    return()
  endif()
  set(_c ${${commands}})
  list(APPEND _c COMMAND ${VX} library-note ${dir}/libraries.c ${needs}
                 COMMAND ${CMAKE_C_COMPILER} ${CROI_USER_COMMON_CFLAGS} -c ${dir}/libraries.c -o ${dir}/libraries.o)
  set(_o ${${objects}})
  list(APPEND _o ${dir}/libraries.o)
  set(${commands} "${_c}" PARENT_SCOPE)
  set(${objects} "${_o}" PARENT_SCOPE)
  set(${depends} vx PARENT_SCOPE)
endfunction()

# croi_user_sys(): builds Sys once per tree (system/sys, V2): its modules
# SysABI, Loader (croi's ELF and bootfs readers, user/lib/loader's
# segments and programs: userboot's loading, shared, and system/ld's core,
# which links a program with its libraries, D124), Sys (the API over
# the native backend, which starts processes through Loader, and reads
# what the floor kept), Ld (system/ld: dlopen, over Loader), the trace (Ring,
# TraceFormat, Trace, TraceSession), IPC (system/ipc: IPCWire, and IPC, the runtime
# @IPCLibrary's code calls; the macro is CROI_IPC_PLUGIN) and Node
# (system/node: the protocol, NodeTree, namespaces and /srv), Directives
# (system/directives: the one record format, D86), Guide (system/guide:
# the manual's pages, D86) and Launch (system/launch: manifests and the
# launcher, D65), Embedded
# Swift, into ${CROI_USER_SYS_DIR} (their .swiftmodule files) and
# ${CROI_USER_SYS} (libsys.a). Programs built with SYS import them.
# Static-PIE code, which fixed-address programs link too.
function(croi_user_sys)
  set(_dir ${CMAKE_BINARY_DIR}/user-sys)
  set(_sys ${PROJECT_SOURCE_DIR}/system/sys)
  set(_xcc)
  foreach(_f ${CROI_USER_CFLAGS} -fPIE -std=c23 -fno-omit-frame-pointer -I${PROJECT_SOURCE_DIR}/user/include
             -I${PROJECT_SOURCE_DIR}/system/libc/include
             -I${PROJECT_SOURCE_DIR}/kernel/include -I${CROI_FLOOR_DIR}/include
             -I${PROJECT_SOURCE_DIR}/system/trace/c/include -I${PROJECT_SOURCE_DIR}/crypto/accel/include)
    list(APPEND _xcc -Xcc ${_f})
  endforeach()
  set(_swiftc ${CMAKE_Swift_COMPILER} -target ${CROI_SWIFT_TRIPLE} -enable-experimental-feature Embedded
      -enable-experimental-feature Lifetimes -parse-as-library -strict-memory-safety -Werror StrictMemorySafety
      -wmo -Osize -Xfrontend -function-sections ${CROI_DEBUG_SWIFT} -I ${_dir} ${_xcc})
  set(_abi ${_sys}/abi/Values.swift)
  set(_loader ${PROJECT_SOURCE_DIR}/lib/elf/Elf/ElfImage.swift ${PROJECT_SOURCE_DIR}/user/lib/loader/Bootfs.swift
      ${PROJECT_SOURCE_DIR}/user/lib/loader/Segments.swift ${PROJECT_SOURCE_DIR}/user/lib/loader/Program.swift
      ${PROJECT_SOURCE_DIR}/system/ld/lib/Dynamic.swift ${PROJECT_SOURCE_DIR}/system/ld/lib/Link.swift
      ${PROJECT_SOURCE_DIR}/user/lib/loader/Linked.swift)
  set(_api ${_sys}/api/Handles.swift ${_sys}/api/Lock.swift ${_sys}/api/Log.swift ${_sys}/api/Objects.swift ${_sys}/api/Startup.swift
      ${_sys}/backend/native/Kernel.swift ${_sys}/backend/native/Loader.swift
      ${_sys}/backend/native/UTC.swift ${_sys}/backend/native/Stdio.swift)
  set(_ld ${PROJECT_SOURCE_DIR}/system/ld/native/Linker.swift ${PROJECT_SOURCE_DIR}/system/ld/native/Exports.swift)
  # The trace (system/trace, D50): the one ring, the format, the writer
  # over the region a process is given (td_trace_cpu.h's inline counter
  # and atomics; a thread's ring pointer is the floor's thread block's,
  # so td_trace_cpu.c is the hosted build's) and the session.
  set(_trace ${PROJECT_SOURCE_DIR}/system/trace)
  set(_ring ${PROJECT_SOURCE_DIR}/lib/ring/Ring/Ring.swift ${PROJECT_SOURCE_DIR}/lib/ring/Ring/RingMemory.swift)
  set(_trace_format ${_trace}/format/Format.swift)
  set(_trace_writer ${_trace}/writer/Trace.swift ${_trace}/writer/native/Region.swift)
  set(_trace_session ${_trace}/session/Session.swift)
  file(GLOB _ipc_wire CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/system/ipc/wire/*.swift)
  file(GLOB _ipc CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/system/ipc/runtime/*.swift)
  file(GLOB _node CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/system/node/lib/*.swift)
  file(GLOB _directives CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/system/directives/lib/*.swift)
  file(GLOB _guide CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/system/guide/lib/*.swift)
  file(GLOB _launch CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/system/launch/lib/*.swift)
  # ACPI (drivers/bus/acpi, D74): the tables and the AML interpreter, linked
  # only by what imports it (devmgr, bin/acpi-test).
  file(GLOB _acpi CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/drivers/bus/acpi/lib/*.swift)
  # PCI over ECAM (drivers/bus/pci, D74): devmgr and bin/pci-test.
  file(GLOB _pci CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/drivers/bus/pci/lib/*.swift)
  # The flattened devicetree (lib/fdt) and the bus devmgr reads it as
  # (drivers/bus/dt, D154).
  set(_fdt ${PROJECT_SOURCE_DIR}/lib/fdt/Fdt/Fdt.swift ${PROJECT_SOURCE_DIR}/lib/fdt/Fdt/FdtWriter.swift)
  file(GLOB _dtbus CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/drivers/bus/dt/lib/*.swift)
  # The driver host's library and devmgr's (drivers/host, drivers/devmgr/lib, D74).
  file(GLOB _driver_host CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/drivers/host/*.swift)
  file(GLOB _devmgr CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/drivers/devmgr/lib/*.swift)
  # virtio and the input class (drivers/virtio/lib, drivers/input/lib, D74).
  file(GLOB _virtio CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/drivers/virtio/lib/*.swift)
  file(GLOB _input CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/drivers/input/lib/*.swift)
  # The block class, sd(3)'s directory (drivers/block/lib, D106).
  file(GLOB _sd CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/drivers/block/lib/*.swift)
  # The audio class, audio(3)'s directory over a device's cyclic buffers
  # (drivers/audio/lib, D179, D180).
  file(GLOB _audio CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/drivers/audio/lib/*.swift)
  # The display class (D120) and virtio-gpu's requests.
  file(GLOB _display CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/drivers/display/lib/*.swift)
  file(GLOB _virtio_gpu CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/drivers/display/virtio-gpu/lib/*.swift)
  # The GPU class (D121).
  file(GLOB _gpu_device CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/drivers/gpu/lib/*.swift)
  # An I2C bus's transfers (D158).
  file(GLOB _i2c_bus CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/drivers/i2c/lib/*.swift)
  # An SPI bus's transfers (D212).
  file(GLOB _spi_bus CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/drivers/spi/lib/*.swift)
  # The net class, ether(3)'s directory (drivers/net/lib, D82).
  file(GLOB _netclass CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/drivers/net/lib/*.swift)
  # The crypto (D89), the network stack (services/net/lib) and /net's
  # protocols over it (services/net/ip, D79).
  file(GLOB _crypto CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/crypto/lib/*.swift)
  # AES in the CPU's instructions, in C (crypto/accel, D153), under TDCrypto.
  set(_crypto_accel ${PROJECT_SOURCE_DIR}/crypto/accel/aes.c ${PROJECT_SOURCE_DIR}/crypto/accel/include/td_aes.h)
  file(GLOB _net CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/services/net/lib/*.swift)
  file(GLOB _ip CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/services/net/ip/*.swift)
  # Names: the network database, cs and dns (services/ndb/lib, D79).
  file(GLOB _ndb CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/services/ndb/lib/*.swift)
  # ndb's format, which ndb and the themes read (system/ndb, D109).
  file(GLOB _ndbfile CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/system/ndb/lib/*.swift)
  # 9gate: 9P2000's codec, Noise IK, and export and import over them
  # (services/9gate, D77, D78).
  file(GLOB _ninep CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/services/9gate/p9/*.swift)
  file(GLOB _noise CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/services/9gate/noise/*.swift)
  file(GLOB _gate CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/services/9gate/lib/*.swift)
  # The TLS 1.3 client (D190), over the crypto and dialed connections.
  file(GLOB _tls CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/system/tls/lib/*.swift)
  # factotum (D75): keys, and the protocols run with them; 9gate's noise-ik.
  file(GLOB _factotum CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/services/factotum/lib/*.swift)
  # cpu (D77): the session's wire, shared with vx cpu, and the node's server.
  file(GLOB _cpu_protocol CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/services/cpu/protocol/*.swift)
  file(GLOB _cpu_server CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/services/cpu/lib/*.swift)
  # The swarm service (D152).
  file(GLOB _swarm CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/services/swarm/lib/*.swift)
  # Unicode (text/unicode) and Taisce, the one file system (fs/taisce, D8).
  file(GLOB_RECURSE _unicode CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/text/unicode/lib/*.swift)
  file(GLOB _taisce CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/fs/taisce/lib/*.swift)
  # The text stack (text/, D107): fonts, shaping, rasterizing, distance
  # fields, the glyph atlas and paragraphs.
  file(GLOB _opentype CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/text/opentype/lib/*.swift)
  file(GLOB _shape CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/text/shape/lib/*.swift)
  file(GLOB _raster CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/text/raster/lib/*.swift)
  file(GLOB _msdf CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/text/msdf/lib/*.swift)
  file(GLOB _atlas CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/text/atlas/lib/*.swift)
  file(GLOB _textlayout CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/text/layout/lib/*.swift)
  # Light: blending in linear light, its tables lightgen's (ui/light, D110).
  file(GLOB _light CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/ui/light/lib/*.swift)
  # PixelKernels: the UI libraries' pixel work on spans (ui/kernels, D129).
  file(GLOB _pixelkernels CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/ui/kernels/lib/*.swift)
  # Themes: their files, the resolver's layers and theme check (ui/theme, D109).
  file(GLOB _themes CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/ui/theme/lib/*.swift)
  # The UI kit's tier 0 core and the accessibility tree (ui/core, ui/access).
  file(GLOB _accesstree CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/ui/access/lib/*.swift)
  file(GLOB_RECURSE _uicore CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/ui/core/lib/*.swift)
  # The fs protocol (services/fs/lib) and its server, a Taisce volume (fs(4)).
  file(GLOB _fs CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/services/fs/lib/*.swift)
  file(GLOB _fs_server CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/services/fs/server/*.swift)
  # Settings (system/settings, D113): typed attributes on /data/Settings.
  file(GLOB _settings CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/system/settings/lib/*.swift)
  # kbdfs's keyboard and console (services/kbdfs/lib, D83).
  file(GLOB _kbdfs CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/services/kbdfs/lib/*.swift)
  # The mouse service's pointer (services/mouse/lib, D83).
  file(GLOB _mouse CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/services/mouse/lib/*.swift)
  # The audio service's graph (services/audio/lib, D179).
  file(GLOB _audio_mix CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/services/audio/lib/*.swift)
  # Radharc's scene, protocol and input (services/radharc/lib, D107): the
  # console imports its protocol for the handoff.
  file(GLOB _radharc CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/services/radharc/lib/*.swift)
  # The console's grid, renderer and font (services/console/lib, V2 item 8).
  file(GLOB_RECURSE _console CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/services/console/lib/*.swift)
  # The plumber's rules and ports (services/plumber/lib, D85).
  file(GLOB _plumber CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/services/plumber/lib/*.swift)
  # /proc's files (services/proc/lib, D79).
  file(GLOB _proc CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/services/proc/lib/*.swift)
  # Crash records (D191): the panic record's format, and crashd's files and policy.
  file(GLOB _crashlog CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/lib/crashlog/CrashLog/*.swift)
  file(GLOB _crashd CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/services/crashd/lib/*.swift)
  # The SDK's core, VX (sdk/, sdk(2)): its loop, Radharc's windows and the
  # plumber's ports.
  file(GLOB _vx CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/sdk/core/*.swift ${PROJECT_SOURCE_DIR}/sdk/native/*.swift)
  # Hot reload's (sdk/hot, hotreload(2), D122): @HotState, HotFrame and the
  # host, over system/ld's fresh copies.
  file(GLOB _hot CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/sdk/hot/*.swift ${PROJECT_SOURCE_DIR}/sdk/hot/native/*.swift)
  # The codecs index (codecs/lib, codecs(2)).
  file(GLOB_RECURSE _codecs CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/codecs/lib/*.swift)
  # The GPU stack (D121): the GPU class's client, Vulkan's bindings over our
  # loader, Venus and its client driver, the static driver registry, and
  # Loinnir. TDVulkan and TDVenus are C headers of types, through their
  # module maps.
  file(GLOB _gpu_client CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/drivers/gpu/client/*.swift)
  file(GLOB _vulkan CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/graphics/vulkan/swift/Vulkan.swift
       ${PROJECT_SOURCE_DIR}/graphics/vulkan/swift/generated/*.swift ${PROJECT_SOURCE_DIR}/graphics/vulkan/swift/native/*.swift)
  file(GLOB_RECURSE _vulkan_loader CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/graphics/vulkan/loader/*.swift)
  file(GLOB_RECURSE _venus CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/graphics/venus/lib/*.swift)
  file(GLOB_RECURSE _venus_driver CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/graphics/venus/driver/*.swift)
  file(GLOB _vulkan_drivers CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/graphics/vulkan/drivers/native/*.swift
       ${PROJECT_SOURCE_DIR}/graphics/vulkan/drivers/venus/*.swift)
  file(GLOB _loinnir CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/graphics/loinnir/lib/*.swift
       ${PROJECT_SOURCE_DIR}/graphics/loinnir/native/*.swift)
  # The core (D174 section 1, gpucore(2)) and its backends: over Vulkan, and over a Mali GPU's command streams. The
  # Mali backend is one module with MaliCore and the compiler (as gpu-test's program is: their libraries guard
  # their sibling imports with canImport), and the csf client's transport.
  file(GLOB _gpu_core CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/graphics/core/*.swift)
  file(GLOB _gpu_core_vulkan CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/graphics/core/vulkan/*.swift)
  file(GLOB _gpu_core_mali CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/graphics/core/mali/lib/*.swift
       ${PROJECT_SOURCE_DIR}/graphics/core/mali/native/*.swift ${PROJECT_SOURCE_DIR}/graphics/mali/lib/*.swift
       ${PROJECT_SOURCE_DIR}/graphics/compiler/spirv/*.swift ${PROJECT_SOURCE_DIR}/graphics/compiler/ir/*.swift
       ${PROJECT_SOURCE_DIR}/graphics/compiler/passes/*.swift ${PROJECT_SOURCE_DIR}/graphics/compiler/valhall/*.swift
       ${PROJECT_SOURCE_DIR}/graphics/compiler/valhall/backend/lib/*.swift)
  # Radharc's GPU renderer (D121), over Loinnir.
  file(GLOB_RECURSE _radharc_gpu CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/services/radharc/gpu/*.swift)
  # UIGPU (D193): UICore's display list drawn by Loinnir, for apps.
  file(GLOB _ui_gpu_lowering CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/ui/gpu/lowering/*.swift)
  file(GLOB _ui_gpu CONFIGURE_DEPENDS ${PROJECT_SOURCE_DIR}/ui/gpu/lib/*.swift ${PROJECT_SOURCE_DIR}/ui/gpu/generated/*.swift)
  set(_gpu_includes -Xcc -I${PROJECT_SOURCE_DIR}/graphics/vulkan/c/include -Xcc -I${PROJECT_SOURCE_DIR}/graphics/venus/c/include)
  file(GLOB _headers ${CROI_FLOOR_DIR}/include/* ${PROJECT_SOURCE_DIR}/user/include/croi/*.h
       ${PROJECT_SOURCE_DIR}/kernel/include/*.h)
  add_custom_command(OUTPUT ${_dir}/libsys.a
    COMMAND ${CMAKE_COMMAND} -E make_directory ${_dir}
    COMMAND ${_swiftc} -module-name SysABI -emit-module -emit-module-path ${_dir}/SysABI.swiftmodule
            -c ${_abi} -o ${_dir}/sysabi.o
    COMMAND ${_swiftc} -module-name Loader -emit-module -emit-module-path ${_dir}/Loader.swiftmodule
            -c ${_loader} -o ${_dir}/loader.o
    COMMAND ${_swiftc} -module-name Ring -emit-module -emit-module-path ${_dir}/Ring.swiftmodule
            -c ${_ring} -o ${_dir}/ring.o
    COMMAND ${_swiftc} -module-name Sys -emit-module -emit-module-path ${_dir}/Sys.swiftmodule
            -c ${_api} -o ${_dir}/sys.o
    COMMAND ${_swiftc} -module-name Ld -emit-module -emit-module-path ${_dir}/Ld.swiftmodule
            -c ${_ld} -o ${_dir}/ld.o
    COMMAND ${_swiftc} -module-name TraceFormat -emit-module -emit-module-path ${_dir}/TraceFormat.swiftmodule
            -c ${_trace_format} -o ${_dir}/traceformat.o
    COMMAND ${_swiftc} -module-name Trace -emit-module -emit-module-path ${_dir}/Trace.swiftmodule
            -c ${_trace_writer} -o ${_dir}/trace.o
    COMMAND ${_swiftc} -module-name TraceSession -emit-module -emit-module-path ${_dir}/TraceSession.swiftmodule
            -c ${_trace_session} -o ${_dir}/tracesession.o
    COMMAND ${_swiftc} -module-name IPCWire -emit-module -emit-module-path ${_dir}/IPCWire.swiftmodule
            -c ${_ipc_wire} -o ${_dir}/ipcwire.o
    COMMAND ${_swiftc} -load-plugin-executable "${CROI_IPC_PLUGIN}\#IPCMacros" -module-name IPC -emit-module
            -emit-module-path ${_dir}/IPC.swiftmodule -c ${_ipc} -o ${_dir}/ipc.o
    COMMAND ${_swiftc} -load-plugin-executable "${CROI_IPC_PLUGIN}\#IPCMacros" -module-name Node -emit-module
            -emit-module-path ${_dir}/Node.swiftmodule -c ${_node} -o ${_dir}/node.o
    COMMAND ${_swiftc} -module-name Directives -emit-module -emit-module-path ${_dir}/Directives.swiftmodule
            -c ${_directives} -o ${_dir}/directives.o
    COMMAND ${_swiftc} -module-name Guide -emit-module -emit-module-path ${_dir}/Guide.swiftmodule
            -c ${_guide} -o ${_dir}/guide.o
    COMMAND ${_swiftc} -module-name Launch -emit-module -emit-module-path ${_dir}/Launch.swiftmodule
            -c ${_launch} -o ${_dir}/launch.o
    COMMAND ${_swiftc} -module-name TDACPI -emit-module -emit-module-path ${_dir}/TDACPI.swiftmodule
            -c ${_acpi} -o ${_dir}/acpi.o
    COMMAND ${_swiftc} -module-name PCI -emit-module -emit-module-path ${_dir}/PCI.swiftmodule
            -c ${_pci} -o ${_dir}/pci.o
    COMMAND ${_swiftc} -module-name Fdt -emit-module -emit-module-path ${_dir}/Fdt.swiftmodule
            -c ${_fdt} -o ${_dir}/fdt.o
    COMMAND ${_swiftc} -module-name DeviceTreeBus -emit-module -emit-module-path ${_dir}/DeviceTreeBus.swiftmodule
            -c ${_dtbus} -o ${_dir}/dtbus.o
    COMMAND ${_swiftc} -module-name DriverHost -emit-module -emit-module-path ${_dir}/DriverHost.swiftmodule
            -c ${_driver_host} -o ${_dir}/driverhost.o
    COMMAND ${_swiftc} -module-name DevMgr -emit-module -emit-module-path ${_dir}/DevMgr.swiftmodule
            -c ${_devmgr} -o ${_dir}/devmgr.o
    COMMAND ${_swiftc} -module-name Virtio -emit-module -emit-module-path ${_dir}/Virtio.swiftmodule
            -c ${_virtio} -o ${_dir}/virtio.o
    COMMAND ${_swiftc} -module-name InputDevice -emit-module -emit-module-path ${_dir}/InputDevice.swiftmodule
            -c ${_input} -o ${_dir}/input.o
    COMMAND ${_swiftc} -module-name Sd -emit-module -emit-module-path ${_dir}/Sd.swiftmodule
            -c ${_sd} -o ${_dir}/sd.o
    COMMAND ${_swiftc} -load-plugin-executable "${CROI_IPC_PLUGIN}\#IPCMacros" -module-name AudioDevice -emit-module
            -emit-module-path ${_dir}/AudioDevice.swiftmodule
            -c ${_audio} -o ${_dir}/audiodevice.o
    COMMAND ${_swiftc} -load-plugin-executable "${CROI_IPC_PLUGIN}\#IPCMacros" -module-name DisplayDevice -emit-module
            -emit-module-path ${_dir}/DisplayDevice.swiftmodule -c ${_display} -o ${_dir}/displaydevice.o
    COMMAND ${_swiftc} -module-name VirtioGPU -emit-module -emit-module-path ${_dir}/VirtioGPU.swiftmodule
            -c ${_virtio_gpu} -o ${_dir}/virtiogpu.o
    COMMAND ${_swiftc} -load-plugin-executable "${CROI_IPC_PLUGIN}\#IPCMacros" -module-name GPUDevice -emit-module
            -emit-module-path ${_dir}/GPUDevice.swiftmodule -c ${_gpu_device} -o ${_dir}/gpudevice.o
    COMMAND ${_swiftc} -load-plugin-executable "${CROI_IPC_PLUGIN}\#IPCMacros" -module-name I2CBus -emit-module
            -emit-module-path ${_dir}/I2CBus.swiftmodule -c ${_i2c_bus} -o ${_dir}/i2cbus.o
    COMMAND ${_swiftc} -load-plugin-executable "${CROI_IPC_PLUGIN}\#IPCMacros" -module-name SPIBus -emit-module
            -emit-module-path ${_dir}/SPIBus.swiftmodule -c ${_spi_bus} -o ${_dir}/spibus.o
    COMMAND ${_swiftc} -module-name NetClass -emit-module -emit-module-path ${_dir}/NetClass.swiftmodule
            -c ${_netclass} -o ${_dir}/netclass.o
    COMMAND ${CMAKE_C_COMPILER} --target=${CROI_CLANG_TRIPLE} ${CROI_USER_CFLAGS} -std=c23 -O2 -ffreestanding -fPIE
            -fno-omit-frame-pointer -ffunction-sections -fdata-sections -I${PROJECT_SOURCE_DIR}/crypto/accel/include
            -I${PROJECT_SOURCE_DIR}/kernel/include -c ${PROJECT_SOURCE_DIR}/crypto/accel/aes.c -o ${_dir}/tdcryptoaccel.o
    COMMAND ${_swiftc} -module-name TDCrypto -emit-module -emit-module-path ${_dir}/TDCrypto.swiftmodule
            -c ${_crypto} -o ${_dir}/tdcrypto.o
    COMMAND ${_swiftc} -module-name Net -emit-module -emit-module-path ${_dir}/Net.swiftmodule
            -c ${_net} -o ${_dir}/net.o
    COMMAND ${_swiftc} -module-name IP -emit-module -emit-module-path ${_dir}/IP.swiftmodule
            -c ${_ip} -o ${_dir}/ip.o
    COMMAND ${_swiftc} -module-name NdbFile -emit-module -emit-module-path ${_dir}/NdbFile.swiftmodule
            -c ${_ndbfile} -o ${_dir}/ndbfile.o
    COMMAND ${_swiftc} -module-name Ndb -emit-module -emit-module-path ${_dir}/Ndb.swiftmodule
            -c ${_ndb} -o ${_dir}/ndb.o
    COMMAND ${_swiftc} -module-name NineP -emit-module -emit-module-path ${_dir}/NineP.swiftmodule
            -c ${_ninep} -o ${_dir}/ninep.o
    COMMAND ${_swiftc} -module-name Noise -emit-module -emit-module-path ${_dir}/Noise.swiftmodule
            -c ${_noise} -o ${_dir}/noise.o
    COMMAND ${_swiftc} -module-name TLS -emit-module -emit-module-path ${_dir}/TLS.swiftmodule
            -c ${_tls} -o ${_dir}/tls.o
    COMMAND ${_swiftc} -load-plugin-executable "${CROI_IPC_PLUGIN}\#IPCMacros" -module-name Factotum -emit-module
            -emit-module-path ${_dir}/Factotum.swiftmodule
            -c ${_factotum} -o ${_dir}/factotum.o
    # fs's protocol before 9gate, whose import speaks it (D151).
    COMMAND ${_swiftc} -load-plugin-executable "${CROI_IPC_PLUGIN}\#IPCMacros" -module-name Fs -emit-module
            -emit-module-path ${_dir}/Fs.swiftmodule -c ${_fs} -o ${_dir}/fs.o
    COMMAND ${_swiftc} -module-name Gate -emit-module -emit-module-path ${_dir}/Gate.swiftmodule
            -c ${_gate} -o ${_dir}/gate.o
    COMMAND ${_swiftc} -module-name CpuProtocol -emit-module -emit-module-path ${_dir}/CpuProtocol.swiftmodule
            -c ${_cpu_protocol} -o ${_dir}/cpuprotocol.o
    COMMAND ${_swiftc} -module-name CpuServer -emit-module -emit-module-path ${_dir}/CpuServer.swiftmodule
            -c ${_cpu_server} -o ${_dir}/cpuserver.o
    COMMAND ${_swiftc} -module-name Swarm -emit-module -emit-module-path ${_dir}/Swarm.swiftmodule
            -c ${_swarm} -o ${_dir}/swarm.o
    COMMAND ${_swiftc} -module-name TDUnicode -emit-module -emit-module-path ${_dir}/TDUnicode.swiftmodule
            -c ${_unicode} -o ${_dir}/tdunicode.o
    COMMAND ${_swiftc} -module-name Taisce -emit-module -emit-module-path ${_dir}/Taisce.swiftmodule
            -c ${_taisce} -o ${_dir}/taisce.o
    COMMAND ${_swiftc} -module-name OpenType -emit-module -emit-module-path ${_dir}/OpenType.swiftmodule
            -c ${_opentype} -o ${_dir}/opentype.o
    COMMAND ${_swiftc} -module-name Shape -emit-module -emit-module-path ${_dir}/Shape.swiftmodule
            -c ${_shape} -o ${_dir}/shape.o
    COMMAND ${_swiftc} -module-name Raster -emit-module -emit-module-path ${_dir}/Raster.swiftmodule
            -c ${_raster} -o ${_dir}/raster.o
    COMMAND ${_swiftc} -module-name MSDF -emit-module -emit-module-path ${_dir}/MSDF.swiftmodule
            -c ${_msdf} -o ${_dir}/msdf.o
    COMMAND ${_swiftc} -module-name GlyphAtlas -emit-module -emit-module-path ${_dir}/GlyphAtlas.swiftmodule
            -c ${_atlas} -o ${_dir}/glyphatlas.o
    COMMAND ${_swiftc} -module-name Light -emit-module -emit-module-path ${_dir}/Light.swiftmodule
            -c ${_light} -o ${_dir}/light.o
    COMMAND ${_swiftc} -module-name PixelKernels -emit-module -emit-module-path ${_dir}/PixelKernels.swiftmodule
            -c ${_pixelkernels} -o ${_dir}/pixelkernels.o
    COMMAND ${_swiftc} -module-name TextLayout -emit-module -emit-module-path ${_dir}/TextLayout.swiftmodule
            -c ${_textlayout} -o ${_dir}/textlayout.o
    COMMAND ${_swiftc} -module-name Themes -emit-module -emit-module-path ${_dir}/Themes.swiftmodule
            -c ${_themes} -o ${_dir}/themes.o
    COMMAND ${_swiftc} -module-name AccessTree -emit-module -emit-module-path ${_dir}/AccessTree.swiftmodule
            -c ${_accesstree} -o ${_dir}/accesstree.o
    COMMAND ${_swiftc} -module-name UICore -emit-module -emit-module-path ${_dir}/UICore.swiftmodule
            -c ${_uicore} -o ${_dir}/uicore.o
    COMMAND ${_swiftc} -load-plugin-executable "${CROI_IPC_PLUGIN}\#IPCMacros" -module-name FsServer -emit-module
            -emit-module-path ${_dir}/FsServer.swiftmodule -c ${_fs_server} -o ${_dir}/fsserver.o
    COMMAND ${_swiftc} -module-name Settings -emit-module -emit-module-path ${_dir}/Settings.swiftmodule
            -c ${_settings} -o ${_dir}/settings.o
    COMMAND ${_swiftc} -module-name Kbdfs -emit-module -emit-module-path ${_dir}/Kbdfs.swiftmodule
            -c ${_kbdfs} -o ${_dir}/kbdfs.o
    COMMAND ${_swiftc} -module-name Mouse -emit-module -emit-module-path ${_dir}/Mouse.swiftmodule
            -c ${_mouse} -o ${_dir}/mouse.o
    COMMAND ${_swiftc} -module-name AudioMix -emit-module -emit-module-path ${_dir}/AudioMix.swiftmodule
            -c ${_audio_mix} -o ${_dir}/audiomix.o
    COMMAND ${_swiftc} -load-plugin-executable "${CROI_IPC_PLUGIN}\#IPCMacros" -module-name Radharc -emit-module
            -emit-module-path ${_dir}/Radharc.swiftmodule -c ${_radharc} -o ${_dir}/radharc.o
    COMMAND ${_swiftc} -module-name Console -emit-module -emit-module-path ${_dir}/Console.swiftmodule
            -c ${_console} -o ${_dir}/console.o
    COMMAND ${_swiftc} -module-name Plumber -emit-module -emit-module-path ${_dir}/Plumber.swiftmodule
            -c ${_plumber} -o ${_dir}/plumber.o
    COMMAND ${_swiftc} -module-name CrashLog -emit-module -emit-module-path ${_dir}/CrashLog.swiftmodule
            -c ${_crashlog} -o ${_dir}/crashlog.o
    COMMAND ${_swiftc} -module-name CrashD -emit-module -emit-module-path ${_dir}/CrashD.swiftmodule
            -c ${_crashd} -o ${_dir}/crashd.o
    COMMAND ${_swiftc} -module-name Proc -emit-module -emit-module-path ${_dir}/Proc.swiftmodule
            -c ${_proc} -o ${_dir}/proc.o
    COMMAND ${_swiftc} -module-name VX -emit-module -emit-module-path ${_dir}/VX.swiftmodule
            -c ${_vx} -o ${_dir}/vx.o
    COMMAND ${_swiftc} -load-plugin-executable "${CROI_IPC_PLUGIN}\#IPCMacros" -module-name Hot -emit-module
            -emit-module-path ${_dir}/Hot.swiftmodule -c ${_hot} -o ${_dir}/hot.o
    COMMAND ${_swiftc} -module-name Codecs -emit-module -emit-module-path ${_dir}/Codecs.swiftmodule
            -c ${_codecs} -o ${_dir}/codecs.o
    COMMAND ${_swiftc} -module-name GPUClient -emit-module -emit-module-path ${_dir}/GPUClient.swiftmodule
            -c ${_gpu_client} -o ${_dir}/gpuclient.o
    COMMAND ${_swiftc} ${_gpu_includes} -module-name VulkanLoader -emit-module
            -emit-module-path ${_dir}/VulkanLoader.swiftmodule -c ${_vulkan_loader} -o ${_dir}/vulkanloader.o
    COMMAND ${_swiftc} ${_gpu_includes} -module-name Vulkan -emit-module -emit-module-path ${_dir}/Vulkan.swiftmodule
            -c ${_vulkan} -o ${_dir}/vulkan.o
    COMMAND ${_swiftc} ${_gpu_includes} -module-name Venus -emit-module -emit-module-path ${_dir}/Venus.swiftmodule
            -c ${_venus} -o ${_dir}/venus.o
    COMMAND ${_swiftc} ${_gpu_includes} -module-name VenusDriver -emit-module
            -emit-module-path ${_dir}/VenusDriver.swiftmodule -c ${_venus_driver} -o ${_dir}/venusdriver.o
    COMMAND ${_swiftc} ${_gpu_includes} -module-name VulkanDriversNative -emit-module
            -emit-module-path ${_dir}/VulkanDriversNative.swiftmodule -c ${_vulkan_drivers} -o ${_dir}/vulkandrivers.o
    COMMAND ${_swiftc} -module-name GPUCore -emit-module -emit-module-path ${_dir}/GPUCore.swiftmodule
            -c ${_gpu_core} -o ${_dir}/gpucore.o
    COMMAND ${_swiftc} ${_gpu_includes} -module-name GPUCoreVulkan -emit-module
            -emit-module-path ${_dir}/GPUCoreVulkan.swiftmodule -c ${_gpu_core_vulkan} -o ${_dir}/gpucorevulkan.o
    COMMAND ${_swiftc} -module-name GPUCoreMali -emit-module -emit-module-path ${_dir}/GPUCoreMali.swiftmodule
            -c ${_gpu_core_mali} -o ${_dir}/gpucoremali.o
    COMMAND ${_swiftc} ${_gpu_includes} -module-name Loinnir -emit-module -emit-module-path ${_dir}/Loinnir.swiftmodule
            -c ${_loinnir} -o ${_dir}/loinnir.o
    COMMAND ${_swiftc} ${_gpu_includes} -module-name RadharcGPU -emit-module
            -emit-module-path ${_dir}/RadharcGPU.swiftmodule -c ${_radharc_gpu} -o ${_dir}/radharcgpu.o
    COMMAND ${_swiftc} -module-name UIGPULowering -emit-module -emit-module-path ${_dir}/UIGPULowering.swiftmodule
            -c ${_ui_gpu_lowering} -o ${_dir}/uigpulowering.o
    COMMAND ${_swiftc} ${_gpu_includes} -module-name UIGPU -emit-module
            -emit-module-path ${_dir}/UIGPU.swiftmodule -c ${_ui_gpu} -o ${_dir}/uigpu.o
    COMMAND ${CMAKE_COMMAND} -E rm -f ${_dir}/libsys.a
    COMMAND ${CMAKE_AR} rcs ${_dir}/libsys.a ${_dir}/sysabi.o ${_dir}/loader.o ${_dir}/sys.o ${_dir}/ld.o
            ${_dir}/ring.o ${_dir}/traceformat.o ${_dir}/trace.o ${_dir}/tracesession.o
            ${_dir}/ipcwire.o ${_dir}/ipc.o ${_dir}/node.o ${_dir}/directives.o ${_dir}/guide.o ${_dir}/launch.o ${_dir}/acpi.o ${_dir}/pci.o
            ${_dir}/fdt.o ${_dir}/dtbus.o ${_dir}/driverhost.o ${_dir}/devmgr.o ${_dir}/virtio.o ${_dir}/input.o ${_dir}/sd.o ${_dir}/audiodevice.o ${_dir}/displaydevice.o ${_dir}/virtiogpu.o ${_dir}/gpudevice.o ${_dir}/i2cbus.o ${_dir}/spibus.o ${_dir}/netclass.o ${_dir}/tdcrypto.o ${_dir}/tdcryptoaccel.o ${_dir}/net.o ${_dir}/ip.o ${_dir}/ndbfile.o ${_dir}/ndb.o ${_dir}/ninep.o ${_dir}/noise.o ${_dir}/tls.o ${_dir}/factotum.o ${_dir}/gate.o ${_dir}/cpuprotocol.o ${_dir}/cpuserver.o ${_dir}/swarm.o ${_dir}/tdunicode.o ${_dir}/taisce.o ${_dir}/opentype.o ${_dir}/shape.o ${_dir}/raster.o ${_dir}/msdf.o ${_dir}/glyphatlas.o ${_dir}/light.o ${_dir}/pixelkernels.o ${_dir}/textlayout.o ${_dir}/themes.o ${_dir}/accesstree.o ${_dir}/uicore.o ${_dir}/fs.o ${_dir}/fsserver.o ${_dir}/settings.o ${_dir}/kbdfs.o ${_dir}/mouse.o ${_dir}/audiomix.o ${_dir}/radharc.o ${_dir}/console.o ${_dir}/plumber.o ${_dir}/proc.o ${_dir}/crashlog.o ${_dir}/crashd.o ${_dir}/vx.o ${_dir}/hot.o ${_dir}/codecs.o ${_dir}/gpuclient.o ${_dir}/vulkanloader.o ${_dir}/vulkan.o ${_dir}/venus.o ${_dir}/venusdriver.o ${_dir}/vulkandrivers.o ${_dir}/gpucore.o ${_dir}/gpucorevulkan.o ${_dir}/gpucoremali.o ${_dir}/loinnir.o ${_dir}/radharcgpu.o ${_dir}/uigpulowering.o ${_dir}/uigpu.o
    DEPENDS ${_abi} ${_loader} ${_api} ${_ld} ${_ring} ${_trace_format} ${_trace_writer} ${_trace_session} ${_ipc_wire}
            ${_ipc} ${_node} ${_directives} ${_guide} ${_launch} ${_acpi} ${_pci} ${_fdt} ${_dtbus} ${_driver_host} ${_devmgr} ${_virtio} ${_input} ${_sd} ${_audio} ${_display} ${_virtio_gpu} ${_gpu_device} ${_i2c_bus} ${_spi_bus} ${_netclass} ${_crypto} ${_crypto_accel} ${_net} ${_ip} ${_ndbfile} ${_ndb} ${_ninep} ${_noise} ${_tls} ${_factotum} ${_gate} ${_cpu_protocol} ${_cpu_server} ${_swarm} ${_unicode} ${_taisce} ${_opentype} ${_shape} ${_raster} ${_msdf} ${_atlas} ${_light} ${_pixelkernels} ${_textlayout} ${_themes} ${_accesstree} ${_uicore} ${_fs} ${_fs_server} ${_settings} ${_kbdfs} ${_mouse} ${_audio_mix} ${_radharc} ${_console} ${_plumber} ${_proc} ${_crashlog} ${_crashd} ${_vx} ${_hot} ${_codecs} ${_gpu_client} ${_vulkan_loader} ${_vulkan} ${_venus} ${_venus_driver} ${_vulkan_drivers} ${_gpu_core} ${_gpu_core_vulkan} ${_gpu_core_mali} ${_loinnir} ${_radharc_gpu} ${_ui_gpu_lowering} ${_ui_gpu}
            ${_headers} vx ${CROI_IPC_PLUGIN}
    COMMENT "Building Sys")
  set(CROI_USER_SYS_DIR ${_dir} PARENT_SCOPE)
  set(CROI_USER_SYS ${_dir}/libsys.a PARENT_SCOPE)
endfunction()
