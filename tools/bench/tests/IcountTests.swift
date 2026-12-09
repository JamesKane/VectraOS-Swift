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
