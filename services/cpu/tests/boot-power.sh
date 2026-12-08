#!/usr/bin/env bash
# boot-power (launcher(8), reboot(8)): the machine's Restart and Shut down,
# which Deskbar's menu asks of the launcher's `machine` tree, from a cpu
# session (its manifest holds `machine` too). Three boots of the cpu image
# on one virtio disk:
#   1. writes a file to /data and, with no wait for fs's one-second commit,
#      asks `reboot`: the machine resets (QEMU exits, -no-reboot);
#   2. finds that file (fs committed the volume as the launcher told it to
#      end), writes another and asks `poweroff`: the machine powers off;
#   3. finds the second file, reads that power(8) told the kernel how fast the
#      CPUs run, then tells power of a zone past its critical trip, and the machine powers off; vx fsck checks the volume.
# A boot that ended without telling fs would lose its file: the commit
# comes a second after the write, and the machine goes at once.
#
#   boot-power.sh VX QEMU PORT ARCH ESP WORK EDK2

set -euo pipefail
vx=$1 qemu=$2 port=$3 arch=$4 esp=$5 work=$6 edk2=$7
here=$(cd "$(dirname "$0")" && pwd)
key=$here/terminal.key node=$(cat "$here/node.pub")
mkdir -p "$work"
disk=$work/disk.img
rm -f "$disk"  # a new disk: vx disk makes it, its volume empty
one="restart-$$-$RANDOM" two="shutdown-$$-$RANDOM"
call() { timeout 30 "$vx" cpu --key "$key" -k "$node" -c "$1" "127.0.0.1!$port" < /dev/null 2>&1 | tr -d '\r'; }
export -f call
export vx key node port one two

# First boot: write, then Restart at once.
"$qemu" --test "cpu: listening on" --forward "$port:17019" --disk "$disk" --timeout 120 --exits \
  --then 'call "echo $one >/data/restart && echo reboot >/svc/machine/ctl" || true' \
  "$arch" "$esp" "$work/first" "$edk2" > "$work/first.log" 2>&1 \
  || { echo "boot-power: the first boot didn't end by itself"; tail -20 "$work/first.log"; exit 1; }
grep -aq 'devmgr: rebooting, as /dev/reboot asked' "$work/first/console.log" \
  || { echo "boot-power: the first boot didn't restart"; tail -20 "$work/first.log"; exit 1; }
if grep -aq 'croi kernel: powering off' "$work/first/console.log"; then
  echo "boot-power: Restart powered the machine off"; exit 1
fi
echo "boot-power: Restart reset the machine at once after a write"

# Second boot: the file is there; write another, Shut down at once.
"$qemu" --test "cpu: listening on" --forward "$port:17019" --disk "$disk" --timeout 120 --exits \
  --then 'call "cat /data/restart" | grep -qx "$one" || { echo "boot-power: /data/restart is gone"; exit 1; }
          call "echo $two >/data/shutdown && echo poweroff >/svc/machine/ctl" || true' \
  "$arch" "$esp" "$work/second" "$edk2" > "$work/second.log" 2>&1 \
  || { echo "boot-power: the second boot didn't find /data/restart, or didn't end by itself"; tail -20 "$work/second.log"; exit 1; }
grep -aq 'croi kernel: powering off' "$work/second/console.log" \
  || { echo "boot-power: the second boot didn't power off"; tail -20 "$work/second.log"; exit 1; }
echo "boot-power: the file written before Restart survived it; Shut down powered the machine off"

# Third boot: the file written before Shut down is there. Then a pretend zone
# at 99 C with a critical trip of 98 C: power turns the machine off by Shut
# down, the services told first.
"$qemu" --test "cpu: listening on" --forward "$port:17019" --disk "$disk" --timeout 120 --exits \
  --then 'call "cat /data/shutdown" | grep -qx "$two" || exit 1
          for i in $(seq 60); do call "cat /svc/power/status" > '"$work"'/status && grep -q "^kernel told the CPUs" '"$work"'/status && break; sleep 0.5; done
          grep -qx "kernel told the CPUs run at 1024/1024 of their speed" '"$work"'/status || { cat '"$work"'/status; exit 1; }
          call "echo test-zone 99 98 >/svc/power/ctl" || true' \
  "$arch" "$esp" "$work/third" "$edk2" > "$work/third.log" 2>&1 \
  || { echo "boot-power: the third boot didn't find /data/shutdown, power didn't tell the kernel, or it didn't end by itself"; tail -20 "$work/third.log"; exit 1; }
grep -aq 'power: powering off: test at 99.0 C' "$work/third/console.log" \
  || { echo "boot-power: power didn't power off for the critical zone"; tail -20 "$work/third.log"; exit 1; }
grep -aq 'launcher: poweroff: telling the services' "$work/third/console.log" \
  || { echo "boot-power: the critical power-off didn't tell the services"; tail -20 "$work/third.log"; exit 1; }
if grep -aq 'powering off directly' "$work/third/console.log"; then
  echo "boot-power: Shut down didn't turn the machine off in time"; exit 1
fi
grep -aq 'croi kernel: powering off' "$work/third/console.log" \
  || { echo "boot-power: the critical zone didn't turn the machine off"; tail -20 "$work/third.log"; exit 1; }
echo "boot-power: the file written before Shut down survived it; a critical zone powered the machine off"

"$vx" fsck "$disk"
