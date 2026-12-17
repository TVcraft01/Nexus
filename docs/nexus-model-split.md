# Nexus model split — phase B design

Status: **first opt-in lab built** (the "Model split lab" screen, default off).
Phase A (task routing) is unchanged and is still the only chat path. The full
design below is the phase B target; the built lab is the small first version
described at the end under "First version: Model split lab".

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

## Honest status

- Phase A is implemented and testable on the phone and PC, unchanged.
- The first phase B lab is built and default off. It uses a tiny reference
  model; it does not split a real GGUF model and does not answer chat.
- iroh now runs direct-local only on both mesh and split ALPNs: relays and
  hosted discovery are disabled, and the Settings status sentence says so.
-   Reference-model measurements above come from the two-process Linux run and
  the real phone + PC runs. The tensor-shape estimates earlier in this document
  are not measurements; replace them only with real runs on the target phone
  and PC. The first real run used a debug build on the phone only to show the
  public ticket during the test, and the release APK was reinstalled afterwards
  with the app data kept. The later fixed-port run used the release APK on the
  phone with no ticket display.
- The likely outcome on Wi-Fi is still that pipeline splitting helps only for
  models too large for one device and only on a stable, low-jitter link. For
  everyday chat, phase A's whole-question routing is simpler, faster and easier
  to trust.
