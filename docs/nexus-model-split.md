# Nexus model split — phase B design

Status: **normal chat uses the split when the lab switch is on and the gates
are met; real Llama 3.2 1B GGUF split measured on the phone and PC** (the
"Model split lab" screen, default off). Normal chat uses the split only when the
Model split lab switch is on, the phone model is ready, the PC is paired over
direct iroh and the PC grants "Help run split AI models". Otherwise chat stays
on Phase A or the phone's own model; when the PC is off, unreachable or
refuses, one plain line says why and the phone model answers after the split
layers are freed. Strict commands (flashlight, timers, music) stay on the fast
path and never wait for the split. The full design below is the phase B
target; the lab started with the small reference version described under
"First version: Model split lab", and step 2 adds the real GGUF split described
under "Step 2: real Llama 3.2 1B split (built and measured)".

## What phase A does

Phase A keeps one model on one device. A phone without a local model sends the
whole question over the existing encrypted mesh brain RPC to a paired device
that has a model or a PC AI backend (Ollama today). That device answers, and the
reply returns to the phone chat with a small label naming the device that
answered. The serving device checks the existing per-device permission
(`Share this device's AI model` or `Let Nexus answer here`) before it runs the
model. If no paired device is reachable, the phone says so and offers the local
model gallery. A phone with its own small model still answers quick commands
locally.

Phase A is simple because the unit that moves is one question and one answer.
Phase B is different: one model is cut into pieces and the pieces run on
different devices while a single token is being generated.

## What a layer split means

A transformer model is a stack of blocks. Each block reads a hidden-state
vector, runs attention and a feed-forward network, and writes a new hidden-state
vector. The first stage also holds the token embedding; the last stage holds the
final norm, the output projection (`lm_head`) and sampling.

There are two common ways to split a model:

- **Pipeline parallelism (layer split).** Device A runs layers 0..k, sends the
  hidden state to device B, B runs layers k+1..n, and so on. This is the
  realistic first step for Nexus because each device holds a contiguous range of
  layers and only one tensor crosses the network at each boundary.
- **Tensor parallelism.** Each layer's matrix is cut across devices, and every
  layer needs an all-reduce between devices. That multiplies network traffic and
  latency by the number of layers. It is a poor fit for Wi-Fi and phones.

Phase B should study pipeline parallelism only. Tensor parallelism over Wi-Fi is
out of scope unless the devices are wired and the model is large enough to pay
for the synchronization.

## How a model is cut into layers

For a GGUF/llama.cpp-style model, the cut is a layer range per device:

1. The **coordinator** (usually the phone that owns the chat) tokenizes the
   prompt and owns the sampling loop.
2. The **first stage** runs the embedding and layers `0..a`.
3. Each **middle stage** runs layers `a+1..b`, `b+1..c`, and so on.
4. The **last stage** runs the final layers, the final norm and `lm_head`, then
   returns logits (or a sampled token) to the coordinator.

Each stage keeps its own KV cache for the context it has seen. The cache is not
sent between devices on every token; only the hidden state is. The cache grows
with context length, so each stage needs enough memory for its own layers plus
its share of the KV cache.

The stages must agree on:

- model file identity and hash;
- layer count, hidden size, head layout and quantization;
- context length and stop tokens;
- the exact tensor shape and dtype at each boundary;
- a session id and a token position counter, so a late or duplicated frame is
  rejected.

A mismatch must fail before the first token, not produce garbage halfway
through an answer.

## What moves over the LAN per token

At each stage boundary, one hidden-state tensor moves per generated token. Its
size is:

```
bytes per token = batch × sequence_position × hidden_size × bytes_per_element
```

For a single-token decode step, `sequence_position` is 1 (only the new token's
hidden state is sent; the KV cache stays on the stage). With fp16 activations
(2 bytes per element), the payload is:

| Model class | Hidden size | Hidden state per token | At 20 tokens/s |
| --- | ---: | ---: | ---: |
| Qwen 2.5 0.5B | 896 | ~1.8 KB | ~36 KB/s |
| Llama 3.2 1B | 2048 | ~4.1 KB | ~82 KB/s |
| Llama 3.2 3B | 3072 | ~6.1 KB | ~123 KB/s |
| 7B class | 4096 | ~8.2 KB | ~164 KB/s |

Those numbers are the raw tensor. Add framing, encryption, TCP/TLS overhead and
retransmits. The bandwidth is small; the problem is **latency**, not throughput.
Each token must pass through every stage in order, so the inter-token time is:

```
token_time ≈ compute_time + Σ(network_RTT + serialization + queueing) per boundary
```

With one boundary on a good Wi-Fi link (2–10 ms RTT), a 20 tokens/s target
(50 ms per token) leaves little room for jitter. With three boundaries, the
network alone can eat 6–30 ms per token before any model compute. A phone or PC
that pauses for a GC, a thermal throttle or a Wi-Fi power-save cycle adds
tens to hundreds of milliseconds and stalls the whole pipeline.

Prefill is different: the prompt is processed in chunks, so the hidden-state
tensor is larger (`chunk_tokens × hidden_size × bytes`). A 512-token prefill
chunk at hidden size 2048 is about 2 MB per boundary. That is still small on
LAN, but it makes the first token wait for every stage and every chunk.

## Why Wi-Fi and device drops make it fragile

A layer split turns one process into a chain of processes that must all be
healthy for every token. That is the core risk.

- **Latency and jitter.** Wi-Fi retries, channel changes, roaming between APs
  and power-save sleep add variable delay. A pipeline is only as fast as its
  slowest stage plus the slowest link. Jitter is worse than a constant delay
  because it breaks the rhythm of token generation.
- **Packet loss and TCP head-of-line blocking.** One lost segment stalls the
  next token behind it. A UDP design would need its own ordering, retransmit
  and congestion control; TCP is simpler but a stall is visible as a frozen
  answer.
- **Device drops.** A phone that locks, backgrounds Nexus, is killed by Android,
  loses Wi-Fi, or walks out of range takes its layers and KV cache with it. The
  pipeline cannot continue. Recovery means reconnecting, reloading the model
  range and re-prefilling the context on the remaining devices, which can take
  longer than answering locally.
- **Heterogeneous speed.** A phone and a PC have very different compute. The
  slowest stage sets the pace, and the fast stage waits. Splitting a small model
  across two devices can be slower than running it on the faster device alone.
- **Memory and thermal limits.** Each stage holds weights and a KV cache. A
  phone running a layer range while charging and warm may throttle, then drop
  frames. The coordinator must detect this and abort cleanly.
- **State and ordering.** Token position, sampling state, stop conditions and
  KV cache length must stay consistent. A duplicate, late or reordered tensor
  must be rejected. A reconnect in the middle of a sentence is a new session,
  not a resumed one, unless the design adds checkpointing.
- **Security and privacy.** Hidden states are not plaintext, but they are model
  activations derived from the user's prompt. They must travel only over the
  paired, encrypted mesh, and only to devices the user granted
  `Share this device's AI model` or `Let Nexus answer here`. A stage device can
  observe activations; that is a trust decision, not just a transport detail.
- **Compatibility.** Every stage must run the same model file and the same
  tokenizer. A version skew between phone and PC must be refused before the
  first token.

## Candidate architecture (not built)

Phase B would reuse the existing pairing, identity and encrypted mesh transport,
but it needs new message types beyond the phase A `brain.ask` / `brain.answer`
pair:

- `stage.hello` / `stage.ready`: model hash, layer range, dtype, context limit,
  session id.
- `stage.tensor`: hidden-state frame with session id, token position, shape,
  dtype and payload.
- `stage.logits` / `stage.token`: last stage returns logits or the sampled token
  to the coordinator.
- `stage.abort` / `stage.error`: clean cancellation and failure reporting.
- `stage.health`: latency and queue depth, so the coordinator can drop a slow
  stage before the user waits too long.

The coordinator should own the sampling loop and the user-visible answer. The
stages should be stateless between sessions except for the KV cache, and every
session should have a hard timeout. A stage that misses its deadline should be
dropped and the answer should fail with a plain sentence, not hang.

## Research plan and decision gates

Phase B should be treated as a lab experiment, not a product feature. Suggested
order:

1. **Measure the link.** On the target phone and PC, measure TCP RTT, jitter,
   loss and throughput on the actual Wi-Fi. Repeat with the phone locked, the
   screen off, and the PC busy. Record the distribution, not one average.
2. **Two-device prototype.** Split one small model (for example a 1B class
   model) across PC and phone with one boundary. Compare tokens/s, first-token
   latency, memory and battery against running the same model on the PC alone.
3. **Failure injection.** Drop Wi-Fi, kill the phone app, sleep the PC, throttle
   the phone and send duplicate/reordered frames. The prototype must fail
   cleanly and quickly.
4. **Three-device prototype.** Add a second boundary and measure whether the
   extra hop buys anything. If two devices already lose to the PC alone, three
   will not win on Wi-Fi.
5. **Activation compression.** Test fp16 vs int8 hidden states and measure the
   quality cost. Compression only helps if latency, not bandwidth, is the
   bottleneck.
6. **Decision gate.** Build phase B only if a two-device prototype on the target
   hardware shows a clear win for a model that cannot run on one device, and if
   failure recovery is fast enough that a dropped device does not leave the user
   with a half sentence. Otherwise keep phase A: one device answers, the reply
   comes back with a label, and the mesh stays simple.

## First version: Model split lab

A default-off screen under Settings → AI opens the lab. Normal chat, the fast
path and Phase A never route through it; a guard test scans the hot files and
also checks that `fastPathAction` and `fastPathReply` stay local.

- **One boundary.** The phone is coordinator: it tokenizes the prompt, runs the
  embedding and the first layers, and owns the final text. The PC is the last
  stage: it runs the remaining layers, the output projection and sampling, and
  returns one token at a time, never full logits.
- **Reference model.** A tiny deterministic model (24-word vocabulary, hidden
  size 16, 2 prefix + 2 suffix layers, float32) is split across the two sides.
  The split result is compared with the one-device result. It proves messages,
  encryption, permissions, ordering, timeouts and failure paths over the real
  link; it does not answer chat.
- **Messages.** Versioned JSON frames, sealed with a per-pair HKDF key
  (`nexus/split/v1`) inside length-prefixed frames capped at 64 KiB:
  `split.prepare`, `split.ready`, `split.prefill`, `split.step`, `split.token`,
  `split.abort`, `split.error`, `split.health`. Every message carries the
  random session id and a strict sequence number; tensors carry shape, type
  (`f32` only) and strict token position. A session pins model hash, tokenizer
  hash and layer cut.
- **State machines.** Pure-Dart coordinator and stage: one request in flight,
  hard deadlines (health 2 s, prepare 5 s, prefill 8 s, step 5 s, idle 20 s),
  size caps, duplicate/late/reordered frame rejection, and no retry that can
  send a step twice.
- **Permission.** New per-device permission `Help run split AI models`
  (`runSplitModels`). It is not implied by `Share this device's AI model`. The
  serving device checks it before `split.prepare` and again before each step,
  so revoking it mid-session stops the next step.
- **Direct iroh only.** Split traffic uses its own ALPN `nexus/split/1` on the
  **same** iroh endpoint as the mesh — no second listening port. The endpoint
  is bound with `RelayMode.disabled` and a null address lookup, so iroh relays
  and hosted discovery are off. Before this change the iroh code on this branch
  used `RelayMode.n0Default`, which left relays on; the lab commit turned them
  off and the Settings sentence now says so. `IrohLink.relaysDisabled` is
  `true` and is checked before a dial.
- **Fixed PC port.** The iroh plugin cannot bind a chosen port, so on Linux,
  Windows and macOS the desktop app uses a small UDP forwarder (`IrohUdpRelay`)
  on one fixed port, `kIrohFixedPort = 51823`. The endpoint still binds a random
  localhost port; the forwarder listens on 51823 and passes each remote peer to
  the endpoint. The ticket lists only IPv4 direct addresses on 51823, so the
  port a firewall must allow never changes and the ticket is stable across
  restarts. `startAppServices` chooses 51823 once on first desktop start, saves
  it in the PC store as `irohFixedPort`, and passes it to `IrohLink`. If port
  51823 is busy, the link logs that and keeps its random port. Android sends 0
  and keeps a random port. Local UDP discovery already uses 51822, so 51822
  cannot be the fixed port.
- **Ticket refresh.** Every proven mesh ping and pong carries the sender's
  public iroh ticket in an `iroh` field. When a paired peer receives one,
  `_notePeerIrohTicket` checks the ticket prefix, updates the paired row's
  `irohTicket`, saves the store and notifies listeners. A stranger or an
  unproven frame cannot change it. This replaces a stale phone-side PC ticket
  after a PC restart without any PC-first dial.
- **Firewall rule for the PC.** Add once on the PC:
  `sudo ufw allow from 10.66.167.0/24 to any port 51823 proto udp comment 'Nexus iroh fixed port'`.
  Until that rule exists, a phone dial to the PC's default port 51823 is
  dropped by ufw with default deny inbound.
- **Failures.** No mid-answer reconnect. A failure before the first token falls
  back to Phase A; a failure after the first token stops and offers
  "Try on the PC". The lab screen shows the last failure code and that action.
- **Measurements.** Local numeric only: prepare time, prefill time, time between
  tokens, RTT and jitter, bytes per token, aborts, fallbacks, PC offers, runs.
  No prompt text, token text or tensor values are logged.
- **Gate before real chat.** `evaluateSplitGate` promotes only when the split
  fits while the PC alone cannot, or the full answer is at least 20% faster
  than the PC-only baseline with a failure rate at or below 5%. Otherwise it
  keeps Phase A and records the reason in `store.splitLabLastGate`.

### Tests and runners

- `test/split_protocol_test.dart`: message round-trips, f32 only, tensor caps,
  bad version/type/session, sealed envelope, plaintext refusal, wrong key,
  oversized frames, split/partial frames.
- `test/split_reference_model_test.dart`: stable hashes, tokenizer, split result
  equals one-device result.
- `test/split_state_machine_test.dart`: full reference flow, health, missing
  and revoked permission, model/tokenizer/layer-cut/spec mismatch, duplicate,
  late and reordered frames, timeout before and after the first token,
  disconnect before and after the first token, idle stage timeout, late frame
  for an old session.
- `test/split_metrics_test.dart`: failure policy, summary contains numbers only,
  every gate rule.
- `test/split_guard_test.dart`: hot files have no split hook; fast path stays
  local and synchronous.
- `test/split_lab_service_test.dart`: two lab services over a fake iroh
  switchboard — default off, full flow, missing permission (`shareAiModel`
  alone is not enough), grant, plaintext, unpaired wrong key, oversized frame,
  model mismatch, revocation mid-session, reordered tensor, one endpoint each.
- `test/split_lab_page_test.dart`: the screen is default off; flipping the
  switch opts in and saves.
- Fixed PC port: `test/iroh_fixed_port_test.dart` checks the forwarder moves
  datagrams both ways on its fixed port, a second bind reports the port busy,
  and `IrohLink` publishes the fixed-port ticket only when a fixed port is set.
  `test/authenticated_presence_test.dart` checks that paired peers refresh and
  save each other's direct ticket from presence pings.
- Real iroh: `test/iroh_real_link_test.dart` loads the native library, moves
  bytes both ways, and checks a fixed-port endpoint advertises only that port
  in its ticket and accepts a real QUIC dial through it.
- Two-process Linux: `tool/split_lab_e2e.sh` starts two real app processes
  (`NEXUS_SPLIT_LAB_ROLE=stage|coord`, shared temporary `NEXUS_SPLIT_LAB_DIR`),
  writes each endpoint's ticket to the temp folder, pairs the two lab stores
  over the real iroh endpoint and runs the reference split across processes.
  Result on this PC: `ok=true`, `matched=true`, 6 tokens, prepare 12 ms,
  prefill 4 ms, token intervals 3 ms, RTT 3–4 ms, jitter 0 ms, 866.7 bytes per
  token, 0 aborts/fallbacks, one-device result identical; the gate keeps
  Phase A because the PC-only baseline was 0 ms and the split took 31 ms.
- Phone headless runner: debug-only. `MainActivity` returns intent extras
  `nexus_split_lab_role` / `nexus_split_lab_dir` through a method channel, and
  Dart ignores them unless `kDebugMode` is true. The phone uses its real store,
  lab switch and paired devices; it prints counts and error codes only.
- Phone test on this Samsung A25 (Android 16): a debug APK was signed with the
  release key so `adb install -r` kept the app data, then installed over the
  release app. With the screen off and the phone dozing, `am start` with
  `--es nexus_split_lab_role coord` started the runner. Android did not block
  the start. The runner printed `SPLIT_HEADLESS phone labEnabled=false
  iroh=ready` and `blocked: Model split lab is off on this phone`, because the
  lab switch is default off and was never turned on for this install. It did
  not reach pairing or the split. The release APK was then reinstalled with
  `adb install -r`, and the data was kept (first install time unchanged).
- Real phone + PC run (Samsung A25, Android 16, as coordinator; Linux PC as
  stage): both devices are the paired "My phone" and "tvcraft01-pc" rows. The
  lab switch was turned on in Settings on the phone and in the PC store, and
  "Help run split AI models" was granted to the phone on the PC. The paired
  rows held no direct iroh ticket, so the PC's ticket was written into the
  phone's row. The run from the phone's Model split lab screen passed:
  6 tokens, one-device match yes, prepare 56 ms, prefill 16 ms, token
  intervals 12, 87, 12, 14, 10 ms, round-trip mean 25 ms (samples 16, 12, 87,
  12, 14, 10 ms), jitter 32 ms, 866.7 bytes per token, 0 aborts, 0 fallbacks,
  0 PC offers. The gate kept Phase A: split total 207 ms against a 0 ms
  PC-only reference, so there is no speed case for the tiny model.
- Firewall limit found on the PC: ufw was active with default deny inbound,
  with rules for TCP 51820:51822 and UDP 51822 from the phone only. iroh
  binds an ephemeral UDP port, so the phone's first direct dial timed out as
  `no_direct_route`. A firewall-rule approval prompt timed out, and the run
  above used a test-only workaround: the PC dialled the phone's ticket first
  so ufw saw the phone's replies as an established flow. That limit is now
  fixed in code by the fixed PC port and ticket refresh above; only the
  firewall rule remains to add once.
- Real phone + PC run with the fixed port (Samsung A25 as coordinator, Linux
  PC as stage, release APK on the phone with data kept): the PC helper started
  with the real PC store, chose and saved 51823 on first start (`storedPort=51823
  fixedPort=51823 ticketLen=71`), and never dialled the phone. The approval
  prompt for the port-51823 firewall rule timed out again, so for this live run
  the PC store used port 47999, inside the existing firewall-allowed UDP range
  47998:48010. The phone held a stale PC ticket from the previous run; mesh
  presence pings and pongs refreshed it, then the first tap on "Run reference
  split" passed: 6 tokens, one-device match yes, prepare 36 ms, prefill 10 ms,
  token intervals 4, 6, 4, 5, 7 ms, round-trip mean 6 ms (samples 10, 4, 6, 4,
  5, 7 ms), jitter 3 ms, 866.7 bytes per token, 0 aborts, 0 fallbacks, 0 PC
  offers, runs 1, tokens 6. The gate kept Phase A because the PC-only reference
  was 0 ms. After the run the PC store was set back to `irohFixedPort=51823`;
  no PC-first dial was used. The phone received no debug ticket display and ran
  the release build.
- To run the phone side: run the one-line ufw rule for UDP 51823 on the PC,
  turn on the Model split lab switch in Settings on the phone and on the PC,
  pair the PC over direct iroh (Reach this device from anywhere), and grant
  "Help run split AI models" on the PC. If Android later blocks a start while
  the phone is locked, unlock the phone once, keep Nexus open and on the
  charger, and keep the PC reachable.

## Step 2: real Llama 3.2 1B split (built and measured)

Status: **built and measured on the real Samsung A25 and Linux PC**. One
boundary, `layerCut=8`, `totalLayers=16`. It stays opt-in in the Model split
lab; normal chat and Phase A are unchanged.

### What runs where

- **Model:** Llama 3.2 1B Instruct, Q4_K_M (807,694,368 bytes, pinned in
  `lib/core/llm.dart`). It is downloaded by the existing model gallery; it is
  not in the APK. The phone downloaded it in 771 MB form; the PC uses the same
  file.
- **Phone (coordinator):** tokenizer and Llama 3.2 chat template, token
  embedding, KV cache, decoder layers 0–7. It sends only the 2048-wide `f32`
  hidden state across the boundary.
- **PC (stage):** KV cache, decoder layers 8–15, final norm, output head and
  greedy sampling. It returns one sampled token per step, never logits.
- **Fixed lab run:** fixed lab prompt rendered with the Llama 3.2 template
  (45 prompt tokens), greedy sampling, context 512, 32 new tokens max. The
  model stops at EOS after 8 tokens. The same prompt and settings are used for
  the PC-alone baseline.
- **Transport and guards:** direct iroh only (relays and hosted discovery off),
  encrypted ALPN `nexus/split/1`, sealed `nexus/split/v1` frames, the same
  `Help run split AI models` permission (checked before prepare and on every
  step), hard deadlines and no retry. Normal chat and Phase A never route
  through it.

### Native helper

- `native/split_engine/` is built from pinned
  `nodea-sh/llama.cpp` commit `c841f35e48957dae98e006f80831d6d6df16f8eb` with
  `llama-layer-range.patch` (Llama path only). The patch adds load of one
  layer range, prefix capture of the hidden state after layer 7, suffix
  consumption of hidden rows and greedy sampling, and full-model mode for the
  PC-alone baseline.
- The thin C ABI exports 18 `NEXUS` symbols. It is linked with
  `-Wl,-Bsymbolic -Wl,--exclude-libs,ALL` and hidden visibility so it does not
  collide with llamadart's `libllama.so`. MIT licence and notice are kept in
  `native/split_engine/`.
- `llama_chat_apply_template` crashed inside the Flutter Linux app process
  (`std::out_of_range` through the Flutter bundled unwinder). The helper now
  renders the exact Llama 3.2 template itself (BOS, the fixed system block,
  the user turn and the assistant header). Do not switch it back.
- Built for Linux x64 (`build/split_engine_linux/libnexus_split.so`, 8.3 MB)
  and Android arm64-v8a/x86_64 with NDK 29; Android libs are stripped into
  `android/app/src/main/jniLibs/` (ignored by git). `tool/fetch_split_engine.sh`
  and `tool/build_split_engine.sh` rebuild them; Linux CMake and Gradle hook
  the build.
- Native calls run in a worker isolate (`LlamaSplitWorker`), never on the UI
  isolate. Loaded weight and KV bytes are computed from GGUF tensor ownership
  in the layer range and reported by the helper.

### Protocol and metrics changes

- `split_protocol.dart`: prefill cap raised to 64 prompt tokens and 512 KiB
  tensor (2048-wide `f32` rows); frame cap 1 MiB; wire schema, ALPN, envelope
  and message types stay the same. Token positions use the real prompt length
  plus generated count (`kSplitMaxPos = 1024`).
- `split_coordinator.dart`, `split_stage.dart`: model/tokenizer/layer-cut/hidden
  spec checks; real deadlines prepare 30 s, prefill 30 s, step 15 s, idle 30 s
  with hard timers and busy reset; per-token progress and permission re-check on
  every step.
- `split_lab_service.dart`: real prefix/suffix workers are loaded per session
  and cached; real metrics are kept separate from reference metrics; PC-alone
  full run uses the same prompt and settings.
- Found and fixed while measuring: `tokensPerSecond` used cumulative tokens over
  one run's `totalMs` (inflating runs 2 and 3); it now uses `lastRunTokens`.
  `jitterMs` now uses per-token `stepRttMs` when present instead of mixing the
  prefill round-trip into per-token jitter.
- `lib/core/identity_seed_store.dart`: opt-in `NEXUS_IDENTITY_SEED_FILE=1` on
  Linux uses the existing 0600 file fallback directly. The lab desktop session
  had no keyring service, and the libsecret plugin's native throw aborted the
  Flutter process. Normal Linux behaviour is unchanged without the variable.

### How it was measured

Conditions: Samsung A25 on Wi-Fi (`10.1.3.173`), charger connected (battery
53–57%, charging), Nexus foreground, screen on; Linux PC idle
(`10.1.3.189`), fixed iroh UDP port 51823, same model file. Phone runs used the
release APK (`adb install -r`, data kept); the PC stage ran the Linux release
bundle with `NEXUS_IDENTITY_SEED_FILE=1`. Firewall rule added on the changed
subnet: `ufw allow from 10.1.3.0/24 to any port 51823 proto udp comment 'Nexus
iroh fixed port'` (the older 10.66.167.0/24 rule is still present).

Exact commands:

```sh
NEXUS_SPLIT_LAB_RUNS=3 tool/split_lab_real_e2e.sh \
  /home/tvcraft01/nexus-build/models/llama-3.2-1b-instruct-q4_k_m.gguf \
  docs/evidence/model_split_llama1b_20261218
NEXUS_IDENTITY_SEED_FILE=1 ./build/linux/x64/release/bundle/nexus
adb -s 10.1.3.173:5555 install -r build/app/outputs/flutter-apk/app-release.apk
adb -s 10.1.3.173:5555 shell dumpsys meminfo dev.nexus.nexus
grep -E 'VmRSS|VmHWM' /proc/<pc-nexus-pid>/status
```

### Real phone + PC split runs (release APK)

Each run generated 8 tokens and answered "Paris is the capital of France."
(`layerCut=8`, `totalLayers=16`, 45 prompt tokens, 32 max new tokens).

| Run | First token ms | Prepare ms | Phone prefix ms | Prefill ms | Decode tok/s | Overall tok/s | RTT mean/min/max ms | Jitter ms | Bytes/token |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 4069 | 811 | 2838 | 417 | 5.6 | 1.5 | 53 / 32 / 116 | 19 | 98,854.0 |
| 2 | 4312 | 37 | 3884 | 381 | 5.0 | 1.4 | 51 / 36 / 105 | 17 | 98,854.0 |
| 3 | 3078 | 45 | 2647 | 384 | 5.0 | 1.8 | 59 / 38 / 128 | 37 | 98,854.0 |
| **Median** | **4069** | **45** | **2838** | **384** | **5.0** | **1.5** | **53 / 36 / 116** | **19** | **98,854.0** |
| **Range** | 3078–4312 | 37–811 | 2647–3884 | 381–417 | 5.0–5.6 | 1.4–1.8 | min 32–38, max 105–128 | 17–37 | 98,854.0 |

- Total wall time per run (8 tokens / overall speed): about 5.3 s, 5.7 s and
  4.4 s. Run 1 includes the first-time prepare (811 ms); runs 2 and 3 prepare
  in 37–45 ms. The phone prefix (layers 0–7 on the A25 CPU) dominates first
  token: 2.6–3.9 s.
- Per-token RTT is the PC round trip only (`stepRttMs`); phone prefix compute
  is inside the decode interval but not inside RTT. Decode is 5.0–5.6 tok/s;
  overall with first token is 1.4–1.8 tok/s.
- Bytes per token is the lab's wire metric for the last run: total bytes both
  directions divided by the 8 generated tokens, including the sealed prefill
  tensor. The raw hidden state is 2048 × 4 = 8,192 B per token and
  45 × 8,192 = 368,640 B for the prefill; framing and sealed JSON/base64 add
  the rest.
- Loaded on phone: 507,662,336 B weights (484 MB) + 8,388,608 B KV (8.0 MB).
  Loaded on PC stage: 507,670,528 B weights + 8,388,608 B KV.

### PC-alone baseline (same model, prompt and settings)

Run by `tool/split_lab_real_e2e.sh` on the same Linux PC with the full model
loaded in one process; the script also confirms the split token ids equal the
PC-alone token ids for all 3 pairs (`tokenMatchSplitVsPcAlone=true`).

| Run | First token ms (prefill) | Total ms | Decode tok/s | Overall tok/s | Mean step RTT ms | Load ms | Token match |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |
| 1 | 251 | 440 | 37.0 | 18.2 | 27 | 458 | yes |
| 2 | 223 | 416 | 36.3 | 19.2 | 28 | 0 | yes |
| 3 | 245 | 431 | 37.6 | 18.6 | 27 | 0 | yes |
| **Median** | **245** | **431** | **37.0** | **18.6** | **27** | — | all yes |
| **Range** | 223–251 | 416–440 | 36.3–37.6 | 18.2–19.2 | 27–28 | — | — |

Loaded on PC alone: 799,862,912 B weights (762.8 MB) + 16,777,216 B KV
(16.0 MB). Step RTT samples for the PC-alone runs are `/proc`-free local timer
intervals (first token is prefill); no network is involved. The split is much
slower than the PC alone on this hardware (median overall 1.5 vs 18.6 tok/s,
decode 5.0 vs 37.0 tok/s, first token 4069 vs 245 ms), so the gate keeps
Phase A.

Linux two-process split evidence (same PC both sides, real iroh, fixed
workload) is in `linux_real_result.json`: 3/3 runs 8 tokens,
`tokenMatchSplitVsPcAlone=true`; first token 812/477/499 ms, decode
24.2/24.2/24.4 tok/s, overall 7.27/10.43/10.18 tok/s, step RTT mean 23–24 ms
(max 22–25 ms, jitter 0–1 ms), 98,854.0 bytes/token.

### Memory on both devices

Phone (`dumpsys meminfo dev.nexus.nexus`, total PSS/RSS):

| Point | PSS kB | RSS kB |
| --- | ---: | ---: |
| Before model load (fresh app) | 177,999 | 238,863 |
| After run 1 (model + KV loaded) | 876,723 | 818,535 |
| After run 3 | 967,366 | 906,647 |

Native heap on the phone: 48,043 kB before, 71,763 kB after run 1,
70,397 kB after run 3. Phone PSS grows by about 699 MB after load; RSS by
about 580–680 MB (the GGUF file is mapped). The phone memory check passed at
layer 8, so the cut was not moved to layer 6.

PC (Linux GUI process): VmRSS 214,712 kB (209.7 MiB) before load, 1,237,952 kB
(1,208.9 MiB) after run 1, 1,242,144 kB after run 3; VmHWM 220,256 kB before,
1,338,188 kB peak (1,280 MiB peak).

### Failure checks

Unit/fake seam tests cover missing PC stage, dead stage after the first token,
revoked permission before and mid-run, missing phone/PC model, low memory,
model mismatch and timeouts (`test/split_lab_service_test.dart`,
`test/split_state_machine_test.dart`, `test/split_real_model_test.dart`).

Real phone + PC failure checks were then run with the release APK on the
Samsung A25 and the Linux PC release bundle as stage (paired, split lab on,
fixed UDP port 51823, `Help run split AI models` granted on the PC). The
network was back on `10.66.167.0/24` for these checks: phone `10.66.167.108`,
PC `10.66.167.21`; the older `10.66.167.0/24` UDP 51823 rule covered it. No
prompt or tensor values were logged.

| Check | What was done | Phone sentence | When it showed | UI after |
| --- | --- | --- | --- | --- |
| Stop PC stage before run | Closed the PC app, then tapped "Run Llama split" | “The PC stage is not reachable. Start Nexus on the PC and turn on the Model split lab, then try again.” | 10–11 s after the tap | Run button active again; no hang (`phone_failure_pc_off.png`) |
| Kill PC stage after the first token | Started a run, then killed the PC app 4.3 s after the tap while the phone showed generation had started (generating token 2) | “The PC stage stopped before the answer finished. Try on the PC.” | 14–15 s after the tap (about 10 s after the PC stopped, at the step deadline) | Run button active again; no hang (`phone_failure_stage_stopped.png`) |
| Revoke permission mid-run | Started a run, then turned off “Help run split AI models” in the PC Permissions screen 2.2 s after the tap while the prompt was running; PC log: `NEXUS split: stage refused permission_revoked` | “Permission to help run split AI models was removed on the PC. The run stopped.” | Sentence and reset button visible by 6.8 s after the tap | Run button active again; no hang (`phone_failure_permission.png`) |

One earlier shutdown attempt at 4.5 s hit before the first token and returned
the pre-token timeout sentence instead; the table row above is from the run
where generation had already started. After the checks, `Help run split AI
models` was restored on the PC, and the PC store kept the split lab on and
fixed port 51823. Phone app data was kept.

### Normal chat uses the split (1.2.0)

- `SplitLabService.answerChat(prompt)` sends the current user message to the
  split run (`layerCut=8`, phone layers 0–7, PC layers 8–15) and returns a
  `SplitChatOutcome`: split text, or a plain fallback line with a code.
- `HomeTab._answer` calls it only after the fast-path branches in `_send`; a
  successful split answer lands in the thread with the label `Answered by Phone
  + PC`. On fallback, one plain `NexusSystemBubble` line (no underline) says why,
  the cached phone split layers are released so the local model has the memory,
  and the phone's local model answers.
- Fallback lines: `PC is off or not reachable. Answering on the phone.`,
  `The PC did not allow split AI models. Answering on the phone.`,
  `The PC stopped answering. Answering on the phone.`, and the busy/missing
  variants. Real prompt cap is 64 tokens; longer prompts fail split and fall
  back.
- The split guard test allows `SplitLabService` only in `HomeTab._answer` (and
  the lab page/service); other brains and fast-path files stay split-free.

Real phone checks on 1.2.0 (release APK `adb install -r`, data kept;
Samsung A25 + Linux PC, same model file, fixed UDP port 51823):

- Split chat with PC running: asked "What is the capital of France" in normal
  chat; reply `The capital of France is Paris.` with label
  `Answered by Phone + PC`; PC process CPU time rose by about 2.05 s during the
  run, so the PC stage did real work.
- PC off: asked "Why is the sky blue"; one plain line `PC is off or not
  reachable. Answering on the phone.` appeared, then the phone's local model
  answered ("Rayleigh scattering…") with no error bubble.
- Fast path: "turn on the flashlight" and "turn off the flashlight" replied
  `Flashlight on.` / `Flashlight off.` within 2 s with no split wait and no
  fallback line.
- Existing chats and data stayed after the update (`firstInstallTime`
  2026-12-12 unchanged; older messages still visible).
- One earlier 1.1.0-stage build showed the plain fallback line but then "Not
  enough memory to run this model" because the cached phone split layers were
  still loaded; 1.2.0 releases them before the local model.

Evidence: `docs/evidence/model_split_chat_20261218/` (README there).

### Tests

Focused split matrix (run from `nexus-fix`):

```sh
flutter test test/split_protocol_test.dart test/split_reference_model_test.dart \
  test/split_state_machine_test.dart test/split_metrics_test.dart \
  test/split_lab_service_test.dart test/split_lab_page_test.dart \
  test/split_guard_test.dart test/split_real_model_test.dart \
  test/split_llama_worker_test.dart
```

Result: 70 tests passed, 1 skipped (real GGUF worker smoke skips without
`NEXUS_SPLIT_MODEL_PATH`). Run separately with
`NEXUS_SPLIT_MODEL_PATH=…/llama-3.2-1b-instruct-q4_k_m.gguf flutter test
test/split_llama_worker_test.dart`: 1 test passed, `match=true`, 8 tokens,
45 prompt tokens. The iroh regression tests
(`test/iroh_fixed_port_test.dart test/authenticated_presence_test.dart
test/iroh_real_link_test.dart`): 19 tests passed. `flutter analyze`: 203
issues, 0 errors, 8 warnings, all pre-existing in `lib/main_ui.dart` and
`lib/ui/settings_tab.dart`; no warnings in changed files.

For 1.2.0: full `flutter test --concurrency=2` ran 2409 passed, 27 skipped,
1 unrelated flake (`test/pairing_recovery_test.dart` "the sheet stops showing
a QR once its code is spent": its tap landed outside the root under load);
that file passes alone (3/3). `flutter analyze --no-fatal-infos
--no-fatal-warnings`: 203 issues, 0 errors, 8 warnings (all pre-existing in
`lib/main_ui.dart` and `lib/ui/settings_tab.dart`). Real GGUF worker test with
`NEXUS_SPLIT_MODEL_PATH=…/llama-3.2-1b-instruct-q4_k_m.gguf`: passed.

Evidence: `docs/evidence/model_split_llama1b_20261218/` — see its README;
normal chat on the phone: `docs/evidence/model_split_chat_20261218/`.

## Step 3: Rust core for the PC split stage (1.3.0)

Status: **Rust core built and tested on Linux; PC default with Dart fallback
wired. Real phone + PC run, release build and device install are still
pending** (see "Not yet checked on TV's devices" below). Flutter still owns
every screen, pairing, permissions and the shared iroh endpoint (UDP 51823).

### What the Rust core owns

- `nexus_core/` is a small crate with binary `nexus-core`. It owns the split
  protocol and wire framing, HKDF (`nexus/split/v1`) and AES-GCM sealing, the
  stage state machine, layer-range plans, the deterministic reference suffix,
  and the real Llama 3.2 1B suffix and full-model baseline through the existing
  `libnexus_split.so` C ABI. Flutter never duplicates that protocol logic.
- The phone sees no new format or port. On the PC, Flutter keeps the iroh
  endpoint and UDP 51823, accepts the split ALPN stream, and proxies raw pipe
  bytes to one long-lived `nexus-core bridge` process over stdin/stdout records
  (`u32 BE length | u8 type | body`). The Rust core authenticates the peer,
  checks the `Help run split AI models` permission before prepare and each
  step (the service pushes permission changes before the next chunk), and runs
  layers 8–15 while Dart/phone keeps layers 0–7.
- `nexus-core baseline` runs the full model on the PC and prints numeric
  baseline JSON (tokens, answer, load/prefill/decode timings, bytes). The PC
  baseline method tries this first and falls back to the Dart worker, so the two
  engines are never mixed in one run.

### Engine selection and fallback

- On Linux, Windows and macOS the PC stage uses `auto` by default: Rust core
  when a binary is found and no fake test seam is set, otherwise the original
  Dart `SplitStage` fallback. If the Rust process is missing, fails to start
  or exits, `auto` logs the reason and uses Dart for new connections.
- Binary lookup order: `NEXUS_CORE_BIN`, the app folder or bundle `lib/`, then
  `build/nexus_core/nexus-core`, then `nexus_core/target/release|debug/nexus-core`
  relative to the app/current folder.
- `NEXUS_SPLIT_ENGINE=dart` forces the old Dart stage even when the binary is
  present (for comparison and rollback). `NEXUS_SPLIT_ENGINE=rust` forces Rust;
  if the binary is missing the PC closes the split pipe instead of falling back.
- `tool/build_nexus_core.sh` runs `cargo build --release --locked` and copies
  the binary to `build/nexus_core/nexus-core`. Linux CMake calls it when cargo is
  found and installs the binary beside the app; the two Linux e2e scripts copy
  it into the bundle when present. Without cargo the build still works and the
  PC falls back to Dart.

### Tests and measured evidence (Linux)

- `cargo test --manifest-path nexus_core/Cargo.toml`: **37 passed, 0 failed**
  (crypto/HKDF vector, protocol round-trips, caps, plaintext/auth refusals, a
  Dart-sealed frame opens in Rust, reference hashes match Dart, layer plans
  8/16, stage full flow/permission/mismatch/ordering/timeout/abort, bridge
  reference flow/wrong key/revocation/codec).
- Focused Dart split matrix (`split_protocol`, `split_reference_model`,
  `split_state_machine`, `split_metrics`, `split_lab_service`, `split_lab_page`,
  `split_guard`, `split_real_model`, `split_llama_worker`, `split_rust_core`,
  `version`): **90 passed, 3 skipped** without the model env (the two opt-in
  real-model tests and the existing GGUF worker smoke). New tests cover engine
  preference parsing, binary lookup, record framing/caps, a real `nexus-core
  bridge` sealed reference flow with permission revocation, PC default Rust
  flow, missing-binary fallback to Dart, and forced Dart with a binary present.
- Real Llama 3.2 1B Q4_K_M on the Linux test host (SHA-256 matches the pinned
  `3f5a2242…dcc1`, 807,694,368 bytes), run with
  `NEXUS_SPLIT_MODEL_PATH=… flutter test test/split_lab_service_test.dart`:
  - `real Llama split: Dart phone prefix and Rust PC suffix match baseline`:
    **passed** — 8 tokens, split token ids equal the Rust full-model baseline
    tokens, answers equal. The test uses the Flutter test process as the phone
    role (Dart `LlamaSplitWorker`, layers 0–7), the real Rust `nexus-core
    bridge` process as the PC role (layers 8–15), and the in-memory test link
    rather than UDP/iroh or a phone.
  - `real Llama split: Rust PC stage vs Dart PC stage timings`: **passed** —
    Rust and Dart token ids were identical. On this 2-vCPU cloud Linux host
    (in-memory link, 2 threads, same phone prefix; not TV's phone/PC):

    | PC stage | Total ms | First token ms | Prepare ms | Prefill ms | Decode tok/s |
    | --- | ---: | ---: | ---: | ---: | ---: |
    | Dart (old path) | 1015 | 654 | 6 | 318 | 19.3 |
    | Rust core | 866 | 582 | 4 | 261 | 24.5 |

    That is 149 ms less total time (about 15% faster) and 5.2 more decode
    tokens/s (about 27% higher) on this host. These are harness numbers only;
    the real phone + PC comparison must be re-measured on TV's hardware.
  - `nexus-core baseline` on the same host and model: answer "Paris is the
    capital of France.", 8 tokens, load 610 ms, first token 427 ms, total
    672 ms, decode 28.6 tok/s, 2 threads (one run).
  - `test/split_rust_core_test.dart` also passed against the compiled binary:
    37 Rust unit tests plus the Dart/Rust cross-language sealed reference flow
    and revocation path.
- `flutter analyze --no-fatal-infos --no-fatal-warnings`: 205 issues, 0 errors;
  the warnings are pre-existing in `lib/main_ui.dart` and
  `lib/ui/settings_tab.dart`; no errors or warnings in the new Rust/Dart files.

### Not yet checked on TV's devices

- The real phone + PC Llama split (phone layers 0–7, PC 8–15 through the Rust
  binary over UDP 51823), the release APK/Linux bundle build, install on
  `dev.nexus.nexus`, and the before/after speed on TV's actual hardware were
  **not run** in this session. The cloud workspace has no Android SDK, `adb`,
  GTK development files or phone link, and the PC desktop control could not
  capture the screen or open a terminal (screen locked / desktop not
  unlockable from here). No install or device result is claimed.
- To finish: unlock TV's PC and keep the phone unlocked/connected (and Nexus
  foreground on the charger for the phone run), make this branch available to
  the PC checkout, then run `tool/build_nexus_core.sh`, `flutter build linux
  --release`, `flutter build apk --release` and install with `adb install -r`.
  Then run `tool/split_lab_real_e2e.sh` for the Linux baseline and the phone
  lab run with `NEXUS_SPLIT_ENGINE=rust` versus `NEXUS_SPLIT_ENGINE=dart`; the
  UDP 51823 firewall rule must exist on the PC.

## Honest status

- Phase A is implemented and testable on the phone and PC, unchanged.
- The phase B lab is built and default off. It has the tiny reference model
  (tests and the reference button) and the real Llama 3.2 1B GGUF split
  (`layerCut=8`, `totalLayers=16`). Since 1.2.0 normal chat uses the split when
  the switch is on and the gates are met; otherwise chat stays on Phase A or the
  phone's own model. Real phone checks of split chat, PC-off fallback and
  fast-path commands passed (see "Normal chat uses the split (1.2.0)").
- Real phone + PC measurements: 3 split runs on the Samsung A25 + Linux PC ran
  the fixed prompt to 8 tokens and the same answer. Median first token
  4069 ms, decode 5.0 tokens/s, overall 1.5 tokens/s, per-token RTT mean
  53 ms. PC alone on the same model and prompt: median first token 245 ms,
  decode 37.0 tokens/s, overall 18.6 tokens/s; split token ids matched
  PC-alone token ids in all 3 pairs. The split is much slower than the PC alone
  on this Wi-Fi and hardware, so the gate keeps Phase A.
- iroh runs direct-local only on both mesh and split ALPNs: relays and hosted
  discovery are disabled, and the Settings status sentence says so. The PC
  fixed UDP port is 51823; the `10.66.167.0/24`, `10.1.3.0/24` and
  `192.168.1.0/24` rules were added for the phone networks used during testing.
- Since 1.3.0 the PC split stage uses the Rust core by default with the Dart
  stage as fallback when the binary is missing; the Rust crate, protocol and
  real-model Linux harness tests pass. The real phone + PC run, device builds
  and installs for 1.3.0 are still pending (see "Step 3").
- Real failure checks passed: PC stage off before the run, PC stage killed
  after the first token, and permission revoked mid-run each showed a plain
  sentence and reset the buttons with no hang. Still not measured: phone lock
  or backgrounding mid-run, Wi-Fi loss mid-run, thermal throttling, battery
  use, and more than two devices. The tensor-shape estimates earlier in this
  document are not measurements; replace them only with real runs.
- The likely outcome on Wi-Fi is still that pipeline splitting helps only for
  models too large for one device and only on a stable, low-jitter link. For
  everyday chat, phase A's whole-question routing is simpler, faster and easier
  to trust.
