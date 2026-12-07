// SPDX-License-Identifier: BSD-3-Clause

// A writer stops at the limit of unreported events and goes on when its reader reports; a reader that reads reports
// often enough never to be stopped (D213).

import Radharc
import Testing

@Test func aWriterStopsAtTheLimitAndGoesOnWhenTold() {
  var f = EventFlow()
  for _ in 0..<EventFlow.limit - 1 { f.sent() }
  #expect(!f.behind)
  f.sent()
  #expect(f.behind)
  f.heard(EventFlow.report)
  #expect(!f.behind && f.unheard == EventFlow.limit - EventFlow.report)
  // A report of more than was sent leaves no credit for later.
  f.heard(.max)
  #expect(f.unheard == 0)
}

@Test func aReaderThatReadsIsNeverStopped() {
  var f = EventFlow()
  var r = EventReader()
  var reports = 0
  for _ in 0..<10_000 {
    #expect(!f.behind)
    f.sent()
    if let n = r.read() {
      f.heard(n)
      reports += 1
    }
  }
  #expect(reports == 10_000 / Int(EventFlow.report) && f.unheard < EventFlow.report)
}
