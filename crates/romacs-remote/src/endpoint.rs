//! Where a direct Tailscale listener is reached, and the token it asks
//! for: the JSON its banner, its own file and the client's cache all hold.
use std::net::{IpAddr, SocketAddr};

use serde_json::{Value, json};

pub const TOKEN_LEN: usize = 32;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Endpoint {
    pub address: SocketAddr,
    pub token: [u8; TOKEN_LEN],
}

impl Endpoint {
    /// The endpoint JSON names, if it is one that can be reached: a whole
    /// token, an address, and a port that is neither zero nor out of range.
    pub fn from_json(json: &Value) -> Option<Self> {
        let ip: IpAddr = json.get("addr")?.as_str()?.parse().ok()?;
        let port = u16::try_from(json.get("port")?.as_u64()?).ok().filter(|&port| port != 0)?;
        Some(Self { address: SocketAddr::new(ip, port), token: token_from_hex(json.get("token")?.as_str()?)? })
    }

    pub fn to_json(self) -> Value {
        let digit = |nibble: u8| char::from_digit(nibble.into(), 16).unwrap_or_default();
        let token: String = self.token.iter().flat_map(|byte| [digit(byte >> 4), digit(byte & 0xf)]).collect();
        json!({ "addr": self.address.ip().to_string(), "port": self.address.port(), "token": token })
    }
}

fn token_from_hex(hex: &str) -> Option<[u8; TOKEN_LEN]> {
    if hex.len() != 2 * TOKEN_LEN {
        return None;
    }
    let mut out = [0u8; TOKEN_LEN];
    for (byte, pair) in out.iter_mut().zip(hex.as_bytes().chunks_exact(2)) {
        let hi = char::from(pair[0]).to_digit(16)?;
        let lo = char::from(pair[1]).to_digit(16)?;
        *byte = u8::try_from((hi << 4) | lo).ok()?;
    }
    Some(out)
}

#[test]
fn a_token_is_exactly_64_hex_digits() {
    let prefix = "aB".repeat(31);
    assert_eq!(token_from_hex(&format!("{prefix}Ab")), Some([0xab; 32]));
    for suffix in ["f", "fff", "+1", "f+", "é"] {
        assert_eq!(token_from_hex(&format!("{prefix}{suffix}")), None);
    }
}

#[test]
fn only_a_port_that_exists_makes_an_endpoint() {
    let endpoint = Endpoint { address: "[fd7a::1]:65535".parse().unwrap(), token: [0xa5; TOKEN_LEN] };
    let mut json = endpoint.to_json();
    assert_eq!(Endpoint::from_json(&json), Some(endpoint));
    for port in [json!(0), json!(65536), json!(65537), json!(-1), json!("22"), Value::Null] {
        json["port"] = port;
        assert_eq!(Endpoint::from_json(&json), None, "{json}");
    }
}
