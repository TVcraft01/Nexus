//! PC voice: short spoken phrases, typo-tolerant matching, and the open window.
//!
//! The phone's voice layer owns wake words, the microphone and Android speech.
//! The PC has no microphone engine in this Rust UI yet, so this module is the
//! shared PC side of the same rules:
//!
//! * a two-minute open window after Nexus last spoke (and always while the PC
//!   listening toggle is on) answers simple questions without a wake word:
//!   time, date, day and "what can you do";
//! * every action still needs "nexus" first, else one plain line:
//!   "Say Nexus first for that.";
//! * the heard phrase is matched against the installed desktop apps
//!   (`.desktop` files), current window titles and the PC command names using
//!   a consonant sound key, so small speech typos still match;
//! * an unsure match is asked aloud ("Did you mean Chrome?") and waits for the
//!   answer before anything runs.
//!
//! Logging is returned to the caller as plain lines so the UI and the headless
//! test mode print the same `NEXUS pc command:` / `NEXUS listen:` lines.

use std::collections::HashSet;
use std::path::Path;
use std::time::{Duration, Instant};

use chrono::{DateTime, Datelike, Local, Timelike};

use crate::command_router::{self, Command};
use crate::desktop::WindowTarget;

/// Two minutes: how long an answer keeps the open window alive.
pub const OPEN_WINDOW_DURATION: Duration = Duration::from_secs(120);
/// Eight seconds: how long a bare wake word waits for its command.
pub const WAKE_COMMAND_WINDOW: Duration = Duration::from_secs(8);
/// Extra time for the 4-second capture chunk and Whisper transcript to arrive.
pub const WAKE_TRANSCRIBE_GRACE: Duration = Duration::from_secs(6);
/// Shortest wait before the same blocked prompt may be spoken again.
pub const BLOCKED_COOLDOWN: Duration = Duration::from_secs(8);
/// What every blocked action or non-question gets in the open window.
pub const BLOCKED_LINE: &str = "Say Nexus first for that.";

const CONFIDENCE_THRESHOLD: f64 = 0.78;
const GAP_THRESHOLD: f64 = 0.08;
const WEAK_THRESHOLD: f64 = 0.30;

const NUMBER_WORDS: [&str; 13] = [
    "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
    "ten", "eleven", "twelve",
];

const WEEKDAYS: [&str; 7] = [
    "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday",
];
const MONTHS: [&str; 12] = [
    "January", "February", "March", "April", "May", "June", "July", "August",
    "September", "October", "November", "December",
];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OpenQuestionKind {
    Time,
    Date,
    Day,
    Capabilities,
}

impl OpenQuestionKind {
    pub fn name(self) -> &'static str {
        match self {
            OpenQuestionKind::Time => "time",
            OpenQuestionKind::Date => "date",
            OpenQuestionKind::Day => "day",
            OpenQuestionKind::Capabilities => "capabilities",
        }
    }
}

/// Drops Whisper's bracketed sound captions such as `(dramatic music)` or
/// `[MUSIC PLAYING]`; they are room noise, never a spoken command.
pub fn strip_non_speech_annotations(heard: &str) -> String {
    let mut out = String::new();
    let mut depth = 0usize;
    for ch in heard.chars() {
        match ch {
            '(' | '[' => depth += 1,
            ')' | ']' => {
                if depth > 0 {
                    depth -= 1;
                }
            }
            _ if depth == 0 => out.push(ch),
            _ => {}
        }
    }
    out.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// Lowercase, keep letters/digits, close apostrophes and collapse spaces.
fn normalize(text: &str) -> String {
    let mut out = String::new();
    for ch in text.chars() {
        if ch == '\'' || ch == '’' {
            continue;
        }
        if ch.is_alphanumeric() {
            for lower in ch.to_lowercase() {
                out.push(lower);
            }
        } else if !out.is_empty() && !out.ends_with(' ') {
            out.push(' ');
        }
    }
    out.trim().to_string()
}

fn starts_with_any(said: &str, starts: &[&str]) -> bool {
    starts.iter().any(|s| {
        said == *s
            || said.starts_with(&format!("{s} "))
            || (s.chars().any(|c| !c.is_ascii()) && said.starts_with(*s))
    })
}

/// The simple question `heard` is, or None when it stays behind the wake word.
/// Deliberately strict, same list as the phone's open window.
pub fn classify_open_question(heard: &str) -> Option<OpenQuestionKind> {
    let said = normalize(heard);
    if said.is_empty() {
        return None;
    }
    if starts_with_any(
        &said,
        &[
            "what time is it",
            "what time it is",
            "what time is it now",
            "what time do we have",
            "whats the time",
            "what is the time",
            "the time please",
            "tell me the time",
            "current time",
            "time now",
            "todays time",
            "do you know the time",
        ],
    ) {
        return Some(OpenQuestionKind::Time);
    }
    if starts_with_any(
        &said,
        &[
            "what is the date",
            "whats the date",
            "what date is it",
            "what is todays date",
            "whats todays date",
            "what is the date today",
            "todays date",
            "current date",
            "the date please",
            "tell me the date",
            "what day of the month is it",
        ],
    ) {
        return Some(OpenQuestionKind::Date);
    }
    if starts_with_any(
        &said,
        &[
            "what day is it",
            "what day is today",
            "what day is it today",
            "what day are we",
            "whats today",
            "what is today",
            "whats the day",
            "what is the day",
            "which day is it",
        ],
    ) {
        return Some(OpenQuestionKind::Day);
    }
    if starts_with_any(
        &said,
        &[
            "what can you do",
            "what can nexus do",
            "what can you help with",
            "what can you help me with",
            "what do you do",
            "what can i ask you",
            "what can i say",
            "what can you answer",
            "what are you able to do",
        ],
    ) {
        return Some(OpenQuestionKind::Capabilities);
    }
    // Same simple questions in the languages the voice setting offers, so a
    // chosen language can hear its own time/date/day questions too. English
    // stays first and unchanged above.
    if starts_with_any(
        &said,
        &[
            "quelle heure est il",
            "quel heure est il",
            "vous avez l heure",
            "que hora es",
            "dime la hora",
            "wie spat ist es",
            "wie spät ist es",
            "wie viel uhr ist es",
            "che ore sono",
            "che ora e",
            "que horas sao",
            "现在几点",
            "几点了",
            "现在是什么时间",
            "何時ですか",
            "今何時",
        ],
    ) {
        return Some(OpenQuestionKind::Time);
    }
    if starts_with_any(
        &said,
        &[
            "quelle est la date",
            "quelle date sommes nous",
            "que fecha es",
            "cual es la fecha",
            "welches datum",
            "qual e a data",
            "que data e hoje",
            "今天几号",
            "今天是什么日期",
            "今日は何日",
            "今日の日付",
        ],
    ) {
        return Some(OpenQuestionKind::Date);
    }
    if starts_with_any(
        &said,
        &[
            "quel jour sommes nous",
            "quel jour est on",
            "on est quel jour",
            "que dia es hoy",
            "que dia es",
            "cual es el dia",
            "welcher tag ist",
            "che giorno e",
            "que dia e hoje",
            "que dia e",
            "qual e o dia",
            "今天星期几",
            "今天周几",
            "今日は何曜日",
        ],
    ) {
        return Some(OpenQuestionKind::Day);
    }
    if starts_with_any(
        &said,
        &[
            "que peux tu faire",
            "qu est ce que tu sais faire",
            "qu est ce que tu peux faire",
            "que puedes hacer",
            "que sabes hacer",
            "was kannst du tun",
            "was kannst du machen",
            "cosa sai fare",
            "cosa puoi fare",
            "o que voce pode fazer",
            "o que voce sabe fazer",
            "你能做什么",
            "你会做什么",
            "何ができますか",
            "何ができる",
        ],
    ) {
        return Some(OpenQuestionKind::Capabilities);
    }
    None
}

fn clock_text(at: DateTime<Local>) -> String {
    format!("{:02}:{:02}", at.hour(), at.minute())
}

fn date_text(at: DateTime<Local>) -> String {
    let weekday = WEEKDAYS[(at.weekday().num_days_from_monday() as usize).min(6)];
    let month = MONTHS[(at.month0() as usize).min(11)];
    format!("{weekday} {} {month} {}", at.day(), at.year())
}

/// The one short line said for a simple open-window question.
pub fn answer_open_question(kind: OpenQuestionKind, now: DateTime<Local>) -> String {
    match kind {
        OpenQuestionKind::Time | OpenQuestionKind::Date | OpenQuestionKind::Day => {
            format!("It's {} on {}.", clock_text(now), date_text(now))
        }
        OpenQuestionKind::Capabilities => {
            "I can answer the time, date, day and what I can do. Say Nexus first for actions."
                .to_string()
        }
    }
}

const FR_WEEKDAYS: [&str; 7] = [
    "lundi", "mardi", "mercredi", "jeudi", "vendredi", "samedi", "dimanche",
];
const FR_MONTHS: [&str; 12] = [
    "janvier", "février", "mars", "avril", "mai", "juin", "juillet", "août", "septembre",
    "octobre", "novembre", "décembre",
];
const ES_WEEKDAYS: [&str; 7] = [
    "lunes", "martes", "miércoles", "jueves", "viernes", "sábado", "domingo",
];
const ES_MONTHS: [&str; 12] = [
    "enero", "febrero", "marzo", "abril", "mayo", "junio", "julio", "agosto", "septiembre",
    "octubre", "noviembre", "diciembre",
];
const DE_WEEKDAYS: [&str; 7] = [
    "Montag", "Dienstag", "Mittwoch", "Donnerstag", "Freitag", "Samstag", "Sonntag",
];
const DE_MONTHS: [&str; 12] = [
    "Januar", "Februar", "März", "April", "Mai", "Juni", "Juli", "August", "September",
    "Oktober", "November", "Dezember",
];
const IT_WEEKDAYS: [&str; 7] = [
    "lunedì", "martedì", "mercoledì", "giovedì", "venerdì", "sabato", "domenica",
];
const IT_MONTHS: [&str; 12] = [
    "gennaio", "febbraio", "marzo", "aprile", "maggio", "giugno", "luglio", "agosto",
    "settembre", "ottobre", "novembre", "dicembre",
];
const PT_WEEKDAYS: [&str; 7] = [
    "segunda-feira", "terça-feira", "quarta-feira", "quinta-feira", "sexta-feira", "sábado",
    "domingo",
];
const PT_MONTHS: [&str; 12] = [
    "janeiro", "fevereiro", "março", "abril", "maio", "junho", "julho", "agosto", "setembro",
    "outubro", "novembro", "dezembro",
];
const HI_WEEKDAYS: [&str; 7] = [
    "सोमवार", "मंगलवार", "बुधवार", "गुरुवार", "शुक्रवार", "शनिवार", "रविवार",
];
const HI_MONTHS: [&str; 12] = [
    "जनवरी", "फ़रवरी", "मार्च", "अप्रैल", "मई", "जून", "जुलाई", "अगस्त", "सितंबर",
    "अक्टूबर", "नवंबर", "दिसंबर",
];
const AR_WEEKDAYS: [&str; 7] = [
    "الاثنين", "الثلاثاء", "الأربعاء", "الخميس", "الجمعة", "السبت", "الأحد",
];
const AR_MONTHS: [&str; 12] = [
    "يناير", "فبراير", "مارس", "أبريل", "مايو", "يونيو", "يوليو", "أغسطس", "سبتمبر",
    "أكتوبر", "نوفمبر", "ديسمبر",
];
const ZH_WEEKDAYS: [&str; 7] = [
    "星期一", "星期二", "星期三", "星期四", "星期五", "星期六", "星期日",
];
const JA_WEEKDAYS: [&str; 7] = [
    "月曜日", "火曜日", "水曜日", "木曜日", "金曜日", "土曜日", "日曜日",
];

/// The short answer spoken in the chosen voice language. English uses the
/// original wording; unsupported languages fall back to English.
pub fn answer_open_question_in(
    language: &str,
    kind: OpenQuestionKind,
    now: DateTime<Local>,
) -> String {
    let lang = crate::language::resolve_tag(language);
    let code = lang.whisper_code;
    if code == "en" {
        return answer_open_question(kind, now);
    }
    let weekday = (now.weekday().num_days_from_monday() as usize).min(6);
    let month = (now.month0() as usize).min(11);
    let clock = clock_text(now);
    let day = now.day();
    let year = now.year();
    match kind {
        OpenQuestionKind::Time | OpenQuestionKind::Date | OpenQuestionKind::Day => match code {
            "fr" => format!(
                "Il est {clock}, le {} {} {} {year}.",
                FR_WEEKDAYS[weekday], day, FR_MONTHS[month]
            ),
            "es" => format!(
                "Son las {clock} del {} {} de {} de {year}.",
                ES_WEEKDAYS[weekday], day, ES_MONTHS[month]
            ),
            "de" => format!(
                "Es ist {clock} am {}, {}. {} {year}.",
                DE_WEEKDAYS[weekday], day, DE_MONTHS[month]
            ),
            "it" => format!(
                "Sono le {clock} di {} {} {} {year}.",
                IT_WEEKDAYS[weekday], day, IT_MONTHS[month]
            ),
            "pt" => format!(
                "São {clock} de {} {} de {} de {year}.",
                PT_WEEKDAYS[weekday], day, PT_MONTHS[month]
            ),
            "hi" => format!(
                "समय {clock} है, {} {} {} {year}।",
                HI_WEEKDAYS[weekday], day, HI_MONTHS[month]
            ),
            "ar" => format!(
                "الساعة {clock} يوم {} {} {} {year}.",
                AR_WEEKDAYS[weekday], day, AR_MONTHS[month]
            ),
            "zh" => format!(
                "现在是 {year}年{}月{day}日 {} {clock}。",
                now.month(), ZH_WEEKDAYS[weekday]
            ),
            "ja" => format!(
                "今は{year}年{}月{day}日{} {clock}です。",
                now.month(), JA_WEEKDAYS[weekday]
            ),
            _ => answer_open_question(kind, now),
        },
        OpenQuestionKind::Capabilities => match code {
            "fr" => "Je peux répondre à l'heure, la date, le jour et ce que je sais faire. Dites Nexus d'abord pour les actions.".to_string(),
            "es" => "Puedo responder la hora, la fecha, el día y lo que sé hacer. Di Nexus primero para las acciones.".to_string(),
            "de" => "Ich kann Uhrzeit, Datum, Wochentag und meine Fähigkeiten beantworten. Sage zuerst Nexus für Aktionen.".to_string(),
            "it" => "Posso rispondere all'ora, alla data, al giorno e a cosa so fare. Di' Nexus prima per le azioni.".to_string(),
            "pt" => "Posso responder a hora, a data, o dia e o que sei fazer. Diga Nexus primeiro para ações.".to_string(),
            "hi" => "मैं समय, तारीख, दिन और अपनी क्षमताएँ बता सकता हूँ। कार्यों के लिए पहले Nexus कहें।".to_string(),
            "ar" => "أستطيع الإجابة عن الوقت والتاريخ واليوم وما أستطيع فعله. قل Nexus أولاً للأوامر.".to_string(),
            "zh" => "我可以回答时间、日期、星期和我的能力。执行操作请先说 Nexus。".to_string(),
            "ja" => "時刻、日付、曜日、できることを答えられます。操作は先に Nexus と言ってください。".to_string(),
            _ => answer_open_question(kind, now),
        },
    }
}

/// Tracks the two-minute open window after Nexus last spoke.
#[derive(Clone, Debug)]
pub struct OpenListenWindow {
    duration: Duration,
    until: Option<Instant>,
}

impl Default for OpenListenWindow {
    fn default() -> Self {
        Self::new()
    }
}

impl OpenListenWindow {
    pub fn new() -> Self {
        Self {
            duration: OPEN_WINDOW_DURATION,
            until: None,
        }
    }

    pub fn with_duration(duration: Duration) -> Self {
        Self {
            duration,
            until: None,
        }
    }

    /// True while the last answer is still inside the two-minute window.
    pub fn is_open(&self, now: Instant) -> bool {
        self.until.map(|until| now < until).unwrap_or(false)
    }

    pub fn remaining(&self, now: Instant) -> Duration {
        self.until
            .and_then(|until| until.checked_duration_since(now))
            .unwrap_or(Duration::ZERO)
    }

    /// Opens (or resets) the window from now, or from `at`.
    pub fn reset(&mut self, at: Instant) {
        self.until = Some(at + self.duration);
    }

    pub fn close(&mut self) {
        self.until = None;
    }
}

/// Strips a leading wake word ("nexus", "hey nexus", "ok nexus") and returns
/// whether one was present, plus the tidied phrase after it.
pub fn split_wake_word(heard: &str) -> (bool, String) {
    let trimmed = heard.trim();
    let lower = trimmed.to_lowercase();
    let mut rest = trimmed;
    let mut lowered = lower.clone();
    let mut has_wake = false;
    loop {
        let mut matched = false;
        for prefix in [
            "hey nexus",
            "hey, nexus",
            "ok nexus",
            "ok, nexus",
            "okay nexus",
            "okay, nexus",
            "nexus",
        ] {
            if lowered == prefix {
                return (true, String::new());
            }
            if let Some(after) = lowered.strip_prefix(prefix) {
                let next = after.chars().next();
                if next
                    .map(|c| c.is_whitespace() || matches!(c, ',' | ';' | ':' | '.' | '!' | '?'))
                    .unwrap_or(false)
                {
                    // Cut on the original text so app names keep their case.
                    let cut = rest.len() - after.len();
                    rest = rest[cut..].trim_start_matches(|c: char| {
                        c.is_whitespace() || matches!(c, ',' | ';' | ':' | '.' | '!' | '?')
                    });
                    lowered = rest.to_lowercase();
                    has_wake = true;
                    matched = true;
                    break;
                }
            }
        }
        if !matched {
            break;
        }
    }
    if has_wake {
        return (true, tidy_phrase(rest));
    }
    (false, tidy_phrase(trimmed))
}

/// Removes trailing punctuation, repeats and a polite "please" around a phrase.
pub fn tidy_phrase(heard: &str) -> String {
    let mut s = heard
        .trim()
        .trim_end_matches(|c: char| matches!(c, '.' | ',' | '!' | '?' | ';' | ':'))
        .trim()
        .to_string();
    if s.is_empty() {
        return s;
    }
    s = s.split_whitespace().collect::<Vec<_>>().join(" ");
    let mut lower = s.to_lowercase();
    loop {
        let mut stripped = false;
        for prefix in [
            "hey nexus ",
            "hey, nexus ",
            "ok nexus ",
            "ok, nexus ",
            "okay nexus ",
            "okay, nexus ",
            "nexus ",
            "hey nexus, ",
            "hey, nexus, ",
            "nexus, ",
        ] {
            if lower.starts_with(prefix) {
                s = s[prefix.len()..].trim().to_string();
                lower = s.to_lowercase();
                stripped = true;
                break;
            }
        }
        if !stripped {
            break;
        }
    }
    if lower.starts_with("please ") {
        s = s["please ".len()..].trim().to_string();
        lower = s.to_lowercase();
    }
    if lower.ends_with(" please") {
        s = s[..s.len() - " please".len()].trim().to_string();
    }
    s.trim().to_string()
}

// ---------------------------------------------------------------------------
// Sound-alike matching
// ---------------------------------------------------------------------------

/// Lowercase, remove punctuation and filler words, collapse spaces.
pub fn strip_fillers(text: &str) -> String {
    let lowered = text.to_lowercase();
    let cleaned: String = lowered
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c } else { ' ' })
        .collect();
    let anywhere = ["um", "uh", "er", "please", "hey", "nexus", "a", "an", "the"];
    let leading = ["ok", "okay", "so", "just", "can", "could", "would", "you"];
    let mut out = Vec::new();
    let mut at_start = true;
    for token in cleaned.split_whitespace() {
        if at_start && leading.contains(&token) {
            continue;
        }
        at_start = false;
        if anywhere.contains(&token) {
            continue;
        }
        out.push(token);
    }
    out.join(" ")
}

/// Consonant sound key: vowels and h/w/y drop, letters in the same sound group
/// map together, repeated groups collapse, spaces disappear. Same rules as the
/// phone's `VoiceMatcher.soundKey`.
pub fn sound_key(input: &str) -> String {
    let mut folded = String::new();
    for raw in input.to_lowercase().chars() {
        let ch = match raw {
            'à' | 'â' | 'ä' => 'a',
            'é' | 'è' | 'ê' | 'ë' => 'e',
            'î' | 'ï' => 'i',
            'ô' | 'ö' => 'o',
            'ù' | 'û' | 'ü' => 'u',
            'ç' => 's',
            'ñ' => 'n',
            c => c,
        };
        if ch.is_ascii_digit() {
            let n = ch.to_digit(10).unwrap_or(0) as usize;
            folded.push_str(NUMBER_WORDS[n]);
        } else if ch.is_ascii_alphabetic() {
            folded.push(ch);
        }
    }
    let chars: Vec<char> = folded.chars().collect();
    let mut groups: Vec<char> = Vec::new();
    let mut push = |g: char, groups: &mut Vec<char>| {
        if groups.last().copied() != Some(g) {
            groups.push(g);
        }
    };
    let mut i = 0;
    while i < chars.len() {
        let c = chars[i];
        let next = chars.get(i + 1).copied().unwrap_or(' ');
        let two = format!("{c}{next}");
        match two.as_str() {
            "ph" => {
                push('F', &mut groups);
                i += 2;
                continue;
            }
            "gh" => {
                i += 2;
                continue;
            }
            "ck" | "qu" => {
                push('K', &mut groups);
                i += 2;
                continue;
            }
            "sh" => {
                push('X', &mut groups);
                i += 2;
                continue;
            }
            "ch" => {
                push('C', &mut groups);
                i += 2;
                continue;
            }
            "th" => {
                push('T', &mut groups);
                i += 2;
                continue;
            }
            _ => {}
        }
        match c {
            'a' | 'e' | 'i' | 'o' | 'u' | 'h' | 'w' | 'y' => {}
            'b' | 'p' => push('P', &mut groups),
            'd' | 't' => push('T', &mut groups),
            'f' | 'v' => push('F', &mut groups),
            'g' => push(if "eiy".contains(next) { 'J' } else { 'K' }, &mut groups),
            'c' => push(if "eiy".contains(next) { 'S' } else { 'K' }, &mut groups),
            'j' => push('J', &mut groups),
            'k' | 'q' => push('K', &mut groups),
            's' | 'z' => push('S', &mut groups),
            'x' => {
                push('K', &mut groups);
                push('S', &mut groups);
            }
            'm' => push('M', &mut groups),
            'n' => push('N', &mut groups),
            'l' => push('L', &mut groups),
            'r' => push('R', &mut groups),
            _ => {}
        }
        i += 1;
    }
    groups.into_iter().collect()
}

fn levenshtein(a: &str, b: &str) -> usize {
    let a: Vec<char> = a.chars().collect();
    let b: Vec<char> = b.chars().collect();
    if a == b {
        return 0;
    }
    if a.is_empty() {
        return b.len();
    }
    if b.is_empty() {
        return a.len();
    }
    let mut prev: Vec<usize> = (0..=b.len()).collect();
    let mut curr = vec![0usize; b.len() + 1];
    for i in 1..=a.len() {
        curr[0] = i;
        for j in 1..=b.len() {
            let cost = if a[i - 1] == b[j - 1] { 0 } else { 1 };
            curr[j] = (curr[j - 1] + 1).min(prev[j] + 1).min(prev[j - 1] + cost);
        }
        std::mem::swap(&mut prev, &mut curr);
    }
    prev[b.len()]
}

fn similarity(a: &str, b: &str) -> f64 {
    if a == b {
        return if a.is_empty() { 0.0 } else { 1.0 };
    }
    if a.is_empty() || b.is_empty() {
        return 0.0;
    }
    let dist = levenshtein(a, b) as f64;
    let max = a.chars().count().max(b.chars().count()) as f64;
    1.0 - dist / max
}

/// The dictionary the PC matches heard phrases against.
#[derive(Clone, Debug, Default)]
pub struct PcDictionary {
    /// Installed desktop app names plus current window titles.
    pub apps: Vec<String>,
    /// Window titles, kept separately so opening a window by its title works.
    pub windows: Vec<String>,
}

impl PcDictionary {
    /// Builds a dictionary from installed `.desktop` files, the backend's
    /// current window titles and the PC command grammar.
    pub fn load() -> Self {
        let apps = installed_desktop_apps(&[
            "/usr/share/applications",
            "/usr/local/share/applications",
            &format!(
                "{}/.local/share/applications",
                std::env::var("HOME").unwrap_or_else(|_| ".".to_string())
            ),
            "/var/lib/flatpak/exports/share/applications",
        ]);
        let windows = crate::desktop::backend()
            .windows()
            .map(|list| {
                list.into_iter()
                    .map(|w| w.label())
                    .filter(|t| !t.trim().is_empty())
                    .collect()
            })
            .unwrap_or_default();
        Self::from_parts(apps, windows)
    }

    pub fn from_parts(apps: Vec<String>, windows: Vec<String>) -> Self {
        let mut seen = HashSet::new();
        let mut all = Vec::new();
        for name in apps.into_iter().chain(windows.iter().cloned()) {
            let trimmed = name.trim().to_string();
            if trimmed.is_empty() {
                continue;
            }
            if seen.insert(trimmed.to_lowercase()) {
                all.push(trimmed);
            }
        }
        Self {
            apps: all,
            windows,
        }
    }
}

/// Reads visible application entries from `.desktop` files in `dirs`.
fn installed_desktop_apps(dirs: &[&str]) -> Vec<String> {
    let mut names = Vec::new();
    for dir in dirs {
        let Ok(entries) = std::fs::read_dir(dir) else {
            continue;
        };
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("desktop") {
                continue;
            }
            if let Some(name) = desktop_entry_name(&path) {
                names.push(name);
            }
        }
    }
    names.sort_by_key(|a| a.to_lowercase());
    names.dedup_by_key(|a| a.to_lowercase());
    names
}

fn desktop_entry_name(path: &Path) -> Option<String> {
    let content = std::fs::read_to_string(path).ok()?;
    let mut name = String::new();
    let mut no_display = false;
    let mut hidden = false;
    let mut is_application = false;
    for line in content.lines() {
        if let Some(value) = line.strip_prefix("Name=") {
            if name.is_empty() {
                name = value.trim().to_string();
            }
        } else if line.trim() == "NoDisplay=true" {
            no_display = true;
        } else if line.trim() == "Hidden=true" {
            hidden = true;
        } else if line.trim() == "Type=Application" {
            is_application = true;
        }
    }
    if no_display || hidden || !is_application || name.is_empty() {
        None
    } else {
        Some(name)
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum VoiceMatchAction {
    Command(Command),
    /// An exact command phrase that command_router owns but has no fixed
    /// candidate text yet (click/find/type with the button name).
    Canonical(String),
}

#[derive(Clone, Debug)]
pub struct VoiceCandidate {
    pub label: String,
    pub canonical: String,
    pub action: VoiceMatchAction,
    pub score: f64,
}

/// One result of matching a heard phrase against the dictionary.
#[derive(Clone, Debug, Default)]
pub struct VoiceMatch {
    pub top: Vec<VoiceCandidate>,
    pub ambiguous: bool,
    pub guess: bool,
}

impl VoiceMatch {
    pub fn best(&self) -> Option<&VoiceCandidate> {
        self.top.first()
    }
}

struct PhraseCandidate {
    label: String,
    canonical: String,
    verb: String,
    phrases: Vec<String>,
    targets: Vec<String>,
    action: VoiceMatchAction,
}

fn phrase_candidates(dict: &PcDictionary) -> Vec<PhraseCandidate> {
    let mut out = Vec::new();
    let active = WindowTarget::Active;
    for app in &dict.apps {
        out.push(PhraseCandidate {
            label: app.clone(),
            canonical: format!("open {app}"),
            verb: "open".to_string(),
            phrases: vec![format!("open {app}")],
            targets: vec![app.clone()],
            action: VoiceMatchAction::Command(Command::Open { app: app.clone() }),
        });
    }
    // Window titles can also be target of clicks by name, so include them as
    // open targets as well as the app list above.
    for window in &dict.windows {
        out.push(PhraseCandidate {
            label: window.clone(),
            canonical: format!("open {window}"),
            verb: "open".to_string(),
            phrases: vec![format!("open {window}")],
            targets: vec![window.clone()],
            action: VoiceMatchAction::Command(Command::Open { app: window.clone() }),
        });
    }

    let command = |label: &str, canonical: &str, verb: &str, phrases: &[&str], targets: &[&str], cmd: Command| {
        PhraseCandidate {
            label: label.to_string(),
            canonical: canonical.to_string(),
            verb: verb.to_string(),
            phrases: phrases.iter().map(|s| (*s).to_string()).collect(),
            targets: targets.iter().map(|s| (*s).to_string()).collect(),
            action: VoiceMatchAction::Command(cmd),
        }
    };
    out.push(command(
        "scroll up",
        "scroll up",
        "scroll",
        &["scroll up", "scroll the window up"],
        &["up"],
        Command::Scroll { ticks: -command_router::SCROLL_TICKS, target: active.clone() },
    ));
    out.push(command(
        "scroll down",
        "scroll down",
        "scroll",
        &["scroll down", "scroll the window down"],
        &["down"],
        Command::Scroll { ticks: command_router::SCROLL_TICKS, target: active.clone() },
    ));
    out.push(command(
        "scroll to the top",
        "scroll to the top",
        "scroll",
        &["scroll to the top", "scroll to top", "scroll top", "go to the top", "scroll the window to the top"],
        &["to the top", "top"],
        Command::ScrollTop { target: active.clone() },
    ));
    out.push(command(
        "scroll to the bottom",
        "scroll to the bottom",
        "scroll",
        &["scroll to the bottom", "scroll to bottom", "scroll bottom", "go to the bottom", "scroll the window to the bottom"],
        &["to the bottom", "bottom"],
        Command::ScrollBottom { target: active.clone() },
    ));
    out.push(command(
        "stop",
        "stop",
        "stop",
        &["stop", "cancel", "stop now", "stop action", "cancel now"],
        &["now", "action", "it"],
        Command::Stop,
    ));
    out
}

fn base_verb_of(clean: &str) -> &str {
    clean.split_whitespace().next().unwrap_or("")
}

fn is_clear(clean_heard: &str, candidate: &PhraseCandidate) -> bool {
    candidate.phrases.iter().any(|phrase| {
        let p = strip_fillers(phrase);
        clean_heard == p || clean_heard.replace(' ', "") == p.replace(' ', "")
    })
}

/// Matches one heard phrase against apps, windows and PC command phrases.
/// `allow_weak` lets a command verb with a weak match ask a question instead
/// of silently becoming chat, like the phone's matcher.
pub fn match_phrase(heard: &str, dict: &PcDictionary, allow_weak: bool) -> VoiceMatch {
    let clean = strip_fillers(heard);
    if clean.is_empty() {
        return VoiceMatch::default();
    }
    let heard_tokens: Vec<&str> = clean.split_whitespace().collect();
    let heard_verb = heard_tokens.first().copied().unwrap_or("");
    let remainder = heard_tokens.get(1..).unwrap_or(&[]).join(" ");
    let heard_key = sound_key(&clean);
    let remainder_key = sound_key(&remainder);
    let verb_key = sound_key(heard_verb);

    let mut pool = phrase_candidates(dict);
    // Dynamic click / find / type phrases take their button/text words from
    // the heard phrase. The verb still votes, so "clik save" asks first.
    for (verb, label_verb) in [("click", "click"), ("find", "find"), ("type", "type")] {
        if similarity(&verb_key, &sound_key(verb)) >= 0.6 && !remainder.is_empty() {
            let canonical = format!("{verb} {remainder}");
            let action = match verb {
                "click" => VoiceMatchAction::Canonical(canonical.clone()),
                "find" => VoiceMatchAction::Canonical(canonical.clone()),
                _ => VoiceMatchAction::Canonical(canonical.clone()),
            };
            pool.push(PhraseCandidate {
                label: canonical.clone(),
                canonical: canonical.clone(),
                verb: label_verb.to_string(),
                phrases: vec![canonical.clone()],
                targets: vec![remainder.clone()],
                action,
            });
        }
    }

    let mut scored: Vec<(VoiceCandidate, bool)> = Vec::new();
    for candidate in &pool {
        let candidate_verb_key = sound_key(&candidate.verb);
        let verb_sim = similarity(&verb_key, &candidate_verb_key);
        if verb_sim < 0.6 {
            continue;
        }
        let mut whole: f64 = 0.0;
        let mut exact = false;
        for phrase in &candidate.phrases {
            let p_clean = strip_fillers(phrase);
            whole = whole.max(similarity(&heard_key, &sound_key(&p_clean)));
            if clean == p_clean || clean.replace(' ', "") == p_clean.replace(' ', "") {
                exact = true;
            }
        }
        let mut object: f64 = 0.0;
        for target in &candidate.targets {
            object = object.max(similarity(&remainder_key, &sound_key(&strip_fillers(target))));
        }
        let mut score = 0.50 * whole + 0.25 * verb_sim + 0.25 * object;
        if exact {
            score = 1.0;
        }
        let clear = is_clear(&clean, candidate);
        scored.push((
            VoiceCandidate {
                label: candidate.label.clone(),
                canonical: candidate.canonical.clone(),
                action: candidate.action.clone(),
                score,
            },
            clear,
        ));
    }
    scored.sort_by(|a, b| b.0.score.partial_cmp(&a.0.score).unwrap_or(std::cmp::Ordering::Equal));
    // Keep unique labels/actions, at most two.
    let mut top: Vec<(VoiceCandidate, bool)> = Vec::new();
    let mut seen = HashSet::new();
    for (candidate, clear) in scored {
        let key = format!("{}|{:?}", candidate.label.to_lowercase(), candidate.action);
        if !seen.insert(key) {
            continue;
        }
        top.push((candidate, clear));
        if top.len() == 2 {
            break;
        }
    }
    if top.is_empty() {
        return VoiceMatch::default();
    }
    let clear = top[0].1;
    let gap = if top.len() > 1 {
        top[0].0.score - top[1].0.score
    } else {
        1.0
    };
    let candidates: Vec<VoiceCandidate> = top.into_iter().map(|(c, _)| c).collect();
    if candidates[0].score >= CONFIDENCE_THRESHOLD {
        if !clear && gap < GAP_THRESHOLD {
            return VoiceMatch {
                top: candidates,
                ambiguous: true,
                guess: false,
            };
        }
        return VoiceMatch {
            top: candidates,
            guess: !clear,
            ambiguous: false,
        };
    }
    if !allow_weak || candidates[0].score < WEAK_THRESHOLD {
        return VoiceMatch::default();
    }
    let command_verbs = ["open", "click", "scroll", "find", "stop", "type", "go", "cancel"];
    let verb_keys: HashSet<String> = command_verbs.iter().map(|v| sound_key(v)).collect();
    if !verb_keys.contains(&verb_key) {
        return VoiceMatch::default();
    }
    VoiceMatch {
        top: candidates,
        ambiguous: true,
        guess: false,
    }
}

/// Picks the option a spoken answer names, or None when it names none.
pub fn match_answer(answer: &str, options: &[VoiceCandidate]) -> Option<VoiceCandidate> {
    let clean = strip_fillers(answer);
    if clean.is_empty() || options.is_empty() {
        return None;
    }
    if options.len() > 1 {
        let tokens: Vec<&str> = clean.split_whitespace().collect();
        let first = tokens.first().copied().unwrap_or("");
        if matches!(first, "first" | "one" | "1" | "1st") {
            return Some(options[0].clone());
        }
        if matches!(first, "second" | "two" | "2" | "2nd") {
            return Some(options[1].clone());
        }
        if matches!(first, "option" | "number" | "choice") {
            let second = tokens.get(1).copied().unwrap_or("");
            if matches!(second, "first" | "one" | "1" | "1st") {
                return Some(options[0].clone());
            }
            if matches!(second, "second" | "two" | "2" | "2nd") {
                return Some(options[1].clone());
            }
        }
    }
    let answer_key = sound_key(&clean);
    let mut best: Option<&VoiceCandidate> = None;
    let mut best_score = 0.0f64;
    for option in options {
        let mut score = 0.0f64;
        for phrase in [option.label.clone(), option.canonical.clone()] {
            let p = strip_fillers(&phrase);
            if clean == p || clean.replace(' ', "") == p.replace(' ', "") {
                score = 1.1;
                break;
            }
            score = score.max(similarity(&answer_key, &sound_key(&p)));
        }
        if score > best_score {
            best_score = score;
            best = Some(option);
        }
    }
    if best_score >= 0.6 {
        best.cloned()
    } else {
        None
    }
}

// ---------------------------------------------------------------------------
// The PC voice state machine
// ---------------------------------------------------------------------------

#[derive(Clone, Debug)]
struct PendingChoice {
    options: Vec<VoiceCandidate>,
    ambiguous: bool,
    heard: String,
    question: String,
    retries: u8,
}

/// The automatic microphone window for a clarification question.
///
/// It opens when the question's speech ends (or immediately when there was no
/// speech engine), closes after six seconds of silence, and never reopens by
/// itself after a timeout. The option buttons stay because the pending choice
/// is independent of this window.
#[derive(Clone, Debug)]
pub struct ClarifyListen {
    awaiting_speech: bool,
    until: Option<Instant>,
    window: Duration,
}

impl ClarifyListen {
    pub fn new() -> Self {
        Self {
            awaiting_speech: false,
            until: None,
            window: Duration::from_secs(6),
        }
    }

    pub fn with_window(window: Duration) -> Self {
        Self {
            awaiting_speech: false,
            until: None,
            window,
        }
    }

    /// Nexus is reading the question: wait for the speech-end hook.
    pub fn wait_for_speech_end(&mut self) {
        self.awaiting_speech = true;
        self.until = None;
    }

    /// No speech was started, so listening opens now.
    pub fn start_now(&mut self, now: Instant) {
        self.awaiting_speech = false;
        self.until = Some(now + self.window);
    }

    /// Existing speech-end hook: opens the six-second window if it was waiting.
    pub fn on_speech_end(&mut self, now: Instant) -> bool {
        if self.awaiting_speech {
            self.start_now(now);
            true
        } else {
            false
        }
    }

    pub fn is_listening(&self, now: Instant) -> bool {
        self.until.is_some_and(|until| now < until)
    }

    pub fn awaiting_speech(&self) -> bool {
        self.awaiting_speech
    }

    /// Closes the window when its six seconds are gone; true on that edge.
    pub fn tick(&mut self, now: Instant) -> bool {
        if let Some(until) = self.until {
            if now >= until {
                self.until = None;
                return true;
            }
        }
        false
    }

    pub fn close(&mut self) {
        self.awaiting_speech = false;
        self.until = None;
    }
}

impl Default for ClarifyListen {
    fn default() -> Self {
        Self::new()
    }
}

/// The closed action phrases that work on the PC route as well as the phone
/// (flashlight/torch and media transport). The PC has no torch hardware; the
/// route logs and answers with the action it picked so a real voice test can
/// prove the wake-then-command path without pretending to own a phone torch.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum VoiceActionKind {
    FlashlightOn,
    FlashlightOff,
    FlashlightToggle,
    PlayMusic,
    PauseMusic,
    NextTrack,
    GoBack,
}

impl VoiceActionKind {
    pub fn action_name(self) -> &'static str {
        match self {
            VoiceActionKind::FlashlightOn
            | VoiceActionKind::FlashlightOff
            | VoiceActionKind::FlashlightToggle => "set_flashlight",
            VoiceActionKind::PlayMusic => "play_music",
            VoiceActionKind::PauseMusic => "pause_music",
            VoiceActionKind::NextTrack => "next_song",
            VoiceActionKind::GoBack => "go_back",
        }
    }

    pub fn args(self) -> &'static str {
        match self {
            VoiceActionKind::FlashlightOn => "state=on",
            VoiceActionKind::FlashlightOff => "state=off",
            VoiceActionKind::FlashlightToggle => "state=toggle",
            _ => "",
        }
    }

    pub fn canonical(self) -> String {
        if self.args().is_empty() {
            self.action_name().to_string()
        } else {
            format!("{} {}", self.action_name(), self.args())
        }
    }

    pub fn spoken(self) -> &'static str {
        match self {
            VoiceActionKind::FlashlightOn => "Flashlight on.",
            VoiceActionKind::FlashlightOff => "Flashlight off.",
            VoiceActionKind::FlashlightToggle => "Flashlight toggled.",
            VoiceActionKind::PlayMusic => "Playing music.",
            VoiceActionKind::PauseMusic => "Music paused.",
            VoiceActionKind::NextTrack => "Next track.",
            VoiceActionKind::GoBack => "Went back.",
        }
    }
}

#[derive(Clone, Debug, PartialEq)]
pub enum ReplyKind {
    /// A simple question was answered (time/date/day/capabilities).
    Answer,
    /// An action phrase was understood and should run now.
    Action,
    /// A flashlight or media action was recognised on the PC voice route.
    VoiceAction,
    /// Nexus is asking "did you mean ...?" and waits for an answer.
    Ask,
    /// An action or non-question was refused without the wake word.
    Blocked,
    /// Routine handling owns the phrase, or it is ordinary chat.
    Routine,
    Chat,
    /// Silence or phrase not addressed to Nexus.
    Ignored,
}

#[derive(Clone, Debug)]
pub struct VoiceReply {
    pub kind: ReplyKind,
    /// The line to say aloud and show.
    pub spoken: Option<String>,
    /// The canonical desktop command line, when an action runs.
    pub command_line: Option<String>,
    /// The parsed command, when an action runs.
    pub command: Option<Command>,
    /// The single question to ask and wait for an answer.
    pub question: Option<String>,
    /// `NEXUS ...` diagnostic lines to print.
    pub log_lines: Vec<String>,
    /// True when the answer or action should reset the open window.
    pub reset_window: bool,
}

impl VoiceReply {
    fn ignored() -> Self {
        Self {
            kind: ReplyKind::Ignored,
            spoken: None,
            command_line: None,
            command: None,
            question: None,
            log_lines: Vec::new(),
            reset_window: false,
        }
    }
}

pub struct PcVoice {
    pub window: OpenListenWindow,
    /// The PC listening toggle from state.json (`settings.pcListening`).
    pub listening: bool,
    /// Chosen voice language tag; simple answers are spoken in this language.
    pub language: String,
    pending: Option<PendingChoice>,
    /// Last flashlight/media action, so "turn it off/on" means the same target.
    last_action: Option<VoiceActionKind>,
    /// A bare wake word waits eight seconds for the command that follows.
    wake_until: Option<Instant>,
    /// Last time the blocked prompt was spoken, so noise cannot loop it.
    last_blocked_at: Option<Instant>,
    /// True while Nexus is speaking (used by the ducking layer).
    pub speaking: bool,
}

impl Default for PcVoice {
    fn default() -> Self {
        Self::new()
    }
}

impl PcVoice {
    pub fn new() -> Self {
        Self {
            window: OpenListenWindow::new(),
            listening: false,
            language: crate::language::DEFAULT_TAG.to_string(),
            pending: None,
            last_action: None,
            wake_until: None,
            last_blocked_at: None,
            speaking: false,
        }
    }

    /// Called whenever Nexus last spoke; opens the two-minute follow-up window.
    pub fn note_spoke(&mut self, now: Instant) {
        self.window.reset(now);
    }

    pub fn is_pending(&self) -> bool {
        self.pending.is_some()
    }

    pub fn pending_question(&self) -> Option<&str> {
        self.pending.as_ref().map(|p| p.question.as_str())
    }

    pub fn pending_options(&self) -> Vec<String> {
        self.pending
            .as_ref()
            .map(|p| p.options.iter().map(|o| o.label.clone()).collect())
            .unwrap_or_default()
    }

    /// True when a simple question may be answered without the wake word.
    pub fn open_for_questions(&self, now: Instant) -> bool {
        self.listening || self.window.is_open(now)
    }

    /// True inside the eight-second window after a bare wake word.
    pub fn wake_window_open(&self, now: Instant) -> bool {
        self.wake_until.map(|until| now <= until).unwrap_or(false)
    }

    /// Starts the bare-wake command window once "Yes?" has finished speaking,
    /// so the eight seconds measure live microphone time, not TTS or chunk lag.
    pub fn note_speech_ended(&mut self, now: Instant) {
        if self.wake_until.is_some() {
            self.wake_until = Some(now + WAKE_COMMAND_WINDOW + WAKE_TRANSCRIBE_GRACE);
        }
    }

    /// Handles one heard phrase. `authorized` is true for commands forwarded by
    /// a paired device that already required its own wake word.
    pub fn handle(
        &mut self,
        heard: &str,
        now: Instant,
        dict: &PcDictionary,
        authorized: bool,
    ) -> VoiceReply {
        let cleaned = strip_non_speech_annotations(heard);
        let said = cleaned.trim();
        if said.is_empty() || !said.chars().any(|c| c.is_alphanumeric()) {
            return VoiceReply::ignored();
        }
        // An answer to a pending "did you mean ...?" question always wins.
        if self.pending.is_some() {
            return self.handle_pending_answer(said, now, dict);
        }

        let (has_wake, core) = split_wake_word(said);
        if has_wake && !core.is_empty() {
            self.wake_until = None;
        }
        if core.is_empty() {
            if has_wake {
                // A bare wake word is answered once and never sent to chat;
                // the next command has eight seconds to arrive without it.
                self.window.reset(now);
                self.wake_until = Some(now + WAKE_COMMAND_WINDOW);
                return VoiceReply {
                    kind: ReplyKind::Answer,
                    spoken: Some("Yes?".to_string()),
                    command_line: None,
                    command: None,
                    question: None,
                    log_lines: vec![format!("NEXUS pc command: bare wake \"{said}\" -> Yes?")],
                    reset_window: true,
                };
            }
            return VoiceReply::ignored();
        }
        if strip_fillers(&core).is_empty() {
            // Filler-only room noise ("the", "you", "please") is never a command.
            return VoiceReply::ignored();
        }
        let wake_follow_up = self.wake_window_open(now);
        let allowed_without_wake = authorized || self.open_for_questions(now);

        // Routines are handled by the caller before this layer when a wake
        // word is used. Without wake, only simple questions are allowed.
        if let Some(kind) = classify_open_question(&core) {
            if has_wake || authorized || self.open_for_questions(now) {
                let line = answer_open_question_in(&self.language, kind, Local::now());
                self.window.reset(now);
                self.wake_until = None;
                return VoiceReply {
                    kind: ReplyKind::Answer,
                    spoken: Some(line),
                    command_line: None,
                    command: None,
                    question: None,
                    log_lines: vec![format!(
                        "NEXUS listen: open window answer \"{said}\" kind={}",
                        kind.name()
                    )],
                    reset_window: true,
                };
            }
        }

        // Closed phone-style action phrases (torch, music transport, and a
        // follow-up "turn it off/on") run deterministically before the app
        // dictionary, with sound-alike tolerance for the same phrases.
        if let Some(action) = parse_voice_action(&core, self.last_action) {
            if !has_wake && !authorized && !wake_follow_up {
                if allowed_without_wake {
                    return self.blocked(said, now);
                }
                return VoiceReply::ignored();
            }
            self.wake_until = None;
            self.last_action = Some(action);
            return voice_action_reply(said, action);
        }

        // Exact grammar first for commands with fixed words. "open <app>"
        // is checked against the dictionary below so a typo in an app name
        // asks first instead of launching the wrong app.
        let exact = command_router::route(&core);
        let direct_exact = match &exact {
            Some(Command::Open { app }) => dict
                .apps
                .iter()
                .any(|name| name.eq_ignore_ascii_case(app.trim())),
            Some(_) => true,
            None => false,
        };
        if direct_exact {
            if !has_wake && !authorized && !wake_follow_up {
                // Every action needs the wake word, even while listening.
                if allowed_without_wake {
                    return self.blocked(said, now);
                }
                return VoiceReply::ignored();
            }
            if let Some(command) = exact.clone() {
                self.wake_until = None;
                let canonical = canonical_line(&core, &command);
                let command = remap_command_for_core(&command, &core);
                return action_reply(said, canonical, command, false);
            }
        }

        // Sound-alike match over installed apps, window titles and commands.
        let matched = match_phrase(&core, dict, true);
        if let Some(best) = matched.best() {
            if !has_wake && !authorized && !wake_follow_up {
                if allowed_without_wake {
                    return self.blocked(said, now);
                }
                return VoiceReply::ignored();
            }
            self.wake_until = None;
            if matched.ambiguous || matched.guess {
                let question = if matched.ambiguous && matched.top.len() >= 2 {
                    format!(
                        "Did you mean {} or {}?",
                        matched.top[0].label, matched.top[1].label
                    )
                } else {
                    format!("Did you mean {}?", best.label)
                };
                let log = format!(
                    "NEXUS pc command: guess \"{said}\" -> {} asking",
                    best.canonical
                );
                let pending = PendingChoice {
                    options: matched.top.clone(),
                    ambiguous: matched.ambiguous && matched.top.len() >= 2,
                    heard: said.to_string(),
                    question: question.clone(),
                    retries: 0,
                };
                self.pending = Some(pending);
                return VoiceReply {
                    kind: ReplyKind::Ask,
                    spoken: Some(question.clone()),
                    command_line: None,
                    command: None,
                    question: Some(question),
                    log_lines: vec![log],
                    reset_window: false,
                };
            }
            if let Some(action) = command_from_candidate(best) {
                return action_reply(said, best.canonical.clone(), action, false);
            }
        }

        // Fallback: an app name that is not in the dictionary still goes to
        // the backend, which looks up the .desktop entry and reports clearly.
        if let Some(command) = exact {
            if !has_wake && !authorized && !wake_follow_up {
                if allowed_without_wake {
                    return self.blocked(said, now);
                }
                return VoiceReply::ignored();
            }
            self.wake_until = None;
            let canonical = canonical_line(&core, &command);
            let command = remap_command_for_core(&command, &core);
            return action_reply(said, canonical, command, false);
        }

        // A clear action phrase that is not a command is a chat request; in the
        // open window without the wake word it is refused like any action.
        if !has_wake && !authorized && !wake_follow_up {
            if allowed_without_wake {
                return self.blocked(said, now);
            }
            return VoiceReply::ignored();
        }
        self.wake_until = None;
        VoiceReply {
            kind: ReplyKind::Chat,
            spoken: None,
            command_line: None,
            command: None,
            question: None,
            log_lines: Vec::new(),
            reset_window: false,
        }
    }

    fn blocked(&mut self, said: &str, now: Instant) -> VoiceReply {
        let cooling = self
            .last_blocked_at
            .map(|at| now.saturating_duration_since(at) < BLOCKED_COOLDOWN)
            .unwrap_or(false);
        if cooling {
            return VoiceReply::ignored();
        }
        self.last_blocked_at = Some(now);
        blocked_reply(said)
    }

    fn handle_pending_answer(
        &mut self,
        answer: &str,
        now: Instant,
        _dict: &PcDictionary,
    ) -> VoiceReply {
        let Some(pending) = self.pending.clone() else {
            return VoiceReply::ignored();
        };
        if !clarification_answer_valid(answer) {
            return self.retry_or_fallback(answer, &pending);
        }
        let raw_lower = answer.trim().to_lowercase();
        let raw: String = raw_lower
            .chars()
            .map(|c| if c.is_ascii_alphanumeric() { c } else { ' ' })
            .collect::<String>()
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ");
        let clean = strip_fillers(answer);
        if is_no_reply(&raw) || is_no_reply(&clean) {
            self.pending = None;
            return VoiceReply {
                kind: ReplyKind::Ask,
                spoken: Some("Okay.".to_string()),
                command_line: None,
                command: None,
                question: None,
                log_lines: vec![format!("NEXUS pc command: answer \"{answer}\" picked=none")],
                reset_window: false,
            };
        }
        let picked = if is_yes_reply(&raw) || is_yes_reply(&clean) {
            Some(pending.options[0].clone())
        } else {
            match_answer(answer, &pending.options)
        };
        let Some(choice) = picked else {
            return self.retry_or_fallback(answer, &pending);
        };
        self.pending = None;
        let mut reply = if let Some(command) = command_from_candidate(&choice) {
            action_reply(&pending.heard, choice.canonical.clone(), command, false)
        } else {
            VoiceReply::ignored()
        };
        reply.log_lines.push(format!(
            "NEXUS pc command: answer \"{answer}\" picked={}",
            choice.label
        ));
        // The window resets only when Nexus answers/spoke; a picked command is
        // an action and runs now.
        let _ = now;
        reply
    }

    /// A dropped or unmatched answer asks the question once more, then leaves
    /// the pending choice in place for the on-screen buttons.
    fn retry_or_fallback(&mut self, answer: &str, pending: &PendingChoice) -> VoiceReply {
        if pending.retries == 0 {
            if let Some(choice) = self.pending.as_mut() {
                choice.retries = 1;
            }
            return VoiceReply {
                kind: ReplyKind::Ask,
                spoken: Some(pending.question.clone()),
                command_line: None,
                command: None,
                question: Some(pending.question.clone()),
                log_lines: vec![format!(
                    "NEXUS pc command: dropped \"{answer}\" — asking once more"
                )],
                reset_window: false,
            };
        }
        VoiceReply {
            kind: ReplyKind::Ignored,
            spoken: None,
            command_line: None,
            command: None,
            question: None,
            log_lines: vec![format!(
                "NEXUS pc command: dropped \"{answer}\" again — buttons stay"
            )],
            reset_window: false,
        }
    }
}

fn parse_voice_action(core: &str, last: Option<VoiceActionKind>) -> Option<VoiceActionKind> {
    let clean = strip_fillers(core).to_lowercase();
    if clean.is_empty() {
        return None;
    }
    let tokens: Vec<&str> = clean.split_whitespace().collect();
    let first = tokens.first().copied().unwrap_or("");
    let key = sound_key(&clean);
    let last_token = tokens.last().copied().unwrap_or("");

    let says_on = tokens.contains(&"on");
    let says_off = tokens.contains(&"off");

    // Follow-up "turn it off/on" after a flashlight or music action.
    let is_turn = ["turn", "switch", "shut", "power"]
        .iter()
        .any(|verb| *verb == first || word_close(first, verb));
    let has_it = tokens.contains(&"it") || tokens.contains(&"that") || tokens.contains(&"this");
    if is_turn && has_it {
        if says_off {
            return last.and_then(|action| match action {
                VoiceActionKind::FlashlightOn
                | VoiceActionKind::FlashlightOff
                | VoiceActionKind::FlashlightToggle => Some(VoiceActionKind::FlashlightOff),
                VoiceActionKind::PlayMusic | VoiceActionKind::PauseMusic => {
                    Some(VoiceActionKind::PauseMusic)
                }
                _ => None,
            });
        }
        if says_on {
            return last.and_then(|action| match action {
                VoiceActionKind::FlashlightOn
                | VoiceActionKind::FlashlightOff
                | VoiceActionKind::FlashlightToggle => Some(VoiceActionKind::FlashlightOn),
                VoiceActionKind::PlayMusic | VoiceActionKind::PauseMusic => {
                    Some(VoiceActionKind::PlayMusic)
                }
                _ => None,
            });
        }
    }

    // Phone back gesture, the same closed phrases as the phone's gesture map.
    if clean == "go back"
        || clean == "back"
        || clean == "go back one screen"
        || sound_key(&clean) == sound_key("go back")
    {
        return Some(VoiceActionKind::GoBack);
    }

    // Torch / flashlight, including "flash light", "flash lite" and the
    // sound-alike "flesh light" (all share the FLXLT sound key).
    let mentions_torch = key.contains("FLXLT")
        || tokens.iter().any(|token| {
            *token == "torch"
                || *token == "flashlight"
                || sound_key(token) == sound_key("torch")
                || sound_key(token) == sound_key("flashlight")
        });
    if mentions_torch {
        if says_off || key.ends_with('F') && tokens.contains(&"off") {
            return Some(VoiceActionKind::FlashlightOff);
        }
        if says_on {
            return Some(VoiceActionKind::FlashlightOn);
        }
        return Some(VoiceActionKind::FlashlightToggle);
    }

    let first_play = first == "play" || sound_key(first) == sound_key("play");
    let first_pause = first == "pause" || sound_key(first) == sound_key("pause");
    let first_next = first == "next" || word_close(first, "next");
    let mentions_music = tokens.iter().any(|token| {
        *token == "music"
            || *token == "musc"
            || sound_key(token) == sound_key("music")
            || word_close(token, "music")
    });
    if first_play && mentions_music {
        return Some(VoiceActionKind::PlayMusic);
    }
    if first_pause && mentions_music {
        return Some(VoiceActionKind::PauseMusic);
    }
    if first_next
        && tokens.iter().any(|token| {
            *token == "track"
                || *token == "song"
                || sound_key(token) == sound_key("track")
                || sound_key(token) == sound_key("song")
        })
    {
        return Some(VoiceActionKind::NextTrack);
    }
    // "pause music" sound-alike where the first word is slightly off.
    if key == sound_key("pause music") || (key.ends_with(&sound_key("music")) && first_pause) {
        return Some(VoiceActionKind::PauseMusic);
    }
    let _ = last_token;
    None
}

fn voice_action_reply(said: &str, action: VoiceActionKind) -> VoiceReply {
    let canonical = action.canonical();
    VoiceReply {
        kind: ReplyKind::VoiceAction,
        spoken: Some(action.spoken().to_string()),
        command_line: Some(canonical.clone()),
        command: None,
        question: None,
        log_lines: vec![format!(
            "NEXUS pc command: \"{said}\" -> action {canonical}"
        )],
        reset_window: false,
    }
}

fn blocked_reply(said: &str) -> VoiceReply {
    VoiceReply {
        kind: ReplyKind::Blocked,
        spoken: Some(BLOCKED_LINE.to_string()),
        command_line: None,
        command: None,
        question: None,
        log_lines: vec![format!(
            "NEXUS listen: window action blocked \"{said}\""
        )],
        reset_window: false,
    }
}

fn action_reply(said: &str, canonical: String, command: Command, guessed: bool) -> VoiceReply {
    let log = if guessed {
        format!("NEXUS pc command: guess \"{said}\" -> {canonical} asking")
    } else {
        format!("NEXUS pc command: \"{said}\" -> {canonical}")
    };
    VoiceReply {
        kind: ReplyKind::Action,
        spoken: None,
        command_line: Some(canonical),
        command: Some(command),
        question: None,
        log_lines: vec![log],
        reset_window: false,
    }
}

fn command_from_candidate(candidate: &VoiceCandidate) -> Option<Command> {
    match &candidate.action {
        VoiceMatchAction::Command(command) => Some(command.clone()),
        VoiceMatchAction::Canonical(line) => command_router::route(line),
    }
}

/// A canonical line for logs and routine history, preserving the exact text
/// for click/find/type while normalising scroll/top/bottom.
fn canonical_line(core: &str, command: &Command) -> String {
    match command {
        Command::Stop => "stop".to_string(),
        Command::Scroll { ticks, .. } => {
            if *ticks >= 0 {
                "scroll down".to_string()
            } else {
                "scroll up".to_string()
            }
        }
        Command::ScrollTop { .. } => "scroll to the top".to_string(),
        Command::ScrollBottom { .. } => "scroll to the bottom".to_string(),
        Command::Open { app } => format!("open {}", app.trim()),
        Command::Click { text, .. } => {
            if text.trim().is_empty() {
                // "click window Firefox" style keeps its target phrase.
                tidy_phrase(core)
            } else {
                format!("click {}", text.trim())
            }
        }
        Command::Find { text, .. } => format!("find {}", text.trim()),
        Command::Type { text, .. } => format!("type {}", text.trim()),
    }
}

/// Maps a plain "go to the top" or "top" style scroll to the router's
/// canonical command so the desktop action uses the edge variant.
fn remap_command_for_core(command: &Command, core: &str) -> Command {
    let lower = core.to_lowercase();
    if lower.starts_with("scroll") {
        if lower.contains("top") {
            return Command::ScrollTop { target: WindowTarget::Active };
        }
        if lower.contains("bottom") {
            return Command::ScrollBottom { target: WindowTarget::Active };
        }
    }
    command.clone()
}

fn clarification_answer_valid(answer: &str) -> bool {
    let text = answer.trim();
    if text.is_empty() || text.chars().count() > 240 {
        return false;
    }
    let lower = text.to_lowercase();
    !lower.contains("<|")
        && !lower.contains("im_start")
        && !lower.starts_with("system:")
        && !lower.starts_with("assistant:")
}

fn word_close(a: &str, b: &str) -> bool {
    if a == b {
        return true;
    }
    if a.len() < 3 {
        return false;
    }
    if sound_key(a) == sound_key(b) {
        return true;
    }
    let ac: Vec<char> = a.chars().collect();
    let bc: Vec<char> = b.chars().collect();
    if (ac.len() as isize - bc.len() as isize).abs() > 1 {
        return false;
    }
    let (mut i, mut j, mut edits) = (0usize, 0usize, 0usize);
    while i < ac.len() && j < bc.len() {
        if ac[i] == bc[j] {
            i += 1;
            j += 1;
            continue;
        }
        edits += 1;
        if edits > 1 {
            return false;
        }
        if ac.len() > bc.len() {
            i += 1;
        } else if bc.len() > ac.len() {
            j += 1;
        } else {
            i += 1;
            j += 1;
        }
    }
    if i < ac.len() || j < bc.len() {
        edits += 1;
    }
    edits <= 1
}

fn starts_with_word(text: &str, words: &[&str]) -> bool {
    let first = text.split_whitespace().next().unwrap_or("");
    if first.is_empty() {
        return false;
    }
    words.iter().any(|w| word_close(first, w))
}

fn is_yes_reply(lower: &str) -> bool {
    if lower.starts_with("go ahead")
        || lower == "do it"
        || lower.starts_with("do it ")
        || lower == "run it"
        || lower.starts_with("run it ")
        || lower.starts_with("please do")
    {
        return true;
    }
    starts_with_word(
        lower,
        &[
            "yes", "yeah", "yep", "yup", "yah", "ya", "sure", "ok", "okay", "oui",
            "ouais", "correct", "affirmative", "right",
        ],
    )
}

fn is_no_reply(lower: &str) -> bool {
    if lower.starts_with("no thanks") || lower.starts_with("no thank you") || lower == "do not" {
        return true;
    }
    starts_with_word(
        lower,
        &[
            "no", "nope", "nah", "non", "negative", "none", "cancel", "stop", "skip",
            "dismiss", "never", "nevermind", "dont", "don",
        ],
    )
}

/// Headless stub mode for a real check without the GUI or a phone:
/// `nexus-rust-ui --pc-voice-headless [--listening] [--spoke] "phrase" ...`
/// Phrases can also come one per line on stdin. It uses the real `.desktop`
/// dictionary and real routine state, prints the same log lines, and never
/// executes a desktop action.
pub fn run_headless(args: &[String]) {
    let mut listening = false;
    let mut spoke = false;
    let mut listen_live = false;
    let mut listen_seconds: u64 = 30;
    let mut whisper_wav: Option<String> = None;
    let mut phrases: Vec<String> = Vec::new();
    let mut only_phrases = false;
    let mut index = 0usize;
    while index < args.len() {
        let arg = &args[index];
        index += 1;
        if arg == "--pc-voice-headless" {
            continue;
        }
        if !only_phrases && arg == "--" {
            only_phrases = true;
            continue;
        }
        if !only_phrases && arg == "--listening" {
            listening = true;
            continue;
        }
        if !only_phrases && arg == "--spoke" {
            spoke = true;
            continue;
        }
        if !only_phrases && arg == "--listen-live" {
            listen_live = true;
            continue;
        }
        if !only_phrases && arg == "--listen-seconds" {
            if let Some(value) = args.get(index) {
                listen_seconds = value.parse().unwrap_or(30);
                index += 1;
            }
            continue;
        }
        if !only_phrases && arg == "--whisper-wav" {
            if let Some(path) = args.get(index) {
                whisper_wav = Some(path.clone());
                index += 1;
            }
            continue;
        }
        if !only_phrases && arg.starts_with("--") {
            continue;
        }
        phrases.push(arg.clone());
    }
    if let Some(path) = whisper_wav {
        let backend = crate::recognizer::default_backend();
        match backend.transcribe_wav(std::path::Path::new(&path)) {
            Ok(text) if !text.trim().is_empty() => {
                let text = text.trim().to_string();
                println!("NEXUS pc listen: heard {} chars", text.chars().count());
                phrases.insert(0, text);
            }
            Ok(_) => println!("NEXUS pc listen: heard 0 chars"),
            Err(error) => println!("NEXUS pc listen: whisper error: {error}"),
        }
    }
    if phrases.is_empty() {
        use std::io::BufRead;
        let stdin = std::io::stdin();
        for line in stdin.lock().lines().map_while(Result::ok) {
            let line = line.trim().to_string();
            if !line.is_empty() {
                phrases.push(line);
            }
        }
    }
    let mut voice = PcVoice::new();
    voice.listening = listening;
    let now = Instant::now();
    if spoke {
        voice.note_spoke(now);
        println!("NEXUS listen: window open after reply");
    }
    let dict = PcDictionary::load();
    println!(
        "NEXUS pc voice headless: {} apps/windows, listening={listening}, spoke={spoke}",
        dict.apps.len()
    );
    let mut pending_offer: Option<String> = None;
    if listen_live {
        let listener = crate::recognizer::PcListener::new();
        if !listener.available() {
            println!("NEXUS pc listen: whisper model not available");
            return;
        }
        println!("NEXUS pc listen: live on default source for {listen_seconds}s");
        listener.set_enabled(true);
        let deadline = Instant::now() + Duration::from_secs(listen_seconds);
        while Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(100));
            for heard in listener.poll() {
                println!("NEXUS pc listen: heard {} chars", heard.chars().count());
                handle_headless_phrase(
                    &mut voice,
                    &dict,
                    Instant::now(),
                    &mut pending_offer,
                    listening,
                    &heard,
                );
            }
        }
        listener.set_enabled(false);
        return;
    }
    for phrase in phrases {
        handle_headless_phrase(
            &mut voice,
            &dict,
            now,
            &mut pending_offer,
            listening,
            &phrase,
        );
    }
}

/// Redacts quoted speech/chat text before a diagnostic line is printed.
/// The reply keeps its shape and decision words; only quoted private words
/// inside double quotes become `[redacted]`. A line with no quotes passes
/// through unchanged.
pub fn redact_spoken_text(line: &str) -> String {
    let mut out = String::with_capacity(line.len());
    let mut in_quote = false;
    for ch in line.chars() {
        if ch == '"' {
            if in_quote {
                out.push('"');
            } else {
                out.push_str("\"[redacted]");
            }
            in_quote = !in_quote;
        } else if !in_quote {
            out.push(ch);
        }
    }
    out
}

fn handle_headless_phrase(
    voice: &mut PcVoice,
    dict: &PcDictionary,
    now: Instant,
    pending_offer: &mut Option<String>,
    listening: bool,
    phrase: &str,
) {
    println!("HEARD: {} chars", phrase.chars().count());
    let (has_wake, core) = split_wake_word(phrase);
    if has_wake || pending_offer.is_some() || listening {
        if let Some(handling) =
            crate::routines::handle_utterance(pending_offer, &core, Local::now())
        {
            match handling {
                crate::routines::RoutineHandling::Reply(text) => {
                    println!("SPOKEN: [redacted] ({} chars)", text.chars().count());
                }
                crate::routines::RoutineHandling::Run(routine) => {
                    let summary = crate::routines::run_routine_with(&routine, |cmd| {
                        Ok(format!("did {cmd}"))
                    });
                    println!("SPOKEN: [redacted] ({} chars)", summary.chars().count());
                }
            }
            return;
        }
    }
    let reply = voice.handle(phrase, now, dict, false);
    for line in &reply.log_lines {
        println!("{}", redact_spoken_text(line));
    }
    if let Some(spoken) = &reply.spoken {
        println!("SPOKEN: [redacted] ({} chars)", spoken.chars().count());
    }
    if let Some(_cmd) = &reply.command_line {
        println!("STUB ACTION: [redacted] ({:?})", reply.kind);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::TimeZone;

    fn dict() -> PcDictionary {
        PcDictionary::from_parts(
            vec![
                "Chrome".to_string(),
                "Calculator".to_string(),
                "Files".to_string(),
                "Musicify".to_string(),
                "Musify".to_string(),
            ],
            vec!["Firefox - News".to_string(), "Terminal".to_string()],
        )
    }

    #[test]
    fn open_window_is_two_minutes_and_resets_on_spoke() {
        let mut voice = PcVoice::new();
        let t0 = Instant::now();
        assert!(!voice.window.is_open(t0));
        voice.note_spoke(t0);
        assert!(voice.window.is_open(t0));
        assert!(voice.window.is_open(t0 + Duration::from_secs(119)));
        assert!(!voice.window.is_open(t0 + Duration::from_secs(120)));
        assert!(!voice.window.is_open(t0 + Duration::from_secs(121)));

        // A second answer resets the window from that moment.
        let t1 = t0 + Duration::from_secs(300);
        voice.note_spoke(t1);
        assert!(voice.window.is_open(t1 + Duration::from_secs(119)));
        assert_eq!(voice.window.remaining(t1), Duration::from_secs(120));
        voice.window.close();
        assert!(!voice.window.is_open(t1));
    }

    #[test]
    fn each_question_kind_is_classified_and_answered() {
        assert_eq!(classify_open_question("What time is it?"), Some(OpenQuestionKind::Time));
        assert_eq!(classify_open_question("what's the date"), Some(OpenQuestionKind::Date));
        assert_eq!(classify_open_question("what day is it today"), Some(OpenQuestionKind::Day));
        assert_eq!(classify_open_question("what can you do"), Some(OpenQuestionKind::Capabilities));
        assert_eq!(classify_open_question("open chrome"), None);
        assert_eq!(classify_open_question("battery"), None);

        let now = Local.with_ymd_and_hms(2026, 12, 23, 14, 5, 0).unwrap();
        assert_eq!(
            answer_open_question(OpenQuestionKind::Time, now),
            "It's 14:05 on Wednesday 23 December 2026."
        );
        assert_eq!(
            answer_open_question(OpenQuestionKind::Date, now),
            "It's 14:05 on Wednesday 23 December 2026."
        );
        assert_eq!(
            answer_open_question(OpenQuestionKind::Day, now),
            "It's 14:05 on Wednesday 23 December 2026."
        );
        assert!(answer_open_question(OpenQuestionKind::Capabilities, now)
            .contains("Say Nexus first for actions"));
    }

    #[test]
    fn chosen_language_answers_time_date_and_day_in_that_language() {
        let now = Local.with_ymd_and_hms(2026, 12, 23, 14, 5, 0).unwrap();
        let french = answer_open_question_in("fr-FR", OpenQuestionKind::Time, now);
        assert!(french.contains("Il est 14:05"), "french was {french}");
        assert!(french.contains("mercredi 23 décembre 2026"));
        let spanish = answer_open_question_in("es-ES", OpenQuestionKind::Day, now);
        assert!(spanish.contains("Son las 14:05"));
        assert!(spanish.contains("miércoles"));
        let german = answer_open_question_in("de-DE", OpenQuestionKind::Date, now);
        assert!(german.contains("Es ist 14:05"));
        assert!(german.contains("Mittwoch"));
        let chinese = answer_open_question_in("zh-CN", OpenQuestionKind::Time, now);
        assert!(chinese.contains("星期三"));
        // English is unchanged, and an unknown tag falls back to English.
        assert_eq!(
            answer_open_question_in("en-US", OpenQuestionKind::Time, now),
            "It's 14:05 on Wednesday 23 December 2026."
        );
        assert_eq!(
            answer_open_question_in("xx-XX", OpenQuestionKind::Time, now),
            "It's 14:05 on Wednesday 23 December 2026."
        );
        // French questions are recognized in the open window too.
        assert_eq!(
            classify_open_question("Quelle heure est-il ?"),
            Some(OpenQuestionKind::Time)
        );
        assert_eq!(
            classify_open_question("Quel jour sommes-nous ?"),
            Some(OpenQuestionKind::Day)
        );
        // A voice with language fr-FR answers French.
        let mut voice = PcVoice::new();
        voice.language = "fr-FR".to_string();
        voice.note_spoke(Instant::now());
        let reply = voice.handle("Nexus quelle heure est-il", Instant::now(), &dict(), false);
        assert_eq!(reply.kind, ReplyKind::Answer);
        assert!(reply.spoken.unwrap().starts_with("Il est "));
    }

    #[test]
    fn simple_questions_work_in_window_and_with_listening_toggle() {
        let mut voice = PcVoice::new();
        let t0 = Instant::now();
        // Closed window: no answer without wake.
        let reply = voice.handle("what time is it", t0, &dict(), false);
        assert_eq!(reply.kind, ReplyKind::Ignored);

        // After Nexus spoke: answered without wake, and the window resets.
        voice.note_spoke(t0);
        let reply = voice.handle("what time is it", t0 + Duration::from_secs(10), &dict(), false);
        assert_eq!(reply.kind, ReplyKind::Answer);
        assert!(reply.spoken.unwrap().starts_with("It's "));
        assert!(voice.window.is_open(t0 + Duration::from_secs(10)));

        // Window expired: ignored again.
        let late = t0 + Duration::from_secs(10) + Duration::from_secs(121);
        let reply = voice.handle("what can you do", late, &dict(), false);
        assert_eq!(reply.kind, ReplyKind::Ignored);

        // PC listening toggle on: simple question answered with no window.
        voice.window.close();
        voice.listening = true;
        let reply = voice.handle("what day is it", late, &dict(), false);
        assert_eq!(reply.kind, ReplyKind::Answer);
    }

    #[test]
    fn actions_need_the_wake_word_even_in_window_or_listening() {
        let mut voice = PcVoice::new();
        let t0 = Instant::now();
        voice.note_spoke(t0);
        let reply = voice.handle("open calculator", t0, &dict(), false);
        assert_eq!(reply.kind, ReplyKind::Blocked);
        assert_eq!(reply.spoken.as_deref(), Some(BLOCKED_LINE));
        assert!(reply.log_lines[0].contains("window action blocked"));

        voice.listening = true;
        let reply = voice.handle("scroll down", t0 + Duration::from_secs(9), &dict(), false);
        assert_eq!(reply.kind, ReplyKind::Blocked);
        assert_eq!(reply.spoken.as_deref(), Some(BLOCKED_LINE));

        // With the wake word the action runs and logs the required line.
        let reply = voice.handle("Nexus scroll down", t0, &dict(), false);
        assert_eq!(reply.kind, ReplyKind::Action);
        assert_eq!(reply.command_line.as_deref(), Some("scroll down"));
        assert_eq!(reply.log_lines, vec!["NEXUS pc command: \"Nexus scroll down\" -> scroll down"]);
        assert!(matches!(reply.command, Some(Command::Scroll { ticks, .. }) if ticks > 0));
    }

    #[test]
    fn filler_noise_is_ignored_and_blocked_prompt_has_a_cooldown() {
        let mut voice = PcVoice::new();
        let t0 = Instant::now();
        voice.note_spoke(t0);
        for noise in ["the", "you", "please", "a"] {
            let reply = voice.handle(noise, t0 + Duration::from_secs(1), &dict(), false);
            assert_eq!(reply.kind, ReplyKind::Ignored, "{noise}");
        }
        let first = voice.handle("open calculator", t0 + Duration::from_secs(2), &dict(), false);
        assert_eq!(first.kind, ReplyKind::Blocked);
        let noisy = voice.handle("open calculator", t0 + Duration::from_secs(4), &dict(), false);
        assert_eq!(noisy.kind, ReplyKind::Ignored);
        let later = voice.handle("open calculator", t0 + Duration::from_secs(11), &dict(), false);
        assert_eq!(later.kind, ReplyKind::Blocked);
    }

    #[test]
    fn whisper_sound_annotations_are_ignored_and_do_not_block() {
        let mut voice = PcVoice::new();
        let t0 = Instant::now();
        voice.note_spoke(t0);
        for noise in ["(dramatic music)", "[MUSIC PLAYING]", "(car engine revving)"] {
            let reply = voice.handle(noise, t0 + Duration::from_secs(1), &dict(), false);
            assert_eq!(reply.kind, ReplyKind::Ignored, "{noise}");
            assert!(reply.spoken.is_none(), "{noise}");
        }
        // A real command beside a caption still works.
        let reply = voice.handle(
            "Nexus, flashlight on (door closes)",
            t0 + Duration::from_secs(2),
            &dict(),
            false,
        );
        assert_eq!(reply.kind, ReplyKind::VoiceAction);
        assert_eq!(reply.command_line.as_deref(), Some("set_flashlight state=on"));
    }

    #[test]
    fn bare_wake_keeps_an_eight_second_command_window() {
        let mut voice = PcVoice::new();
        let t0 = Instant::now();
        let reply = voice.handle("nexus", t0, &dict(), false);
        assert_eq!(reply.kind, ReplyKind::Answer);
        let reply = voice.handle("flashlight on", t0 + Duration::from_secs(7), &dict(), false);
        assert_eq!(reply.kind, ReplyKind::VoiceAction);
        assert_eq!(reply.command_line.as_deref(), Some("set_flashlight state=on"));

        // The window starts again when "Yes?" finishes speaking, plus capture
        // and Whisper latency, so a command said inside 8 seconds still lands.
        let mut spoken = PcVoice::new();
        let _ = spoken.handle("nexus", t0, &dict(), false);
        spoken.note_speech_ended(t0 + Duration::from_secs(2));
        let reply = spoken.handle("flashlight on", t0 + Duration::from_secs(12), &dict(), false);
        assert_eq!(reply.kind, ReplyKind::VoiceAction);
        let reply = spoken.handle("flashlight off", t0 + Duration::from_secs(17), &dict(), false);
        assert_eq!(reply.kind, ReplyKind::Blocked);

        // After eight seconds of live listening the bare wake no longer
        // authorizes an action.
        let mut late = PcVoice::new();
        let _ = late.handle("nexus", t0, &dict(), false);
        let reply = late.handle("flashlight on", t0 + Duration::from_secs(9), &dict(), false);
        assert_eq!(reply.kind, ReplyKind::Blocked);
    }

    #[test]
    fn go_back_is_the_phone_back_gesture() {
        let mut voice = PcVoice::new();
        let t0 = Instant::now();
        let reply = voice.handle("Nexus, go back", t0, &dict(), false);
        assert_eq!(reply.kind, ReplyKind::VoiceAction);
        assert_eq!(reply.command_line.as_deref(), Some("go_back"));
        assert_eq!(reply.spoken.as_deref(), Some("Went back."));
        assert!(reply.log_lines[0].contains("-> action go_back"));
        // Without wake in the open window it is still refused.
        voice.note_spoke(t0);
        let reply = voice.handle("go back", t0 + Duration::from_secs(1), &dict(), false);
        assert_eq!(reply.kind, ReplyKind::Blocked);
    }

    #[test]
    fn exact_actions_log_the_canonical_line() {
        let mut voice = PcVoice::new();
        let t0 = Instant::now();
        let cases: Vec<(&str, &str)> = vec![
            ("Nexus scroll up", "scroll up"),
            ("Nexus scroll to the top", "scroll to the top"),
            ("Nexus scroll to the bottom", "scroll to the bottom"),
            ("Nexus open Calculator", "open Calculator"),
            ("Nexus click Save", "click Save"),
            ("Nexus stop", "stop"),
        ];
        for (heard, canonical) in cases {
            let reply = voice.handle(heard, t0, &dict(), false);
            assert_eq!(reply.kind, ReplyKind::Action, "{heard}");
            assert_eq!(reply.command_line.as_deref(), Some(canonical), "{heard}");
            assert_eq!(
                reply.log_lines,
                vec![format!("NEXUS pc command: \"{heard}\" -> {canonical}")],
                "{heard}"
            );
        }
    }

    #[test]
    fn installed_apps_windows_and_commands_are_in_the_dictionary() {
        let d = dict();
        assert!(d.apps.contains(&"Chrome".to_string()));
        assert!(d.apps.contains(&"Firefox - News".to_string()));
        // Real desktop files on this PC, when present, are read into apps.
        let real = PcDictionary::load();
        assert!(!real.apps.is_empty() || std::path::Path::new("/usr/share/applications").exists());
    }

    #[test]
    fn a_typo_asks_the_best_guess_and_waits_before_running() {
        let mut voice = PcVoice::new();
        let t0 = Instant::now();
        let reply = voice.handle("Nexus open crome", t0, &dict(), false);
        assert_eq!(reply.kind, ReplyKind::Ask);
        assert!(reply.spoken.as_deref().unwrap().contains("Chrome"));
        assert_eq!(
            reply.log_lines,
            vec!["NEXUS pc command: guess \"Nexus open crome\" -> open Chrome asking"]
        );
        assert!(voice.is_pending());

        // Nothing ran yet; "yes" runs the guessed action.
        let reply = voice.handle("yes", t0 + Duration::from_secs(2), &dict(), false);
        assert_eq!(reply.kind, ReplyKind::Action);
        assert_eq!(reply.command_line.as_deref(), Some("open Chrome"));
        assert!(reply.log_lines.iter().any(|l| l.contains("answer \"yes\" picked=Chrome")));

        // "no" cancels and runs nothing.
        let reply = voice.handle("Nexus open crome", t0 + Duration::from_secs(5), &dict(), false);
        assert_eq!(reply.kind, ReplyKind::Ask);
        let reply = voice.handle("no", t0 + Duration::from_secs(6), &dict(), false);
        assert_eq!(reply.kind, ReplyKind::Ask);
        assert!(reply.command.is_none());
        assert!(!voice.is_pending());
    }

    #[test]
    fn close_top_two_asks_which_one() {
        let mut voice = PcVoice::new();
        let t0 = Instant::now();
        let reply = voice.handle("Nexus opne musify", t0, &dict(), false);
        assert_eq!(reply.kind, ReplyKind::Ask);
        assert!(reply.spoken.as_deref().unwrap().contains(" or "));
        assert_eq!(reply.log_lines.len(), 1);
        assert!(reply.log_lines[0].contains("NEXUS pc command: guess"));

        let reply = voice.handle("musicify", t0 + Duration::from_secs(1), &dict(), false);
        assert_eq!(reply.kind, ReplyKind::Action);
        assert_eq!(reply.command_line.as_deref(), Some("open Musicify"));
    }

    #[test]
    fn sound_key_treats_small_spelling_differences_alike() {
        assert_eq!(sound_key("calculator"), sound_key("calclator"));
        assert_eq!(sound_key("musify"), sound_key("musicify"));
        assert!(similarity(&sound_key("chrome"), &sound_key("crome")) > 0.6);
        assert_ne!(sound_key("chrome"), sound_key("firefox"));
    }

    #[test]
    fn phone_forwarded_commands_are_authorized_without_wake() {
        let mut voice = PcVoice::new();
        let t0 = Instant::now();
        let reply = voice.handle("open Calculator", t0, &dict(), true);
        assert_eq!(reply.kind, ReplyKind::Action);
        assert_eq!(reply.command_line.as_deref(), Some("open Calculator"));
    }

    #[test]
    fn clarification_accepts_yes_no_cancel_fuzzy_and_ordinals() {
        let mut voice = PcVoice::new();
        let t0 = Instant::now();
        for (answer, canonical) in [
            ("yes", "open Chrome"),
            ("yess", "open Chrome"),
            ("the first one", "open Chrome"),
            ("chrome", "open Chrome"),
            ("crome", "open Chrome"),
        ] {
            let reply = voice.handle("Nexus open crome", t0, &dict(), false);
            assert_eq!(reply.kind, ReplyKind::Ask);
            let reply = voice.handle(answer, t0 + Duration::from_secs(1), &dict(), false);
            assert_eq!(reply.kind, ReplyKind::Action, "answer {answer}");
            assert_eq!(reply.command_line.as_deref(), Some(canonical), "answer {answer}");
            assert!(!voice.is_pending());
        }
        for answer in ["no", "nope", "cancell", "never mind"] {
            let _ = voice.handle("Nexus open crome", t0, &dict(), false);
            let reply = voice.handle(answer, t0 + Duration::from_secs(1), &dict(), false);
            assert_eq!(reply.kind, ReplyKind::Ask, "answer {answer}");
            assert!(reply.command.is_none());
            assert!(!voice.is_pending());
        }
        let _ = voice.handle("Nexus opne musify", t0, &dict(), false);
        let options = voice.pending_options();
        assert!(options.len() >= 2);
        let expected_second = format!("open {}", options[1]);
        let reply = voice.handle("the second one", t0 + Duration::from_secs(1), &dict(), false);
        assert_eq!(reply.kind, ReplyKind::Action);
        assert_eq!(reply.command_line.as_deref(), Some(expected_second.as_str()));
    }

    #[test]
    fn clarification_guard_asks_once_then_keeps_the_buttons() {
        let mut voice = PcVoice::new();
        let t0 = Instant::now();
        let ask = voice.handle("Nexus open crome", t0, &dict(), false);
        assert_eq!(ask.kind, ReplyKind::Ask);
        assert_eq!(voice.pending_question(), ask.question.as_deref());
        let buttons = voice.pending_options();
        assert!(!buttons.is_empty());
        assert!(buttons.iter().any(|b| b == "Chrome"));

        let retry = voice.handle("<|im_start|>system", t0 + Duration::from_secs(1), &dict(), false);
        assert_eq!(retry.kind, ReplyKind::Ask);
        assert_eq!(retry.question, ask.question);
        assert!(voice.is_pending(), "the buttons stay while the question is asked again");

        let fallback = voice.handle("<|im_start|>system", t0 + Duration::from_secs(2), &dict(), false);
        assert_eq!(fallback.kind, ReplyKind::Ignored);
        assert!(fallback.spoken.is_none());
        assert!(voice.is_pending(), "the buttons are still the fallback");
        assert_eq!(voice.pending_options(), buttons);

        let picked = voice.handle("Chrome", t0 + Duration::from_secs(3), &dict(), false);
        assert_eq!(picked.kind, ReplyKind::Action);
        assert_eq!(picked.command_line.as_deref(), Some("open Chrome"));
    }

    #[test]
    fn wake_then_commands_route_and_bare_wake_never_goes_to_chat() {
        let mut voice = PcVoice::new();
        let t0 = Instant::now();
        let dict = dict();

        let (has_wake, core) = split_wake_word("nexus, flash light");
        assert!(has_wake);
        assert_eq!(core, "flash light");

        // The recognizer puts a comma after "Hey" and a full stop after the
        // wake word: "Hey, Nexus. Flashlight on." must still count as woken.
        let (has_wake, core) = split_wake_word("Hey, Nexus. Flashlight on.");
        assert!(has_wake);
        assert_eq!(core, "Flashlight on");
        let reply = voice.handle("Hey, Nexus. Flashlight on.", t0, &dict, false);
        assert_eq!(reply.kind, ReplyKind::VoiceAction);
        assert_eq!(reply.command_line.as_deref(), Some("set_flashlight state=on"));

        for (phrase, expected, spoken) in [
            ("nexus flash light", "set_flashlight state=toggle", "Flashlight toggled."),
            ("nexus, flash light", "set_flashlight state=toggle", "Flashlight toggled."),
            ("nexus flashlight", "set_flashlight state=toggle", "Flashlight toggled."),
            ("nexus torch", "set_flashlight state=toggle", "Flashlight toggled."),
            ("nexus turn the flashlight on", "set_flashlight state=on", "Flashlight on."),
            ("nexus turn the flashlight off", "set_flashlight state=off", "Flashlight off."),
            ("nexus flash lite", "set_flashlight state=toggle", "Flashlight toggled."),
            ("nexus flesh light", "set_flashlight state=toggle", "Flashlight toggled."),
            ("nexus play music", "play_music", "Playing music."),
            ("nexus play some music", "play_music", "Playing music."),
            ("nexus play musc", "play_music", "Playing music."),
            ("nexus pause music", "pause_music", "Music paused."),
            ("nexus next track", "next_song", "Next track."),
        ] {
            let reply = voice.handle(phrase, t0, &dict, false);
            assert_eq!(reply.kind, ReplyKind::VoiceAction, "{phrase}");
            assert_eq!(reply.command_line.as_deref(), Some(expected), "{phrase}");
            assert_eq!(reply.spoken.as_deref(), Some(spoken), "{phrase}");
            assert!(reply.log_lines[0].contains("-> action"), "{phrase}: {:?}", reply.log_lines);
            assert!(reply.log_lines[0].contains(expected), "{phrase}: {:?}", reply.log_lines);
            assert!(!reply.log_lines[0].to_lowercase().contains("say it again"));
            assert!(!reply.log_lines[0].to_lowercase().contains("call nexus"));
        }

        let (has_wake, core) = split_wake_word("Okay, Nexus, play music");
        assert!(has_wake);
        assert_eq!(core, "play music");

        // Follow-up "turn it off" after the flashlight means the flashlight.
        let lit = voice.handle("nexus flash light", t0, &dict, false);
        assert_eq!(lit.command_line.as_deref(), Some("set_flashlight state=toggle"));
        let off = voice.handle("nexus turn it off", t0, &dict, false);
        assert_eq!(off.kind, ReplyKind::VoiceAction);
        assert_eq!(off.command_line.as_deref(), Some("set_flashlight state=off"));
        assert_eq!(off.spoken.as_deref(), Some("Flashlight off."));

        // A bare wake word is answered once; it is never Chat or "say it again".
        for phrase in ["nexus", "Nexus", "nexus,", "Nexus!", "Nexus?", "hey nexus", "nexus nexus"] {
            let reply = voice.handle(phrase, t0, &dict, false);
            assert_eq!(reply.kind, ReplyKind::Answer, "{phrase}");
            assert_eq!(reply.spoken.as_deref(), Some("Yes?"), "{phrase}");
            assert!(reply.log_lines[0].contains("bare wake"), "{phrase}");
        }
    }

    #[test]
    fn printed_voice_lines_redact_quoted_words() {
        assert_eq!(
            redact_spoken_text("NEXUS pc command: \"open private diary\" -> open_app"),
            "NEXUS pc command: \"[redacted]\" -> open_app"
        );
        assert_eq!(
            redact_spoken_text("NEXUS listen: open window answer \"yes\" kind=time"),
            "NEXUS listen: open window answer \"[redacted]\" kind=time"
        );
        assert_eq!(
            redact_spoken_text("NEXUS pc command: answer \"cancel\" picked=none"),
            "NEXUS pc command: answer \"[redacted]\" picked=none"
        );
        assert_eq!(
            redact_spoken_text("NEXUS pc listen: heard 12 chars"),
            "NEXUS pc listen: heard 12 chars"
        );
        assert_eq!(redact_spoken_text("plain line"), "plain line");
    }

    #[test]
    fn clarification_mic_waits_for_speech_end_and_closes_on_silence() {
        let t0 = Instant::now();
        let mut mic = ClarifyListen::new();
        mic.wait_for_speech_end();
        assert!(!mic.is_listening(t0));
        assert!(mic.on_speech_end(t0));
        assert!(mic.is_listening(t0 + Duration::from_secs(5)));
        assert!(!mic.tick(t0 + Duration::from_secs(5)));
        assert!(mic.tick(t0 + Duration::from_secs(6)));
        assert!(!mic.is_listening(t0 + Duration::from_secs(7)));
        assert!(!mic.on_speech_end(t0 + Duration::from_secs(8)));
        mic.start_now(t0 + Duration::from_secs(10));
        assert!(mic.is_listening(t0 + Duration::from_secs(11)));
        mic.close();
        assert!(!mic.is_listening(t0 + Duration::from_secs(11)));
    }
}
