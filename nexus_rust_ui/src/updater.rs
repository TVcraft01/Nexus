//! Check for the newest Nexus release on GitHub, using the same source,
//! version rule and failure sentences as Flutter's `lib/mesh/updater.dart`.

use std::process::Command;

use serde_json::Value;

const RELEASE_URL: &str = "https://api.github.com/repos/TVcraft01/Nexus/releases/latest";
const ASSET_NAME: &str = "nexus-linux-x64.tar.gz";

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

fn asset_url(json: &Value) -> Option<String> {
    let assets = json.get("assets")?.as_array()?;
    for asset in assets {
        if asset.get("name").and_then(|v| v.as_str()) == Some(ASSET_NAME) {
            return asset
                .get("browser_download_url")
                .and_then(|v| v.as_str())
                .map(str::to_string);
        }
    }
    None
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
    let json: Value =
        serde_json::from_str(&body).map_err(|_| "GitHub answered something Nexus could not read".to_string())?;
    let Some(tag) = json.get("tag_name").and_then(|v| v.as_str()) else {
        return Err("GitHub answered something Nexus could not read".to_string());
    };
    let version = tag.trim_start_matches('v').to_string();
    if compare_versions(&version, current_version) <= 0 {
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
        release_url: json.get("html_url").and_then(|v| v.as_str()).map(str::to_string),
    }))
}

/// Opens a URL in the user's browser, like Flutter's `launchUrl(... externalApplication)`.
pub fn open_url(url: &str) -> bool {
    Command::new("xdg-open")
        .arg(url)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn()
        .is_ok()
}
