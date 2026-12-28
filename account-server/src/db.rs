//! SQLite persistence layer for users, sessions, devices, guest assist codes, and WoL jobs.

use std::path::Path;
use std::sync::Mutex;

use anyhow::{Context, Result, bail};
use rusqlite::{Connection, OptionalExtension, params};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::auth::{now_ms, now_secs, random_hex};

/// A device is considered online if it sent a heartbeat within this window.
pub const ONLINE_WINDOW_MS: i64 = 45_000;
/// Unclaimed WoL jobs expire after 2 minutes.
pub const WOL_JOB_TTL_MS: i64 = 120_000;

pub struct Db {
    conn: Mutex<Connection>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UserRecord {
    pub id: i64,
    pub username: String,
    pub password_hash: String,
    #[serde(default)]
    pub is_admin: bool,
    pub created_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DeviceRecord {
    pub id: String,
    pub host_key: String,
    pub relay_server: String,
    pub control_code: String,
    pub name: String,
    pub alias: Option<String>,
    pub group_name: Option<String>,
    pub os: String,
    pub platform: String,
    pub mac_addrs: Vec<String>,
    pub lan_addrs: Vec<String>,
    pub config: Option<Value>,
    pub locked: bool,
    pub online: bool,
    pub last_seen_ms: i64,
    pub updated_at: i64,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HeartbeatInput {
    pub device_id: Option<String>,
    pub host_key: String,
    #[serde(default)]
    pub controller_key: Option<String>,
    pub relay_server: String,
    pub control_code: String,
    pub name: String,
    #[serde(default)]
    pub os: String,
    #[serde(default)]
    pub platform: String,
    #[serde(default)]
    pub mac_addrs: Vec<String>,
    #[serde(default)]
    pub lan_addrs: Vec<String>,
    #[serde(default)]
    pub locked: bool,
    #[serde(default)]
    pub config: Option<Value>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WolJob {
    pub id: String,
    pub target_device_id: String,
    pub target_mac: String,
    pub broadcast_ip: String,
    pub created_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct HeartbeatReply {
    pub device_id: String,
    pub kick_requested: bool,
    pub pending_wol: Vec<WolJob>,
    #[serde(default)]
    pub trusted_controller_keys: Vec<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DevicePatch {
    pub alias: Option<String>,
    pub group_name: Option<String>,
    pub config: Option<Value>,
    pub mac_addrs: Option<Vec<String>>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GuestCodeRecord {
    pub code: String,
    pub relay_server: String,
    pub control_code: String,
    pub host_key: Option<String>,
    pub pairing_code: Option<String>,
    pub label: Option<String>,
    pub expires_at: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RelayRecord {
    pub id: i64,
    pub name: String,
    pub server: String,
    pub fingerprint: String,
    pub is_primary: bool,
    pub updated_at: i64,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AuditRecord {
    pub id: i64,
    pub user_id: Option<i64>,
    pub username: String,
    pub action: String,
    pub target: String,
    pub detail: String,
    pub created_at: i64,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionInfo {
    pub jti: String,
    pub user_id: i64,
    pub username: String,
    pub device_label: String,
    pub created_at: i64,
    pub expires_at: i64,
    pub revoked: bool,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AdminUserInfo {
    pub id: i64,
    pub username: String,
    pub created_at: i64,
    pub device_count: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UserPreferencesRecord {
    pub preferences: Value,
    pub updated_at: i64,
}

impl Db {
    pub fn open(path: &Path) -> Result<Self> {
        if let Some(parent) = path.parent()
            && !parent.as_os_str().is_empty()
        {
            std::fs::create_dir_all(parent)
                .with_context(|| format!("create {}", parent.display()))?;
        }
        let conn = Connection::open(path).with_context(|| format!("open {}", path.display()))?;
        conn.execute_batch(
            "
            PRAGMA journal_mode = WAL;
            PRAGMA foreign_keys = ON;
            PRAGMA busy_timeout = 5000;

            CREATE TABLE IF NOT EXISTS users (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                username TEXT NOT NULL UNIQUE COLLATE NOCASE,
                password_hash TEXT NOT NULL,
                is_admin INTEGER NOT NULL DEFAULT 0,
                created_at INTEGER NOT NULL
            );

            CREATE TABLE IF NOT EXISTS sessions (
                jti TEXT PRIMARY KEY,
                user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                device_label TEXT NOT NULL DEFAULT '',
                created_at INTEGER NOT NULL,
                expires_at INTEGER NOT NULL,
                revoked INTEGER NOT NULL DEFAULT 0
            );

            CREATE TABLE IF NOT EXISTS devices (
                id TEXT PRIMARY KEY,
                user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                host_key TEXT NOT NULL,
                relay_server TEXT NOT NULL DEFAULT '',
                control_code TEXT NOT NULL DEFAULT '',
                name TEXT NOT NULL DEFAULT '',
                alias TEXT,
                group_name TEXT,
                os TEXT NOT NULL DEFAULT '',
                platform TEXT NOT NULL DEFAULT '',
                mac_addrs_json TEXT NOT NULL DEFAULT '[]',
                lan_addrs_json TEXT NOT NULL DEFAULT '[]',
                config_json TEXT,
                locked INTEGER NOT NULL DEFAULT 0,
                last_seen_ms INTEGER NOT NULL DEFAULT 0,
                kick_requested_at INTEGER NOT NULL DEFAULT 0,
                updated_at INTEGER NOT NULL DEFAULT 0,
                UNIQUE(user_id, host_key)
            );

            CREATE TABLE IF NOT EXISTS guest_codes (
                code TEXT PRIMARY KEY,
                user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                relay_server TEXT NOT NULL,
                control_code TEXT NOT NULL,
                host_key TEXT,
                pairing_code TEXT,
                label TEXT,
                created_at INTEGER NOT NULL,
                expires_at INTEGER NOT NULL,
                redeemed_at INTEGER
            );

            CREATE TABLE IF NOT EXISTS wol_jobs (
                id TEXT PRIMARY KEY,
                user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                target_device_id TEXT NOT NULL,
                target_mac TEXT NOT NULL,
                broadcast_ip TEXT NOT NULL DEFAULT '255.255.255.255',
                created_at INTEGER NOT NULL,
                claimed_by TEXT,
                acked_at INTEGER
            );

            CREATE TABLE IF NOT EXISTS relays (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                name TEXT NOT NULL DEFAULT '',
                server TEXT NOT NULL UNIQUE,
                fingerprint TEXT NOT NULL DEFAULT '',
                is_primary INTEGER NOT NULL DEFAULT 0,
                updated_at INTEGER NOT NULL
            );

            CREATE TABLE IF NOT EXISTS audit_logs (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                user_id INTEGER,
                username TEXT NOT NULL DEFAULT '',
                action TEXT NOT NULL,
                target TEXT NOT NULL DEFAULT '',
                detail TEXT NOT NULL DEFAULT '',
                created_at INTEGER NOT NULL
            );

            CREATE TABLE IF NOT EXISTS account_controllers (
                user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
                controller_key TEXT NOT NULL,
                session_jti TEXT NOT NULL DEFAULT '',
                device_label TEXT NOT NULL DEFAULT '',
                platform TEXT NOT NULL DEFAULT '',
                last_seen_ms INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (user_id, controller_key)
            );

            CREATE TABLE IF NOT EXISTS user_preferences (
                user_id INTEGER PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
                prefs_json TEXT NOT NULL DEFAULT '{}',
                updated_at INTEGER NOT NULL DEFAULT 0
            );
            ",
        )?;
        // Backfill columns on pre-existing SQLite databases.
        let _ = conn.execute(
            "ALTER TABLE users ADD COLUMN is_admin INTEGER NOT NULL DEFAULT 0",
            [],
        );
        let _ = conn.execute(
            "ALTER TABLE devices ADD COLUMN controller_key TEXT NOT NULL DEFAULT ''",
            [],
        );
        Ok(Self {
            conn: Mutex::new(conn),
        })
    }

    pub fn create_user(&self, username: &str, password_hash: &str) -> Result<UserRecord> {
        self.create_user_with_role(username, password_hash, false)
    }

    pub fn create_user_with_role(
        &self,
        username: &str,
        password_hash: &str,
        is_admin: bool,
    ) -> Result<UserRecord> {
        let now = now_secs();
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT INTO users (username, password_hash, is_admin, created_at) VALUES (?1, ?2, ?3, ?4)",
            params![username, password_hash, if is_admin { 1 } else { 0 }, now],
        )
        .context("username already exists")?;
        let id = conn.last_insert_rowid();
        Ok(UserRecord {
            id,
            username: username.to_owned(),
            password_hash: password_hash.to_owned(),
            is_admin,
            created_at: now,
        })
    }

    pub fn user_count(&self) -> Result<i64> {
        let conn = self.conn.lock().unwrap();
        let n: i64 = conn.query_row("SELECT COUNT(*) FROM users", [], |r| r.get(0))?;
        Ok(n)
    }

    pub fn bootstrap_super_admin(
        &self,
        username: &str,
        password_hash: &str,
    ) -> Result<Option<UserRecord>> {
        if let Some(existing) = self.find_user(username)? {
            if !existing.is_admin {
                let conn = self.conn.lock().unwrap();
                conn.execute("UPDATE users SET is_admin = 1 WHERE id = ?1", params![existing.id])?;
            }
            return Ok(None);
        }
        let user = self.create_user_with_role(username, password_hash, true)?;
        Ok(Some(user))
    }

    pub fn update_password(&self, user_id: i64, password_hash: &str) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "UPDATE users SET password_hash = ?1 WHERE id = ?2",
            params![password_hash, user_id],
        )?;
        Ok(())
    }

    pub fn find_user_by_id(&self, id: i64) -> Result<Option<UserRecord>> {
        let conn = self.conn.lock().unwrap();
        let row = conn
            .query_row(
                "SELECT id, username, password_hash, is_admin, created_at FROM users WHERE id = ?1",
                params![id],
                |r| {
                    Ok(UserRecord {
                        id: r.get(0)?,
                        username: r.get(1)?,
                        password_hash: r.get(2)?,
                        is_admin: r.get::<_, i64>(3)? != 0,
                        created_at: r.get(4)?,
                    })
                },
            )
            .optional()?;
        Ok(row)
    }

    pub fn find_user(&self, username: &str) -> Result<Option<UserRecord>> {
        let conn = self.conn.lock().unwrap();
        let row = conn
            .query_row(
                "SELECT id, username, password_hash, is_admin, created_at FROM users WHERE username = ?1",
                params![username],
                |r| {
                    Ok(UserRecord {
                        id: r.get(0)?,
                        username: r.get(1)?,
                        password_hash: r.get(2)?,
                        is_admin: r.get::<_, i64>(3)? != 0,
                        created_at: r.get(4)?,
                    })
                },
            )
            .optional()?;
        Ok(row)
    }

    pub fn create_session(
        &self,
        jti: &str,
        user_id: i64,
        device_label: &str,
        expires_at: i64,
    ) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT INTO sessions (jti, user_id, device_label, created_at, expires_at, revoked)
             VALUES (?1, ?2, ?3, ?4, ?5, 0)",
            params![jti, user_id, device_label, now_secs(), expires_at],
        )?;
        Ok(())
    }

    pub fn session_active(&self, jti: &str, user_id: i64) -> Result<bool> {
        let conn = self.conn.lock().unwrap();
        let active: Option<i64> = conn
            .query_row(
                "SELECT 1 FROM sessions WHERE jti = ?1 AND user_id = ?2 AND revoked = 0 AND expires_at >= ?3",
                params![jti, user_id, now_secs()],
                |r| r.get(0),
            )
            .optional()?;
        Ok(active.is_some())
    }

    pub fn revoke_session(&self, jti: &str, user_id: i64) -> Result<()> {
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "UPDATE sessions SET revoked = 1 WHERE jti = ?1 AND user_id = ?2",
            params![jti, user_id],
        )?;
        let _ = conn.execute(
            "DELETE FROM account_controllers WHERE user_id = ?1 AND session_jti = ?2",
            params![user_id, jti],
        );
        Ok(())
    }

    pub fn register_controller_key(
        &self,
        user_id: i64,
        session_jti: &str,
        controller_key: &str,
        device_label: &str,
        platform: &str,
    ) -> Result<Vec<String>> {
        let key = normalize_hex_key(controller_key, "controllerKey")?;
        let now = now_ms();
        let conn = self.conn.lock().unwrap();
        upsert_controller_key_locked(
            &conn,
            user_id,
            &key,
            session_jti,
            device_label,
            platform,
            now,
        )?;
        trusted_controller_keys_locked(&conn, user_id)
    }

    pub fn list_trusted_controller_keys(&self, user_id: i64) -> Result<Vec<String>> {
        let conn = self.conn.lock().unwrap();
        trusted_controller_keys_locked(&conn, user_id)
    }

    pub fn heartbeat(
        &self,
        user_id: i64,
        session_jti: &str,
        input: HeartbeatInput,
    ) -> Result<HeartbeatReply> {
        let now = now_ms();
        let host_key = normalize_hex_key(&input.host_key, "hostKey")?;
        let controller_key = input
            .controller_key
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|k| normalize_hex_key(k, "controllerKey"))
            .transpose()?;
        let macs_json = serde_json::to_string(&input.mac_addrs)?;
        let lans_json = serde_json::to_string(&input.lan_addrs)?;
        let config_json = input
            .config
            .as_ref()
            .map(serde_json::to_string)
            .transpose()?;

        let conn = self.conn.lock().unwrap();
        let existing: Option<(String, i64)> = conn
            .query_row(
                "SELECT id, kick_requested_at FROM devices WHERE user_id = ?1 AND host_key = ?2",
                params![user_id, host_key],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;

        let (device_id, kick_requested) = if let Some((id, kick_at)) = existing {
            conn.execute(
                "UPDATE devices
                 SET relay_server = ?1,
                     control_code = ?2,
                     name = ?3,
                     os = ?4,
                     platform = ?5,
                     mac_addrs_json = CASE WHEN ?6 != '[]' THEN ?6 ELSE mac_addrs_json END,
                     lan_addrs_json = ?7,
                     config_json = COALESCE(?8, config_json),
                     locked = ?9,
                     controller_key = CASE WHEN ?10 != '' THEN ?10 ELSE controller_key END,
                     last_seen_ms = ?11,
                     kick_requested_at = 0,
                     updated_at = ?11
                 WHERE id = ?12 AND user_id = ?13",
                params![
                    input.relay_server.trim(),
                    input.control_code.trim(),
                    input.name.trim(),
                    input.os.trim(),
                    input.platform.trim(),
                    macs_json,
                    lans_json,
                    config_json,
                    i64::from(input.locked),
                    controller_key.as_deref().unwrap_or(""),
                    now,
                    id,
                    user_id,
                ],
            )?;
            (id, kick_at > 0)
        } else {
            let id = input
                .device_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty() && s.len() <= 64)
                .map(str::to_owned)
                .unwrap_or_else(|| format!("dev_{}", &host_key[..16]));
            conn.execute(
                "INSERT INTO devices (
                    id, user_id, host_key, controller_key, relay_server, control_code, name, os, platform,
                    mac_addrs_json, lan_addrs_json, config_json, locked, last_seen_ms,
                    kick_requested_at, updated_at
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, 0, ?14)",
                params![
                    id,
                    user_id,
                    host_key,
                    controller_key.as_deref().unwrap_or(""),
                    input.relay_server.trim(),
                    input.control_code.trim(),
                    input.name.trim(),
                    input.os.trim(),
                    input.platform.trim(),
                    macs_json,
                    lans_json,
                    config_json,
                    i64::from(input.locked),
                    now,
                ],
            )?;
            (id, false)
        };

        if let Some(ref ck) = controller_key {
            upsert_controller_key_locked(
                &conn,
                user_id,
                ck,
                session_jti,
                input.name.trim(),
                input.platform.trim(),
                now,
            )?;
        }

        // Pick up pending WoL jobs targeted at *other* devices under the same account.
        let cutoff = now - WOL_JOB_TTL_MS;
        let mut stmt = conn.prepare(
            "SELECT id, target_device_id, target_mac, broadcast_ip, created_at
             FROM wol_jobs
             WHERE user_id = ?1
               AND target_device_id != ?2
               AND acked_at IS NULL
               AND created_at >= ?3
               AND (claimed_by IS NULL OR claimed_by = ?2)
             ORDER BY created_at ASC
             LIMIT 10",
        )?;
        let jobs: Vec<WolJob> = stmt
            .query_map(params![user_id, device_id, cutoff], |r| {
                Ok(WolJob {
                    id: r.get(0)?,
                    target_device_id: r.get(1)?,
                    target_mac: r.get(2)?,
                    broadcast_ip: r.get(3)?,
                    created_at: r.get(4)?,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;

        for job in &jobs {
            let _ = conn.execute(
                "UPDATE wol_jobs SET claimed_by = ?1 WHERE id = ?2 AND claimed_by IS NULL",
                params![device_id, job.id],
            );
        }

        let trusted_controller_keys = trusted_controller_keys_locked(&conn, user_id)?;

        Ok(HeartbeatReply {
            device_id,
            kick_requested,
            pending_wol: jobs,
            trusted_controller_keys,
        })
    }

    pub fn list_devices(&self, user_id: i64) -> Result<Vec<DeviceRecord>> {
        let now = now_ms();
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT id, host_key, relay_server, control_code, name, alias, group_name,
                    os, platform, mac_addrs_json, lan_addrs_json, config_json,
                    locked, last_seen_ms, updated_at
             FROM devices
             WHERE user_id = ?1
             ORDER BY last_seen_ms DESC",
        )?;
        let rows = stmt
            .query_map(params![user_id], |r| {
                let mac_json: String = r.get(9)?;
                let lan_json: String = r.get(10)?;
                let cfg_json: Option<String> = r.get(11)?;
                let last_seen_ms: i64 = r.get(13)?;
                Ok(DeviceRecord {
                    id: r.get(0)?,
                    host_key: r.get(1)?,
                    relay_server: r.get(2)?,
                    control_code: r.get(3)?,
                    name: r.get(4)?,
                    alias: r.get(5)?,
                    group_name: r.get(6)?,
                    os: r.get(7)?,
                    platform: r.get(8)?,
                    mac_addrs: serde_json::from_str(&mac_json).unwrap_or_default(),
                    lan_addrs: serde_json::from_str(&lan_json).unwrap_or_default(),
                    config: cfg_json.and_then(|s| serde_json::from_str(&s).ok()),
                    locked: r.get::<_, i64>(12)? != 0,
                    online: now.saturating_sub(last_seen_ms) <= ONLINE_WINDOW_MS,
                    last_seen_ms,
                    updated_at: r.get(14)?,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows)
    }

    pub fn get_user_preferences(&self, user_id: i64) -> Result<UserPreferencesRecord> {
        let conn = self.conn.lock().unwrap();
        let row: Option<(String, i64)> = conn
            .query_row(
                "SELECT prefs_json, updated_at FROM user_preferences WHERE user_id = ?1",
                params![user_id],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        match row {
            Some((raw, updated_at)) => {
                let preferences = serde_json::from_str(&raw).unwrap_or_else(|_| Value::Object(Default::default()));
                Ok(UserPreferencesRecord { preferences, updated_at })
            }
            None => Ok(UserPreferencesRecord {
                preferences: Value::Object(Default::default()),
                updated_at: 0,
            }),
        }
    }

    pub fn merge_user_preferences(&self, user_id: i64, patch: Value) -> Result<UserPreferencesRecord> {
        if !patch.is_object() {
            bail!("preferences must be a JSON object");
        }
        let now = now_ms();
        let conn = self.conn.lock().unwrap();
        let existing_raw: Option<String> = conn
            .query_row(
                "SELECT prefs_json FROM user_preferences WHERE user_id = ?1",
                params![user_id],
                |r| r.get(0),
            )
            .optional()?;
        let mut merged = existing_raw
            .and_then(|s| serde_json::from_str::<Value>(&s).ok())
            .filter(|v| v.is_object())
            .unwrap_or_else(|| Value::Object(Default::default()));
        merge_json_objects(&mut merged, patch);
        let serialized = serde_json::to_string(&merged)?;
        if serialized.len() > 256 * 1024 {
            bail!("preferences payload exceeds 256 KiB limit");
        }
        conn.execute(
            "INSERT INTO user_preferences (user_id, prefs_json, updated_at)
             VALUES (?1, ?2, ?3)
             ON CONFLICT(user_id) DO UPDATE SET
                 prefs_json = excluded.prefs_json,
                 updated_at = excluded.updated_at",
            params![user_id, serialized, now],
        )?;
        Ok(UserPreferencesRecord {
            preferences: merged,
            updated_at: now,
        })
    }

    pub fn patch_device(&self, user_id: i64, device_id: &str, patch: DevicePatch) -> Result<bool> {
        let conn = self.conn.lock().unwrap();
        let now = now_ms();
        let alias_set = patch.alias.is_some();
        let alias = patch
            .alias
            .map(|s| s.trim().chars().take(100).collect::<String>())
            .filter(|s| !s.is_empty());
        let group_set = patch.group_name.is_some();
        let group_name = patch
            .group_name
            .map(|s| s.trim().chars().take(60).collect::<String>())
            .filter(|s| !s.is_empty());
        let config_json = if let Some(patch_cfg) = patch.config {
            let existing_raw: Option<Option<String>> = conn
                .query_row(
                    "SELECT config_json FROM devices WHERE id = ?1 AND user_id = ?2",
                    params![device_id, user_id],
                    |r| r.get(0),
                )
                .optional()?;
            let merged = if patch_cfg.is_object() {
                let mut base = existing_raw
                    .flatten()
                    .and_then(|s| serde_json::from_str::<Value>(&s).ok())
                    .filter(|v| v.is_object())
                    .unwrap_or_else(|| Value::Object(Default::default()));
                merge_json_objects(&mut base, patch_cfg);
                base
            } else {
                patch_cfg
            };
            let s = serde_json::to_string(&merged)?;
            if s.len() > 64 * 1024 {
                bail!("device config exceeds 64 KiB limit");
            }
            Some(s)
        } else {
            None
        };
        let macs_json = patch
            .mac_addrs
            .as_ref()
            .map(serde_json::to_string)
            .transpose()?;

        let updated = conn.execute(
            "UPDATE devices
             SET alias = CASE WHEN ?8 THEN ?1 ELSE alias END,
                 group_name = CASE WHEN ?9 THEN ?2 ELSE group_name END,
                 config_json = COALESCE(?3, config_json),
                 mac_addrs_json = COALESCE(?4, mac_addrs_json),
                 updated_at = ?5
             WHERE id = ?6 AND user_id = ?7",
            params![alias, group_name, config_json, macs_json, now, device_id, user_id, alias_set, group_set],
        )?;
        Ok(updated > 0)
    }

    pub fn delete_device(&self, user_id: i64, device_id: &str) -> Result<bool> {
        let conn = self.conn.lock().unwrap();
        let controller_key: Option<String> = conn
            .query_row(
                "SELECT controller_key FROM devices WHERE id = ?1 AND user_id = ?2",
                params![device_id, user_id],
                |r| r.get(0),
            )
            .optional()?;
        let n = conn.execute(
            "DELETE FROM devices WHERE id = ?1 AND user_id = ?2",
            params![device_id, user_id],
        )?;
        if let Some(ck) = controller_key.filter(|k| !k.is_empty()) {
            let _ = conn.execute(
                "DELETE FROM account_controllers WHERE user_id = ?1 AND controller_key = ?2",
                params![user_id, ck],
            );
        }
        Ok(n > 0)
    }

    pub fn request_kick(&self, user_id: i64, device_id: &str) -> Result<bool> {
        let conn = self.conn.lock().unwrap();
        let n = conn.execute(
            "UPDATE devices SET kick_requested_at = ?1 WHERE id = ?2 AND user_id = ?3",
            params![now_ms(), device_id, user_id],
        )?;
        Ok(n > 0)
    }

    pub fn enqueue_wol(
        &self,
        user_id: i64,
        target_device_id: &str,
        explicit_mac: Option<&str>,
        broadcast_ip: Option<&str>,
    ) -> Result<(Vec<String>, usize)> {
        let now = now_ms();
        let conn = self.conn.lock().unwrap();
        let mac_json: Option<String> = conn
            .query_row(
                "SELECT mac_addrs_json FROM devices WHERE id = ?1 AND user_id = ?2",
                params![target_device_id, user_id],
                |r| r.get(0),
            )
            .optional()?;
        let Some(mac_json) = mac_json else {
            bail!("device not found");
        };
        let macs: Vec<String> = if let Some(m) = explicit_mac.map(str::trim).filter(|s| !s.is_empty())
        {
            vec![m.to_owned()]
        } else {
            serde_json::from_str(&mac_json).unwrap_or_default()
        };
        if macs.is_empty() {
            bail!("target device has no recorded MAC address");
        }
        let bcast = broadcast_ip
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("255.255.255.255");

        let mut job_ids = Vec::with_capacity(macs.len());
        for mac in &macs {
            let id = format!("wol_{}", random_hex(8));
            conn.execute(
                "INSERT INTO wol_jobs (id, user_id, target_device_id, target_mac, broadcast_ip, created_at)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
                params![id, user_id, target_device_id, mac, bcast, now],
            )?;
            job_ids.push(id);
        }

        let online_cutoff = now - ONLINE_WINDOW_MS;
        let helpers: i64 = conn.query_row(
            "SELECT COUNT(*) FROM devices
             WHERE user_id = ?1 AND id != ?2 AND last_seen_ms >= ?3",
            params![user_id, target_device_id, online_cutoff],
            |r| r.get(0),
        )?;
        Ok((job_ids, helpers.max(0) as usize))
    }

    pub fn ack_wol(&self, user_id: i64, job_id: &str) -> Result<bool> {
        let conn = self.conn.lock().unwrap();
        let n = conn.execute(
            "UPDATE wol_jobs SET acked_at = ?1 WHERE id = ?2 AND user_id = ?3 AND acked_at IS NULL",
            params![now_ms(), job_id, user_id],
        )?;
        Ok(n > 0)
    }

    pub fn create_guest_code(
        &self,
        user_id: i64,
        relay_server: &str,
        control_code: &str,
        host_key: Option<&str>,
        pairing_code: Option<&str>,
        label: Option<&str>,
        ttl_secs: i64,
    ) -> Result<GuestCodeRecord> {
        let now = now_secs();
        let ttl = ttl_secs.clamp(60, 3600);
        let expires_at = now + ttl;
        let code = random_hex(4).to_ascii_uppercase(); // 8-char human-readable hex code
        let conn = self.conn.lock().unwrap();
        conn.execute(
            "INSERT INTO guest_codes (
                code, user_id, relay_server, control_code, host_key, pairing_code, label, created_at, expires_at
             ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
            params![
                code,
                user_id,
                relay_server.trim(),
                control_code.trim(),
                host_key.map(str::trim),
                pairing_code.map(str::trim),
                label.map(str::trim),
                now,
                expires_at,
            ],
        )?;
        Ok(GuestCodeRecord {
            code,
            relay_server: relay_server.trim().to_owned(),
            control_code: control_code.trim().to_owned(),
            host_key: host_key.map(|s| s.trim().to_owned()),
            pairing_code: pairing_code.map(|s| s.trim().to_owned()),
            label: label.map(|s| s.trim().to_owned()),
            expires_at,
        })
    }

    /// Atomically redeem a one-time guest assist code. Returns `None` if invalid, expired, or already used.
    pub fn redeem_guest_code(&self, code: &str) -> Result<Option<GuestCodeRecord>> {
        let normalized = code.trim().to_ascii_uppercase();
        let now = now_secs();
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction()?;
        let rec: Option<GuestCodeRecord> = tx
            .query_row(
                "SELECT code, relay_server, control_code, host_key, pairing_code, label, expires_at
                 FROM guest_codes
                 WHERE code = ?1 AND redeemed_at IS NULL AND expires_at >= ?2",
                params![normalized, now],
                |r| {
                    Ok(GuestCodeRecord {
                        code: r.get(0)?,
                        relay_server: r.get(1)?,
                        control_code: r.get(2)?,
                        host_key: r.get(3)?,
                        pairing_code: r.get(4)?,
                        label: r.get(5)?,
                        expires_at: r.get(6)?,
                    })
                },
            )
            .optional()?;
        if rec.is_some() {
            tx.execute(
                "UPDATE guest_codes SET redeemed_at = ?1 WHERE code = ?2",
                params![now, normalized],
            )?;
        }
        tx.commit()?;
        Ok(rec)
    }

    // ──────────────── Dynamic Relay Config & Admin / Audit ────────────────

    pub fn seed_default_relay(&self, server: &str, fingerprint: &str) -> Result<()> {
        let srv = server.trim();
        if srv.is_empty() {
            return Ok(());
        }
        let conn = self.conn.lock().unwrap();
        let count: i64 = conn.query_row("SELECT COUNT(*) FROM relays", [], |r| r.get(0))?;
        if count == 0 {
            conn.execute(
                "INSERT INTO relays (name, server, fingerprint, is_primary, updated_at)
                 VALUES (?1, ?2, ?3, 1, ?4)",
                params!["主中继 (默认)", srv, fingerprint.trim(), now_ms()],
            )?;
        }
        Ok(())
    }

    pub fn list_relays(&self) -> Result<Vec<RelayRecord>> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT id, name, server, fingerprint, is_primary, updated_at
             FROM relays
             ORDER BY is_primary DESC, id ASC",
        )?;
        let rows = stmt
            .query_map([], |r| {
                Ok(RelayRecord {
                    id: r.get(0)?,
                    name: r.get(1)?,
                    server: r.get(2)?,
                    fingerprint: r.get(3)?,
                    is_primary: r.get::<_, i64>(4)? != 0,
                    updated_at: r.get(5)?,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows)
    }

    pub fn upsert_relay(
        &self,
        name: &str,
        server: &str,
        fingerprint: &str,
        is_primary: bool,
    ) -> Result<RelayRecord> {
        let srv = server.trim();
        if srv.is_empty() || srv.len() > 256 || !srv.contains(':') {
            bail!("relay server must be host:port");
        }
        let fp = fingerprint
            .trim()
            .chars()
            .filter(|c| !c.is_whitespace() && *c != ':')
            .collect::<String>()
            .to_ascii_lowercase();
        if !fp.is_empty() && (fp.len() != 64 || !fp.bytes().all(|b| b.is_ascii_hexdigit())) {
            bail!("fingerprint must be empty or 64 hex characters");
        }
        let now = now_ms();
        let mut conn = self.conn.lock().unwrap();
        let tx = conn.transaction()?;
        if is_primary {
            tx.execute("UPDATE relays SET is_primary = 0", [])?;
        }
        tx.execute(
            "INSERT INTO relays (name, server, fingerprint, is_primary, updated_at)
             VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(server) DO UPDATE SET
                name = excluded.name,
                fingerprint = excluded.fingerprint,
                is_primary = excluded.is_primary,
                updated_at = excluded.updated_at",
            params![name.trim(), srv, fp, i64::from(is_primary), now],
        )?;
        let rec = tx.query_row(
            "SELECT id, name, server, fingerprint, is_primary, updated_at FROM relays WHERE server = ?1",
            params![srv],
            |r| {
                Ok(RelayRecord {
                    id: r.get(0)?,
                    name: r.get(1)?,
                    server: r.get(2)?,
                    fingerprint: r.get(3)?,
                    is_primary: r.get::<_, i64>(4)? != 0,
                    updated_at: r.get(5)?,
                })
            },
        )?;
        tx.commit()?;
        Ok(rec)
    }

    pub fn delete_relay(&self, id: i64) -> Result<bool> {
        let conn = self.conn.lock().unwrap();
        let n = conn.execute("DELETE FROM relays WHERE id = ?1", params![id])?;
        Ok(n > 0)
    }

    pub fn record_audit(
        &self,
        user_id: Option<i64>,
        username: &str,
        action: &str,
        target: &str,
        detail: &str,
    ) {
        let conn = self.conn.lock().unwrap();
        let _ = conn.execute(
            "INSERT INTO audit_logs (user_id, username, action, target, detail, created_at)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            params![user_id, username, action, target, detail, now_ms()],
        );
    }

    pub fn list_audit(&self, limit: i64) -> Result<Vec<AuditRecord>> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT id, user_id, username, action, target, detail, created_at
             FROM audit_logs
             ORDER BY id DESC
             LIMIT ?1",
        )?;
        let rows = stmt
            .query_map(params![limit.clamp(1, 500)], |r| {
                Ok(AuditRecord {
                    id: r.get(0)?,
                    user_id: r.get(1)?,
                    username: r.get(2)?,
                    action: r.get(3)?,
                    target: r.get(4)?,
                    detail: r.get(5)?,
                    created_at: r.get(6)?,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows)
    }

    pub fn list_all_users(&self) -> Result<Vec<AdminUserInfo>> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT u.id, u.username, u.created_at,
                    (SELECT COUNT(*) FROM devices d WHERE d.user_id = u.id)
             FROM users u
             ORDER BY u.id ASC",
        )?;
        let rows = stmt
            .query_map([], |r| {
                Ok(AdminUserInfo {
                    id: r.get(0)?,
                    username: r.get(1)?,
                    created_at: r.get(2)?,
                    device_count: r.get(3)?,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows)
    }

    pub fn list_all_devices(&self) -> Result<Vec<DeviceRecord>> {
        let now = now_ms();
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT id, host_key, relay_server, control_code, name, alias, group_name,
                    os, platform, mac_addrs_json, lan_addrs_json, config_json,
                    locked, last_seen_ms, updated_at
             FROM devices
             ORDER BY last_seen_ms DESC",
        )?;
        let rows = stmt
            .query_map([], |r| {
                let mac_json: String = r.get(9)?;
                let lan_json: String = r.get(10)?;
                let cfg_json: Option<String> = r.get(11)?;
                let last_seen_ms: i64 = r.get(13)?;
                Ok(DeviceRecord {
                    id: r.get(0)?,
                    host_key: r.get(1)?,
                    relay_server: r.get(2)?,
                    control_code: r.get(3)?,
                    name: r.get(4)?,
                    alias: r.get(5)?,
                    group_name: r.get(6)?,
                    os: r.get(7)?,
                    platform: r.get(8)?,
                    mac_addrs: serde_json::from_str(&mac_json).unwrap_or_default(),
                    lan_addrs: serde_json::from_str(&lan_json).unwrap_or_default(),
                    config: cfg_json.and_then(|s| serde_json::from_str(&s).ok()),
                    locked: r.get::<_, i64>(12)? != 0,
                    online: now.saturating_sub(last_seen_ms) <= ONLINE_WINDOW_MS,
                    last_seen_ms,
                    updated_at: r.get(14)?,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows)
    }

    pub fn list_all_sessions(&self) -> Result<Vec<SessionInfo>> {
        let conn = self.conn.lock().unwrap();
        let mut stmt = conn.prepare(
            "SELECT s.jti, s.user_id, u.username, s.device_label, s.created_at, s.expires_at, s.revoked
             FROM sessions s
             JOIN users u ON u.id = s.user_id
             ORDER BY s.created_at DESC
             LIMIT 100",
        )?;
        let rows = stmt
            .query_map([], |r| {
                Ok(SessionInfo {
                    jti: r.get(0)?,
                    user_id: r.get(1)?,
                    username: r.get(2)?,
                    device_label: r.get(3)?,
                    created_at: r.get(4)?,
                    expires_at: r.get(5)?,
                    revoked: r.get::<_, i64>(6)? != 0,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        Ok(rows)
    }

    pub fn revoke_session_any(&self, jti: &str) -> Result<bool> {
        let conn = self.conn.lock().unwrap();
        let n = conn.execute(
            "UPDATE sessions SET revoked = 1 WHERE jti = ?1 AND revoked = 0",
            params![jti],
        )?;
        let _ = conn.execute(
            "DELETE FROM account_controllers WHERE session_jti = ?1",
            params![jti],
        );
        Ok(n > 0)
    }

    pub fn revoke_all_user_sessions(&self, user_id: i64) -> Result<usize> {
        let conn = self.conn.lock().unwrap();
        let n = conn.execute(
            "UPDATE sessions SET revoked = 1 WHERE user_id = ?1 AND revoked = 0",
            params![user_id],
        )?;
        let _ = conn.execute(
            "DELETE FROM account_controllers WHERE user_id = ?1",
            params![user_id],
        );
        let _ = conn.execute(
            "UPDATE devices SET controller_key = '' WHERE user_id = ?1",
            params![user_id],
        );
        Ok(n)
    }

    pub fn request_kick_any(&self, device_id: &str) -> Result<bool> {
        let conn = self.conn.lock().unwrap();
        let n = conn.execute(
            "UPDATE devices SET kick_requested_at = ?1 WHERE id = ?2",
            params![now_ms(), device_id],
        )?;
        Ok(n > 0)
    }
}

fn merge_json_objects(target: &mut Value, patch: Value) {
    match (target, patch) {
        (Value::Object(dst), Value::Object(src)) => {
            for (k, v) in src {
                if v.is_null() {
                    dst.remove(&k);
                } else if let Some(existing) = dst.get_mut(&k)
                    && existing.is_object()
                    && v.is_object()
                {
                    merge_json_objects(existing, v);
                } else {
                    dst.insert(k, v);
                }
            }
        }
        (dst, src) => *dst = src,
    }
}

fn normalize_hex_key(raw: &str, field: &str) -> Result<String> {
    let key = raw.trim().to_ascii_lowercase();
    if key.len() != 64 || !key.bytes().all(|b| b.is_ascii_hexdigit()) {
        bail!("{field} must be 64 hex characters");
    }
    Ok(key)
}

fn upsert_controller_key_locked(
    conn: &Connection,
    user_id: i64,
    controller_key: &str,
    session_jti: &str,
    device_label: &str,
    platform: &str,
    now: i64,
) -> Result<()> {
    conn.execute(
        "INSERT INTO account_controllers (user_id, controller_key, session_jti, device_label, platform, last_seen_ms)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6)
         ON CONFLICT(user_id, controller_key) DO UPDATE SET
             session_jti = CASE WHEN excluded.session_jti != '' THEN excluded.session_jti ELSE account_controllers.session_jti END,
             device_label = CASE WHEN excluded.device_label != '' THEN excluded.device_label ELSE account_controllers.device_label END,
             platform = CASE WHEN excluded.platform != '' THEN excluded.platform ELSE account_controllers.platform END,
             last_seen_ms = excluded.last_seen_ms",
        params![
            user_id,
            controller_key,
            session_jti.trim(),
            device_label.trim(),
            platform.trim(),
            now,
        ],
    )?;
    Ok(())
}

fn trusted_controller_keys_locked(conn: &Connection, user_id: i64) -> Result<Vec<String>> {
    let now_sec = now_secs();
    let mut stmt = conn.prepare(
        "SELECT DISTINCT ac.controller_key
         FROM account_controllers ac
         LEFT JOIN sessions s ON s.jti = ac.session_jti AND s.user_id = ac.user_id
         WHERE ac.user_id = ?1
           AND length(ac.controller_key) = 64
           AND (ac.session_jti = '' OR (s.jti IS NOT NULL AND s.revoked = 0 AND s.expires_at > ?2))
         ORDER BY ac.last_seen_ms DESC
         LIMIT 64",
    )?;
    let rows = stmt
        .query_map(params![user_id, now_sec], |r| r.get::<_, String>(0))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(rows)
}

#[cfg(test)]
mod same_account_tests {
    use super::*;

    #[test]
    fn trusted_controller_keys_sync_and_revoke() {
        let dir = std::env::temp_dir().join(format!("ah-acct-test-{}", random_hex(6)));
        let db = Db::open(&dir.join("acct.db")).unwrap();
        let user = db.create_user("13800138000", "hash").unwrap();
        let exp = now_secs() + 3600;
        db.create_session("jti_mac", user.id, "Mac", exp).unwrap();
        db.create_session("jti_ios", user.id, "iPhone", exp).unwrap();

        let ck_mac = "a".repeat(64);
        let ck_ios = "b".repeat(64);
        let hk_mac = "c".repeat(64);

        let keys = db
            .register_controller_key(user.id, "jti_ios", &ck_ios, "iPhone", "ios")
            .unwrap();
        assert_eq!(keys, vec![ck_ios.clone()]);

        let reply = db
            .heartbeat(
                user.id,
                "jti_mac",
                HeartbeatInput {
                    device_id: None,
                    host_key: hk_mac,
                    controller_key: Some(ck_mac.clone()),
                    relay_server: "127.0.0.1:443".into(),
                    control_code: "123456".into(),
                    name: "Mac mini".into(),
                    os: "macOS".into(),
                    platform: "mac".into(),
                    mac_addrs: vec![],
                    lan_addrs: vec![],
                    locked: false,
                    config: None,
                },
            )
            .unwrap();
        assert_eq!(reply.trusted_controller_keys.len(), 2);
        assert!(reply.trusted_controller_keys.contains(&ck_mac));
        assert!(reply.trusted_controller_keys.contains(&ck_ios));

        // Revoking iOS session immediately removes iOS key from trusted list.
        db.revoke_session("jti_ios", user.id).unwrap();
        let after_logout = db.list_trusted_controller_keys(user.id).unwrap();
        assert_eq!(after_logout, vec![ck_mac.clone()]);

        // Deleting the Mac device removes its controller key too.
        assert!(db.delete_device(user.id, &reply.device_id).unwrap());
        let after_delete = db.list_trusted_controller_keys(user.id).unwrap();
        assert!(after_delete.is_empty());

        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn user_preferences_and_device_config_merge_cleanly() {
        let dir = std::env::temp_dir().join(format!("ah-prefs-test-{}", random_hex(6)));
        let db = Db::open(&dir.join("acct.db")).unwrap();
        let user = db.create_user("13800138001", "hash").unwrap();

        let empty = db.get_user_preferences(user.id).unwrap();
        assert_eq!(empty.preferences, serde_json::json!({}));

        let first = db
            .merge_user_preferences(
                user.id,
                serde_json::json!({
                    "desktop": { "enhance": "medium", "route": "preferDirect" },
                    "shared": { "preset": "native" }
                }),
            )
            .unwrap();
        assert_eq!(first.preferences["desktop"]["enhance"], "medium");

        // Mobile patch must not clobber desktop preferences.
        let second = db
            .merge_user_preferences(
                user.id,
                serde_json::json!({
                    "mobile": { "touchMode": "touch", "followPhoneOrientation": true },
                    "desktop": { "toolbarEdge": "bottom" }
                }),
            )
            .unwrap();
        assert_eq!(second.preferences["desktop"]["enhance"], "medium");
        assert_eq!(second.preferences["desktop"]["toolbarEdge"], "bottom");
        assert_eq!(second.preferences["mobile"]["touchMode"], "touch");
        assert_eq!(second.preferences["shared"]["preset"], "native");

        // Device config merges desktop & mobile slots without overwriting each other.
        let reply = db
            .heartbeat(
                user.id,
                "",
                HeartbeatInput {
                    device_id: None,
                    host_key: "d".repeat(64),
                    controller_key: None,
                    relay_server: "127.0.0.1:443".into(),
                    control_code: "654321".into(),
                    name: "Studio Mac".into(),
                    os: "macOS".into(),
                    platform: "mac".into(),
                    mac_addrs: vec![],
                    lan_addrs: vec![],
                    locked: false,
                    config: None,
                },
            )
            .unwrap();
        assert!(
            db.patch_device(
                user.id,
                &reply.device_id,
                DevicePatch {
                    alias: None,
                    group_name: None,
                    config: Some(serde_json::json!({ "desktop": { "quality": { "fps": 120 } } })),
                    mac_addrs: None,
                },
            )
            .unwrap()
        );
        assert!(
            db.patch_device(
                user.id,
                &reply.device_id,
                DevicePatch {
                    alias: None,
                    group_name: None,
                    config: Some(serde_json::json!({ "mobile": { "virtualDisplay": { "follow": true } } })),
                    mac_addrs: None,
                },
            )
            .unwrap()
        );
        let devices = db.list_devices(user.id).unwrap();
        let cfg = devices[0].config.as_ref().unwrap();
        assert_eq!(cfg["desktop"]["quality"]["fps"], 120);
        assert_eq!(cfg["mobile"]["virtualDisplay"]["follow"], true);

        let _ = std::fs::remove_dir_all(dir);
    }
}
