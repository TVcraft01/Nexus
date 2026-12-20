//! `nexus-core`: the PC split-model engine binary.
//!
//! Modes:
//!   nexus-core bridge    speak the local bridge protocol on stdin/stdout
//!   nexus-core baseline  run the full Llama 3.2 1B on this PC and print JSON
//!
//! The Flutter app starts `bridge` on the PC and keeps UDP 51823, pairing and
//! permissions. `baseline` gives the PC-alone comparison numbers with the
//! same prompt and sampling as the split. Nothing prints a prompt, a key, a
//! tensor or token text to the log.

use std::path::PathBuf;
use std::time::Instant;

use nexus_core::bridge;
use nexus_core::engine::ModelError;
use nexus_core::layer::{
    REAL_CONTEXT_SIZE, REAL_DEFAULT_PROMPT, REAL_MAX_PROMPT_TOKENS, REAL_MAX_TOKENS,
};

fn usage() {
    println!(
        "nexus-core {}\n\nUsage:\n  nexus-core bridge\n  nexus-core baseline --model PATH [--prompt TEXT] [--max-tokens N] [--context N] [--threads N]\n  nexus-core --help",
        env!("CARGO_PKG_VERSION")
    );
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let command = args.first().map(String::as_str).unwrap_or("bridge");
    match command {
        "bridge" => {
            if let Err(error) = bridge::serve_stdio() {
                eprintln!("NEXUS core: bridge stopped ({})", error.kind());
                std::process::exit(1);
            }
        }
        "baseline" => match run_baseline(&args[1..]) {
            Ok(()) => {}
            Err(error) => {
                println!(
                    "{}",
                    serde_json::json!({
                        "ok": false,
                        "errorCode": error.code,
                        "message": error.message,
                    })
                );
                std::process::exit(1);
            }
        },
        "--help" | "-h" | "help" => usage(),
        "version" | "--version" => println!("{}", env!("CARGO_PKG_VERSION")),
        other => {
            eprintln!("NEXUS core: unknown command {other}");
            usage();
            std::process::exit(2);
        }
    }
}

fn run_baseline(args: &[String]) -> Result<(), ModelError> {
    let mut model: Option<PathBuf> = None;
    let mut prompt = REAL_DEFAULT_PROMPT.to_string();
    let mut max_tokens: usize = REAL_MAX_TOKENS;
    let mut context: usize = REAL_CONTEXT_SIZE;
    let mut threads: usize = 0;
    let mut i = 0;
    while i < args.len() {
        let flag = args[i].as_str();
        let value = args.get(i + 1);
        match flag {
            "--model" => {
                model = value.map(PathBuf::from);
                i += 2;
            }
            "--prompt" => {
                prompt = value.cloned().unwrap_or_default();
                i += 2;
            }
            "--max-tokens" => {
                max_tokens = value
                    .and_then(|v| v.parse().ok())
                    .unwrap_or(REAL_MAX_TOKENS)
                    .clamp(1, 64);
                i += 2;
            }
            "--context" => {
                context = value
                    .and_then(|v| v.parse().ok())
                    .unwrap_or(REAL_CONTEXT_SIZE)
                    .clamp(64, 4096);
                i += 2;
            }
            "--threads" => {
                threads = value.and_then(|v| v.parse().ok()).unwrap_or(0);
                i += 2;
            }
            _ => {
                return Err(ModelError::new(
                    nexus_core::protocol::codes::BAD_MESSAGE,
                    "Unknown baseline option.",
                ));
            }
        }
    }
    let Some(model_path) = model else {
        return Err(ModelError::new(
            nexus_core::protocol::codes::MODEL_MISSING,
            "No model file is set.",
        ));
    };

    let load_watch = Instant::now();
    let mut full = nexus_core::engine::NativeFull::load(&model_path, context, threads)?;
    let load_ms = load_watch.elapsed().as_millis() as u64;

    full.reset()?;
    let prompt_tokens = full.tokenize(&prompt, REAL_MAX_PROMPT_TOKENS)?;
    let run_watch = Instant::now();
    let prefill_start = run_watch.elapsed().as_millis() as u64;
    let first = full.full_prefill(&prompt_tokens)?;
    let first_at = run_watch.elapsed().as_millis() as u64;
    let prefill_ms = first_at - prefill_start;
    let mut tokens: Vec<i64> = vec![first];
    let mut intervals: Vec<u64> = Vec::new();
    let mut step_rtts: Vec<u64> = Vec::new();
    if first != full.eos_token() {
        let mut last_at = first_at;
        while tokens.len() < max_tokens {
            let pos = prompt_tokens.len() + tokens.len() - 1;
            let step_start = run_watch.elapsed().as_millis() as u64;
            let next = full.full_step(*tokens.last().unwrap(), pos)?;
            let at = run_watch.elapsed().as_millis() as u64;
            intervals.push(at - last_at);
            step_rtts.push(at - step_start);
            last_at = at;
            tokens.push(next);
            if next == full.eos_token() {
                break;
            }
        }
    }
    let total_ms = run_watch.elapsed().as_millis() as u64;
    let answer = full.detokenize(&tokens).unwrap_or_default();

    let count = tokens.len() as f64;
    let decode_tps = if intervals.is_empty() {
        0.0
    } else {
        let sum: u64 = intervals.iter().sum();
        if sum > 0 {
            intervals.len() as f64 * 1000.0 / sum as f64
        } else {
            0.0
        }
    };
    let overall_tps = if total_ms > 0 {
        count * 1000.0 / total_ms as f64
    } else {
        0.0
    };
    let mean_step = if step_rtts.is_empty() {
        0.0
    } else {
        step_rtts.iter().sum::<u64>() as f64 / step_rtts.len() as f64
    };
    println!(
        "{}",
        serde_json::json!({
            "ok": true,
            "answer": answer,
            "tokens": tokens,
            "loadMs": load_ms,
            "prefillMs": prefill_ms,
            "firstTokenMs": prefill_ms,
            "tokenIntervalsMs": intervals,
            "stepRttMs": step_rtts,
            "totalMs": total_ms,
            "modelBytes": full.weight_bytes(),
            "modelKvBytes": full.kv_bytes(),
            "decodeTokensPerSecond": decode_tps,
            "tokensPerSecond": overall_tps,
            "meanStepRttMs": mean_step,
        })
    );
    Ok(())
}
