//! Typed PC commands and the "Did you mean" offer.
//!
//! [`command_router::route`] runs first, exactly as before. When the typed line
//! is not an exact command but is one small typo away from one, the PC asks the
//! same question the phone asks:
//!
//! `I don't understand "<text>". Did you mean "<meaning>"?`
//!
//! Nothing runs until the next typed line is a yes. A no (or cancel) clears
//! the offer. A line that is too far from every command goes to the model,
//! exactly as before. The state machine is pure so the test below runs the
//! exact path the app uses.

use std::time::{Duration, Instant};

use crate::command_router::{self, Command};

/// Longest typed line the local command gate will inspect. Anything longer
/// goes to the model without a fuzzy search (which would be quadratic).
const MAX_TYPED_INPUT_CHARS: usize = 512;
/// A "Did you mean" offer is valid while the user reads it, and no longer.
const OFFER_TTL: Duration = Duration::from_secs(120);

#[derive(Clone, Debug, PartialEq)]
struct PendingOffer {
    suggestion: String,
    command: Command,
    created_at: Instant,
    expires_at: Instant,
}

#[derive(Clone, Debug, PartialEq)]
pub enum TypedAction {
    /// Run this desktop command now. The string is the canonical line to show.
    Run { command: Command, line: String },
    /// Ask the offer question and wait for yes or no.
    Ask { question: String },
    /// The user said no to the offer.
    Cancel { reply: String },
    /// Not a desktop command: send the line to the model.
    None,
}

/// The typed input path for desktop commands. One gate lives in `NexusApp`.
#[derive(Default)]
pub struct TypedCommandGate {
    pending: Option<PendingOffer>,
}

impl TypedCommandGate {
    pub fn handle(&mut self, raw: &str) -> TypedAction {
        self.handle_at(raw, Instant::now())
    }

    /// The same state machine with an explicit clock, so tests can expire an
    /// offer without waiting two minutes.
    pub fn handle_at(&mut self, raw: &str, now: Instant) -> TypedAction {
        // Control characters (including newlines), zero-width/bidi overrides,
        // homoglyphs and other non-ASCII text must never reach the local router
        // or the fuzzy offer. A very long line is left to the model untouched.
        if raw.chars().count() > MAX_TYPED_INPUT_CHARS
            || raw.chars().any(|c| !c.is_ascii() || c.is_control())
        {
            self.pending = None;
            return TypedAction::None;
        }
        let input = raw.trim();
        if input.is_empty() {
            return TypedAction::None;
        }
        let lower = input
            .trim_end_matches(['.', '?', '!'])
            .to_ascii_lowercase();
        if let Some(pending) = self.pending.take() {
            if now >= pending.created_at && now < pending.expires_at {
                if is_yes(&lower) {
                    return TypedAction::Run {
                        command: pending.command,
                        line: pending.suggestion,
                    };
                }
                if is_no(&lower) {
                    return TypedAction::Cancel {
                        reply: "Okay.".to_string(),
                    };
                }
            }
            // Any other line (or an expired offer) abandons the offer and is
            // handled normally below.
        }
        if let Some(command) = command_router::route(input) {
            return TypedAction::Run {
                command,
                line: input.to_string(),
            };
        }
        if let Some(suggestion) = closest_command(input) {
            if let Some(command) = command_router::route(&suggestion) {
                let question = format!(
                    "I don't understand \"{input}\". Did you mean \"{suggestion}\"? Reply yes to run it, or no to cancel."
                );
                self.pending = Some(PendingOffer {
                    suggestion: suggestion.clone(),
                    command: command.clone(),
                    created_at: now,
                    expires_at: now + OFFER_TTL,
                });
                return TypedAction::Ask { question };
            }
        }
        TypedAction::None
    }

    pub fn pending_suggestion(&self) -> Option<&str> {
        self.pending_suggestion_at(Instant::now())
    }

    pub fn pending_suggestion_at(&self, now: Instant) -> Option<&str> {
        self.pending
            .as_ref()
            .filter(|p| now >= p.created_at && now < p.expires_at)
            .map(|p| p.suggestion.as_str())
    }
}

fn is_yes(word: &str) -> bool {
    matches!(
        word,
        "yes" | "yep" | "yeah" | "sure" | "ok" | "okay" | "y" | "do it" | "go ahead"
    )
}

fn is_no(word: &str) -> bool {
    matches!(word, "no" | "nope" | "cancel" | "stop" | "n" | "never mind" | "nevermind")
}

/// A command one small typo away from [input], or None.
fn closest_command(input: &str) -> Option<String> {
    let clean = input.trim().trim_end_matches(['.', '?', '!']);
    let words: Vec<&str> = clean.split_whitespace().collect();
    let first = words.first()?;
    let rest = words[1..].join(" ");
    if !first.chars().all(|c| c.is_ascii_alphabetic()) {
        // A digit or symbol that stands in for a letter ("0pen") is a lookalike,
        // not a typo, and never becomes an offer.
        return None;
    }
    let first_lower = first.to_ascii_lowercase();

    const VERBS: [&str; 7] = ["scroll", "open", "click", "find", "type", "stop", "cancel"];
    let matched_verb = if VERBS.contains(&first_lower.as_str()) {
        first_lower.clone()
    } else {
        let mut best: Option<(usize, &str)> = None;
        for verb in VERBS {
            let d = edit_distance(&first_lower, verb);
            // Two edits covers swapped letters ("opne", "clik") and a typo
            // in a longer verb; short verbs get one edit only.
            let limit = if verb.len() <= 3 { 1 } else { 2 };
            if d <= limit && best.map_or(true, |(bd, _)| d < bd) {
                best = Some((d, verb));
            }
        }
        best?.1.to_string()
    };

    match matched_verb.as_str() {
        "stop" | "cancel" => {
            if rest.is_empty() || matches!(rest.to_ascii_lowercase().as_str(), "now" | "action" | "it")
            {
                Some(matched_verb)
            } else {
                None
            }
        }
        "scroll" => {
            if rest.is_empty() {
                return None;
            }
            // Repair the direction word, keeping any target phrase unchanged.
            let words: Vec<&str> = rest.split_whitespace().collect();
            if let Some(last) = words.last() {
                let last_lower = last.to_ascii_lowercase();
                let direction = ["up", "down", "top", "bottom"]
                    .into_iter()
                    .find(|d| {
                        last_lower == *d
                            || (edit_distance(&last_lower, d) <= 1 && last_lower.len() >= 2)
                    });
                if let Some(d) = direction {
                    let mut fixed: Vec<String> =
                        words[..words.len() - 1].iter().map(|w| w.to_string()).collect();
                    fixed.push(d.to_string());
                    let candidate = format!("scroll {}", fixed.join(" "));
                    if candidate != clean {
                        return command_router::route(&candidate).map(|_| candidate);
                    }
                }
            }
            None
        }
        verb => {
            if rest.is_empty() && verb != "stop" && verb != "cancel" {
                // "opne" alone is too little to know what to open.
                return None;
            }
            if verb == first_lower && rest.is_empty() {
                return None;
            }
            Some(if rest.is_empty() {
                verb.to_string()
            } else {
                format!("{verb} {rest}")
            })
        }
    }
}

fn edit_distance(a: &str, b: &str) -> usize {
    let a: Vec<char> = a.chars().collect();
    let b: Vec<char> = b.chars().collect();
    let mut prev: Vec<usize> = (0..=b.len()).collect();
    let mut cur = vec![0; b.len() + 1];
    for (i, ca) in a.iter().enumerate() {
        cur[0] = i + 1;
        for (j, cb) in b.iter().enumerate() {
            let cost = if ca == cb { 0 } else { 1 };
            cur[j + 1] = (prev[j + 1] + 1).min(cur[j] + 1).min(prev[j] + cost);
        }
        std::mem::swap(&mut prev, &mut cur);
    }
    prev[b.len()]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn typo_offers_the_phone_wording_and_yes_runs_the_offered_command() {
        let mut gate = TypedCommandGate::default();
        let ask = gate.handle("opne chrome");
        let TypedAction::Ask { question } = &ask else {
            panic!("expected an offer, got {ask:?}");
        };
        assert!(question.contains("I don't understand \"opne chrome\"."));
        assert!(question.contains("Did you mean \"open chrome\"?"));
        assert_eq!(gate.pending_suggestion(), Some("open chrome"));

        // Nothing has run yet; yes is the next typed line.
        let answer = gate.handle("yes");
        let TypedAction::Run { command, line } = answer else {
            panic!("expected yes to run the offer, got {answer:?}");
        };
        assert_eq!(line, "open chrome");
        assert_eq!(command, Command::Open { app: "chrome".into() });
        assert_eq!(gate.pending_suggestion(), None);
    }

    #[test]
    fn no_clears_the_offer_and_other_text_is_not_hijacked() {
        let mut gate = TypedCommandGate::default();
        assert!(matches!(gate.handle("scrol up"), TypedAction::Ask { .. }));
        assert!(matches!(
            gate.handle("no"),
            TypedAction::Cancel { .. }
        ));
        assert_eq!(gate.pending_suggestion(), None);

        let mut fresh = TypedCommandGate::default();
        assert!(matches!(fresh.handle("scroll upp"), TypedAction::Ask { .. }));
        let TypedAction::Run { command, .. } = fresh.handle("yes") else {
            panic!("expected run");
        };
        assert!(matches!(command, Command::Scroll { ticks, .. } if ticks < 0));

        // A different request abandons the offer rather than a later yes running it.
        let mut g = TypedCommandGate::default();
        assert!(matches!(g.handle("clik send"), TypedAction::Ask { .. }));
        assert_eq!(g.handle("what is the weather"), TypedAction::None);
        assert_eq!(g.handle("yes"), TypedAction::None);
    }

    #[test]
    fn far_text_goes_to_the_model_without_asking() {
        let mut gate = TypedCommandGate::default();
        assert_eq!(gate.handle("blorptastic zindle"), TypedAction::None);
        assert_eq!(gate.handle("write me a poem"), TypedAction::None);
        assert_eq!(gate.handle("open"), TypedAction::None);
        assert_eq!(gate.handle("scroll sideways"), TypedAction::None);
    }

    #[test]
    fn exact_commands_still_run_without_a_question() {
        let mut gate = TypedCommandGate::default();
        let action = gate.handle("open firefox");
        assert_eq!(
            action,
            TypedAction::Run {
                command: Command::Open { app: "firefox".into() },
                line: "open firefox".into(),
            }
        );
    }

    #[test]
    fn r48_lookalike_hidden_newline_and_long_text_never_ask_or_run() {
        let cases = [
            "оpen chrome",          // Cyrillic o
            "οpen chrome",          // Greek o
            "0pen chrome",          // digit zero
            "opne\u{200b} chrome",  // zero-width space
            "op\u{202e}en chrome",  // right-to-left override
            "open\u{2066} chrome",  // left-to-right isolate
            "open\nchrome",         // command split across two lines
            "scroll\r\ndown",
            "open\tchrome",
            "opne\u{feff} chrome",  // byte-order mark
            "ｏｐｅｎ chrome",       // fullwidth letters
        ];
        for case in cases {
            let mut gate = TypedCommandGate::default();
            assert_eq!(gate.handle(case), TypedAction::None, "{case:?}");
            assert_eq!(gate.pending_suggestion(), None, "{case:?}");
        }
        let long = format!("open {}", "x".repeat(100_000));
        let mut gate = TypedCommandGate::default();
        assert_eq!(gate.handle(&long), TypedAction::None);
        // A hidden character also breaks a waiting offer rather than answering it.
        let mut waiting = TypedCommandGate::default();
        assert!(matches!(waiting.handle("opne chrome"), TypedAction::Ask { .. }));
        assert_eq!(waiting.handle("yes\u{200b}"), TypedAction::None);
        assert_eq!(waiting.pending_suggestion(), None);
    }

    #[test]
    fn r52_common_hostile_inputs_are_refused_at_the_512_bound() {
        let mut gate = TypedCommandGate::default();
        for bad in [
            "open\u{200b}chrome",
            "op\u{202e}en chrome",
            "open\u{2066}chrome\u{2069}",
            "open\u{feff}chrome",
            "open\nchrome",
            "open\u{0007}chrome",
            "\u{043e}pen chrome",
            "\u{ff4f}\u{ff50}\u{ff45}\u{ff4e} chrome",
            "0pen chrome",
            "opne\u{0131} chrome",
        ] {
            assert_eq!(gate.handle(bad), TypedAction::None, "{bad:?}");
        }
        // Exact 512 ASCII chars is inspected; 513 is not.
        let edge = format!("open {}", "a".repeat(507));
        assert_eq!(edge.chars().count(), 512);
        assert!(matches!(gate.handle(&edge), TypedAction::Run { .. }));
        let over = format!("open {}", "a".repeat(508));
        assert_eq!(over.chars().count(), 513);
        assert_eq!(gate.handle(&over), TypedAction::None);
        // Legitimate ASCII typo still offers.
        assert!(matches!(gate.handle("opne chrome"), TypedAction::Ask { .. }));
    }

    #[test]
    fn r48_yes_needs_a_live_matching_offer() {
        // A yes with nothing waiting is not a command.
        let mut empty = TypedCommandGate::default();
        assert_eq!(empty.handle("yes"), TypedAction::None);

        // An expired offer never runs, even for yes.
        let base = Instant::now();
        let mut expired = TypedCommandGate::default();
        assert!(matches!(
            expired.handle_at("opne chrome", base),
            TypedAction::Ask { .. }
        ));
        assert_eq!(
            expired.handle_at("yes", base + OFFER_TTL + Duration::from_secs(1)),
            TypedAction::None
        );
        assert_eq!(expired.pending_suggestion_at(base), None);

        // 119 s is still live: yes runs the offer.
        let mut live = TypedCommandGate::default();
        assert!(matches!(
            live.handle_at("opne chrome", base),
            TypedAction::Ask { .. }
        ));
        assert_eq!(
            live.handle_at("yes", base + Duration::from_secs(119)),
            TypedAction::Run {
                command: Command::Open {
                    app: "chrome".to_string(),
                },
                line: "open chrome".to_string(),
            }
        );

        // 119.99 s is still live; exactly 120.000 s is expired.
        let mut almost = TypedCommandGate::default();
        assert!(matches!(
            almost.handle_at("opne chrome", base),
            TypedAction::Ask { .. }
        ));
        let just_before = base + Duration::from_millis(119_990);
        assert!(matches!(
            almost.handle_at("yes", just_before),
            TypedAction::Run { .. }
        ));
        let mut exact = TypedCommandGate::default();
        assert!(matches!(
            exact.handle_at("opne chrome", base),
            TypedAction::Ask { .. }
        ));
        assert_eq!(
            exact.handle_at("yes", base + OFFER_TTL),
            TypedAction::None
        );
        // A clock jump backwards cannot revive an expired offer.
        let mut backwards = TypedCommandGate::default();
        assert!(matches!(
            backwards.handle_at("opne chrome", base),
            TypedAction::Ask { .. }
        ));
        assert_eq!(backwards.handle_at("yes", base - Duration::from_secs(10)), TypedAction::None);
        assert_eq!(backwards.pending_suggestion_at(base - Duration::from_secs(10)), None);
        assert_eq!(backwards.handle_at("yes", base + Duration::from_secs(130)), TypedAction::None);
        assert_eq!(backwards.handle_at("yes", base + Duration::from_secs(10)), TypedAction::None);

        // 121 s is over: yes is ignored and the offer is gone.
        let mut late = TypedCommandGate::default();
        assert!(matches!(
            late.handle_at("opne chrome", base),
            TypedAction::Ask { .. }
        ));
        assert_eq!(
            late.handle_at("yes", base + OFFER_TTL + Duration::from_secs(1)),
            TypedAction::None
        );
        assert_eq!(late.pending_suggestion_at(base + Duration::from_secs(121)), None);

        // Two offers in a row: the second replaces the first, and yes runs only
        // the second.
        let mut twice = TypedCommandGate::default();
        assert!(matches!(
            twice.handle_at("opne chrome", base),
            TypedAction::Ask { .. }
        ));
        assert!(matches!(
            twice.handle_at("opne firefox", base),
            TypedAction::Ask { .. }
        ));
        assert_eq!(twice.pending_suggestion_at(base), Some("open firefox"));
        let TypedAction::Run { command, line } = twice.handle_at("yes", base) else {
            panic!("expected second offer to run");
        };
        assert_eq!(line, "open firefox");
        assert_eq!(command, Command::Open { app: "firefox".into() });
        // A second yes has no offer left.
        assert_eq!(twice.handle_at("yes", base), TypedAction::None);
    }
}
