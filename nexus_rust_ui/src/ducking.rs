//! Music ducking while Nexus speaks on the PC.
//!
//! When Nexus starts to speak, the current playback level fades down over
//! about half a second, holds while Nexus speaks, then fades back after.
//! It never drops to zero: the floor is [DUCK_FLOOR], so this is a duck, not
//! a hard stop. The curve is pure and tested; the audio device stays behind
//! [`AudioBackend`], with a Linux (PipeWire/PulseAudio) backend and stubs for
//! other systems.

use std::path::Path;
use std::sync::Arc;
use std::time::{Duration, Instant};

/// Length of each fade, down and back up.
pub const DUCK_FADE: Duration = Duration::from_millis(500);
/// Lowest level during speech: 25% of the music volume, never zero.
pub const DUCK_FLOOR: f32 = 0.25;

/// The audio device seam. `level` is 0.0..=1.0 relative to normal playback.
pub trait AudioBackend: Send + Sync {
    fn set_duck_level(&self, level: f32) -> Result<(), String>;
    /// True when this backend can play a wav file on the default output.
    fn has_playback(&self) -> bool {
        false
    }
    /// Plays a wav file and waits until it finishes.
    fn play_and_wait(&self, _path: &Path) -> Result<(), String> {
        Err("playback not supported".to_string())
    }
    /// Stops any playback started by [`AudioBackend::play_and_wait`].
    fn stop_playback(&self) {}
}

/// Backend that does nothing, for tests and systems without audio support.
pub struct NullAudio;
impl AudioBackend for NullAudio {
    fn set_duck_level(&self, _level: f32) -> Result<(), String> {
        Ok(())
    }
}

/// Pure ducking curve. `down_ms` is the time since Nexus started speaking,
/// `up_ms` the time since Nexus stopped.
pub fn duck_level(down_ms: u64, up_ms: u64) -> f32 {
    let fade = DUCK_FADE.as_millis() as f32;
    let target = if down_ms < DUCK_FADE.as_millis() as u64 {
        let p = (down_ms as f32 / fade).clamp(0.0, 1.0);
        1.0 - (1.0 - DUCK_FLOOR) * p
    } else if up_ms == 0 && down_ms > 0 {
        DUCK_FLOOR
    } else {
        let p = (up_ms as f32 / fade).clamp(0.0, 1.0);
        DUCK_FLOOR + (1.0 - DUCK_FLOOR) * p
    };
    target.clamp(DUCK_FLOOR, 1.0)
}

enum Phase {
    Idle,
    Speaking {
        started: Instant,
    },
    Released {
        started: Instant,
    },
}

/// State machine that drives the fade down and back up.
pub struct VoiceDuck {
    backend: Arc<dyn AudioBackend>,
    phase: Phase,
    last_level: f32,
}

impl VoiceDuck {
    pub fn new(backend: Arc<dyn AudioBackend>) -> Self {
        Self {
            backend,
            phase: Phase::Idle,
            last_level: 1.0,
        }
    }

    /// Nexus just started to speak: start fading the music down.
    pub fn begin(&mut self, now: Instant) {
        self.phase = Phase::Speaking { started: now };
        self.apply(now);
    }

    /// Nexus finished speaking: fade the music back up.
    pub fn end(&mut self, now: Instant) {
        if matches!(self.phase, Phase::Speaking { .. }) {
            self.phase = Phase::Released { started: now };
            self.apply(now);
        }
    }

    /// Current level at `now`.
    pub fn level(&self, now: Instant) -> f32 {
        match self.phase {
            Phase::Idle => 1.0,
            Phase::Speaking { started } => {
                duck_level(now.saturating_duration_since(started).as_millis() as u64, 0)
            }
            Phase::Released { started } => {
                let up = now.saturating_duration_since(started).as_millis() as u64;
                let base = duck_level(u64::MAX, up);
                base
            }
        }
    }

    /// Advances the curve. Returns true while a fade is still running.
    pub fn tick(&mut self, now: Instant) -> bool {
        let active = match self.phase {
            Phase::Idle => false,
            Phase::Speaking { started } => now.saturating_duration_since(started) < DUCK_FADE,
            Phase::Released { started } => {
                let elapsed = now.saturating_duration_since(started);
                if elapsed >= DUCK_FADE {
                    self.phase = Phase::Idle;
                    false
                } else {
                    true
                }
            }
        };
        self.apply(now);
        active
    }

    fn apply(&mut self, now: Instant) {
        let level = self.level(now);
        if (level - self.last_level).abs() > 0.001 || (level >= 1.0 && self.last_level < 1.0) {
            let _ = self.backend.set_duck_level(level);
            self.last_level = level;
        }
    }
}

#[cfg(target_os = "linux")]
mod platform {
    use super::AudioBackend;
    use std::process::Command;
    use std::sync::Mutex;

    /// Linux audio through PipeWire (`wpctl`) or PulseAudio (`pactl`), whichever
    /// is installed. It changes only the default sink volume, keeps the base
    /// volume the first time Nexus ducks, and restores it when the level is 1.0.
    pub struct LinuxAudio {
        base: Mutex<Option<f32>>,
        play_pid: Mutex<Option<u32>>,
    }

    impl LinuxAudio {
        pub fn new() -> Self {
            Self {
                base: Mutex::new(None),
                play_pid: Mutex::new(None),
            }
        }
    }

    /// First installed audio player, in order: pw-play, paplay, aplay, mpv.
    fn player_command() -> Option<(&'static str, &'static [&'static str])> {
        [
            ("pw-play", &[][..]),
            ("paplay", &[][..]),
            ("aplay", &["-q"][..]),
            ("mpv", &["--no-video", "--really-quiet"][..]),
        ]
        .into_iter()
        .find(|(name, _)| have(name))
    }

    fn have(cmd: &str) -> bool {
        std::env::var("PATH")
            .unwrap_or_default()
            .split(':')
            .any(|dir| std::path::Path::new(dir).join(cmd).is_file())
    }

    fn read_wpctl_volume() -> Option<f32> {
        let output = Command::new("wpctl")
            .args(["get-volume", "@DEFAULT_AUDIO_SINK@"])
            .output()
            .ok()?;
        let text = String::from_utf8_lossy(&output.stdout);
        // "Volume: 0.50" (possibly followed by " [MUTED]").
        text.split_whitespace()
            .nth(1)
            .and_then(|v| v.parse::<f32>().ok())
    }

    fn read_pactl_volume() -> Option<f32> {
        let output = Command::new("pactl")
            .args(["get-sink-volume", "@DEFAULT_SINK@"])
            .output()
            .ok()?;
        let text = String::from_utf8_lossy(&output.stdout);
        // "/ 45%" or "/ 45 %"
        for token in text.split_whitespace() {
            if let Some(pct) = token.trim_end_matches('%').parse::<f32>().ok() {
                return Some((pct / 100.0).clamp(0.0, 1.5));
            }
        }
        None
    }

    impl AudioBackend for LinuxAudio {
        fn has_playback(&self) -> bool {
            player_command().is_some()
        }

        fn play_and_wait(&self, path: &std::path::Path) -> Result<(), String> {
            let (cmd, args) = player_command().ok_or_else(|| "no audio player found".to_string())?;
            let mut child = Command::new(cmd)
                .args(args)
                .arg(path)
                .stdin(std::process::Stdio::null())
                .stdout(std::process::Stdio::null())
                .stderr(std::process::Stdio::null())
                .spawn()
                .map_err(|error| format!("could not start {cmd}: {error}"))?;
            let pid = child.id();
            *self.play_pid.lock().unwrap() = Some(pid);
            let status = child.wait();
            let mut guard = self.play_pid.lock().unwrap();
            if *guard == Some(pid) {
                *guard = None;
            }
            match status {
                Ok(status) if status.success() => Ok(()),
                Ok(status) => Err(format!("{cmd} exited with {status}")),
                Err(error) => Err(format!("{cmd} failed: {error}")),
            }
        }

        fn stop_playback(&self) {
            if let Some(pid) = self.play_pid.lock().unwrap().take() {
                let _ = Command::new("kill").arg(pid.to_string()).status();
            }
        }

        fn set_duck_level(&self, level: f32) -> Result<(), String> {
            let level = level.clamp(super::DUCK_FLOOR, 1.0);
            let mut base_guard = self.base.lock().unwrap();
            let base = match *base_guard {
                Some(base) => base,
                None => {
                    let found = if have("wpctl") {
                        read_wpctl_volume()
                    } else {
                        None
                    }
                    .or_else(|| if have("pactl") { read_pactl_volume() } else { None })
                    .unwrap_or(1.0);
                    *base_guard = Some(found);
                    found
                }
            };
            let target = (base * level).clamp(0.0, 1.5);
            if have("wpctl") {
                let status = Command::new("wpctl")
                    .args([
                        "set-volume",
                        "@DEFAULT_AUDIO_SINK@",
                        &format!("{target:.3}"),
                    ])
                    .status();
                if status.map(|s| s.success()).unwrap_or(false) {
                    if level >= 0.999 {
                        *base_guard = None;
                    }
                    return Ok(());
                }
            }
            if have("pactl") {
                let pct = (target * 100.0).round() as i32;
                let status = Command::new("pactl")
                    .args(["set-sink-volume", "@DEFAULT_SINK@", &format!("{pct}%")])
                    .status();
                if status.map(|s| s.success()).unwrap_or(false) {
                    if level >= 0.999 {
                        *base_guard = None;
                    }
                    return Ok(());
                }
            }
            Ok(())
        }
    }
}

#[cfg(target_os = "linux")]
pub fn default_backend() -> Arc<dyn AudioBackend> {
    Arc::new(platform::LinuxAudio::new())
}

#[cfg(not(target_os = "linux"))]
pub fn default_backend() -> Arc<dyn AudioBackend> {
    Arc::new(NullAudio)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    struct FakeAudio {
        levels: Mutex<Vec<f32>>,
    }

    impl AudioBackend for FakeAudio {
        fn set_duck_level(&self, level: f32) -> Result<(), String> {
            self.levels.lock().unwrap().push(level);
            Ok(())
        }
    }

    #[test]
    fn ducking_curve_fades_down_over_half_a_second_and_back() {
        assert_eq!(duck_level(0, 0), 1.0);
        let quarter = duck_level(250, 0);
        assert!(quarter < 0.75 && quarter > 0.5, "{quarter}");
        assert_eq!(duck_level(500, 0), DUCK_FLOOR);
        assert_eq!(duck_level(700, 0), DUCK_FLOOR);
        // Back up after speaking: starts at floor, returns to 1 over 500 ms.
        assert_eq!(duck_level(u64::MAX, 0), DUCK_FLOOR);
        let rising = duck_level(u64::MAX, 250);
        assert!(rising > DUCK_FLOOR && rising < 1.0, "{rising}");
        assert_eq!(duck_level(u64::MAX, 500), 1.0);
        assert_eq!(duck_level(u64::MAX, 900), 1.0);
        // Never a hard stop (never zero) at any point on the curve.
        for ms in (0..=700).step_by(25) {
            assert!(duck_level(ms, 0) >= DUCK_FLOOR);
            assert!(duck_level(u64::MAX, ms) >= DUCK_FLOOR);
        }
    }

    #[test]
    fn voice_duck_applies_a_smooth_ramp_not_a_hard_stop() {
        let fake = Arc::new(FakeAudio {
            levels: Mutex::new(Vec::new()),
        });
        let mut duck = VoiceDuck::new(fake.clone());
        let t0 = Instant::now();
        duck.begin(t0);
        assert_eq!(duck.level(t0), 1.0);
        assert!(duck.tick(t0 + Duration::from_millis(250)));
        assert!(duck.level(t0 + Duration::from_millis(250)) < 0.8);
        assert!(!duck.tick(t0 + Duration::from_millis(600)));
        assert_eq!(duck.level(t0 + Duration::from_millis(600)), DUCK_FLOOR);

        duck.end(t0 + Duration::from_millis(1000));
        duck.tick(t0 + Duration::from_millis(1250));
        assert!(duck.level(t0 + Duration::from_millis(1250)) > DUCK_FLOOR);
        duck.tick(t0 + Duration::from_millis(1600));
        assert_eq!(duck.level(t0 + Duration::from_millis(1600)), 1.0);

        let levels = fake.levels.lock().unwrap().clone();
        assert!(levels.len() >= 3, "expected several ramp steps: {levels:?}");
        assert!(levels.iter().all(|l| *l >= DUCK_FLOOR), "{levels:?}");
        // The first applied ramp step is already quieter but far above zero.
        assert!(levels[0] > 0.5, "{levels:?}");
    }
}
