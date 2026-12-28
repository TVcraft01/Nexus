//! Check for the newest Nexus release on GitHub, using the same source,
//! version rule and failure sentences as Flutter's `lib/mesh/updater.dart`.

use std::process::Command;

use serde_json::Value;

const RELEASE_URL: &str = "https://api.github.com/repos/TVcraft01/Nexus/releases/latest";
const ASSET_NAME: &str = "nexus-linux-x64.tar.gz";
const RELEASE_PREFIX: &str = "https://github.com/TVcraft01/Nexus/releases/";
const VERSION_MAX_CHARS: usize = 64;
const URL_MAX_CHARS: usize = 2048;

#[derive(Clone, Debug)]
pub struct UpdateInfo {
    pub version: String,
    pub download_url: Option<String>,
    pub release_url: Option<String>,
}

pub fn compare_versions(a: &str, b: &str) -> i32 {
    fn parts(text: &str) -> [i64; 3] {
        let clean = text.trim().trim_start_matches('v');
        let main = clean.split('+').next().unwrap_or(clean);
        let main = main.split('-').next().unwrap_or(main);
        let mut out = [0i64; 3];
        for (index, part) in main.split('.').take(3).enumerate() {
            out[index] = part.trim().parse::<i64>().unwrap_or(0);
        }
        out
    }
    let pa = parts(a);
    let pb = parts(b);
    for index in 0..3 {
        if pa[index] != pb[index] {
            return if pa[index] > pb[index] { 1 } else { -1 };
        }
    }
    0
}

fn reason_for(status: u16) -> String {
    if status == 403 || status == 429 {
        "GitHub is rate-limiting this network — try again in a few minutes".to_string()
    } else if status == 404 {
        "no Nexus release is published yet".to_string()
    } else {
        format!("GitHub answered {status}")
    }
}

/// A release tag is shown on screen and compared as a version. Keep it short,
/// plain ASCII and free of control, bidi or zero-width characters.
fn clean_version(tag: &str) -> Option<String> {
    let version = tag.trim().trim_start_matches('v');
    if version.is_empty() || version.chars().count() > VERSION_MAX_CHARS {
        return None;
    }
    if !version
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '+' | '-'))
    {
        return None;
    }
    if version.starts_with('-') || version.starts_with('.') {
        return None;
    }
    Some(version.to_string())
}

/// Only a normal HTTPS release URL on the Nexus repository may be shown or
/// handed to xdg-open. This prevents a hostile or malformed manifest from
/// opening a local file, an option-like argument or an outside address.
fn safe_release_url(raw: &str) -> Option<String> {
    let url = raw.trim();
    if url.is_empty()
        || url.chars().count() > URL_MAX_CHARS
        || !url.starts_with(RELEASE_PREFIX)
        || !url.chars().all(|c| c.is_ascii_graphic())
        || url
            .split('/')
            .any(|part| part == "." || part == "..")
    {
        return None;
    }
    Some(url.to_string())
}

const MAX_ASSETS: usize = 128;
const MAX_RELEASE_BODY: usize = 1024 * 1024;

fn asset_url(json: &Value) -> Option<String> {
    let assets = json.get("assets")?.as_array()?;
    if assets.len() > MAX_ASSETS {
        return None;
    }
    let mut matches = 0usize;
    for asset in assets {
        if asset.get("name").and_then(|v| v.as_str()) == Some(ASSET_NAME) {
            matches += 1;
        }
    }
    if matches > 1 {
        return None;
    }
    for asset in assets {
        if asset.get("name").and_then(|v| v.as_str()) == Some(ASSET_NAME) {
            return asset
                .get("browser_download_url")
                .and_then(|v| v.as_str())
                .and_then(safe_release_url);
        }
    }
    None
}

fn version_format_valid(raw: &str) -> bool {
    let v = raw.trim().trim_start_matches('v');
    let mut split = v.split('+');
    let core = split.next().unwrap_or("");
    let build = split.next();
    if split.next().is_some() {
        return false;
    }
    if core.split('.').count() < 2 || core.split('.').count() > 3 {
        return false;
    }
    if !core
        .split('.')
        .all(|p| !p.is_empty() && p.len() <= 18 && p.chars().all(|c| c.is_ascii_digit()))
    {
        return false;
    }
    match build {
        Some(b) => !b.is_empty() && b.len() <= 18 && b.chars().all(|c| c.is_ascii_digit()),
        None => true,
    }
}

fn version_parts(raw: &str) -> Vec<u64> {
    let v = raw.trim().trim_start_matches('v');
    let mut split = v.split('+');
    let core = split.next().unwrap_or("");
    let build = split.next().unwrap_or("0");
    let mut out: Vec<u64> = vec![0; 5];
    for (i, p) in core.split('.').enumerate().take(4) {
        out[i] = p.parse().unwrap_or(0);
    }
    out[4] = build.parse().unwrap_or(0);
    out
}

/// Strict update decision: equal versions in one format (e.g. 1.4.0+2 vs
/// 1.4.0 or 1.4.0.1 vs 1.4.0) are not new enough.
fn version_strictly_newer(candidate: &str, current: &str) -> bool {
    if !version_format_valid(candidate) || !version_format_valid(current) {
        return false;
    }
    let a = version_parts(candidate);
    let b = version_parts(current);
    // Only core components decide: +build alone is not a newer version.
    for i in 0..4 {
        if a[i] != b[i] {
            return a[i] > b[i];
        }
    }
    false
}

/// Reads the latest release answer. Kept separate from the network request so
/// hostile and malformed manifests can be tested without a server.
fn parse_release(current_version: &str, body: &str) -> Result<Option<UpdateInfo>, String> {
    if body.len() > MAX_RELEASE_BODY {
        return Err("GitHub answered something Nexus could not read".to_string());
    }
    let json: Value =
        serde_json::from_str(body).map_err(|_| "GitHub answered something Nexus could not read".to_string())?;
    let Some(tag) = json.get("tag_name").and_then(|v| v.as_str()) else {
        return Err("GitHub answered something Nexus could not read".to_string());
    };
    let Some(version) = clean_version(tag) else {
        return Err("GitHub answered something Nexus could not read".to_string());
    };
    if !version_format_valid(&version) {
        return Err("GitHub answered something Nexus could not read".to_string());
    }
    if !version_strictly_newer(&version, current_version) {
        return Ok(None);
    }
    let download_url = asset_url(&json);
    if download_url.is_none() {
        return Err(format!(
            "v{version} is published without a {ASSET_NAME} build"
        ));
    }
    Ok(Some(UpdateInfo {
        version,
        download_url,
        release_url: json
            .get("html_url")
            .and_then(|v| v.as_str())
            .and_then(safe_release_url),
    }))
}

/// Requests the latest release with curl (the same TLS path the rest of the
/// PC app uses) and parses the answer.
fn fetch_release() -> Result<(u16, String), ()> {
    let output = Command::new("curl")
        .args([
            "-sS",
            "--max-time",
            "10",
            "-A",
            "nexus-updater/1",
            "-w",
            "\n__NEXUS_STATUS__%{http_code}",
            RELEASE_URL,
        ])
        .output()
        .map_err(|_| ())?;
    let raw = String::from_utf8_lossy(&output.stdout).to_string();
    let marker = "__NEXUS_STATUS__";
    let Some(pos) = raw.rfind(marker) else {
        return Err(());
    };
    let body = raw[..pos].trim_end_matches('\n').to_string();
    let status = raw[pos + marker.len()..]
        .trim()
        .parse::<u16>()
        .map_err(|_| ())?;
    if status == 0 && output.status.code().unwrap_or(1) != 0 {
        return Err(());
    }
    Ok((status, body))
}

/// `Ok(Some(info))` = a newer release; `Ok(None)` = up to date;
/// `Err(reason)` = the check could not be made, with Flutter's wording.
pub fn check_for_update(current_version: &str) -> Result<Option<UpdateInfo>, String> {
    let (status, body) = fetch_release().map_err(|_| "the network could not reach GitHub".to_string())?;
    if status != 200 {
        return Err(reason_for(status));
    }
    parse_release(current_version, &body)
}

/// Opens a URL in the user's browser, like Flutter's `launchUrl(... externalApplication)`.
/// Only a validated Nexus HTTPS release URL is accepted.
pub fn open_url(url: &str) -> bool {
    let Some(url) = safe_release_url(url) else {
        return false;
    };
    Command::new("xdg-open")
        .arg(url)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn()
        .is_ok()
}

#[cfg(test)]
mod tests {
    use super::{clean_version, open_url, parse_release, safe_release_url};

    const GOOD_ASSET: &str =
        "https://github.com/TVcraft01/Nexus/releases/download/v1.3.1/nexus-linux-x64.tar.gz";

    #[test]
    fn hostile_or_malformed_manifest_urls_are_refused() {
        for bad in [
            "file:///etc/passwd",
            "javascript:alert(1)",
            "http://github.com/TVcraft01/Nexus/releases/download/v1/a.tar.gz",
            "https://evil.example/TVcraft01/Nexus/releases/download/v1/a.tar.gz",
            "https://github.com/TVcraft01/Nexus/releases/../../evil/a.tar.gz",
            "-oProxyCommand=id",
            "--help",
            "https://github.com/TVcraft01/Nexus/releases/download/v1/a\n--help",
            "https://github.com/TVcraft01/Nexus/releases/download/v1/a\u{202e}exe",
        ] {
            assert!(safe_release_url(bad).is_none(), "accepted {bad:?}");
            assert!(!open_url(bad), "opened {bad:?}");
        }
        assert_eq!(
            safe_release_url(GOOD_ASSET).as_deref(),
            Some(GOOD_ASSET)
        );
    }

    #[test]
    fn manifest_with_hostile_urls_or_tag_is_refused() {
        let bad_urls = [
            r#"{"tag_name":"v1.4.0","assets":[{"name":"nexus-linux-x64.tar.gz","browser_download_url":"file:///tmp/evil"}]}"#,
            r#"{"tag_name":"v1.4.0","assets":[{"name":"nexus-linux-x64.tar.gz","browser_download_url":"https://evil.example/a.tar.gz"}]}"#,
            r#"{"tag_name":"v1.4.0","assets":[{"name":"nexus-linux-x64.tar.gz","browser_download_url":"-oProxyCommand=id"}]}"#,
            r#"{"tag_name":"v1.4.0","html_url":"file:///tmp/evil","assets":[]}"#,
            r#"{"tag_name":"v1.4.0\u202e","assets":[{"name":"nexus-linux-x64.tar.gz","browser_download_url":"https://github.com/TVcraft01/Nexus/releases/download/v1.4.0/nexus-linux-x64.tar.gz"}]}"#,
        ];
        for body in bad_urls {
            let result = parse_release("1.3.0", body);
            assert!(result.is_err(), "hostile manifest accepted: {body}");
        }
        let long_tag = format!(
            r#"{{"tag_name":"v{}","assets":[{{"name":"nexus-linux-x64.tar.gz","browser_download_url":"{GOOD_ASSET}"}}]}}"#,
            "9".repeat(200)
        );
        assert!(parse_release("1.3.0", &long_tag).is_err());
        assert!(clean_version(&format!("1.{}", "\u{202e}".repeat(3))).is_none());
    }

    #[test]
    fn normal_manifest_is_accepted_and_only_github_release_urls_are_kept() {
        let body = format!(
            r#"{{"tag_name":"v1.4.0","html_url":"https://github.com/TVcraft01/Nexus/releases/tag/v1.4.0","assets":[{{"name":"nexus-linux-x64.tar.gz","browser_download_url":"{GOOD_ASSET}"}}]}}"#
        );
        let info = parse_release("1.3.0", &body).unwrap().unwrap();
        assert_eq!(info.version, "1.4.0");
        assert_eq!(info.download_url.as_deref(), Some(GOOD_ASSET));
        assert_eq!(
            info.release_url.as_deref(),
            Some("https://github.com/TVcraft01/Nexus/releases/tag/v1.4.0")
        );

        let bad_html = format!(
            r#"{{"tag_name":"v1.4.0","html_url":"file:///tmp/evil","assets":[{{"name":"nexus-linux-x64.tar.gz","browser_download_url":"{GOOD_ASSET}"}}]}}"#
        );
        let info = parse_release("1.3.0", &bad_html).unwrap().unwrap();
        assert!(info.release_url.is_none());
    }

    #[test]
    fn dup_or_huge_assets_and_format_equal_versions_are_refused() {
        let one = format!(
            r#"{{"name":"nexus-linux-x64.tar.gz","browser_download_url":"{GOOD_ASSET}"}}"#
        );
        let dup = format!(
            r#"{{"tag_name":"v1.4.0","assets":[{one},{one}]}}"#
        );
        assert!(parse_release("1.3.0", &dup).is_err());
        let assets: Vec<String> = (0..200)
            .map(|i| format!(r#"{{"name":"a{i}","browser_download_url":"{GOOD_ASSET}"}}"#))
            .collect();
        let huge = format!(
            r#"{{"tag_name":"v1.4.0","assets":[{}]}}"#,
            assets.join(",")
        );
        assert!(parse_release("1.3.0", &huge).is_err());
        // Equal in one format: build metadata and a fourth component.
        for tag in ["v1.3.0+99", "v1.3.0.1", "v1.3.0-rc1"] {
            let body = format!(
                r#"{{"tag_name":"{tag}","assets":[{one}]}}"#
            );
            let r = parse_release("1.3.0", &body);
            assert!(r.is_err() || r.unwrap().is_none(), "accepted {tag}");
        }
        // Strict downgrade and same version are not offered.
        for tag in ["v1.2.9", "v1.3.0"] {
            let body = format!(
                r#"{{"tag_name":"{tag}","assets":[{one}]}}"#
            );
            assert!(parse_release("1.3.0", &body).unwrap().is_none(), "offered {tag}");
        }
    }
}
