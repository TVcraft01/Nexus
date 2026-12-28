//! PC-side routines: detect repeated actions, offer once, run only on yes, and
//! answer "last time" honestly from the stored action history.
//!
//! The phone's Dart core owns the same rules. This module keeps the PC history
//! and detected list in `state.json` (`routineHistoryJson` and
//! `agentRoutinesJson`) so PC actions are not invisible to routines. Nothing
//! runs on its own: detection creates a routine, an offer is one line, and a
//! routine runs only when the user says yes or names it.

use std::collections::{BTreeMap, BTreeSet};

use chrono::{DateTime, Datelike, Local, Timelike};
use serde_json::{json, Value};

const HISTORY_KEY: &str = "routineHistoryJson";
const ROUTINES_KEY: &str = "agentRoutinesJson";
const HISTORY_LIMIT: usize = 300;
const STEP_GAP_MIN: i64 = 30;
const START_WINDOW_MIN: i64 = 20;
/// A routine offer is a short question; after this it is stale and a later
/// "yes" must not run the routine.
const OFFER_TIMEOUT_SECS: i64 = 120;
const MIN_DAYS: usize = 3;

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum RoutineDecision {
    None,
    Accepted,
    Later,
    Declined,
    Never,
}

impl RoutineDecision {
    fn as_str(&self) -> &'static str {
        match self {
            RoutineDecision::None => "none",
            RoutineDecision::Accepted => "accepted",
            RoutineDecision::Later => "later",
            RoutineDecision::Declined => "declined",
            RoutineDecision::Never => "never",
        }
    }

    fn parse(raw: &str) -> Self {
        match raw {
            "accepted" => RoutineDecision::Accepted,
            "later" => RoutineDecision::Later,
            "declined" => RoutineDecision::Declined,
            "never" => RoutineDecision::Never,
            _ => RoutineDecision::None,
        }
    }
}

#[derive(Clone, Debug)]
pub struct RoutineStep {
    pub action: String,
    pub params: BTreeMap<String, Value>,
    pub label: Option<String>,
}

impl RoutineStep {
    fn command(&self) -> String {
        self.params
            .get("command")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("")
            .to_string()
    }

    fn noun(&self) -> String {
        if let Some(app) = self.params.get("app_name").and_then(|v| v.as_str()) {
            if !app.trim().is_empty() {
                return app.trim().to_lowercase();
            }
        }
        if let Some(command) = self.params.get("command").and_then(|v| v.as_str()) {
            if !command.trim().is_empty() {
                return command.trim().to_lowercase();
            }
        }
        match self.action.as_str() {
            "alarm_set" => "alarm".to_string(),
            "timer_set" => "timer".to_string(),
            "play_music" => "music".to_string(),
            "flashlight" => "torch".to_string(),
            "leave" => "leave".to_string(),
            other => {
                let words = other.replace('_', " ");
                let words = words.trim().to_string();
                if words.is_empty() {
                    "routine".to_string()
                } else {
                    words
                }
            }
        }
    }
}

#[derive(Clone, Debug)]
pub struct RoutineOccurrence {
    pub at: DateTime<Local>,
    pub step_times: Vec<DateTime<Local>>,
}

#[derive(Clone, Debug)]
pub struct Routine {
    pub id: String,
    pub name: String,
    pub steps: Vec<RoutineStep>,
    pub occurrences: Vec<RoutineOccurrence>,
    pub decision: RoutineDecision,
    pub last_offered_at: Option<DateTime<Local>>,
}

pub(crate) fn valid_step_params(action: &str, params: &BTreeMap<String, Value>) -> bool {
    match action {
        "alarm_set" => {
            if params.keys().any(|k| k != "hour" && k != "minute") {
                return false;
            }
            let Some(hour) = params.get("hour").and_then(|v| v.as_i64()) else {
                return false;
            };
            let Some(minute) = params.get("minute").and_then(|v| v.as_i64()) else {
                return false;
            };
            (0..=23).contains(&hour) && (0..=59).contains(&minute)
        }
        "timer_set" => {
            if params.keys().any(|k| k != "seconds") {
                return false;
            }
            let Some(seconds) = params.get("seconds").and_then(|v| v.as_i64()) else {
                return false;
            };
            (1..=604_800).contains(&seconds)
        }
        _ => true,
    }
}

impl Routine {
    fn to_json(&self) -> Value {
        let steps: Vec<Value> = self
            .steps
            .iter()
            .map(|step| {
                let params: serde_json::Map<String, Value> = step.params.clone().into_iter().collect();
                json!({
                    "action": step.action,
                    "params": params,
                    "label": step.label,
                })
            })
            .collect();
        let occurrences: Vec<Value> = self
            .occurrences
            .iter()
            .map(|o| {
                json!({
                    "at": o.at.to_rfc3339(),
                    "stepTimes": o.step_times.iter().map(|t| t.to_rfc3339()).collect::<Vec<_>>(),
                })
            })
            .collect();
        let mut value = json!({
            "id": self.id,
            "name": self.name,
            "steps": steps,
            "occurrences": occurrences,
            "decision": self.decision.as_str(),
        });
        if let Some(at) = self.last_offered_at {
            value["lastOfferedAt"] = json!(at.to_rfc3339());
        }
        value
    }

    fn from_json(value: &Value) -> Option<Self> {
        let id = value.get("id")?.as_str()?.to_string();
        let name = value
            .get("name")
            .and_then(|v| v.as_str())
            .unwrap_or("routine")
            .to_string();
        let mut steps = Vec::new();
        for raw in value.get("steps")?.as_array()? {
            let action = raw.get("action")?.as_str()?.trim().to_string();
            if action.is_empty() {
                continue;
            }
            let mut params = BTreeMap::new();
            if let Some(map) = raw.get("params").and_then(|v| v.as_object()) {
                for (k, v) in map {
                    params.insert(k.clone(), v.clone());
                }
            }
            let label = raw
                .get("label")
                .and_then(|v| v.as_str())
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty());
            if !valid_step_params(&action, &params) {
                return None;
            }
            steps.push(RoutineStep { action, params, label });
        }
        if steps.is_empty() {
            return None;
        }
        let mut occurrences = Vec::new();
        if let Some(list) = value.get("occurrences").and_then(|v| v.as_array()) {
            for raw in list {
                let Some(at) = raw
                    .get("at")
                    .and_then(|v| v.as_str())
                    .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
                    .map(|t| t.with_timezone(&Local))
                else {
                    continue;
                };
                let step_times = raw
                    .get("stepTimes")
                    .and_then(|v| v.as_array())
                    .map(|arr| {
                        arr.iter()
                            .filter_map(|v| v.as_str())
                            .filter_map(|s| DateTime::parse_from_rfc3339(s).ok())
                            .map(|t| t.with_timezone(&Local))
                            .collect::<Vec<_>>()
                    })
                    .unwrap_or_default();
                occurrences.push(RoutineOccurrence { at, step_times });
            }
        }
        let decision = RoutineDecision::parse(
            value
                .get("decision")
                .and_then(|v| v.as_str())
                .unwrap_or("none"),
        );
        let last_offered_at = value
            .get("lastOfferedAt")
            .and_then(|v| v.as_str())
            .and_then(|s| DateTime::parse_from_rfc3339(s).ok())
            .map(|t| t.with_timezone(&Local));
        Some(Self {
            id,
            name,
            steps,
            occurrences,
            decision,
            last_offered_at,
        })
    }

    /// The one short spoken offer line, built from the routine's own content.
    pub fn offer_line(&self) -> String {
        if self.occurrences.is_empty() {
            return format!("Want me to do your {} again?", steps_text(&self.steps));
        }
        let latest = self.occurrences.last().unwrap();
        let mut anchor_index = self.steps.iter().position(|s| {
            s.action == "leave"
                || s.action.contains("leave")
                || s.label
                    .as_deref()
                    .map(|l| l.to_lowercase().contains("leave"))
                    .unwrap_or(false)
        });
        if anchor_index.is_none() {
            anchor_index = Some(if self.steps.len() >= 2 { 1 } else { 0 });
        }
        let anchor = anchor_index.unwrap_or(0);
        let anchor_time = latest
            .step_times
            .get(anchor)
            .copied()
            .unwrap_or(latest.at);
        let time = time_label(anchor_time);
        let same_weekday = self
            .occurrences
            .iter()
            .all(|o| weekday_index(o.at) == weekday_index(self.occurrences[0].at));
        let day_part = if same_weekday {
            format!(" on {}", weekday_plural(self.occurrences[0].at))
        } else {
            " on several days".to_string()
        };
        let what = steps_text(&self.steps);
        let keyword = keyword_from_name(&self.name);
        let only_alarm = self.steps.len() == 1 && self.steps[0].action == "alarm_set";
        if only_alarm {
            return format!(
                "You set your alarm for {time}{day_part}. Want me to do your {what} again?"
            );
        }
        let for_part = if keyword.is_empty() {
            String::new()
        } else {
            format!(" for {keyword}")
        };
        format!(
            "You leave{for_part} at {time}{day_part}. Want me to do your {what} again?"
        )
    }
}

fn weekday_index(at: DateTime<Local>) -> usize {
    at.weekday().num_days_from_monday() as usize
}

fn weekday_plural(at: DateTime<Local>) -> &'static str {
    const PLURALS: [&str; 7] = [
        "Mondays", "Tuesdays", "Wednesdays", "Thursdays", "Fridays", "Saturdays", "Sundays",
    ];
    PLURALS[weekday_index(at).min(6)]
}

fn long_date(at: DateTime<Local>) -> String {
    const WEEKDAYS: [&str; 7] = [
        "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday",
    ];
    const MONTHS: [&str; 12] = [
        "January", "February", "March", "April", "May", "June", "July", "August",
        "September", "October", "November", "December",
    ];
    format!(
        "{} {} {} {}",
        WEEKDAYS[weekday_index(at).min(6)],
        at.day(),
        MONTHS[(at.month0() as usize).min(11)],
        at.year()
    )
}

fn time_label(at: DateTime<Local>) -> String {
    format!("{}:{:02}", at.hour(), at.minute())
}

fn steps_text(steps: &[RoutineStep]) -> String {
    let mut nouns: Vec<String> = Vec::new();
    for step in steps {
        if step.action == "leave" {
            continue;
        }
        let noun = step.noun();
        if !noun.trim().is_empty() && !nouns.contains(&noun) {
            nouns.push(noun);
        }
    }
    let use_nouns = if nouns.is_empty() {
        steps.iter().map(|s| s.noun()).collect::<Vec<_>>()
    } else {
        nouns
    };
    if use_nouns.is_empty() {
        return "routine".to_string();
    }
    match use_nouns.len() {
        1 => use_nouns[0].clone(),
        2 => format!("{} and {}", use_nouns[0], use_nouns[1]),
        _ => {
            let head = use_nouns[..use_nouns.len() - 1].join(", ");
            let last = use_nouns.last().unwrap();
            format!("{head} and {last}")
        }
    }
}

fn keyword_from_name(name: &str) -> String {
    const GENERIC: [&str; 5] = ["morning", "afternoon", "evening", "alarm", "routine"];
    for word in name.to_lowercase().split_whitespace() {
        if !word.is_empty() && !GENERIC.contains(&word) {
            return word.to_string();
        }
    }
    String::new()
}

#[derive(Clone, Debug)]
struct Observation {
    action: String,
    at: DateTime<Local>,
    command: String,
    label: String,
}

impl Observation {
    fn day_key(&self) -> String {
        format!("{:04}-{:02}-{:02}", self.at.year(), self.at.month(), self.at.day())
    }

    fn minute_of_day(&self) -> i64 {
        self.at.hour() as i64 * 60 + self.at.minute() as i64
    }

    fn haystack(&self) -> String {
        format!("{} {} {}", self.action, self.command, self.label).to_lowercase()
    }
}

fn read_lines(key: &str) -> Vec<String> {
    let Some(raw) = crate::nexus::read_state_setting_string(key) else {
        return Vec::new();
    };
    serde_json::from_str::<Vec<String>>(&raw).unwrap_or_default()
}

fn write_lines(key: &str, lines: &[String]) {
    if let Ok(raw) = serde_json::to_string(lines) {
        let _ = crate::nexus::set_state_string(key, &raw);
    }
}

fn stable_hash(text: &str) -> String {
    let mut hash: u32 = 0x811c9dc5;
    for unit in text.encode_utf16() {
        hash ^= unit as u32;
        hash = hash.wrapping_mul(0x01000193);
    }
    format!("{hash:08x}")
}

fn parse_observation(line: &str) -> Option<Observation> {
    let value: Value = serde_json::from_str(line).ok()?;
    let action = value.get("action")?.as_str()?.trim().to_string();
    let at_raw = value.get("at")?.as_str()?;
    let at = DateTime::parse_from_rfc3339(at_raw).ok()?.with_timezone(&Local);
    let params = value.get("params");
    let command = params
        .and_then(|p| p.get("command"))
        .and_then(|c| c.as_str())
        .unwrap_or("")
        .trim()
        .to_string();
    let label = value
        .get("label")
        .and_then(|l| l.as_str())
        .unwrap_or("")
        .trim()
        .to_string();
    if action.is_empty() || command.is_empty() {
        return None;
    }
    Some(Observation {
        action,
        at,
        command,
        label,
    })
}

fn signature(steps: &[(String, String)]) -> String {
    steps
        .iter()
        .map(|(a, c)| format!("{a}|command={}", c.to_lowercase()))
        .collect::<Vec<_>>()
        .join(">")
}

fn contiguous_sub(small: &[(String, String)], big: &[(String, String)]) -> bool {
    if small.len() > big.len() {
        return false;
    }
    for start in 0..=(big.len() - small.len()) {
        let mut ok = true;
        for i in 0..small.len() {
            if small[i].0 != big[start + i].0
                || small[i].1.to_lowercase() != big[start + i].1.to_lowercase()
            {
                ok = false;
                break;
            }
        }
        if ok {
            return true;
        }
    }
    false
}

fn routine_name(steps: &[(String, String)], first: &DateTime<Local>) -> String {
    let text = steps
        .iter()
        .map(|(_, c)| c.as_str())
        .collect::<Vec<_>>()
        .join(" ")
        .to_lowercase();
    const KEYWORDS: [&str; 10] = [
        "ski", "school", "work", "office", "gym", "bus", "swim", "run", "church", "hospital",
    ];
    let mut topic: Option<&str> = None;
    for word in KEYWORDS {
        if text.split(|c: char| !c.is_alphanumeric()).any(|t| t == word) {
            topic = Some(word);
            break;
        }
    }
    let sleep_word = ["sleep", "bed", "bedtime", "night"]
        .iter()
        .any(|w| text.split(|c: char| !c.is_alphanumeric()).any(|t| t == *w));
    let only_alarm = !steps.is_empty() && steps.iter().all(|(a, _)| a == "alarm_set");
    let suffix = if first.hour() >= 17 || first.hour() < 5 {
        "evening"
    } else if first.hour() >= 12 {
        "afternoon"
    } else {
        "morning"
    };
    if sleep_word || (only_alarm && (first.hour() >= 21 || first.hour() < 5)) {
        return "sleep alarm".to_string();
    }
    if let Some(topic) = topic {
        if topic == "bus" && suffix == "morning" {
            return "bus morning".to_string();
        }
        return format!("{topic} {suffix}");
    }
    if only_alarm {
        return format!("{suffix} alarm");
    }
    let first_noun = steps
        .first()
        .map(|(_, c)| c.trim().to_lowercase())
        .unwrap_or_default();
    format!("{first_noun} {suffix}").trim().to_string()
}

/// Detects repeated short sequences on at least three days within 20 minutes.
fn detect(history: &[Observation]) -> Vec<Routine> {
    let mut by_day: BTreeMap<String, Vec<Observation>> = BTreeMap::new();
    for o in history {
        by_day.entry(o.day_key()).or_default().push(o.clone());
    }
    type Group = (Vec<(String, String)>, Vec<(i64, String, Vec<DateTime<Local>>)>);
    let mut groups: BTreeMap<String, Group> = BTreeMap::new();
    for day in by_day.values_mut() {
        day.sort_by_key(|o| o.at);
        let mut burst: Vec<Observation> = Vec::new();
        let mut close = |burst: &mut Vec<Observation>| {
            if burst.len() >= 2 {
                for start in 0..burst.len() - 1 {
                    for end in start + 2..=burst.len() {
                        let slice = &burst[start..end];
                        let steps: Vec<(String, String)> = slice
                            .iter()
                            .map(|o| (o.action.clone(), o.command.clone()))
                            .collect();
                        let sig = signature(&steps);
                        let entry = groups.entry(sig).or_insert_with(|| (steps, Vec::new()));
                        entry.1.push((
                            slice[0].minute_of_day(),
                            slice[0].day_key(),
                            slice.iter().map(|o| o.at).collect(),
                        ));
                    }
                }
            }
            burst.clear();
        };
        for o in day.iter() {
            if let Some(last) = burst.last() {
                if (o.at - last.at).num_minutes().abs() > STEP_GAP_MIN {
                    close(&mut burst);
                }
            }
            burst.push(o.clone());
        }
        close(&mut burst);
    }
    let mut clusters: Vec<Group> = Vec::new();
    for (_, (steps, items)) in groups {
        let mut sorted = items;
        sorted.sort_by_key(|(minute, _, _)| *minute);
        let mut best: Option<Vec<(i64, String, Vec<DateTime<Local>>)>> = None;
        for i in 0..sorted.len() {
            let mut chosen = Vec::new();
            let mut days = BTreeSet::new();
            for item in sorted.iter().skip(i) {
                if item.0 - sorted[i].0 > START_WINDOW_MIN {
                    break;
                }
                if days.insert(item.1.clone()) {
                    chosen.push(item.clone());
                }
            }
            if days.len() >= MIN_DAYS {
                let better = match &best {
                    None => true,
                    Some(old) => chosen.len() > old.len(),
                };
                if better {
                    best = Some(chosen);
                }
            }
        }
        if let Some(items) = best {
            clusters.push((steps, items));
        }
    }
    clusters.sort_by(|a, b| b.0.len().cmp(&a.0.len()));
    let mut chosen: Vec<Group> = Vec::new();
    for c in clusters {
        let covered = chosen.iter().any(|longer| {
            longer.0.len() > c.0.len()
                && contiguous_sub(&c.0, &longer.0)
                && c.1.iter().all(|item| longer.1.iter().any(|l| l.1 == item.1))
        });
        if !covered {
            chosen.push(c);
        }
    }
    chosen
        .into_iter()
        .map(|(steps, items)| {
            let sig = signature(&steps);
            let first = items
                .first()
                .and_then(|i| i.2.first().copied())
                .unwrap_or_else(Local::now);
            let name = routine_name(&steps, &first);
            let occurrences = items
                .iter()
                .map(|(_, _, times)| RoutineOccurrence {
                    at: times.first().copied().unwrap_or_else(Local::now),
                    step_times: times.clone(),
                })
                .collect();
            let routine_steps = steps
                .iter()
                .map(|(action, command)| {
                    let mut params = BTreeMap::new();
                    params.insert("command".to_string(), json!(command));
                    RoutineStep {
                        action: action.clone(),
                        params,
                        label: Some(command.clone()),
                    }
                })
                .collect();
            Routine {
                id: format!("routine-{}", stable_hash(&sig)),
                name,
                steps: routine_steps,
                occurrences,
                decision: RoutineDecision::None,
                last_offered_at: None,
            }
        })
        .collect()
}

/// Every saved routine in `state.json`, in saved order.
pub fn load_routines() -> Vec<Routine> {
    read_lines(ROUTINES_KEY)
        .iter()
        .filter_map(|line| serde_json::from_str::<Value>(line).ok())
        .filter_map(|value| Routine::from_json(&value))
        .collect()
}

fn save_routines(routines: &[Routine]) {
    let lines: Vec<String> = routines.iter().map(|r| r.to_json().to_string()).collect();
    write_lines(ROUTINES_KEY, &lines);
}

/// Every saved action observation, oldest first.
pub fn history_observations() -> Vec<Value> {
    read_lines(HISTORY_KEY)
        .iter()
        .filter_map(|line| serde_json::from_str::<Value>(line).ok())
        .collect()
}

/// Records one desktop action that actually succeeded, with local time, then
/// refreshes the detected routine list. Nothing is ever run from here.
pub fn record_action(prompt: &str) {
    record_action_at(prompt, Local::now());
}

fn record_action_at(prompt: &str, now: DateTime<Local>) {
    let prompt = prompt.trim();
    if prompt.is_empty() {
        return;
    }
    let mut history = read_lines(HISTORY_KEY);
    let obs = json!({
        "action": "pc_action",
        "at": now.to_rfc3339(),
        "params": { "command": prompt },
        "label": prompt,
    });
    if let Ok(line) = serde_json::to_string(&obs) {
        history.push(line);
    }
    if history.len() > HISTORY_LIMIT {
        let drop = history.len() - HISTORY_LIMIT;
        history.drain(0..drop);
    }
    write_lines(HISTORY_KEY, &history);

    let parsed: Vec<Observation> = history
        .iter()
        .filter_map(|line| parse_observation(line))
        .collect();
    let detected = detect(&parsed);
    if detected.is_empty() {
        return;
    }
    // Keep an earlier yes/no/never/later decision and offer time for the same
    // routine id, like the phone.
    let old = load_routines();
    let mut lines = Vec::new();
    for mut routine in detected {
        if let Some(previous) = old.iter().find(|o| o.id == routine.id) {
            routine.decision = previous.decision.clone();
            routine.last_offered_at = previous.last_offered_at;
        }
        println!("NEXUS routine: detected \"[redacted]\"");
        lines.push(routine.to_json().to_string());
    }
    write_lines(ROUTINES_KEY, &lines);
}

/// A routine that is due to be offered right now.
#[derive(Clone, Debug)]
pub struct RoutineOffer {
    pub id: String,
    pub name: String,
    pub line: String,
}

fn should_offer(routine: &Routine, now: DateTime<Local>) -> bool {
    if matches!(
        routine.decision,
        RoutineDecision::Declined | RoutineDecision::Never | RoutineDecision::Accepted
    ) {
        return false;
    }
    if let Some(last) = routine.last_offered_at {
        if last.year() == now.year() && last.month() == now.month() && last.day() == now.day() {
            return false;
        }
    }
    true
}

/// Offers a due routine once: same local time within 20 minutes on a weekday
/// it happened, not already offered today, and not already accepted/declined.
/// Marks `lastOfferedAt` and persists; the caller speaks the returned line.
pub fn offer_due_at(routines: &mut [Routine], now: DateTime<Local>) -> Option<RoutineOffer> {
    let mut due_index: Option<usize> = None;
    for (index, routine) in routines.iter().enumerate() {
        if !should_offer(routine, now) {
            continue;
        }
        let minute = now.hour() as i64 * 60 + now.minute() as i64;
        let weekday = now.weekday();
        for occurrence in &routine.occurrences {
            if occurrence.at.weekday() == weekday
                && (occurrence.at.hour() as i64 * 60 + occurrence.at.minute() as i64 - minute).abs()
                    <= START_WINDOW_MIN
            {
                due_index = Some(index);
                break;
            }
        }
        if due_index.is_some() {
            break;
        }
    }
    let index = due_index?;
    let routine = &mut routines[index];
    routine.last_offered_at = Some(now);
    let line = routine.offer_line();
    let offer = RoutineOffer {
        id: routine.id.clone(),
        name: routine.name.clone(),
        line,
    };
    save_routines(routines);
    Some(offer)
}

/// Checks saved routines for one that is due and offers it once.
pub fn offer_due(now: DateTime<Local>) -> Option<RoutineOffer> {
    let mut routines = load_routines();
    offer_due_at(&mut routines, now)
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum OfferDecision {
    Accepted,
    Later,
    Declined,
    Never,
}

fn parse_offer_answer(text: &str) -> Option<OfferDecision> {
    let said = text
        .trim()
        .to_lowercase()
        .trim_end_matches(['.', '?', '!'])
        .trim()
        .to_string();
    match said.as_str() {
        "never" | "never again" | "do not ask again" | "don't ask again" | "dont ask again"
        | "forget it" => Some(OfferDecision::Never),
        "no" | "nope" | "nah" | "non" | "cancel" | "no thanks" | "no thank you" => {
            Some(OfferDecision::Declined)
        }
        "later" | "not now" | "not today" | "maybe later" | "ask me later"
        | "remind me later" | "not yet" => Some(OfferDecision::Later),
        "yes" | "yeah" | "yep" | "yup" | "sure" | "ok" | "okay" | "oui" | "ouais" | "do it"
        | "run it" | "go ahead" | "please do" => Some(OfferDecision::Accepted),
        _ => None,
    }
}

#[derive(Clone, Debug)]
pub struct OfferReply {
    pub text: String,
    pub decision: OfferDecision,
    pub ran: bool,
    pub routine: Option<Routine>,
}

/// Applies a one-word answer to a pending offer. Accepted returns the routine
/// to run; the caller runs it with [`run_routine`]. Never runs anything here.
pub fn answer_offer_at(
    routines: &mut [Routine],
    pending_id: &str,
    text: &str,
    now: DateTime<Local>,
) -> Option<OfferReply> {
    let decision = parse_offer_answer(text)?;
    let index = routines.iter().position(|r| r.id == pending_id)?;
    let fresh = routines[index]
        .last_offered_at
        .map(|at| (now - at).num_seconds() <= OFFER_TIMEOUT_SECS)
        .unwrap_or(false);
    if !fresh {
        return None;
    }
    let name = routines[index].name.clone();
    match decision {
        OfferDecision::Accepted => {
            let routine = routines[index].clone();
            routines[index].decision = RoutineDecision::Accepted;
            save_routines(routines);
            let reply = format!("Okay. Running your {name}.");
            let _ = now;
            Some(OfferReply {
                text: reply,
                decision,
                ran: true,
                routine: Some(routine),
            })
        }
        OfferDecision::Later => {
            routines[index].decision = RoutineDecision::Later;
            routines[index].last_offered_at = None;
            save_routines(routines);
            Some(OfferReply {
                text: format!("Okay — I will ask again later about {name}."),
                decision,
                ran: false,
                routine: Some(routines[index].clone()),
            })
        }
        OfferDecision::Declined => {
            routines[index].decision = RoutineDecision::Declined;
            save_routines(routines);
            Some(OfferReply {
                text: format!("Okay — I won't ask about {name} again."),
                decision,
                ran: false,
                routine: Some(routines[index].clone()),
            })
        }
        OfferDecision::Never => {
            routines[index].decision = RoutineDecision::Never;
            save_routines(routines);
            Some(OfferReply {
                text: format!("Okay — I will never ask about {name} again."),
                decision,
                ran: false,
                routine: Some(routines[index].clone()),
            })
        }
    }
}

pub fn answer_offer(pending_id: &str, text: &str, now: DateTime<Local>) -> Option<OfferReply> {
    let mut routines = load_routines();
    answer_offer_at(&mut routines, pending_id, text, now)
}

/// Runs every step of a routine in order through `runner`. Logs the run line
/// once. Only called after the user said yes or named the routine.
pub fn run_routine_with(
    routine: &Routine,
    mut runner: impl FnMut(&str) -> Result<String, String>,
) -> String {
    println!(
        "NEXUS routine: run \"[redacted]\" steps={}",
        routine.steps.len()
    );
    let mut parts = Vec::new();
    let mut all_ok = true;
    for step in &routine.steps {
        let command = step.command();
        let result = if command.is_empty() {
            Err("no command".to_string())
        } else {
            runner(&command)
        };
        match result {
            Ok(message) => {
                let tidy = message.trim().trim_end_matches('.').to_string();
                parts.push(if tidy.is_empty() { step.noun() } else { tidy });
            }
            Err(_) => {
                all_ok = false;
                parts.push(format!("{} failed", step.noun()));
            }
        }
    }
    if all_ok {
        format!("Done: {}.", parts.join(", "))
    } else {
        format!("Partly done: {}.", parts.join(", "))
    }
}

/// Finds a routine named in an explicit request: "do my ski morning again",
/// "ski morning", "run the ski morning routine". None when it names none.
pub fn find_routine_for_utterance<'a>(routines: &'a [Routine], text: &str) -> Option<&'a Routine> {
    let lower = text.trim().to_lowercase();
    if lower.is_empty() {
        return None;
    }
    let tidy = lower.trim_end_matches(['.', '?', '!']).trim();
    for routine in routines {
        let name = routine.name.to_lowercase();
        if name.is_empty() {
            continue;
        }
        let candidates = [
            format!("{name} again"),
            name.clone(),
        ];
        for candidate in &candidates {
            for prefix in ["do my ", "run my ", "start my ", "replay my ", "do ", "run ", "start ", "replay ", "my "] {
                if tidy == format!("{prefix}{candidate}") {
                    return Some(routine);
                }
            }
        }
        if tidy.contains(&name)
            && ["do", "run", "start", "again", "routine"]
                .iter()
                .any(|w| tidy.split(|c: char| !c.is_alphanumeric()).any(|t| t == *w))
        {
            return Some(routine);
        }
    }
    None
}

/// Parses "what time did I leave for ski last time?" and answers from the
/// history. None when the question is not that kind. When the question is
/// that kind but nothing real was recorded, says so instead of inventing one.
pub fn answer_last_time_question_from(
    history: &[Value],
    text: &str,
) -> Option<String> {
    let lower = text.trim().to_lowercase();
    if !(lower.starts_with("what time did i ") || lower.starts_with("when did i ")) {
        return None;
    }
    if !lower.contains("last") {
        return None;
    }
    let without_end = lower.trim_end_matches(['.', '?', '!']).trim();
    let mut rest = without_end
        .strip_prefix("what time did i ")
        .or_else(|| without_end.strip_prefix("when did i "))?
        .trim()
        .to_string();
    if let Some(stripped) = rest.strip_suffix(" last time") {
        rest = stripped.trim().to_string();
    } else if let Some(stripped) = rest.strip_suffix(" last") {
        rest = stripped.trim().to_string();
    } else {
        return None;
    }
    // Optional verb from the phone's grammar, longest first.
    const VERBS: [&str; 10] = [
        "get up", "wake up", "leave", "go", "head", "start", "do", "set", "open", "run",
    ];
    let mut verb = String::new();
    for candidate in VERBS {
        if rest == candidate || rest.starts_with(&format!("{candidate} ")) {
            verb = candidate.to_string();
            rest = rest[candidate.len()..].trim().to_string();
            break;
        }
    }
    for prep in ["for ", "to "] {
        if let Some(stripped) = rest.strip_prefix(prep) {
            rest = stripped.trim().to_string();
            break;
        }
    }
    let subject = rest.trim().to_string();
    let keyword = if subject.is_empty() { verb.clone() } else { subject };
    if keyword.is_empty() {
        return None;
    }
    let observations: Vec<Observation> = history
        .iter()
        .filter_map(|value| parse_observation(&value.to_string()))
        .collect();
    let mut found: Option<&Observation> = None;
    for o in observations.iter().rev() {
        let hay = o.haystack();
        if hay.contains(&keyword) {
            if verb == "leave"
                && !hay.contains("leave")
                && !o.action.contains("leave")
                && !o.label.to_lowercase().contains("left")
            {
                continue;
            }
            found = Some(o);
            break;
        }
    }
    let Some(found) = found else {
        return Some("I don't have a recorded time yet.".to_string());
    };
    let time = time_label(found.at);
    let date = long_date(found.at);
    if verb == "leave" || found.action.contains("leave") {
        return Some(format!(
            "You left for {keyword} last time at {time} on {date}."
        ));
    }
    Some(format!("You did {keyword} last time at {time} on {date}."))
}

pub fn answer_last_time_question(text: &str) -> Option<String> {
    let history = history_observations();
    answer_last_time_question_from(&history, text)
}

/// Anything the PC routine layer owns for one spoken utterance: an answer to
/// a pending offer, a "last time" question, or an explicit routine request.
#[derive(Clone, Debug)]
pub enum RoutineHandling {
    /// An offer answer or last-time reply to show and say.
    Reply(String),
    /// The user asked for a routine by name; run it with `run_routine_with`.
    Run(Routine),
}

pub fn handle_utterance(
    pending_offer: &mut Option<String>,
    text: &str,
    now: DateTime<Local>,
) -> Option<RoutineHandling> {
    if let Some(id) = pending_offer.clone() {
        if let Some(reply) = answer_offer(&id, text, now) {
            *pending_offer = None;
            if let Some(routine) = reply.routine {
                if reply.ran {
                    return Some(RoutineHandling::Run(routine));
                }
            }
            return Some(RoutineHandling::Reply(reply.text));
        }
        // An unrelated phrase means the user moved on; the old offer must not
        // swallow a later unrelated "yes". A bare wake word leaves it open.
        if !text.trim().is_empty() {
            *pending_offer = None;
        }
    }
    if let Some(reply) = answer_last_time_question(text) {
        return Some(RoutineHandling::Reply(reply));
    }
    let routines = load_routines();
    if let Some(routine) = find_routine_for_utterance(&routines, text) {
        return Some(RoutineHandling::Run(routine.clone()));
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use chrono::TimeZone;

    fn at(y: i32, m: u32, d: u32, h: u32, min: u32) -> DateTime<Local> {
        Local.with_ymd_and_hms(y, m, d, h, min, 0).unwrap()
    }

    fn obs(action: &str, command: &str, when: DateTime<Local>) -> Observation {
        Observation {
            action: action.to_string(),
            at: when,
            command: command.to_string(),
            label: command.to_string(),
        }
    }

    fn ski_history() -> Vec<Observation> {
        let mut list = Vec::new();
        for (d, h, m) in [(7, 7, 0), (14, 7, 5), (21, 6, 55)] {
            let base = at(2026, 12, d, h, m);
            list.push(obs("pc_action", "open Firefox", base));
            list.push(obs("pc_action", "leave for ski", base + chrono::Duration::minutes(2)));
            list.push(obs("pc_action", "scroll down", base + chrono::Duration::minutes(5)));
        }
        list
    }

    fn routines_from_ski() -> Vec<Routine> {
        let mut routines = detect(&ski_history());
        // Label them like the phone's leave routine for the offer line.
        for r in &mut routines {
            if r.name.is_empty() {
                r.name = "ski morning".to_string();
            }
        }
        routines
    }

    #[test]
    fn same_sequence_on_three_days_detects_one_routine() {
        let routines = detect(&ski_history());
        assert_eq!(routines.len(), 1);
        assert_eq!(routines[0].steps.len(), 3);
        assert_eq!(routines[0].name, "ski morning");
        assert!(routines[0].occurrences.len() == 3);
    }

    #[test]
    fn fewer_than_three_days_and_far_times_do_not_detect() {
        let two = &ski_history()[..6];
        assert!(detect(two).is_empty());

        let mut far = Vec::new();
        for (d, h) in [(7, 7), (14, 8), (21, 9)] {
            let base = at(2026, 12, d, h, 0);
            far.push(obs("pc_action", "open Firefox", base));
            far.push(obs("pc_action", "open calculator", base + chrono::Duration::minutes(2)));
        }
        assert!(detect(&far).is_empty());
    }

    #[test]
    fn offer_is_once_per_day_and_never_runs_on_its_own() {
        let mut routines = routines_from_ski();
        let monday = at(2026, 12, 28, 7, 10);
        let offer = offer_due_at(&mut routines, monday).expect("offer due on Monday 07:10");
        assert!(offer.line.contains("Want me to do your"));
        assert_eq!(routines[0].decision, RoutineDecision::None);
        // Same day again: not offered again.
        assert!(offer_due_at(&mut routines, monday + chrono::Duration::minutes(5)).is_none());
        // Next week: offered again while undecided.
        assert!(offer_due_at(&mut routines, monday + chrono::Duration::days(7)).is_some());
    }

    #[test]
    fn routine_runs_only_on_yes_and_no_or_never_stops_offers() {
        let mut routines = routines_from_ski();
        let monday = at(2026, 12, 28, 7, 10);
        let offer = offer_due_at(&mut routines, monday).unwrap();

        // Not an answer: nothing changes.
        assert!(answer_offer_at(&mut routines, &offer.id, "maybe", monday).is_none());
        assert_eq!(routines[0].decision, RoutineDecision::None);

        // "later": no run, may ask again next week.
        let later = answer_offer_at(&mut routines, &offer.id, "later", monday).unwrap();
        assert!(!later.ran);
        assert_eq!(routines[0].decision, RoutineDecision::Later);
        let offer2 = offer_due_at(&mut routines, monday + chrono::Duration::days(7))
            .expect("later allows the next offer");

        // "yes": runs every step, in order.
        let yes = answer_offer_at(&mut routines, &offer2.id, "yes", monday).unwrap();
        assert!(yes.ran);
        let routine = yes.routine.unwrap();
        let mut ran = Vec::new();
        let summary = run_routine_with(&routine, |cmd| {
            ran.push(cmd.to_string());
            Ok(format!("did {cmd}"))
        });
        assert_eq!(ran, vec!["open Firefox", "leave for ski", "scroll down"]);
        assert_eq!(
            summary,
            "Done: did open Firefox, did leave for ski, did scroll down."
        );
        assert_eq!(routines[0].decision, RoutineDecision::Accepted);
        // Accepted is never offered again.
        assert!(offer_due_at(&mut routines, monday + chrono::Duration::days(14)).is_none());

        // "never" also stops offers.
        let mut never_routines = routines_from_ski();
        let o = offer_due_at(&mut never_routines, monday).unwrap();
        let never = answer_offer_at(&mut never_routines, &o.id, "never", monday).unwrap();
        assert!(!never.ran);
        assert_eq!(never_routines[0].decision, RoutineDecision::Never);
        assert!(offer_due_at(&mut never_routines, monday + chrono::Duration::days(7)).is_none());
    }

    #[test]
    fn last_time_answer_comes_from_the_log_and_is_honest_when_missing() {
        let mut history = Vec::new();
        history.push(json!({
            "action": "pc_action",
            "at": at(2026, 12, 21, 6, 55).to_rfc3339(),
            "params": { "command": "leave for ski" },
            "label": "leave for ski",
        }));
        history.push(json!({
            "action": "pc_action",
            "at": at(2026, 12, 22, 7, 5).to_rfc3339(),
            "params": { "command": "open Firefox" },
            "label": "open Firefox",
        }));
        let answer = answer_last_time_question_from(
            &history,
            "what time did I leave for ski last time?",
        )
        .unwrap();
        assert!(answer.contains("6:55"), "{answer}");
        assert!(answer.contains("Monday 21 December 2026"), "{answer}");
        assert!(answer.starts_with("You left for ski last time at"), "{answer}");

        // No recorded entry: honest answer, never an invented time.
        let missing = answer_last_time_question_from(
            &history,
            "what time did I leave for school last time?",
        )
        .unwrap();
        assert_eq!(missing, "I don't have a recorded time yet.");

        // Not a last-time question.
        assert!(answer_last_time_question_from(&history, "what time is it").is_none());
    }

    #[test]
    fn explicit_routine_request_is_found_by_name() {
        let mut routines = routines_from_ski();
        routines[0].name = "ski morning".to_string();
        let found = find_routine_for_utterance(&routines, "do my ski morning again").unwrap();
        assert_eq!(found.name, "ski morning");
        assert!(find_routine_for_utterance(&routines, "open chrome").is_none());
    }

    #[test]
    fn stale_routine_offer_is_not_accepted_later() {
        let mut routines = routines_from_ski();
        let monday = at(2026, 12, 28, 7, 10);
        let offer = offer_due_at(&mut routines, monday).unwrap();
        // Five minutes later a "yes" is no longer an answer to this offer.
        assert!(answer_offer_at(
            &mut routines,
            &offer.id,
            "yes",
            monday + chrono::Duration::minutes(5)
        )
        .is_none());
        assert_eq!(routines[0].decision, RoutineDecision::None);
        // Inside the window it still runs.
        let yes = answer_offer_at(
            &mut routines,
            &offer.id,
            "yes",
            monday + chrono::Duration::seconds(60),
        )
        .unwrap();
        assert!(yes.ran);
    }

    #[test]
    fn routine_json_round_trips_decisions_and_offer_time() {
        let mut routines = routines_from_ski();
        let monday = at(2026, 12, 28, 7, 10);
        offer_due_at(&mut routines, monday).unwrap();
        let saved = routines[0].to_json();
        let loaded = Routine::from_json(&saved).unwrap();
        assert_eq!(loaded.name, routines[0].name);
        assert_eq!(loaded.steps.len(), 3);
        assert_eq!(loaded.occurrences.len(), 3);
        assert_eq!(loaded.last_offered_at, Some(monday));
    }

    #[test]
    fn alarm_and_timer_params_are_strict_and_refuse_cross_fields() {
        let base_occ = json!([]);
        let routine = |action: &str, params: Value| {
            json!({
                "id": "r-1",
                "name": "wake",
                "steps": [
                    {"action": action, "params": params},
                    {"action": "leave", "params": {}}
                ],
                "occurrences": base_occ
            })
        };
        assert!(Routine::from_json(&routine("alarm_set", json!({"hour": 7, "minute": 0}))).is_some());
        assert!(Routine::from_json(&routine("timer_set", json!({"seconds": 300}))).is_some());
        for (action, params) in [
            ("alarm_set", json!({"hour": 24, "minute": 0})),
            ("alarm_set", json!({"hour": 7, "minute": 60})),
            ("alarm_set", json!({"hour": 7, "minute": 0, "seconds": 300})),
            ("alarm_set", json!({"hour": 7})),
            ("alarm_set", json!({"hour": "7", "minute": 0})),
            ("timer_set", json!({"seconds": 0})),
            ("timer_set", json!({"seconds": 604801})),
            ("timer_set", json!({"seconds": 300, "hour": 7})),
            ("timer_set", json!({"seconds": 300, "minutes": 5})),
            ("timer_set", json!({"seconds": "300"})),
        ] {
            assert!(
                Routine::from_json(&routine(action, params.clone())).is_none(),
                "accepted {action} {params}"
            );
        }
    }
}
