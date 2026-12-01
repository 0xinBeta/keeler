//! Keeper attestation (`docs/lend-api.md`, "Attestation"): the keeper asks the
//! dstack guest agent for an Intel TDX quote whose `report_data` binds the
//! caller's nonce to the program, the keeper key and the pool viewing key, and
//! `keeler attest-check` verifies such a quote against Intel's root and the
//! values pinned in `deploy/phala`.
use std::{
    collections::BTreeMap,
    io::{ErrorKind, Read, Write},
    os::unix::net::UnixStream,
    path::{Path, PathBuf},
    sync::OnceLock,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

use anyhow::{anyhow, bail, ensure, Context, Result};
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256, Sha384, Sha512};
use solana_address::Address;
use solana_keypair::Keypair;
use solana_signer::Signer;

use crate::lend_auth::{hex_bytes, to_hex};

pub const PLATFORM: &str = "dstack-tdx";
pub(crate) const AGENT_DEADLINE: Duration = Duration::from_secs(20);
const AGENT_POLL: Duration = Duration::from_secs(1);
const MAX_AGENT_REPLY: usize = 1 << 20;
const RUNTIME_EVENT: u32 = 0x0800_0001;
const REQUIRED_PINS: [&str; 4] = [
    "app-id",
    "os-image-hash",
    "key-provider",
    "storage-encrypted",
];
const RETRIES: u32 = 3;

/// `lend.attestation`: where the keeper's evidence comes from.
#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Source {
    /// The dstack guest agent's unix socket.
    pub dstack: PathBuf,
}

/// `SHA-512("keeler-keeper-attest-v1" ‖ nonce ‖ program ‖ keeper ‖ pool
/// viewing key)`: the quote's `report_data`.
pub fn binding(
    nonce: &[u8; 32],
    program: &Address,
    keeper: &Address,
    pool_viewing: &[u8; 33],
) -> [u8; 64] {
    Sha512::new()
        .chain_update(b"keeler-keeper-attest-v1")
        .chain_update(nonce)
        .chain_update(program.as_array())
        .chain_update(keeper.as_array())
        .chain_update(pool_viewing)
        .finalize()
        .into()
}

/// What the keeper key signs: `"keeler-keeper-attest-sig-v1" ‖ binding`.
pub fn signed_bytes(binding: &[u8; 64]) -> Vec<u8> {
    [b"keeler-keeper-attest-sig-v1".as_slice(), binding].concat()
}

fn lower_hex(s: &str) -> Option<Vec<u8>> {
    s.bytes()
        .all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'))
        .then(|| crate::keeper::unhex(s).ok())
        .flatten()
}

pub(crate) fn agent_request(method: &str, path: &str, body: &str) -> String {
    format!(
        "{method} {path} HTTP/1.1\r\nHost: dstack\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
        body.len()
    )
}

fn complete_200_body(reply: &[u8], peer_closed: bool) -> Result<Option<&[u8]>> {
    let Some(end) = reply.windows(4).position(|w| w == b"\r\n\r\n") else {
        ensure!(!peer_closed, "the guest agent's reply has no head");
        return Ok(None);
    };
    let head = std::str::from_utf8(&reply[..end])?;
    let mut lines = head.split("\r\n");
    let status = lines.next().unwrap_or_default();
    ensure!(
        status.starts_with("HTTP/1.") && status.split(' ').nth(1) == Some("200"),
        "the guest agent answered {status}"
    );
    let mut length = None;
    for line in lines {
        let (name, value) = line.split_once(':').context("a bad header")?;
        match name.trim().to_ascii_lowercase().as_str() {
            "transfer-encoding" => bail!("the guest agent's reply is chunked"),
            "content-length" => length = Some(value.trim().parse::<usize>()?),
            _ => {}
        }
    }
    let body = &reply[end + 4..];
    match length {
        Some(n) if body.len() >= n => Ok(Some(&body[..n])),
        Some(_) if peer_closed => bail!("the guest agent's reply is cut short"),
        None if peer_closed => Ok(Some(body)),
        _ => Ok(None),
    }
}

pub(crate) fn agent(socket: &Path, request: &str, until: Instant) -> Result<Vec<u8>> {
    let left = || {
        let d = until.saturating_duration_since(Instant::now());
        ensure!(!d.is_zero(), "the guest agent took too long");
        Ok(d)
    };
    let mut s = UnixStream::connect(socket)?;
    s.set_write_timeout(Some(left()?))?;
    s.set_read_timeout(Some(left()?.min(AGENT_POLL)))?;
    s.write_all(request.as_bytes())?;
    let mut reply = Vec::new();
    let mut buf = [0; 16 * 1024];
    loop {
        left()?;
        let n = match s.read(&mut buf) {
            Err(e) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) => continue,
            n => n?,
        };
        reply.extend_from_slice(&buf[..n]);
        ensure!(
            reply.len() <= MAX_AGENT_REPLY,
            "the guest agent's reply is over 1 MiB"
        );
        if let Some(body) = complete_200_body(&reply, n == 0)? {
            return Ok(body.to_vec());
        }
    }
}

#[derive(Deserialize)]
struct QuoteReply {
    quote: String,
    event_log: String,
    vm_config: String,
}

#[derive(Deserialize)]
struct InfoReply {
    tcb_info: String,
}

#[derive(Deserialize)]
struct TcbInfo {
    app_compose: String,
}

/// The app-compose text the guest agent at `socket` reports in `Info`.
pub(crate) fn app_compose(socket: &Path, until: Instant) -> Result<String> {
    let info: InfoReply =
        serde_json::from_slice(&agent(socket, &agent_request("GET", "/Info", ""), until)?)
            .context("Info")?;
    let tcb: TcbInfo = serde_json::from_str(&info.tcb_info).context("Info tcb_info")?;
    Ok(tcb.app_compose)
}

/// The `/lend/attestation` reply for `nonce`, from the guest agent at
/// `socket`. `compose` keeps the app-compose text after the first read.
pub fn evidence(
    socket: &Path,
    compose: &OnceLock<String>,
    nonce: &[u8; 32],
    program: &Address,
    signer: &Keypair,
) -> Result<Value> {
    let until = Instant::now() + AGENT_DEADLINE;
    let keeper = signer.pubkey();
    let b = binding(nonce, program, &keeper, &keeler_lend::POOL_VIEWING);
    let ask = json!({ "report_data": to_hex(&b) }).to_string();
    let q: QuoteReply = serde_json::from_slice(&agent(
        socket,
        &agent_request("POST", "/GetQuote", &ask),
        until,
    )?)
    .context("GetQuote")?;
    let app_compose = match compose.get() {
        Some(c) => c,
        None => {
            let text = app_compose(socket, until)?;
            compose.get_or_init(|| text)
        }
    };
    Ok(json!({
        "platform": PLATFORM,
        "keeper": keeper.to_string(),
        "quote": q.quote,
        "eventLog": q.event_log,
        "vmConfig": q.vm_config,
        "appCompose": app_compose,
        "signature": to_hex(signer.sign_message(&signed_bytes(&b)).as_ref()),
    }))
}

/// `attestation.json`: the values a keeper's quote must show. Hex is
/// lowercase; `events` maps an RTMR3 event name to its payload.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Expected {
    pub mrtd: String,
    pub rtmr0: String,
    pub rtmr1: String,
    pub rtmr2: String,
    pub events: BTreeMap<String, String>,
    pub tcb_status: Vec<String>,
}

/// What `keeler attest-check` reads from its directory.
pub struct Pins {
    pub expected: Expected,
    pub app_compose: Vec<u8>,
    pub docker_compose: Vec<u8>,
}

impl Pins {
    pub fn load(dir: &Path) -> Result<Self> {
        let read = |name: &str| {
            let p = dir.join(name);
            std::fs::read(&p).with_context(|| format!("read {}", p.display()))
        };
        let expected: Expected =
            serde_json::from_slice(&read("attestation.json")?).context("attestation.json")?;
        for (name, v) in [
            ("mrtd", &expected.mrtd),
            ("rtmr0", &expected.rtmr0),
            ("rtmr1", &expected.rtmr1),
            ("rtmr2", &expected.rtmr2),
        ] {
            ensure!(
                v.len() == 96 && lower_hex(v).is_some(),
                "attestation.json: {name} must be 96 lowercase hex characters"
            );
        }
        for name in REQUIRED_PINS {
            ensure!(
                expected.events.contains_key(name),
                "attestation.json: events must pin {name}"
            );
        }
        ensure!(
            expected.events.values().all(|p| lower_hex(p).is_some()),
            "attestation.json: event payloads must be lowercase hex"
        );
        ensure!(
            !expected.tcb_status.is_empty(),
            "attestation.json: tcb_status must list the accepted statuses"
        );
        Ok(Self {
            expected,
            app_compose: read("app-compose.json")?,
            docker_compose: read("docker-compose.yml")?,
        })
    }
}

/// The site's `/api/lend/attestation` reply.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Reply {
    pub platform: String,
    pub keeper: String,
    pub quote: String,
    pub event_log: String,
    pub vm_config: String,
    pub app_compose: String,
    pub signature: String,
}

/// The fields of a quote that verified.
pub struct Measured {
    pub status: String,
    pub advisory_ids: Vec<String>,
    pub td_attributes: [u8; 8],
    pub mrtd: [u8; 48],
    pub rtmr: [[u8; 48]; 4],
    pub report_data: [u8; 64],
}

/// One check: its name, whether it passed, the value read.
pub type Line = (String, bool, String);

fn event_digest(name: &str, payload: &[u8]) -> [u8; 48] {
    Sha384::new()
        .chain_update(RUNTIME_EVENT.to_le_bytes())
        .chain_update(b":")
        .chain_update(name)
        .chain_update(b":")
        .chain_update(payload)
        .finalize()
        .into()
}

fn extend(rtmr: &[u8; 48], digest: &[u8; 48]) -> [u8; 48] {
    Sha384::new()
        .chain_update(rtmr)
        .chain_update(digest)
        .finalize()
        .into()
}

type Events = Vec<(String, Vec<u8>)>;

fn replay_rtmr3(log: &str) -> Result<([u8; 48], Events), String> {
    let entries: Vec<Value> =
        serde_json::from_str(log).map_err(|e| format!("the event log is not a JSON array: {e}"))?;
    let mut rtmr = [0; 48];
    let mut events = Vec::new();
    let mut ready = false;
    for e in entries.iter().filter(|e| e["imr"] == 3) {
        let name = e["event"].as_str().ok_or("an event without a name")?;
        if ready {
            return Err(format!("{name} comes after system-ready"));
        }
        if e.get("version").is_some_and(|v| *v != 1) {
            return Err(format!(
                "{name}: event log format {} is not checked",
                e["version"]
            ));
        }
        if e["event_type"] != RUNTIME_EVENT {
            return Err(format!("{name}: event type {}", e["event_type"]));
        }
        if name.contains(':') {
            return Err(format!("{name}: a name with ':'"));
        }
        let payload = e["event_payload"]
            .as_str()
            .and_then(lower_hex)
            .ok_or_else(|| format!("{name}: payload is not lowercase hex"))?;
        let digest = event_digest(name, &payload);
        if e["digest"].as_str() != Some(to_hex(&digest).as_str()) {
            return Err(format!("{name}: the stated digest is not the payload's"));
        }
        rtmr = extend(&rtmr, &digest);
        ready = name == "system-ready";
        events.push((name.to_owned(), payload));
    }
    if !ready {
        return Err("no system-ready event".into());
    }
    Ok((rtmr, events))
}

fn payloads(events: &Events, name: &str) -> Vec<String> {
    events
        .iter()
        .filter(|(n, _)| n == name)
        .map(|(_, p)| to_hex(p))
        .collect()
}

/// Every check of one keeper's reply to `nonce` whose quote verified as `m`.
pub fn check(asked: &Address, nonce: &[u8; 32], r: &Reply, m: &Measured, pins: &Pins) -> Vec<Line> {
    let e = &pins.expected;
    let mut out: Vec<Line> = Vec::new();
    let mut line = |name: &str, ok: bool, value: String| out.push((name.to_owned(), ok, value));
    line("platform", r.platform == PLATFORM, r.platform.clone());
    line("keeper", r.keeper == asked.to_string(), r.keeper.clone());
    line(
        "tcb status",
        e.tcb_status.contains(&m.status),
        format!("{} advisories [{}]", m.status, m.advisory_ids.join(", ")),
    );
    line(
        "not debug",
        m.td_attributes[0] & 0x01 == 0,
        format!("td_attributes {}", to_hex(&m.td_attributes)),
    );
    let b = binding(nonce, &keeler_lend::ID, asked, &keeler_lend::POOL_VIEWING);
    line("report_data", m.report_data == b, to_hex(&m.report_data));
    let signed = hex_bytes::<64>(&r.signature)
        .is_some_and(|sig| crate::lend_auth::verify(asked, &signed_bytes(&b), &sig));
    line("signature", signed, r.signature.clone());
    for (name, got, want) in [
        ("mrtd", &m.mrtd, &e.mrtd),
        ("rtmr0", &m.rtmr[0], &e.rtmr0),
        ("rtmr1", &m.rtmr[1], &e.rtmr1),
        ("rtmr2", &m.rtmr[2], &e.rtmr2),
    ] {
        line(name, to_hex(got) == *want, to_hex(got));
    }
    let events = match replay_rtmr3(&r.event_log) {
        Ok((rtmr3, events)) => {
            line("rtmr3", rtmr3 == m.rtmr[3], to_hex(&m.rtmr[3]));
            events
        }
        Err(why) => {
            line("rtmr3", false, why);
            Vec::new()
        }
    };
    for (name, want) in &e.events {
        let got = payloads(&events, name);
        line(name, got == [want.clone()], got.join(" "));
    }
    line(
        "instance-id",
        true,
        payloads(&events, "instance-id").join(" "),
    );
    line(
        "app-compose",
        r.app_compose.as_bytes() == pins.app_compose,
        format!("{} bytes", r.app_compose.len()),
    );
    let hash = to_hex(&Sha256::digest(r.app_compose.as_bytes()));
    let compose_hash = payloads(&events, "compose-hash");
    line(
        "compose-hash",
        compose_hash == [hash],
        compose_hash.join(" "),
    );
    let embedded = serde_json::from_slice::<Value>(&pins.app_compose)
        .ok()
        .and_then(|v| v["docker_compose_file"].as_str().map(str::to_owned));
    line(
        "docker-compose",
        embedded.as_deref().map(str::as_bytes) == Some(pins.docker_compose.as_slice()),
        format!("{} bytes", pins.docker_compose.len()),
    );
    out
}

fn verify_quote_with_intel_pcs_now(quote: &[u8]) -> Result<Measured> {
    use dcap_qvl::collateral::{CollateralClient, INTEL_PCS_URL};
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?;
    let collateral = rt.block_on(async {
        CollateralClient::with_default_http(INTEL_PCS_URL)?
            .fetch(quote)
            .await
    })?;
    let now = SystemTime::now().duration_since(UNIX_EPOCH)?.as_secs();
    let v = dcap_qvl::verify::verify(quote, &collateral, now)?;
    let td = v.report.as_td10().context("not a TD quote")?;
    Ok(Measured {
        status: v.status,
        advisory_ids: v.advisory_ids,
        td_attributes: td.td_attributes,
        mrtd: td.mr_td,
        rtmr: [td.rt_mr0, td.rt_mr1, td.rt_mr2, td.rt_mr3],
        report_data: td.report_data,
    })
}

fn retry_wait(status: reqwest::StatusCode) -> Option<Duration> {
    match status {
        reqwest::StatusCode::TOO_MANY_REQUESTS => Some(Duration::from_secs(20)),
        reqwest::StatusCode::SERVICE_UNAVAILABLE => Some(Duration::from_secs(5)),
        _ => None,
    }
}

fn fetch(
    client: &reqwest::blocking::Client,
    site: &str,
    keeper: &Address,
    nonce: &[u8; 32],
) -> Result<Reply> {
    let url = format!(
        "{}/api/lend/attestation?keeper={keeper}&nonce={}",
        site.trim_end_matches('/'),
        to_hex(nonce)
    );
    let mut retries = 0;
    loop {
        let r = client.get(&url).send()?;
        let status = r.status();
        if let Some(wait) = retry_wait(status).filter(|_| retries < RETRIES) {
            retries += 1;
            std::thread::sleep(wait);
            continue;
        }
        let text = r.text()?;
        ensure!(
            status.is_success(),
            "the site answered {status}: {}",
            text.chars().take(200).collect::<String>()
        );
        return serde_json::from_str(&text).context("the reply's shape");
    }
}

/// `keeler attest-check <site> <dir>`: checks every compiled keeper's
/// attestation through the site against the pins in `dir`.
pub fn check_site(site: &str, dir: &Path) -> Result<()> {
    let pins = Pins::load(dir)?;
    let keepers: Vec<String> = keeler_lend::KEEPERS
        .iter()
        .map(Address::to_string)
        .collect();
    println!("program {}", keeler_lend::ID);
    println!("keepers {}", keepers.join(" "));
    println!("pool viewing key {}", to_hex(&keeler_lend::POOL_VIEWING));
    let client = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(60))
        .build()?;
    check_each(keeler_lend::KEEPERS, |keeper, nonce| {
        let r = fetch(&client, site, keeper, nonce)?;
        let quote = lower_hex(&r.quote).context("the quote is not lowercase hex")?;
        let m = verify_quote_with_intel_pcs_now(&quote).context("quote verification")?;
        let mut lines = vec![("quote".to_owned(), true, "verified".to_owned())];
        lines.extend(check(keeper, nonce, &r, &m, &pins));
        Ok(lines)
    })
}

fn check_each(
    keepers: &[Address],
    mut check_one: impl FnMut(&Address, &[u8; 32]) -> Result<Vec<Line>>,
) -> Result<()> {
    let mut failed = 0;
    for keeper in keepers {
        let mut nonce = [0; 32];
        getrandom::getrandom(&mut nonce).map_err(|e| anyhow!("randomness: {e}"))?;
        let lines = check_one(keeper, &nonce);
        let lines = lines.unwrap_or_else(|e| vec![("quote".to_owned(), false, format!("{e:#}"))]);
        for (name, ok, value) in lines {
            println!(
                "{keeper} {name}: {} {value}",
                if ok { "ok" } else { "FAIL" }
            );
            failed += usize::from(!ok);
        }
    }
    ensure!(failed == 0, "{failed} attestation checks failed");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_binding_vector() {
        let mut viewing = [4; 33];
        viewing[0] = 2;
        let b = binding(
            &[1; 32],
            &Address::new_from_array([2; 32]),
            &Address::new_from_array([3; 32]),
            &viewing,
        );
        assert_eq!(
            to_hex(&b),
            "a3e1760a2e10610ae66deca5494b6839b3731afcd8e3407d2327ed2bdf5a4d144e1a0eb96da9e6dc6db1325a09ea24b84696a742fe68a70ef316d902dc78e34f"
        );
        let signed = signed_bytes(&b);
        assert_eq!(&signed[..27], b"keeler-keeper-attest-sig-v1");
        assert_eq!(&signed[27..], &b);
    }

    #[test]
    fn agent_replies_need_a_200_and_no_chunks() {
        let ok = b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}extra";
        assert_eq!(complete_200_body(ok, false).unwrap(), Some(&b"{}"[..]));
        let open = b"HTTP/1.1 200 OK\r\n\r\n{\"a\"";
        assert_eq!(complete_200_body(open, false).unwrap(), None);
        assert_eq!(complete_200_body(open, true).unwrap(), Some(&b"{\"a\""[..]));
        let short = b"HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\n{}";
        assert_eq!(complete_200_body(short, false).unwrap(), None);
        assert!(complete_200_body(short, true).is_err());
        assert!(complete_200_body(
            b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n",
            false
        )
        .is_err());
        assert!(
            complete_200_body(b"HTTP/1.1 500 Oops\r\nContent-Length: 0\r\n\r\n", false).is_err()
        );
        assert!(complete_200_body(b"HTTP/1.1 200 OK", true).is_err());
    }

    fn stub_agent(name: &str, reply: Vec<u8>) -> PathBuf {
        let socket =
            std::env::temp_dir().join(format!("keeler-attest-{}-{name}.sock", std::process::id()));
        let _ = std::fs::remove_file(&socket);
        let listener = std::os::unix::net::UnixListener::bind(&socket).unwrap();
        std::thread::spawn(move || {
            let (mut s, _) = listener.accept().unwrap();
            let _ = s.write_all(&reply);
            std::thread::sleep(Duration::from_secs(5));
        });
        socket
    }

    #[test]
    fn a_silent_agent_errors_at_the_deadline() {
        let socket = stub_agent("silent", Vec::new());
        let start = Instant::now();
        let e = agent(
            &socket,
            "GET /Info HTTP/1.1\r\n\r\n",
            start + Duration::from_millis(300),
        );
        let took = start.elapsed();
        assert!(e.is_err());
        assert!(
            took >= Duration::from_millis(300) && took < Duration::from_millis(900),
            "{took:?}"
        );
        std::fs::remove_file(&socket).unwrap();
    }

    #[test]
    fn an_agent_reply_over_the_cap_is_refused() {
        let mut reply = format!(
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n",
            2 * MAX_AGENT_REPLY
        )
        .into_bytes();
        reply.resize(2 * MAX_AGENT_REPLY, b'x');
        let socket = stub_agent("big", reply);
        let e = agent(
            &socket,
            "GET /Info HTTP/1.1\r\n\r\n",
            Instant::now() + AGENT_DEADLINE,
        );
        assert!(format!("{:#}", e.unwrap_err()).contains("over 1 MiB"));
        std::fs::remove_file(&socket).unwrap();
    }

    #[test]
    fn any_failed_line_fails_the_check() {
        let keepers = [
            Address::new_from_array([1; 32]),
            Address::new_from_array([2; 32]),
        ];
        let line = |ok| ("x".to_owned(), ok, String::new());
        assert!(check_each(&keepers, |_, _| Ok(vec![line(true), line(true)])).is_ok());
        assert!(check_each(&keepers, |k, _| Ok(vec![
            line(true),
            line(*k != keepers[1])
        ]))
        .is_err());
        assert!(check_each(&keepers, |k, _| if *k == keepers[0] {
            bail!("down")
        } else {
            Ok(vec![line(true)])
        })
        .is_err());
    }

    #[test]
    fn the_checker_retries_429_and_503_only() {
        use reqwest::StatusCode;
        assert_eq!(
            retry_wait(StatusCode::TOO_MANY_REQUESTS),
            Some(Duration::from_secs(20))
        );
        assert_eq!(
            retry_wait(StatusCode::SERVICE_UNAVAILABLE),
            Some(Duration::from_secs(5))
        );
        for s in [
            StatusCode::OK,
            StatusCode::BAD_REQUEST,
            StatusCode::NOT_FOUND,
            StatusCode::BAD_GATEWAY,
        ] {
            assert_eq!(retry_wait(s), None);
        }
    }

    const COMPOSE: &str = "services:\n  keeper:\n    image: keeler\n";

    fn entry(name: &str, payload: &[u8]) -> Value {
        json!({
            "imr": 3,
            "event_type": RUNTIME_EVENT,
            "digest": to_hex(&event_digest(name, payload)),
            "event": name,
            "event_payload": to_hex(payload),
        })
    }

    struct Fx {
        keeper: Keypair,
        nonce: [u8; 32],
        reply: Reply,
        measured: Measured,
        pins: Pins,
        events: Vec<Value>,
    }

    impl Fx {
        fn new() -> Self {
            let keeper = Keypair::new();
            let nonce = [9; 32];
            let app_compose =
                json!({ "docker_compose_file": COMPOSE, "name": "keeler" }).to_string();
            let hash = Sha256::digest(app_compose.as_bytes());
            let events = vec![
                json!({ "imr": 0, "event_type": 1, "digest": "00", "event": "", "event_payload": "" }),
                entry("system-preparing", b""),
                entry("app-id", &[0xe9; 20]),
                entry("compose-hash", &hash),
                entry("instance-id", &[0x11; 20]),
                entry("boot-mr-done", b""),
                entry("os-image-hash", &[0x47; 32]),
                entry("key-provider", b"{\"name\":\"kms\"}"),
                entry("storage-encrypted", b"1"),
                entry("system-ready", b""),
            ];
            let b = binding(
                &nonce,
                &keeler_lend::ID,
                &keeper.pubkey(),
                &keeler_lend::POOL_VIEWING,
            );
            let reply = Reply {
                platform: PLATFORM.into(),
                keeper: keeper.pubkey().to_string(),
                quote: String::new(),
                event_log: String::new(),
                vm_config: "{}".into(),
                app_compose: app_compose.clone(),
                signature: to_hex(keeper.sign_message(&signed_bytes(&b)).as_ref()),
            };
            let measured = Measured {
                status: "UpToDate".into(),
                advisory_ids: vec![],
                td_attributes: [0; 8],
                mrtd: [0xa0; 48],
                rtmr: [[0xa1; 48], [0xa2; 48], [0xa3; 48], [0; 48]],
                report_data: b,
            };
            let expected = Expected {
                mrtd: to_hex(&[0xa0; 48]),
                rtmr0: to_hex(&[0xa1; 48]),
                rtmr1: to_hex(&[0xa2; 48]),
                rtmr2: to_hex(&[0xa3; 48]),
                events: [
                    ("app-id", to_hex(&[0xe9; 20])),
                    ("os-image-hash", to_hex(&[0x47; 32])),
                    ("key-provider", to_hex(b"{\"name\":\"kms\"}")),
                    ("storage-encrypted", "31".into()),
                ]
                .into_iter()
                .map(|(k, v)| (k.to_owned(), v))
                .collect(),
                tcb_status: vec!["UpToDate".into()],
            };
            let mut fx = Self {
                keeper,
                nonce,
                reply,
                measured,
                pins: Pins {
                    expected,
                    app_compose: app_compose.into_bytes(),
                    docker_compose: COMPOSE.as_bytes().to_vec(),
                },
                events,
            };
            fx.seal();
            fx
        }

        fn seal(&mut self) {
            self.reply.event_log = Value::Array(self.events.clone()).to_string();
            self.measured.rtmr[3] = self
                .events
                .iter()
                .filter(|e| e["imr"] == 3)
                .fold([0; 48], |r, e| {
                    extend(&r, &hex_bytes(e["digest"].as_str().unwrap()).unwrap())
                });
        }

        fn failed(&self) -> Vec<String> {
            check(
                &self.keeper.pubkey(),
                &self.nonce,
                &self.reply,
                &self.measured,
                &self.pins,
            )
            .into_iter()
            .filter(|(_, ok, _)| !ok)
            .map(|(name, _, _)| name)
            .collect()
        }
    }

    const REPLAY_FAILS: &[&str] = &[
        "rtmr3",
        "app-id",
        "key-provider",
        "os-image-hash",
        "storage-encrypted",
        "compose-hash",
    ];

    fn fails(change: impl FnOnce(&mut Fx), want: &[&str]) {
        let mut fx = Fx::new();
        change(&mut fx);
        assert_eq!(fx.failed(), want);
    }

    #[test]
    fn a_good_reply_passes_every_check() {
        let fx = Fx::new();
        let lines = check(
            &fx.keeper.pubkey(),
            &fx.nonce,
            &fx.reply,
            &fx.measured,
            &fx.pins,
        );
        assert!(lines.iter().all(|(_, ok, _)| *ok), "{lines:?}");
        assert!(lines
            .iter()
            .any(|(n, _, v)| n == "instance-id" && *v == to_hex(&[0x11; 20])));
    }

    #[test]
    fn each_rule_fails_on_its_own() {
        fails(|f| f.measured.rtmr[3][0] ^= 1, &["rtmr3"]);
        fails(
            |f| {
                let dup = f.events[3].clone();
                f.events.insert(4, dup);
                f.seal();
            },
            &["compose-hash"],
        );
        fails(
            |f| {
                f.events.push(entry("app-id", &[0xe9; 20]));
                f.seal();
            },
            REPLAY_FAILS,
        );
        fails(
            |f| {
                f.events[1] = entry("system:preparing", b"");
                f.seal();
            },
            REPLAY_FAILS,
        );
        fails(
            |f| {
                f.events[1]["event_type"] = json!(1);
                f.seal();
            },
            REPLAY_FAILS,
        );
        fails(
            |f| {
                f.events[1]["version"] = json!(2);
                f.seal();
            },
            REPLAY_FAILS,
        );
        fails(
            |f| {
                f.events[2]["event_payload"] = json!(to_hex(&[0xe8; 20]));
                f.seal();
            },
            REPLAY_FAILS,
        );
        fails(
            |f| {
                f.events.pop();
                f.seal();
            },
            REPLAY_FAILS,
        );
        fails(|f| f.measured.report_data[63] ^= 1, &["report_data"]);
        fails(|f| f.nonce[0] ^= 1, &["report_data", "signature"]);
        fails(
            |f| f.reply.signature = to_hex(f.keeper.sign_message(b"other").as_ref()),
            &["signature"],
        );
        fails(
            |f| f.reply.keeper = Keypair::new().pubkey().to_string(),
            &["keeper"],
        );
        fails(|f| f.reply.platform = "aws-nitro".into(), &["platform"]);
        fails(|f| f.pins.docker_compose.push(b'\n'), &["docker-compose"]);
        fails(|f| f.pins.app_compose.push(b' '), &["app-compose"]);
        fails(|f| f.measured.mrtd[0] ^= 1, &["mrtd"]);
        fails(|f| f.measured.rtmr[0][47] ^= 1, &["rtmr0"]);
        fails(|f| f.measured.rtmr[1][0] ^= 1, &["rtmr1"]);
        fails(|f| f.measured.rtmr[2][0] ^= 1, &["rtmr2"]);
        for name in [
            "app-id",
            "os-image-hash",
            "key-provider",
            "storage-encrypted",
        ] {
            fails(
                |f| {
                    let mut p = lower_hex(&f.pins.expected.events[name]).unwrap();
                    p[0] ^= 1;
                    f.pins.expected.events.insert(name.into(), to_hex(&p));
                },
                &[name],
            );
        }
        fails(|f| f.measured.td_attributes[0] = 1, &["not debug"]);
        fails(|f| f.measured.status = "OutOfDate".into(), &["tcb status"]);
    }

    #[test]
    fn pins_refuse_a_missing_value() {
        let dir = std::env::temp_dir().join(format!("keeler-attest-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("app-compose.json"), "{}").unwrap();
        std::fs::write(dir.join("docker-compose.yml"), COMPOSE).unwrap();
        let fx = Fx::new();
        let e = &fx.pins.expected;
        let good = json!({
            "mrtd": e.mrtd, "rtmr0": e.rtmr0, "rtmr1": e.rtmr1, "rtmr2": e.rtmr2,
            "events": e.events, "tcb_status": e.tcb_status,
        });
        let load = |v: &Value| {
            std::fs::write(dir.join("attestation.json"), v.to_string()).unwrap();
            Pins::load(&dir)
        };
        assert!(load(&good).is_ok());
        let mut v = good.clone();
        v.as_object_mut().unwrap().remove("rtmr2");
        assert!(load(&v).is_err());
        let mut v = good.clone();
        v["mrtd"] = json!("");
        assert!(load(&v).is_err());
        for pin in [
            "app-id",
            "os-image-hash",
            "key-provider",
            "storage-encrypted",
        ] {
            let mut v = good.clone();
            v["events"].as_object_mut().unwrap().remove(pin);
            assert!(load(&v).is_err(), "{pin}");
        }
        let mut v = good.clone();
        v["tcb_status"] = json!([]);
        assert!(load(&v).is_err());
        let mut v = good;
        v["compose_hash"] = json!("00");
        assert!(load(&v).is_err());
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
