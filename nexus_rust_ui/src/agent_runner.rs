//! Real automation runner: the same fast path, Ollama planner, plan validator,
//! approval gate, Wi-Fi tools and execution summary that Flutter's
//! `lib/core/agent/` uses for a manual "Run now".

use std::io::Write;
use std::process::{Command, Stdio};

use serde_json::{json, Value};

pub struct AgentOutcome {
    pub said: String,
    pub ok: bool,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Risk {
    Read,
    Change,
    Destructive,
}

impl Risk {
    fn name(self) -> &'static str {
        match self {
            Risk::Read => "read",
            Risk::Change => "change",
            Risk::Destructive => "destructive",
        }
    }
    fn label(self) -> &'static str {
        match self {
            Risk::Read => "reading",
            Risk::Change => "a change",
            Risk::Destructive => "destructive",
        }
    }
    fn level(self) -> &'static str {
        match self {
            Risk::Read => "low",
            Risk::Change => "medium",
            Risk::Destructive => "high",
        }
    }
}

struct ToolArg {
    name: &'static str,
    example: &'static str,
}

struct ToolMeta {
    name: &'static str,
    description: &'static str,
    risk: Risk,
    args: &'static [ToolArg],
}

const NO_ARGS: &[ToolArg] = &[];
const CHANGE_ARGS: &[ToolArg] = &[
    ToolArg { name: "connection", example: "my-network" },
    ToolArg { name: "value", example: "" },
];

const TOOLS: &[ToolMeta] = &[
    ToolMeta {
        name: "wifi_status",
        description: "Read the Wi-Fi connection, band, signal and link rate. Changes nothing.",
        risk: Risk::Read,
        args: NO_ARGS,
    },
    ToolMeta {
        name: "wifi_signal",
        description: "Read the signal strength of the Wi-Fi this PC is on. Changes nothing.",
        risk: Risk::Read,
        args: NO_ARGS,
    },
    ToolMeta {
        name: "wifi_speed",
        description: "Read the Wi-Fi link rate and measure the latency to the gateway. Changes nothing.",
        risk: Risk::Read,
        args: NO_ARGS,
    },
    ToolMeta {
        name: "wifi_band_set",
        description: "Set the Wi-Fi band a connection uses: auto, bg (2.4 GHz only) or a (5 GHz only). Arms a revert timer before changing anything.",
        risk: Risk::Change,
        args: CHANGE_ARGS,
    },
    ToolMeta {
        name: "wifi_powersave_set",
        description: "Set Wi-Fi power saving on a connection: 0 default, 1 off (fastest), 2 on, 3 aggressive. Arms a revert timer before changing anything.",
        risk: Risk::Change,
        args: CHANGE_ARGS,
    },
    ToolMeta {
        name: "wifi_dns_set",
        description: "Set the DNS servers on a connection, comma separated, or empty to go back to automatic. Arms a revert timer before changing anything.",
        risk: Risk::Change,
        args: CHANGE_ARGS,
    },
];

fn tool_example(tool: &ToolMeta, arg: &str) -> &'static str {
    match (tool.name, arg) {
        ("wifi_band_set", "value") => "auto",
        ("wifi_powersave_set", "value") => "1",
        ("wifi_dns_set", "value") => "1.1.1.1,1.0.0.1",
        _ => "text",
    }
}

fn lookup(name: &str) -> Option<&'static ToolMeta> {
    TOOLS.iter().find(|t| t.name == name.trim())
}

fn declaration(tool: &ToolMeta) -> String {
    let parts: Vec<String> = tool
        .args
        .iter()
        .map(|arg| {
            let example = if arg.example.is_empty() {
                tool_example(tool, arg.name)
            } else {
                arg.example
            };
            format!("\"{}\": \"{example}\"", arg.name)
        })
        .collect();
    format!("{} {{{}}}", tool.name, parts.join(", "))
}

fn catalogue() -> String {
    let mut sorted: Vec<&ToolMeta> = TOOLS.iter().collect();
    sorted.sort_by(|a, b| a.name.cmp(b.name));
    sorted
        .iter()
        .map(|tool| {
            format!(
                "- {}\n  {} [{}]",
                declaration(tool),
                tool.description,
                tool.risk.label()
            )
        })
        .collect::<Vec<_>>()
        .join("\n")
}

fn string_schema() -> Value {
    json!({ "type": "string" })
}

fn plan_schema() -> Value {
    let mut sorted: Vec<&ToolMeta> = TOOLS.iter().collect();
    sorted.sort_by(|a, b| a.name.cmp(b.name));
    let branches: Vec<Value> = sorted
        .iter()
        .map(|tool| {
            let mut props = serde_json::Map::new();
            for arg in tool.args {
                props.insert(arg.name.to_string(), string_schema());
            }
            json!({
                "type": "object",
                "properties": {
                    "tool": { "type": "string", "enum": [tool.name] },
                    "args": {
                        "type": "object",
                        "properties": Value::Object(props),
                        "additionalProperties": false
                    },
                    "description": { "type": "string" }
                },
                "required": ["tool", "args", "description"],
                "additionalProperties": false
            })
        })
        .collect();
    json!({
        "type": "object",
        "properties": {
            "goal": { "type": "string" },
            "steps": { "type": "array", "items": { "anyOf": branches } },
            "questions": { "type": "array", "items": { "type": "string" } }
        },
        "required": ["goal", "steps", "questions"]
    })
}

fn prompt_for(goal: &str) -> String {
    let schema = serde_json::to_string_pretty(&plan_schema()).unwrap_or_default();
    format!(
        "\nYou plan one task at a time, from the tools below and nothing else:\n{}\n\nThe ask: {goal}\n\nAnswer with JSON and nothing else, matching this schema exactly:\n{schema}\n\nRules:\n- A tool name must come from the list. There is no other tool.\n- Put every argument a step needs in its \"args\". If the user never said it, put one plain question in \"questions\" instead of guessing.\n- Never write a risk tier: each tool already has one.\n- A destructive step's description has to name the device it affects.\n- If the ask is a question rather than something to do, leave \"steps\" empty and put what you need in \"questions\".\n",
        catalogue()
    )
}

fn repair_prompt(goal: &str, faults: &[String]) -> String {
    let schema = serde_json::to_string_pretty(&plan_schema()).unwrap_or_default();
    let listed = faults
        .iter()
        .map(|f| format!("- {f}"))
        .collect::<Vec<_>>()
        .join("\n");
    format!(
        "\nYour last answer could not be used:\n{listed}\n\nThe ask: {goal}\n\nAnswer again with JSON only, matching this schema exactly:\n{schema}\n\nFix exactly what is listed above and change nothing else. A tool name must come from the list, and a step may only carry the arguments its own tool declares — never another tool's. Anything the user never said is one question in \"questions\" rather than a guess or an invented argument.\n"
    )
}

// ---------------------------------------------------------------------------
// Ollama backend
// ---------------------------------------------------------------------------

const BASE_URL: &str = "http://127.0.0.1:11434";

fn curl_error(output: &std::process::Output) -> String {
    match output.status.code() {
        Some(28) => "TimeoutException after 0:02:30.000000: Future not completed".to_string(),
        Some(7) => "Connection refused".to_string(),
        _ => {
            let err = String::from_utf8_lossy(&output.stderr);
            err.lines()
                .next()
                .map(str::trim)
                .filter(|line| !line.is_empty())
                .unwrap_or("Connection failed")
                .to_string()
        }
    }
}

fn run_curl(url: &str, body: Option<&str>, timeout_s: u64) -> Result<(u16, String), String> {
    let mut cmd = Command::new("curl");
    cmd.args([
        "-sS",
        "--noproxy",
        "*",
        "--max-time",
        &timeout_s.to_string(),
        "-w",
        "\n__NEXUS_STATUS__%{http_code}",
    ]);
    if let Some(body) = body {
        cmd.arg(url);
        cmd.args([
            "-X",
            "POST",
            "-H",
            "content-type: application/json",
            "--data-binary",
            "@-",
        ]);
        cmd.stdin(Stdio::piped());
        cmd.stdout(Stdio::piped());
        cmd.stderr(Stdio::piped());
        let mut child = cmd.spawn().map_err(|e| format!("{e}"))?;
        if let Some(mut stdin) = child.stdin.take() {
            let _ = stdin.write_all(body.as_bytes());
        }
        let output = child.wait_with_output().map_err(|e| format!("{e}"))?;
        let raw = String::from_utf8_lossy(&output.stdout).to_string();
        let marker = "__NEXUS_STATUS__";
        let Some(pos) = raw.rfind(marker) else {
            return Err(curl_error(&output));
        };
        let text = raw[..pos].trim_end_matches('\n').to_string();
        let status = raw[pos + marker.len()..].trim().parse::<u16>().unwrap_or(0);
        if status == 0 {
            return Err(curl_error(&output));
        }
        Ok((status, text))
    } else {
        cmd.arg(url);
        cmd.stdout(Stdio::piped());
        cmd.stderr(Stdio::piped());
        let output = cmd.output().map_err(|e| format!("{e}"))?;
        let raw = String::from_utf8_lossy(&output.stdout).to_string();
        let marker = "__NEXUS_STATUS__";
        let Some(pos) = raw.rfind(marker) else {
            return Err(curl_error(&output));
        };
        let text = raw[..pos].trim_end_matches('\n').to_string();
        let status = raw[pos + marker.len()..].trim().parse::<u16>().unwrap_or(0);
        if status == 0 {
            return Err(curl_error(&output));
        }
        Ok((status, text))
    }
}

fn resolve_model() -> Result<String, String> {
    let (status, text) = run_curl(&format!("{BASE_URL}/api/tags"), None, 5).map_err(|_| {
        format!("Ollama is not answering at {BASE_URL} (Connection refused). Start it, or install it, and try again.")
    })?;
    if status != 200 {
        return Err(format!("Ollama answered {status} for /api/tags."));
    }
    let json: Value = serde_json::from_str(&text)
        .map_err(|_| "Ollama’s model list was not readable.".to_string())?;
    let mut installed: Vec<(String, i64)> = Vec::new();
    for entry in json
        .get("models")
        .and_then(|v| v.as_array())
        .cloned()
        .unwrap_or_default()
    {
        let Some(obj) = entry.as_object() else { continue };
        let name = obj
            .get("name")
            .map(|v| v.to_string())
            .unwrap_or_default()
            .trim_matches('"')
            .trim()
            .to_string();
        if name.is_empty() {
            continue;
        }
        let size = obj.get("size").and_then(|v| v.as_i64()).unwrap_or(0);
        installed.push((name, size));
    }
    if installed.is_empty() {
        return Err(
            "Ollama is running but has no model installed. Pull one first, for example “ollama pull llama3.2”."
                .to_string(),
        );
    }
    installed.sort_by(|a, b| b.1.cmp(&a.1));
    Ok(installed.remove(0).0)
}

fn generate(model: &str, prompt: &str) -> Result<String, String> {
    let body = json!({
        "model": model,
        "prompt": prompt,
        "stream": false,
        "format": plan_schema(),
        "options": { "temperature": 0.1, "num_predict": 500 },
    })
    .to_string();
    let (status, text) = run_curl(&format!("{BASE_URL}/api/generate"), Some(&body), 150)
        .map_err(|e| format!("the model call to {BASE_URL} failed ({e})."))?;
    if status != 200 {
        return Err(format!("Ollama answered {status} for /api/generate."));
    }
    let decoded: Value = serde_json::from_str(&text)
        .map_err(|_| "Ollama’s reply was not readable JSON.".to_string())?;
    let Some(obj) = decoded.as_object() else {
        return Err("Ollama’s reply was not an object.".to_string());
    };
    Ok(obj
        .get("response")
        .map(|v| match v {
            Value::String(s) => s.clone(),
            other => other.to_string(),
        })
        .unwrap_or_default())
}

// ---------------------------------------------------------------------------
// Fast path
// ---------------------------------------------------------------------------

#[derive(Clone)]
struct ProposedStep {
    tool: String,
    args: serde_json::Map<String, Value>,
    description: String,
}

#[derive(Clone)]
struct ProposedPlan {
    goal: String,
    readable: bool,
    steps: Vec<ProposedStep>,
    questions: Vec<String>,
}

impl ProposedPlan {
    fn unreadable(goal: &str) -> Self {
        Self {
            goal: goal.to_string(),
            readable: false,
            steps: Vec::new(),
            questions: Vec::new(),
        }
    }
    fn question(goal: &str, question: &str) -> Self {
        Self {
            goal: goal.to_string(),
            readable: true,
            steps: Vec::new(),
            questions: vec![question.to_string()],
        }
    }
    fn read_step(goal: &str, tool: &str, description: &str) -> Self {
        Self {
            goal: goal.to_string(),
            readable: true,
            steps: vec![ProposedStep {
                tool: tool.to_string(),
                args: serde_json::Map::new(),
                description: description.to_string(),
            }],
            questions: Vec::new(),
        }
    }
    fn change_step(
        goal: &str,
        tool: &str,
        connection: &str,
        value: &str,
        description: &str,
    ) -> Self {
        let mut args = serde_json::Map::new();
        args.insert("connection".to_string(), Value::String(connection.to_string()));
        args.insert("value".to_string(), Value::String(value.to_string()));
        Self {
            goal: goal.to_string(),
            readable: true,
            steps: vec![ProposedStep {
                tool: tool.to_string(),
                args,
                description: description.to_string(),
            }],
            questions: Vec::new(),
        }
    }
}

fn words(lower: &str) -> Vec<&str> {
    lower
        .split(|c: char| !c.is_ascii_alphanumeric() && c != '.' && c != '-')
        .filter(|w| !w.is_empty())
        .collect()
}

fn has_word(lower: &str, word: &str) -> bool {
    words(lower).iter().any(|w| *w == word)
}

fn current_wifi_connection() -> Option<String> {
    let output = Command::new("nmcli")
        .args(["-t", "-f", "DEVICE,TYPE,STATE,CONNECTION", "device", "status"])
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&output.stdout);
    for line in text.lines() {
        let fields = split_nmcli_line(line);
        if fields.len() >= 4 && fields[1] == "wifi" && fields[2].starts_with("connected") {
            if !fields[3].is_empty() {
                return Some(fields[3].clone());
            }
        }
    }
    None
}

fn fast_plan(goal: &str) -> Option<ProposedPlan> {
    let lower = goal.to_lowercase();
    let changing = ["set", "change", "switch", "turn", "make", "use", "force", "lock", "fix"]
        .iter()
        .any(|verb| has_word(&lower, verb));
    if changing && has_word(&lower, "dns") {
        let servers: Vec<String> = words(&lower)
            .into_iter()
            .filter(|word| {
                let parts: Vec<&str> = word.split('.').collect();
                parts.len() == 4
                    && parts
                        .iter()
                        .all(|p| !p.is_empty() && p.len() <= 3 && p.chars().all(|c| c.is_ascii_digit()))
            })
            .map(str::to_string)
            .collect();
        if servers.is_empty() {
            return Some(ProposedPlan::question(
                goal,
                "Which DNS servers should I use? Say the addresses, for example 1.1.1.1 and 1.0.0.1.",
            ));
        }
        let Some(connection) = current_wifi_connection() else {
            return Some(ProposedPlan::question(
                goal,
                "Which Wi-Fi connection should I set the DNS servers on?",
            ));
        };
        return Some(ProposedPlan::change_step(
            goal,
            "wifi_dns_set",
            &connection,
            &servers.join(","),
            &format!(
                "Set the DNS servers of “{connection}” to {}",
                servers.join(", ")
            ),
        ));
    }
    if changing
        && (lower.contains("2.4") || lower.contains("5 ghz") || lower.contains("5ghz") || has_word(&lower, "5g") || has_word(&lower, "ghz") || has_word(&lower, "band"))
    {
        let (value, label) = if has_word(&lower, "auto") || has_word(&lower, "automatic") || has_word(&lower, "best") {
            ("", "automatic (best band)")
        } else if lower.contains("5 ghz") || lower.contains("5ghz") || has_word(&lower, "5g") || has_word(&lower, "ghz") {
            ("a", "5 GHz only")
        } else if lower.contains("2.4") {
            ("bg", "2.4 GHz only")
        } else {
            return Some(ProposedPlan::question(
                goal,
                "Which band should I use: 2.4 GHz only, 5 GHz only, or automatic?",
            ));
        };
        let Some(connection) = current_wifi_connection() else {
            return Some(ProposedPlan::question(
                goal,
                "Which Wi-Fi connection should I change the band on?",
            ));
        };
        return Some(ProposedPlan::change_step(
            goal,
            "wifi_band_set",
            &connection,
            value,
            &format!("Switch the Wi-Fi band of “{connection}” to {label}"),
        ));
    }
    if changing && lower.contains("power sav") {
        let (value, label) = if has_word(&lower, "off") || has_word(&lower, "disable") || has_word(&lower, "disabled") || has_word(&lower, "never") {
            ("1", "off (fastest)")
        } else if has_word(&lower, "aggressive") || has_word(&lower, "maximum") || has_word(&lower, "max") {
            ("3", "aggressive")
        } else if has_word(&lower, "on") || has_word(&lower, "enable") || has_word(&lower, "enabled") {
            ("2", "on")
        } else {
            return Some(ProposedPlan::question(
                goal,
                "Should Wi-Fi power saving be off (fastest), on, or left at the default?",
            ));
        };
        let Some(connection) = current_wifi_connection() else {
            return Some(ProposedPlan::question(
                goal,
                "Which Wi-Fi connection should I change power saving on?",
            ));
        };
        return Some(ProposedPlan::change_step(
            goal,
            "wifi_powersave_set",
            &connection,
            value,
            &format!("Set Wi-Fi power saving of “{connection}” to {label}"),
        ));
    }
    let status_word = ["wifi", "wi-fi", "network", "connection"].iter().any(|w| has_word(&lower, w));
    let status_tail = ["status", "state", "settings", "details"].iter().any(|w| has_word(&lower, w));
    if (status_word && status_tail)
        || lower.contains("am i connected")
        || lower.contains("am i online")
    {
        return Some(ProposedPlan::read_step(
            goal,
            "wifi_status",
            "Read the Wi-Fi status",
        ));
    }
    if has_word(&lower, "signal") {
        return Some(ProposedPlan::read_step(
            goal,
            "wifi_signal",
            "Read the Wi-Fi signal strength",
        ));
    }
    if ["link rate", "latency", "how fast", "speed test", "throughput"]
        .iter()
        .any(|phrase| lower.contains(phrase))
    {
        return Some(ProposedPlan::read_step(
            goal,
            "wifi_speed",
            "Read the link rate and measure the gateway latency",
        ));
    }
    None
}

// ---------------------------------------------------------------------------
// Read proposal + validator
// ---------------------------------------------------------------------------

fn read_proposal(reply: &str, goal: &str) -> ProposedPlan {
    let Some(start) = reply.find('{') else {
        return ProposedPlan::unreadable(goal);
    };
    let Some(end) = reply.rfind('}') else {
        return ProposedPlan::unreadable(goal);
    };
    if end <= start {
        return ProposedPlan::unreadable(goal);
    }
    let Ok(decoded) = serde_json::from_str::<Value>(&reply[start..=end]) else {
        return ProposedPlan::unreadable(goal);
    };
    let Some(map) = decoded.as_object() else {
        return ProposedPlan::unreadable(goal);
    };
    let questions: Vec<String> = map
        .get("questions")
        .and_then(|v| v.as_array())
        .into_iter()
        .flatten()
        .map(|q| q.as_str().map(str::to_string).unwrap_or_else(|| q.to_string()))
        .map(|q| q.trim().to_string())
        .filter(|q| !q.is_empty())
        .collect();
    let mut steps = Vec::new();
    for raw in map.get("steps").and_then(|v| v.as_array()).into_iter().flatten() {
        let Some(step) = raw.as_object() else { continue };
        let tool = step
            .get("tool")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_string();
        let mut args = step
            .get("args")
            .and_then(|v| v.as_object())
            .cloned()
            .unwrap_or_default();
        args.remove("risk");
        let description = step
            .get("description")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        steps.push(ProposedStep { tool, args, description });
    }
    let stated = map
        .get("goal")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .to_string();
    ProposedPlan {
        goal: if stated.is_empty() { goal.to_string() } else { stated },
        readable: true,
        steps,
        questions,
    }
}

struct ValidStep {
    tool: &'static str,
    risk: Risk,
    description: String,
    args: serde_json::Map<String, Value>,
}

#[derive(Default)]
struct Validation {
    faults: Vec<String>,
    questions: Vec<String>,
    steps: Vec<ValidStep>,
}

impl Validation {
    fn rejected(&self) -> bool {
        !self.faults.is_empty() || !self.questions.is_empty()
    }
    fn answerable(&self) -> bool {
        !self.rejected() || (self.faults.is_empty() && !self.questions.is_empty())
    }
}

fn validate(proposed: &ProposedPlan) -> Validation {
    let mut out = Validation {
        questions: proposed.questions.clone(),
        ..Default::default()
    };
    if !proposed.readable {
        out.faults
            .push("I could not read a plan out of what the model wrote.".to_string());
    }
    if proposed.readable && proposed.steps.is_empty() && proposed.questions.is_empty() {
        out.faults.push("The plan has no steps.".to_string());
    }
    if proposed.steps.len() > 8 {
        out.faults.push(format!(
            "The plan has {} steps; more than 8 is a model going round in circles, so nothing ran.",
            proposed.steps.len()
        ));
    }
    for step in &proposed.steps {
        let Some(tool) = lookup(&step.tool) else {
            out.faults.push(format!(
                "“{}” is not a tool I have, so nothing in this plan ran.",
                step.tool
            ));
            continue;
        };
        let mut sound = true;
        let mut missing = Vec::new();
        for arg in tool.args {
            match step.args.get(arg.name) {
                None => missing.push(arg.name),
                Some(Value::String(text)) if !text.trim().is_empty() => {}
                Some(_) => {
                    out.faults
                        .push(format!("{}: “{}” has to be some text.", tool.name, arg.name));
                    sound = false;
                }
            }
        }
        if !missing.is_empty() {
            let named = missing
                .iter()
                .map(|name| format!("“{}”", name.replace('_', " ")))
                .collect::<Vec<_>>()
                .join(" and ");
            out.questions
                .push(format!("What should {} use for {named}?", tool.name));
        }
        for key in step.args.keys() {
            if !tool.args.iter().any(|a| a.name == key) {
                out.faults
                    .push(format!("{} has no argument called “{key}”.", tool.name));
                sound = false;
            }
        }
        if step.description.trim().is_empty() {
            out.faults.push(format!(
                "{}: the step has no plain-words description.",
                tool.name
            ));
            sound = false;
        }
        if sound {
            out.steps.push(ValidStep {
                tool: tool.name,
                risk: tool.risk,
                description: step.description.trim().to_string(),
                args: step.args.clone(),
            });
        }
    }
    out
}

enum PlanError {
    Model(String),
    Rejected(Validation),
}

fn plan_goal(goal: &str) -> Result<Vec<ValidStep>, PlanError> {
    if let Some(known) = fast_plan(goal) {
        let checked = validate(&known);
        if checked.rejected() {
            return Err(PlanError::Rejected(checked));
        }
        return Ok(checked.steps);
    }
    let model = resolve_model().map_err(PlanError::Model)?;
    let mut last_validation = Validation::default();
    for attempt in 0..=2 {
        let prompt = if attempt == 0 {
            prompt_for(goal)
        } else {
            repair_prompt(goal, &last_validation.faults)
        };
        let reply = generate(&model, &prompt).map_err(PlanError::Model)?;
        let proposal = read_proposal(&reply, goal);
        let checked = validate(&proposal);
        if checked.answerable() {
            if checked.rejected() {
                return Err(PlanError::Rejected(checked));
            }
            return Ok(checked.steps);
        }
        last_validation = checked;
    }
    Err(PlanError::Rejected(last_validation))
}

fn not_a_plan(goal: &str, validation: &Validation) -> AgentOutcome {
    let mut said = Vec::new();
    said.extend(validation.faults.iter().cloned());
    said.extend(validation.questions.iter().cloned());
    let text = said.join(" ");
    let msg = if text.is_empty() {
        format!("not run: it could not make a plan for “{goal}”")
    } else {
        format!("not run: it could not make a plan for “{goal}”. {text}")
    };
    AgentOutcome { said: msg, ok: false }
}

// ---------------------------------------------------------------------------
// Tools
// ---------------------------------------------------------------------------

fn split_nmcli_line(line: &str) -> Vec<String> {
    let mut fields = Vec::new();
    let mut buffer = String::new();
    let mut chars = line.chars().peekable();
    while let Some(c) = chars.next() {
        if c == '\\' {
            if let Some(next) = chars.next() {
                buffer.push(next);
            }
            continue;
        }
        if c == ':' {
            fields.push(std::mem::take(&mut buffer));
            continue;
        }
        buffer.push(c);
    }
    fields.push(buffer);
    fields
}

struct WifiReport {
    device: String,
    connection: String,
    state: String,
    ssid: String,
    signal: i64,
    rate: String,
    frequency: String,
}

impl WifiReport {
    fn connected(&self) -> bool {
        self.state.starts_with("connected")
    }
    fn band(&self) -> String {
        let mhz: i64 = self
            .frequency
            .split(|c: char| !c.is_ascii_digit())
            .find(|p| !p.is_empty())
            .and_then(|p| p.parse().ok())
            .unwrap_or(0);
        if mhz == 0 {
            return String::new();
        }
        if mhz >= 4900 {
            format!("5 GHz ({})", self.frequency)
        } else {
            format!("2.4 GHz ({})", self.frequency)
        }
    }
    fn summary(&self) -> String {
        if !self.connected() {
            let state = if self.state.is_empty() {
                "not connected".to_string()
            } else {
                self.state.clone()
            };
            return format!("Wi-Fi on {} is {state}.", self.device);
        }
        let mut parts: Vec<String> = Vec::new();
        if !self.ssid.is_empty() {
            parts.push(self.ssid.clone());
        }
        if !self.band().is_empty() {
            parts.push(self.band());
        }
        if self.signal > 0 {
            parts.push(format!("signal {}%", self.signal));
        }
        if !self.rate.is_empty() && self.rate != "0 Mbit/s" {
            parts.push(format!("link {}", self.rate));
        }
        let shown = if parts.is_empty() {
            self.connection.clone()
        } else {
            parts.join(", ")
        };
        let suffix = if self.connection.is_empty() {
            String::new()
        } else {
            format!(" ({})", self.connection)
        };
        format!("Wi-Fi is on {shown}{suffix}.")
    }
}

fn read_wifi_report() -> WifiReport {
    let empty = WifiReport {
        device: String::new(),
        connection: String::new(),
        state: "not connected".to_string(),
        ssid: String::new(),
        signal: 0,
        rate: String::new(),
        frequency: String::new(),
    };
    let Ok(status) = Command::new("nmcli")
        .args(["-t", "-f", "DEVICE,TYPE,STATE,CONNECTION", "device", "status"])
        .output()
    else {
        return empty;
    };
    if !status.status.success() {
        return empty;
    }
    let text = String::from_utf8_lossy(&status.stdout);
    let mut active: Option<(String, String, String)> = None;
    for line in text.lines() {
        let fields = split_nmcli_line(line);
        if fields.len() >= 4 && fields[1] == "wifi" && fields[2].starts_with("connected") {
            active = Some((fields[0].clone(), fields[2].clone(), fields[3].clone()));
            break;
        }
    }
    let Some((device, state, connection)) = active else {
        return empty;
    };
    let mut report = WifiReport {
        device,
        connection,
        state,
        ssid: String::new(),
        signal: 0,
        rate: String::new(),
        frequency: String::new(),
    };
    if let Ok(scan) = Command::new("nmcli")
        .args([
            "-t",
            "-f",
            "IN-USE,SSID,SIGNAL,RATE,FREQ,SECURITY",
            "device",
            "wifi",
            "list",
            "--rescan",
            "no",
        ])
        .output()
    {
        if scan.status.success() {
            let text = String::from_utf8_lossy(&scan.stdout);
            for line in text.lines() {
                if let Some(rest) = line.trim().strip_prefix('*') {
                    let stripped = rest.strip_prefix(':').unwrap_or(rest);
                    let fields = split_nmcli_line(stripped);
                    if fields.len() >= 4 {
                        report.ssid = fields[0].clone();
                        report.signal = fields[1].trim().parse().unwrap_or(0);
                        report.rate = fields[2].clone();
                        report.frequency = fields[3].clone();
                    }
                    break;
                }
            }
        }
    }
    report
}

fn default_gateway() -> Option<String> {
    let output = Command::new("ip").arg("route").output().ok()?;
    if !output.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&output.stdout);
    for line in text.lines() {
        let trimmed = line.trim();
        if let Some(rest) = trimmed.strip_prefix("default via ") {
            if let Some(first) = rest.split_whitespace().next() {
                return Some(first.to_string());
            }
        }
    }
    None
}

fn gateway_latency() -> Option<(String, String, i64)> {
    let gateway = default_gateway()?;
    let ping = Command::new("ping")
        .args(["-c", "4", "-W", "2", &gateway])
        .output()
        .ok()?;
    if !ping.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&ping.stdout);
    let loss_pos = text.find("% packet loss")?;
    let loss_start = text[..loss_pos]
        .rfind(|c: char| !c.is_ascii_digit())
        .map(|i| i + 1)
        .unwrap_or(0);
    let loss: i64 = text[loss_start..loss_pos].trim().parse().ok()?;
    let eq = text.find("= ")?;
    let tail = &text[eq + 2..];
    let mut parts = tail.split('/');
    let _min = parts.next()?;
    let avg: f64 = parts.next()?.trim().parse().ok()?;
    let avg_text = if (avg.fract()).abs() < f64::EPSILON {
        format!("{avg:.1}")
    } else {
        format!("{avg}")
    };
    Some((gateway, avg_text, loss))
}

fn normalise_change(tool: &str, raw: &str) -> Option<String> {
    let value = raw.trim().to_lowercase();
    match tool {
        "wifi_band_set" => match value.as_str() {
            "auto" | "" | "automatic" => Some(String::new()),
            "bg" | "2.4" | "2.4ghz" | "2.4 ghz" => Some("bg".to_string()),
            "a" | "5" | "5ghz" | "5 ghz" => Some("a".to_string()),
            _ => None,
        },
        "wifi_powersave_set" => match value.as_str() {
            "0" | "default" => Some("0".to_string()),
            "1" | "off" | "disabled" => Some("1".to_string()),
            "2" | "on" | "enabled" => Some("2".to_string()),
            "3" | "aggressive" => Some("3".to_string()),
            _ => None,
        },
        "wifi_dns_set" => {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                return Some(String::new());
            }
            let mut parts = Vec::new();
            for part in trimmed.split(',') {
                let server = part.trim();
                let nums: Vec<&str> = server.split('.').collect();
                let valid = nums.len() == 4
                    && nums.iter().all(|n| {
                        !n.is_empty()
                            && n.len() <= 3
                            && n.chars().all(|c| c.is_ascii_digit())
                            && n.parse::<u16>().map(|v| v <= 255).unwrap_or(false)
                    });
                if !valid {
                    return None;
                }
                parts.push(server.to_string());
            }
            Some(parts.join(","))
        }
        _ => None,
    }
}

fn describe_change(tool: &str, value: &str) -> String {
    match tool {
        "wifi_band_set" => match value {
            "" => "automatic (best band)".to_string(),
            "bg" => "2.4 GHz only".to_string(),
            "a" => "5 GHz only".to_string(),
            other => other.to_string(),
        },
        "wifi_powersave_set" => match value {
            "0" | "" => "default".to_string(),
            "1" => "off (fastest)".to_string(),
            "2" => "on".to_string(),
            "3" => "aggressive".to_string(),
            other => other.to_string(),
        },
        _ => {
            if value.is_empty() {
                "automatic".to_string()
            } else {
                value.replace(',', ", ")
            }
        }
    }
}

fn setting_property(tool: &str) -> (&'static str, &'static str) {
    match tool {
        "wifi_band_set" => ("802-11-wireless.band", "Wi-Fi band"),
        "wifi_powersave_set" => ("802-11-wireless.powersave", "power saving"),
        _ => ("ipv4.dns", "DNS servers"),
    }
}

fn run_tool(tool: &str, args: &serde_json::Map<String, Value>) -> Result<String, String> {
    match tool {
        "wifi_status" => Ok(read_wifi_report().summary()),
        "wifi_signal" => {
            let report = read_wifi_report();
            if !report.connected() {
                return Ok("Wi-Fi is not connected, so there is no signal to read.".to_string());
            }
            let shown = if report.ssid.is_empty() {
                report.connection.clone()
            } else {
                report.ssid.clone()
            };
            Ok(format!("Signal is {}% on {shown}.", report.signal))
        }
        "wifi_speed" => {
            let report = read_wifi_report();
            let mut parts = Vec::new();
            if !report.rate.is_empty() && report.rate != "0 Mbit/s" {
                parts.push(format!("link rate {}", report.rate));
            }
            if let Some((gateway, avg, loss)) = gateway_latency() {
                parts.push(format!("gateway {avg}ms avg to {gateway} ({loss}% loss)"));
            }
            if parts.is_empty() {
                Ok("I could not measure the link.".to_string())
            } else {
                Ok(format!("Measured {}.", parts.join(", ")))
            }
        }
        "wifi_band_set" | "wifi_powersave_set" | "wifi_dns_set" => {
            let connection = args
                .get("connection")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .trim()
                .to_string();
            if connection.is_empty() {
                return Err("Which connection should I change?".to_string());
            }
            if std::env::var("CI").map(|v| v == "true").unwrap_or(false)
                || std::env::var("GITHUB_ACTIONS").map(|v| !v.is_empty()).unwrap_or(false)
            {
                return Err("I will not change network settings while CI is running.".to_string());
            }
            let mode = Command::new("nmcli")
                .args(["-g", "802-11-wireless.mode", "connection", "show", &connection])
                .output()
                .ok();
            if let Some(mode) = mode {
                if mode.status.success() && String::from_utf8_lossy(&mode.stdout).trim() == "ap" {
                    return Err(
                        "I will not change a hotspot's settings from here: this only changes this PC’s own settings, never the hotspot’s."
                            .to_string(),
                    );
                }
            }
            let (property, setting) = setting_property(tool);
            let raw = args.get("value").and_then(|v| v.as_str()).unwrap_or("");
            let Some(value) = normalise_change(tool, raw) else {
                return Err(format!(
                    "“{raw}” is not a {setting} this PC understands."
                ));
            };
            let before = Command::new("nmcli")
                .args(["-g", property, "connection", "show", &connection])
                .output()
                .map_err(|e| format!("I cannot read the {setting} of “{connection}”: {e}."))?;
            if !before.status.success() {
                return Err(format!(
                    "I cannot read the {setting} of “{connection}”: nmcli would not read it."
                ));
            }
            let before_text = String::from_utf8_lossy(&before.stdout).trim().to_string();
            let applied = Command::new("nmcli")
                .args(["connection", "modify", &connection, property, &value])
                .output()
                .map_err(|e| format!("nmcli would not change the {setting}: {e}"))?;
            if !applied.status.success() {
                return Err(format!(
                    "nmcli would not change the {setting}: {}",
                    String::from_utf8_lossy(&applied.stderr).trim()
                ));
            }
            let read_back = Command::new("nmcli")
                .args(["-g", property, "connection", "show", &connection])
                .output()
                .map_err(|e| format!("I cannot read the {setting} of “{connection}”: {e}."))?;
            let now = String::from_utf8_lossy(&read_back.stdout).trim().to_string();
            if read_back.status.success() && now != value {
                let _ = Command::new("nmcli")
                    .args(["connection", "modify", &connection, property, &before_text])
                    .output();
                return Err(format!(
                    "{connection} reads “{}”, not “{}”",
                    describe_change(tool, &now),
                    describe_change(tool, &value)
                ));
            }
            Ok(format!(
                "changed the {setting} of “{connection}” from {} to {}",
                describe_change(tool, &before_text),
                describe_change(tool, &value)
            ))
        }
        _ => Err(format!("“{tool}” is not a tool I have.")),
    }
}

fn policy_allows(policy: &str, risk: Risk) -> bool {
    match policy {
        "askEveryChange" => risk == Risk::Read,
        "askDestructive" => risk != Risk::Destructive,
        "readOnly" => risk == Risk::Read,
        "askEverything" => false,
        _ => risk == Risk::Read,
    }
}

fn policy_label(policy: &str) -> &'static str {
    match policy {
        "askEveryChange" => "ask me before every change",
        "askDestructive" => "ask me only for destructive steps",
        "readOnly" => "read only, never change anything",
        "askEverything" => "ask me before every step, reading included",
        _ => "ask me before every change",
    }
}

fn summary(
    verified: &[ValidStep],
    skipped: &[(ValidStep, &'static str)],
    failure: Option<&str>,
) -> String {
    let plain = |text: &str| -> String {
        let trimmed = text.trim();
        let trimmed = trimmed.trim_end_matches('.');
        trimmed.to_string()
    };
    let mut parts: Vec<String> = Vec::new();
    if let Some(failure) = failure {
        parts.push(format!("failed: {failure}"));
    }
    let changes: Vec<String> = verified
        .iter()
        .filter(|s| s.risk != Risk::Read)
        .map(|s| s.description.clone())
        .collect();
    if !changes.is_empty() {
        parts.push(format!(
            "ran {} step(s): {}",
            verified.len(),
            changes.join("; ")
        ));
    } else if !verified.is_empty() {
        parts.push(format!(
            "ran {} reading step(s), nothing changed",
            verified.len()
        ));
    } else if failure.is_none() {
        parts.push("nothing ran".to_string());
    }
    let needs: Vec<String> = skipped
        .iter()
        .filter(|(_, kind)| *kind == "needs")
        .map(|(s, _)| s.description.clone())
        .collect();
    let blocked: Vec<String> = skipped
        .iter()
        .filter(|(_, kind)| *kind == "blocked")
        .map(|(s, _)| s.description.clone())
        .collect();
    if !needs.is_empty() {
        parts.push(format!(
            "skipped {} step(s) that need your approval: {}",
            needs.len(),
            needs.join("; ")
        ));
    }
    if !blocked.is_empty() {
        parts.push(format!(
            "blocked {} step(s): {}",
            blocked.len(),
            blocked.join("; ")
        ));
    }
    parts
        .iter()
        .map(|p| plain(p))
        .collect::<Vec<_>>()
        .join(". ")
}

pub fn run_agent(goal: &str, allowed_tools: &[String], approval: &str) -> AgentOutcome {
    let steps = match plan_goal(goal) {
        Ok(steps) => steps,
        Err(PlanError::Model(reason)) => {
            return AgentOutcome {
                said: format!("failed: {reason}"),
                ok: false,
            };
        }
        Err(PlanError::Rejected(validation)) => return not_a_plan(goal, &validation),
    };
    if steps.is_empty() {
        return AgentOutcome {
            said: format!("not run: the plan for “{goal}” had no steps"),
            ok: false,
        };
    }
    if steps.len() > 8 {
        let reason = format!(
            "the plan has {} steps, more than the 8 this run allows, so nothing ran",
            steps.len()
        );
        return AgentOutcome {
            said: format!("failed: {reason}"),
            ok: false,
        };
    }
    if let Some(step) = steps
        .iter()
        .find(|step| !allowed_tools.iter().any(|t| t == step.tool))
    {
        return AgentOutcome {
            said: format!(
                "failed: “{}” is not on this agent’s tool list, so nothing ran",
                step.tool
            ),
            ok: false,
        };
    }
    let mut verified: Vec<ValidStep> = Vec::new();
    let mut skipped: Vec<(ValidStep, &'static str)> = Vec::new();
    for step in steps {
        let allowed = if step.risk == Risk::Read && approval != "askEverything" {
            true
        } else if approval == "readOnly" {
            skipped.push((step, "blocked"));
            continue;
        } else {
            policy_allows(approval, step.risk)
        };
        if !allowed {
            skipped.push((step, "needs"));
            continue;
        }
        match run_tool(step.tool, &step.args) {
            Ok(_said) => verified.push(step),
            Err(reason) => {
                let text = summary(&verified, &skipped, Some(&reason));
                return AgentOutcome {
                    said: text,
                    ok: false,
                };
            }
        }
    }
    let said = summary(&verified, &skipped, None);
    let ok = skipped.is_empty();
    AgentOutcome { said, ok }
}
