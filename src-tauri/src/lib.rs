#![cfg_attr(not(feature = "tauri-app"), allow(dead_code))]

#[cfg(feature = "native-prototype")]
mod native;
#[cfg(feature = "native-prototype")]
mod native_ssh;
#[cfg(feature = "native-prototype")]
uniffi::setup_scaffolding!();

#[cfg(feature = "tauri-app")]
mod clipboard;
#[cfg(feature = "tauri-app")]
mod commands;
mod connection_diagnostics;
#[cfg(feature = "tauri-app")]
mod connection_manager;
#[cfg(any(feature = "tauri-app", feature = "native-prototype"))]
mod credential_store;
#[cfg(any(feature = "tauri-app", feature = "native-prototype"))]
mod file_move;
#[cfg(any(feature = "tauri-app", feature = "native-prototype"))]
mod ftp_client;
#[cfg(any(feature = "tauri-app", feature = "native-prototype"))]
mod installed_fonts;
mod known_hosts;
#[cfg(any(feature = "tauri-app", feature = "native-prototype"))]
mod local_shell;
mod monitoring;
#[cfg(feature = "tauri-app")]
mod native_file_drag;
#[cfg(feature = "tauri-app")]
mod open_folders;
#[cfg(any(feature = "tauri-app", feature = "native-prototype"))]
mod os_detect;
#[cfg(any(feature = "tauri-app", feature = "native-prototype"))]
mod port_forward;
mod pty_session;
#[cfg(any(feature = "tauri-app", feature = "native-prototype"))]
mod sftp_client;
mod sftp_transfer;
mod shell_integration;
mod ssh;
mod transfer_queue;
#[cfg(feature = "tauri-app")]
mod websocket_server;
#[cfg(feature = "tauri-app")]
mod window_appearance;

#[cfg(feature = "tauri-app")]
use connection_manager::ConnectionManager;
#[cfg(feature = "tauri-app")]
use std::sync::atomic::AtomicU16;
#[cfg(feature = "tauri-app")]
use std::sync::{Arc, OnceLock};
#[cfg(feature = "tauri-app")]
use tauri::{Emitter, Manager};
#[cfg(feature = "tauri-app")]
use websocket_server::WebSocketServer;

// Global atomic to store the WebSocket port (shared between backend and frontend)
#[cfg(feature = "tauri-app")]
pub static WEBSOCKET_PORT: AtomicU16 = AtomicU16::new(0);

// Process-local secret, published to the main webview only through IPC.
#[cfg(feature = "tauri-app")]
pub(crate) static WEBSOCKET_TOKEN: OnceLock<String> = OnceLock::new();

/// Build the native macOS menu bar (File / Edit / Tools / Connection / Window).
/// `t` is a lookup function: given a key like "menuBar.file", returns the translated string.
#[cfg(feature = "tauri-app")]
fn build_app_menu<F: Fn(&str) -> String>(
    app: &tauri::AppHandle,
    t: F,
) -> tauri::Result<tauri::menu::Menu<tauri::Wry>> {
    use tauri::menu::{AboutMetadata, Menu, MenuItem, PredefinedMenuItem, Submenu};

    // ── skd (app) menu ────────────────────────────────────────────────────────
    let app_menu = Submenu::with_id_and_items(
        app,
        "m_app",
        "skd",
        true,
        &[
            &PredefinedMenuItem::about(app, None, Some(AboutMetadata::default()))?,
            &PredefinedMenuItem::separator(app)?,
            &PredefinedMenuItem::services(app, None)?,
            &PredefinedMenuItem::separator(app)?,
            &PredefinedMenuItem::hide(app, None)?,
            &PredefinedMenuItem::hide_others(app, None)?,
            &PredefinedMenuItem::show_all(app, None)?,
            &PredefinedMenuItem::separator(app)?,
            &PredefinedMenuItem::quit(app, None)?,
        ],
    )?;

    // ── File menu ─────────────────────────────────────────────────────────────
    let file_menu = Submenu::with_id_and_items(
        app,
        "m_file",
        t("menuBar.file"),
        true,
        &[
            &MenuItem::with_id(
                app,
                "new_connection",
                t("menuBar.newConnection"),
                true,
                Some("CmdOrCtrl+N"),
            )?,
            &MenuItem::with_id(
                app,
                "new_local_terminal",
                t("menuBar.newLocalTerminal"),
                true,
                Some("CmdOrCtrl+Shift+L"),
            )?,
            &PredefinedMenuItem::separator(app)?,
            &MenuItem::with_id(
                app,
                "save_connection",
                t("menuBar.saveConnection"),
                true,
                Some("CmdOrCtrl+S"),
            )?,
            &MenuItem::with_id(
                app,
                "close_connection",
                t("menuBar.close"),
                true,
                Some("CmdOrCtrl+W"),
            )?,
        ],
    )?;

    // ── Edit menu (mix of predefined + custom) ────────────────────────────────
    let edit_menu = Submenu::with_id_and_items(
        app,
        "m_edit",
        t("menuBar.edit"),
        true,
        &[
            &PredefinedMenuItem::undo(app, Some(&t("menuBar.undo")))?,
            &PredefinedMenuItem::redo(app, Some(&t("menuBar.redo")))?,
            &PredefinedMenuItem::separator(app)?,
            &PredefinedMenuItem::cut(app, Some(&t("menuBar.cut")))?,
            &PredefinedMenuItem::copy(app, Some(&t("menuBar.copy")))?,
            &PredefinedMenuItem::paste(app, Some(&t("menuBar.paste")))?,
            &PredefinedMenuItem::separator(app)?,
            &PredefinedMenuItem::select_all(app, Some(&t("menuBar.selectAll")))?,
            &PredefinedMenuItem::separator(app)?,
            &MenuItem::with_id(app, "find", t("menuBar.find"), true, Some("CmdOrCtrl+F"))?,
            &MenuItem::with_id(
                app,
                "clear_screen",
                t("menuBar.clearScreen"),
                true,
                Some("CmdOrCtrl+L"),
            )?,
        ],
    )?;

    // ── Tools menu ────────────────────────────────────────────────────────────
    let tools_menu = Submenu::with_id_and_items(
        app,
        "m_tools",
        t("menuBar.tools"),
        true,
        &[
            &MenuItem::with_id(app, "settings", t("menuBar.options"), true, None::<&str>)?,
            &PredefinedMenuItem::separator(app)?,
            &MenuItem::with_id(
                app,
                "check_updates",
                t("menuBar.checkForUpdates"),
                true,
                None::<&str>,
            )?,
        ],
    )?;

    // ── Connection menu ───────────────────────────────────────────────────────
    let connection_menu = Submenu::with_id_and_items(
        app,
        "m_connection",
        t("menuBar.connection"),
        true,
        &[
            &MenuItem::with_id(
                app,
                "new_tab",
                t("menuBar.newTab"),
                true,
                Some("CmdOrCtrl+T"),
            )?,
            &MenuItem::with_id(
                app,
                "clone_tab",
                t("menuBar.duplicateTab"),
                true,
                Some("CmdOrCtrl+D"),
            )?,
            &PredefinedMenuItem::separator(app)?,
            &MenuItem::with_id(app, "next_tab", t("menuBar.nextTab"), true, None::<&str>)?,
            &MenuItem::with_id(
                app,
                "prev_tab",
                t("menuBar.previousTab"),
                true,
                None::<&str>,
            )?,
            &PredefinedMenuItem::separator(app)?,
            &MenuItem::with_id(app, "reconnect", t("menuBar.reconnect"), true, Some("F5"))?,
            &MenuItem::with_id(
                app,
                "disconnect",
                t("menuBar.disconnect"),
                true,
                None::<&str>,
            )?,
            &PredefinedMenuItem::separator(app)?,
            &MenuItem::with_id(
                app,
                "port_forwarding",
                t("menuBar.portForwarding"),
                true,
                None::<&str>,
            )?,
        ],
    )?;

    // ── Window menu ───────────────────────────────────────────────────────────
    let window_menu = Submenu::with_id_and_items(
        app,
        "m_window",
        t("menuBar.window"),
        true,
        &[
            &PredefinedMenuItem::minimize(app, Some(&t("menuBar.minimize")))?,
            &PredefinedMenuItem::maximize(app, Some(&t("menuBar.zoom")))?,
            &PredefinedMenuItem::fullscreen(app, Some(&t("menuBar.fullscreen")))?,
        ],
    )?;

    Menu::with_items(
        app,
        &[
            &app_menu,
            &file_menu,
            &edit_menu,
            &tools_menu,
            &connection_menu,
            &window_menu,
        ],
    )
}

/// English fallback for menu translations when no frontend translations are available.
#[cfg(feature = "tauri-app")]
fn default_menu_text(key: &str) -> String {
    match key {
        "menuBar.file" => "File",
        "menuBar.edit" => "Edit",
        "menuBar.tools" => "Tools",
        "menuBar.connection" => "Connection",
        "menuBar.window" => "Window",
        "menuBar.newConnection" => "New Connection...",
        "menuBar.newLocalTerminal" => "New Local Terminal",
        "menuBar.saveConnection" => "Save Connection",
        "menuBar.close" => "Close",
        "menuBar.find" => "Find...",
        "menuBar.clearScreen" => "Clear Screen",
        "menuBar.options" => "Options...",
        "menuBar.checkForUpdates" => "Check for Updates",
        "menuBar.newTab" => "New Tab",
        "menuBar.duplicateTab" => "Duplicate Tab",
        "menuBar.nextTab" => "Next Tab",
        "menuBar.previousTab" => "Previous Tab",
        "menuBar.reconnect" => "Reconnect",
        "menuBar.disconnect" => "Disconnect",
        "menuBar.portForwarding" => "Port Forwarding…",
        "menuBar.undo" => "Undo",
        "menuBar.redo" => "Redo",
        "menuBar.cut" => "Cut",
        "menuBar.copy" => "Copy",
        "menuBar.paste" => "Paste",
        "menuBar.selectAll" => "Select All",
        "menuBar.minimize" => "Minimize",
        "menuBar.zoom" => "Zoom",
        "menuBar.fullscreen" => "Enter Full Screen",
        _ => key,
    }
    .to_string()
}

#[cfg(feature = "tauri-app")]
#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    // Initialize tracing
    tracing_subscriber::fmt::init();

    // Create connection manager
    let connection_manager = Arc::new(ConnectionManager::new());

    tauri::Builder::default()
        .plugin(tauri_plugin_window_state::Builder::default().build())
        .plugin(tauri_plugin_dialog::init())
        .setup({
            let connection_manager_clone = connection_manager.clone();
            move |app| {
                {
                    let handle = app.handle().clone();
                    connection_manager_clone
                        .transfers
                        .set_sink(Arc::new(move |snapshot| {
                            let _ = handle.emit(transfer_queue::QUEUE_EVENT, snapshot);
                        }));
                }
                crate::window_appearance::observe_appearance(app.handle());

                // Register native macOS menu and forward item events to the frontend
                match build_app_menu(app.handle(), default_menu_text) {
                    Ok(menu) => {
                        if let Err(e) = app.set_menu(menu) {
                            tracing::warn!("Failed to set native menu: {}", e);
                        }
                    }
                    Err(e) => tracing::warn!("Failed to build native menu: {}", e),
                }

                // Start WebSocket server for terminal I/O
                // Try ports 9001-9010 to avoid conflicts with other instances
                let ws_server = Arc::new(WebSocketServer::new(connection_manager_clone));
                tauri::async_runtime::spawn(async move {
                    if let Err(e) = ws_server.start().await {
                        tracing::error!("WebSocket server error: {}", e);
                    }
                });
                Ok(())
            }
        })
        .on_window_event(|window, event| {
            if matches!(event, tauri::WindowEvent::Destroyed) {
                window
                    .state::<Arc<ConnectionManager>>()
                    .transfers
                    .cancel_window(window.label());
            }
        })
        .on_menu_event(|app, event| {
            let menu_id = event.id().0.as_str();

            // Close is context-sensitive: auxiliary windows close themselves,
            // while the main window decides between closing its active tab and
            // exiting an already-empty workspace.
            if menu_id == "close_connection" {
                let focused_window = app
                    .webview_windows()
                    .into_values()
                    .find(|window| window.is_focused().unwrap_or(false));
                if let Some(window) = focused_window {
                    if window.label() != "main" {
                        let _ = window.close();
                        return;
                    }
                }
            }

            // Send app actions only to the main window. A global emit would make
            // Cmd+W in a file viewer close a terminal tab in the background.
            let _ = app.emit_to("main", "menu-action", menu_id);
        })
        .manage(connection_manager)
        .manage(open_folders::OpenFolders::default())
        .invoke_handler(tauri::generate_handler![
            commands::get_window_appearance,
            commands::list_installed_monospace_fonts,
            commands::take_open_folders,
            commands::read_clipboard_text,
            commands::write_clipboard_text,
            commands::ssh_connect,
            commands::ssh_keyboard_interactive_respond,
            commands::ssh_cancel_connect,
            commands::ssh_disconnect,
            commands::ssh_start_local_forward,
            commands::ssh_stop_local_forward,
            commands::ssh_list_local_forwards,
            commands::ssh_test_local_forward,
            commands::local_shell_connect,
            commands::local_shell_disconnect,
            commands::ssh_execute_command,
            commands::ssh_tab_complete,
            commands::get_system_stats,
            commands::list_files,
            commands::list_connections,
            commands::sftp_download_file,
            commands::sftp_upload_file,
            commands::get_processes,
            commands::kill_process,
            commands::tail_log,
            commands::list_log_files,
            commands::discover_log_sources,
            commands::read_log,
            commands::search_log,
            commands::get_network_stats,
            commands::get_active_connections,
            commands::get_network_bandwidth,
            commands::get_network_latency,
            commands::get_disk_usage,
            commands::create_directory,
            commands::delete_file,
            commands::rename_file,
            commands::create_file,
            commands::read_file_content,
            commands::read_remote_file_base64,
            commands::copy_file,
            commands::move_file_items,
            commands::start_native_file_drag,
            commands::quit_app,
            commands::confirm_quit,
            commands::detect_gpu,
            commands::get_gpu_stats,
            commands::get_websocket_port,
            commands::get_websocket_endpoint,
            // Standalone SFTP/FTP commands
            commands::sftp_connect,
            commands::sftp_standalone_disconnect,
            commands::ftp_connect,
            commands::ftp_disconnect,
            // Unified file operation commands
            commands::list_remote_files,
            commands::enqueue_file_transfers,
            commands::get_transfer_queue,
            commands::cancel_transfer,
            commands::retry_transfer,
            commands::clear_completed_transfers,
            commands::download_remote_file,
            commands::upload_remote_file,
            commands::delete_remote_item,
            commands::create_remote_directory,
            commands::rename_remote_item,
            // Local filesystem commands
            commands::list_local_files,
            commands::get_home_directory,
            commands::delete_local_item,
            commands::rename_local_item,
            commands::create_local_directory,
            commands::open_in_os,
            commands::open_url,
            commands::stat_local_path,
            // Directory synchronization commands
            commands::list_local_files_recursive,
            commands::list_remote_files_recursive,
            commands::update_menu_language,
            commands::store_connection_secret,
            commands::get_connection_secret,
            commands::delete_connection_secret,
            commands::delete_connection_secrets,
            commands::validate_private_key_path,
            commands::read_private_key_file_command,
            commands::trust_host_key,
            // Note: PTY terminal I/O now uses WebSocket instead of IPC
            // WebSocket server runs on a dynamically assigned port (9001-9010)
        ])
        .build(tauri::generate_context!())
        .expect("error while building tauri application")
        .run(|app, event| match event {
            tauri::RunEvent::Opened { urls } => {
                if app.state::<open_folders::OpenFolders>().enqueue(urls) {
                    open_folders::notify_main_window(app);
                }
            }
            tauri::RunEvent::Ready if app.state::<open_folders::OpenFolders>().has_pending() => {
                open_folders::notify_main_window(app);
            }
            tauri::RunEvent::ExitRequested { api, .. } => {
                if commands::quit_is_confirmed() {
                    return;
                }
                if app.get_webview_window("main").is_none() {
                    return;
                }
                api.prevent_exit();
                if app.emit_to("main", "quit-requested", ()).is_err() {
                    commands::mark_quit_confirmed();
                    app.exit(0);
                }
            }
            _ => {}
        });
}
