//! 已保存设备的寻路：认的是设备密钥，地址只当线索。

use std::str::FromStr;
use std::time::Duration;

use iroh::{EndpointAddr, PublicKey, RelayUrl, TransportAddr};
use tokio::task::JoinSet;

use super::split_host_and_port;
use crate::error::OpenUUError;
use crate::identity::{normalize_device_code, DeviceIdentity, TrustedPeer};
use crate::transport::{dial_addresses, resolve_addresses, PendingClientTransport};
use crate::wan::{coord_resolve_endpoint, OpenUUTicket, TICKET_PREFIX};

const SAVED_ADDRESS_TIMEOUT: Duration = Duration::from_millis(4000);

type Dial = crate::error::Result<PendingClientTransport>;

/// 一次连接要找的目标。`key` 为空就是普通的手动输入，按 `target` 原样处理。
pub(super) struct DialTarget {
    pub target: String,
    pub key: Option<String>,
    pub address: Option<String>,
}

pub(super) struct DeviceRoute {
    pub addr: EndpointAddr,
    pub ticket: Option<OpenUUTicket>,
    pub punch: Option<(String, String)>,
    pub code: String,
    pub saved: SavedDial,
}

/// 直接拨设备簿里那个地址的进度。
pub(super) enum SavedDial {
    None,
    Ready(Box<PendingClientTransport>),
    Pending(JoinSet<Dial>),
}

fn is_hex64(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit())
}

fn is_address(target: &str) -> bool {
    !target.is_empty()
        && !target.starts_with(TICKET_PREFIX)
        && normalize_device_code(target).len() != 9
        && !is_hex64(target)
        && uuid::Uuid::parse_str(target).is_err()
}

fn is_tailscale_address(target: &str) -> bool {
    let (host, _) = split_host_and_port(target, 0);
    if let Ok(ip) = host.parse::<std::net::IpAddr>() {
        return match ip {
            std::net::IpAddr::V4(_) => crate::wan::tail_ip(ip),
            std::net::IpAddr::V6(v6) => v6.segments()[..3] == [0xfd7a, 0x115c, 0xa1e0],
        };
    }
    if host.trim_end_matches('.').to_ascii_lowercase().ends_with(".ts.net") {
        return true;
    }
    #[cfg(any(target_os = "macos", windows))]
    if crate::tailscale::current().address(&host).is_some() {
        return true;
    }
    false
}

fn tailscale_only() -> bool {
    #[cfg(any(target_os = "macos", windows))]
    return crate::tailscale::current().only;
    #[cfg(any(target_os = "ios", target_os = "android", target_env = "ohos"))]
    return crate::tailscale::mobile::only();
    #[cfg(not(any(
        target_os = "macos",
        windows,
        target_os = "ios",
        target_os = "android",
        target_env = "ohos"
    )))]
    false
}

/// 决定按密钥找还是按地址连。用户存的是 Tailscale 地址，或开了仅 Tailscale 时，不换线路。
pub(super) fn pick_target(target: String, key: &str) -> DialTarget {
    let as_typed = |target| DialTarget {
        target,
        key: None,
        address: None,
    };
    let key = key.trim().to_ascii_lowercase();
    let address = is_address(&target);
    if !is_hex64(&key) || (address && is_tailscale_address(&target)) {
        return as_typed(target);
    }
    if tailscale_only() {
        // 局域网地址在这个模式下用不了，改用密钥去 Tailscale 里找同一台。
        return as_typed(if address || target.is_empty() { key } else { target });
    }
    DialTarget {
        address: address.then_some(target),
        target: key.clone(),
        key: Some(key),
    }
}

pub(super) fn trusted_by_key<'a>(id: &'a DeviceIdentity, key: &str) -> Option<&'a TrustedPeer> {
    id.trusted_peers
        .values()
        .filter(|p| p.endpoint_id.eq_ignore_ascii_case(key))
        .max_by_key(|p| p.last_connected_ms)
}

/// 直连的证书由对方自签，握手时又会先发密码，所以没有存过证书指纹就不能直接拨。
pub(super) fn pinned_cert(id: &DeviceIdentity, key: &str) -> Option<String> {
    trusted_by_key(id, key)
        .map(|p| p.cert_fingerprint.clone())
        .filter(|fp| is_hex64(fp))
}

fn dial_saved(id: &DeviceIdentity, key: &str, address: Option<&str>, port: u16) -> JoinSet<Dial> {
    let mut set = JoinSet::new();
    let (Some(address), Some(pin)) = (address, pinned_cert(id, key)) else {
        return set;
    };
    let (host, port) = split_host_and_port(address, port);
    let id = id.clone();
    set.spawn(async move {
        let dial = async {
            let addresses = resolve_addresses(&host, port).await?;
            dial_addresses(&addresses, Some(pin), &id).await
        };
        tokio::time::timeout(SAVED_ADDRESS_TIMEOUT, dial)
            .await
            .unwrap_or_else(|_| Err(OpenUUError::Wan("saved address timeout".into())))
    });
    set
}

/// 查寻址服务的同时试已保存的地址；地址先通就不再等查询结果。
pub(super) async fn find(
    id: &DeviceIdentity,
    key: &str,
    address: Option<&str>,
    port: u16,
    relays: &[RelayUrl],
) -> crate::error::Result<DeviceRoute> {
    let pk = PublicKey::from_str(key)
        .map_err(|e| OpenUUError::Wan(format!("设备密钥无效: {e}")))?;
    let known = trusted_by_key(id, key);
    let usable = |encoded: &str| {
        let ticket = OpenUUTicket::decode(encoded).ok()?;
        if !ticket.endpoint_id.eq_ignore_ascii_case(key)
            || known.is_some_and(|p| p.device_id != ticket.device_id)
        {
            return None;
        }
        let addr = ticket.to_endpoint_addr(relays).ok()?;
        Some((ticket, addr))
    };

    let mut dialing = dial_saved(id, key, address, port);
    let mut ready = None;
    let wan = &id.wan_config;
    let lookup = async {
        if wan.coord_url.trim().is_empty() {
            return None;
        }
        coord_resolve_endpoint(&wan.coord_url, wan.allow_insecure_tls, key)
            .await
            .ok()
            .filter(|r| r.found)
    };
    tokio::pin!(lookup);
    let found = loop {
        tokio::select! {
            biased;
            Some(done) = dialing.join_next() => {
                if let Ok(Ok(transport)) = done {
                    ready = Some(transport);
                    break None;
                }
            }
            resp = &mut lookup => break resp,
        }
    };

    let mut code = known.map(|p| p.device_code.clone()).unwrap_or_default();
    let mut punch = None;
    let mut route = None;
    if let Some(resp) = found {
        route = usable(&resp.ticket);
        if route.is_some() {
            code = resp.device_code.clone();
            punch = resp.punch_token.map(|token| (resp.device_code, token));
        }
    }
    let route = route.or_else(|| known.and_then(|p| usable(&p.last_ticket)));
    let (ticket, addr) = match route {
        Some((ticket, addr)) => (Some(ticket), addr),
        None => {
            let relays = relays.iter().cloned().map(TransportAddr::Relay);
            (None, EndpointAddr::from_parts(pk, relays))
        }
    };
    let saved = match ready {
        Some(transport) => SavedDial::Ready(Box::new(transport)),
        None if dialing.is_empty() => SavedDial::None,
        None => SavedDial::Pending(dialing),
    };
    Ok(DeviceRoute {
        addr,
        ticket,
        punch,
        code,
        saved,
    })
}

impl SavedDial {
    pub fn is_ready(&self) -> bool {
        matches!(self, Self::Ready(_))
    }

    pub fn is_none(&self) -> bool {
        matches!(self, Self::None)
    }

    pub async fn wait(self) -> Dial {
        match self {
            Self::Ready(transport) => Ok(*transport),
            Self::Pending(mut set) => match set.join_next().await {
                Some(Ok(result)) => result,
                _ => Err(OpenUUError::Wan("saved address dial stopped".into())),
            },
            Self::None => Err(OpenUUError::Wan("no saved address".into())),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn saved_target_only_becomes_a_hint_when_the_key_is_known() {
        let key = "ab".repeat(32);
        let pick = |t: &str, k: &str| {
            let d = pick_target(t.to_string(), k);
            (d.target, d.key.is_some(), d.address)
        };
        let ip = "192.168.1.9:39481";
        assert_eq!(pick(ip, ""), (ip.into(), false, None));
        assert_eq!(pick(ip, &key), (key.clone(), true, Some(ip.into())));
        assert_eq!(pick("839 201 475", &key), (key.clone(), true, None));
        assert_eq!(pick("", &key), (key.clone(), true, None));
        assert_eq!(
            pick("home.example.com", &key),
            (key.clone(), true, Some("home.example.com".into()))
        );
    }

    #[test]
    fn saved_tailscale_address_keeps_its_route() {
        let key = "ab".repeat(32);
        for target in [
            "100.101.102.103",
            "100.101.102.103:39481",
            "[fd7a:115c:a1e0::1]:39481",
            "mini.tail1234.ts.net",
            "mini.tail1234.ts.net.:39481",
        ] {
            let d = pick_target(target.to_string(), &key);
            assert_eq!((d.target.as_str(), d.key, d.address), (target, None, None));
        }
        // 100 开头但不在 Tailscale 段里的公网地址照常处理。
        assert!(pick_target("100.20.1.1".into(), &key).key.is_some());
    }
}
