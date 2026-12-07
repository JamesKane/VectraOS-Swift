# D213. A reader of Radharc's events says what it has read, and Radharc stops writing to one that doesn't (2026-12-07, accepted by the owner, V6f item 17)

A channel holds what its reader hasn't taken. Past 3500 messages the
kernel raises a policy exception on the writer (channel(2)), which kills
it. Radharc writes a window's events and `shortcuts`' presses to clients
it doesn't trust to read them, and nothing tells it how far behind one
is, so a hung client could take Radharc and every window with it: a
move for each step of its tab dragged, a configure for each change of
focus or step of a resize, a drag over it, a frame for each present,
a press for each chord. The window list's `changed` had done this on the
Orange Pi 6 Plus, and was changed to be asked for (`watch`).

## The decision

1. The window protocol and `shortcuts` take a one-way `heard(events)`
   (radharc version 17): the reader has read that many more. It says so
   every 64 events (`EventFlow.report`).
2. Radharc counts what it writes less what was reported, and at 256
   (`EventFlow.limit`) writes no more to that connection.
3. What it holds meanwhile is the latest of each state: the last
   configure and its scaling, the last frame, the last move, where a
   drag is now; one press for each chord. Drops, ends of drags, views
   gone and file choosers' answers are all kept.
4. The next `heard` sends what is held.

Every reader of these events reports: the SDK, for every Kit and SDK
program; the console; `chords`.

## Not chosen

- **The kernel tells a writer its channel's backlog** (an
  `object_get_info` topic). It covers every service and any client,
  hostile ones too, but it is kernel surface Zircon doesn't have. The
  owner chose the protocol first (2026-12-07).
- **A `watch` for each batch,** as the window list has. A window has
  events at its frame rate, and a request before each batch would cost a
  message a frame; a report every 64 events costs one in 64.
- **A job policy that fails the write.** No policy condition covers a
  full channel (job(2)).

## What it doesn't cover

A client that says it has read what it hasn't is believed: this guards
Radharc against a hung or stuck client, not a hostile one. Other
services that write events to their clients have no such limit.
