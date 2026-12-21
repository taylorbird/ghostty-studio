//! Background update checks, run entirely in Rust.
//!
//! The WebView has no updater permission and no update IPC. Rust fetches the
//! pinned HTTPS feed from `tauri.conf.json`, the updater plugin verifies the
//! archive's Ed25519 signature against the compiled-in public key before
//! installing (`requireSignedVersion` also binds that signature to the
//! announced version), and every install needs the user to accept a native
//! dialog.

use std::{
    sync::atomic::{AtomicBool, Ordering},
    time::Duration,
};

use tauri::AppHandle;
use tauri_plugin_dialog::{DialogExt, MessageDialogButtons, MessageDialogKind};
use tauri_plugin_updater::UpdaterExt;

const FIRST_CHECK_DELAY: Duration = Duration::from_secs(15);
const CHECK_INTERVAL: Duration = Duration::from_secs(6 * 60 * 60);
const REQUEST_TIMEOUT: Duration = Duration::from_secs(60);

/// Set once the user declines a version, so the periodic check stays quiet
/// for the rest of this launch.
static DECLINED: AtomicBool = AtomicBool::new(false);

pub fn spawn_background_checks(app: AppHandle) {
    if cfg!(debug_assertions) {
        return;
    }
    tauri::async_runtime::spawn(async move {
        tokio::time::sleep(FIRST_CHECK_DELAY).await;
        loop {
            if !DECLINED.load(Ordering::Relaxed) {
                if let Err(error) = check_once(&app).await {
                    // Error classes only; never the feed body or local paths.
                    eprintln!("update check failed: {}", error_class(&error));
                }
            }
            tokio::time::sleep(CHECK_INTERVAL).await;
        }
    });
}

async fn check_once(app: &AppHandle) -> Result<(), tauri_plugin_updater::Error> {
    let updater = app.updater_builder().timeout(REQUEST_TIMEOUT).build()?;
    let Some(update) = updater.check().await? else {
        return Ok(());
    };

    let copy = UpdateCopy::for_locale(Locale::detect(), &update.current_version, &update.version);
    if !ask(
        app,
        copy.prompt_title,
        copy.prompt_body,
        copy.install,
        copy.later,
    )
    .await
    {
        DECLINED.store(true, Ordering::Relaxed);
        return Ok(());
    }

    // download_and_install verifies the signature before touching the bundle.
    if let Err(error) = update.download_and_install(|_, _| {}, || {}).await {
        tell(
            app,
            copy.failed_title,
            copy.failed_body.clone(),
            MessageDialogKind::Error,
        )
        .await;
        return Err(error);
    }
    app.restart();
}

async fn ask(app: &AppHandle, title: String, body: String, yes: String, no: String) -> bool {
    let app = app.clone();
    tauri::async_runtime::spawn_blocking(move || {
        app.dialog()
            .message(body)
            .title(title)
            .kind(MessageDialogKind::Info)
            .buttons(MessageDialogButtons::OkCancelCustom(yes, no))
            .blocking_show()
    })
    .await
    .unwrap_or(false)
}

async fn tell(app: &AppHandle, title: String, body: String, kind: MessageDialogKind) {
    let app = app.clone();
    let _ = tauri::async_runtime::spawn_blocking(move || {
        app.dialog()
            .message(body)
            .title(title)
            .kind(kind)
            .blocking_show();
    })
    .await;
}

fn error_class(error: &tauri_plugin_updater::Error) -> &'static str {
    use tauri_plugin_updater::Error as E;
    match error {
        E::Network(_) | E::Reqwest(_) => "network",
        E::Minisign(_) | E::Base64(_) | E::SignatureUtf8(_) => "signature",
        E::ReleaseNotFound => "feed",
        _ => "other",
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Locale {
    En,
    ZhCn,
}

impl Locale {
    fn detect() -> Self {
        Self::from_tag(sys_locale::get_locale().as_deref())
    }

    fn from_tag(tag: Option<&str>) -> Self {
        match tag {
            Some(tag) if tag.to_ascii_lowercase().starts_with("zh") => Self::ZhCn,
            _ => Self::En,
        }
    }
}

struct UpdateCopy {
    prompt_title: String,
    prompt_body: String,
    install: String,
    later: String,
    failed_title: String,
    failed_body: String,
}

impl UpdateCopy {
    fn for_locale(locale: Locale, current: &str, next: &str) -> Self {
        let current = bounded_version(current);
        let next = bounded_version(next);
        match locale {
            Locale::En => Self {
                prompt_title: "Update available".into(),
                prompt_body: format!(
                    "Ghostty Studio {next} is available. You have {current}.\n\n\
                     Install it now? Ghostty Studio will restart. Unapplied drafts are not kept."
                ),
                install: "Install and restart".into(),
                later: "Later".into(),
                failed_title: "Update failed".into(),
                failed_body:
                    "The update could not be installed. Your current version is unchanged. \
                              You can try again next launch or download it from the releases page."
                        .into(),
            },
            Locale::ZhCn => Self {
                prompt_title: "有可用更新".into(),
                prompt_body: format!(
                    "Ghostty Studio {next} 已发布，当前版本为 {current}。\n\n\
                     现在安装吗？Ghostty Studio 将会重启，未应用的草稿不会保留。"
                ),
                install: "安装并重启".into(),
                later: "稍后".into(),
                failed_title: "更新失败".into(),
                failed_body:
                    "无法安装更新，当前版本未受影响。你可以在下次启动时重试，或从发布页面下载。"
                        .into(),
            },
        }
    }
}

/// Versions come from the remote feed: keep only semver characters and cap
/// the length so the dialog cannot carry arbitrary text.
fn bounded_version(raw: &str) -> String {
    raw.chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '+'))
        .take(32)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn chinese_system_locales_get_chinese_copy() {
        assert_eq!(Locale::from_tag(Some("zh-Hans-CN")), Locale::ZhCn);
        assert_eq!(Locale::from_tag(Some("zh_CN")), Locale::ZhCn);
        assert_eq!(Locale::from_tag(Some("en-US")), Locale::En);
        assert_eq!(Locale::from_tag(None), Locale::En);
    }

    #[test]
    fn feed_versions_are_sanitized_before_display() {
        assert_eq!(bounded_version("1.2.3-beta.1+build"), "1.2.3-beta.1+build");
        assert_eq!(
            bounded_version("1.0\n\nClick here http://x"),
            "1.0Clickherehttpx"
        );
        assert_eq!(bounded_version(&"9".repeat(100)).len(), 32);
    }

    #[test]
    fn prompt_names_both_versions() {
        let copy = UpdateCopy::for_locale(Locale::En, "0.5.0", "0.6.0");
        assert!(copy.prompt_body.contains("0.6.0"));
        assert!(copy.prompt_body.contains("0.5.0"));
        let copy = UpdateCopy::for_locale(Locale::ZhCn, "0.5.0", "0.6.0");
        assert!(copy.prompt_body.contains("0.6.0"));
    }
}
