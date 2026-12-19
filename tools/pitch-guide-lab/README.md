# Pitch Guide lab

A C copy of `PitchGuideKernel` (from `Midi Set List/DSPPitchGuide.swift`, before the
December 2026 transparency fixes) for measuring artifacts offline on synthetic voices. It
isn't part of the app. Each candidate fix is a bit in the `Fix` flags, so its effect can be
measured against the original code. With all flags off it behaves like the original kernel.

Build and run (any Mac or Linux with clang or gcc):

```sh
cc -O2 -o scenarios scenarios.c kernel.c -lm
./scenarios 0    1      # original code, scenario 1 (vibrato), every preset
./scenarios 17957 1     # with the fixes in PR #12 (see below)
./scenarios 17957 1 0 4 save && cc -O2 -o snr snr.c -lm && ./snr in_s1.raw out_s1_p4_f17957_o0.raw
```

Arguments: fix bits, scenario (0–7, or -1 for all), oracle pitch (1 = use the true pitch
instead of the detector), preset (0–4, or -1 for all), and anything as a fifth argument to
save raw 48 kHz mono float files.

Fix bits: 1 note hysteresis, 2 soft deadband, 4 dropout hold, 8 same pitch for correction
and period, 16 pitch smoothing, 32 snap ratio to 1, 64 grain alignment (WSOLA search),
128 longer YIN window, 256 per-sample ratio, 512 fractional grain centre, 1024 cut lattice
stepped by the output hop's period, whole-sample delay at ratio 1, and a held lattice with
0.6 period of slack, 16384 note-centre tuning when Flex isn't Locked. 2048 / 4096 / 8192
force a fixed +30 / +100 / −100 cent shift to test the shifter alone.

In PR #12: 1 + 4 + 32 + 512 + 1024 + 16384 = 17957. `centercheck.c` checks the note-centre
tuning the way `PitchGuideTransparencyTests` does.

Columns: `det` detector error (cents RMS) and outliers, `rel` correction releases, `tog`
engage/disengage toggles, `nch` target-note changes, `corrFast` correction curve energy
above 12 Hz (cents RMS), `dev`/`fast` output pitch versus input pitch (all / above 12 Hz),
`aper` YIN aperiodicity of input and output (higher = rougher), `vib` vibrato depth kept,
`off` the note centre's offset from the target note (cents), in and out. `snr` prints how closely the
output matches the input at the best delay, per 40 ms stretch.
