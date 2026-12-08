# D217. The program that shows text windows is `terminal`, not `rio` (2026-12-08, decided by the owner, V6f item 19; amends D75)

rio is Plan 9's window system and GUI. D75 gave the name to something
smaller: the program whose windows run rc, with rio's text window and its
files. Radharc is our window system and window manager.

## The decision

The program, its service, its directory and its pages are `terminal`
(the owner, 2026-12-08): `terminal(1)`, `terminal(4)`,
`terminal-surface(5)`, the protocol `vectraos.terminal.Surface`, the
module `TerminalWindows` and the tests `terminal-test`, `boot-terminal`
and `boot-terminal-kvm`. Its windows were already titled Terminal.

Radharc and `vt` keep their names. What D75 chose to do is unchanged: the
window is Plan 9 rio's text window, with its files and `wctl`'s verbs.
"rio" in the tree now means Plan 9's, or 9front's.

## Not chosen

`term`, and `win`, acme's name for a shell in an editable window.

"The terminal" is also what cpu(1) calls the machine that connects (D75):
that use stands.
