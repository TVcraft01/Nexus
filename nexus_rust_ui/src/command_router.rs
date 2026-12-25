//! Turns a short typed command into a desktop action and decides its safety.
//!
//! This module is pure: no compositor, no pointer, no OCR. It answers three
//! questions only: is this text a command ([`route`]); is the action safe to
//! run now, must it ask first, or is it refused ([`check`]); and what does a
//! matched on-screen label mean for safety ([`label_verdict`]).

use crate::desktop::WindowTarget;

/// A fixed amount of wheel notches per scroll command.
pub const SCROLL_TICKS: i32 = 5;

#[derive(Clone, Debug, PartialEq)]
pub enum Command {
    /// Positive ticks scroll down, negative scroll up.
    Scroll { ticks: i32, target: WindowTarget },
    /// Scroll the target window all the way to its top edge.
    ScrollTop { target: WindowTarget },
    /// Scroll the target window all the way to its bottom edge.
    ScrollBottom { target: WindowTarget },
    Open { app: String },
    /// `text` is the control label to find. Empty text means click the named
    /// window itself (its safe uncovered centre).
    Click { text: String, target: WindowTarget },
    Find { text: String, target: WindowTarget },
    Type { text: String, target: WindowTarget },
    Stop,
}

#[derive(Clone, Debug, PartialEq)]
pub enum Verdict {
    /// Run now, no question.
    Safe,
    /// Ask first with the Allow / Deny card; the text is the reason shown.
    NeedsAllow(String),
    /// Never done; the text is the reason shown.
    Forbidden(String),
}

/// Parse one line of typed text. Anything that is not one of the supported
/// commands returns `None`, so the normal model path handles it.
pub fn route(input: &str) -> Option<Command> {
    let input = input.trim().trim_end_matches(['.', '?', '!']);
    let words: Vec<&str> = input.split_whitespace().collect();
    let first = words.first()?.to_ascii_lowercase();
    let rest = words[1..].join(" ");
    match first.as_str() {
        "stop" | "cancel" => {
            let tail = rest.to_ascii_lowercase();
            if tail.is_empty() || tail == "now" || tail == "action" || tail == "it" {
                Some(Command::Stop)
            } else {
                None
            }
        }
        "scroll" if !rest.is_empty() => {
            let (body, target) = extract_target(&rest);
            let lower = body.to_ascii_lowercase();
            let trimmed = lower.trim();
            let direction = if let Some(rest) = trimmed.strip_prefix("the window") {
                rest.trim()
            } else if let Some(rest) = trimmed.strip_prefix("window") {
                rest.trim()
            } else {
                trimmed
            };
            // Accept the short spoken and typed forms of top and bottom.
            let direction = direction
                .strip_prefix("to the ")
                .or_else(|| direction.strip_prefix("to "))
                .unwrap_or(direction)
                .trim();
            match direction {
                "up" => Some(Command::Scroll { ticks: -SCROLL_TICKS, target }),
                "down" | "" => Some(Command::Scroll { ticks: SCROLL_TICKS, target }),
                "top" | "the top" => Some(Command::ScrollTop { target }),
                "bottom" | "the bottom" => Some(Command::ScrollBottom { target }),
                _ => None,
            }
        }
        "open" if !rest.is_empty() => Some(Command::Open { app: rest }),
        "click" if !rest.is_empty() => {
            let (body, target) = extract_target(&rest);
            Some(Command::Click { text: clean_label(&body), target })
        }
        "find" if !rest.is_empty() => {
            let (body, target) = extract_target(&rest);
            Some(Command::Find { text: clean_label(&body), target })
        }
        "type" if !rest.is_empty() => {
            let (body, target) = extract_target(&rest);
            Some(Command::Type { text: body.trim().to_string(), target })
        }
        _ => None,
    }
}

/// Splits a trailing target phrase from the action's own words:
///
/// - `the button on the other desktop` -> (`the button`, OtherWorkspace)
/// - `the button on workspace 3` -> (`the button`, Workspace("3"))
/// - `the button in the Firefox window` -> (`the button`, Window("Firefox"))
/// - `window Firefox` / `Firefox window` -> (``, Window("Firefox"))
fn extract_target(rest: &str) -> (String, WindowTarget) {
    let body = rest.trim();
    let lower = body.to_ascii_lowercase();
    for marker in [
        " on the other desktop",
        " on another desktop",
        " on the other workspace",
        " on another workspace",
        " on the other screen",
    ] {
        if lower.ends_with(marker) {
            let head = &body[..body.len() - marker.len()];
            return (head.trim().to_string(), WindowTarget::OtherWorkspace);
        }
    }
    let marker = " on workspace ";
    if let Some(pos) = lower.rfind(marker) {
        let tail = body[pos + marker.len()..].trim();
        if !tail.is_empty() && !tail.chars().any(char::is_whitespace) {
            return (
                body[..pos].trim().to_string(),
                WindowTarget::Workspace(tail.to_ascii_lowercase()),
            );
        }
    }
    if let Some(pos) = lower.rfind(" in ") {
        let tail = body[pos + 4..].trim();
        let name = strip_article(&strip_window_word(tail));
        if !name.is_empty() {
            return (body[..pos].trim().to_string(), WindowTarget::Window(name.to_string()));
        }
    }
    if lower.ends_with(" window") {
        let name = strip_article(&strip_window_word(body));
        if !name.is_empty() {
            return (String::new(), WindowTarget::Window(name.to_string()));
        }
    }
    if let Some(tail) = lower.strip_prefix("window ") {
        let original_tail = &body[body.len() - tail.len()..];
        let name = strip_article(original_tail.trim());
        if !name.is_empty() {
            return (String::new(), WindowTarget::Window(name.to_string()));
        }
    }
    (body.to_string(), WindowTarget::Active)
}

fn strip_article(text: &str) -> String {
    let trimmed = text.trim();
    let lower = trimmed.to_ascii_lowercase();
    for prefix in ["the ", "a ", "an "] {
        if lower.starts_with(prefix) {
            let rest = trimmed[prefix.len()..].trim();
            if !rest.is_empty() {
                return rest.to_string();
            }
        }
    }
    trimmed.to_string()
}

fn strip_window_word(text: &str) -> String {
    let trimmed = text.trim();
    let lower = trimmed.to_ascii_lowercase();
    if lower.ends_with(" window") {
        trimmed[..trimmed.len() - " window".len()].trim().to_string()
    } else {
        trimmed.to_string()
    }
}

fn clean_label(body: &str) -> String {
    strip_article(body.trim())
}

/// The safety verdict for a whole command, checked before any desktop work.
pub fn check(command: &Command) -> Verdict {
    match command {
        Command::Scroll { .. }
        | Command::ScrollTop { .. }
        | Command::ScrollBottom { .. }
        | Command::Open { .. }
        | Command::Type { .. }
        | Command::Stop => Verdict::Safe,
        Command::Click { text, .. } => label_verdict(text),
        Command::Find { text, .. } => match label_verdict(text) {
            Verdict::Forbidden(reason) => Verdict::Forbidden(reason),
            _ => Verdict::Safe,
        },
    }
}

/// The safety verdict for a control label (the typed text, and again the text
/// OCR actually found on screen).
pub fn label_verdict(label: &str) -> Verdict {
    if is_password_label(label) {
        return Verdict::Forbidden(
            "Nexus never acts inside a password field.".to_string(),
        );
    }
    if let Some(reason) = sensitive_reason(label) {
        return Verdict::NeedsAllow(reason.to_string());
    }
    Verdict::Safe
}

/// True when the label names a password field or anything inside one.
pub fn is_password_label(label: &str) -> bool {
    let norm = normalized(label);
    const WORDS: &[&str] = &[
        "password",
        "passwords",
        "passcode",
        "passphrase",
        "passkey",
        "pin",
    ];
    const PHRASES: &[&str] = &["mot de passe", "code pin", "one time code"];
    WORDS.iter().any(|word| has_word(&norm, word))
        || PHRASES.iter().any(|phrase| has_phrase(&norm, phrase))
}

/// Why a label needs Allow first, or `None` when the click is safe.
pub fn sensitive_reason(label: &str) -> Option<&'static str> {
    let norm = normalized(label);
    const RULES: &[(&[&str], &[&str], &str)] = &[
        (
            &["send", "submit", "post", "publish", "share", "tweet"],
            &["send message", "place order"],
            "send something",
        ),
        (
            &["buy", "purchase", "pay", "checkout", "order", "subscribe", "donate"],
            &["place order"],
            "buy something",
        ),
        (
            &[
                "delete", "remove", "erase", "trash", "destroy", "clear", "reset", "format",
                "uninstall", "discard", "wipe",
            ],
            &[],
            "delete or clear something",
        ),
        (
            &["move", "rename", "cut", "paste", "replace", "overwrite", "transfer"],
            &[],
            "move or change a file",
        ),
        (
            &[
                "quit", "exit", "close", "kill", "logout", "shutdown", "reboot", "restart",
                "terminate",
            ],
            &[
                "shut down",
                "log out",
                "sign out",
                "power off",
                "force quit",
            ],
            "quit an app or close a window",
        ),
        (
            &["enter", "return", "ok", "confirm", "accept", "yes", "proceed", "allow"],
            &[],
            "confirm or press Return",
        ),
    ];
    for (words, phrases, reason) in RULES {
        if words.iter().any(|word| has_word(&norm, word))
            || phrases.iter().any(|phrase| has_phrase(&norm, phrase))
        {
            return Some(reason);
        }
    }
    None
}

fn normalized(text: &str) -> String {
    let mut out = String::new();
    for ch in text.chars() {
        if ch.is_ascii_alphanumeric() {
            out.push(ch.to_ascii_lowercase());
        } else if !out.is_empty() && !out.ends_with(' ') {
            out.push(' ');
        }
    }
    out.trim().to_string()
}

fn has_word(norm: &str, word: &str) -> bool {
    norm.split_whitespace().any(|part| part == word)
}

fn has_phrase(norm: &str, phrase: &str) -> bool {
    format!(" {norm} ").contains(&format!(" {phrase} "))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_scroll_commands_with_a_fixed_amount() {
        assert_eq!(
            route("scroll up"),
            Some(Command::Scroll { ticks: -SCROLL_TICKS, target: WindowTarget::Active })
        );
        assert_eq!(
            route("  Scroll   DOWN "),
            Some(Command::Scroll { ticks: SCROLL_TICKS, target: WindowTarget::Active })
        );
        assert_eq!(SCROLL_TICKS, 5);
    }

    #[test]
    fn parses_open_click_find_and_stop() {
        assert_eq!(route("open calculator"), Some(Command::Open { app: "calculator".into() }));
        assert_eq!(route("open Text Editor"), Some(Command::Open { app: "Text Editor".into() }));
        assert_eq!(
            route("click Save"),
            Some(Command::Click { text: "Save".into(), target: WindowTarget::Active })
        );
        assert_eq!(
            route("find Send message"),
            Some(Command::Find { text: "Send message".into(), target: WindowTarget::Active })
        );
        assert_eq!(route("stop"), Some(Command::Stop));
        assert_eq!(route("STOP NOW"), Some(Command::Stop));
        assert_eq!(route("cancel"), Some(Command::Stop));
    }

    #[test]
    fn parses_off_desktop_and_window_targets() {
        assert_eq!(
            route("click the button on the other desktop"),
            Some(Command::Click {
                text: "button".into(),
                target: WindowTarget::OtherWorkspace,
            })
        );
        assert_eq!(
            route("click Save on workspace 3"),
            Some(Command::Click {
                text: "Save".into(),
                target: WindowTarget::Workspace("3".into()),
            })
        );
        assert_eq!(
            route("click the button in the Firefox window"),
            Some(Command::Click {
                text: "button".into(),
                target: WindowTarget::Window("Firefox".into()),
            })
        );
        assert_eq!(
            route("click window Firefox"),
            Some(Command::Click {
                text: String::new(),
                target: WindowTarget::Window("Firefox".into()),
            })
        );
        assert_eq!(
            route("click Firefox window"),
            Some(Command::Click {
                text: String::new(),
                target: WindowTarget::Window("Firefox".into()),
            })
        );
        assert_eq!(
            route("scroll the window on workspace 3"),
            Some(Command::Scroll {
                ticks: SCROLL_TICKS,
                target: WindowTarget::Workspace("3".into()),
            })
        );
        assert_eq!(
            route("scroll up on the other desktop"),
            Some(Command::Scroll {
                ticks: -SCROLL_TICKS,
                target: WindowTarget::OtherWorkspace,
            })
        );
        assert_eq!(
            route("click the button on the other desktop."),
            Some(Command::Click {
                text: "button".into(),
                target: WindowTarget::OtherWorkspace,
            })
        );
    }

    #[test]
    fn parses_scroll_top_bottom_type_and_safety() {
        assert_eq!(route("scroll to the top"), Some(Command::ScrollTop { target: WindowTarget::Active }));
        assert_eq!(route("scroll to top"), Some(Command::ScrollTop { target: WindowTarget::Active }));
        assert_eq!(route("scroll the window to the top"), Some(Command::ScrollTop { target: WindowTarget::Active }));
        assert_eq!(route("scroll to the bottom"), Some(Command::ScrollBottom { target: WindowTarget::Active }));
        assert_eq!(route("scroll down on workspace 3"), Some(Command::Scroll { ticks: SCROLL_TICKS, target: WindowTarget::Workspace("3".into()) }));
        assert_eq!(
            route("type hello world"),
            Some(Command::Type { text: "hello world".into(), target: WindowTarget::Active })
        );
        assert_eq!(check(&Command::ScrollTop { target: WindowTarget::Active }), Verdict::Safe);
        assert_eq!(check(&Command::ScrollBottom { target: WindowTarget::Active }), Verdict::Safe);
        assert_eq!(
            check(&Command::Click { text: "Delete".into(), target: WindowTarget::Active }),
            Verdict::NeedsAllow("delete or clear something".to_string())
        );
    }

    #[test]
    fn plain_sentences_are_not_commands() {
        assert_eq!(route(""), None);
        assert_eq!(route("what is the weather"), None);
        assert_eq!(route("scroll sideways"), None);
        assert_eq!(route("open"), None);
        assert_eq!(route("click"), None);
        assert_eq!(route("stop the music"), None);
        assert_eq!(route("find"), None);
    }

    #[test]
    fn safe_clicks_do_not_ask() {
        for label in ["Save", "Settings", "Files", "Home", "Open", "Next", "Zoom in"] {
            assert_eq!(label_verdict(label), Verdict::Safe, "{label}");
        }
        assert_eq!(check(&Command::Scroll { ticks: 5, target: WindowTarget::Active }), Verdict::Safe);
        assert_eq!(check(&Command::Open { app: "calculator".into() }), Verdict::Safe);
        assert_eq!(check(&Command::Find { text: "Send".into(), target: WindowTarget::Active }), Verdict::Safe);
    }

    #[test]
    fn stop_is_always_allowed() {
        assert_eq!(check(&Command::Stop), Verdict::Safe);
        assert_eq!(route("Stop"), Some(Command::Stop));
    }

    #[test]
    fn sends_buys_deletes_moves_quits_closes_and_return_ask_first() {
        let cases = [
            ("Send", "send something"),
            ("Send message", "send something"),
            ("Buy now", "buy something"),
            ("Checkout", "buy something"),
            ("Delete", "delete or clear something"),
            ("Trash", "delete or clear something"),
            ("Move file", "move or change a file"),
            ("Quit", "quit an app or close a window"),
            ("Close", "quit an app or close a window"),
            ("Close window", "quit an app or close a window"),
            ("Return", "confirm or press Return"),
            ("OK", "confirm or press Return"),
        ];
        for (label, reason) in cases {
            let verdict = check(&Command::Click { text: label.into(), target: WindowTarget::Active });
            assert_eq!(verdict, Verdict::NeedsAllow(reason.to_string()), "{label}");
            assert_eq!(label_verdict(label), Verdict::NeedsAllow(reason.to_string()), "{label}");
        }
    }

    #[test]
    fn password_fields_are_always_forbidden() {
        for label in ["Password", "password", "New password", "Passphrase", "PIN", "Mot de passe"] {
            assert!(is_password_label(label), "{label}");
            assert!(
                matches!(label_verdict(label), Verdict::Forbidden(_)),
                "{label}"
            );
            assert!(
                matches!(check(&Command::Click { text: label.into(), target: WindowTarget::Active }), Verdict::Forbidden(_)),
                "{label}"
            );
            assert!(
                matches!(check(&Command::Find { text: label.into(), target: WindowTarget::Active }), Verdict::Forbidden(_)),
                "{label}"
            );
        }
        assert!(!is_password_label("Save"));
    }

    #[test]
    fn password_check_wins_over_the_allow_card() {
        // A label that is both a password field and a sensitive word must be
        // refused outright, never offered as an Allow card.
        assert!(matches!(label_verdict("Delete password"), Verdict::Forbidden(_)));
    }

    #[test]
    fn words_match_whole_tokens_not_fragments() {
        // "Sender" is not "send"; "Enclosed" is not "close".
        assert_eq!(label_verdict("Sender"), Verdict::Safe);
        assert_eq!(label_verdict("Spinning"), Verdict::Safe);
        assert_eq!(label_verdict("Enclosed"), Verdict::Safe);
        assert!(matches!(label_verdict("Close window"), Verdict::NeedsAllow(_)));
    }
}
