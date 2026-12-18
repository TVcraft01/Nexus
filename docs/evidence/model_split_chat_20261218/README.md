# Model split in normal chat — phone evidence, 2026-12-18

Samsung SM-A256E (Android 16, Wi-Fi adb `192.168.1.8:5555`), PC on
`192.168.1.100`, Linux release stage with fixed iroh UDP port 51823 and
`llama-3.2-1b-instruct-q4_k_m.gguf` on both devices.

## Builds

- `phone_01_launch.png`: 1.1.0 (code 169) installed with `adb install -r`,
  data kept; old chats visible.
- 1.2.0 (code 170) installed with `adb install -r` at 22:24:32; first install
  time `2026-12-12 11:50:05` unchanged. `phone_01b_v120_launch.png` shows the
  app after update with old chats still there.

## Checks on 1.2.0

- **Split chat:** asked "What is the capital of France" with the PC app running.
  `phone_08_v120_split_answer.png` shows `The capital of France is Paris.` and
  the label `Answered by Phone + PC`. PC `./nexus` CPU time went from 147 to
  352 ticks (about 2.05 s) during the run, so the PC stage ran layers 8–15.
  `phone_08a_v120_split_thinking_3s.png` shows "Nexus is thinking… (4s)"
  while the split ran.
- **PC off fallback:** with no PC process and port 51823 closed, asked "Why is
  the sky blue". `phone_03b_v120_pc_off_plain_line.png` shows one plain line
  `PC is off or not reachable. Answering on the phone.` under the question;
  `phone_04b_v120_pc_off_local_answer.png` shows the phone local model answer
  ("Rayleigh scattering…") with no error bubble.
- **Fast path:** `phone_06_v120_flashlight_on_fast_path.png` (`Flashlight on.`)
  and `phone_07_v120_flashlight_off_fast_path.png` (`Flashlight off.`) answered
  within 2 s; no split wait, no fallback line. Torch icon appeared and cleared
  in the status bar.
- **Data kept:** existing threads and messages from earlier builds remain.

## Earlier 1.1.0-stage build (before the memory fix)

- `phone_02_split_answer.png`: split answer with `Answered by Phone + PC`.
- `phone_03_pc_off_plain_line.png`: plain fallback line after PC stopped.
- `phone_04_pc_off_local_oom_old_build.png`: local model failed with "Not
  enough memory to run this model" because the cached phone split layers were
  still loaded. Fixed in 1.2.0 by releasing the phone split layers before the
  local fallback.
- `phone_05_pc_off_local_answer_old_build.png`: the local answer arrived later
  on that build; not relied on.
