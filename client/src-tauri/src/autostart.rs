//! Linux：登录图形桌面后自动启动，只用于 deb 安装的那一份。
//!
//! 是 XDG 自动启动目录里的一个 `airhand.desktop`（带 `--background`，只在托盘里运行）。以这个文件为准，config.toml
//! 里不记。默认关闭。用户自己写的、改过的同名文件一律不动。

use std::fs;
use std::io::{ErrorKind, Read, Write};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt};
use std::path::Path;

use anyhow::{Result, ensure};

const NAME: &str = "airhand.desktop";
const ENTRY: &str = "[Desktop Entry]\n\
Type=Application\n\
Name=Airhand\n\
TryExec=/usr/bin/airhand\n\
Exec=/usr/bin/airhand --background\n\
Icon=airhand\n\
Terminal=false\n\
X-Airhand-Managed=true\n";

/// 打开着没有。目录或文件不是我们能放心管理的（别人能写、符号链接、改过的内容）时出错
fn inspect(dir: &Path) -> Result<bool> {
    ensure!(dir.is_absolute(), "no absolute configuration directory");
    match fs::symlink_metadata(dir) {
        Ok(meta) => ensure!(
            meta.is_dir() && meta.uid() == unsafe { libc::geteuid() } && meta.mode() & 0o022 == 0,
            "untrusted autostart directory"
        ),
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(false),
        Err(e) => return Err(e.into()),
    }
    // 不跟随符号链接，也不会被管道之类的挡住
    let file = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(dir.join(NAME));
    let file = match file {
        Ok(f) => f,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(false),
        Err(e) => return Err(e.into()),
    };
    ensure!(file.metadata()?.is_file(), "the login item isn't a file");
    let mut data = Vec::new();
    file.take(ENTRY.len() as u64 + 1).read_to_end(&mut data)?;
    ensure!(
        data == ENTRY.as_bytes(),
        "the login item wasn't written by Airhand or was modified"
    );
    Ok(true)
}

fn set(dir: &Path, on: bool) -> Result<()> {
    if inspect(dir)? == on {
        return Ok(());
    }
    let path = dir.join(NAME);
    if !on {
        fs::remove_file(path)?;
        return Ok(());
    }
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(dir)?;
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o644)
        .open(&path)?;
    if let Err(e) = file.write_all(ENTRY.as_bytes()).and_then(|()| file.sync_all()) {
        // 写了一半的不留下：之后会被当成用户改过的
        let _ = fs::remove_file(&path);
        return Err(e.into());
    }
    Ok(())
}

#[cfg(target_os = "linux")]
pub use manage::update;

#[cfg(target_os = "linux")]
mod manage {
    use std::sync::Mutex;

    use anyhow::Context;
    use tracing::warn;

    use super::*;
    use crate::status::{AutostartView, StatusHub};

    /// 系统（管理员）也放了同名的登录项：删掉用户的那个只会让系统的露出来，关不掉
    fn inherited(user: &Path) -> bool {
        let roots = std::env::var_os("XDG_CONFIG_DIRS")
            .filter(|v| !v.is_empty())
            .unwrap_or_else(|| "/etc/xdg".into());
        std::env::split_paths(&roots)
            .filter(|p| p.is_absolute())
            .map(|p| p.join("autostart"))
            .any(|dir| dir != user && dir.join(NAME).exists())
    }

    fn view(request: Option<bool>) -> Result<AutostartView> {
        let dir = dirs::config_dir()
            .context("no configuration directory")?
            .join("autostart");
        if inherited(&dir) {
            return Ok(AutostartView {
                on: true,
                enabled: false,
                note: Some("systemLoginItem"),
            });
        }
        if let Some(on) = request
            && let Err(e) = set(&dir, on)
        {
            warn!("can't change the login item: {e:#}");
        }
        let on = inspect(&dir)?;
        Ok(AutostartView {
            on,
            enabled: true,
            note: request.is_some_and(|v| v != on).then_some("writeFailed"),
        })
    }

    /// 打开 / 关掉（`None`：只重新读取），结果写进状态。要读写文件，在单独的线程上做
    pub fn update(hub: &StatusHub, request: Option<bool>) {
        let hub = hub.clone();
        std::thread::spawn(move || {
            static WRITER: Mutex<()> = Mutex::new(());
            let _writer = WRITER.lock().unwrap();
            let view = view(request).unwrap_or_else(|e| {
                warn!("can't manage the login item: {e:#}");
                AutostartView {
                    on: false,
                    enabled: false,
                    note: Some("unavailable"),
                }
            });
            hub.send_if_modified(|s| s.linux_autostart.replace(view) != Some(view));
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{PermissionsExt, symlink};

    #[test]
    fn login_item_is_opt_in_and_idempotent() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("custom config/autostart");
        set(&dir, false).unwrap();
        assert!(!dir.exists());
        set(&dir, true).unwrap();
        set(&dir, true).unwrap();
        assert!(inspect(&dir).unwrap());
        let text = fs::read_to_string(dir.join(NAME)).unwrap();
        assert!(text.contains("\nExec=/usr/bin/airhand --background\n"));
        set(&dir, false).unwrap();
        assert!(!inspect(&dir).unwrap());
    }

    #[test]
    fn preserves_manual_entries_links_and_shared_directories() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path();
        let path = dir.join(NAME);
        for text in ["Hidden=true".to_owned(), format!("{ENTRY}Hidden=true\n")] {
            fs::write(&path, &text).unwrap();
            for on in [false, true] {
                assert!(set(dir, on).is_err());
            }
            assert_eq!(fs::read_to_string(&path).unwrap(), text);
        }
        fs::remove_file(&path).unwrap();
        let target = dir.join("target");
        fs::write(&target, ENTRY).unwrap();
        symlink(&target, &path).unwrap();
        assert!(set(dir, false).is_err());
        assert!(path.is_symlink());
        symlink(dir, dir.join("linked")).unwrap();
        assert!(set(&dir.join("linked"), true).is_err());
        let shared = dir.join("shared");
        fs::create_dir(&shared).unwrap();
        fs::set_permissions(&shared, fs::Permissions::from_mode(0o777)).unwrap();
        assert!(set(&shared, true).is_err());
    }
}
