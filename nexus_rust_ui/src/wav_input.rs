//! Bounded WAV decoding for the PC voice path.
//!
//! Microphone chunks and imported clips are untrusted bytes: a short read, a
//! bad header, a huge file or the wrong sample format must never allocate
//! without limit, hang, or reach whisper.cpp as garbage. One strict parser is
//! shared by the energy gate, the speaker check and the speech-to-text step.

use std::fs::OpenOptions;
use std::io::{Read, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

/// Largest WAV this path will read. 16 MB holds about 8.7 minutes of 16 kHz
/// mono 16-bit audio, far beyond one utterance (60 s is the hard limit).
pub const MAX_WAV_BYTES: u64 = 16 * 1024 * 1024;
/// Longest clip accepted before speech-to-text. A voice command is far shorter.
pub const MAX_WAV_SECONDS: u64 = 60;
/// Bounds on sample rate and channels for a real microphone or import.
pub const MIN_SAMPLE_RATE: u32 = 4_000;
pub const MAX_SAMPLE_RATE: u32 = 192_000;
const TARGET_RATE: u32 = 16_000;
const MAX_OUTPUT_SAMPLES: usize = (MAX_WAV_SECONDS as usize) * (TARGET_RATE as usize);

struct RawWav<'a> {
    channels: u16,
    rate: u32,
    data: &'a [u8],
}

fn u16le(bytes: &[u8], at: usize) -> u16 {
    u16::from_le_bytes([bytes[at], bytes[at + 1]])
}

fn u32le(bytes: &[u8], at: usize) -> u32 {
    u32::from_le_bytes([bytes[at], bytes[at + 1], bytes[at + 2], bytes[at + 3]])
}

/// Validates the whole RIFF/WAVE structure and returns the PCM data slice.
///
/// Rejects cut-off files, non-PCM data, 8/24/32-bit samples, more than two
/// channels, rates outside the supported range, and any header length that
/// does not match the bytes actually on disk.
fn parse_wav(bytes: &[u8]) -> Result<RawWav<'_>, String> {
    if bytes.len() < 12 || &bytes[0..4] != b"RIFF" || &bytes[8..12] != b"WAVE" {
        return Err("not a RIFF/WAVE file".to_string());
    }
    let riff_size = u32le(bytes, 4) as u64;
    if riff_size + 8 != bytes.len() as u64 {
        return Err("RIFF length does not match the file length".to_string());
    }
    let mut offset = 12usize;
    let mut format: Option<(u16, u32)> = None;
    let mut data: Option<&[u8]> = None;
    while offset < bytes.len() {
        if offset + 8 > bytes.len() {
            return Err("cut-off chunk header".to_string());
        }
        let id = &bytes[offset..offset + 4];
        let size = u32le(bytes, offset + 4) as usize;
        let body = offset + 8;
        let end = body
            .checked_add(size)
            .ok_or_else(|| "chunk length overflows".to_string())?;
        if end > bytes.len() {
            return Err("cut-off chunk body".to_string());
        }
        let padded_end = if size % 2 == 1 {
            end.checked_add(1)
                .filter(|pad| *pad <= bytes.len())
                .ok_or_else(|| "missing chunk padding".to_string())?
        } else {
            end
        };
        if id == b"fmt " {
            if format.is_some() {
                return Err("WAV has more than one fmt chunk".to_string());
            }
            if size < 16 {
                return Err("fmt chunk is too short".to_string());
            }
            let audio_format = u16le(bytes, body);
            let channels = u16le(bytes, body + 2);
            let rate = u32le(bytes, body + 4);
            let byte_rate = u32le(bytes, body + 8);
            let block_align = u16le(bytes, body + 12);
            let bits = u16le(bytes, body + 14);
            if audio_format != 1 {
                return Err("not 16-bit PCM WAV".to_string());
            }
            if channels != 1 && channels != 2 {
                return Err("WAV must be mono or stereo".to_string());
            }
            if bits != 16 {
                return Err("not 16-bit PCM WAV".to_string());
            }
            // A header that says 16-bit PCM but describes 8-bit framing
            // (block align 1, or a byte rate that does not match) is refused
            // instead of reading 8-bit bytes as 16-bit samples.
            let expected_align = channels * 2;
            let expected_rate = rate.saturating_mul(expected_align as u32);
            if block_align != expected_align || byte_rate != expected_rate {
                return Err("WAV format fields disagree with 16-bit PCM".to_string());
            }
            if !(MIN_SAMPLE_RATE..=MAX_SAMPLE_RATE).contains(&rate) {
                return Err("sample rate is outside the supported range".to_string());
            }
            format = Some((channels, rate));
        } else if id == b"data" {
            if data.is_some() {
                return Err("WAV has more than one data chunk".to_string());
            }
            data = Some(&bytes[body..end]);
        }
        offset = padded_end;
    }
    let (channels, rate) = format.ok_or_else(|| "WAV has no fmt chunk".to_string())?;
    let data = data.ok_or_else(|| "WAV has no data chunk".to_string())?;
    if data.is_empty() {
        return Err("WAV has no audio".to_string());
    }
    let frame = (channels as usize) * 2;
    if data.len() % frame != 0 {
        return Err("WAV data is not a whole number of frames".to_string());
    }
    Ok(RawWav {
        channels,
        rate,
        data,
    })
}

fn decode_mono(raw: &RawWav<'_>) -> Vec<i16> {
    let step = (raw.channels as usize) * 2;
    let mut mono = Vec::with_capacity(raw.data.len() / step);
    if raw.channels == 1 {
        for frame in raw.data.chunks_exact(2) {
            mono.push(i16::from_le_bytes([frame[0], frame[1]]));
        }
    } else {
        // If one channel is completely silent (a dead microphone side), use
        // the live channel at full level instead of halving it with silence.
        let mut left_any = false;
        let mut right_any = false;
        for frame in raw.data.chunks_exact(step) {
            if frame[0] != 0 || frame[1] != 0 {
                left_any = true;
            }
            if frame[2] != 0 || frame[3] != 0 {
                right_any = true;
            }
        }
        let left_only = left_any && !right_any;
        let right_only = right_any && !left_any;
        for frame in raw.data.chunks_exact(step) {
            let left = i16::from_le_bytes([frame[0], frame[1]]);
            let right = i16::from_le_bytes([frame[2], frame[3]]);
            if left_only {
                mono.push(left);
            } else if right_only {
                mono.push(right);
            } else {
                mono.push((((left as i32) + (right as i32)) / 2) as i16);
            }
        }
    }
    mono
}

/// Converts mono/stereo PCM at a supported rate to mono 16 kHz with a hard
/// output bound. No resampling loop can run away for an extreme rate.
fn resample_mono_to_16k(mono: &[i16], rate: u32) -> Result<Vec<i16>, String> {
    let target_len = ((mono.len() as u64) * (TARGET_RATE as u64) + (rate as u64) / 2)
        / (rate as u64);
    if target_len == 0 {
        return Err("WAV is too short".to_string());
    }
    if target_len > MAX_OUTPUT_SAMPLES as u64 {
        return Err("WAV is too long for voice input".to_string());
    }
    let target_len = target_len as usize;
    if rate == TARGET_RATE {
        return Ok(mono.to_vec());
    }
    let mut out = Vec::with_capacity(target_len);
    for i in 0..target_len {
        let src = (i as f64) * (rate as f64) / (TARGET_RATE as f64);
        let idx = src.floor() as usize;
        let frac = (src - idx as f64) as f32;
        let a = mono.get(idx).copied().unwrap_or(0) as f32;
        let b = mono.get(idx + 1).copied().unwrap_or(a as i16) as f32;
        out.push((a + (b - a) * frac).round() as i16);
    }
    Ok(out)
}

fn read_capped(path: &Path) -> Result<Vec<u8>, String> {
    let meta = std::fs::metadata(path).map_err(|e| format!("could not stat WAV: {e}"))?;
    if !meta.is_file() {
        return Err("WAV path is not a regular file".to_string());
    }
    if meta.len() == 0 {
        return Err("WAV file is empty".to_string());
    }
    if meta.len() > MAX_WAV_BYTES {
        return Err("WAV file is too large".to_string());
    }
    // Open non-blocking so a file that is swapped for a named pipe between
    // stat and open cannot hang the app; then check the opened handle too.
    let mut file = OpenOptions::new()
        .read(true)
        .custom_flags(0o4000)
        .open(path)
        .map_err(|e| format!("could not open WAV: {e}"))?;
    let opened = file
        .metadata()
        .map_err(|e| format!("could not stat opened WAV: {e}"))?;
    if !opened.is_file() {
        return Err("WAV path is not a regular file".to_string());
    }
    if opened.len() == 0 {
        return Err("WAV file is empty".to_string());
    }
    if opened.len() > MAX_WAV_BYTES {
        return Err("WAV file is too large".to_string());
    }
    // Read at most one byte past the cap so a growing file can never allocate
    // without bound, even if its size changes after the stat check.
    let mut bytes = Vec::with_capacity(opened.len() as usize);
    file.take(MAX_WAV_BYTES + 1)
        .read_to_end(&mut bytes)
        .map_err(|e| format!("could not read WAV: {e}"))?;
    if bytes.len() as u64 > MAX_WAV_BYTES {
        return Err("WAV file is too large".to_string());
    }
    Ok(bytes)
}

/// Strictly reads a WAV file and returns mono 16 kHz 16-bit samples.
pub fn read_wav_pcm16(path: &Path) -> Result<Vec<i16>, String> {
    let bytes = read_capped(path)?;
    let raw = parse_wav(&bytes)?;
    let mono = decode_mono(&raw);
    resample_mono_to_16k(&mono, raw.rate)
}

/// RMS of signed 16-bit samples, normalized to 0.0..=1.0.
pub fn rms_i16(samples: &[i16]) -> f32 {
    if samples.is_empty() {
        return 0.0;
    }
    let mut sum = 0.0f64;
    for &sample in samples {
        let value = sample as f64 / 32768.0;
        sum += value * value;
    }
    (sum / samples.len() as f64).sqrt() as f32
}

fn canonical_wav_bytes(samples: &[i16]) -> Vec<u8> {
    let data_len = samples.len() * 2;
    let mut out = Vec::with_capacity(44 + data_len);
    out.extend_from_slice(b"RIFF");
    out.extend_from_slice(&((36 + data_len) as u32).to_le_bytes());
    out.extend_from_slice(b"WAVEfmt ");
    out.extend_from_slice(&16u32.to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes()); // PCM
    out.extend_from_slice(&1u16.to_le_bytes()); // mono
    out.extend_from_slice(&TARGET_RATE.to_le_bytes());
    out.extend_from_slice(&(TARGET_RATE * 2).to_le_bytes()); // byte rate
    out.extend_from_slice(&2u16.to_le_bytes()); // block align
    out.extend_from_slice(&16u16.to_le_bytes()); // bits
    out.extend_from_slice(b"data");
    out.extend_from_slice(&(data_len as u32).to_le_bytes());
    for sample in samples {
        out.extend_from_slice(&sample.to_le_bytes());
    }
    out
}

static STT_TEMP_SEQ: AtomicU64 = AtomicU64::new(0);

/// A temporary canonical WAV that removes itself on every return path.
pub struct SttTempWav {
    path: PathBuf,
}

impl SttTempWav {
    pub fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for SttTempWav {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

/// Writes normalized 16 kHz mono PCM into the private per-process audio temp
/// directory. The caller gets a guard so an early return or failed whisper run
/// cannot leak the file.
pub fn write_stt_temp_wav(samples: &[i16]) -> Result<SttTempWav, String> {
    let dir = crate::recognizer::temp_capture_dir();
    let bytes = canonical_wav_bytes(samples);
    for _ in 0..8 {
        let seq = STT_TEMP_SEQ.fetch_add(1, Ordering::Relaxed);
        let path = dir.join(format!("stt-{}-{seq}.wav", std::process::id()));
        match OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&path)
        {
            Ok(mut file) => {
                if let Err(error) = file.write_all(&bytes) {
                    let _ = std::fs::remove_file(&path);
                    return Err(format!("could not write temp WAV: {error}"));
                }
                return Ok(SttTempWav { path });
            }
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(error) => return Err(format!("could not create temp WAV: {error}")),
        }
    }
    Err("could not create a unique temp WAV".to_string())
}

/// Validates and normalizes one clip for whisper-cli, returning a temp guard.
/// Malformed input fails before any process is started or temp file created.
pub fn prepare_stt_wav(wav: &Path) -> Result<(SttTempWav, Vec<i16>), String> {
    let samples = read_wav_pcm16(wav)?;
    let guard = write_stt_temp_wav(&samples)?;
    Ok((guard, samples))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::recognizer::RecognizerBackend;
    use std::time::{Duration, Instant};

    struct TempDir(PathBuf);
    impl TempDir {
        fn new(tag: &str) -> Self {
            let seq = STT_TEMP_SEQ.fetch_add(1, Ordering::Relaxed);
            let path = std::env::temp_dir().join(format!(
                "nexus-r46-wav-{}-{}-{tag}",
                std::process::id(),
                seq
            ));
            let _ = std::fs::remove_dir_all(&path);
            std::fs::create_dir_all(&path).unwrap();
            Self(path)
        }
        fn path(&self) -> &Path {
            &self.0
        }
    }
    impl Drop for TempDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    /// Builds a canonical WAV from interleaved PCM samples.
    fn wav(rate: u32, channels: u16, samples: &[i16]) -> Vec<u8> {
        let data_len = samples.len() * 2;
        let mut bytes = Vec::with_capacity(44 + data_len);
        bytes.extend_from_slice(b"RIFF");
        bytes.extend_from_slice(&((36 + data_len) as u32).to_le_bytes());
        bytes.extend_from_slice(b"WAVE");
        bytes.extend_from_slice(b"fmt ");
        bytes.extend_from_slice(&16u32.to_le_bytes());
        bytes.extend_from_slice(&1u16.to_le_bytes());
        bytes.extend_from_slice(&channels.to_le_bytes());
        bytes.extend_from_slice(&rate.to_le_bytes());
        bytes.extend_from_slice(&(rate * (channels as u32) * 2).to_le_bytes());
        bytes.extend_from_slice(&(channels * 2).to_le_bytes());
        bytes.extend_from_slice(&16u16.to_le_bytes());
        bytes.extend_from_slice(b"data");
        bytes.extend_from_slice(&(data_len as u32).to_le_bytes());
        for s in samples {
            bytes.extend_from_slice(&s.to_le_bytes());
        }
        bytes
    }

    fn write(dir: &TempDir, name: &str, bytes: &[u8]) -> PathBuf {
        let path = dir.path().join(name);
        std::fs::write(&path, bytes).unwrap();
        path
    }

    fn tone(frames: usize) -> Vec<i16> {
        (0..frames)
            .map(|i| if i % 2 == 0 { 10000 } else { -10000 })
            .collect()
    }

    #[test]
    fn r46_cut_off_wav_is_rejected() {
        let dir = TempDir::new("cut-off");
        let full = wav(16000, 1, &tone(1600));
        let path = write(&dir, "cut.wav", &full[..full.len() - 777]);
        assert!(read_wav_pcm16(&path).is_err());
        assert_eq!(crate::recognizer::wav_rms(&path), None);
    }

    #[test]
    fn r46_wrong_sample_rate_is_bounded_and_extreme_rate_rejected() {
        let dir = TempDir::new("rate");
        let path8 = write(&dir, "8k.wav", &wav(8000, 1, &tone(800)));
        let out = read_wav_pcm16(&path8).unwrap();
        assert_eq!(out.len(), 1600, "8 kHz input is resampled to 16 kHz");
        assert!(rms_i16(&out) > 0.2);

        let path48 = write(&dir, "48k.wav", &wav(48000, 1, &tone(4800)));
        assert_eq!(read_wav_pcm16(&path48).unwrap().len(), 1600);

        // A one-hertz header used to make the resampler allocate 16,000x.
        let start = Instant::now();
        let path1 = write(&dir, "1hz.wav", &wav(1, 1, &tone(16)));
        assert!(read_wav_pcm16(&path1).is_err());
        assert!(start.elapsed() < Duration::from_secs(1));

        // A huge declared duration is rejected before allocation.
        let path_huge = write(&dir, "huge-duration.wav", &wav(16000, 1, &tone(960_001)));
        assert!(read_wav_pcm16(&path_huge).is_err());
    }

    #[test]
    fn r46_mono_stereo_mismatch_is_downmixed_and_bad_channels_rejected() {
        let dir = TempDir::new("stereo");
        let stereo: Vec<i16> = vec![10000, -10000].repeat(800);
        let path = write(&dir, "stereo.wav", &wav(16000, 2, &stereo));
        let out = read_wav_pcm16(&path).unwrap();
        assert_eq!(out.len(), 800);
        assert!(out.iter().all(|&s| s == 0));

        let mono = write(&dir, "mono.wav", &wav(16000, 1, &tone(800)));
        assert_eq!(read_wav_pcm16(&mono).unwrap().len(), 800);

        let three = write(&dir, "three.wav", &wav(16000, 3, &tone(900)));
        assert!(read_wav_pcm16(&three).is_err());
    }

    #[test]
    fn r46_zero_byte_file_is_rejected() {
        let dir = TempDir::new("empty");
        let path = write(&dir, "empty.wav", b"");
        assert_eq!(read_wav_pcm16(&path).unwrap_err(), "WAV file is empty");
        assert_eq!(crate::recognizer::wav_rms(&path), None);
    }

    #[test]
    fn r46_two_hundred_mb_file_is_rejected_fast_without_reading_it() {
        let dir = TempDir::new("huge");
        let path = dir.path().join("200mb.wav");
        let mut file = std::fs::File::create(&path).unwrap();
        file.write_all(&wav(16000, 1, &tone(16))[..44]).unwrap();
        file.set_len(200 * 1024 * 1024).unwrap();
        drop(file);
        let start = Instant::now();
        assert_eq!(read_wav_pcm16(&path).unwrap_err(), "WAV file is too large");
        assert_eq!(crate::recognizer::wav_rms(&path), None);
        assert!(start.elapsed() < Duration::from_secs(1));
    }

    #[test]
    fn r46_non_audio_file_is_rejected() {
        let dir = TempDir::new("text");
        let path = write(&dir, "notes.txt", b"this is not a sound, just words\n");
        assert!(read_wav_pcm16(&path).is_err());
        assert_eq!(crate::recognizer::wav_rms(&path), None);
    }

    #[test]
    fn r46_header_length_mismatch_is_rejected_both_ways() {
        let dir = TempDir::new("length");
        let base = wav(16000, 1, &tone(800));

        // Header says 800 frames, file holds fewer.
        let mut short = base.clone();
        short.truncate(base.len() - 101);
        let path_short = write(&dir, "short.wav", &short);
        assert!(read_wav_pcm16(&path_short).is_err());

        // Header says 800 frames, file holds extra unaccounted bytes.
        let mut extra = base.clone();
        extra.extend_from_slice(&[0xAB; 64]);
        let path_extra = write(&dir, "extra.wav", &extra);
        assert!(read_wav_pcm16(&path_extra).is_err());

        // RIFF header length says a different total size.
        let mut bad_riff = base.clone();
        let wrong = (base.len() as u32 - 8 - 4).to_le_bytes();
        bad_riff[4..8].copy_from_slice(&wrong);
        let path_riff = write(&dir, "bad-riff.wav", &bad_riff);
        assert!(read_wav_pcm16(&path_riff).is_err());
    }

    #[cfg(unix)]
    #[test]
    fn r46_bad_wav_never_reaches_stt_or_leaks_a_temp_file() {
        use std::os::unix::fs::PermissionsExt;

        let dir = TempDir::new("stt");
        let base = dir.path().display().to_string().replace('\'', "'\\''");
        let cli = dir.path().join("whisper-cli");
        let script = format!(
            "#!/bin/sh\necho called >> '{base}/invoked'\ncp \"$4\" '{base}/last.wav'\nprintf 'hello\\n'\n"
        );
        std::fs::write(&cli, script).unwrap();
        std::fs::set_permissions(&cli, std::fs::Permissions::from_mode(0o755)).unwrap();
        let model = write(&dir, "model.bin", b"model");
        let backend =
            crate::recognizer::WhisperRecognizer::from_paths(Some(cli.clone()), Some(model));
        assert!(backend.available());

        let bad_cases: Vec<(&str, Vec<u8>)> = vec![
            ("cut.wav", wav(16000, 1, &tone(1600))[..2000].to_vec()),
            ("rate1.wav", wav(1, 1, &tone(16))),
            ("empty.wav", Vec::new()),
            ("text.wav", b"RIFF not really a wave file at all".to_vec()),
            ("mismatch.wav", {
                let mut b = wav(16000, 1, &tone(800));
                b.extend_from_slice(&[1, 2, 3, 4, 5, 6, 7, 8]);
                b
            }),
        ];
        for (name, bytes) in &bad_cases {
            let path = write(&dir, name, bytes);
            assert!(
                backend.transcribe_with(&path, "en").is_err(),
                "{name} must be rejected before whisper"
            );
        }
        let huge = dir.path().join("200mb.wav");
        let mut huge_file = std::fs::File::create(&huge).unwrap();
        huge_file.write_all(&wav(16000, 1, &tone(16))[..44]).unwrap();
        huge_file.set_len(200 * 1024 * 1024).unwrap();
        drop(huge_file);
        assert!(backend.transcribe_with(&huge, "en").is_err());
        assert!(
            !dir.path().join("invoked").exists(),
            "whisper-cli must not run for bad input"
        );
        let stt_temp_dir = crate::recognizer::temp_capture_dir();
        let before: Vec<_> = std::fs::read_dir(&stt_temp_dir)
            .unwrap()
            .filter_map(Result::ok)
            .filter(|e| e.file_name().to_string_lossy().starts_with("stt-"))
            .map(|e| e.path())
            .collect();
        assert!(before.is_empty(), "bad input must not create a temp WAV");

        // A valid 48 kHz stereo clip is normalized to 16 kHz mono before STT.
        let stereo: Vec<i16> = vec![12000, 8000].repeat(4800);
        let good_path = write(&dir, "good.wav", &wav(48000, 2, &stereo));
        let text = backend.transcribe_with(&good_path, "en").unwrap();
        assert_eq!(text, "hello");
        assert!(dir.path().join("invoked").exists());
        let sent = std::fs::read(dir.path().join("last.wav")).unwrap();
        let parsed = parse_wav(&sent).unwrap();
        assert_eq!(parsed.rate, 16000);
        assert_eq!(parsed.channels, 1);
        assert_eq!(parsed.data.len(), 1600 * 2);
        let after: Vec<_> = std::fs::read_dir(&stt_temp_dir)
            .unwrap()
            .filter_map(Result::ok)
            .filter(|e| e.file_name().to_string_lossy().starts_with("stt-"))
            .map(|e| e.path())
            .collect();
        assert!(after.is_empty(), "the temp WAV must be deleted after STT");
    }

    fn padded_wav(total: usize) -> Vec<u8> {
        let mut b = wav(16000, 1, &tone(60 * 16000));
        let base = b.len();
        let pad = total - base - 8;
        b.extend_from_slice(b"JUNK");
        b.extend_from_slice(&(pad as u32).to_le_bytes());
        b.resize(total, 0);
        let riff = (total - 8) as u32;
        b[4..8].copy_from_slice(&riff.to_le_bytes());
        b
    }

    #[test]
    fn r48_huge_declared_lengths_and_short_data_are_rejected() {
        let dir = TempDir::new("r48-lengths");
        let mut huge_riff = wav(16000, 1, &tone(800));
        huge_riff[4..8].copy_from_slice(&u32::MAX.to_le_bytes());
        assert!(read_wav_pcm16(&write(&dir, "huge-riff.wav", &huge_riff)).is_err());

        let mut huge_data = wav(16000, 1, &tone(800));
        huge_data[40..44].copy_from_slice(&u32::MAX.to_le_bytes());
        assert!(read_wav_pcm16(&write(&dir, "huge-data.wav", &huge_data)).is_err());

        let short = wav(16000, 1, &tone(800));
        assert!(read_wav_pcm16(&write(&dir, "short.wav", &short[..1000])).is_err());
    }

    #[test]
    fn r48_16bit_header_with_8bit_framing_is_rejected() {
        let dir = TempDir::new("r48-framing");
        let mut bad_align = wav(16000, 1, &tone(800));
        bad_align[32..34].copy_from_slice(&1u16.to_le_bytes()); // block align 1
        assert!(read_wav_pcm16(&write(&dir, "align.wav", &bad_align)).is_err());

        let mut bad_rate = wav(16000, 1, &tone(800));
        bad_rate[28..32].copy_from_slice(&16000u32.to_le_bytes()); // 8-bit byte rate
        assert!(read_wav_pcm16(&write(&dir, "rate.wav", &bad_rate)).is_err());

        let mut bits8 = wav(16000, 1, &tone(800));
        bits8[34..36].copy_from_slice(&8u16.to_le_bytes());
        assert!(read_wav_pcm16(&write(&dir, "bits.wav", &bits8)).is_err());
    }

    #[test]
    fn r48_resample_cap_is_checked_before_output() {
        let exact = vec![0i16; 240_000]; // 60 s at 4 kHz
        assert_eq!(resample_mono_to_16k(&exact, 4000).unwrap().len(), MAX_OUTPUT_SAMPLES);
        let over = vec![0i16; 240_001]; // one frame over 60 s
        assert!(resample_mono_to_16k(&over, 4000).is_err());
        let tiny = vec![0i16; 1];
        assert!(resample_mono_to_16k(&tiny, MAX_SAMPLE_RATE).is_err());
    }

    #[test]
    fn r48_stereo_with_one_silent_channel_keeps_the_live_level() {
        let left_only: Vec<i16> = (0..800).flat_map(|_| [10000i16, 0i16]).collect();
        let left_raw_bytes = wav(16000, 2, &left_only);
        let left_raw = parse_wav(&left_raw_bytes).unwrap();
        let left_mono = decode_mono(&left_raw);
        assert!(left_mono.iter().all(|&s| s == 10000));

        let right_only: Vec<i16> = (0..800).flat_map(|_| [0i16, -10000i16]).collect();
        let right_raw_bytes = wav(16000, 2, &right_only);
        let right_raw = parse_wav(&right_raw_bytes).unwrap();
        let right_mono = decode_mono(&right_raw);
        assert!(right_mono.iter().all(|&s| s == -10000));

        let opposite: Vec<i16> = (0..800).flat_map(|_| [10000i16, -10000i16]).collect();
        let opp_raw_bytes = wav(16000, 2, &opposite);
        let opp_raw = parse_wav(&opp_raw_bytes).unwrap();
        assert!(decode_mono(&opp_raw).iter().all(|&s| s == 0));
    }

    #[test]
    fn r48_size_cap_exact_16mb_is_accepted_and_one_byte_over_is_rejected() {
        let dir = TempDir::new("r48-cap");
        let cap = MAX_WAV_BYTES as usize;
        let exact = padded_wav(cap);
        assert_eq!(exact.len(), cap);
        let samples = read_wav_pcm16(&write(&dir, "exact.wav", &exact)).unwrap();
        assert_eq!(samples.len(), 60 * 16000);

        let mut over_one = padded_wav(cap);
        over_one.push(0);
        assert_eq!(over_one.len(), cap + 1);
        let watch = Instant::now();
        assert!(read_wav_pcm16(&write(&dir, "over.wav", &over_one)).is_err());
        assert!(watch.elapsed() < Duration::from_secs(1));
    }

    #[test]
    fn r48_symlinks_fifos_and_dev_zero_do_not_hang_or_act_as_wav() {
        let dir = TempDir::new("r48-special");
        let good = write(&dir, "good.wav", &wav(16000, 1, &tone(1600)));
        let link = dir.path().join("link.wav");
        std::os::unix::fs::symlink(&good, &link).unwrap();
        assert_eq!(read_wav_pcm16(&link).unwrap().len(), 1600);

        let fifo = dir.path().join("pipe.wav");
        let status = std::process::Command::new("mkfifo")
            .arg(&fifo)
            .status()
            .unwrap();
        assert!(status.success());
        let link_fifo = dir.path().join("link-pipe.wav");
        std::os::unix::fs::symlink(&fifo, &link_fifo).unwrap();
        let link_zero = dir.path().join("link-zero.wav");
        std::os::unix::fs::symlink(Path::new("/dev/zero"), &link_zero).unwrap();

        let watch = Instant::now();
        assert!(read_wav_pcm16(&fifo).is_err());
        assert!(read_wav_pcm16(&link_fifo).is_err());
        assert!(read_wav_pcm16(Path::new("/dev/zero")).is_err());
        assert!(read_wav_pcm16(&link_zero).is_err());
        assert!(
            watch.elapsed() < Duration::from_secs(1),
            "special files must be rejected without blocking"
        );
    }

    #[test]
    fn r49_duplicate_fmt_chunk_is_rejected() {
        let one = wav(16000, 1, &tone(160));
        let data_len = one.len() - 44;
        let mut two = Vec::with_capacity(one.len() + 24);
        two.extend_from_slice(&one[0..12]);
        two.extend_from_slice(&one[12..36]);
        two.extend_from_slice(&one[12..36]);
        two.extend_from_slice(&one[36..]);
        let total = two.len() as u32;
        two[4..8].copy_from_slice(&(total - 8).to_le_bytes());
        two[64..68].copy_from_slice(&(data_len as u32).to_le_bytes());
        assert!(parse_wav(&two).is_err());
        let dir = TempDir::new("r49-dup-fmt");
        let path = write(&dir, "two-fmt.wav", &two);
        assert!(read_wav_pcm16(&path).is_err());
    }

    #[test]
    fn r52_duplicate_data_bad_bits_and_rate_bounds_reject() {
        let dir = TempDir::new("r52-wav");
        let one = wav(16000, 1, &tone(320));
        // Duplicate data chunk (append the same data chunk after the first).
        let mut dup_data = one.clone();
        dup_data.extend_from_slice(&one[36..]);
        let total = dup_data.len() as u32;
        dup_data[4..8].copy_from_slice(&(total - 8).to_le_bytes());
        assert!(read_wav_pcm16(&write(&dir, "dup-data.wav", &dup_data)).is_err());

        for bits in [8u16, 24, 32] {
            let mut bad = wav(16000, 1, &tone(320));
            bad[34..36].copy_from_slice(&bits.to_le_bytes());
            assert!(read_wav_pcm16(&write(&dir, &format!("bits-{bits}.wav"), &bad)).is_err());
        }
        for channels in [0u16, 3] {
            let bad = wav(16000, channels, &tone(320));
            assert!(read_wav_pcm16(&write(&dir, &format!("ch-{channels}.wav"), &bad)).is_err());
        }
        for rate in [3999u32, 192_001] {
            let bad = wav(rate, 1, &tone(320));
            assert!(read_wav_pcm16(&write(&dir, &format!("rate-{rate}.wav"), &bad)).is_err());
        }
        // Exact lower and upper bounds accept a short clip.
        assert!(read_wav_pcm16(&write(&dir, "r4000.wav", &wav(4000, 1, &tone(320)))).is_ok());
        assert!(read_wav_pcm16(&write(&dir, "r192k.wav", &wav(192_000, 1, &tone(320)))).is_ok());

        // Odd JUNK chunk needs its pad byte; full padded WAV parses.
        let base = wav(16000, 1, &tone(320));
        let mut odd = Vec::new();
        odd.extend_from_slice(&base[..12]);
        odd.extend_from_slice(b"JUNK");
        odd.extend_from_slice(&1u32.to_le_bytes());
        odd.extend_from_slice(&[0x41, 0]);
        odd.extend_from_slice(&base[12..]);
        let total = odd.len() as u32;
        odd[4..8].copy_from_slice(&(total - 8).to_le_bytes());
        assert_eq!(read_wav_pcm16(&write(&dir, "odd.wav", &odd)).unwrap().len(), 320);
        let cut = &odd[..odd.len() - 1];
        assert!(read_wav_pcm16(&write(&dir, "odd-cut.wav", cut)).is_err());

        // Hard link to a valid WAV is read like the original (size bounded).
        let good_path = write(&dir, "good.wav", &wav(16000, 1, &tone(320)));
        let hard = dir.path().join("hard.wav");
        std::fs::hard_link(&good_path, &hard).unwrap();
        assert_eq!(read_wav_pcm16(&hard).unwrap().len(), 320);
    }

    #[test]
    fn r48_two_threads_decode_the_same_file_and_no_temp_is_left() {
        let dir = TempDir::new("r48-threads");
        let path = write(&dir, "same.wav", &wav(16000, 1, &tone(1600)));
        let p1 = path.clone();
        let p2 = path.clone();
        let t1 = std::thread::spawn(move || read_wav_pcm16(&p1));
        let t2 = std::thread::spawn(move || read_wav_pcm16(&p2));
        let a = t1.join().unwrap().unwrap();
        let b = t2.join().unwrap().unwrap();
        assert_eq!(a, b);
        assert_eq!(a.len(), 1600);

        // Two temp WAV guards made at once have distinct paths and both remove
        // themselves when dropped.
        let g1 = write_stt_temp_wav(&a).unwrap();
        let g2 = write_stt_temp_wav(&b).unwrap();
        let p1 = g1.path().to_path_buf();
        let p2 = g2.path().to_path_buf();
        assert_ne!(p1, p2);
        drop(g1);
        drop(g2);
        assert!(!p1.exists());
        assert!(!p2.exists());
    }
    #[cfg(unix)]
    #[test]
    fn r55_stt_temp_wav_is_private_and_removed_on_drop() {
        use std::os::unix::fs::PermissionsExt;
        let samples = vec![0i16; 1600];
        let guard = write_stt_temp_wav(&samples).unwrap();
        let path = guard.path().to_path_buf();
        assert_eq!(std::fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);
        let dir = path.parent().unwrap();
        assert_eq!(std::fs::metadata(dir).unwrap().permissions().mode() & 0o777, 0o700);
        drop(guard);
        assert!(!path.exists(), "STT temp wav must be deleted after use");
    }

}
