#!/bin/bash
# The site's two frames capture(2) can't take, the trusted prompt and the lock screen: QEMU screendumps of arm64 images
# at 1920x1080, into OUT (build/shots/site).
#   cmake --build build/arm64 --target esp-desktop esp-lock-test && docs/boards/orangepi-6-plus/frames/qemu-frames.sh [OUT]
# The prompt is the desktop image's first screen, on a new data volume. The desktop image has no login key, so the lock
# screen is boot-lock's image: it is taken as lock-test, having typed a wrong password, is about to type the right one.
# macOS only: the helpers convert with sips.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../../.." && pwd)
out=${1:-$root/build/shots/site}
mkdir -p "$out"
# The firmware CMake configured the tree with.
EDK2=${EDK2:-$(sed -n "s/^CROI_EDK2_DIR:[A-Z]*=//p" "$root/build/arm64/CMakeCache.txt")}
export EDK2
OUT=$out "$root/docs/design/hig-audit/capture/run.sh" "$root/build/arm64/esp-desktop" "$here/qemu-tour.sh" 1920x1080

work=$(mktemp -d "${TMPDIR:-/tmp}/vx-lock.XXXXXX")  # short: the monitor's socket path is 104 bytes at most
trap 'rm -rf "$work"' EXIT
export VX=${VX:-$root/.build/debug/vx} OUT=$out
"$root/tools/qemu.sh" --test "qemu: sendkey h u n t e r 2" \
  --then ". '$root/docs/design/hig-audit/capture/lib.sh'; shot lock" --timeout 200 arm64 "$root/build/arm64/esp-lock-test" "$work" "$EDK2" \
  -device virtio-gpu-pci,id=gpu0,iommu_platform=on,disable-legacy=on,max_outputs=2,edid=on,xres=1920,yres=1080 > "$out/lock.log" 2>&1

for n in prompt lock; do
  rm -f "$out/$n.ppm"
  [[ -s $out/$n.png ]] || { echo "qemu-frames.sh: no $n.png" >&2; exit 1; }
  echo "took $out/$n.png at $(git -C "$root" describe --always --dirty --abbrev=10)"
done
