// Optional QVR action URL receiver. Run separately so closing the viewer
// doesn't lose alarms. Bounded history, a dedicated index and a private LAN bind.
use anyhow::{Context, Result, bail, ensure};
use rustls::{
    ServerConfig, ServerConnection, StreamOwned,
    pki_types::{CertificateDer, PrivateKeyDer, pem::PemObject},
};
use serde_json::{Value, json};
use std::{
    io::{Read, Write},
    net::{SocketAddr, TcpListener},
    path::Path,
    sync::Arc,
    time::{Duration, SystemTime, UNIX_EPOCH},
};
fn route(data: &[u8], secret: &str) -> Result<Option<String>> {
    let mut headers = [httparse::EMPTY_HEADER; 48];
    let mut req = httparse::Request::new(&mut headers);
    if req.parse(data)?.is_partial() {
        return Ok(None);
    }
    ensure!(
        matches!(req.method, Some("GET" | "POST")),
        "Unsupported HTTP method"
    );
    let id = req
        .path
        .and_then(|path| path.strip_prefix(&format!("/alarm/{secret}/")))
        .context("Unknown action")?;
    ensure!(
        (1..=128).contains(&id.len())
            && id
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"-_".contains(&c)),
        "Bad camera identifier"
    );
    Ok(Some(id.into()))
}
fn record(path: &Path, id: &str) -> Result<()> {
    let mut events: Vec<Value> = if path.exists() {
        serde_json::from_slice(&std::fs::read(path)?)?
    } else {
        vec![]
    };
    let now = SystemTime::now().duration_since(UNIX_EPOCH)?.as_millis() as u64;
    events.push(json!({"id":id,"start":now,"end":now+5000,"event":true}));
    let excess = events.len().saturating_sub(10000);
    events.drain(..excess);
    let mut tmp = tempfile::NamedTempFile::new_in(path.parent().context("Index folder")?)?;
    serde_json::to_writer(&mut tmp, &events)?;
    tmp.persist(path)?;
    Ok(())
}
fn handle(mut stream: impl Read + Write, path: &Path, key: &str) -> Result<()> {
    let mut buf = [0; 8192];
    let mut len = 0;
    while len < buf.len() {
        let n = stream.read(&mut buf[len..])?;
        ensure!(n > 0, "Incomplete HTTP headers");
        len += n;
        if let Some(id) = route(&buf[..len], key)? {
            record(path, &id)?;
            stream.write_all(b"HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")?;
            stream.flush()?;
            return Ok(());
        }
    }
    bail!("Request headers too large")
}
pub fn serve() -> Result<()> {
    let var = std::env::var;
    let key = var("QVRPLAY_SECRET").context("Set QVRPLAY_SECRET")?;
    ensure!(
        key.len() >= 32 && key.bytes().all(|b| b.is_ascii_alphanumeric()),
        "Use at least 32 random alphanumeric characters"
    );
    let index = var("QVRPLAY_INDEX")?;
    let path = Path::new(&index);
    ensure!(path.is_absolute(), "Use an absolute event index path");
    let bind: SocketAddr = var("QVRPLAY_BIND")?.parse()?;
    ensure!(!bind.ip().is_unspecified(), "Bind a specific interface");
    let certs =
        CertificateDer::pem_file_iter(var("QVRPLAY_CERT")?)?.collect::<Result<Vec<_>, _>>()?;
    let private = PrivateKeyDer::from_pem_file(var("QVRPLAY_KEY")?)?;
    let config = Arc::new(
        ServerConfig::builder()
            .with_no_client_auth()
            .with_single_cert(certs, private)?,
    );
    let server = TcpListener::bind(bind)?;
    eprintln!("QVR Play event receiver listening on {bind}");
    for tcp in server.incoming() {
        let Ok(tcp) = tcp else { continue };
        let timeout = Some(Duration::from_secs(3));
        tcp.set_read_timeout(timeout)?;
        tcp.set_write_timeout(timeout)?;
        let tls = StreamOwned::new(ServerConnection::new(config.clone())?, tcp);
        if handle(tls, path, &key).is_err() {
            eprintln!("Could not accept or save an event")
        }
    }
    Ok(())
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn alarm_route_and_history() {
        assert_eq!(route(b"GET /alarm/s/abc HTTP/1.1\r\n", "s").unwrap(), None);
        let req = b"GET /alarm/s/abc HTTP/1.1\r\n\r\n";
        assert!(route(req, "different").is_err());
        assert_eq!(route(req, "s").unwrap().unwrap(), "abc");
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("alarms.json");
        record(&p, "abc").unwrap();
        record(&p, "def").unwrap();
        let v: Value = serde_json::from_slice(&std::fs::read(p).unwrap()).unwrap();
        assert_eq!(v[0]["id"], "abc");
        assert_eq!(v[1]["event"], true);
    }
}
