# Fails if a release kernel (D209) is over its size budget
# (docs/performance.md, "Size").
#
#   cmake -DOBJCOPY=<llvm-objcopy> -DIMAGE=<kernel.elf> -DARCH=<arch> -P CheckKernelSize.cmake
#
# The size is the file stripped of its symbols and debugging information
# (llvm-objcopy -S): the code and data the image carries, without .bss.
# A limit is raised only by a decision entry, never in the change that
# would fail it.

set(_limit_amd64 819200)   # 800 KiB; 739,808 bytes when set
set(_limit_arm64 819200)   # 800 KiB; 752,072
set(_limit_rv64 786432)    # 768 KiB; 715,320

set(_stripped ${IMAGE}.stripped)
execute_process(COMMAND ${OBJCOPY} -S ${IMAGE} ${_stripped} RESULT_VARIABLE rc)
if(NOT rc EQUAL 0)
  message(FATAL_ERROR "llvm-objcopy failed on ${IMAGE}")
endif()
file(SIZE ${_stripped} bytes)
file(REMOVE ${_stripped})
set(limit ${_limit_${ARCH}})
if(NOT limit)
  message(FATAL_ERROR "no release kernel size budget for ${ARCH}")
endif()
message(STATUS "release kernel, ${ARCH}: ${bytes} bytes (budget ${limit})")
if(bytes GREATER limit)
  message(FATAL_ERROR
    "${IMAGE} is ${bytes} bytes stripped, over the release kernel's budget of ${limit} (docs/performance.md, \"Size\").")
endif()
