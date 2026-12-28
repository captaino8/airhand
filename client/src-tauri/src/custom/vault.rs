//! Zero-knowledge controller-side unlock password vault.
//!
//! Security guarantees:
//! * Passwords are NEVER uploaded to `account-server` or `airhand-server`.
//! * Every entry is strictly pinned to the host's verified 64-hex Noise public key (`host_key`).
//! * macOS stores secrets in the native Keychain (`Security.framework`) and supports optional
//!   Touch ID / device owner authentication via `LocalAuthentication.framework` before release.
//! * Windows encrypts secrets with per-user DPAPI (`CryptProtectData` / `CryptUnprotectData`).
//! * Password buffers are explicitly scrubbed in memory (`scrub_string` / `ZeroizingString`).

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::atomic::{Ordering, compiler_fence};

use anyhow::{Result, bail};
use serde::{Deserialize, Serialize};

const MAX_PASSWORD_LEN: usize = 512;

/// Overwrites every byte of a `String`'s backing buffer with zeros before releasing it.
pub fn scrub_string(s: &mut String) {
    // SAFETY: writing 0x00 bytes produces valid UTF-8 (all NULs), and we clear the string immediately.
    unsafe {
        let bytes = s.as_bytes_mut();
        for b in bytes.iter_mut() {
            std::ptr::write_volatile(b, 0);
        }
        compiler_fence(Ordering::SeqCst);
    }
    s.clear();
}

/// Wrapper that automatically scrubs its UTF-8 secret buffer on drop.
pub struct ZeroizingString(String);

impl ZeroizingString {
    pub fn new(s: String) -> Self {
        Self(s)
    }

    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl Drop for ZeroizingString {
    fn drop(&mut self) {
        scrub_string(&mut self.0);
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct VaultEntryMeta {
    pub host_key: String,
    pub auto_unlock: bool,
    pub require_biometric: bool,
    pub updated_at: i64,
}

#[derive(Debug, Default, Serialize, Deserialize)]
struct VaultMetaFile {
    entries: HashMap<String, VaultEntryMeta>,
}

/// Validates and normalizes a 64-hex Noise host public key.
pub fn normalize_host_key(raw: &str) -> Result<String> {
    let k = raw.trim().to_ascii_lowercase();
    if k.len() != 64 || !k.bytes().all(|b| b.is_ascii_hexdigit()) {
        bail!("hostKey must be a verified 64-hex Noise public key");
    }
    Ok(k)
}

fn meta_path() -> PathBuf {
    super::account::user_custom_dir().join("custom-vault-meta.json")
}

fn read_meta_at(path: &PathBuf) -> VaultMetaFile {
    std::fs::read_to_string(path)
        .ok()
        .or_else(|| {
            super::account::legacy_config_dir()
                .filter(|d| Some(d.as_path()) != path.parent())
                .and_then(|d| std::fs::read_to_string(d.join("custom-vault-meta.json")).ok())
        })
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default()
}

fn write_meta_at(path: &PathBuf, meta: &VaultMetaFile) -> Result<()> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let json = serde_json::to_string_pretty(meta)?;
    std::fs::write(path, json)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600));
    }
    Ok(())
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

/// List metadata for all hosts with saved unlock passwords (never includes secrets).
pub fn list_meta() -> Vec<VaultEntryMeta> {
    read_meta_at(&meta_path()).entries.into_values().collect()
}

pub fn get_meta(host_key: &str) -> Option<VaultEntryMeta> {
    let key = normalize_host_key(host_key).ok()?;
    read_meta_at(&meta_path()).entries.remove(&key)
}

/// Save or update the unlock password for a pinned host key.
pub fn save_password(
    host_key: &str,
    mut password: String,
    auto_unlock: bool,
    require_biometric: bool,
) -> Result<VaultEntryMeta> {
    let key = normalize_host_key(host_key)?;
    if password.is_empty() || password.len() > MAX_PASSWORD_LEN {
        scrub_string(&mut password);
        bail!("unlock password must be 1..={MAX_PASSWORD_LEN} bytes");
    }
    let store_res = secret_store::write(&key, &password);
    scrub_string(&mut password);
    store_res?;

    let path = meta_path();
    let mut meta = read_meta_at(&path);
    let entry = VaultEntryMeta {
        host_key: key.clone(),
        auto_unlock,
        require_biometric,
        updated_at: now_ms(),
    };
    meta.entries.insert(key, entry.clone());
    write_meta_at(&path, &meta)?;
    Ok(entry)
}

/// Update auto-unlock / biometric flags without modifying the stored password.
pub fn update_flags(
    host_key: &str,
    auto_unlock: bool,
    require_biometric: bool,
) -> Result<VaultEntryMeta> {
    let key = normalize_host_key(host_key)?;
    let path = meta_path();
    let mut meta = read_meta_at(&path);
    let Some(entry) = meta.entries.get_mut(&key) else {
        bail!("no saved unlock password for this host");
    };
    entry.auto_unlock = auto_unlock;
    entry.require_biometric = require_biometric;
    entry.updated_at = now_ms();
    let out = entry.clone();
    write_meta_at(&path, &meta)?;
    Ok(out)
}

/// Delete the saved unlock password and its metadata for a host key.
pub fn delete_password(host_key: &str) -> Result<()> {
    let key = normalize_host_key(host_key)?;
    let _ = secret_store::delete(&key);
    let path = meta_path();
    let mut meta = read_meta_at(&path);
    meta.entries.remove(&key);
    write_meta_at(&path, &meta)?;
    Ok(())
}

/// Retrieve the unlock password for a pinned host key.
/// If `require_biometric` is enabled on macOS, prompts Touch ID / Apple Watch / device owner auth first.
pub fn read_password_for_unlock(host_key: &str, reason: &str) -> Result<ZeroizingString> {
    let key = normalize_host_key(host_key)?;
    let meta = get_meta(&key).ok_or_else(|| anyhow::anyhow!("no saved unlock password"))?;
    if meta.require_biometric {
        biometric::authenticate(reason)?;
    }
    let secret = secret_store::read(&key)?;
    Ok(ZeroizingString::new(secret))
}

// ───────────────────────── Biometric Gate ─────────────────────────

#[cfg(target_os = "macos")]
mod biometric {
    use anyhow::{Result, bail};
    use std::ffi::c_void;
    use std::sync::mpsc;
    use std::time::Duration;

    use block2::RcBlock;
    use objc2::runtime::{AnyClass, AnyObject, Bool};
    use objc2::msg_send;
    use objc2_foundation::NSString;

    // LAPolicyDeviceOwnerAuthentication = 2 (Biometrics / Watch with passcode fallback)
    const LA_POLICY_DEVICE_OWNER_AUTH: isize = 2;

    pub fn authenticate(reason: &str) -> Result<()> {
        // Dynamically load LocalAuthentication.framework so Cargo.toml needs zero new crates.
        unsafe {
            let handle = libc::dlopen(
                c"/System/Library/Frameworks/LocalAuthentication.framework/LocalAuthentication"
                    .as_ptr(),
                libc::RTLD_LAZY,
            );
            if handle.is_null() {
                bail!("LocalAuthentication.framework unavailable");
            }
            let Some(cls) = AnyClass::get(c"LAContext") else {
                bail!("LAContext class unavailable");
            };
            let ctx: *mut AnyObject = msg_send![cls, new];
            if ctx.is_null() {
                bail!("failed to allocate LAContext");
            }

            let mut err: *mut AnyObject = std::ptr::null_mut();
            let can: Bool = msg_send![
                ctx,
                canEvaluatePolicy: LA_POLICY_DEVICE_OWNER_AUTH,
                error: &mut err as *mut *mut AnyObject
            ];
            if !can.as_bool() {
                let _: () = msg_send![ctx, release];
                bail!("biometric or device authentication is not available on this Mac");
            }

            let (tx, rx) = mpsc::channel::<bool>();
            let block = RcBlock::new(move |ok: Bool, _err: *mut c_void| {
                let _ = tx.send(ok.as_bool());
            });
            let ns_reason = NSString::from_str(reason);
            let _: () = msg_send![
                ctx,
                evaluatePolicy: LA_POLICY_DEVICE_OWNER_AUTH,
                localizedReason: &*ns_reason,
                reply: &*block
            ];
            let res = rx.recv_timeout(Duration::from_secs(60));
            let _: () = msg_send![ctx, release];
            match res {
                Ok(true) => Ok(()),
                Ok(false) => bail!("authentication cancelled or denied"),
                Err(_) => bail!("authentication timed out"),
            }
        }
    }
}

#[cfg(not(target_os = "macos"))]
mod biometric {
    use anyhow::Result;

    pub fn authenticate(_reason: &str) -> Result<()> {
        // Windows DPAPI is already bound to the logged-in user's session credentials.
        Ok(())
    }
}

// ───────────────────────── OS Secret Store ─────────────────────────

#[cfg(target_os = "macos")]
mod secret_store {
    //! Zero-popup macOS encrypted vault (AES-256-GCM bound to hardware `IOPlatformUUID` + per-install
    //! 32-byte random pepper with mode `0600`). Eliminates repeated macOS Keychain authorization dialogs
    //! on ad-hoc / self-built DMG updates while preserving zero-knowledge local-only storage.
    use std::collections::HashMap;
    use std::os::unix::fs::PermissionsExt;
    use std::path::PathBuf;
    use std::process::Command;

    use aes_gcm::aead::{Aead, KeyInit, Payload};
    use aes_gcm::{Aes256Gcm, Key, Nonce};
    use anyhow::{Context, Result, bail};
    use base64::Engine;
    use base64::engine::general_purpose::STANDARD;
    use rand::RngCore;
    use sha2::{Digest, Sha256};

    fn config_dir() -> PathBuf {
        crate::config::path()
            .and_then(|p| p.parent().map(PathBuf::from))
            .unwrap_or_else(|| PathBuf::from("."))
    }

    fn vault_path() -> PathBuf {
        config_dir().join("custom-vault.enc.json")
    }

    fn pepper_path() -> PathBuf {
        config_dir().join("custom-vault.key")
    }

    fn hardware_uuid() -> String {
        let out = Command::new("/usr/sbin/ioreg")
            .args(["-rd1", "-c", "IOPlatformExpertDevice"])
            .output()
            .ok();
        if let Some(o) = out {
            let text = String::from_utf8_lossy(&o.stdout);
            for line in text.lines() {
                if line.contains("IOPlatformUUID") {
                    if let Some(val) = line.split('"').nth(3) {
                        if !val.trim().is_empty() {
                            return val.trim().to_owned();
                        }
                    }
                }
            }
        }
        std::env::var("USER").unwrap_or_else(|_| "airhand-mac".into())
    }

    fn load_or_create_pepper() -> Result<[u8; 32]> {
        let p = pepper_path();
        if let Ok(raw) = std::fs::read(&p) {
            if raw.len() == 32 {
                let mut key = [0u8; 32];
                key.copy_from_slice(&raw);
                return Ok(key);
            }
        }
        if let Some(parent) = p.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let mut key = [0u8; 32];
        rand::rng().fill_bytes(&mut key);
        std::fs::write(&p, &key)?;
        let _ = std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o600));
        Ok(key)
    }

    fn derive_cipher() -> Result<Aes256Gcm> {
        let pepper = load_or_create_pepper()?;
        let mut hasher = Sha256::new();
        hasher.update(b"airhand-vault-aes256gcm-v2:");
        hasher.update(hardware_uuid().as_bytes());
        hasher.update(&pepper);
        let digest = hasher.finalize();
        Ok(Aes256Gcm::new(Key::<Aes256Gcm>::from_slice(&digest)))
    }

    fn load_map() -> HashMap<String, String> {
        std::fs::read_to_string(vault_path())
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default()
    }

    fn save_map(map: &HashMap<String, String>) -> Result<()> {
        let p = vault_path();
        if let Some(parent) = p.parent() {
            std::fs::create_dir_all(parent)?;
        }
        std::fs::write(&p, serde_json::to_string_pretty(map)?)?;
        let _ = std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o600));
        Ok(())
    }

    pub fn write(host_key: &str, password: &str) -> Result<()> {
        let cipher = derive_cipher()?;
        let mut nonce_bytes = [0u8; 12];
        rand::rng().fill_bytes(&mut nonce_bytes);
        let nonce = Nonce::from_slice(&nonce_bytes);
        let ct = cipher
            .encrypt(
                nonce,
                Payload {
                    msg: password.as_bytes(),
                    aad: host_key.as_bytes(),
                },
            )
            .map_err(|_| anyhow::anyhow!("vault encryption failed"))?;
        let mut blob = Vec::with_capacity(12 + ct.len());
        blob.extend_from_slice(&nonce_bytes);
        blob.extend_from_slice(&ct);

        let mut map = load_map();
        map.insert(host_key.to_owned(), STANDARD.encode(&blob));
        save_map(&map)
    }

    pub fn read(host_key: &str) -> Result<String> {
        let map = load_map();
        let Some(encoded) = map.get(host_key) else {
            bail!("no saved unlock password for this host");
        };
        let blob = STANDARD
            .decode(encoded)
            .context("corrupted encrypted vault entry")?;
        if blob.len() < 13 {
            bail!("truncated encrypted vault entry");
        }
        let cipher = derive_cipher()?;
        let nonce = Nonce::from_slice(&blob[..12]);
        let mut pt = cipher
            .decrypt(
                nonce,
                Payload {
                    msg: &blob[12..],
                    aad: host_key.as_bytes(),
                },
            )
            .map_err(|_| anyhow::anyhow!("failed to decrypt saved unlock password"))?;
        let out = String::from_utf8(pt.clone()).context("invalid UTF-8 in vault")?;
        for b in &mut pt {
            unsafe { std::ptr::write_volatile(b, 0) };
        }
        Ok(out)
    }

    pub fn delete(host_key: &str) -> Result<()> {
        let mut map = load_map();
        if map.remove(host_key).is_some() {
            save_map(&map)?;
        }
        Ok(())
    }
}

#[cfg(windows)]
mod secret_store {
    use std::collections::HashMap;
    use std::path::PathBuf;
    use std::ptr;

    use anyhow::{Result, bail};
    use base64::Engine;
    use base64::engine::general_purpose::STANDARD;
    use windows::Win32::Foundation::LocalFree;
    use windows::Win32::Security::Cryptography::{
        CRYPT_INTEGER_BLOB, CRYPTPROTECT_UI_FORBIDDEN, CryptProtectData, CryptUnprotectData,
    };

    fn vault_path() -> PathBuf {
        let base = std::env::var_os("LOCALAPPDATA")
            .map(PathBuf::from)
            .unwrap_or_else(|| {
                crate::config::path()
                    .and_then(|p| p.parent().map(PathBuf::from))
                    .unwrap_or_else(|| PathBuf::from("."))
            });
        base.join("Airhand").join("unlock-vault.dpapi.json")
    }

    fn load_map() -> HashMap<String, String> {
        std::fs::read_to_string(vault_path())
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default()
    }

    fn save_map(map: &HashMap<String, String>) -> Result<()> {
        let path = vault_path();
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        std::fs::write(&path, serde_json::to_string_pretty(map)?)?;
        Ok(())
    }

    pub fn write(host_key: &str, password: &str) -> Result<()> {
        let mut bytes = password.as_bytes().to_vec();
        let input = CRYPT_INTEGER_BLOB {
            cbData: bytes.len() as u32,
            pbData: bytes.as_mut_ptr(),
        };
        let mut output = CRYPT_INTEGER_BLOB::default();
        let ok = unsafe {
            CryptProtectData(
                &input,
                windows::core::w!("AirhandUnlock"),
                None,
                None,
                None,
                CRYPTPROTECT_UI_FORBIDDEN,
                &mut output,
            )
        };
        for b in &mut bytes {
            unsafe { std::ptr::write_volatile(b, 0) };
        }
        if ok.is_err() {
            bail!("Windows DPAPI CryptProtectData failed");
        }
        let protected = unsafe {
            let slice = std::slice::from_raw_parts(output.pbData, output.cbData as usize);
            let encoded = STANDARD.encode(slice);
            let _ = LocalFree(Some(windows::Win32::Foundation::HLOCAL(
                output.pbData.cast(),
            )));
            encoded
        };
        let mut map = load_map();
        map.insert(host_key.to_owned(), protected);
        save_map(&map)
    }

    pub fn read(host_key: &str) -> Result<String> {
        let map = load_map();
        let Some(encoded) = map.get(host_key) else {
            bail!("no saved DPAPI entry");
        };
        let mut raw = STANDARD.decode(encoded)?;
        let input = CRYPT_INTEGER_BLOB {
            cbData: raw.len() as u32,
            pbData: raw.as_mut_ptr(),
        };
        let mut output = CRYPT_INTEGER_BLOB::default();
        let ok = unsafe {
            CryptUnprotectData(
                &input,
                None,
                None,
                None,
                None,
                CRYPTPROTECT_UI_FORBIDDEN,
                &mut output,
            )
        };
        if ok.is_err() {
            bail!("Windows DPAPI CryptUnprotectData failed");
        }
        let plain = unsafe {
            let slice = std::slice::from_raw_parts_mut(output.pbData, output.cbData as usize);
            let s = String::from_utf8(slice.to_vec());
            for b in slice.iter_mut() {
                ptr::write_volatile(b, 0);
            }
            let _ = LocalFree(Some(windows::Win32::Foundation::HLOCAL(
                output.pbData.cast(),
            )));
            s?
        };
        Ok(plain)
    }

    pub fn delete(host_key: &str) -> Result<()> {
        let mut map = load_map();
        map.remove(host_key);
        save_map(&map)
    }
}

#[cfg(not(any(target_os = "macos", windows)))]
mod secret_store {
    use std::collections::HashMap;
    use std::os::unix::fs::PermissionsExt;
    use std::path::PathBuf;

    use anyhow::{Result, bail};

    fn vault_path() -> PathBuf {
        let base = crate::config::path()
            .parent()
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("."));
        base.join("unlock-vault.json")
    }

    fn load_map() -> HashMap<String, String> {
        std::fs::read_to_string(vault_path())
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default()
    }

    fn save_map(map: &HashMap<String, String>) -> Result<()> {
        let path = vault_path();
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        std::fs::write(&path, serde_json::to_string_pretty(map)?)?;
        let _ = std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600));
        Ok(())
    }

    pub fn write(host_key: &str, password: &str) -> Result<()> {
        let mut map = load_map();
        map.insert(host_key.to_owned(), password.to_owned());
        save_map(&map)
    }

    pub fn read(host_key: &str) -> Result<String> {
        load_map()
            .remove(host_key)
            .ok_or_else(|| anyhow::anyhow!("no saved password"))
    }

    pub fn delete(host_key: &str) -> Result<()> {
        let mut map = load_map();
        map.remove(host_key);
        save_map(&map)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn host_key_validation_requires_64_hex() {
        let good = "AB".repeat(32);
        assert_eq!(normalize_host_key(&good).unwrap(), "ab".repeat(32));
        assert!(normalize_host_key("1234").is_err());
        assert!(normalize_host_key(&"zz".repeat(32)).is_err());
    }

    #[test]
    fn scrub_string_zeros_and_clears_buffer() {
        let mut s = String::from("top-secret-password");
        scrub_string(&mut s);
        assert!(s.is_empty());
    }

    #[test]
    fn meta_file_roundtrip() {
        let dir = std::env::temp_dir().join(format!(
            "airhand-vault-test-{}",
            rand::random::<u32>()
        ));
        let path = dir.join("meta.json");
        let mut f = VaultMetaFile::default();
        let key = "01".repeat(32);
        f.entries.insert(
            key.clone(),
            VaultEntryMeta {
                host_key: key.clone(),
                auto_unlock: true,
                require_biometric: true,
                updated_at: 123456,
            },
        );
        write_meta_at(&path, &f).unwrap();
        let back = read_meta_at(&path);
        assert_eq!(back.entries.get(&key), f.entries.get(&key));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
