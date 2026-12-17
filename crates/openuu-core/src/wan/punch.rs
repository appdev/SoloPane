//! Optional coordination hints. Neither a hint nor a probe opens an OpenUU
//! stream. Pairing and the authenticated winning transport are unchanged.
use super::*;
use tokio::time::timeout;

#[derive(Serialize, Deserialize)]
struct Hint {
    token: String,
    client: String,
    signature: String,
    addr: SocketAddr,
    #[serde(default, skip_serializing)]
    pin_verified: bool,
}

fn public(addr: SocketAddr) -> bool {
    addr.port() >= 1024 && addr_priority(addr.ip()) <= 1 && addr.ip() == addr.ip().to_canonical()
}

fn message(host: PublicKey, token: &str, addr: SocketAddr) -> String {
    format!("openuu-punch-v1:{host}:{token}:{addr}")
}

impl Hint {
    fn verified(&self, identity: &DeviceIdentity) -> Option<PublicKey> {
        if !public(self.addr) || self.token.len() != 32 || self.signature.len() != 128 {
            return None;
        }
        let client = PublicKey::from_str(&self.client).ok()?;
        if !self.pin_verified
            && !identity
                .trusted_peers
                .values()
                .any(|p| p.allow_inbound && p.endpoint_id == self.client)
        {
            return None;
        }
        let sig = iroh::Signature::from_bytes(&hex::decode(&self.signature).ok()?.try_into().ok()?);
        let msg = message(identity.iroh_secret.public(), &self.token, self.addr);
        client.verify(msg.as_bytes(), &sig).ok()?;
        Some(client)
    }
}

// Iroh 1.7 owns the UDP sockets and exposes no raw send. A single short
// QUIC Initial on an unsupported ALPN warms the actual port without Hello.
async fn probe(ep: &Endpoint, peer: PublicKey, addr: SocketAddr) {
    let target = EndpointAddr::from_parts(peer, [TransportAddr::Ip(addr)]);
    if let Ok(Ok(conn)) = timeout(
        Duration::from_millis(100),
        ep.connect(target, b"openuu-punch/1"),
    )
    .await
    {
        conn.close(0u32.into(), b"probe");
    }
}

pub(crate) async fn announce(
    identity: &DeviceIdentity,
    ep: &Endpoint,
    host: &EndpointAddr,
    code: &str,
    token: &str,
    measured: Option<SocketAddr>,
) {
    if token.len() != 32 || code.len() != 9 || !code.bytes().all(|c| c.is_ascii_digit()) {
        return;
    }
    let cfg = &identity.wan_config;
    let Ok(http) = build_http_client(cfg.allow_insecure_tls) else {
        return;
    };
    let live = ep.addr();
    let addr = measured
        .filter(|a| public(*a) && live.ip_addrs().any(|v| v == a))
        .or_else(|| live.ip_addrs().copied().find(|a| a.is_ipv6() && public(*a)));
    let Some(addr) = addr else { return };
    let remote = host
        .ip_addrs()
        .copied()
        .find(|a| a.is_ipv4() == addr.is_ipv4() && public(*a));
    let signature = identity.sign_hex(message(host.id, token, addr).as_bytes());
    let hint = Hint {
        token: token.to_owned(),
        client: ep.id().to_string(),
        signature,
        addr,
        pin_verified: false,
    };
    let base = cfg.coord_url.trim().trim_end_matches('/');
    let send = http
        .post(format!("{base}/v1/punch/{code}"))
        .timeout(Duration::from_secs(1))
        .json(&hint)
        .send();
    let _ = tokio::join!(send, async {
        if let Some(remote) = remote {
            probe(ep, host.id, remote).await;
        }
    });
}

pub(crate) async fn listen(
    identity: Arc<Mutex<DeviceIdentity>>,
    ep: Endpoint,
    base: String,
    insecure: bool,
) {
    // A new listener after a route change must not reuse the old TCP pool.
    let Ok(http) = build_pooled_http_client(insecure) else {
        return;
    };
    poll(
        &http,
        &identity,
        &ep,
        &base,
        insecure,
        Duration::from_secs(5),
    )
    .await;
}

async fn poll(
    http: &reqwest::Client,
    identity: &Mutex<DeviceIdentity>,
    ep: &Endpoint,
    base: &str,
    insecure: bool,
    retry: Duration,
) {
    let url = format!("{}/v1/punch/poll", base.trim_end_matches('/'));
    let mut ts = 0u64;
    loop {
        ts = now_epoch_ms().max(ts.saturating_add(1));
        let req = {
            let Ok(id) = identity.lock() else { return };
            if id.wan_config.coord_url.trim() != base
                || id.wan_config.allow_insecure_tls != insecure
                || ep.is_closed()
            {
                return;
            }
            let msg = format!("openuu-poll-v1:{}:{ts}", id.device_code);
            serde_json::json!({"code": id.device_code, "timestamp_ms": ts, "signature": id.sign_hex(msg.as_bytes())})
        };
        let response = http
            .post(&url)
            .timeout(Duration::from_secs(55))
            .json(&req)
            .send()
            .await;
        match response {
            Ok(r) if r.status().is_success() => {
                let Ok(hint) = r.json::<Option<Hint>>().await else {
                    tokio::time::sleep(retry).await;
                    continue;
                };
                if let Some(hint) = hint {
                    let peer = identity
                        .lock()
                        .ok()
                        .filter(|id| {
                            id.wan_config.coord_url.trim() == base
                                && id.wan_config.allow_insecure_tls == insecure
                        })
                        .and_then(|id| hint.verified(&id));
                    if let Some(peer) = peer {
                        probe(ep, peer, hint.addr).await;
                    }
                }
                // Bound the rate even if a proxy returns immediate empty replies.
                tokio::time::sleep(Duration::from_millis(250)).await;
            }
            Ok(r) if matches!(r.status().as_u16(), 404 | 405 | 410) => return,
            _ => tokio::time::sleep(retry).await,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn poll_restarts_after_cancellation_and_retries_until_old_coord_404() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        init_crypto();
        let server = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let base = format!("http://{}", server.local_addr().unwrap());
        let mut host = DeviceIdentity::ephemeral("host").unwrap();
        host.wan_config.coord_url = base.clone();
        let ep = Endpoint::builder(presets::Minimal)
            .relay_mode(RelayMode::Disabled)
            .portmapper_config(iroh::endpoint::PortmapperConfig::Disabled)
            .bind()
            .await
            .unwrap();
        let respond = async {
            let mut last = 0;
            for status in [401, 408, 429, 404] {
                let (mut socket, _) = server.accept().await.unwrap();
                let mut buf = Vec::new();
                let req = loop {
                    assert!(socket.read_buf(&mut buf).await.unwrap() > 0);
                    if let Some(i) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
                        if let Ok(req) = serde_json::from_slice::<serde_json::Value>(&buf[i + 4..])
                        {
                            break req;
                        }
                    }
                };
                let ts = req["timestamp_ms"].as_u64().unwrap();
                assert!(ts > last);
                last = ts;
                let reply = format!(
                    "HTTP/1.1 {status} Error\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"
                );
                socket.write_all(reply.as_bytes()).await.unwrap();
            }
        };
        // The fixture speaks plain HTTP even on HTTPS-only builds.
        let http = reqwest::Client::builder().no_proxy().build().unwrap();
        let host = Arc::new(Mutex::new(host));
        let mut listeners = tokio::task::JoinSet::new();
        let start = || {
            let (host, ep, base) = (host.clone(), ep.clone(), base.clone());
            let http = http.clone();
            async move {
                poll(&http, &host, &ep, &base, false, Duration::from_millis(20)).await;
            }
        };
        timeout(Duration::from_secs(2), async {
            listeners.spawn(start());
            let (mut stalled, _) = server.accept().await.unwrap();
            let mut buf = [0; 1024];
            assert!(stalled.read(&mut buf).await.unwrap() > 0);
            listeners.shutdown().await;
            assert!(listeners.is_empty());
            loop {
                match stalled.read(&mut buf).await {
                    Ok(0) => break,
                    Ok(_) => continue,
                    Err(e) if e.kind() == std::io::ErrorKind::ConnectionReset => break,
                    Err(e) => panic!("unexpected poll shutdown error: {e}"),
                }
            }
            listeners.spawn(start());
            let (_, ended) = tokio::join!(respond, listeners.join_next());
            ended.unwrap().unwrap();
        })
        .await
        .unwrap();
        ep.close().await;
    }

    #[tokio::test]
    async fn preflight_uses_the_live_iroh_udp_port() {
        init_crypto();
        let ep = Endpoint::builder(presets::Minimal)
            .clear_ip_transports()
            .bind_addr("127.0.0.1:0")
            .unwrap()
            .relay_mode(RelayMode::Disabled)
            .portmapper_config(iroh::endpoint::PortmapperConfig::Disabled)
            .bind()
            .await
            .unwrap();
        let remote = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
        let peer = DeviceIdentity::ephemeral("peer")
            .unwrap()
            .iroh_secret
            .public();
        probe(&ep, peer, remote.local_addr().unwrap()).await;
        let mut buf = [0; 2048];
        let (len, from) = timeout(Duration::from_secs(1), remote.recv_from(&mut buf))
            .await
            .unwrap()
            .unwrap();
        assert_eq!(from, ep.bound_sockets()[0]);
        assert!(len >= 1200);
        ep.close().await;
    }

    #[test]
    fn old_resolve_and_invalid_hints_cannot_trigger_probes() {
        let old: CoordResolveResp =
            serde_json::from_str(r#"{"found":true,"ticket":"old"}"#).unwrap();
        assert!(old.punch_token.is_none());
        let host = DeviceIdentity::ephemeral("host").unwrap();
        let client = DeviceIdentity::ephemeral("client").unwrap();
        let addr = "8.8.8.8:4096".parse().unwrap();
        let token = "a".repeat(32);
        let signature =
            client.sign_hex(message(host.iroh_secret.public(), &token, addr).as_bytes());
        let mut hint = Hint {
            token,
            client: client.endpoint_id_str(),
            signature,
            addr,
            pin_verified: false,
        };
        assert!(hint.verified(&host).is_none());
        hint.pin_verified = true;
        assert_eq!(hint.verified(&host), Some(client.iroh_secret.public()));
        hint.addr.set_port(4097);
        assert!(hint.verified(&host).is_none());
        for addr in [
            "127.0.0.1:4096",
            "192.168.1.1:4096",
            "[::1]:4096",
            "8.8.8.8:53",
            "100.64.0.1:5000",
        ] {
            assert!(!public(addr.parse().unwrap()));
        }
    }
}
