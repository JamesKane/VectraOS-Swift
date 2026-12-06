# Fails if a release kernel image (D209) still holds a self-test.
#
#   cmake -DNM=<llvm-nm> -DIMAGE=<kernel.elf> -P CheckNoSelfTests.cmake
#
# A test is in its own file, which only a debug build links
# (kernel/Kernel/Tests, usertest.S, testprograms.S; Release/Stages.swift is
# the release's empty form). After --gc-sections, a symbol of a type named
# ...SelfTest, or of a test program the kernel carries, is here only if
# something in the release still reaches it. Production's own checks at
# boot, such as Random.selfTest's known answer, aren't tests in this sense.
# A test written into a production function under another name isn't seen.

execute_process(COMMAND ${NM} --defined-only ${IMAGE}
                OUTPUT_VARIABLE symbols RESULT_VARIABLE rc)
if(NOT rc EQUAL 0)
  message(FATAL_ERROR "llvm-nm failed on ${IMAGE}")
endif()

string(REGEX MATCHALL "[^ \t\n]*(SelfTest|usertest|croi_user_test|croi_user_program|croi_swift_test)[^ \t\n]*"
       found "${symbols}")
if(found)
  list(SUBLIST found 0 10 found)
  string(REPLACE ";" " " found "${found}")
  message(FATAL_ERROR
    "${IMAGE} is a release build and holds self-tests: ${found}\n"
    "Put the test in kernel/Kernel/Tests, behind a KernelTests stage with an\n"
    "empty form in Release/Stages.swift. Find the user with:\n"
    "  ld.lld --why-live=<symbol> ...")
endif()
