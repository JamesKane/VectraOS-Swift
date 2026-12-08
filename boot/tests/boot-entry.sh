#!/usr/bin/env bash
# boot-entry (D187): the loader's boot entry, over six boots of one
# firmware variable store, which qemu.sh keeps in the work directory.
# The ESP is the loader alone, so a boot ends at the loader's report; each
# boot's request is a file on that ESP, and each report is the loader's
# console. QEMU's virtual FAT drive keeps no deletion (the file is back
# at the next boot, from the host's directory), so that the request acts
# once is the loader's own report, after it asked firmware whether the file
# is gone.
#
#   1. place=first on a store the firmware has filled with its own entries:
#      the entry is added and goes first, the others behind it as they were.
#   2. list: a later boot finds the entry, one, in place, pointing at the
#      loader's own file, and the request gone.
#   3. place=last: the same entry is reused and goes last.
#   4. list: it is there, last, still one entry; the others' lines are
#      the same as before.
#   5. a malformed request: reported, removed, nothing changed.
#   6. place=first: the same entry again, first, no second entry.
#
#   boot-entry.sh QEMU ARCH LOADER-EFI BOOT-NAME WORK EDK2

set -euo pipefail
qemu=$1 arch=$2 loader=$3 bootname=$4 work=$5 edk2=$6

rm -rf "$work"
mkdir -p "$work/esp/EFI/BOOT" "$work/esp/croi"
cp "$loader" "$work/esp/EFI/BOOT/$bootname"

fail() { echo "boot-entry: $*" >&2; exit 1; }

# boot NAME REQUEST: one boot with REQUEST at \croi\bootentry; its console
# is $work/NAME.log, cleaned of CRs.
boot() {
  printf '%s\n' "$2" > "$work/esp/croi/bootentry"
  "$qemu" --test "boot entry: request " --then 'sleep 2' --timeout 100 \
    "$arch" "$work/esp" "$work" "$edk2" > "$work/$1.raw" 2>&1 \
    || { tail -20 "$work/$1.raw"; fail "boot $1: no report from the loader"; }
  # The firmware's messages, which can split a line of the loader's, are taken out with their newlines first.
  tr -d '\r' < "$work/$1.raw" | LC_ALL=C awk '
    match($0, /MnpAddFreeTxBuf: |Failed to generate random data /) { printf "%s", substr($0, 1, RSTART - 1); next }
    { print }' | grep -a 'boot entry: ' | sed 's/^.*boot entry: /boot entry: /' > "$work/$1.log" || true
  grep -aq '^boot entry: request removed$' "$work/$1.log" || { cat "$work/$1.log"; fail "boot $1: request not removed"; }
}

# order NAME: the numbers of the boot's BootOrder line, in order.
order() { sed -n 's/^boot entry: BootOrder *//p' "$work/$1.log" | tail -1; }
# vectra NAME: the numbers of the boot's entries described VectraOS.
vectra() { sed -n 's/^boot entry: Boot\([0-9A-F]*\) active "VectraOS".*/\1/p' "$work/$1.log"; }
# others NAME: the lines of the boot's list for every entry but VectraOS's.
others() { grep -a '^boot entry: Boot[0-9A-F]* ' "$work/$1.log" | grep -av '"VectraOS"' || true; }

# 1. The entry is added first; firmware's own entries come after it.
boot add-first 'place=first'
added=$(sed -n 's/^boot entry: Boot\([0-9A-F]*\) added, first$/\1/p' "$work/add-first.log")
[[ -n $added ]] || { cat "$work/add-first.log"; fail "boot add-first: no entry added first"; }
order1=$(order add-first)
[[ ${order1%% *} == "$added" ]] || fail "the entry $added is not first in: $order1"
rest=${order1#"$added"}
rest=${rest# }
[[ -n $rest ]] || fail "firmware's own entries are gone: $order1 (or it made none, so nothing here shows they are kept)"
case " $rest " in *" $added "*) fail "the entry $added is twice in: $order1" ;; esac
echo "boot-entry: Boot$added added first; firmware's entries kept: $rest"

# 2. A later boot finds it, in place, pointing at the loader's own file.
boot list-1 'list'
[[ $(order list-1) == "$order1" ]] || fail "the order changed between boots: $(order list-1), was $order1"
[[ $(vectra list-1) == "$added" ]] || fail "list-1: VectraOS entries: $(vectra list-1 | tr '\n' ' '), want $added"
grep -aq "^boot entry: Boot$added active \"VectraOS\" \\\\EFI\\\\BOOT\\\\$bootname\$" "$work/list-1.log" \
  || { cat "$work/list-1.log"; fail "list-1: the entry doesn't point at \\EFI\\BOOT\\$bootname"; }
[[ -n $(others list-1) ]] || fail "list-1: no other entries listed"

# 3. Last: the same entry, reused, goes after the others.
boot reuse-last 'place=last'
grep -aq "^boot entry: Boot$added reused, last\$" "$work/reuse-last.log" \
  || { cat "$work/reuse-last.log"; fail "reuse-last: the entry wasn't reused"; }
[[ $(order reuse-last) == "$rest $added" ]] || fail "reuse-last: order $(order reuse-last), want $rest $added"

# 4. And it is still one entry, last, the others' lines the same.
boot list-2 'list'
[[ $(order list-2) == "$rest $added" ]] || fail "list-2: order $(order list-2), want $rest $added"
[[ $(vectra list-2) == "$added" ]] || fail "list-2: VectraOS entries: $(vectra list-2 | tr '\n' ' ')"
[[ $(others list-2) == "$(others list-1)" ]] || fail "list-2: the other entries changed"

# 5. A malformed request is reported and removed, and changes nothing.
boot malformed 'place=middle'
grep -aq '^boot entry: malformed request' "$work/malformed.log" || { cat "$work/malformed.log"; fail "malformed: not reported"; }

# 6. First again: still the one entry.
boot reuse-first 'place=first'
grep -aq "^boot entry: Boot$added reused, first\$" "$work/reuse-first.log" \
  || { cat "$work/reuse-first.log"; fail "reuse-first: the entry wasn't reused"; }
[[ $(order reuse-first) == "$added $rest" ]] || fail "reuse-first: order $(order reuse-first), want $added $rest"
echo "boot-entry: the entry reused, never twice; the request acts once"
