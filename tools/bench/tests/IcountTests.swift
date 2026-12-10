// SPDX-License-Identifier: BSD-3-Clause

import Bench
import Testing

private let console = """
  [0.5] some kernel line
  [1.0] ICOUNT begin
  ICOUNT A1 0 100\r
  ICOUNT A1 1 100
  ICOUNT A2 0 50
  ICOUNT A2 1 50
  ICOUNT end
  """

/// The plugin's totals at the marks for two loops of two workloads: A1's is 100 operations of
/// 10 user and 300 kernel instructions, A1's second the same plus a timer interrupt (40 more
/// kernel), A2's 50 of 12 and 400, and its second the same.
private let log = """
  CROIINSN 0 1000 5000
  CROIINSN 0 2000 35000
  CROIINSN 0 2100 36000
  CROIINSN 0 3100 70000
  CROIINSN 0 3200 71000
  CROIINSN 0 3800 91000
  CROIINSN 0 3900 92000
  CROIINSN 0 4500 112000
  """

@Test func marksAreReadFromTheLogAndOtherLinesSkipped() {
  let marks = parseIcountMarks("qemu: noise\nCROIINSN 0 7 9\nCROIINSN x 1 1\nCROIINSN 1 8 10\r\n")
  #expect(marks == [IcountMark(vcpu: 0, user: 7, kernel: 9), IcountMark(vcpu: 1, user: 8, kernel: 10)])
}

@Test func theBenchsLinesAreReadWhateverPrecedesThem() {
  let run = parseIcountConsole(console)
  #expect(run.began && run.ended)
  #expect(run.failures.isEmpty)
  #expect(run.loops.map(\.id) == ["A1", "A1", "A2", "A2"])
  #expect(run.loops.map(\.n) == [100, 100, 50, 50])
}

@Test func aFailureIsKept() {
  let run = parseIcountConsole("ICOUNT begin\nICOUNT FAIL A4 2 -3\n")
  #expect(run.failures == ["FAIL A4 2 -3"])
  #expect(throws: IcountError.failed(["FAIL A4 2 -3"])) { _ = try icountReps(run, marks: []) }
}

@Test func aLoopIsTheDifferenceOfItsTwoMarksOverItsOperations() throws {
  let reps = try icountReps(parseIcountConsole(console), marks: parseIcountMarks(log))
  #expect(reps.count == 4)
  #expect(reps[0] == IcountRep(id: "A1", user: 10, kernel: 300))
  #expect(reps[1] == IcountRep(id: "A1", user: 10, kernel: 340))
  #expect(reps[2] == IcountRep(id: "A2", user: 12, kernel: 400))
  #expect(reps[0].total == 310)
}

@Test func theWrongNumberOfMarksIsRefused() {
  let run = parseIcountConsole(console)
  let marks = Array(parseIcountMarks(log).dropLast())
  #expect(throws: IcountError.markCount(loops: 4, marks: 7)) { _ = try icountReps(run, marks: marks) }
  #expect(throws: IcountError.unfinished) { _ = try icountReps(parseIcountConsole("ICOUNT A1 0 1\n"), marks: []) }
}

@Test func theLowestRepetitionIsTheWorkloadsCostAndTheSpreadSaysHowMuchMoreOthersSaw() throws {
  let reps = try icountReps(parseIcountConsole(console), marks: parseIcountMarks(log))
  let results = summarizeIcount(reps)
  #expect(results.map(\.id) == ["A1", "A2"])
  #expect(results[0].kernel == 300 && results[0].user == 10 && results[0].total == 310)
  #expect(results[0].spread == 40 && results[0].samples == 2)
  #expect(results[1].spread == 0)
}

@Test func numbersAreRoundedAndSigned() {
  #expect(fixed(1856.4) == "1856")
  #expect(fixed(1856.5) == "1857")
  #expect(fixed(0.05, 1) == "0.1")
  #expect(fixed(-17.44, 1) == "-17.4")
  #expect(fixed(-0.01, 1) == "0.0")
  #expect(percentChange(from: 2247, to: 1856) == "-17.4%")
  #expect(percentChange(from: 100, to: 103.2) == "+3.2%")
  #expect(percentChange(from: 100, to: 100) == "0.0%")
  #expect(percentChange(from: 0, to: 5) == "-")
}

@Test func theComparisonPutsTheReferenceFirstAndShowsTheChange() {
  let old = [IcountResult(id: "A4", user: 22, kernel: 2000, total: 2022, spread: 0, samples: 5)]
  let new = [IcountResult(id: "A4", user: 22, kernel: 1800, total: 1822, spread: 3, samples: 5),
             IcountResult(id: "A1", user: 10, kernel: 300, total: 310, spread: 0, samples: 5)]
  let text = renderIcountCompare(old: old, oldLabel: "abc", new: new, newLabel: "def", boots: 2)
  #expect(text.contains("| A4 | 2000 | 1800 | -10.0% | 22 | 22 | 2022 | 1822 | -9.9% |"))
  #expect(text.contains("| A1 | - | 300 | - | - | 10 | - | 310 | - |"))
}

@Test func theHistoryHasAKernelUserAndTotalLineForEachWorkload() {
  let samples = icountSamples([IcountResult(id: "A4", user: 22, kernel: 1838, total: 1860, spread: 0, samples: 5)],
                              date: "2026-12-09T10:00Z", commit: "abc")
  #expect(samples.map { $0.name } == ["A4.kernel", "A4.user", "A4.total"])
  #expect(samples.map { $0.line } == ["2026-12-09T10:00Z\tabc\tA4.kernel\t1838.000",
                                  "2026-12-09T10:00Z\tabc\tA4.user\t22.000",
                                  "2026-12-09T10:00Z\tabc\tA4.total\t1860.000"])
  #expect(parseHistory(samples.map { $0.line }.joined(separator: "\n")) == samples)
}

@Test func theIPCWorkloadsAreInTheOrderTheBenchRunsThem() {
  #expect(icountWorkloads.suffix(3).map(\.id) == ["A9", "A14", "A14r"])
  #expect(icountLoopRange("A1") == 0...4)
  #expect(icountLoopRange("A6") == 45...49)
  #expect(icountLoopRange("A14r") == 60...64)
  #expect(icountLoopRange("nothing") == nil)
}

// MARK: Attribution

private let profileText = """
  # marks 12 loops 5 6
  ffffffd199205000 10 10
  ffffffd199205004 10 10
  ffffffd199206000 3 8
  ffffffd199207010 5 6
  ffffffd199207014 5 6
  ffffffd199209000 2 2
  """

/// A kernel linked at 0xffffffff80000000, which the profile above ran at 0xffffffd199200000.
private let nm = """
  ffffffff80000000 T _start
  ffffffff80002300 t OUTLINED_FUNCTION_1
  ffffffff80002314 t OUTLINED_FUNCTION_2
  ffffffff80004000 D some_data
  ffffffff80005000 T $e6Kernel8SyscallsO8dispatchyySpySo22arch_exception_frame_taGFZ
  ffffffff80006000 t exception_common_user
  ffffffff80007000 t OUTLINED_FUNCTION_1
  ffffffff80009000 T tail
  """
private let slide: UInt64 = 0xffffffd199200000 &- 0xffffffff80000000
private let dispatch = "$e6Kernel8SyscallsO8dispatchyySpySo22arch_exception_frame_taGFZ"

@Test func theKernelsSlideIsTakenFromItsLogLine() {
  let line = "  image:  0x5bc5d000 -> 0xffffffd199200000; kaslr: image 0xffffffd199200000-0xffffffd1992d0010, "
    + "link 0xffffffff80000000\n"
  #expect(parseKernelSlide("boot\n" + line + "  EL: 1\n") == slide)
  #expect(parseKernelSlide("kaslr: off, image at its link address 0xffffffff80000000\n") == 0)
  #expect(parseKernelSlide("croi kernel\n") == nil)
}

@Test func theProfileTableIsReadAndAMalformedOneRefused() {
  let p = parseIcountProfile(profileText)
  #expect(p?.marks == 12)
  #expect(p?.first == 5 && p?.last == 6)
  #expect(p?.sites.count == 6)
  #expect(p?.sites[2] == IcountSite(address: 0xffffffd199206000, counts: [3, 8]))
  #expect(parseIcountProfile("ffffffd199205000 10 10\n") == nil)  // no header
  #expect(parseIcountProfile("# marks 12 loops 5 6\nffffffd199205000 10\n") == nil)  // a count too few
  #expect(parseIcountProfile("# marks 12 loops 5 6\nxyz 1 2\n") == nil)
  #expect(parseIcountProfile("# marks 12 loops 6 5\n") == nil)
}

@Test func symbolsAreTheCodeOnesInAddressOrder() {
  let text = "ffffffff80000100 t b\nffffffff80000000 T a\nffffffff80000200 D data\nffffffff80000300 W w\n"
  #expect(parseIcountSymbols(text).map(\.name) == ["a", "b", "w"])
}

@Test func theLowestLoopIsAttributedToItsFunctionsPerOperation() throws {
  let profile = try #require(parseIcountProfile(profileText))
  let a = try #require(attributeIcount(profile, id: "A9", slide: slide, symbols: parseIcountSymbols(nm), operations: 10))
  // The first loop's column totals 35 instructions, the second's 42.
  #expect(a.loop == 0)
  #expect(a.loops == 2)
  #expect(a.total == 3.5)
  // 0x5000 is the dispatcher (20), 0x6000 exception_common_user (3), 0x7010 and 0x7014 in the second
  // OUTLINED_FUNCTION_1 (10, a row for all of them), 0x9000 `tail` (2).
  #expect(a.functions.map(\.name) == [dispatch, icountOutlinedPrefix + "*", "exception_common_user", "tail"])
  #expect(a.functions.map(\.perOperation) == [2.0, 1.0, 0.3, 0.2])
  // How often each one's first instruction ran: the dispatcher 10 times in 10 operations, the entry code 3, `tail` 2.
  #expect(a.functions.map(\.calls) == [1.0, 0.0, 0.3, 0.2])
  // The entry symbol's first instruction ran 3 times, the dispatcher's 10.
  #expect(a.entries == 0.3)
  #expect(a.syscalls == 1.0)
}

@Test func anEmptyProfileOrNoSymbolsAttributesNothing() throws {
  let profile = try #require(parseIcountProfile("# marks 2 loops 0 0\n"))
  #expect(attributeIcount(profile, id: "A1", slide: 0, symbols: parseIcountSymbols(nm), operations: 10) == nil)
  let busy = try #require(parseIcountProfile(profileText))
  #expect(attributeIcount(busy, id: "A9", slide: slide, symbols: [], operations: 10) == nil)
  #expect(attributeIcount(busy, id: "A9", slide: slide, symbols: parseIcountSymbols(nm), operations: 0) == nil)
}

@Test func anAddressBelowEverySymbolIsAttributedToAQuestionMark() throws {
  let profile = try #require(parseIcountProfile("# marks 2 loops 0 0\n1000 4\n"))
  let a = try #require(attributeIcount(profile, id: "A1", slide: 0, symbols: parseIcountSymbols(nm), operations: 2))
  #expect(a.functions == [IcountFunction(name: "?", perOperation: 2.0, symbols: 1)])
  #expect(a.entries == 0)
}

@Test func theAttributionTableShowsTheTopRowsTheRestAndTheTotal() throws {
  let profile = try #require(parseIcountProfile(profileText))
  let a = try #require(attributeIcount(profile, id: "A9", slide: slide, symbols: parseIcountSymbols(nm), operations: 10))
  let text = renderIcountAttribution(a, commit: "abc", top: 2, names: [dispatch: "Syscalls.dispatch(_:)"])
  #expect(text.contains("| 1 | 2.0 | 1.00 | 57.1% | `Syscalls.dispatch(_:)` |"))
  #expect(text.contains("| 2 | 1.0 | 0.00 | 28.6% | `OUTLINED_FUNCTION_*` |"))
  #expect(text.contains("| | 0.5 | | 14.3% | 2 other functions |"))
  #expect(text.contains("| | 3.5 | | 100.0% | kernel total |"))
  #expect(text.contains("Kernel entries from user space per operation: 0.30; system calls per operation: 1.00."))
  #expect(text.contains("server process"))
}
