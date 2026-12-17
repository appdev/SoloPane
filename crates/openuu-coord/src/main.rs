use std::collections::HashMap;
use std::env;
use std::net::{IpAddr, SocketAddr};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use axum::extract::{ConnectInfo, Path, State};
use axum::http::{HeaderMap, StatusCode};
use axum::routing::{get, post};
use axum::{Json, Router};
use ring::signature::{UnparsedPublicKey, ED25519};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use tokio::sync::RwLock;
use tracing::{info, warn};

const MAX_TICKET_LEN: usize = 8192;
const MAX_CLOCK_SKEW_MS: u64 = 10 * 60 * 1000; // 10 minutes
const ONLINE_TTL_MS: u64 = 20 * 60 * 1000; // 20 minutes (covers 5m heartbeats with multi-drop tolerance)
const STALE_EVICT_MS: u64 = 30 * 24 * 3600 * 1000; // 30 days
const MAX_BATCH_ITEMS: usize = 32;
const PERSIST_FLUSH_INTERVAL_SECS: u64 = 5;

const MAX_CODE_PIN_FAILURES: u32 = 5; // Per target 9-digit code: 5 wrong PINs -> 5m PIN freeze (returns identical 401!)
const MAX_IP_RESOLVE_FAILURES: u32 = 20; // Per client IP (CGNAT-friendly): 20 failed lookups -> 5m IP 429 lockout
const FAIL_WINDOW_MS: u64 = 5 * 60 * 1000; // 5 minutes
const LOCKOUT_MS: u64 = 5 * 60 * 1000; // 5 minutes

const UNIFIED_ERR_MSG: &str = "设备代码不存在或访问密码错误";
const RATE_LIMIT_MSG: &str = "尝试次数过多，请稍后再试";

#[derive(Debug, Clone, Serialize, Deserialize)]
struct StoredDeviceRecord {
    #[serde(skip)]
    punch: Arc<std::sync::Mutex<PunchInbox>>,
    device_code: String,
    device_id: String,
    device_name: String,
    endpoint_id: String,
    pubkey_hex: String,
    #[serde(default)]
    pin_proof_hex: String,
    ticket: String,
    updated_at_ms: u64,
}

#[derive(Default, Serialize, Deserialize)]
struct PersistedStore {
    by_code: HashMap<String, StoredDeviceRecord>,
    by_pubkey: HashMap<String, String>,
}

#[derive(Default, Clone)]
struct RateLimitEntry {
    fail_count: u32,
    window_start_ms: u64,
    locked_until_ms: u64,
}

struct AppState {
    store: RwLock<PersistedStore>,
    rate_limits: RwLock<HashMap<String, RateLimitEntry>>,
    data_path: Option<PathBuf>,
    dirty: AtomicBool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct CoordRegisterReq {
    device_code: String,
    device_id: String,
    device_name: String,
    endpoint_id: String,
    pubkey_hex: String,
    #[serde(default)]
    pin_proof_hex: String,
    ticket: String,
    timestamp_ms: u64,
    signature_hex: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct CoordRegisterResp {
    ok: bool,
    assigned_code: String,
    message: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct CoordResolveResp {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    punch_token: Option<String>,
    found: bool,
    device_code: String,
    device_id: String,
    device_name: String,
    endpoint_id: String,
    ticket: String,
    updated_at_ms: u64,
    online: bool,
    #[serde(default)]
    error: String,
    #[serde(default)]
    message: String,
}

fn unified_auth_error() -> (StatusCode, Json<CoordResolveResp>) {
    (
        StatusCode::UNAUTHORIZED,
        Json(CoordResolveResp {
            punch_token: None,
            found: false,
            device_code: String::new(),
            device_id: String::new(),
            device_name: String::new(),
            endpoint_id: String::new(),
            ticket: String::new(),
            updated_at_ms: 0,
            online: false,
            error: "invalid_code_or_pin".into(),
            message: UNIFIED_ERR_MSG.into(),
        }),
    )
}

fn rate_limited_error() -> (StatusCode, Json<CoordResolveResp>) {
    (
        StatusCode::TOO_MANY_REQUESTS,
        Json(CoordResolveResp {
            punch_token: None,
            found: false,
            device_code: String::new(),
            device_id: String::new(),
            device_name: String::new(),
            endpoint_id: String::new(),
            ticket: String::new(),
            updated_at_ms: 0,
            online: false,
            error: "rate_limited".into(),
            message: RATE_LIMIT_MSG.into(),
        }),
    )
}

fn now_epoch_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn normalize_code(raw: &str) -> String {
    let trimmed = raw.trim();
    if !trimmed
        .chars()
        .all(|c| c.is_ascii_digit() || c == ' ' || c == '-')
    {
        return String::new();
    }
    trimmed.chars().filter(|c| c.is_ascii_digit()).collect()
}

fn normalize_hex64(raw: &str) -> String {
    let clean = raw.trim().to_ascii_lowercase();
    if clean.len() == 64 && clean.chars().all(|c| c.is_ascii_hexdigit()) {
        clean
    } else {
        String::new()
    }
}

fn constant_time_eq(a: &str, b: &str) -> bool {
    if a.len() != b.len() || a.is_empty() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.as_bytes().iter().zip(b.as_bytes().iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

fn client_ip_key(headers: &HeaderMap) -> String {
    headers
        .get("cf-connecting-ip")
        .or_else(|| headers.get("x-forwarded-for"))
        .and_then(|v| v.to_str().ok())
        .map(|s| s.split(',').next().unwrap_or("local").trim().to_string())
        .unwrap_or_else(|| "local".to_string())
}

async fn is_key_locked(state: &AppState, rl_key: &str, now: u64) -> bool {
    let rl = state.rate_limits.read().await;
    rl.get(rl_key)
        .map(|e| e.locked_until_ms > now)
        .unwrap_or(false)
}

async fn record_key_failure(
    state: &AppState,
    rl_key: &str,
    delta: u32,
    threshold: u32,
    now: u64,
) -> bool {
    if delta == 0 {
        return false;
    }
    let mut rl = state.rate_limits.write().await;
    let entry = rl.entry(rl_key.to_string()).or_default();
    if now.saturating_sub(entry.window_start_ms) > FAIL_WINDOW_MS {
        entry.fail_count = 0;
        entry.window_start_ms = now;
        entry.locked_until_ms = 0;
    }
    entry.fail_count = entry.fail_count.saturating_add(delta);
    if entry.fail_count >= threshold {
        entry.locked_until_ms = entry.locked_until_ms.max(now + LOCKOUT_MS);
    }
    entry.locked_until_ms > now
}

async fn clear_key_failure(state: &AppState, rl_key: &str) {
    state.rate_limits.write().await.remove(rl_key);
}

async fn flush_store_if_dirty(state: &AppState) {
    let Some(path) = &state.data_path else {
        return;
    };
    if !state.dirty.swap(false, Ordering::AcqRel) {
        return;
    }
    let snapshot_bytes = {
        let store = state.store.read().await;
        serde_json::to_vec(&*store)
    };
    let Ok(bytes) = snapshot_bytes else {
        state.dirty.store(true, Ordering::Release);
        return;
    };
    if let Some(parent) = path.parent() {
        let _ = tokio::fs::create_dir_all(parent).await;
    }
    let tmp_path = path.with_extension("json.tmp");
    if let Err(e) = tokio::fs::write(&tmp_path, bytes).await {
        warn!("Failed to write snapshot temp file: {e}");
        state.dirty.store(true, Ordering::Release);
        return;
    }
    if let Err(e) = tokio::fs::rename(&tmp_path, path).await {
        warn!("Failed to rename snapshot temp file: {e}");
        state.dirty.store(true, Ordering::Release);
    }
}

fn derive_device_code(pubkey_bytes: &[u8]) -> u64 {
    let mut hasher = Sha256::new();
    hasher.update(b"openuu-device-code-v1:");
    hasher.update(pubkey_bytes);
    let digest = hasher.finalize();
    let num = u64::from_be_bytes([
        digest[0], digest[1], digest[2], digest[3], digest[4], digest[5], digest[6], digest[7],
    ]);
    100_000_000 + (num % 900_000_000)
}

fn build_signing_message_v1(
    device_code: &str,
    endpoint_id: &str,
    ticket: &str,
    timestamp_ms: u64,
) -> Vec<u8> {
    format!("openuu-coord-v1:{device_code}:{endpoint_id}:{ticket}:{timestamp_ms}").into_bytes()
}

fn build_signing_message_v2(
    device_code: &str,
    endpoint_id: &str,
    ticket: &str,
    timestamp_ms: u64,
    pin_proof_hex: &str,
) -> Vec<u8> {
    format!("openuu-coord-v2:{device_code}:{endpoint_id}:{ticket}:{timestamp_ms}:{pin_proof_hex}")
        .into_bytes()
}

async fn health_handler() -> Json<serde_json::Value> {
    Json(serde_json::json!({
        "status": "ok",
        "service": "openuu-coord",
    }))
}

async fn register_handler(
    State(state): State<Arc<AppState>>,
    Json(req): Json<CoordRegisterReq>,
) -> (StatusCode, Json<CoordRegisterResp>) {
    let norm_code = normalize_code(&req.device_code);
    if norm_code.len() != 9 {
        return (
            StatusCode::BAD_REQUEST,
            Json(CoordRegisterResp {
                ok: false,
                assigned_code: String::new(),
                message: "device_code must be 9 digits".into(),
            }),
        );
    }
    if req.ticket.is_empty() || req.ticket.len() > MAX_TICKET_LEN {
        return (
            StatusCode::BAD_REQUEST,
            Json(CoordRegisterResp {
                ok: false,
                assigned_code: String::new(),
                message: "invalid ticket length".into(),
            }),
        );
    }

    let now = now_epoch_ms();
    if now.abs_diff(req.timestamp_ms) > MAX_CLOCK_SKEW_MS {
        return (
            StatusCode::UNAUTHORIZED,
            Json(CoordRegisterResp {
                ok: false,
                assigned_code: String::new(),
                message: "timestamp out of 10-minute window".into(),
            }),
        );
    }

    let Ok(pubkey_bytes) = hex::decode(req.pubkey_hex.trim()) else {
        return (
            StatusCode::BAD_REQUEST,
            Json(CoordRegisterResp {
                ok: false,
                assigned_code: String::new(),
                message: "invalid pubkey_hex".into(),
            }),
        );
    };
    if pubkey_bytes.len() != 32 {
        return (
            StatusCode::BAD_REQUEST,
            Json(CoordRegisterResp {
                ok: false,
                assigned_code: String::new(),
                message: "Ed25519 pubkey must be 32 bytes".into(),
            }),
        );
    }
    let Ok(sig_bytes) = hex::decode(req.signature_hex.trim()) else {
        return (
            StatusCode::BAD_REQUEST,
            Json(CoordRegisterResp {
                ok: false,
                assigned_code: String::new(),
                message: "invalid signature_hex".into(),
            }),
        );
    };

    let pin_proof_hex = normalize_hex64(&req.pin_proof_hex);
    let verifier = UnparsedPublicKey::new(&ED25519, &pubkey_bytes);
    let msg_v2 = build_signing_message_v2(
        &norm_code,
        &req.endpoint_id,
        &req.ticket,
        req.timestamp_ms,
        &pin_proof_hex,
    );
    let msg_v1 =
        build_signing_message_v1(&norm_code, &req.endpoint_id, &req.ticket, req.timestamp_ms);

    let sig_ok = (!pin_proof_hex.is_empty() && verifier.verify(&msg_v2, &sig_bytes).is_ok())
        || verifier.verify(&msg_v1, &sig_bytes).is_ok();
    if !sig_ok {
        warn!("Rejected invalid Ed25519 signature for code={norm_code}");
        return (
            StatusCode::UNAUTHORIZED,
            Json(CoordRegisterResp {
                ok: false,
                assigned_code: String::new(),
                message: "Ed25519 signature verification failed".into(),
            }),
        );
    }

    let canonical_pk = hex::encode(&pubkey_bytes);
    let base_code_num = derive_device_code(&pubkey_bytes);

    let assigned_code = {
        let mut store = state.store.write().await;
        let preferred_code = store
            .by_pubkey
            .get(&canonical_pk)
            .cloned()
            .unwrap_or_else(|| format!("{base_code_num:09}"));

        let mut chosen_code = None;
        let candidates = std::iter::once(preferred_code).chain((0..64u64).map(|offset| {
            let num = 100_000_000 + ((base_code_num - 100_000_000 + offset) % 900_000_000);
            format!("{num:09}")
        }));

        for cand in candidates {
            match store.by_code.get(&cand) {
                None => {
                    chosen_code = Some(cand);
                    break;
                }
                Some(existing)
                    if existing.pubkey_hex == canonical_pk
                        || now.saturating_sub(existing.updated_at_ms) > STALE_EVICT_MS =>
                {
                    chosen_code = Some(cand);
                    break;
                }
                Some(_) => continue,
            }
        }

        let Some(final_code) = chosen_code else {
            return (
                StatusCode::CONFLICT,
                Json(CoordRegisterResp {
                    ok: false,
                    assigned_code: String::new(),
                    message: "unable to allocate collision-free 9-digit code".into(),
                }),
            );
        };

        let record = StoredDeviceRecord {
            punch: store
                .by_code
                .get(&final_code)
                .filter(|r| r.pubkey_hex == canonical_pk && r.pin_proof_hex == pin_proof_hex)
                .map(|r| r.punch.clone())
                .unwrap_or_default(),
            device_code: final_code.clone(),
            device_id: req.device_id.chars().take(128).collect(),
            device_name: req.device_name.chars().take(128).collect(),
            endpoint_id: req.endpoint_id,
            pubkey_hex: canonical_pk.clone(),
            pin_proof_hex,
            ticket: req.ticket,
            updated_at_ms: now,
        };
        store.by_code.insert(final_code.clone(), record);
        store.by_pubkey.insert(canonical_pk, final_code.clone());
        final_code
    };

    state.dirty.store(true, Ordering::Release);

    (
        StatusCode::OK,
        Json(CoordRegisterResp {
            ok: true,
            assigned_code,
            message: "registered".into(),
        }),
    )
}

async fn resolve_handler(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Path(raw_code): Path<String>,
) -> (StatusCode, Json<CoordResolveResp>) {
    let now = now_epoch_ms();
    let ip_key = format!("ip:{}", client_ip_key(&headers));
    if is_key_locked(&state, &ip_key, now).await {
        return rate_limited_error();
    }

    let code = normalize_code(&raw_code);
    let provided_proof = headers
        .get("x-openuu-pin-proof")
        .and_then(|v| v.to_str().ok())
        .map(normalize_hex64)
        .unwrap_or_default();

    if code.len() != 9 || provided_proof.is_empty() {
        let locked = record_key_failure(&state, &ip_key, 1, MAX_IP_RESOLVE_FAILURES, now).await;
        return if locked {
            rate_limited_error()
        } else {
            unified_auth_error()
        };
    }

    let code_key = format!("code:{code}");
    let code_pin_frozen = is_key_locked(&state, &code_key, now).await;

    let matched = {
        let store = state.store.read().await;
        store.by_code.get(&code).cloned()
    };

    if let Some(rec) = matched {
        let online = now.saturating_sub(rec.updated_at_ms) <= ONLINE_TTL_MS;
        let stored_proof = normalize_hex64(&rec.pin_proof_hex);
        // If remote Host is on an older build without `pin_proof_hex`, allow resolve and verify PIN during QUIC Hello.
        let proof_ok = !code_pin_frozen
            && (stored_proof.is_empty() || constant_time_eq(&stored_proof, &provided_proof));
        if online && proof_ok {
            clear_key_failure(&state, &code_key).await;
            return (
                StatusCode::OK,
                Json(CoordResolveResp {
                    punch_token: punch_token(&rec, !stored_proof.is_empty()),
                    found: true,
                    device_code: rec.device_code,
                    device_id: rec.device_id,
                    device_name: rec.device_name,
                    endpoint_id: rec.endpoint_id,
                    ticket: rec.ticket,
                    updated_at_ms: rec.updated_at_ms,
                    online: true,
                    error: String::new(),
                    message: String::new(),
                }),
            );
        }
        if !proof_ok {
            record_key_failure(&state, &code_key, 1, MAX_CODE_PIN_FAILURES, now).await;
        }
    }

    // Exact same response whether code does not exist, host is offline, PIN proof is wrong, or code PIN is frozen!
    let locked = record_key_failure(&state, &ip_key, 1, MAX_IP_RESOLVE_FAILURES, now).await;
    if locked {
        rate_limited_error()
    } else {
        unified_auth_error()
    }
}

async fn resolve_endpoint_handler(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Path(raw_ep): Path<String>,
) -> (StatusCode, Json<CoordResolveResp>) {
    let now = now_epoch_ms();
    let ip_key = format!("ip:{}", client_ip_key(&headers));
    if is_key_locked(&state, &ip_key, now).await {
        return rate_limited_error();
    }

    let ep_id = normalize_hex64(&raw_ep);
    if ep_id.is_empty() {
        return unified_auth_error();
    }

    let store = state.store.read().await;
    let found_rec = store
        .by_code
        .values()
        .find(|r| r.endpoint_id.eq_ignore_ascii_case(&ep_id));
    if let Some(rec) = found_rec {
        if now.saturating_sub(rec.updated_at_ms) <= ONLINE_TTL_MS {
            return (
                StatusCode::OK,
                Json(CoordResolveResp {
                    punch_token: punch_token(rec, false),
                    found: true,
                    device_code: rec.device_code.clone(),
                    device_id: rec.device_id.clone(),
                    device_name: rec.device_name.clone(),
                    endpoint_id: rec.endpoint_id.clone(),
                    ticket: rec.ticket.clone(),
                    updated_at_ms: rec.updated_at_ms,
                    online: true,
                    error: String::new(),
                    message: String::new(),
                }),
            );
        }
    }
    unified_auth_error()
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct BatchProbeQueryItem {
    id: String,
    #[serde(default)]
    endpoint_id: String,
    #[serde(default)]
    device_code: String,
    #[serde(default)]
    pin_proof_hex: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct CoordResolveBatchReq {
    #[serde(default)]
    queries: Vec<BatchProbeQueryItem>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct BatchProbeResultItem {
    id: String,
    found: bool,
    online: bool,
    device_name: String,
    device_id: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct CoordResolveBatchResp {
    items: Vec<BatchProbeResultItem>,
}

async fn resolve_batch_handler(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Json(req): Json<CoordResolveBatchReq>,
) -> Result<Json<CoordResolveBatchResp>, (StatusCode, Json<CoordResolveResp>)> {
    let now = now_epoch_ms();
    let ip_key = format!("ip:{}", client_ip_key(&headers));
    if is_key_locked(&state, &ip_key, now).await {
        return Err(rate_limited_error());
    }

    let mut auth_failures = 0u32;
    let mut items = Vec::new();
    {
        let store = state.store.read().await;
        for q in req.queries.into_iter().take(MAX_BATCH_ITEMS) {
            let ep = normalize_hex64(&q.endpoint_id);
            let code = normalize_code(&q.device_code);
            let proof = normalize_hex64(&q.pin_proof_hex);

            if !ep.is_empty() {
                if let Some(rec) = store
                    .by_code
                    .values()
                    .find(|r| r.endpoint_id.eq_ignore_ascii_case(&ep))
                {
                    let online = now.saturating_sub(rec.updated_at_ms) <= ONLINE_TTL_MS;
                    items.push(BatchProbeResultItem {
                        id: q.id,
                        found: online,
                        online,
                        device_name: if online {
                            rec.device_name.clone()
                        } else {
                            String::new()
                        },
                        device_id: if online {
                            rec.device_id.clone()
                        } else {
                            String::new()
                        },
                    });
                    continue;
                }
            } else if code.len() == 9 && !proof.is_empty() {
                if let Some(rec) = store.by_code.get(&code) {
                    if constant_time_eq(&normalize_hex64(&rec.pin_proof_hex), &proof) {
                        let online = now.saturating_sub(rec.updated_at_ms) <= ONLINE_TTL_MS;
                        items.push(BatchProbeResultItem {
                            id: q.id,
                            found: online,
                            online,
                            device_name: if online {
                                rec.device_name.clone()
                            } else {
                                String::new()
                            },
                            device_id: if online {
                                rec.device_id.clone()
                            } else {
                                String::new()
                            },
                        });
                        continue;
                    }
                    auth_failures += 1;
                }
            }

            items.push(BatchProbeResultItem {
                id: q.id,
                found: false,
                online: false,
                device_name: String::new(),
                device_id: String::new(),
            });
        }
    }

    if auth_failures > 0 {
        let locked =
            record_key_failure(&state, &ip_key, auth_failures, MAX_IP_RESOLVE_FAILURES, now).await;
        if locked {
            return Err(rate_limited_error());
        }
    }

    Ok(Json(CoordResolveBatchResp { items }))
}

// One short-lived capability per successful lookup. None of these addresses,
// signatures or tokens are included in the persistent device store.
#[derive(Debug, Default)]
struct PunchInbox {
    pending: Option<tokio::sync::oneshot::Sender<PunchHint>>,
    tokens: Vec<(String, u64, bool)>,
    last_poll: u64,
}

#[derive(Debug, Deserialize, Serialize)]
struct PunchHint {
    addr: SocketAddr,
    client: String,
    signature: String,
    token: String,
    #[serde(default, skip_deserializing)]
    pin_verified: bool,
}

fn punch_token(rec: &StoredDeviceRecord, pin_verified: bool) -> Option<String> {
    use ring::rand::{SecureRandom, SystemRandom};
    let mut inbox = rec.punch.lock().ok()?;
    if inbox.pending.as_ref()?.is_closed() {
        return None;
    }
    let mut nonce = [0; 16];
    SystemRandom::new().fill(&mut nonce).ok()?;
    let token = hex::encode(nonce);
    if inbox.tokens.len() >= 8 {
        inbox.tokens.remove(0);
    }
    inbox
        .tokens
        .push((token.clone(), now_epoch_ms(), pin_verified));
    Some(token)
}

#[derive(Deserialize)]
struct PunchPoll {
    code: String,
    timestamp_ms: u64,
    signature: String,
}

async fn punch_poll(
    State(state): State<Arc<AppState>>,
    Json(req): Json<PunchPoll>,
) -> Result<Json<Option<PunchHint>>, StatusCode> {
    let denied = StatusCode::UNAUTHORIZED;
    let now = now_epoch_ms();
    let rec = state
        .store
        .read()
        .await
        .by_code
        .get(&req.code)
        .cloned()
        .ok_or(denied)?;
    if now.abs_diff(req.timestamp_ms) > MAX_CLOCK_SKEW_MS
        || now.saturating_sub(rec.updated_at_ms) > ONLINE_TTL_MS
        || rec.pubkey_hex != rec.endpoint_id
    {
        return Err(denied);
    }
    let pk = hex::decode(&rec.pubkey_hex).map_err(|_| denied)?;
    let sig = hex::decode(req.signature).map_err(|_| denied)?;
    let msg = format!("openuu-poll-v1:{}:{}", req.code, req.timestamp_ms);
    UnparsedPublicKey::new(&ED25519, pk)
        .verify(msg.as_bytes(), &sig)
        .map_err(|_| denied)?;
    let (tx, rx) = tokio::sync::oneshot::channel();
    {
        let mut inbox = rec.punch.lock().map_err(|_| denied)?;
        if req.timestamp_ms <= inbox.last_poll {
            return Err(denied);
        }
        inbox.last_poll = req.timestamp_ms;
        inbox.pending = Some(tx);
    }
    Ok(Json(
        tokio::time::timeout(Duration::from_secs(50), rx)
            .await
            .ok()
            .and_then(Result::ok),
    ))
}

// Loopback or OPENUU_COORD_TRUSTED_PROXY_IP must append the TCP source to XFF.
// Enable OPENUU_COORD_TRUST_CF_CONNECTING_IP=1 only if that proxy authenticates
// Cloudflare traffic and strips client-supplied CF-Connecting-IP headers.
fn punch_source(
    peer: IpAddr,
    headers: &HeaderMap,
    proxy: Option<IpAddr>,
    trust_cf: bool,
) -> Option<IpAddr> {
    let peer = peer.to_canonical();
    if !peer.is_loopback() && Some(peer) != proxy.map(|ip| ip.to_canonical()) {
        return Some(peer);
    }
    if trust_cf {
        let mut values = headers.get_all("cf-connecting-ip").iter();
        if let Some(value) = values.next() {
            if values.next().is_some() {
                return None;
            }
            return Some(
                value
                    .to_str()
                    .ok()?
                    .trim()
                    .parse::<IpAddr>()
                    .ok()?
                    .to_canonical(),
            );
        }
    }
    // Single trusted hop. Never walk left into client input on a malformed suffix.
    let last = headers
        .get_all("x-forwarded-for")
        .iter()
        .last()?
        .to_str()
        .ok()?;
    let source = last.rsplit(',').next()?.trim().parse::<IpAddr>().ok()?;
    Some(source.to_canonical())
}

async fn punch_send(
    State(state): State<Arc<AppState>>,
    ConnectInfo(peer): ConnectInfo<SocketAddr>,
    headers: HeaderMap,
    Path(code): Path<String>,
    Json(mut hint): Json<PunchHint>,
) -> StatusCode {
    let proxy = env::var("OPENUU_COORD_TRUSTED_PROXY_IP")
        .ok()
        .and_then(|ip| ip.parse().ok());
    let trust_cf = env::var("OPENUU_COORD_TRUST_CF_CONNECTING_IP").as_deref() == Ok("1");
    if Some(hint.addr.ip()) == punch_source(peer.ip(), &headers, proxy, trust_cf)
        && hint.addr.port() >= 1024
        && hint.client.len() == 64
        && hint.signature.len() == 128
        && hint.token.len() == 32
    {
        let store = state.store.read().await;
        if let Some(rec) = store.by_code.get(&code) {
            if let Ok(mut inbox) = rec.punch.lock() {
                let now = now_epoch_ms();
                if let Some(i) = inbox.tokens.iter().position(|(t, at, _)| {
                    now.abs_diff(*at) <= 5000 && constant_time_eq(t, &hint.token)
                }) {
                    hint.pin_verified = inbox.tokens.remove(i).2;
                    if let Some(tx) = inbox.pending.take() {
                        let _ = tx.send(hint);
                    }
                }
            }
        }
    }
    StatusCode::NO_CONTENT
}

fn build_router(state: Arc<AppState>) -> Router {
    Router::new()
        .route("/health", get(health_handler))
        .route("/v1/register", post(register_handler))
        .route("/v1/punch/poll", post(punch_poll))
        .route("/v1/punch/{code}", post(punch_send))
        .route("/v1/resolve-batch", post(resolve_batch_handler))
        .route("/v1/resolve-endpoint/{ep}", get(resolve_endpoint_handler))
        .route("/v1/resolve/{code}", get(resolve_handler))
        .with_state(state)
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    tracing_subscriber::fmt()
        .with_env_filter(
            env::var("RUST_LOG").unwrap_or_else(|_| "info,openuu_coord=debug".to_string()),
        )
        .init();

    let bind_str = env::var("OPENUU_COORD_BIND").unwrap_or_else(|_| "0.0.0.0:8787".to_string());
    let data_file =
        env::var("OPENUU_COORD_DATA").unwrap_or_else(|_| "./data/devices.json".to_string());
    let data_path = PathBuf::from(&data_file);

    let initial_store = if data_path.exists() {
        let raw = tokio::fs::read(&data_path).await?;
        serde_json::from_slice::<PersistedStore>(&raw).unwrap_or_default()
    } else {
        PersistedStore::default()
    };

    info!(
        "Loaded {} device records from {}",
        initial_store.by_code.len(),
        data_path.display()
    );

    let state = Arc::new(AppState {
        store: RwLock::new(initial_store),
        rate_limits: RwLock::new(HashMap::new()),
        data_path: Some(data_path),
        dirty: AtomicBool::new(false),
    });

    // Single background persister avoids concurrent `.tmp` file races on burst heartbeats
    let persist_state = Arc::clone(&state);
    tokio::spawn(async move {
        let mut interval = tokio::time::interval(Duration::from_secs(PERSIST_FLUSH_INTERVAL_SECS));
        interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
        loop {
            interval.tick().await;
            flush_store_if_dirty(&persist_state).await;
        }
    });

    let app = build_router(Arc::clone(&state));
    let addr: SocketAddr = bind_str.parse()?;
    let listener = tokio::net::TcpListener::bind(addr).await?;
    let shutdown = Arc::clone(&state);
    info!("OpenUU Coordination Server listening on http://{addr}");
    axum::serve(
        listener,
        app.into_make_service_with_connect_info::<SocketAddr>(),
    )
    .with_graceful_shutdown(async move {
        let ctrl_c = async {
            let _ = tokio::signal::ctrl_c().await;
        };
        #[cfg(unix)]
        let terminate = async {
            if let Ok(mut sig) =
                tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
            {
                sig.recv().await;
            }
        };
        #[cfg(not(unix))]
        let terminate = std::future::pending::<()>();
        tokio::select! {
            _ = ctrl_c => {},
            _ = terminate => {},
        }
        // Release outstanding long polls before waiting for HTTP shutdown.
        for rec in shutdown.store.read().await.by_code.values() {
            if let Ok(mut inbox) = rec.punch.lock() {
                inbox.pending.take();
            }
        }
    })
    .await?;
    flush_store_if_dirty(&state).await;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use ring::rand::SystemRandom;
    use ring::signature::{Ed25519KeyPair, KeyPair};

    fn test_pin_proof(code: &str, pin: &str) -> String {
        let mut h = Sha256::new();
        h.update(format!("openuu-pin-proof-v1:{code}:{pin}").as_bytes());
        hex::encode(h.finalize())
    }

    async fn registered_host() -> (Arc<AppState>, Ed25519KeyPair, CoordRegisterReq) {
        let state = Arc::new(AppState {
            store: RwLock::new(PersistedStore::default()),
            rate_limits: RwLock::new(HashMap::new()),
            data_path: None,
            dirty: AtomicBool::new(false),
        });

        let rng = SystemRandom::new();
        let pkcs8_a = Ed25519KeyPair::generate_pkcs8(&rng).unwrap();
        let kp_a = Ed25519KeyPair::from_pkcs8(pkcs8_a.as_ref()).unwrap();
        let pub_a = kp_a.public_key().as_ref();
        let code_a = format!("{:09}", derive_device_code(pub_a));
        let ts = now_epoch_ms();
        let ticket_a = "openuu://eyJ2IjoxfQ";
        let ep_a = hex::encode(pub_a);
        let pin_proof = test_pin_proof(&code_a, "889900");
        let msg = build_signing_message_v2(&code_a, &ep_a, ticket_a, ts, &pin_proof);
        let sig_a = hex::encode(kp_a.sign(&msg).as_ref());

        // 1. Valid registration succeeds
        let req = CoordRegisterReq {
            device_code: code_a,
            device_id: "dev-a".into(),
            device_name: "Studio-Mac".into(),
            endpoint_id: ep_a,
            pubkey_hex: hex::encode(pub_a),
            pin_proof_hex: pin_proof,
            ticket: ticket_a.into(),
            timestamp_ms: ts,
            signature_hex: sig_a,
        };
        let (status, Json(resp)) = register_handler(State(state.clone()), Json(req.clone())).await;
        assert_eq!(status, StatusCode::OK);
        assert!(resp.ok);
        (state, kp_a, req)
    }

    #[test]
    fn punch_source_trusts_only_the_last_hop_and_opted_in_cf() {
        let ip = |s: &str| s.parse::<IpAddr>().unwrap();
        let local = ip("::ffff:127.0.0.1");
        let proxy = Some(ip("::ffff:10.0.0.2"));
        let real = ip("8.8.4.4");
        let cf = ip("1.1.1.1");
        let mut headers = HeaderMap::new();
        headers.insert("cf-connecting-ip", "1.1.1.1".parse().unwrap());
        assert_eq!(punch_source(local, &headers, None, false), None);
        headers.insert(
            "x-forwarded-for",
            "8.8.8.8, ::ffff:8.8.4.4".parse().unwrap(),
        );
        assert_eq!(punch_source(local, &headers, None, false), Some(real));
        assert_eq!(
            punch_source(ip("10.0.0.2"), &headers, proxy, false),
            Some(real)
        );
        assert_eq!(
            punch_source(ip("10.0.0.2"), &headers, proxy, true),
            Some(cf)
        );
        let direct = ip("9.9.9.9");
        assert_eq!(
            punch_source(ip("::ffff:9.9.9.9"), &headers, proxy, true),
            Some(direct)
        );
        headers.append("x-forwarded-for", "9.9.9.9".parse().unwrap());
        assert_eq!(punch_source(local, &headers, None, false), Some(direct));
        for invalid in ["8.8.8.8,", "8.8.8.8, invalid"] {
            headers.insert("x-forwarded-for", invalid.parse().unwrap());
            assert_eq!(punch_source(local, &headers, None, false), None);
        }
        headers.append("cf-connecting-ip", "8.8.8.8".parse().unwrap());
        assert_eq!(punch_source(local, &headers, None, true), None);
    }

    fn arm(rec: &StoredDeviceRecord) -> tokio::sync::oneshot::Receiver<PunchHint> {
        let (tx, rx) = tokio::sync::oneshot::channel();
        rec.punch.lock().unwrap().pending = Some(tx);
        rx
    }

    async fn submit(state: &Arc<AppState>, code: &str, token: &str) {
        let hint: PunchHint = serde_json::from_value(serde_json::json!({
            "addr": "8.8.8.8:55000", "client": "a".repeat(64),
            "signature": "0".repeat(128), "token": token, "pin_verified": true,
        }))
        .unwrap();
        assert!(!hint.pin_verified);
        punch_send(
            State(state.clone()),
            ConnectInfo("8.8.8.8:443".parse().unwrap()),
            HeaderMap::new(),
            Path(code.to_owned()),
            Json(hint),
        )
        .await;
    }

    #[tokio::test]
    async fn endpoint_lookup_cannot_claim_pin_or_replay_a_token() {
        let (state, _, req) = registered_host().await;
        let rec = state.store.read().await.by_code[&req.device_code].clone();
        let mut rx = arm(&rec);
        let (_, Json(resp)) = resolve_endpoint_handler(
            State(state.clone()),
            HeaderMap::new(),
            Path(req.endpoint_id),
        )
        .await;
        let token = resp.punch_token.unwrap();
        submit(&state, &rec.device_code, &token).await;
        assert!(!rx.try_recv().unwrap().pin_verified);
        let mut next = arm(&rec);
        submit(&state, &rec.device_code, &token).await;
        assert!(matches!(
            next.try_recv(),
            Err(tokio::sync::oneshot::error::TryRecvError::Empty)
        ));
        let expired = punch_token(&rec, true).unwrap();
        rec.punch.lock().unwrap().tokens[0].1 = now_epoch_ms() - 5001;
        submit(&state, &rec.device_code, &expired).await;
        assert!(matches!(
            next.try_recv(),
            Err(tokio::sync::oneshot::error::TryRecvError::Empty)
        ));
    }

    #[tokio::test]
    async fn punch_evicts_oldest_and_pin_rotation_invalidates_remaining_tokens() {
        let (state, key, mut req) = registered_host().await;
        let rec = state.store.read().await.by_code[&req.device_code].clone();
        let _rx = arm(&rec);
        let issued: Vec<_> = (0..9).map(|_| punch_token(&rec, true).unwrap()).collect();
        {
            let inbox = rec.punch.lock().unwrap();
            assert_eq!(inbox.tokens.len(), 8);
            assert!(inbox.tokens.iter().map(|t| &t.0).eq(&issued[1..]));
        }
        submit(&state, &rec.device_code, &issued[1]).await;
        let _next = arm(&rec);
        for _ in 0..2 {
            punch_token(&rec, true).unwrap();
        }
        assert_eq!(rec.punch.lock().unwrap().tokens[0].0, issued[3]);
        req.pin_proof_hex = test_pin_proof(&req.device_code, "119988");
        let msg = build_signing_message_v2(
            &req.device_code,
            &req.endpoint_id,
            &req.ticket,
            req.timestamp_ms,
            &req.pin_proof_hex,
        );
        req.signature_hex = hex::encode(key.sign(&msg).as_ref());
        let (status, _) = register_handler(State(state.clone()), Json(req)).await;
        assert_eq!(status, StatusCode::OK);
        let next = state.store.read().await.by_code[&rec.device_code].clone();
        let mut rx = arm(&next);
        submit(&state, &rec.device_code, &issued[8]).await;
        assert!(matches!(
            rx.try_recv(),
            Err(tokio::sync::oneshot::error::TryRecvError::Empty)
        ));
    }

    #[tokio::test]
    async fn anti_enumeration_identical_response_and_rate_limit() {
        let (state, kp_a, req) = registered_host().await;
        let code_a = req.device_code;
        let pin_proof = req.pin_proof_hex;
        let ticket_a = req.ticket;
        let ep_a = req.endpoint_id;
        let ts = req.timestamp_ms;

        // 2. Non-existent code AND existing code with wrong PIN MUST return byte-for-byte identical 401 response!
        let mut wrong_pin_headers = HeaderMap::new();
        wrong_pin_headers.insert(
            "x-openuu-pin-proof",
            test_pin_proof(&code_a, "000000").parse().unwrap(),
        );
        let (st_wrong_pin, Json(body_wrong_pin)) = resolve_handler(
            State(Arc::clone(&state)),
            wrong_pin_headers,
            Path(code_a.clone()),
        )
        .await;

        let fake_code = if code_a == "123456789" {
            "987654321"
        } else {
            "123456789"
        };
        let mut fake_code_headers = HeaderMap::new();
        fake_code_headers.insert(
            "x-openuu-pin-proof",
            test_pin_proof(fake_code, "000000").parse().unwrap(),
        );
        let (st_missing_code, Json(body_missing_code)) = resolve_handler(
            State(Arc::clone(&state)),
            fake_code_headers,
            Path(fake_code.to_string()),
        )
        .await;

        assert_eq!(st_wrong_pin, StatusCode::UNAUTHORIZED);
        assert_eq!(st_missing_code, StatusCode::UNAUTHORIZED);
        assert_eq!(body_wrong_pin, body_missing_code);
        assert_eq!(body_wrong_pin.message, UNIFIED_ERR_MSG);
        assert!(body_wrong_pin.ticket.is_empty());

        // 3. Valid PIN proof succeeds and resets failure count
        let mut ok_headers = HeaderMap::new();
        ok_headers.insert("x-openuu-pin-proof", pin_proof.parse().unwrap());
        let (st_ok, Json(body_ok)) = resolve_handler(
            State(Arc::clone(&state)),
            ok_headers.clone(),
            Path(code_a.clone()),
        )
        .await;
        assert_eq!(st_ok, StatusCode::OK);
        assert!(body_ok.found);
        assert_eq!(body_ok.ticket, ticket_a);
        assert!(body_ok.punch_token.is_none(), "legacy host is not polling");

        let poll = |signature| PunchPoll {
            code: code_a.clone(),
            timestamp_ms: ts,
            signature,
        };
        let invalid = punch_poll(State(state.clone()), Json(poll(String::new()))).await;
        assert_eq!(invalid.unwrap_err(), StatusCode::UNAUTHORIZED);
        let sig = kp_a.sign(format!("openuu-poll-v1:{code_a}:{ts}").as_bytes());
        let req = poll(hex::encode(sig.as_ref()));
        let receive = punch_poll(State(state.clone()), Json(req));
        tokio::pin!(receive);
        tokio::select! {
            biased;
            _ = &mut receive => panic!("poll ended before a hint was submitted"),
            _ = tokio::task::yield_now() => {}
        }
        for timestamp_ms in [ts, ts - 1] {
            let signed = kp_a.sign(format!("openuu-poll-v1:{code_a}:{timestamp_ms}").as_bytes());
            let replay = PunchPoll {
                code: code_a.clone(),
                timestamp_ms,
                signature: hex::encode(signed.as_ref()),
            };
            let result = tokio::time::timeout(
                Duration::from_secs(1),
                punch_poll(State(state.clone()), Json(replay)),
            )
            .await
            .unwrap();
            assert_eq!(result.unwrap_err(), StatusCode::UNAUTHORIZED);
        }
        let (_, Json(resolved)) = resolve_handler(
            State(state.clone()),
            ok_headers.clone(),
            Path(code_a.clone()),
        )
        .await;
        let token = resolved.punch_token.unwrap();
        let send = |source: &str, headers| {
            punch_send(
                State(state.clone()),
                ConnectInfo(source.parse().unwrap()),
                headers,
                Path(code_a.clone()),
                Json(PunchHint {
                    addr: "8.8.8.8:55000".parse().unwrap(),
                    client: ep_a.clone(),
                    signature: "0".repeat(128),
                    token: token.clone(),
                    pin_verified: false,
                }),
            )
        };
        send("8.8.4.4:9999", HeaderMap::new()).await;
        let mut spoofed = HeaderMap::new();
        spoofed.insert("x-forwarded-for", "8.8.8.8, 8.8.4.4".parse().unwrap());
        send("[::ffff:127.0.0.1]:9999", spoofed).await;
        assert!(state.store.read().await.by_code[&code_a]
            .punch
            .lock()
            .unwrap()
            .pending
            .is_some());
        send("8.8.8.8:9999", HeaderMap::new()).await;
        let hint = tokio::time::timeout(Duration::from_secs(1), receive)
            .await
            .unwrap()
            .unwrap()
            .0
            .unwrap();
        assert!(hint.pin_verified);
        let store = state.store.read().await;
        let rec = &store.by_code[&code_a];
        assert!(rec.punch.lock().unwrap().tokens.is_empty());
        assert!(!serde_json::to_string(rec).unwrap().contains(&token));
        drop(store);

        // 4. 5 consecutive wrong PINs freeze the target code (still returning identical 401!)
        for i in 1..=5 {
            let mut bad_h = HeaderMap::new();
            bad_h.insert(
                "x-openuu-pin-proof",
                test_pin_proof(&code_a, &format!("bad{i}")).parse().unwrap(),
            );
            let (st, _) =
                resolve_handler(State(Arc::clone(&state)), bad_h, Path(code_a.clone())).await;
            assert_eq!(st, StatusCode::UNAUTHORIZED);
        }
        // Even the real PIN is frozen (401) until lockout expires
        let (st_frozen, _) =
            resolve_handler(State(Arc::clone(&state)), ok_headers, Path(code_a.clone())).await;
        assert_eq!(st_frozen, StatusCode::UNAUTHORIZED);

        // 5. 20 total failures from the same IP trigger 429 lockout (we already had 2 + 5 + 1 = 8 failures)
        for i in 1..=12 {
            let mut bad_h = HeaderMap::new();
            bad_h.insert(
                "x-openuu-pin-proof",
                test_pin_proof(fake_code, &format!("ipbad{i}")).parse().unwrap(),
            );
            let (st, _) =
                resolve_handler(State(Arc::clone(&state)), bad_h, Path(fake_code.to_string()))
                    .await;
            if i < 12 {
                assert_eq!(st, StatusCode::UNAUTHORIZED);
            } else {
                assert_eq!(st, StatusCode::TOO_MANY_REQUESTS);
            }
        }
    }
}
