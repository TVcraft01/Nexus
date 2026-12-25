# Rust core for the PC split stage

## Still unproven

- **No real phone + PC run on TV's hardware yet.** The Rust core is tested on
  Linux with the real Llama 3.2 1B model through the test harness, but it has
  not run on TV's phone and PC over UDP 51823.
- **The 15% number is from a 2 vCPU cloud host.** It is not a measurement on
  TV's PC or phone. Re-measure on TV's hardware before relying on it.
- The release APK/Linux build, install on `dev.nexus.nexus`, and the real
  before/after speed comparison are still pending.

See `docs/nexus-model-split.md` "Step 3" for the design, engine selection and
test evidence.
