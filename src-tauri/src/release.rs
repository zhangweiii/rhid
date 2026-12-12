use semver::Version;
use std::time::Duration;
use tauri_plugin_opener::OpenerExt;

#[derive(serde::Deserialize)]
struct Release {
    tag_name: String,
}

fn newer(current: &str, tag: &str) -> Result<Option<String>, semver::Error> {
    let next = Version::parse(tag.strip_prefix('v').unwrap_or(tag))?;
    Ok((next.pre.is_empty() && next > Version::parse(current)?).then(|| next.to_string()))
}

fn latest() -> Result<Option<String>, Box<dyn std::error::Error>> {
    let agent: ureq::Agent = ureq::Agent::config_builder()
        .timeout_global(Some(Duration::from_secs(8)))
        .build()
        .into();
    let response = agent
        .get("https://api.github.com/repos/zhangweiii/rhid/releases/latest")
        .header("User-Agent", concat!("RHID/", env!("CARGO_PKG_VERSION")))
        .call()?
        .body_mut()
        .with_config()
        .limit(1_048_576)
        .read_to_string()?;
    let release: Release = serde_json::from_str(&response)?;
    Ok(newer(env!("CARGO_PKG_VERSION"), &release.tag_name)?)
}

#[tauri::command]
pub async fn check_update() -> Result<Option<String>, String> {
    tauri::async_runtime::spawn_blocking(|| latest().map_err(|e| e.to_string()))
        .await
        .map_err(|e| e.to_string())?
}

#[tauri::command]
pub fn open_release(app: tauri::AppHandle) -> Result<(), String> {
    app.opener()
        .open_url(
            "https://github.com/zhangweiii/rhid/releases/latest",
            None::<&str>,
        )
        .map_err(|e| e.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_newer_stable_versions() {
        assert_eq!(
            newer("0.4.1", "v0.4.10").unwrap().as_deref(),
            Some("0.4.10")
        );
        for tag in ["v0.3.9", "v0.4.1", "v0.5.0-beta.1"] {
            assert_eq!(newer("0.4.1", tag).unwrap(), None);
        }
        assert!(newer("0.4.1", "untrusted").is_err());
    }
}
