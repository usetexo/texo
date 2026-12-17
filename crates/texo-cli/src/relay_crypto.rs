//! Re-exports shared relay channel encryption from `texo-transport` and keeps
//! the cross-language golden wire contract test.
#[allow(unused_imports)]
pub use texo_transport::relay_crypto::{
    CHANNEL_SALT, EPOCH_LEN, MAX_RECORD, Opener, Sealer, Session, channel_key,
};

#[cfg(test)]
mod tests {
    use super::*;

    fn pair() -> (Session, Session) {
        let key = channel_key(&[7u8; 32], "core");
        let epoch = [9u8; EPOCH_LEN];
        (Session::new(&key, &epoch, true), Session::new(&key, &epoch, false))
    }

    #[test]
    fn a_record_round_trips_between_the_two_ends() {
        let (mut client, mut server) = pair();
        let sealed = client.seal(b"hello").unwrap();
        let (plain, used) = server.open(&sealed).unwrap().unwrap();
        assert_eq!(plain, b"hello");
        assert_eq!(used, sealed.len());
    }

    #[test]
    fn both_directions_work_independently() {
        let (mut client, mut server) = pair();
        let up = client.seal(b"up").unwrap();
        let down = server.seal(b"down").unwrap();
        assert_eq!(server.open(&up).unwrap().unwrap().0, b"up");
        assert_eq!(client.open(&down).unwrap().unwrap().0, b"down");
    }

    #[test]
    fn each_server_gets_its_own_key() {
        let a = channel_key(&[7u8; 32], "core");
        let b = channel_key(&[7u8; 32], "dev");
        assert_ne!(a, b);
    }

    #[test]
    fn the_same_account_and_name_derive_the_same_key() {
        assert_eq!(channel_key(&[3u8; 32], "core"), channel_key(&[3u8; 32], "core"));
        assert_ne!(channel_key(&[3u8; 32], "core"), channel_key(&[4u8; 32], "core"));
    }

    #[test]
    fn a_record_from_another_connection_does_not_decrypt() {
        let key = channel_key(&[7u8; 32], "core");
        let mut a = Session::new(&key, &[1u8; EPOCH_LEN], true);
        let mut b = Session::new(&key, &[2u8; EPOCH_LEN], false);
        let sealed = a.seal(b"hello").unwrap();
        assert!(b.open(&sealed).is_err());
    }

    #[test]
    fn reordering_records_is_detected() {
        let (mut client, mut server) = pair();
        let first = client.seal(b"one").unwrap();
        let second = client.seal(b"two").unwrap();
        assert!(server.open(&second).is_err());
        let key = channel_key(&[7u8; 32], "core");
        let mut fresh = Session::new(&key, &[9u8; EPOCH_LEN], false);
        assert_eq!(fresh.open(&first).unwrap().unwrap().0, b"one");
    }

    #[test]
    fn a_partial_record_asks_for_more_instead_of_failing() {
        let (mut client, mut server) = pair();
        let sealed = client.seal(b"some bytes here").unwrap();
        for cut in 0..sealed.len() {
            assert!(server.open(&sealed[..cut]).unwrap().is_none(), "Truncation to {cut} must not decrypt");
        }
    }

    #[test]
    fn a_tampered_record_is_refused() {
        let (mut client, mut server) = pair();
        let mut sealed = client.seal(b"hello").unwrap();
        let last = sealed.len() - 1;
        sealed[last] ^= 1;
        assert!(server.open(&sealed).is_err());
    }

    #[test]
    fn a_bogus_length_is_refused_before_we_allocate() {
        let (_, mut server) = pair();
        let mut bytes = u32::MAX.to_be_bytes().to_vec();
        bytes.extend_from_slice(&[0u8; 8]);
        assert!(server.open(&bytes).is_err());
    }

    ///
    ///
    #[test]
    fn the_wire_contract_matches_the_golden_the_kotlin_client_reads() {
        use base64::Engine as _;
        let b64 = base64::engine::general_purpose::STANDARD;

        let vault_key = [0x5Au8; 32];
        let key = channel_key(&vault_key, "core");
        let epoch = [0x11u8; EPOCH_LEN];
        let mut client = Session::new(&key, &epoch, true);
        let first = client.seal(b"hello relay").unwrap();
        let second = client.seal(b"second record").unwrap();

        let golden = serde_json::json!({
            "vaultKey": b64.encode(vault_key),
            "name": "core",
            "channelKey": b64.encode(key),
            "epoch": b64.encode(epoch),
            "records": [
                {"plain": "hello relay", "sealed": b64.encode(&first)},
                {"plain": "second record", "sealed": b64.encode(&second)},
            ],
        });
        let text = serde_json::to_string_pretty(&golden).unwrap() + "\n";

        let path = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
            .join("../../test-fixtures/relay-crypto-golden.json");
        if std::env::var_os("TEXO_UPDATE_GOLDEN").is_some() {
            std::fs::create_dir_all(path.parent().unwrap()).unwrap();
            std::fs::write(&path, &text).unwrap();
            return;
        }
        let have = std::fs::read_to_string(&path).unwrap_or_else(|e| {
            panic!(
                "Cannot read {} ({e}). Generate it first: TEXO_UPDATE_GOLDEN=1 cargo test -p texo-cli relay_crypto",
                path.display()
            )
        });
        assert_eq!(
            have, text,
            "Relay channel wire format changed. Confirm this is intentional, regenerate with TEXO_UPDATE_GOLDEN=1,\
             and update the Kotlin expectations"
        );
    }

    #[test]
    fn a_large_record_round_trips() {
        let (mut client, mut server) = pair();
        let big = vec![0xABu8; 300_000];
        let sealed = client.seal(&big).unwrap();
        assert_eq!(server.open(&sealed).unwrap().unwrap().0, big);
    }
}
