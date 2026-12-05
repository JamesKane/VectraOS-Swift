// SPDX-License-Identifier: BSD-3-Clause

// The shared test report (D209, logging(2)) for tier 1's tests in C, which can't compile in
// user/test/report/Report.swift. A passing check and the detail before it are DEBUG lines kept in a buffer; the
// first failure prints the buffer at ERROR and then its own line, and what is noted after it is said at ERROR; the
// summary is the one INFO line a program ends with. For a program of one source file.

#pragma once
#include <stdarg.h>
#include <stdio.h>
#include <td_floor.h>

enum { REPORT_LINES = 128, REPORT_WIDTH = 256 };

static const char *report_program;
static char report_held[REPORT_LINES][REPORT_WIDTH];
static int report_next, report_count;
static int report_checks, report_failures;

static void report_say(uint8_t severity, const char *line) {
  fflush(stdout);  // what printf holds goes first
  td_log_write(severity, line, strlen(line));
}

/// Formats `<program>: <lead><format>` into the buffer's next line and returns it.
__attribute__((format(printf, 2, 0))) static const char *report_keep(const char *lead, const char *format, va_list ap) {
  char *line = report_held[report_next];
  report_next = (report_next + 1) % REPORT_LINES;
  if (report_count < REPORT_LINES) report_count++;
  int n = snprintf(line, REPORT_WIDTH, "%s: %s", report_program, lead);
  if (n < 0 || n >= REPORT_WIDTH) n = REPORT_WIDTH - 1;
  vsnprintf(line + n, (size_t)(REPORT_WIDTH - n), format, ap);
  return line;
}

static void report_detail(const char *line) {
  if (td_log_enabled(CROI_LOG_DEBUG)) report_say(CROI_LOG_DEBUG, line);
  else if (report_failures) report_say(CROI_LOG_ERROR, line);
}

/// A line of detail.
__attribute__((format(printf, 1, 2))) static void note(const char *format, ...) {
  va_list ap;
  va_start(ap, format);
  report_detail(report_keep("", format, ap));
  va_end(ap);
}

/// A check that passed: `<program>: ok: <what>`.
__attribute__((format(printf, 1, 2))) static void passed(const char *format, ...) {
  va_list ap;
  va_start(ap, format);
  report_checks++;
  report_detail(report_keep("ok: ", format, ap));
  va_end(ap);
}

/// A check that failed: `<program>: FAILED: <what>`.
__attribute__((format(printf, 1, 2))) static void failed(const char *format, ...) {
  char what[REPORT_WIDTH], line[REPORT_WIDTH];
  va_list ap;
  va_start(ap, format);
  vsnprintf(what, sizeof what, format, ap);
  va_end(ap);
  report_checks++;
  if (!report_failures && !td_log_enabled(CROI_LOG_DEBUG))
    for (int i = report_count; i > 0; i--)
      report_say(CROI_LOG_ERROR, report_held[(report_next + REPORT_LINES - i) % REPORT_LINES]);
  report_failures++;
  snprintf(line, sizeof line, "%s: FAILED: %s", report_program, what);
  report_say(CROI_LOG_ERROR, line);
}

/// The program's last line, and its exit code.
static int report_finish(void) {
  char line[REPORT_WIDTH];
  if (report_failures)
    snprintf(line, sizeof line, "%s: FAILED, %d checks", report_program, report_failures);
  else
    snprintf(line, sizeof line, "%s: passed (%d checks)", report_program, report_checks);
  report_say(report_failures ? CROI_LOG_ERROR : CROI_LOG_INFO, line);
  return report_failures ? 1 : 0;
}
