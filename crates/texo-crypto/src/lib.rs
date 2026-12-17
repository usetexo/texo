//! Shared account key derivation, vault AEAD, recovery key codec, and replica
//! hashing/canonicalization. Single source of truth for Rust CLI, Mac, and Android.
use aes_gcm::{
    Aes256Gcm, KeyInit, Nonce,
    aead::{Aead, Payload},
};
use anyhow::{Context, Result, anyhow, bail, ensure};
use base64::{Engine as _, engine::general_purpose::STANDARD as B64};
use hkdf::Hkdf;
use hmac::{Hmac, Mac};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use zeroize::Zeroizing;

pub const ITERATIONS: u32 = 3;
pub const MEMORY_KIB: u32 = 65536;
pub const PARALLELISM: u32 = 4;
pub const ACCOUNT_SALT: &[u8] = b"coai-sync/v1";
pub const WRAP_AAD: &[u8] = b"coai-vault-key/v1";
pub const VAULT_SALT: &[u8] = b"coai-context/web-vault/v1";
pub const RELAY_CHANNEL_SALT: &[u8] = b"texo-relay/v1";
pub const RECOVERY_ALPHABET: &[u8; 32] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";

pub fn normalize_email(raw: &str) -> String {
    raw.trim().to_lowercase()
}

pub fn argon2id(
    password: &[u8],
    salt: &[u8],
    iterations: u32,
    memory_kib: u32,
    parallelism: u32,
    output_len: usize,
) -> Result<Zeroizing<Vec<u8>>> {
    ensure!(output_len > 0 && output_len <= 1024, "invalid argon2 output length");
    let params = argon2::Params::new(memory_kib, iterations, parallelism, Some(output_len))
        .map_err(|e| anyhow!("{e}"))?;
    let mut out = Zeroizing::new(vec![0u8; output_len]);
    argon2::Argon2::new(argon2::Algorithm::Argon2id, argon2::Version::V0x13, params)
        .hash_password_into(password, salt, out.as_mut())
        .map_err(|e| anyhow!("{e}"))?;
    Ok(out)
}

pub fn hkdf_sha256(ikm: &[u8], salt: &[u8], info: &[u8], length: usize) -> Result<Zeroizing<Vec<u8>>> {
    let mut out = Zeroizing::new(vec![0u8; length]);
    Hkdf::<Sha256>::new(Some(salt), ikm)
        .expand(info, out.as_mut())
        .map_err(|_| anyhow!("HKDF output length exceeded"))?;
    Ok(out)
}

pub fn hkdf_sha256_32(ikm: &[u8], salt: &[u8], info: &[u8]) -> Zeroizing<[u8; 32]> {
    let mut out = Zeroizing::new([0u8; 32]);
    Hkdf::<Sha256>::new(Some(salt), ikm)
        .expand(info, out.as_mut())
        .expect("32 bytes is within HKDF-SHA256 limit");
    out
}

pub fn derive_account(password: &[u8], email: &str) -> Result<(Zeroizing<[u8; 32]>, Zeroizing<[u8; 32]>)> {
    ensure!(!password.is_empty(), "Password cannot be empty");
    let normalized = normalize_email(email);
    ensure!(!normalized.is_empty() && normalized.contains('@'), "Invalid email format");
    let master = argon2id(
        password,
        normalized.as_bytes(),
        ITERATIONS,
        MEMORY_KIB,
        PARALLELISM,
        32,
    )?;
    Ok((
        hkdf_sha256_32(&master, ACCOUNT_SALT, b"auth"),
        hkdf_sha256_32(&master, ACCOUNT_SALT, b"wrap"),
    ))
}

pub fn derive_recovery(recovery: &[u8]) -> Result<(Zeroizing<[u8; 32]>, Zeroizing<[u8; 32]>)> {
    ensure!(recovery.len() == 32, "Recovery key must be 32 bytes");
    Ok((
        hkdf_sha256_32(recovery, ACCOUNT_SALT, b"recovery-auth"),
        hkdf_sha256_32(recovery, ACCOUNT_SALT, b"recovery-wrap"),
    ))
}

pub fn aes_gcm_seal(key: &[u8], plain: &[u8], aad: &[u8]) -> Result<Vec<u8>> {
    ensure!(key.len() == 32, "AES-256-GCM key must be 32 bytes");
    let nonce: [u8; 12] = rand::random();
    let cipher = Aes256Gcm::new_from_slice(key).map_err(|_| anyhow!("Invalid key length"))?;
    let encrypted = cipher
        .encrypt(Nonce::from_slice(&nonce), Payload { msg: plain, aad })
        .map_err(|_| anyhow!("Encryption failed"))?;
    let mut out = Vec::with_capacity(12 + encrypted.len());
    out.extend_from_slice(&nonce);
    out.extend_from_slice(&encrypted);
    Ok(out)
}

pub fn aes_gcm_open(key: &[u8], combined: &[u8], aad: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
    ensure!(key.len() == 32, "AES-256-GCM key must be 32 bytes");
    ensure!(combined.len() >= 28, "Ciphertext too short");
    let cipher = Aes256Gcm::new_from_slice(key).map_err(|_| anyhow!("Invalid key length"))?;
    cipher
        .decrypt(
            Nonce::from_slice(&combined[..12]),
            Payload {
                msg: &combined[12..],
                aad,
            },
        )
        .map(Zeroizing::new)
        .map_err(|_| anyhow!("Decryption failed"))
}

pub fn wrap_vault_key(vault_key: &[u8], kek: &[u8]) -> Result<Vec<u8>> {
    ensure!(vault_key.len() == 32, "Vault key must be 32 bytes");
    aes_gcm_seal(kek, vault_key, WRAP_AAD)
}

pub fn unwrap_vault_key(wrapped: &[u8], kek: &[u8]) -> Result<Zeroizing<[u8; 32]>> {
    let raw = aes_gcm_open(kek, wrapped, WRAP_AAD)?;
    ensure!(raw.len() == 32, "Invalid vault key length");
    let mut out = Zeroizing::new([0u8; 32]);
    out.copy_from_slice(&raw);
    Ok(out)
}

pub fn entry_key(vault_key: &[u8]) -> Result<Zeroizing<[u8; 32]>> {
    ensure!(vault_key.len() == 32, "Vault key must be 32 bytes");
    Ok(hkdf_sha256_32(vault_key, VAULT_SALT, b"entry"))
}

pub fn index_key(vault_key: &[u8]) -> Result<Zeroizing<[u8; 32]>> {
    ensure!(vault_key.len() == 32, "Vault key must be 32 bytes");
    Ok(hkdf_sha256_32(vault_key, VAULT_SALT, b"index"))
}

pub fn entry_id(index_key: &[u8], canonical: &str) -> Result<String> {
    let mut mac = <Hmac<Sha256> as Mac>::new_from_slice(index_key)
        .map_err(|_| anyhow!("Invalid HMAC key"))?;
    mac.update(canonical.as_bytes());
    Ok(B64.encode(mac.finalize().into_bytes()))
}

pub fn channel_key(vault_key: &[u8], name: &str) -> Zeroizing<[u8; 32]> {
    hkdf_sha256_32(vault_key, RELAY_CHANNEL_SALT, name.as_bytes())
}

pub fn random_key() -> [u8; 32] {
    rand::random()
}

pub fn recovery_format(bytes: &[u8]) -> String {
    let mut bits: u32 = 0;
    let mut acc: u32 = 0;
    let mut encoded = String::with_capacity((bytes.len() * 8 + 4) / 5);
    for &byte in bytes {
        acc = (acc << 8) | u32::from(byte);
        bits += 8;
        while bits >= 5 {
            bits -= 5;
            encoded.push(RECOVERY_ALPHABET[((acc >> bits) & 0x1F) as usize] as char);
        }
    }
    if bits > 0 {
        encoded.push(RECOVERY_ALPHABET[((acc << (5 - bits)) & 0x1F) as usize] as char);
    }
    let mut grouped = String::with_capacity(encoded.len() + encoded.len() / 4);
    for (i, ch) in encoded.chars().enumerate() {
        if i > 0 && i % 4 == 0 {
            grouped.push(' ');
        }
        grouped.push(ch);
    }
    grouped
}

pub fn recovery_parse(text: &str) -> Option<[u8; 32]> {
    let mut bits: u32 = 0;
    let mut acc: u32 = 0;
    let mut out = Vec::with_capacity(33);
    for ch in text.chars() {
        let upper = ch.to_ascii_uppercase();
        if matches!(upper, ' ' | '-' | '\n' | '\r' | '\t') {
            continue;
        }
        let normalized = match upper {
            'I' | 'L' => '1',
            'O' => '0',
            other => other,
        };
        if !normalized.is_ascii() {
            return None;
        }
        let value = RECOVERY_ALPHABET.iter().position(|&b| b == normalized as u8)?;
        acc = (acc << 5) | (value as u32);
        bits += 5;
        if bits >= 8 {
            bits -= 8;
            out.push(((acc >> bits) & 0xFF) as u8);
        }
    }
    if out.len() != 32 {
        return None;
    }
    let mut result = [0u8; 32];
    result.copy_from_slice(&out);
    Some(result)
}

pub fn sha256_hex(bytes: &[u8]) -> String {
    let digest = Sha256::digest(bytes);
    let mut out = String::with_capacity(64);
    for b in digest {
        use std::fmt::Write as _;
        let _ = write!(&mut out, "{b:02x}");
    }
    out
}

pub fn replica_event_id(key: &str, box_hash: &str, retired: bool) -> String {
    let tag = if retired { "retire" } else { "value" };
    sha256_hex(format!("texo-replica-event/v2\n{key}\n{tag}\n{box_hash}").as_bytes())
}

pub fn replica_frontier_digest(heads: &BTreeMap<String, Vec<String>>) -> String {
    let mut payload = String::new();
    for (key, ids) in heads {
        let mut sorted = ids.clone();
        sorted.sort();
        payload.push_str(key);
        payload.push(':');
        payload.push_str(&sorted.join(","));
        payload.push('\n');
    }
    sha256_hex(payload.as_bytes())
}

fn canonical_number(n: &serde_json::Number) -> String {
    if let Some(i) = n.as_i64() {
        return i.to_string();
    }
    if let Some(u) = n.as_u64() {
        return u.to_string();
    }
    let raw = n.to_string();
    if let Some(f) = n.as_f64() {
        if f == 0.0 {
            return "0".to_string();
        }
        if f.is_finite() && f.fract() == 0.0 && f.abs() < ((1i64 << 53) as f64) {
            return (f as i64).to_string();
        }
    }
    if !raw.contains(['e', 'E']) {
        if let Some(dot) = raw.find('.') {
            let trimmed = raw.trim_end_matches('0');
            if trimmed.len() == dot + 1 {
                return trimmed[..dot].to_string();
            }
            return trimmed.to_string();
        }
        return raw;
    }
    // Expand scientific notation cleanly without losing precision.
    let (sign, rest) = if let Some(r) = raw.strip_prefix('-') {
        ("-", r)
    } else {
        ("", raw.as_str())
    };
    let Some((mantissa, exp_str)) = rest.split_once(['e', 'E']) else {
        return raw;
    };
    let Ok(exp) = exp_str.parse::<i32>() else {
        return raw;
    };
    let (int_part, frac_part) = mantissa.split_once('.').unwrap_or((mantissa, ""));
    let mut digits = String::with_capacity(int_part.len() + frac_part.len());
    digits.push_str(int_part);
    digits.push_str(frac_part);
    let point = int_part.len() as i32 + exp;
    let plain = if point <= 0 {
        let zeros = "0".repeat((-point) as usize);
        format!("0.{zeros}{digits}")
    } else if (point as usize) >= digits.len() {
        let zeros = "0".repeat(point as usize - digits.len());
        format!("{digits}{zeros}")
    } else {
        let idx = point as usize;
        format!("{}.{}", &digits[..idx], &digits[idx..])
    };
    let plain = if let Some(dot) = plain.find('.') {
        let trimmed = plain.trim_end_matches('0');
        if trimmed.len() == dot + 1 {
            trimmed[..dot].to_string()
        } else {
            trimmed.to_string()
        }
    } else {
        plain
    };
    let plain = plain.trim_start_matches('0');
    let plain = if plain.is_empty() || plain.starts_with('.') {
        format!("0{plain}")
    } else {
        plain.to_string()
    };
    if plain == "0" {
        "0".to_string()
    } else {
        format!("{sign}{plain}")
    }
}

pub fn replica_canonical(value: &Value) -> String {
    match value {
        Value::Null => "null".to_string(),
        Value::Bool(b) => if *b { "true" } else { "false" }.to_string(),
        Value::Number(n) => canonical_number(n),
        Value::String(s) => serde_json::to_string(s).expect("string JSON"),
        Value::Array(items) => {
            let mut out = String::from("[");
            for (i, item) in items.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                out.push_str(&replica_canonical(item));
            }
            out.push(']');
            out
        }
        Value::Object(map) => {
            let mut keys: Vec<&String> = map.keys().collect();
            keys.sort();
            let mut out = String::from("{");
            for (i, key) in keys.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                out.push_str(&serde_json::to_string(key).expect("key JSON"));
                out.push(':');
                out.push_str(&replica_canonical(&map[*key]));
            }
            out.push('}');
            out
        }
    }
}

fn decode_b64_field(input: &Value, field: &str) -> Result<Vec<u8>> {
    let text = input[field]
        .as_str()
        .with_context(|| format!("missing {field}"))?;
    B64.decode(text)
        .with_context(|| format!("invalid base64 in {field}"))
}

pub fn dispatch(method: &str, input: &Value) -> Result<Option<Value>> {
    let value = match method {
        "crypto_normalize_email" => {
            let raw = input["email"].as_str().context("missing email")?;
            json!(normalize_email(raw))
        }
        "crypto_argon2id" => {
            let password = decode_b64_field(input, "password")?;
            let salt = decode_b64_field(input, "salt")?;
            let iterations = input["iterations"].as_u64().context("missing iterations")? as u32;
            let memory_kib = input["memoryKiB"].as_u64().context("missing memoryKiB")? as u32;
            let parallelism = input["parallelism"].as_u64().context("missing parallelism")? as u32;
            let length = input["length"].as_u64().context("missing length")? as usize;
            let out = argon2id(&password, &salt, iterations, memory_kib, parallelism, length)?;
            json!(B64.encode(&*out))
        }
        "crypto_hkdf" => {
            let ikm = decode_b64_field(input, "ikm")?;
            let salt = decode_b64_field(input, "salt")?;
            let info = decode_b64_field(input, "info")?;
            let length = input["length"].as_u64().context("missing length")? as usize;
            let out = hkdf_sha256(&ikm, &salt, &info, length)?;
            json!(B64.encode(&*out))
        }
        "crypto_derive" => {
            let password = input["password"].as_str().context("missing password")?;
            let email = input["email"].as_str().context("missing email")?;
            let (auth, kek) = derive_account(password.as_bytes(), email)?;
            json!({
                "authHash": B64.encode(&*auth),
                "kek": B64.encode(&*kek),
            })
        }
        "crypto_derive_recovery" => {
            let recovery = decode_b64_field(input, "recovery")?;
            let (auth, kek) = derive_recovery(&recovery)?;
            json!({
                "authHash": B64.encode(&*auth),
                "kek": B64.encode(&*kek),
            })
        }
        "crypto_aes_gcm_seal" => {
            let key = decode_b64_field(input, "key")?;
            let plain = decode_b64_field(input, "plain")?;
            let aad = decode_b64_field(input, "aad")?;
            json!(B64.encode(aes_gcm_seal(&key, &plain, &aad)?))
        }
        "crypto_aes_gcm_open" => {
            let key = decode_b64_field(input, "key")?;
            let combined = decode_b64_field(input, "combined")?;
            let aad = decode_b64_field(input, "aad")?;
            match aes_gcm_open(&key, &combined, &aad) {
                Ok(plain) => json!({ "ok": true, "plain": B64.encode(&*plain) }),
                Err(_) => json!({ "ok": false }),
            }
        }
        "crypto_wrap_vault_key" => {
            let vault_key = decode_b64_field(input, "vaultKey")?;
            let kek = decode_b64_field(input, "kek")?;
            json!(B64.encode(wrap_vault_key(&vault_key, &kek)?))
        }
        "crypto_unwrap_vault_key" => {
            let wrapped = decode_b64_field(input, "wrapped")?;
            let kek = decode_b64_field(input, "kek")?;
            match unwrap_vault_key(&wrapped, &kek) {
                Ok(key) => json!({ "ok": true, "vaultKey": B64.encode(&*key) }),
                Err(_) => json!({ "ok": false }),
            }
        }
        "crypto_vault_keys" => {
            let vault_key = decode_b64_field(input, "vaultKey")?;
            json!({
                "entryKey": B64.encode(&*entry_key(&vault_key)?),
                "indexKey": B64.encode(&*index_key(&vault_key)?),
            })
        }
        "crypto_entry_id" => {
            let idx = decode_b64_field(input, "indexKey")?;
            let canonical = input["canonical"].as_str().context("missing canonical")?;
            json!(entry_id(&idx, canonical)?)
        }
        "crypto_channel_key" => {
            let vault_key = decode_b64_field(input, "vaultKey")?;
            let name = input["name"].as_str().context("missing name")?;
            json!(B64.encode(&*channel_key(&vault_key, name)))
        }
        "crypto_random_key" => json!(B64.encode(random_key())),
        "recovery_format" => {
            let bytes = decode_b64_field(input, "bytes")?;
            json!(recovery_format(&bytes))
        }
        "recovery_parse" => {
            let text = input["text"].as_str().context("missing text")?;
            match recovery_parse(text) {
                Some(bytes) => json!({ "ok": true, "bytes": B64.encode(bytes) }),
                None => json!({ "ok": false }),
            }
        }
        "replica_sha256" => {
            let data = decode_b64_field(input, "data")?;
            json!(sha256_hex(&data))
        }
        "replica_event_id" => {
            let key = input["key"].as_str().context("missing key")?;
            let box_hash = input["boxHash"].as_str().context("missing boxHash")?;
            let retired = input["retired"].as_bool().unwrap_or(false);
            json!(replica_event_id(key, box_hash, retired))
        }
        "replica_verify_stored_id" => {
            let id = input["id"].as_str().context("missing id")?;
            let key = input["key"].as_str().context("missing key")?;
            let hash = input["boxHash"].as_str().context("missing boxHash")?;
            let retired = input["retired"].as_bool().context("missing retired")?;
            // Wave 1 preserves committed IDs and their causal references in SQLite.
            // Only receive-side validation may use the pre-cutover hash domain.
            let kind = if retired { "retire" } else { "value" };
            json!(id == replica_event_id(key, hash, retired) ||
                id == sha256_hex(format!("ctx-replica-event/v2\n{key}\n{kind}\n{hash}").as_bytes()))
        }
        "replica_frontier_digest" => {
            let heads: BTreeMap<String, Vec<String>> =
                serde_json::from_value(input["heads"].clone()).context("invalid heads")?;
            json!(replica_frontier_digest(&heads))
        }
        "replica_canonical" => {
            let Some(val) = input.get("value") else {
                bail!("missing value");
            };
            json!(replica_canonical(val))
        }
        _ => return Ok(None),
    };
    Ok(Some(value))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hex(bytes: &[u8]) -> String {
        let mut s = String::with_capacity(bytes.len() * 2);
        for b in bytes {
            use std::fmt::Write as _;
            let _ = write!(&mut s, "{b:02x}");
        }
        s
    }

    #[test]
    fn argon2id_matches_official_and_app_vectors() {
        assert_eq!(
            hex(&argon2id(b"password", b"somesalt", 2, 65536, 1, 32).unwrap()),
            "09316115d5cf24ed5a15a31a3ba326e5cf32edc24702987c02b6566f61913cf7"
        );
        assert_eq!(
            hex(&argon2id(
                b"correct horse battery staple",
                b"tester@example.com",
                ITERATIONS,
                MEMORY_KIB,
                PARALLELISM,
                32
            )
            .unwrap()),
            "46a85fbb4b9621476cae2d500aa71599a77c9cec2c1b00f0fe9c6b5b83aed1cd"
        );
        assert!(argon2id(b"x", b"saltsalt", 1, 1, 4, 32).is_err());
    }

    #[test]
    fn hkdf_and_account_derivation_match_cross_platform_vectors() {
        let ikm = [0x0bu8; 22];
        let salt: Vec<u8> = (0u8..13).collect();
        let info: Vec<u8> = (0xf0u8..0xfa).collect();
        assert_eq!(
            hex(&hkdf_sha256(&ikm, &salt, &info, 42).unwrap()),
            "3cb25f25faacd57a90434f64d0362f2a2d2d0a90cf1a5a4c5db02d56ecc4c5bf34007208d5b887185865"
        );
        let (auth, kek) = derive_account(b"correct horse battery staple", "  Tester@Example.COM ").unwrap();
        assert_eq!(B64.encode(&*auth), "esYdCUNtKLozpboNEp59/6DeEdvXmwPvRVgwUlJCehI=");
        assert_eq!(B64.encode(&*kek), "utcv5cnTvGMqerdlthXj7byo4Xk9WXrnz8KGYRVgIPo=");
        let wrapped = B64
            .decode("BwcHBwcHBwcHBwcHhe4Q7Bnh6o6TzfTi38/OODCE4cYBiD0MiDqc8rppbM32/BVIFvffEWw4/JqXz1S7")
            .unwrap();
        let vault_key = unwrap_vault_key(&wrapped, &*kek).unwrap();
        assert_eq!(B64.encode(&*vault_key), "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=");
        let idx = index_key(&*vault_key).unwrap();
        assert_eq!(
            entry_id(&*idx, "tab-record\nmac\naaaaaa").unwrap(),
            "byKta/3s84YjEVNUF2C8P+0uOUSR0rpFiKwleMp+cwk="
        );
    }

    #[test]
    fn recovery_key_round_trips_and_forgives_crockford_typos() {
        let key = random_key();
        let formatted = recovery_format(&key);
        assert!(!formatted.contains(['I', 'L', 'O', 'U']));
        assert_eq!(recovery_parse(&formatted), Some(key));
        assert_eq!(recovery_parse(&formatted.to_lowercase().replace(' ', "-")), Some(key));
        let typo = formatted.replace('1', "I").replace('0', "O");
        assert_eq!(recovery_parse(&typo), Some(key));
        assert_eq!(recovery_parse(&formatted[..formatted.len() - 1]), None);
        assert_eq!(recovery_parse(&format!("{formatted}Z")), None);
        assert_eq!(recovery_parse(""), None);
    }

    #[test]
    fn texo_event_id_wire_vectors() {
        let key = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=";
        let hash = sha256_hex(b"YWJj");
        assert_eq!(replica_event_id(key, &hash, false), "a943eccc7f567b7aa0be7650f878636181224ced70b83e2fa9b148315da561ce");
        assert_eq!(replica_event_id(key, &hash, true), "145fb3aa2e3f0ff6480cde32e2c42f95ba9e88bcfdb5dcc98ab5d86d90fefe45");
    }

    #[test]
    fn replica_canonical_normalizes_numbers_and_sorts_keys() {
        let value = json!({"b": 1.0, "a": [2.50, 0.0, {"z": true, "y": "hi"}]});
        assert_eq!(
            replica_canonical(&value),
            r#"{"a":[2.5,0,{"y":"hi","z":true}],"b":1}"#
        );
    }
}
