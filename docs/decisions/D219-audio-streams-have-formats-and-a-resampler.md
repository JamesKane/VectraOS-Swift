# D219. An audio stream has a format of its own, said by lines on the `new` file, and the graph resamples it to the device's rate (2026-12-09, accepted by the owner, V6h; D179's graph)

D179 fixed the graph's samples as 32-bit floats and converted "at the edges"
(audio.md §5.2), but the first push streams (D179, D180) were all one
format: 9front's 16-bit stereo "at the device's rate". A program with
48,000 a second, mono, 24-bit or float samples had to convert for itself,
and on a device that runs at 48,000 (the Sky1's HD Audio) a plain `cat` of
9front's own 44,100 played fast.

## The decision

**A stream's format is its own.** A stream is a rate (4,000 to 192,000
frames a second), 1 to 8 channels and a sample format (`u8`, `s16`, `s24`,
`s32` or `f32`, little-endian, 8-bit unsigned as 9front's are). The graph
converts at its edge: samples to floats, one channel to both sides, more
than two to their first two, then the rate.

**The default is 9front's, truly:** 16-bit stereo at 44,100 a second, not
"the device's rate". `audio` is that stream. On a device at 44,100 nothing
changes; at 48,000 it is now resampled and plays at its pitch.

**A client says another format on `new`**, one file, no per-client trees
and no second file for each stream. A channel opened at `new` is first a
control channel: it writes lines of text, 9front's audioctl words
(`speed N`, `chans N`, `bits N` of 8, 16, 24 or 32, `float`, `int`), and
then the line `data`, which makes the stream; every byte after it on the
channel, in the same write or later, is audio in that format. A line the
service doesn't take fails the write. In rc,
`{ echo speed 48000; echo chans 1; echo data; cat x } >/svc/audio/new` plays a
file. The stream's format is in `status`.

**The resampler is a windowed sinc**: 24 zero crossings to a side at the
lower rate's scale (more tapped as the ratio grows, 192 at most), a Kaiser
window of beta 9.5, a cutoff at 96% of the lower Nyquist, 256 phases of
the filter with the two neighbouring phases interpolated, unity gain at DC
in every phase. The output point is an exact fraction of the output rate,
so it doesn't drift. A stream at the device's rate skips it, and its
frames are bit for bit what they were. It runs on the mixing thread, in
the quantum's work; the table is made when the stream's first quantum is
mixed, from series (no libm, tier 0).

**A late stream is still its own underrun,** and a closed one plays out:
zeros after its last frame let the filter finish, the tail a few frames
long.

## Not in this decision

Usages, volume and mute per stream, links, pull streams, capture, and the
adaptive resampler between two devices' clocks (audio.md §5.3, §5.5): the
fixed-ratio resampler here is what they would use.

## Not chosen

Per-client trees with a `ctl` of the client's own (audio.md §5.6): they
need the service to serve each client a tree (launch-clients(5)), and
every consumer's namespace to bind it, for what one file does. They stay
possible beside this. A `streams/N/{ctl,data}` pair after Plan 9's
`/net` clone files: two files and the lifetime of a directory for each
stream. Format by the data's first bytes (a header): not 9front's, and it
would make a binary stream sometimes text.

## Checks

Host tests (`services/audio/tests/FormatTests.swift`): the control lines,
every sample format and channel count, a tone's level, pitch and flatness
across six rate pairs, alias rejection, the same output however the quanta
are cut, the played-out tail, mixed streams of different rates and a
late stream; boot-audio-service and boot-audio-service-hda play a 48,000
stream through `new`.
