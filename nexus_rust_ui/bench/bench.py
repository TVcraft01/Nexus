#!/usr/bin/env python3
"""Benchmark the Flutter PC chat screen against the Rust egui chat screen.

Both apps run on the same PC, against the same local Ollama (127.0.0.1:11434),
the same `Documents/nexus/nexus_chats.json` fixture, the same app-support fonts
and state, and the same `nexus-core` binary. Each app is launched 5 times; the
script prints the median startup time and medians of the other numbers.

It creates its own temporary XDG directories under /tmp and removes them when
it finishes. Nothing is written inside the repository.
"""

from __future__ import annotations

import argparse
import json
import os
import random
import shutil
import statistics
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TMP = Path("/tmp/nexus-ui-bench")
FLUTTER_BIN = ROOT / "build/linux/x64/release/bundle/nexus"
RUST_BIN = ROOT / "nexus_rust_ui/target/release/nexus-rust-ui"
CORE_BIN = ROOT / "build/nexus_core/nexus-core"
REAL_APPDATA = Path.home() / ".local/share/dev.nexus.nexus"

SAMPLE_USER = [
    "What is the capital of France?",
    "Summarise my notes from this morning.",
    "Set a timer for five minutes.",
    "What is 144 divided by 12?",
    "How do I copy a file from my phone to this PC?",
    "Tell me what you remember about my bike code.",
    "What is on my Downloads folder?",
    "Give me one short tip to focus better.",
]
SAMPLE_ANSWER = [
    "Paris is the capital of France. It sits on the Seine and has been the country's capital for centuries.",
    "Here is a short summary: you noted three tasks for the morning, one call to make and a reminder to buy milk.",
    "Done. The timer is set for five minutes and will go off on this device.",
    "144 divided by 12 is 12.",
    "Open Devices, pick your phone, then use Send a file. The phone asks you to accept before the transfer starts.",
    "I do not have a saved memory for that. Tell me the code with a remember note and I will keep it.",
    "Your Downloads folder is not shared with this device yet. Open Files and choose the Downloads folder to browse it.",
    "Try one task at a time and put the phone in another room for a focused block. Short breaks after that help too.",
]


def make_thread() -> dict:
    rng = random.Random(42)
    entries = []
    at = 1_797_400_000_000_000
    sid = "chat-bench-0001"
    index = 0
    for pair in range(40):
        for mine in (True, False):
            if mine:
                base = SAMPLE_USER[pair % len(SAMPLE_USER)]
                extra = "" if pair < len(SAMPLE_USER) else f" (follow-up {pair // len(SAMPLE_USER)})"
                text = base + extra
            else:
                parts = [SAMPLE_ANSWER[pair % len(SAMPLE_ANSWER)]]
                if pair % 3 == 0:
                    parts.append(
                        "If you want, I can walk through the next step in more detail."
                    )
                if pair % 5 == 0:
                    parts.append(
                        "Everything here stays on your own devices; nothing is sent to a cloud account."
                    )
                text = " ".join(parts)
            entries.append(
                {
                    "text": text,
                    "mine": mine,
                    "failed": False,
                    "system": False,
                    "id": f"e-{at}-{index}",
                    "at": at,
                }
            )
            at += 1_000_000 + rng.randint(1, 1000)
            index += 1
    return {
        "version": 2,
        "active": sid,
        "deleted": {},
        "sessions": [
            {
                "id": sid,
                "createdAt": "2026-12-20T09:00:00.000000",
                "updatedAt": "2026-12-20T09:05:00.000000",
                "customTitle": "UI benchmark thread",
                "pinned": False,
                "localOnly": False,
                "incognito": False,
                "entries": entries,
            }
        ],
    }


def prepare_base() -> None:
    if TMP.exists():
        shutil.rmtree(TMP)
    base = TMP / "base"
    data = base / "data/dev.nexus.nexus/nexus"
    docs = base / "Documents/nexus"
    config = base / "config"
    data.mkdir(parents=True)
    docs.mkdir(parents=True)
    config.mkdir(parents=True)
    for name in ("state.json", "identity.seed"):
        src = REAL_APPDATA / "nexus" / name
        if src.exists():
            shutil.copy2(src, data / name)
    prefs = REAL_APPDATA / "shared_preferences.json"
    if prefs.exists():
        shutil.copy2(prefs, base / "data/dev.nexus.nexus/shared_preferences.json")
    for ttf in REAL_APPDATA.glob("Inter_*.ttf"):
        shutil.copy2(ttf, base / "data/dev.nexus.nexus" / ttf.name)
    (docs / "nexus_chats.json").write_text(json.dumps(make_thread()))
    (config / "user-dirs.dirs").write_text(
        f'XDG_DOCUMENTS_DIR="{base / "Documents"}"\n'
        f'XDG_DOWNLOAD_DIR="{base / "Downloads"}"\n'
    )


def run_env(run_dir: Path, novsync: bool) -> dict:
    env = dict(os.environ)
    env["XDG_DATA_HOME"] = str(run_dir / "data")
    env["XDG_CONFIG_HOME"] = str(run_dir / "config")
    env["XDG_CACHE_HOME"] = str(run_dir / "cache")
    env["DISPLAY"] = ":0"
    env["GDK_BACKEND"] = "x11"
    env.pop("WAYLAND_DISPLAY", None)
    env["NEXUS_IDENTITY_SEED_FILE"] = "1"
    env["NEXUS_CORE_BIN"] = str(CORE_BIN)
    if novsync:
        env["vblank_mode"] = "0"
    return env


def prepare_run_dir() -> Path:
    run_dir = TMP / f"run-{time.time_ns()}"
    src = TMP / "base"
    dst = run_dir
    (dst / "cache").mkdir(parents=True)
    shutil.copytree(src / "data", dst / "data")
    shutil.copytree(src / "Documents", dst / "Documents")
    (dst / "config").mkdir()
    (dst / "config/user-dirs.dirs").write_text(
        f'XDG_DOCUMENTS_DIR="{dst / "Documents"}"\n'
        f'XDG_DOWNLOAD_DIR="{dst / "Downloads"}"\n'
    )
    return dst


def one_run(app: str, novsync: bool) -> dict:
    run_dir = prepare_run_dir()
    env = run_env(run_dir, novsync)
    if app == "flutter":
        cmd = [str(FLUTTER_BIN)]
        cwd = str(FLUTTER_BIN.parent)
    else:
        cmd = [str(RUST_BIN), "--bench"]
        cwd = str(ROOT)
    spawn_ms = time.time() * 1000.0
    proc = subprocess.Popen(
        cmd,
        cwd=cwd,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    try:
        out, err = proc.communicate(timeout=30)
    except subprocess.TimeoutExpired:
        proc.kill()
        out, err = proc.communicate()
        raise RuntimeError(f"{app} timed out\nstdout={out[-800:]}\nstderr={err[-800:]}")
    finally:
        shutil.rmtree(run_dir, ignore_errors=True)
    payload = None
    for line in out.splitlines():
        if line.startswith("NEXUS_BENCH_JSON "):
            payload = json.loads(line[len("NEXUS_BENCH_JSON "):])
    if payload is None:
        raise RuntimeError(
            f"{app} printed no bench JSON (exit {proc.returncode})\n"
            f"stdout={out[-1200:]}\nstderr={err[-1200:]}"
        )
    payload["startup_ms"] = payload["first_frame_epoch_ms"] - spawn_ms
    payload["exit_code"] = proc.returncode
    return payload


def median_of(runs: list[dict], key: str):
    vals = [r[key] for r in runs if isinstance(r.get(key), (int, float))]
    if not vals:
        return None
    return statistics.median(vals)


def summarize(app: str, runs: list[dict]) -> dict:
    return {
        "app": app,
        "runs": len(runs),
        "startup_ms_median": median_of(runs, "startup_ms"),
        "startup_ms_runs": [round(r["startup_ms"], 1) for r in runs],
        "list_ready_ms_median": median_of(runs, "list_ready_ms"),
        "rss_first_mb_median": (median_of(runs, "rss_first_kb") or 0) / 1024.0,
        "rss_list_mb_median": (median_of(runs, "rss_list_kb") or 0) / 1024.0,
        "rss_steady_mb_median": (median_of(runs, "rss_steady_kb") or 0) / 1024.0,
        "avg_frame_ms_median": median_of(runs, "avg_frame_ms"),
        "worst_frame_ms_median": median_of(runs, "worst_frame_ms"),
        "p95_frame_ms_median": median_of(runs, "p95_frame_ms"),
        "frames_median": median_of(runs, "frames"),
        "timing_samples_median": median_of(runs, "timing_samples"),
        "avg_build_ms_median": median_of(runs, "avg_build_ms"),
        "avg_raster_ms_median": median_of(runs, "avg_raster_ms"),
        "scroll_px_median": median_of(runs, "scroll_px"),
    }


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--app", choices=["rust", "flutter", "both"], default="both")
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--novsync", action="store_true")
    parser.add_argument("--keep", action="store_true")
    args = parser.parse_args()
    for binary in (FLUTTER_BIN, RUST_BIN, CORE_BIN):
        if not binary.exists():
            print(f"missing binary: {binary}", file=sys.stderr)
            return 2
    prepare_base()
    apps = ["flutter", "rust"] if args.app == "both" else [args.app]
    results = []
    try:
        for app in apps:
            runs = []
            for i in range(args.runs):
                run = one_run(app, args.novsync)
                runs.append(run)
                print(
                    f"{app} run {i + 1}/{args.runs}: startup={run['startup_ms']:.1f} ms "
                    f"list={run.get('list_ready_ms')} ms "
                    f"rss_first={run['rss_first_kb'] / 1024:.1f} MB "
                    f"rss_list={run['rss_list_kb'] / 1024:.1f} MB "
                    f"avg={run['avg_frame_ms']:.2f} ms worst={run['worst_frame_ms']:.2f} ms "
                    f"frames={run['frames']}",
                    flush=True,
                )
            summary = summarize(app, runs)
            results.append(summary)
            print(f"MEDIAN {app}: {json.dumps(summary, indent=2)}", flush=True)
        print("SUMMARY_JSON " + json.dumps(results))
    finally:
        if not args.keep:
            shutil.rmtree(TMP, ignore_errors=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
