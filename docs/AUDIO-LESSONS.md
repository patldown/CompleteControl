# Audio lessons learned

What working on Routing's effects taught (December 2026, PRs #13–#18). Read this before
changing anything in the audio engine or an effect kernel.

## The engine

- **Bypass:** don't use `AVAudioUnitEffect.bypass` on the app's own AUs. For a custom
  `AUAudioUnit` the engine's bypass can send silence and mute the whole channel. Each
  in-house AU (maker 'MSLS') keeps an `AUBypassFlag` and passes its input through itself.
  `AudioRoutingEngine.setBypass(_:on:)` sets only that flag. Apple's EQ and third-party
  plugins keep the engine bypass.
- **Restarts:** adding or changing an effect restarts the engine, and `start()` awaits
  AUv3 plugins as they load. Two restarts could overlap and leave an old engine running
  unseen. `start()` now runs one at a time (`startTask`, `restartRequested`); `stop()` bumps
  `generation` so a build that was overtaken drops its engine. Keep it that way.
- **Failures must show:** `engine.lastError` is shown on Routing with Try Again. A failed
  start should never just go quiet.
- **Background:** `UIBackgroundModes` needs `audio`, or the lock screen stops routing.
- **Output:** with an interface plugged in, don't ask for `.defaultToSpeaker` or Bluetooth;
  route to the interface (`AudioRoutingStore.sessionOptions`, `routeToInterface()`).
- **Open outputs:** the output picker lists every output the interface has
  (`maximumOutputNumberOfChannels`), but an engine only has the ones iOS had open when it
  was made. A channel sent past them is never pulled: silent, Out meter flat. Every effect
  change restarts the engine, so don't set the session category when it's unchanged, wait
  for the extra outputs before making the engine, and warn on the strip
  (`outputIsOpen`) when a route still lands past them.
- **Test failure messages:** CI logs only name failed tests; `scripts/test.sh` prints each
  unit test's failure message from the result bundle after a failed run.

## Effects

- **Rates per block:** smoothing coefficients must use the real block length
  (`exp(-frameCount / (sampleRate * time))`), not a fixed one. Level Rider once moved about
  128 times too slowly at large buffers.
- **Dry/wet blends must line up:** a dry voice blended against a delayed wet one partly
  cancels (comb filtering), which is heard as quieter, not as phasing. Pitch Guide's Wet
  Mix reads the dry at the grain latency (formant mode) or one period (tape mode).
- **Gates and riders after a loud line:** a threshold that follows the playing level stays
  high after a loud phrase and can mute a soft one. Smart Gate caps its threshold where a
  line 6–18 dB softer would put it, never below floor + 4 dB.
- **No song key:** Pitch Guide following the song key with no song loaded is chromatic
  (Patrick's choice: "Safer key is chromatic C"), so a voice is never pulled into a key the
  song isn't in. Key & Tempo on Routing sets a key or BPM by hand until the next song loads.
- **Note hysteresis:** on the note centre (not Locked), 5 cents. 20 cents held a new note
  sung 25–40 cents flat on the old note and pulled it the wrong way.
- **Pitch Guide latency:** grains are worked out sample by sample as they play, so the
  voice is held back under about one pitch cycle. Laying a grain down whole when it starts
  costs about two cycles more. The per-channel latency on each strip includes it.
- **Saved sounds:** a fix that changes how a saved preset sounds (Warmth Tube's level, the
  Reverb/Delay mix law) needs Patrick's say-so first. Those two were left alone for that
  reason.

## Testing

- **Measure, don't reason:** check level, pitch and latency by running the kernel (or an
  offline `AVAudioEngine`, as `BypassPassThroughTests` does) and measuring the output.
  Several "it can't drop the level" arguments were wrong until measured.
- **Release builds:** Xcode's Run is Debug (`-Onone`) by default. Stacked effects can
  overload the audio thread in Debug and go silent; try Release (Edit Scheme > Run >
  Build Configuration) before calling something broken on the device.
- **CI UI tests flake on launch:** `testLaunchesToSetListsThenOpensPerform` and
  `testBandSettingsListBuiltInRoles` have failed on simulator launch with no related change
  (the latter on main too). Unit tests are the signal for DSP and engine work; check main
  before blaming a PR.
- **No Swift in the cloud container:** port a kernel to C or Python to try an idea, then
  rely on CI to build and run the Swift tests.

## Working with Patrick

- Ask before merging, and before any change that alters saved sounds. Draft pull requests
  for anything risky close to a show, so he can try it first.
- He reads on his phone: short replies, the answer first, one question at a time.
