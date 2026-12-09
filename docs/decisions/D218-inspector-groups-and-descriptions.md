# D218. Inspector groups its processes and says what each is, from the manifests (2026-12-09, accepted by the owner, V6h; the plan of V6f item 14)

A lay user can't tell that `rge-61:00.0` is the network card's driver.
Inspector lists processes by name only. It gains collapsible groups and a
plain-words line for each process.

## What the code already has

- The launcher makes one job for each service (`Job.create`), and every
  process a service starts, devmgr's driver hosts included, is in that
  job's tree.
- proc(4) already knows each process's chain of job koids (`jobs`, for
  `notepg`). It serves no name for them.
- No process-to-service map is served anywhere. The launcher's `memory`
  counts a service's processes without naming them.

## The decision

**One source: the manifest.** A service's manifest and a driver's
`driver.manifest` gain `describe <words>` (the words are one sentence, as
`app <name>`'s are) and, for a service, `group desktop` (the default is
`system`). Apps are the services with `app`; drivers are what devmgr
bound. A process none of those names is Other. There is no table in
Inspector and no guess from a name.

**The join is by job koid, in Inspector.**

- proc(4) serves `/proc/<pid>/jobs`: the koids of the jobs above the
  process, outermost first. This is what `notepg` already walks.
- The launcher serves `/svc/launcher/about`: a line for each service,
  `<job koid>`, its group, its name, its description, separated by tabs.
- devmgr serves `/svc/devmgr/about`: the same for each driver host's job
  (group `driver`), with its device.
- Inspector reads the three and matches the deepest job it knows. The
  launcher and devmgr hold the manifests, proc holds the tree, and none
  of them learns of the others.

**Descriptions for drivers.** The driver's `describe`, else `<class>
driver for <vendor>:<device>` (hex), else `<class> driver`. No table of
vendor and device names is shipped: that is a table of third-party data
(D4's question) and the owner may decide on one later.

**Apps on the volume** may say `describe` and `group` is refused to
them (an app is in Apps), so an installed app can describe itself.

**Every shipped manifest says `describe`.** `vx man --check`'s neighbour
fails a bootfs manifest or a `driver.manifest` that doesn't. Test
fixtures under `tests/` are exempt.

**Inspector's view.** Groups Apps, Desktop, Drivers, System services,
Other, each with its count, CPU and memory, collapsible, with a plain
list one click away. Sort works within a group, search across them, and a
group with no match is hidden. Kit's table has no sections or collapsing,
so a header row that toggles is Inspector's own, built on its table. A
details pane below the list shows the selected process's description,
group, and its `use` lines (what it uses and what uses it). Kit has no
tooltips and gets none here.

## Not in this decision

Ending a process, system time, the GPU's load: proposed in item 14 and
not confirmed by the owner.

## Not chosen

`about` in proc, which would give proc the manifests; and a launcher
`/proc/<pid>/about`, which would give the launcher every process's job
tree. Either makes one service know what another owns.

## Open

`/svc/launcher` is granted whole by the `launcher` directive, so Inspector
would read `status` and `memory` too. A narrower grant is a launcher
change this decision doesn't make.

## Slices

1. This record. 2. `describe` and `group` in the launcher's and devmgr's
parsers, with manifest(6) and driver(6). 3. proc's `jobs`, and both
`about` files, with proc(4) and launcher(8). 4. Inspector's groups and
details pane, with inspector(4), host tests of the grouping and the join,
and a boot check that each process in the image has a group. 5. A
`describe` for every shipped manifest, and the check.
