//! Password hashing (PBKDF2-HMAC-SHA256) and HS256 JWT tokens.
//!
//! Zero external crypto crates beyond `sha2`, `hmac`, `base64`, and `rand`.

use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result, anyhow, bail};
use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use hmac::{Hmac, Mac};
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::Sha256;

type HmacSha256 = Hmac<Sha256>;

const PBKDF2_ITERS: u32 = 100_000;
const SALT_LEN: usize = 16;
const DK_LEN: usize = 32;
pub const TOKEN_TTL_SECS: i64 = 30 * 24 * 3600; // 30 days

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Claims {
    pub sub: i64,
    pub usr: String,
    pub jti: String,
    pub iat: i64,
    pub exp: i64,
}

pub fn now_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

pub fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

pub fn random_hex(bytes: usize) -> String {
    let mut buf = vec![0u8; bytes];
    rand::rng().fill_bytes(&mut buf);
    buf.iter().map(|b| format!("{b:02x}")).collect()
}

/// Constant-time byte slice equality.
pub fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

fn pbkdf2_hmac_sha256(password: &[u8], salt: &[u8], iterations: u32) -> [u8; DK_LEN] {
    // Single 32-byte block (block index = 1) is sufficient for SHA-256 (32-byte digest).
    let mut mac = HmacSha256::new_from_slice(password).expect("HMAC accepts any key size");
    mac.update(salt);
    mac.update(&1u32.to_be_bytes());
    let mut u: [u8; DK_LEN] = mac.finalize().into_bytes().into();
    let mut out = u;
    for _ in 1..iterations {
        let mut step = HmacSha256::new_from_slice(password).expect("HMAC accepts any key size");
        step.update(&u);
        u = step.finalize().into_bytes().into();
        for (o, b) in out.iter_mut().zip(u.iter()) {
            *o ^= *b;
        }
    }
    out
}

/// Hash password in PHC-like format: `pbkdf2-sha256$<iters>$<salt_b64>$<hash_b64>`.
pub fn hash_password(password: &str) -> String {
    let mut salt = [0u8; SALT_LEN];
    rand::rng().fill_bytes(&mut salt);
    let dk = pbkdf2_hmac_sha256(password.as_bytes(), &salt, PBKDF2_ITERS);
    format!(
        "pbkdf2-sha256${PBKDF2_ITERS}${}${}",
        URL_SAFE_NO_PAD.encode(salt),
        URL_SAFE_NO_PAD.encode(dk),
    )
}

pub fn verify_password(password: &str, encoded: &str) -> bool {
    let mut parts = encoded.split('$');
    let Some("pbkdf2-sha256") = parts.next() else {
        return false;
    };
    let Some(iters) = parts.next().and_then(|s| s.parse::<u32>().ok()) else {
        return false;
    };
    if !(10_000..=1_000_000).contains(&iters) {
        return false;
    }
    let Some(salt) = parts.next().and_then(|s| URL_SAFE_NO_PAD.decode(s).ok()) else {
        return false;
    };
    let Some(expected) = parts.next().and_then(|s| URL_SAFE_NO_PAD.decode(s).ok()) else {
        return false;
    };
    if parts.next().is_some() || expected.len() != DK_LEN {
        return false;
    }
    let actual = pbkdf2_hmac_sha256(password.as_bytes(), &salt, iters);
    ct_eq(&actual, &expected)
}

/// Load JWT secret from env or persist a randomly generated 32-byte secret beside the DB.
pub fn load_or_create_secret(db_path: &Path, env_secret: Option<&str>) -> Result<Vec<u8>> {
    if let Some(secret) = env_secret.map(str::trim).filter(|s| !s.is_empty()) {
        if secret.len() < 16 {
            bail!("ACCOUNT_JWT_SECRET must be at least 16 characters");
        }
        return Ok(secret.as_bytes().to_vec());
    }
    let secret_path = db_path
        .parent()
        .unwrap_or_else(|| Path::new("."))
        .join("jwt.secret");
    if let Ok(existing) = std::fs::read_to_string(&secret_path) {
        let trimmed = existing.trim();
        if trimmed.len() >= 32 {
            return Ok(trimmed.as_bytes().to_vec());
        }
    }
    let generated = random_hex(32);
    if let Some(parent) = secret_path.parent() {
        std::fs::create_dir_all(parent).with_context(|| format!("create {}", parent.display()))?;
    }
    std::fs::write(&secret_path, &generated)
        .with_context(|| format!("write {}", secret_path.display()))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&secret_path, std::fs::Permissions::from_mode(0o600));
    }
    Ok(generated.into_bytes())
}

pub fn sign_jwt(claims: &Claims, secret: &[u8]) -> Result<String> {
    let header = URL_SAFE_NO_PAD.encode(br#"{"alg":"HS256","typ":"JWT"}"#);
    let payload = URL_SAFE_NO_PAD.encode(serde_json::to_vec(claims)?);
    let signing_input = format!("{header}.{payload}");
    let mut mac = HmacSha256::new_from_slice(secret).map_err(|_| anyhow!("invalid jwt secret"))?;
    mac.update(signing_input.as_bytes());
    let sig = URL_SAFE_NO_PAD.encode(mac.finalize().into_bytes());
    Ok(format!("{signing_input}.{sig}"))
}

pub fn verify_jwt(token: &str, secret: &[u8]) -> Result<Claims> {
    let mut parts = token.split('.');
    let header = parts.next().ok_or_else(|| anyhow!("malformed token"))?;
    let payload = parts.next().ok_or_else(|| anyhow!("malformed token"))?;
    let sig_b64 = parts.next().ok_or_else(|| anyhow!("malformed token"))?;
    if parts.next().is_some() {
        bail!("malformed token");
    }
    let sig = URL_SAFE_NO_PAD
        .decode(sig_b64)
        .map_err(|_| anyhow!("invalid signature encoding"))?;
    let signing_input = format!("{header}.{payload}");
    let mut mac = HmacSha256::new_from_slice(secret).map_err(|_| anyhow!("invalid jwt secret"))?;
    mac.update(signing_input.as_bytes());
    let expected = mac.finalize().into_bytes();
    if !ct_eq(&sig, &expected) {
        bail!("invalid token signature");
    }
    let payload_bytes = URL_SAFE_NO_PAD
        .decode(payload)
        .map_err(|_| anyhow!("invalid payload encoding"))?;
    let claims: Claims = serde_json::from_slice(&payload_bytes)?;
    if claims.exp < now_secs() {
        bail!("token expired");
    }
    Ok(claims)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn password_hash_roundtrip() {
        let encoded = hash_password("correct-horse-battery");
        assert!(verify_password("correct-horse-battery", &encoded));
        assert!(!verify_password("wrong-password", &encoded));
    }

    #[test]
    fn jwt_sign_and_verify() {
        let secret = b"super-secret-test-key-0123456789";
        let now = now_secs();
        let claims = Claims {
            sub: 42,
            usr: "leo".into(),
            jti: random_hex(16),
            iat: now,
            exp: now + 3600,
        };
        let token = sign_jwt(&claims, secret).unwrap();
        assert_eq!(verify_jwt(&token, secret).unwrap(), claims);
        assert!(verify_jwt(&token, b"wrong-secret-0123456789").is_err());
    }
}
