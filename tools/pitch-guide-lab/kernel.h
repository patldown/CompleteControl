// Faithful C port of PitchGuideKernel (DSPPitchGuide.swift) for offline measurement.
// Flags in `Fix` let us try candidate improvements; all-zero = current app behaviour.
#pragma once
typedef struct {
  float retuneMs, tolerance, amount, humanize, pickiness, gateDB, minHz, maxHz;
  int autoFormants; float transpose, formant; int onlySinging; float duckDB, wet;
} Params;
typedef struct {
  int noteHyst;      // cents of hysteresis on note boundaries (0 = off)
  int softDeadband;  // continuous transfer: correct (|e|-tol) instead of e, no on/off jump
  int dropHoldHops;  // hold correction across this many unvoiced hops before releasing
  int samePitch;     // compute correction from the same smoothed period PSOLA uses
  int pitchSmooth;   // smooth detected pitch for correction (0=off, else ms)
  int snapUnity;     // snap ratio to exactly 1 when correction is ~0
  int alignGrains;   // refine each grain's cut position by cross-correlation (WSOLA)
  int longWindow;    // YIN window 2x max period instead of 1x
  int perSampleRatio;// update ratio every sample instead of every 16
  float forceCents;  // shifter-only test: fixed correction, detection still drives the period
  int forceOn;
  int fracMark;      // keep the grain's fractional output position instead of rounding it away
  int noLatJump;
  int centerPitch;   // decide and correct from the note's centre (vibrato-averaged), when Flex isn't Locked     // keep input-output delay continuous (no lattice re-snap from latency changes)
} Fix;
typedef struct Kernel Kernel;
Kernel* kernel_new(double sr, Params p, Fix f);
void kernel_process(Kernel* k, float* io, int n);
void kernel_free(Kernel* k);
// meters, last values
float kernel_correction(Kernel* k);
float kernel_detected(Kernel* k);
