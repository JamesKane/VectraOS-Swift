#!/bin/bash
# The trusted prompt: the arm64 desktop image's first screen at 1920x1080, where chords asks for its shortcuts.
# qemu-frames.sh runs this once the desktop's launcher has started, with the HIG audit's helpers.
. "$(dirname "$0")/../../../design/hig-audit/capture/lib.sh"
sleep 20
shot prompt
