# Nexus model split — phase B design

Status: **design only, not built**. Phase A (task routing) is implemented in
this build. Phase B is a research step, not a promised feature.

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

## Honest status

- Phase A is implemented and testable on the phone and PC.
- Phase B is **not implemented**. No layer-splitting code, tensor frames or
  stage runtime exist in this build.
- The numbers above are estimates from tensor shapes, not measurements from a
  Nexus prototype. They must be replaced by real measurements before any
  performance claim is made.
- The likely outcome on Wi-Fi is that pipeline splitting helps only for models
  too large for one device and only on a stable, low-jitter link. For everyday
  chat, phase A's whole-question routing is simpler, faster and easier to trust.
