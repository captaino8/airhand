//! 局域网共享的设置（`[lan]`）：默认关闭。身份、配对码和配对过的控制端也在这一节和 `[[lan_paired]]` 里
//! （见 [`super::Realm`]），和端口、中转服务器都无关：改端口、关掉再打开之后照样有效。

use airhand_link::lan::DEFAULT_PORT;
use anyhow::{Context, Result, ensure};
use serde::{Deserialize, Serialize};
use toml_edit::{DocumentMut, value};
use tracing::warn;

use super::{Realm, edit, host_table};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct LanSettings {
    pub enabled: bool,
    pub port: u16,
}

impl Default for LanSettings {
    fn default() -> Self {
        Self {
            enabled: false,
            port: DEFAULT_PORT,
        }
    }
}

impl LanSettings {
    fn read(doc: &DocumentMut) -> Result<Self> {
        let Some(item) = doc.get("lan") else {
            return Ok(Self::default());
        };
        let table = item.as_table_like().context("expected a [lan] table")?;
        Ok(Self {
            enabled: match table.get("enabled") {
                None => false,
                Some(v) => v.as_bool().context("invalid lan.enabled")?,
            },
            port: match table.get("port") {
                None => DEFAULT_PORT,
                Some(v) => v
                    .as_integer()
                    .and_then(|n| u16::try_from(n).ok())
                    .filter(|n| *n != 0)
                    .context("invalid lan.port")?,
            },
        })
    }
}

/// 界面里改的。带着改之前看到的设置：已经变了（另一个托盘改过）就不覆盖
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct LanChange {
    pub expected: LanSettings,
    pub replacement: LanSettings,
}

pub(super) fn comment() -> String {
    tr!(
        "# 局域网共享：不经过服务器，同一局域网里的设备用本机地址直接连接。身份和配对与服务器分开。key、pairing 是加密的，不要改\n",
        "# LAN sharing: devices on the same network connect to this computer's address without a server. Identity and pairings are separate from the server's. key and pairing are encrypted, don't edit them\n"
    )
}

/// 配置文件里的设置。写错了就当作没有打开
pub fn load() -> LanSettings {
    super::read_text()
        .and_then(|t| t.parse().ok())
        .map(|doc| LanSettings::read(&doc))
        .unwrap_or_else(|| Ok(LanSettings::default()))
        .unwrap_or_else(|e| {
            warn!("config.toml: LAN sharing stays off: {e:#}");
            LanSettings::default()
        })
}

pub fn save(change: LanChange) -> Result<()> {
    edit(|doc| put(doc, change))
}

fn put(doc: &mut DocumentMut, change: LanChange) -> Result<()> {
    ensure!(change.replacement.port != 0, "invalid LAN port");
    // 文件里写错了的按默认算（和 [`load`] 一样），界面里还能改回来
    ensure!(
        LanSettings::read(doc).unwrap_or_default() == change.expected,
        "the LAN settings changed meanwhile"
    );
    let table = host_table(doc, Realm::Lan)?;
    table["enabled"] = value(change.replacement.enabled);
    table["port"] = value(i64::from(change.replacement.port));
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::{Paired, host_security_in, put_paired, regenerate};

    fn read(text: &str) -> Result<LanSettings> {
        LanSettings::read(&text.parse().unwrap())
    }

    #[test]
    fn sharing_is_off_unless_the_file_says_so() {
        let off = LanSettings::default();
        assert_eq!((off.enabled, off.port), (false, 4434));
        assert_eq!(read("").unwrap(), off);
        assert_eq!(read("[lan]\nport = 4434").unwrap(), off);
        assert!(read("[lan]\nenabled = true").unwrap().enabled);
        for bad in [
            "lan = true",
            "[lan]\nenabled = 1",
            "[lan]\nenabled = true\nport = 0",
            "[lan]\nenabled = true\nport = 65536",
            "[lan]\nenabled = true\nport = \"4434\"",
        ] {
            assert!(read(bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn changes_do_not_overwrite_newer_settings_or_credentials() {
        let mut doc = regenerate(None).unwrap();
        let off = LanSettings::default();
        let on = LanSettings {
            enabled: true,
            port: 5000,
        };
        let change = |expected, replacement| LanChange {
            expected,
            replacement,
        };
        put(&mut doc, change(off, on)).unwrap();
        host_table(&mut doc, Realm::Lan).unwrap()["pairing_locked"] = value(true);
        assert!(put(&mut doc, change(off, off)).is_err());
        assert!(put(&mut doc, change(on, LanSettings { port: 0, ..on })).is_err());
        assert_eq!(LanSettings::read(&doc).unwrap(), on);

        // 两边的配对互不相通；重新生成配置文件时都留着
        let key = "ab".repeat(32);
        let paired = [Paired {
            key: key.clone(),
            name: "PC".into(),
            since: 0,
        }];
        put_paired(&mut doc, Realm::Lan, &paired);
        assert!(host_security_in(&doc, Realm::Relay).pairing.paired.is_empty());
        put(&mut doc, change(on, off)).unwrap();
        let doc = regenerate(Some(&doc.to_string())).unwrap();
        assert_eq!(LanSettings::read(&doc).unwrap(), off);
        let saved = host_security_in(&doc, Realm::Lan).pairing;
        assert!(saved.locked);
        assert_eq!(saved.paired[0].key, key);
    }
}
