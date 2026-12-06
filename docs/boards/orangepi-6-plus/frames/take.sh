#!/bin/bash
# The site's frames of the Orange Pi 6 Plus's desktop (vectra-os.org, V6f's exit): for each frame, a fresh warm boot of
# the board's desktop image, the frame's setup commands run on the board (NAME.rc, through vx cpu), then its drive(1)
# script (NAME.drive), which ends in `shot`: the screen at 1920x1080 through Radharc's capture, written to OUT/NAME.png.
#
#   take.sh [-o OUT] HOST [NAME...]
#
# The board runs the desktop image already (vx cpu answers at HOST); from FreeBSD, boot it first with the board-run
# skill's script and BOARD_PASS="launcher: started" BOARD_RETURN=0. Frames: every NAME.drive here, in order.
# A frame that needs vkmark installed on the board's volume (`vx install -n vkmark-vol HOST build/arm64/tier1/vkmark`)
# says so in its .rc. OUT is build/shots/site by default. VX is vx (.build/debug/vx of this tree).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../../.." && pwd)
VX=${VX:-$root/.build/debug/vx}
out=$root/build/shots/site
if [[ ${1:-} == -o ]]; then out=$2; shift 2; fi
host=${1:?usage: take.sh [-o OUT] HOST [NAME...]}
shift
mkdir -p "$out"
if (($# == 0)); then
  set -- $(cd "$here" && ls *.drive | sed 's/\.drive$//')
fi
cpu() { "$VX" cpu "$@" "$host"; }
cd "$root"
"$VX" remote boot arm64 --image board-desktop "$host" > "$out/boot.log" 2>&1 || { tail -5 "$out/boot.log"; exit 1; }
first=1
for name in "$@"; do
  [[ -f $here/$name.drive ]] || { echo "take.sh: no frame $name" >&2; exit 2; }
  ((first)) || "$VX" remote boot arm64 --image board-desktop "$host" > "$out/boot.log" 2>&1
  first=0
  # The desktop is up once its windows are listed with Deskbar among them.
  for _ in $(seq 60); do
    cpu -c 'cat /svc/windows/list' 2>/dev/null | grep -q Deskbar && break
    sleep 2
  done
  sleep 3
  if [[ -f $here/$name.rc ]]; then
    cpu -r "$root/man" -c "$(grep -v '^#' "$here/$name.rc")" > "$out/$name.rc.log" 2>&1
  fi
  cp "$here/$name.drive" "$out/$name.drive"
  cpu -r "$out" -c "drive /mnt/term/root/$name.drive" > "$out/$name.log" 2>&1 || { cat "$out/$name.log"; exit 1; }
  rm "$out/$name.drive"
  # A workspace's mode is kept in Settings across boots: leave it floating for the next frame.
  cpu -c 'echo mode space >/svc/windows/ctl' > /dev/null 2>&1
  [[ -s $out/$name.png ]] || { echo "take.sh: $name took no frame"; cat "$out/$name.log"; exit 1; }
  echo "took $out/$name.png at $(git -C "$root" describe --always --dirty --abbrev=10)"
done
