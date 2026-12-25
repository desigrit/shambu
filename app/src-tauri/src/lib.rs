mod launcher;
#[cfg(desktop)]
mod native_window;
#[cfg(target_os = "windows")]
mod recovery;
#[cfg(desktop)]
mod tray;
#[cfg(desktop)]
mod updates;

use readiness::{Settings, Snapshot};
use std::{fs, path::PathBuf};
use tauri::{Manager, State};
use tokio::sync::Mutex;

struct AppState {
    config_path: PathBuf,
    probe_lock: Mutex<()>,
    gpu_lock: Mutex<()>,
}

#[tauri::command]
fn load_settings(state: State<'_, AppState>) -> Result<Settings, String> {
    match fs::read_to_string(&state.config_path) {
        Ok(text) => serde_json::from_str(&text)
            .map_err(|_| "Saved settings could not be read. Enter the connection again.".into()),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(Settings::default()),
        Err(_) => {
            Err("Saved settings could not be opened. Check this app's storage permissions.".into())
        }
    }
}

#[tauri::command]
async fn save_settings(
    mut settings: Settings,
    pairing_code: Option<String>,
    recovery_enabled: Option<bool>,
    state: State<'_, AppState>,
) -> Result<Settings, String> {
    if recovery_enabled.is_some()
        && (settings.mode != readiness::Mode::Host || !cfg!(target_os = "windows"))
    {
        return Err("Change recovery on the Windows GPU PC.".into());
    }
    if let Some(code) = pairing_code.filter(|code| !code.is_empty()) {
        settings = readiness::pair_host(settings, &code).await?;
    }
    let url = readiness::validate_settings(&settings)?;
    let settings = Settings {
        endpoint: url.as_str().trim_end_matches('/').into(),
        name: settings.name.trim().into(),
        ..settings
    };
    let directory = state
        .config_path
        .parent()
        .ok_or("App storage is unavailable.")?;
    fs::create_dir_all(directory).map_err(|_| "Could not create the app settings folder.")?;
    let text =
        serde_json::to_vec_pretty(&settings).map_err(|_| "Could not encode the settings.")?;
    #[cfg(target_os = "windows")]
    if let Some(enabled) = recovery_enabled {
        recovery::configure(enabled).await?;
    }
    // Only user-entered connection settings are saved. Probe results never go to disk.
    use std::io::Write;
    let mut options = fs::OpenOptions::new();
    options.create(true).truncate(true).write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    options
        .open(&state.config_path)
        .and_then(|mut file| file.write_all(&text))
        .map_err(|_| "Could not save the connection settings.")?;
    Ok(settings)
}

#[tauri::command]
async fn check_readiness(
    app: tauri::AppHandle,
    settings: Settings,
    state: State<'_, AppState>,
) -> Result<Snapshot, String> {
    let _guard = state
        .probe_lock
        .try_lock()
        .map_err(|_| "A check is already in progress.")?;
    let mut snapshot = readiness::inspect(settings).await?;
    if snapshot.mode == readiness::Mode::Host {
        if let Ok(key) = get_host_pairing_key(app) {
            if let Some(host) = readiness::local_host_snapshot(&key).await {
                snapshot.gpu_history = host.gpu_history;
                snapshot.gpu_metrics = host.gpu_metrics;
            }
        }
    }
    Ok(snapshot)
}

#[tauri::command]
async fn get_gpu_metrics(
    app: tauri::AppHandle,
    settings: Settings,
    state: State<'_, AppState>,
) -> Result<Option<readiness::GpuMetrics>, String> {
    let _guard = state
        .gpu_lock
        .try_lock()
        .map_err(|_| "GPU readings are being refreshed.")?;
    readiness::validate_settings(&settings)?;
    if settings.mode == readiness::Mode::Host {
        Ok(match get_host_pairing_key(app) {
            Ok(key) => readiness::local_host_snapshot(&key)
                .await
                .and_then(|snapshot| snapshot.gpu_metrics),
            Err(_) => readiness::gpu_metrics().await,
        })
    } else {
        readiness::remote_gpu_metrics(&settings).await
    }
}

fn get_host_pairing_key(app: tauri::AppHandle) -> Result<String, String> {
    use std::io::Read;
    let path = app
        .path()
        .local_data_dir()
        .map_err(|_| "App storage is unavailable.")?
        .join("Shambu")
        .join("agent")
        .join("config.json");
    let file = fs::File::open(path)
        .map_err(|_| "Set up the Shambu host companion on this PC first. See the host-agent guide in the repository.")?;
    let mut bytes = Vec::new();
    file.take(16 * 1024 + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| "Could not read the host pairing configuration.")?;
    if bytes.len() > 16 * 1024 {
        return Err("The host configuration is invalid.".into());
    }
    let config: serde_json::Value =
        serde_json::from_slice(&bytes).map_err(|_| "The host configuration is invalid.")?;
    if config
        .get("protocolVersion")
        .and_then(serde_json::Value::as_u64)
        != Some(1)
    {
        return Err("The host configuration version is not supported.".into());
    }
    let key = config
        .get("pairingKey")
        .and_then(serde_json::Value::as_str)
        .filter(|key| {
            key.len() == 64
                && key
                    .bytes()
                    .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
        })
        .ok_or("The host pairing key is invalid.")?;
    Ok(key.to_owned())
}

#[tauri::command]
async fn get_pairing_code(app: tauri::AppHandle) -> Result<readiness::PairingCode, String> {
    readiness::create_pairing_code(&get_host_pairing_key(app)?).await
}

#[tauri::command]
async fn companion_availability(
    app: tauri::AppHandle,
    target: launcher::CompanionApp,
) -> launcher::Availability {
    launcher::availability(&app, target).await
}

#[tauri::command]
async fn install_companion_app(
    app: tauri::AppHandle,
    target: launcher::CompanionApp,
) -> Result<String, String> {
    launcher::install(&app, target).await
}

#[tauri::command]
async fn open_companion_app(
    app: tauri::AppHandle,
    target: launcher::CompanionApp,
) -> Result<String, String> {
    launcher::open(&app, target).await
}
#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    let builder = tauri::Builder::default();
    #[cfg(desktop)]
    let builder = builder.plugin(tauri_plugin_single_instance::init(|app, _, _| {
        tray::show_window(app);
    }));
    let builder = builder.plugin(
        tauri_plugin_opener::Builder::new()
            .open_js_links_on_click(false)
            .build(),
    );
    #[cfg(desktop)]
    let builder = builder
        .on_window_event(|window, event| {
            native_window::on_window_event(window, event);
            tray::on_window_event(window, event);
        })
        .plugin(
            tauri_plugin_updater::Builder::new()
                .pubkey(updates::PUBLIC_KEY.trim())
                .build(),
        );
    #[cfg(desktop)]
    let builder = builder.manage(updates::UpdateState::default());
    builder
        .plugin(tauri_plugin_clipboard_manager::init())
        .setup(|app| {
            #[cfg(desktop)]
            {
                native_window::configure(app.handle());
                // A missing system tray must never stop the main app from opening.
                let _ = tray::setup(app.handle());
            }
            let config_path = app.path().app_config_dir()?.join("connection.json");
            app.manage(AppState {
                config_path,
                probe_lock: Mutex::new(()),
                gpu_lock: Mutex::new(()),
            });
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            #[cfg(target_os = "windows")]
            recovery::recovery_status,
            load_settings,
            save_settings,
            check_readiness,
            get_gpu_metrics,
            get_pairing_code,
            open_companion_app,
            companion_availability,
            install_companion_app,
            #[cfg(desktop)]
            updates::check_app_update,
            #[cfg(desktop)]
            updates::download_app_update,
            #[cfg(desktop)]
            updates::install_app_update
        ])
        .build(tauri::generate_context!())
        .expect("Could not start Shambu")
        .run(|_app, _event| {
            #[cfg(target_os = "macos")]
            if matches!(_event, tauri::RunEvent::Reopen { .. }) {
                tray::show_window(_app);
            }
        });
}
