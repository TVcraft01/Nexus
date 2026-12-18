# Evidence — real Llama 3.2 1B split on phone + PC (2026-12-18)

No prompt text, tensor values, pairing secrets or keys are in these files.
Text logs carry numbers and state only.

## Files

- `linux_real_coord.log`, `linux_real_stage.log`, `linux_real_result.json`:
  two Linux app processes (coordinator = prefix, stage = suffix) over real
  direct iroh, real `llama-3.2-1b-instruct-q4_k_m.gguf`, 3 split runs and 3
  PC-alone runs. `tokenMatchSplitVsPcAlone=true` for every pair.
- `phone_lab_llama_missing.png`: phone Model split lab before download.
- `phone_split_run1.png`, `phone_split_run2.png`, `phone_split_run3.png`:
  Samsung A25 Model split lab results for the 3 real split runs with the PC
  stage over direct iroh (`layerCut=8`, `totalLayers=16`).
- `phone_failure_*`: failure-check screenshots (see the doc).

## Conditions

- Split runs: Samsung A25 (`10.1.3.173`), Wi-Fi, charger connected, Nexus
  foreground, screen on. Linux PC (`10.1.3.189`), fixed iroh UDP port 51823,
  same model file. Phone memory from `adb shell dumpsys meminfo
  dev.nexus.nexus`; PC memory from `/proc/<pid>/status`. After the network
  changed back, the failure checks ran on `10.66.167.0/24` (phone
  `10.66.167.108`, PC `10.66.167.21`) with the older UDP 51823 rule.
- Phone RAM cut stayed at layer 8 (no move to layer 6 was needed).

## Phone memory (MiB)

| Point | PSS | RSS |
| --- | ---: | ---: |
| Before model load (fresh app) | 173.8 | 233.3 |
| After run 1 (model + KV loaded) | 856.2 | 799.4 |
| After run 3 | 944.7 | 885.4 |

## PC memory (MiB)

| Point | VmRSS | VmHWM |
| --- | ---: | ---: |
| Before model load (fresh PC app) | 209.7 | 215.1 |
| After run 1 (suffix + KV loaded) | 1208.9 | 1306.8 |
| After run 3 | 1213.0 | 1306.8 |

The loaded weight figures reported by the native helper are separate from
process RSS: phone prefix weights 507,662,336 B + KV 8,388,608 B; PC suffix
weights 507,670,528 B + KV 8,388,608 B; PC full weights 799,862,912 B + KV
16,777,216 B.

## Failure checks

Run on the real Samsung A25 (release APK) + Linux PC stage with the split lab
on, `Help run split AI models` granted, fixed UDP port 51823. These checks ran
back on `10.66.167.0/24`: phone `10.66.167.108`, PC `10.66.167.21`.

- `phone_failure_pc_off.png`: PC app closed before the run. Sentence: “The PC
  stage is not reachable. Start Nexus on the PC and turn on the Model split
  lab, then try again.” Shown 10–11 s after the tap; Run button active again.
- `phone_failure_stage_stopped.png`: PC app killed 4.3 s after the tap while
  generation had started (token 2). Sentence: “The PC stage stopped before the
  answer finished. Try on the PC.” Shown 14–15 s after the tap (about 10 s after
  the PC stopped); Run button active again.
- `phone_failure_permission.png`: `Help run split AI models` turned off on the
  PC 2.2 s after the tap while the prompt was running. PC log:
  `NEXUS split: stage refused permission_revoked`. Sentence: “Permission to
  help run split AI models was removed on the PC. The run stopped.” Shown by
  6.8 s after the tap; Run button active again.

No check hung. After the checks the permission was restored on the PC, and
the PC store kept the split lab on and port 51823. See
`docs/nexus-model-split.md` for the full table.
