# NexusV3 — the Windows PC butler

Repo: `TVcraft01/NexusV3` (deleted). Read on 2026-12-14. One Python file
(`nexus_ai.py`, 1,927 lines), a 1,706-line Linux-runnable test harness, a CI
workflow, `docs/AGENT_NOTES.md`, and a stray `C:\NexusBackups/…` path that a
Windows run had turned into a real folder in the repo.

## What the attempt was

A terminal assistant for Windows that started blank: you typed a layman
phrase, it resolved an intent, ran a **hardcoded** safe action, and remembered
the workflow as a JSON "skill". Its five local actions were PC housekeeping
(temp files, startup items, visual effects, SysMain, pagefile). Skills came
from one approved host, `https://raw.githubusercontent.com/tvcraft01/Nexus`,
and were parsed **for intent names only**. It also grew smalltalk, a
DuckDuckGo scrape for unknown questions, an SLM with a RAM ceiling, and a
backup/undo system.

Half of it is Windows-only and the rest is a different product (a PC
housekeeper, not an assistant), so no code was carried over. Five ideas and one
prompt are worth keeping.

## Kept: 1. Skills as data, never as code

This is the strongest idea in the repo, and it is the same rule as current
Nexus's capability registry but written as a wire format:

> Skills are MANIFESTS of step types. `local_action` resolves to a
> closed list of hardcoded Python functions.

The mapping is one dict, `LOCAL_FN_BY_INTENT`, and a manifest can only name an
intent that is already in it:

```python
def _run_local_action_step(step):
    intent_name = step.get("intent_name") or step.get("fn")
    fn_name = LOCAL_FN_BY_INTENT.get(intent_name) or step.get("fn")
    fn = LOCAL_FN.get(fn_name)
    if fn is None:
        print(f"[!] No local function for {intent_name}. Skipping.")
        return False
    return bool(fn())
```

The step types were `local_action`, `web_search`, `note`, `confirm`, and
`command` (`argv` array only, `shell=False`, refused if any argument holds a
shell metacharacter). A remote file can therefore reorder work and add
phrasings, but cannot introduce behaviour. The stated invariants are the ones
to keep: never execute raw shell input, never open a socket, HTTPS with
`verify=True` and abort on SSL failure, and a host allowlist —
`ALLOWED_HOSTS = ("raw.githubusercontent.com",)`.

## Kept: 2. Backup, restore point, and a bat you can run from the desktop

Before any system change it wrote `.reg` snapshots and a services dump to
`C:\NexusBackups`, dropped an `AI_EMERGENCY_UNDO.bat` on the Public Desktop,
and registered `atexit.register(emergency_undo)` so a crash reverts. The bat
is plain and readable, which is the point — the user can run it without the
app:

```bat
for %%F in ("C:\NexusBackups\*.reg") do reg import "%%F"
sc config SysMain start= demand
sc start SysMain
```

Rules worth carrying to Nexus's Server Agent: back up first, put the undo in a
file the user owns, register the undo on exit, and refuse the change when the
user is not an administrator rather than half-doing it.

## Kept: 3. Manifest cache with ETag and a hard cap

Remote data was cached per skill id, with the ETag sent back as
`If-None-Match`; a 304 reads the cache, a 400+ or a dead network falls back to
the cache with one honest line, `[i] Using offline cache (network failed).`,
and `enforce_cache_limit()` keeps the newest 10. It is a small pattern, but it
is exactly what a fetched anything should do: conditional request, offline
fallback, bounded disk.

## Kept: 4. A RAM ceiling that gates action

`RAM_LIMIT_MB = 350` with a watcher on a 5 s timer, checked before every step:

```python
if STATE["ram_paused"]:
    print("[!] Paused: >350MB RAM. Restart to refresh.")
    return False
```

Two details are better than they look: the warning prints **once**, on the
`False → True` transition (not every tick), and the ceiling can be raised to
match the loaded model tier so the assistant does not flag itself. On a phone,
the honest equivalent is the free-RAM check before a model load that Nexus
already does.

## Kept: 5. The review prompt

`CHAT_LAYER_REVIEW_PROMPT.md` is a good template for asking for a review of a
change: state what changed, then what was tested, then a **known gap**, then
the specific questions, ending with "Be brief; cite file:line. Suggest specific
fixes." It even ends with a real open question — should the wanted-to-chat
regex tolerate the "whant" typo? — instead of asking for a general opinion.

Its subject was itself a design note worth one line: the reply order was
**smalltalk → known intent → question-looking text → web search → a friendly
fallback that names five concrete things you can say**. Answering "hi" with a
web search is the failure that order avoids.

## Kept: 6. Testing a Windows program on Linux

`docs/AGENT_NOTES.md` describes the harness: inject a fake `winreg` module into
`sys.modules` **before** the import, then swap `ctypes.windll` and
`subprocess.run` per test, and reset module state between tests. It is a
cheap way to keep platform code under test on CI, and the notes file itself —
manifest table, coverage map, spec-to-line cross-reference, known limitations —
is a good shape for `docs/notes/`.

## Left behind

The five PC-optimiser actions and their registry keys, the Windows-only
service handling, the `skills/` layout, the DuckDuckGo HTML scrape (brittle:
a regex over a page that changes), the SLM tier discovery, and the model
files. Two things to note rather than keep: the README ends with a leaked
assistant message ("Let me know if you want any other adjustments!"), and a
run had written `C:\NexusBackups/services_backup.txt` into the repo with the
literal path as a folder name. Both are reasons the attempt was past saving.
