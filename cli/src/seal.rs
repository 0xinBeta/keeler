//! Keys sealed in a dstack CVM (`docs/lend-keeper.md`, "Sealed keys"): a
//! Solana keypair encrypted under a key the dstack guest agent derives for
//! this app, kept on the CVM's disk. Only `keeler enclave-keys` makes one; a
//! `sealed` key source only opens. No sealed key is read from or written to
//! anywhere else, and none is printed.
use std::{
    io::Write,
    net::TcpListener,
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
    sync::atomic::AtomicBool,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use anyhow::{anyhow, ensure, Context, Result};
use chacha20poly1305::{
    aead::{Aead, Payload},
    Key, KeyInit, XChaCha20Poly1305, XNonce,
};
use serde::Deserialize;
use serde_json::{json, Value};
use solana_address::Address;
use solana_keypair::Keypair;
use solana_signer::Signer;

use crate::{
    attest::{agent, agent_request, AGENT_DEADLINE},
    config::{Http, KeySource},
    lend_auth::hex_bytes,
};

const MAGIC: &[u8; 8] = b"KEELSEAL";
const VERSION: u8 = 1;
const NONCE_AT: usize = 17;
const HEADER: usize = NONCE_AT + 24;
const DOMAIN: &str = "keeler/seal/v1";
const ASSOCIATED: &[u8] = b"keeler-sealed-v1";

/// `{"sealed": {"dstack": "<guest agent socket>", "file": "<sealed key>"}}`.
#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Sealed {
    pub dstack: PathBuf,
    pub file: PathBuf,
}

#[derive(Deserialize)]
struct KeyReply {
    key: String,
    root_epoch: u32,
    app_epoch: u32,
}

struct Sealing {
    key: [u8; 32],
    root_epoch: u32,
    app_epoch: u32,
}

/// The guest agent's key for this app (`POST /v1/GetKey`, dstack's
/// `docs/guest-api-v1.md`), of the given (root, app) epochs or, without them,
/// of the epochs the CVM booted with.
fn sealing_key(socket: &Path, epochs: Option<(u32, u32)>) -> Result<Sealing> {
    let mut ask = json!({ "domain": DOMAIN, "algorithm": "ed25519" });
    if let Some((root, app)) = epochs {
        ask["root_epoch"] = json!(root);
        ask["app_epoch"] = json!(app);
    }
    let reply = agent(
        socket,
        &agent_request("POST", "/v1/GetKey", &ask.to_string()),
        Instant::now() + AGENT_DEADLINE,
    )
    .context("GetKey")?;
    let r: KeyReply = serde_json::from_slice(&reply)
        .map_err(|_| anyhow!("GetKey: the reply does not have the expected shape"))?;
    ensure!(
        epochs.is_none_or(|e| e == (r.root_epoch, r.app_epoch)),
        "GetKey answered for other epochs than asked"
    );
    let key = hex_bytes::<32>(&r.key)
        .ok_or_else(|| anyhow!("GetKey: the key is not 32 bytes of lowercase hex"))?;
    Ok(Sealing {
        key,
        root_epoch: r.root_epoch,
        app_epoch: r.app_epoch,
    })
}

fn associated(root_epoch: u32, app_epoch: u32, file: &Path) -> Result<Vec<u8>> {
    let name = file
        .file_name()
        .with_context(|| format!("{} has no file name", file.display()))?;
    Ok([
        ASSOCIATED,
        &root_epoch.to_le_bytes(),
        &app_epoch.to_le_bytes(),
        name.as_encoded_bytes(),
    ]
    .concat())
}

fn seal(s: &Sealing, file: &Path, plain: &[u8]) -> Result<Vec<u8>> {
    let nonce: [u8; 24] = crate::keeper::random()?;
    let sealed = XChaCha20Poly1305::new(Key::from_slice(&s.key))
        .encrypt(
            XNonce::from_slice(&nonce),
            Payload {
                msg: plain,
                aad: &associated(s.root_epoch, s.app_epoch, file)?,
            },
        )
        .map_err(|_| anyhow!("sealing failed"))?;
    Ok([
        MAGIC.as_slice(),
        &[VERSION],
        &s.root_epoch.to_le_bytes(),
        &s.app_epoch.to_le_bytes(),
        &nonce,
        &sealed,
    ]
    .concat())
}

fn epoch_at(bytes: &[u8], at: usize) -> u32 {
    u32::from_le_bytes([bytes[at], bytes[at + 1], bytes[at + 2], bytes[at + 3]])
}

impl Sealed {
    /// The keypair JSON in `file`, opened under the guest agent's key of the
    /// epochs its header records. Never makes a key.
    pub fn open(&self) -> Result<String> {
        let file = &self.file;
        let bytes =
            std::fs::read(file).with_context(|| format!("read sealed key {}", file.display()))?;
        ensure!(
            bytes.len() > HEADER && bytes[..8] == *MAGIC && bytes[8] == VERSION,
            "{} is not a sealed key of version {VERSION}",
            file.display()
        );
        let (root, app) = (epoch_at(&bytes, 9), epoch_at(&bytes, 13));
        let s = sealing_key(&self.dstack, Some((root, app)))?;
        let plain = XChaCha20Poly1305::new(Key::from_slice(&s.key))
            .decrypt(
                XNonce::from_slice(&bytes[NONCE_AT..HEADER]),
                Payload {
                    msg: &bytes[HEADER..],
                    aad: &associated(root, app, file)?,
                },
            )
            .map_err(|_| {
                anyhow!(
                    "{} does not open under this app's key of root epoch {root} and app epoch {app}",
                    file.display()
                )
            })?;
        String::from_utf8(plain).map_err(|_| anyhow!("{} does not hold a keypair", file.display()))
    }

    /// Makes a keypair from the system's randomness and seals it to `file`,
    /// which must not exist yet; the keypair, as read back from `file`.
    pub fn create(&self) -> Result<Keypair> {
        let file = &self.file;
        let dir = match file.parent() {
            Some(d) if !d.as_os_str().is_empty() => d,
            _ => Path::new("."),
        };
        let s = sealing_key(&self.dstack, None)?;
        let made = Keypair::new_from_array(crate::keeper::random()?);
        let sealed = seal(&s, file, &serde_json::to_vec(made.to_bytes().as_slice())?)?;
        let name = file
            .file_name()
            .with_context(|| format!("{} has no file name", file.display()))?;
        let tmp = dir.join(format!(".{}.sealing", name.to_string_lossy()));
        match std::fs::remove_file(&tmp) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => {
                return Err(anyhow::Error::new(e).context(format!("remove {}", tmp.display())))
            }
            _ => {}
        }
        let mut f = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&tmp)
            .with_context(|| format!("create {}", tmp.display()))?;
        let linked = f
            .write_all(&sealed)
            .and_then(|()| f.sync_all())
            .and_then(|()| std::fs::hard_link(&tmp, file));
        if let Err(e) = linked {
            let _ = std::fs::remove_file(&tmp);
            return Err(anyhow::Error::new(e).context(format!("write {}", file.display())));
        }
        std::fs::File::open(dir)?.sync_all()?;
        std::fs::remove_file(&tmp)?;
        let back = KeySource::Sealed(self.clone()).keypair().and_then(|back| {
            ensure!(
                back.pubkey() == made.pubkey(),
                "{} reads back as another key",
                file.display()
            );
            Ok(back)
        });
        if back.is_err() {
            std::fs::remove_file(file)?;
        }
        back
    }
}

/// `keeler enclave-keys <config>`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct EnclaveKeys {
    pub http: Http,
    pub dstack: PathBuf,
    pub keepers: Vec<PathBuf>,
    pub pool: PathBuf,
    pub admin: PathBuf,
}

impl EnclaveKeys {
    pub fn load(path: &str) -> Result<Self> {
        let text = std::fs::read_to_string(path).with_context(|| format!("read config {path}"))?;
        let cfg: Self =
            crate::config::parse_json(&text).with_context(|| format!("config {path}"))?;
        cfg.http.check()?;
        ensure!(!cfg.keepers.is_empty(), "keepers names no file");
        Ok(cfg)
    }
}

fn open_or_create(s: &Sealed) -> Result<Keypair> {
    let name = s.file.file_name().unwrap_or_default().to_string_lossy();
    if s.file
        .try_exists()
        .with_context(|| format!("look for {}", s.file.display()))?
    {
        log!("enclave-keys: opened {name}");
        KeySource::Sealed(s.clone()).keypair()
    } else {
        log!("enclave-keys: making {name}");
        s.create()
    }
}

fn reply(keepers: &[Keypair], pool: &Keypair, admin: &Keypair, app_compose: &str) -> Result<Value> {
    Ok(json!({
        "keepers": keepers.iter().map(|k| k.pubkey().to_string()).collect::<Vec<_>>(),
        "poolViewing": crate::deploy::viewing_pubkey_hex(pool)?,
        "admin": admin.pubkey().to_string(),
        "appCompose": app_compose,
    }))
}

/// Opens each sealed key `cfg` names, making the missing ones, then serves
/// `GET /health` and `GET /lend/enclave-keys` (their public keys and the
/// app-compose text) until `stop`.
pub fn enclave_keys(cfg: &EnclaveKeys, stop: &AtomicBool) -> Result<()> {
    let key = cfg.http.key.secret()?;
    ensure!(
        key.len() >= 16,
        "the HTTP key must be at least 16 characters"
    );
    let open = |file: &PathBuf| {
        open_or_create(&Sealed {
            dstack: cfg.dstack.clone(),
            file: file.clone(),
        })
    };
    let keepers = cfg.keepers.iter().map(open).collect::<Result<Vec<_>>>()?;
    let (pool, admin) = (open(&cfg.pool)?, open(&cfg.admin)?);
    let compose = crate::attest::app_compose(&cfg.dstack, Instant::now() + AGENT_DEADLINE)?;
    let keys = Keys(reply(&keepers, &pool, &admin, &compose)?);
    log!("enclave-keys: {}", keys.0["keepers"]);
    let listener = TcpListener::bind(cfg.http.listen)?;
    log!("enclave-keys: serving {}", cfg.http.listen);
    crate::dealer::serve_http(
        listener,
        &key,
        stop,
        &keys,
        Some(&keys),
        Duration::from_secs(3),
        cfg.http.allow_remote,
    )
}

struct Keys(Value);

impl crate::dealer::Api for Keys {
    fn quote(&self, _: keeler_core::rfq::Rfq) -> Result<keeler_core::rfq::Quote, String> {
        Err("no quotes here".into())
    }
    fn faucet(&self, _: Address) -> Result<(), (u16, String)> {
        Err((404, "the faucet is off".into()))
    }
    fn now(&self) -> Result<u64, String> {
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs())
            .map_err(|_| "no clock".into())
    }
}

impl crate::keeper::LendRoutes for Keys {
    fn lend(&self, method: &str, url: &str, _: &[u8], _: bool) -> (u16, Value) {
        match (method, url.split('?').next().unwrap_or_default()) {
            ("GET", "/lend/enclave-keys") => (200, self.0.clone()),
            _ => (404, json!({ "error": "not found" })),
        }
    }
}

#[cfg(test)]
mod tests {
    use std::{
        io::Read,
        os::unix::net::UnixListener,
        sync::{Arc, Mutex},
    };

    use super::*;
    use crate::keeper::LendRoutes;
    use crate::lend_auth::to_hex;

    struct Agent {
        socket: PathBuf,
        asked: Arc<Mutex<Vec<Value>>>,
        boot_epochs: Arc<Mutex<(u32, u32)>>,
    }

    fn agent_key(seed: u8, root: u32, app: u32) -> [u8; 32] {
        let mut k = [seed; 32];
        k[..4].copy_from_slice(&root.to_le_bytes());
        k[4..8].copy_from_slice(&app.to_le_bytes());
        k
    }

    fn read_body(s: &mut impl Read) -> Vec<u8> {
        let mut req = Vec::new();
        let mut buf = [0; 4096];
        loop {
            let n = s.read(&mut buf).unwrap();
            req.extend_from_slice(&buf[..n]);
            if let Some(end) = req.windows(4).position(|w| w == b"\r\n\r\n") {
                let head = String::from_utf8_lossy(&req[..end]).to_ascii_lowercase();
                let len: usize = head
                    .lines()
                    .find_map(|l| l.strip_prefix("content-length:"))
                    .map_or(0, |v| v.trim().parse().unwrap());
                if req.len() >= end + 4 + len {
                    return req[end + 4..end + 4 + len].to_vec();
                }
            }
            assert!(n > 0, "the request was cut short");
        }
    }

    fn stub(name: &str, seed: u8) -> Agent {
        stub_reopening(name, seed, seed)
    }

    fn stub_reopening(name: &str, seed: u8, reopen_seed: u8) -> Agent {
        let socket =
            std::env::temp_dir().join(format!("keeler-seal-{}-{name}.sock", std::process::id()));
        let _ = std::fs::remove_file(&socket);
        let listener = UnixListener::bind(&socket).unwrap();
        let asked = Arc::new(Mutex::new(Vec::new()));
        let boot_epochs = Arc::new(Mutex::new((1, 2)));
        let (log, boot) = (asked.clone(), boot_epochs.clone());
        std::thread::spawn(move || {
            for s in listener.incoming() {
                let mut s = s.unwrap();
                let ask: Value = serde_json::from_slice(&read_body(&mut s)).unwrap();
                let seed = if ask.get("root_epoch").is_some() {
                    reopen_seed
                } else {
                    seed
                };
                let (b_root, b_app) = *boot.lock().unwrap();
                let root = ask["root_epoch"].as_u64().map_or(b_root, |e| e as u32);
                let app = ask["app_epoch"].as_u64().map_or(b_app, |e| e as u32);
                log.lock().unwrap().push(ask);
                let body = json!({
                    "key": to_hex(&agent_key(seed, root, app)),
                    "public_key": "",
                    "signature_chain": [],
                    "root_epoch": root,
                    "app_epoch": app,
                })
                .to_string();
                let _ = s.write_all(
                    format!(
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}",
                        body.len()
                    )
                    .as_bytes(),
                );
            }
        });
        Agent {
            socket,
            asked,
            boot_epochs,
        }
    }

    fn dir(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("keeler-seal-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    fn sealed(a: &Agent, file: &Path) -> Sealed {
        Sealed {
            dstack: a.socket.clone(),
            file: file.to_owned(),
        }
    }

    fn no_secret(e: &anyhow::Error, secrets: &[String]) -> String {
        let text = format!("{e:#}");
        for s in secrets {
            assert!(!text.contains(s.as_str()), "{text}");
        }
        text
    }

    #[test]
    fn a_created_key_opens_under_the_epochs_its_header_records() {
        let a = stub("roundtrip", 7);
        let d = dir("roundtrip");
        let s = sealed(&a, &d.join("primary.sealed"));
        let made = s.create().unwrap();
        let asked = a.asked.lock().unwrap().clone();
        assert_eq!(
            asked[0],
            json!({ "domain": "keeler/seal/v1", "algorithm": "ed25519" })
        );
        assert_eq!(asked[1]["root_epoch"], 1);
        assert_eq!(asked[1]["app_epoch"], 2);
        *a.boot_epochs.lock().unwrap() = (3, 4);
        let opened = KeySource::Sealed(s.clone()).keypair().unwrap();
        assert_eq!(opened.pubkey(), made.pubkey());
        let last = a.asked.lock().unwrap().last().unwrap().clone();
        assert_eq!(
            last,
            json!({ "domain": "keeler/seal/v1", "algorithm": "ed25519", "root_epoch": 1, "app_epoch": 2 })
        );
        let bytes = std::fs::read(&s.file).unwrap();
        assert_eq!(&bytes[..9], b"KEELSEAL\x01");
        assert_eq!(epoch_at(&bytes, 9), 1);
        assert_eq!(epoch_at(&bytes, 13), 2);
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&s.file).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
        let left: Vec<_> = std::fs::read_dir(&d).unwrap().collect();
        assert_eq!(left.len(), 1, "the temporary file is gone");
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn a_changed_renamed_or_foreign_file_does_not_open() {
        let a = stub("refuse", 7);
        let other = stub("refuse-other", 8);
        let d = dir("refuse");
        let s = sealed(&a, &d.join("pool.sealed"));
        let made = s.create().unwrap();
        let secrets = vec![
            to_hex(&agent_key(7, 1, 2)),
            to_hex(&made.to_bytes()),
            serde_json::to_string(made.to_bytes().as_slice()).unwrap(),
        ];
        let good = std::fs::read(&s.file).unwrap();
        let try_with = |bytes: &[u8], name: &str, agent: &Agent| {
            let f = d.join(name);
            std::fs::write(&f, bytes).unwrap();
            let out = sealed(agent, &f).open();
            std::fs::remove_file(&f).unwrap();
            out
        };
        assert!(try_with(&good, "copy.sealed", &a).is_err(), "renamed");
        let e = try_with(&good, "pool.sealed.bak", &a).unwrap_err();
        no_secret(&e, &secrets);
        std::fs::remove_file(&s.file).unwrap();
        assert!(try_with(&good, "pool.sealed", &a).is_ok());
        let e = try_with(&good, "pool.sealed", &other).unwrap_err();
        assert!(no_secret(&e, &secrets).contains("does not open"));
        for at in [8, 9, 13, NONCE_AT, HEADER, good.len() - 1] {
            let mut bad = good.clone();
            bad[at] ^= 1;
            let e = try_with(&bad, "pool.sealed", &a).unwrap_err();
            no_secret(&e, &secrets);
        }
        assert!(try_with(&good[..HEADER], "pool.sealed", &a).is_err());
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn a_missing_file_is_an_error_and_makes_nothing() {
        let a = stub("missing", 7);
        let d = dir("missing");
        let src = KeySource::Sealed(sealed(&a, &d.join("standby.sealed")));
        let e = src.keypair().unwrap_err();
        assert!(format!("{e:#}").contains("read sealed key"), "{e:#}");
        assert_eq!(std::fs::read_dir(&d).unwrap().count(), 0);
        assert!(a.asked.lock().unwrap().is_empty());
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn create_never_replaces_a_file() {
        let a = stub("replace", 7);
        let d = dir("replace");
        let s = sealed(&a, &d.join("admin.sealed"));
        let first = s.create().unwrap();
        let before = std::fs::read(&s.file).unwrap();
        assert!(s.create().is_err());
        assert_eq!(std::fs::read(&s.file).unwrap(), before);
        assert_eq!(std::fs::read_dir(&d).unwrap().count(), 1);
        assert_eq!(open_or_create(&s).unwrap().pubkey(), first.pubkey());
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn a_failed_read_back_leaves_no_file_and_a_stale_temporary_file_is_replaced() {
        let d = dir("readback");
        let s = sealed(&stub_reopening("readback", 7, 8), &d.join("admin.sealed"));
        assert!(s.create().is_err());
        assert_eq!(std::fs::read_dir(&d).unwrap().count(), 0);
        let s = sealed(&stub("stale", 7), &s.file);
        std::fs::write(d.join(".admin.sealed.sealing"), b"half written").unwrap();
        let made = s.create().unwrap();
        let left: Vec<_> = std::fs::read_dir(&d)
            .unwrap()
            .map(|e| e.unwrap().file_name())
            .collect();
        assert_eq!(left, ["admin.sealed"]);
        assert_eq!(open_or_create(&s).unwrap().pubkey(), made.pubkey());
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn the_sealed_source_parses_and_is_not_the_keychain() {
        let src: KeySource = serde_json::from_str(
            r#"{"sealed":{"dstack":"/var/run/dstack.sock","file":"/keys/primary.sealed"}}"#,
        )
        .unwrap();
        assert!(!src.is_keychain());
        assert!(matches!(&src, KeySource::Sealed(s)
            if s.dstack == Path::new("/var/run/dstack.sock") && s.file == Path::new("/keys/primary.sealed")));
        for bad in [
            r#"{"sealed":{"dstack":"/s"}}"#,
            r#"{"sealed":{"dstack":"/s","file":"/f","key":"x"}}"#,
        ] {
            assert!(serde_json::from_str::<KeySource>(bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn mainnet_refuses_a_sealed_keeper_pool_or_admin_key() {
        let sealed = r#"{"sealed":{"dstack":"/nowhere.sock","file":"/nowhere.sealed"}}"#;
        let kc = r#"{"keychain":"k"}"#;
        let lend = |key: &str, pool: &str, admin: &str| -> crate::keeper::Lend {
            serde_json::from_str(&format!(
                r#"{{"program_id":"{}","network":"mainnet","origins":["https://x.example"],
                "price":"pyth","key":{key},"pool_key":{pool},"admin_key":{admin}}}"#,
                keeler_lend::ID
            ))
            .unwrap()
        };
        let net =
            crate::config::Network::local("http://127.0.0.1:1".into(), "http://127.0.0.1:2".into());
        let default = KeySource::Keychain("k".into());
        for l in [
            lend(sealed, kc, kc),
            lend(kc, sealed, kc),
            lend(kc, kc, sealed),
        ] {
            let e = crate::keeper::connect(&l, &net, &default).err().unwrap();
            assert!(format!("{e:#}").contains("on mainnet"), "{e:#}");
        }
        let mut no_key = lend(kc, kc, kc);
        no_key.key = None;
        let default = serde_json::from_str::<KeySource>(sealed).unwrap();
        let e = crate::keeper::connect(&no_key, &net, &default)
            .err()
            .unwrap();
        assert!(format!("{e:#}").contains("on mainnet"), "{e:#}");
    }

    #[test]
    fn the_enclave_keys_config_and_reply() {
        let cfg: EnclaveKeys = crate::config::parse_json(
            r#"{"http": {"listen": "0.0.0.0:47500", "key": {"env": "KEELER_HTTP_KEY"}, "allow_remote": true},
              "dstack": "/var/run/dstack.sock",
              "keepers": ["/keys/primary.sealed", "/keys/standby.sealed"],
              "pool": "/keys/pool.sealed", "admin": "/keys/admin.sealed"}"#,
        )
        .unwrap();
        assert_eq!(cfg.keepers.len(), 2);
        assert_eq!(cfg.admin, Path::new("/keys/admin.sealed"));
        let (k1, k2, pool, admin) = (
            Keypair::new(),
            Keypair::new(),
            Keypair::new(),
            Keypair::new(),
        );
        let keys = Keys(
            reply(
                &[k1.insecure_clone(), k2.insecure_clone()],
                &pool,
                &admin,
                "{\"x\":1}",
            )
            .unwrap(),
        );
        let (status, v) = keys.lend("GET", "/lend/enclave-keys?n=1", b"", false);
        assert_eq!(status, 200);
        assert_eq!(
            v,
            json!({
                "keepers": [k1.pubkey().to_string(), k2.pubkey().to_string()],
                "poolViewing": crate::deploy::viewing_pubkey_hex(&pool).unwrap(),
                "admin": admin.pubkey().to_string(),
                "appCompose": "{\"x\":1}",
            })
        );
        assert_eq!(v["poolViewing"].as_str().unwrap().len(), 66);
        assert_eq!(keys.lend("POST", "/lend/enclave-keys", b"", false).0, 404);
        assert_eq!(keys.lend("GET", "/lend/pools", b"", false).0, 404);
        assert!(crate::dealer::Api::now(&keys).unwrap() > 1_700_000_000);
    }
}
