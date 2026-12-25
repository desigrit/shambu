//! Only a local Windows host can opt in. A non-elevated client cannot inspect
//! SYSTEM tasks reliably, so read the worker's heartbeat from Program Files.
use base64::{engine::general_purpose::STANDARD, Engine};
use serde::Serialize;
use std::path::PathBuf;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const WORKER: &str = include_str!("Watch-Tailscale.ps1");
const MANAGER: &str = include_str!("Manage-Recovery.ps1");

#[derive(Serialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub enum Recovery {
    Off,
    On,
    NeedsRepair,
    MissingTailscale,
}

fn program_files() -> Result<PathBuf, String> {
    std::env::var_os("ProgramW6432")
        .or_else(|| std::env::var_os("ProgramFiles"))
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .ok_or_else(|| "Windows could not locate Program Files.".into())
}

fn fresh(bytes: &[u8], now: u64) -> bool {
    let bytes = bytes.strip_prefix(&[0xef, 0xbb, 0xbf]).unwrap_or(bytes);
    let Ok(sample) = serde_json::from_slice::<serde_json::Value>(bytes) else {
        return false;
    };
    sample["Checked"]
        .as_u64()
        .is_some_and(|t| t <= now && now - t <= 180)
        && sample["State"].as_str().is_some_and(|s| s != "CheckFailed")
}

#[tauri::command]
pub fn recovery_status() -> Result<Recovery, String> {
    let root = program_files()?;
    let dir = root.join("Shambu Tailscale Recovery");
    if !dir.join("Watch-Tailscale.ps1").is_file() {
        return Ok(if root.join("Tailscale/tailscale.exe").is_file() {
            Recovery::Off
        } else {
            Recovery::MissingTailscale
        });
    }
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let active = std::fs::read(dir.join("status.json")).is_ok_and(|data| fresh(&data, now));
    Ok(if active {
        Recovery::On
    } else {
        Recovery::NeedsRepair
    })
}

// Both scripts are compiled into the app. Never elevate a temporary file,
// a path from the frontend, or anything supplied by a remote server.
fn setup_command(enabled: bool) -> String {
    let source = format!("$enable = ${enabled}\n$worker = @'\n{WORKER}\n'@\n{MANAGER}");
    let encoded = STANDARD.encode(
        source
            .encode_utf16()
            .flat_map(u16::to_le_bytes)
            .collect::<Vec<_>>(),
    );
    format!(
        "$ErrorActionPreference='Stop'; try {{ $p = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -Verb RunAs -WindowStyle Hidden -WorkingDirectory $PSHOME -ArgumentList '-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand {encoded}' -Wait -PassThru; exit $p.ExitCode }} catch {{ exit 10 }}"
    )
}

pub async fn configure(enabled: bool) -> Result<(), String> {
    if enabled && !program_files()?.join("Tailscale/tailscale.exe").is_file() {
        return Err("Install Tailscale on this computer before enabling recovery.".into());
    }
    let windows = std::env::var_os("SystemRoot")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .ok_or("Windows PowerShell is unavailable.")?;
    let shell = windows.join("System32/WindowsPowerShell/v1.0/powershell.exe");
    let mut command = tokio::process::Command::new(shell);
    command
        .current_dir(windows.join("System32"))
        .args(["-NoLogo", "-NoProfile", "-NonInteractive", "-Command"])
        .arg(setup_command(enabled))
        .creation_flags(0x08000000)
        .kill_on_drop(true)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null());
    let result = tokio::time::timeout(Duration::from_secs(180), command.status())
        .await
        .map_err(|_| "Windows took too long. Reopen Settings to check recovery.")?
        .map_err(|_| "Could not open Windows PowerShell. Try again.")?;
    match result.code() {
        Some(0) => Ok(()),
        Some(10) => Err("Windows needs administrator approval to change recovery. Try Save again.".into()),
        Some(11) => Err("A different task or file uses Shambu’s recovery name. Check Task Scheduler and Program Files.".into()),
        Some(12) => Err("Recovery could not complete its first check. Check Tailscale and retry.".into()),
        _ => Err("Windows could not change recovery. Check Task Scheduler and try again.".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn accepts_windows_bom_and_legacy_heartbeats_but_rejects_stale_or_failed_checks() {
        assert!(fresh(
            b"\xef\xbb\xbf{\"State\":\"Healthy\",\"Checked\":120}",
            180
        ));
        assert!(fresh(br#"{"State":"Disconnected","Checked":160}"#, 180));
        assert!(!fresh(br#"{"State":"Healthy","Checked":10}"#, 300));
        assert!(!fresh(br#"{"State":"CheckFailed","Checked":120}"#, 180));
        assert!(!fresh(b"broken", 180));
    }

    #[test]
    fn setup_fits_windows_command_line_and_embeds_only_fixed_scripts() {
        for enabled in [false, true] {
            let command = setup_command(enabled);
            assert!(command.encode_utf16().count() < 31_000);
            assert!(!WORKER.contains("\n'@"));
        }
    }
}
