#!/usr/bin/env bash
# boot-install (install(8), D192): VectraOS installed from a USB stick into
# free space on an NVMe disk that already holds another system, and started
# from its own boot entry. Runs of QEMU on one firmware variable store:
#
#   A. the stick (a usb-storage drive on a qemu-xhci, a FAT32 ESP the firmware
#      boots by \EFI\BOOT\BOOTAA64.EFI) lists the firmware's boot entries,
#      starts its installer, which makes a new ESP and the taisce partition in
#      the free space of an emulated NVMe disk that holds another system's
#      ESP (with its files), another partition (known bytes) and free space,
#      writes the loader, kernel, bootfs and cmdline, checks each, and
#      leaves a request on the stick: place=last, the new ESP's GUID, next.
#   D. (beside A, a variable store of its own) the same install into the other
#      system's ESP instead, beside its files, with the taisce partition that is
#      there kept (so that the table is not written at all): place=first.
#   B. the stick boots again: its loader makes the entry (last), sets BootNext
#      and resets, and the installed system comes up: its fs is on the new
#      taisce partition, which it writes a file to.
#   E. the stick again, asked to list the firmware's boot entries: those of
#      A are all there, unchanged, and VectraOS's is after them.
#   G. a request whose target no partition has: reported and kept, no entry, no reset.
#   F. a request for the same target, first: the entry is reused and moves.
#   C. the disk alone, no stick: the firmware starts the installed system from
#      its own entry, and fs's volume still holds the file.
#
# The host checks the disk image after A and D: the other system's partitions
# and files byte for byte, its table's entries as they were, the new files
# equal to the build's.
#
#   H. the disk alone again, with the cpu server forwarded: the installed system (build 1) is updated from here with vx update
#      (update(8), D202) to the second build: its ESP is served by its esp service, an app of the volume may not have it, every
#      file goes beside the old, and one in place (boot/tests/boot-install-update.sh); the host then checks the disk: the new
#      files are the build's, nothing is left beside, the other system's bytes, files and table entries are as they were.
#   I. the disk alone once more: the second build starts, from the files the update wrote.
#
#   boot-install.sh QEMU VX ARCH STICK-ESP-DIR EDK2 WORK PAYLOAD-BOOTFS PAYLOAD-CMDLINE PAYLOAD2-BOOTFS PAYLOAD2-CMDLINE PORT

set -euo pipefail
qemu=$1 vx=$2 arch=$3 stick_esp=$4 edk2=$5 work=$6 payload=$7 payload_cmdline=$8 payload2=$9 payload2_cmdline=${10} port=${11}

rm -rf "$work"
mkdir -p "$work/empty-esp"
# The virtio disks (one for each firmware variable store's runs): no table, so no taisce of its own.
dataA=$work/data-a.img
dataD=$work/data-d.img
truncate -s 16M "$dataA"
truncate -s 16M "$dataD"
export LC_ALL=C
ufs=516e7cb6-6ecf-11d6-8ff8-00022d09712b

fail() { echo "boot-install: $*" >&2; exit 1; }

# The other system's disk: an ESP with files, a partition of known bytes, and
# free space after them (and room for ours). $1 is the image, $2 the ESP's name, $3 its size, and
# $4, if there, makes a taisce partition of 64 MiB after the other one (a volume of ours that is kept).
make_other() {
  local img=$1 esp=$2 size=$3 tmp=$work/make.$$
  mkdir -p "$tmp"
  "$vx" disk "$img" 512M "$esp:$size:efi" "other:128M:$ufs" ${4:+taisce:64M}
  for d in EFI EFI/BOOT EFI/FreeBSD EFI/ubuntu croi; do "$vx" fat "$img@$esp" mkdir "$d"; done
  "$vx" fat "$img@$esp" put-pattern 1 150000 EFI/BOOT/BOOTAA64.EFI
  "$vx" fat "$img@$esp" put-pattern 2 70000 EFI/FreeBSD/loader.efi
  printf 'shim' >"$tmp/shim"
  "$vx" fat "$img@$esp" put "$tmp/shim" EFI/ubuntu/shimaa64.efi
  "$vx" fat "$img@$esp" put-pattern 3 40000 croi/croi.20261031
  printf 'not ours' >"$tmp/long"
  "$vx" fat "$img@$esp" put "$tmp/long" 'Long Named Other File.txt'
  # The other partition starts after the ESP, on the next MiB (vx disk's layout).
  "$vx" fat pattern "$tmp/other.bin" 9 134217728
  dd if="$tmp/other.bin" of="$img" bs=1048576 seek=$((1 + ${size%M})) conv=notrunc status=none
  rm -rf "$tmp"
}

# The stick (tools/install-stick.sh): a GPT disk with one ESP, the installer's image as \croi and
# the loader as the removable-media fallback, as the Orange Pi's menu boots one; $2 is what the
# installer is asked, as a stick made for a disk has it.
make_stick() {
  "$(dirname "$0")/../../tools/install-stick.sh" "$vx" "$stick_esp" "$1" 256M '*' "$2"
}

# The text of the GUID whose 16 bytes (as hex) a table stores.
guid_text() {
  local h=$1
  echo "${h:6:2}${h:4:2}${h:2:2}${h:0:2}-${h:10:2}${h:8:2}-${h:14:2}${h:12:2}-${h:16:4}-${h:20:12}"
}
# entry_hex IMG N OFFSET LENGTH: bytes of table entry N (from 1), as hex.
entry_hex() {
  dd if="$1" bs=1 skip=$((1024 + ($2 - 1) * 128 + $3)) count="$4" status=none | od -An -tx1 | tr -d ' \n'
}
# entry_name IMG N: the entry's name (UTF-16, ASCII here).
entry_name() {
  dd if="$1" bs=1 skip=$((1024 + ($2 - 1) * 128 + 56)) count=72 status=none | tr -d '\0'
}
efi_type=c12a7328-f81f-11d2-ba4b-00a0c93ec93b
taisce_type=4b7e1c5a-3d0e-9a4f-8c21-560bd739e412

# log NAME: the console as text.
# The firmware's own messages come on the same console, at times in the middle of one of the loader's lines: each is taken
# out with its newline, which joins the line again.
log() {
  tr -d '\r' < "$work/$1.raw" | LC_ALL=C awk '
    match($0, /MnpAddFreeTxBuf: |Failed to generate random data /) { printf "%s", substr($0, 1, RSTART - 1); next }
    { print }'
}
# say NAME TEXT: the console has a line holding TEXT.
# said NAME TEXT: grep reads the whole log (no -q): under pipefail, -q exits at the first match and tr dies of SIGPIPE on a log bigger than the pipe.
said() { log "$1" | grep -aF -- "$2" > /dev/null; }
need() { said "$1" "$2" || { log "$1" | tail -25; fail "$1: the console never said '$2'"; }; }
# order NAME: the numbers of the last BootOrder line the loader printed.
order() { log "$1" | sed -n 's/^boot entry: BootOrder *//p' | tail -1; }

# The other system's files, byte for byte, and its partition and table.
check_other() { # IMG ESP-NAME WHAT
  local img=$1 esp=$2 what=$3 tmp=$work/chk.$$ f
  mkdir -p "$tmp"
  same() { # SEED SIZE PATH
    "$vx" fat "$img@$esp" cat "$3" >"$tmp/got"
    "$vx" fat pattern "$tmp/want" "$1" "$2"
    cmp -s "$tmp/got" "$tmp/want" || fail "$what: the other system's $3 differs"
  }
  same 1 150000 EFI/BOOT/BOOTAA64.EFI
  same 2 70000 EFI/FreeBSD/loader.efi
  same 3 40000 croi/croi.20261031
  "$vx" fat "$img@$esp" cat EFI/ubuntu/shimaa64.efi | cmp -s - <(printf 'shim') || fail "$what: EFI/ubuntu/shimaa64.efi differs"
  "$vx" fat "$img@$esp" cat 'Long Named Other File.txt' | cmp -s - <(printf 'not ours') || fail "$what: the long-named file differs"
  "$vx" fat pattern "$tmp/other.bin" 9 134217728
  dd if="$img" bs=1048576 skip=$((1 + ${4:-64})) count=128 status=none | cmp -s - "$tmp/other.bin" \
    || fail "$what: the other system's partition differs"
  [[ $(entry_hex "$img" 1 0 128) == "$(<"$work/$5.entry1")" ]] || fail "$what: the other system's ESP entry changed"
  [[ $(entry_hex "$img" 2 0 128) == "$(<"$work/$5.entry2")" ]] || fail "$what: the other system's partition entry changed"
  rm -rf "$tmp"
}

# What was installed on ESP-NAME of IMG: the build's files, byte for byte.
check_installed() { # IMG ESP-NAME WHAT [BOOTFS CMDLINE: the second build's, if it is that]
  local img=$1 esp=$2 what=$3 want f
  local bootfs=${4:-$payload} cmdline=${5:-$payload_cmdline}
  for f in "EFI/vectra/BOOTAA64.EFI $stick_esp/EFI/BOOT/BOOTAA64.EFI" "croi/kernel.elf $stick_esp/croi/kernel.elf" \
           "croi/bootfs.img $bootfs" "croi/cmdline $cmdline"; do
    set -- $f
    "$vx" fat "$img@$esp" cat "$1" | cmp -s - "$2" || fail "$what: $1 on the ESP is not the build's $2"
  done
  if command -v fsck_msdos >/dev/null; then
    "$vx" fat "$img@$esp" extract "$work/esp.$$.img"
    fsck_msdos -n "$work/esp.$$.img" >/dev/null || fail "$what: fsck_msdos finds the ESP unclean"
    rm -f "$work/esp.$$.img"
  fi
}

# --- the disks -------------------------------------------------------------

nvme=$work/nvme.img
make_other "$nvme" esp 64M
stickA=$work/stick-a.img
printf -- '--disk /dev/sdN0 --esp new --place last --yes\n' > "$work/answers-a.txt"
make_stick "$stickA" "$work/answers-a.txt"
printf 'list\n' > "$work/list.txt"
"$vx" fat "$stickA@esp" put "$work/list.txt" croi/bootentry
for n in 1 2; do entry_hex "$nvme" $n 0 128 > "$work/before.entry$n"; done

nvmeD=$work/nvme-d.img
make_other "$nvmeD" esp 128M taisce
# The table's sectors (the protective MBR, the header, the entries) and the taisce partition, as they are.
dd if="$nvmeD" bs=512 count=34 status=none > "$work/table-d.before"
dd if="$nvmeD" bs=1048576 skip=257 count=64 status=none > "$work/taisce-d.before"
stickD=$work/stick-d.img
printf -- '--disk /dev/sdN0 --esp esp --taisce keep --place first --yes\n' > "$work/answers-d.txt"
make_stick "$stickD" "$work/answers-d.txt"
for n in 1 2 3; do entry_hex "$nvmeD" $n 0 128 > "$work/before-d.entry$n"; done

# --- A and D: the installs ----------------------------------------------------

( "$qemu" --keep --test "install: passed" --exits --timeout 200 --usb-storage "$stickD" --nvme "$nvmeD" --disk "$dataD" \
    "$arch" "$work/empty-esp" "$work/qemu-d" "$edk2" > "$work/d.raw" 2>&1 ) &
dpid=$!
"$qemu" --keep --test "install: passed" --exits --timeout 200 --usb-storage "$stickA" --nvme "$nvme" --disk "$dataA" \
  "$arch" "$work/empty-esp" "$work/qemu" "$edk2" > "$work/a.raw" 2>&1 \
  || { log a | tail -30; fail "A: the installer didn't pass"; }
wait "$dpid" || { log d | tail -30; fail "D: the installer into the other system's ESP didn't pass"; }

# A: what the loader listed, then what the installer did.
need a "boot entry: request removed"
log a | grep -a '^boot entry: Boot[0-9A-F]* ' | sed 's/^boot entry: //' | sort > "$work/entries-before"
order a > "$work/order-before"
[[ -n $(<"$work/order-before") ]] || fail "A: the firmware had no BootOrder to list"
[[ -s "$work/entries-before" ]] || fail "A: the loader listed no entries"
need a "install: answers on the stick"
need a "install: plan: make an ESP 'vectraos-esp'"
need a "install: plan: make a partition 'taisce'"
for f in EFI/vectra/BOOTAA64.EFI croi/kernel.elf croi/bootfs.img croi/cmdline; do need a "install: $f: "; done
need a "install: request on the stick"
check_other "$nvme" esp "A" 64 before
check_installed "$nvme" vectraos-esp "A"
[[ $(entry_name "$nvme" 3) == vectraos-esp && $(guid_text "$(entry_hex "$nvme" 3 0 16)") == "$efi_type" ]] \
  || fail "A: the table's third entry isn't the new ESP"
[[ $(entry_name "$nvme" 4) == taisce && $(guid_text "$(entry_hex "$nvme" 4 0 16)") == "$taisce_type" ]] \
  || fail "A: the table's fourth entry isn't taisce"
espguid=$(guid_text "$(entry_hex "$nvme" 3 16 16)")
want=$(printf 'place=last\ntarget=%s:\\EFI\\vectra\\BOOTAA64.EFI\nnext\n' "$espguid")
[[ $("$vx" fat "$stickA@esp" cat croi/bootentry) == "$want" ]] \
  || { "$vx" fat "$stickA@esp" cat croi/bootentry; fail "A: the request on the stick isn't: $want"; }
echo "boot-install: A: installed on a new ESP ($espguid) and taisce, the other system's bytes and entries as they were"

# D: into the other system's ESP, beside its files.
need d "install: plan: use the ESP 'esp'"
need d "install: plan: keep the partition 'taisce'"
need d "install: ESP 'esp': FAT32"
need d "install: kept /dev/sdN0/taisce"
check_other "$nvmeD" esp "D" 128 before-d
check_installed "$nvmeD" esp "D"
# Nothing to make: the table is not written at all, and the Taisce volume is as it was.
[[ $(entry_name "$nvmeD" 3) == taisce && $(guid_text "$(entry_hex "$nvmeD" 3 0 16)") == "$taisce_type" ]] \
  || fail "D: the table's third entry isn't taisce"
[[ $(entry_hex "$nvmeD" 3 0 128) == "$(<"$work/before-d.entry3")" ]] || fail "D: the taisce entry changed"
[[ -z $(entry_name "$nvmeD" 4) ]] || fail "D: a fourth partition was made: $(entry_name "$nvmeD" 4)"
dd if="$nvmeD" bs=512 count=34 status=none | cmp -s - "$work/table-d.before" || fail "D: the table was written, though there was nothing to make"
dd if="$nvmeD" bs=1048576 skip=257 count=64 status=none | cmp -s - "$work/taisce-d.before" || fail "D: the kept Taisce volume's bytes changed"
espD=$(guid_text "$(entry_hex "$nvmeD" 1 16 16)")
[[ $("$vx" fat "$stickD@esp" cat croi/bootentry) == "$(printf 'place=first\ntarget=%s:\\EFI\\vectra\\BOOTAA64.EFI\nnext\n' "$espD")" ]] \
  || fail "D: the request doesn't say place=first and the ESP it used ($espD)"
echo "boot-install: D: installed into the other system's ESP beside its files, none of them changed, the kept taisce and the table untouched"

# --- B: the stick again: the entry is made, and the installed system comes up -----

"$qemu" --keep --reboot --test "install-check: passed" --timeout 240 --usb-storage "$stickA" --nvme "$nvme" --disk "$dataA" \
  "$arch" "$work/empty-esp" "$work/qemu" "$edk2" > "$work/b.raw" 2>&1 \
  || { log b | tail -40; fail "B: the installed system didn't come up from the stick's reset"; }
need b "boot entry: Boot"
need b "$(printf ' added, last')"
need b "boot entry: BootNext Boot"
need b "boot entry: resetting"
need b "install-check: the installed system is up"
need b "install-check: fs: device /dev/sdN0/taisce"
said b "install: " && fail "B: the installer ran again: the stick's kernel was started"
vectra=$(log b | sed -n 's/^boot entry: Boot\([0-9A-F]*\) added, last$/\1/p' | head -1)
[[ -n $vectra ]] || fail "B: no entry added last"
# The request is gone from the stick, as the loader said.
"$vx" fat "$stickA@esp" ls croi | grep -q bootentry && fail "B: the request is still on the stick"
need b "boot entry: request removed"
# Placed last: the order is the one before (the firmware may have added entries of its own after those), then the entry.
orderB=$(order b)
case "$orderB " in "$(<"$work/order-before") "*) ;; *) fail "B: BootOrder is '$orderB', which doesn't begin with '$(<"$work/order-before")'" ;; esac
[[ ${orderB##* } == "$vectra" ]] || fail "B: BootOrder is '$orderB': $vectra isn't last"
# The loader reset before it read its kernel: the line order shows it.
log b | awk '/boot entry: resetting/{r=NR} /install-check: the installed system is up/{u=NR} END{exit !(r && u && r < u)}' \
  || fail "B: the installed system's line came before the loader's reset"
echo "boot-install: B: the loader made Boot$vectra last, BootNext, a reset, and the installed system with fs on taisce"

# --- E: the firmware's entries after the install (the stick still in, so the firmware's own are as they were) ----

"$vx" fat "$stickA@esp" put "$work/list.txt" croi/bootentry
"$qemu" --keep --test "boot entry: request removed" --timeout 120 --usb-storage "$stickA" --nvme "$nvme" --disk "$dataA" \
  "$arch" "$work/empty-esp" "$work/qemu" "$edk2" > "$work/e.raw" 2>&1 \
  || { log e | tail -30; fail "E: the stick didn't list the entries"; }
log e | grep -a '^boot entry: Boot[0-9A-F]* ' | sed 's/^boot entry: //' | sort > "$work/entries-after"
# Every entry that was there is there, the same.
missing=$(comm -23 "$work/entries-before" "$work/entries-after")
[[ -z $missing ]] || { echo "$missing"; fail "E: an entry that was there changed or is gone"; }
grep -qxF "Boot$vectra active \"VectraOS\" \\EFI\\vectra\\BOOTAA64.EFI" "$work/entries-after" \
  || { cat "$work/entries-after"; fail "E: no active VectraOS entry for \\EFI\\vectra\\BOOTAA64.EFI"; }
# Each of the others is before it in BootOrder.
after=$(order e)
tail=${after#"$(<"$work/order-before")"}
[[ ${after%"$tail"} == "$(<"$work/order-before")" && ${tail# } == *"$vectra"* ]] || fail "E: BootOrder is '$after': ours isn't after the entries of before"
echo "boot-install: E: the firmware's entries kept: $(<"$work/order-before"), then $vectra"
# --- G: a target no partition has: reported, the request kept, nothing made -------------------------

printf 'place=first\ntarget=00000000-1111-2222-3333-444444444444:\\EFI\\vectra\\BOOTAA64.EFI\nnext\n' > "$work/nowhere.txt"
"$vx" fat "$stickA@esp" put "$work/nowhere.txt" croi/bootentry
"$qemu" --keep --test "boot entry: request kept" --timeout 120 --usb-storage "$stickA" --nvme "$nvme" --disk "$dataA" \
  "$arch" "$work/empty-esp" "$work/qemu" "$edk2" > "$work/g.raw" 2>&1 \
  || { log g | tail -30; fail "G: the loader didn't keep a request it couldn't act on"; }
need g "boot entry: no partition with the target's GUID"
log g | grep -aE "boot entry: Boot[0-9A-F]+ (added|reused)" > /dev/null && fail "G: an entry was made for a target that isn't there"
said g "boot entry: resetting" && fail "G: the loader reset with no entry to start"
echo "boot-install: G: a target no partition has: reported, the request kept, no entry made, no reset"

# --- F: the same request again, first: the entry is reused and moves ---------------------------------

# The firmware tries its own entries (PXE, HTTP, its shell) before one that is last: the disk alone
# starts the installed system only when the entry is ahead of them.
printf 'place=first\ntarget=%s:\\EFI\\vectra\\BOOTAA64.EFI\n' "$espguid" > "$work/first.txt"
"$vx" fat "$stickA@esp" put "$work/first.txt" croi/bootentry
"$qemu" --keep --test "boot entry: request removed" --timeout 120 --usb-storage "$stickA" --nvme "$nvme" --disk "$dataA" \
  "$arch" "$work/empty-esp" "$work/qemu" "$edk2" > "$work/f.raw" 2>&1 \
  || { log f | tail -30; fail "F: the stick didn't make the request"; }
need f "boot entry: Boot$vectra reused, first"
[[ $(order f | cut -d' ' -f1) == "$vectra" ]] || fail "F: BootOrder is '$(order f)': $vectra isn't first"
vendors=$(order f | cut -d' ' -f2-)
[[ ${vendors%% *} == "$(cut -d' ' -f1 < "$work/order-before")" ]] || fail "F: the others' order changed: '$vendors'"
echo "boot-install: F: the entry reused and moved first, the others behind it as they were"

# --- C: the disk alone (last: the firmware may drop the stick's entries) ---------------------------

"$qemu" --keep --test "install-check: passed" --timeout 240 --nvme "$nvme" --disk "$dataA" \
  "$arch" "$work/empty-esp" "$work/qemu" "$edk2" > "$work/c.raw" 2>&1 \
  || { log c | tail -40; fail "C: the disk alone didn't boot the installed system"; }
need c "install-check: the volume held the file written at the last boot"
need c "install-check: fs: device /dev/sdN0/taisce"
said c "install: " && fail "C: the installer ran"
said c "boot entry: " && fail "C: the loader acted on a request"
echo "boot-install: C: the disk alone started the installed system from its own entry; its volume kept the file"

# --- H: the installed system updates itself (update(8), vx-update(1)) -------------------------------

here=$(cd "$(dirname "$0")" && pwd)
dd if="$nvme" bs=512 count=34 status=none > "$work/table-h.before"
mkdir -p "$work/update"
"$qemu" --keep --test "cpu: listening on" --forward "$port:17019" --timeout 300 --nvme "$nvme" --disk "$dataA" \
  --then "$here/boot-install-update.sh $vx $port $work/update $payload2 $payload2_cmdline $stick_esp/croi/kernel.elf $stick_esp/EFI/BOOT/BOOTAA64.EFI" \
  "$arch" "$work/empty-esp" "$work/qemu" "$edk2" > "$work/h.raw" 2>&1 \
  || { log h | tail -30; cat "$work"/update/*.out 2>/dev/null | tail -30; fail "H: the update from a cpu session didn't pass"; }
grep -aE "^boot-install: update: " "$work/h.raw" || true
# The ESP now holds the second build, and nothing else of ours; the other system's files, partition and table are as they were.
check_installed "$nvme" vectraos-esp "H" "$payload2" "$payload2_cmdline"
cmp -s "$payload" "$payload2" && fail "H: the two builds' bootfs are the same: nothing was updated"
"$vx" fat "$nvme@vectraos-esp" ls croi | grep -q '\.new\|\.old' && fail "H: the update left a .new or .old on the ESP"
"$vx" fat "$nvme@vectraos-esp" ls EFI/vectra | grep -q '\.new\|\.old' && fail "H: the update left a .new or .old in EFI/vectra"
check_other "$nvme" esp "H" 64 before
dd if="$nvme" bs=512 count=34 status=none | cmp -s - "$work/table-h.before" || fail "H: the update changed the partition table"
echo "boot-install: H: vx update from a cpu session put the second build on the installed ESP: its files are the build's, the other system's are unchanged"

# --- I: the disk alone, the second build ----------------------------------------------------------------

"$qemu" --keep --test "cpu: listening on" --forward "$port:17019" --timeout 300 --nvme "$nvme" --disk "$dataA" \
  --then "$here/boot-install-update.sh --after $vx $port $work/update" \
  "$arch" "$work/empty-esp" "$work/qemu" "$edk2" > "$work/i.raw" 2>&1 \
  || { log i | tail -30; fail "I: the disk alone didn't start the second build"; }
grep -aE "^boot-install: update: " "$work/i.raw" || true
echo "boot-install: I: the disk alone started the second build, from the files the update wrote"

echo "boot-install: ok"
