//! TLS identity, certificate pinning and the separate update signing key.
//!
//! The PC makes a self-signed ECDSA P-256 certificate on first run, stores the
//! certificate and key at 0600 in its private app-support folder, and pins the
//! phone's certificate fingerprint learned during pairing. The phone does the
//! same in Dart (`lib/core/link_tls.dart`); both ends check the peer's DER
//! certificate SHA-256 against the pinned value before trusting a connection.
//!
//! The update manifest is signed with a dedicated Ed25519 key stored at 0600
//! in `nexus/update_signing.key`, separate from the transfer token. The phone
//! pins its public half during pairing.

use std::fs::{self, OpenOptions};
use std::io::{Read, Write};
use std::net::{Shutdown, SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant};

use base64::engine::general_purpose::STANDARD;
use base64::Engine;
use ed25519_dalek::{Signer, SigningKey};
use rand::rngs::OsRng;
use rand::RngCore;
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer, ServerName, UnixTime};
use rustls::{ClientConfig, ClientConnection, DigitallySignedStruct, Error, ServerConfig, ServerConnection, SignatureScheme, StreamOwned};
use sha2::{Digest, Sha256};

use crate::nexus;

/// A TCP connection either side of the link: plain only for tests, TLS in the
/// running app. It reads and writes like a TcpStream so the HTTP handlers stay
/// unchanged.
pub struct LinkStream {
    inner: LinkInner,
    peer: SocketAddr,
}

enum LinkInner {
    Server(Box<StreamOwned<ServerConnection, TcpStream>>),
    Client(Box<StreamOwned<ClientConnection, TcpStream>>),
    Plain(TcpStream),
}

impl LinkStream {
    pub fn plain(stream: TcpStream) -> std::io::Result<Self> {
        let peer = stream.peer_addr()?;
        Ok(Self {
            inner: LinkInner::Plain(stream),
            peer,
        })
    }

    pub fn peer_addr(&self) -> std::io::Result<SocketAddr> {
        Ok(self.peer)
    }

    /// Changes the idle timeout on the underlying TCP socket, so a handler can
    /// apply its own guard after the handshake timeout has done its job.
    pub fn set_read_timeout(&self, timeout: Option<Duration>) -> std::io::Result<()> {
        match &self.inner {
            LinkInner::Server(s) => s.sock.set_read_timeout(timeout),
            LinkInner::Client(s) => s.sock.set_read_timeout(timeout),
            LinkInner::Plain(s) => s.set_read_timeout(timeout),
        }
    }

    pub fn set_write_timeout(&self, timeout: Option<Duration>) -> std::io::Result<()> {
        match &self.inner {
            LinkInner::Server(s) => s.sock.set_write_timeout(timeout),
            LinkInner::Client(s) => s.sock.set_write_timeout(timeout),
            LinkInner::Plain(s) => s.set_write_timeout(timeout),
        }
    }

    /// Closes only this side's write half, like a client that sends a request
    /// and then half-closes its TCP socket while still holding the slot open.
    pub fn shutdown_write(&self) -> std::io::Result<()> {
        match &self.inner {
            LinkInner::Server(s) => s.sock.shutdown(Shutdown::Write),
            LinkInner::Client(s) => s.sock.shutdown(Shutdown::Write),
            LinkInner::Plain(s) => s.shutdown(Shutdown::Write),
        }
    }

    /// Writes every byte before `deadline`, with each blocked TLS write capped
    /// at `idle`. `StreamOwned::write_all` ignores the first write error and
    /// can buffer more plaintext, so the update stream needs this direct path.
    pub fn write_all_bounded(
        &mut self,
        data: &[u8],
        idle: Duration,
        deadline: Instant,
    ) -> std::io::Result<()> {
        let chunk_deadline = deadline.min(Instant::now() + idle);
        match &mut self.inner {
            LinkInner::Server(s) => {
                write_tls_server(&mut s.conn, &mut s.sock, data, idle, chunk_deadline)
            }
            LinkInner::Client(s) => {
                write_tls_client(&mut s.conn, &mut s.sock, data, idle, chunk_deadline)
            }
            LinkInner::Plain(sock) => write_plain_bounded(sock, data, idle, chunk_deadline),
        }
    }
}

fn bounded_remaining(deadline: Instant) -> std::io::Result<Duration> {
    let now = Instant::now();
    if now >= deadline {
        return Err(std::io::Error::new(
            std::io::ErrorKind::TimedOut,
            "write deadline passed",
        ));
    }
    Ok(deadline.saturating_duration_since(now))
}

fn write_plain_bounded(
    sock: &mut TcpStream,
    data: &[u8],
    idle: Duration,
    deadline: Instant,
) -> std::io::Result<()> {
    let mut offset = 0usize;
    while offset < data.len() {
        let remaining = bounded_remaining(deadline)?;
        sock.set_write_timeout(Some(remaining.min(idle)))?;
        match sock.write(&data[offset..]) {
            Ok(0) => return Err(std::io::ErrorKind::WriteZero.into()),
            Ok(n) => offset += n,
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
    sock.flush()
}

fn flush_tls_server(
    conn: &mut ServerConnection,
    sock: &mut TcpStream,
    idle: Duration,
    deadline: Instant,
) -> std::io::Result<()> {
    while conn.wants_write() {
        let remaining = bounded_remaining(deadline)?;
        sock.set_write_timeout(Some(remaining.min(idle)))?;
        match conn.write_tls(sock) {
            Ok(0) => return Err(std::io::ErrorKind::WriteZero.into()),
            Ok(_) => {}
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
    Ok(())
}

fn write_tls_server(
    conn: &mut ServerConnection,
    sock: &mut TcpStream,
    data: &[u8],
    idle: Duration,
    deadline: Instant,
) -> std::io::Result<()> {
    let mut offset = 0usize;
    while offset < data.len() {
        flush_tls_server(conn, sock, idle, deadline)?;
        bounded_remaining(deadline)?;
        let n = conn.writer().write(&data[offset..])?;
        if n == 0 {
            return Err(std::io::ErrorKind::WriteZero.into());
        }
        offset += n;
    }
    flush_tls_server(conn, sock, idle, deadline)?;
    sock.flush()
}

fn flush_tls_client(
    conn: &mut ClientConnection,
    sock: &mut TcpStream,
    idle: Duration,
    deadline: Instant,
) -> std::io::Result<()> {
    while conn.wants_write() {
        let remaining = bounded_remaining(deadline)?;
        sock.set_write_timeout(Some(remaining.min(idle)))?;
        match conn.write_tls(sock) {
            Ok(0) => return Err(std::io::ErrorKind::WriteZero.into()),
            Ok(_) => {}
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
    Ok(())
}

fn write_tls_client(
    conn: &mut ClientConnection,
    sock: &mut TcpStream,
    data: &[u8],
    idle: Duration,
    deadline: Instant,
) -> std::io::Result<()> {
    let mut offset = 0usize;
    while offset < data.len() {
        flush_tls_client(conn, sock, idle, deadline)?;
        bounded_remaining(deadline)?;
        let n = conn.writer().write(&data[offset..])?;
        if n == 0 {
            return Err(std::io::ErrorKind::WriteZero.into());
        }
        offset += n;
    }
    flush_tls_client(conn, sock, idle, deadline)?;
    sock.flush()
}

impl Read for LinkStream {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        match &mut self.inner {
            LinkInner::Server(s) => s.read(buf),
            LinkInner::Client(s) => s.read(buf),
            LinkInner::Plain(s) => s.read(buf),
        }
    }
}

impl Write for LinkStream {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        match &mut self.inner {
            LinkInner::Server(s) => s.write(buf),
            LinkInner::Client(s) => s.write(buf),
            LinkInner::Plain(s) => s.write(buf),
        }
    }

    fn flush(&mut self) -> std::io::Result<()> {
        match &mut self.inner {
            LinkInner::Server(s) => s.flush(),
            LinkInner::Client(s) => s.flush(),
            LinkInner::Plain(s) => s.flush(),
        }
    }
}

impl Drop for LinkStream {
    fn drop(&mut self) {
        match &mut self.inner {
            LinkInner::Server(s) => {
                s.conn.send_close_notify();
                let _ = s.flush();
            }
            LinkInner::Client(s) => {
                s.conn.send_close_notify();
                let _ = s.flush();
            }
            LinkInner::Plain(_) => {}
        }
    }
}

pub fn init_provider() {
    let _ = rustls::crypto::ring::default_provider().install_default();
}

pub fn fingerprint_hex(der: &[u8]) -> String {
    let digest = Sha256::digest(der);
    digest.iter().map(|b| format!("{b:02x}")).collect()
}

fn pem_der(pem: &str, label: &str) -> Result<Vec<u8>, String> {
    let begin = format!("-----BEGIN {label}-----");
    let end = format!("-----END {label}-----");
    let start = pem.find(&begin).ok_or_else(|| "missing PEM header".to_string())? + begin.len();
    let stop = pem[start..]
        .find(&end)
        .map(|i| start + i)
        .ok_or_else(|| "missing PEM footer".to_string())?;
    let body: String = pem[start..stop].chars().filter(|c| !c.is_whitespace()).collect();
    STANDARD
        .decode(body)
        .map_err(|_| "bad PEM base64".to_string())
}

fn set_0600(path: &Path) {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
    }
    #[cfg(not(unix))]
    let _ = path;
}

/// Writes a file owner-only, creating it fresh (not through a symlink).
fn write_0600(path: &Path, bytes: &[u8]) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|_| "cannot create secret folder".to_string())?;
    }
    let _ = fs::remove_file(path);
    let mut options = OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    let mut file = options
        .open(path)
        .map_err(|_| "cannot write secret file".to_string())?;
    file.write_all(bytes)
        .map_err(|_| "cannot write secret file".to_string())?;
    file.flush().map_err(|_| "cannot flush secret file".to_string())?;
    set_0600(path);
    Ok(())
}

/// The PC's self-signed TLS identity.
#[derive(Clone)]
pub struct LinkIdentity {
    pub cert_pem: String,
    pub key_pem: String,
    pub cert_der: Vec<u8>,
    pub key_der: Vec<u8>,
    pub fingerprint: String,
}

pub fn tls_dir() -> PathBuf {
    nexus::app_support_dir().join("nexus").join("tls")
}

pub fn load_or_create_identity_at(dir: &Path) -> Result<LinkIdentity, String> {
    fs::create_dir_all(dir).map_err(|_| "cannot create TLS folder".to_string())?;
    let cert_path = dir.join("link.crt");
    let key_path = dir.join("link.key");
    if cert_path.exists() && key_path.exists() {
        if let (Ok(cert_pem), Ok(key_pem)) = (
            fs::read_to_string(&cert_path),
            fs::read_to_string(&key_path),
        ) {
            if let (Ok(cert_der), Ok(key_der)) = (
                pem_der(&cert_pem, "CERTIFICATE"),
                pem_der(&key_pem, "PRIVATE KEY"),
            ) {
                // Never keep a certificate with a key that does not belong to
                // it (corrupt or swapped files): rustls rejects the pair.
                init_provider();
                let certs = vec![CertificateDer::from(cert_der.clone())];
                let key = PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(key_der.clone()));
                let pair_ok = ServerConfig::builder()
                    .with_no_client_auth()
                    .with_single_cert(certs, key)
                    .is_ok();
                if pair_ok {
                    set_0600(&cert_path);
                    set_0600(&key_path);
                    let fingerprint = fingerprint_hex(&cert_der);
                    return Ok(LinkIdentity {
                        cert_pem,
                        key_pem,
                        cert_der,
                        key_der,
                        fingerprint,
                    });
                }
            }
        }
    }
    let key = rcgen::KeyPair::generate_for(&rcgen::PKCS_ECDSA_P256_SHA256)
        .map_err(|_| "cannot make TLS key".to_string())?;
    let params = rcgen::CertificateParams::new(vec!["nexus-pc".to_string()])
        .map_err(|_| "cannot make TLS params".to_string())?;
    let cert = params
        .self_signed(&key)
        .map_err(|_| "cannot make TLS certificate".to_string())?;
    let cert_pem = cert.pem();
    let key_pem = key.serialize_pem();
    let cert_der = cert.der().as_ref().to_vec();
    let key_der = key.serialize_der();
    write_0600(&cert_path, cert_pem.as_bytes())?;
    write_0600(&key_path, key_pem.as_bytes())?;
    let fingerprint = fingerprint_hex(&cert_der);
    Ok(LinkIdentity {
        cert_pem,
        key_pem,
        cert_der,
        key_der,
        fingerprint,
    })
}

pub fn load_or_create_identity() -> Result<LinkIdentity, String> {
    load_or_create_identity_at(&tls_dir())
}

pub fn server_config(identity: &LinkIdentity) -> Arc<ServerConfig> {
    init_provider();
    let certs = vec![CertificateDer::from(identity.cert_der.clone())];
    let key = PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(identity.key_der.clone()));
    let config = ServerConfig::builder()
        .with_no_client_auth()
        .with_single_cert(certs, key)
        .expect("TLS server certificate and key are valid");
    Arc::new(config)
}

/// Accept one TLS connection and complete the handshake before handing it to
/// the HTTP parser. A plain HTTP request to this port fails the handshake and
/// never reaches a handler.
pub fn accept_tls(
    stream: TcpStream,
    config: Arc<ServerConfig>,
    read_timeout: Duration,
    write_timeout: Duration,
) -> Result<LinkStream, String> {
    init_provider();
    let _ = stream.set_read_timeout(Some(read_timeout));
    let _ = stream.set_write_timeout(Some(write_timeout));
    let peer = stream
        .peer_addr()
        .map_err(|_| "no peer address".to_string())?;
    let conn = ServerConnection::new(config).map_err(|_| "TLS setup failed".to_string())?;
    let mut tls = StreamOwned::new(conn, stream);
    // Force the handshake now: a wrong protocol (plain HTTP) is dropped here.
    while tls.conn.is_handshaking() {
        match tls.conn.complete_io(&mut tls.sock) {
            Ok(_) => {}
            Err(_) => return Err("TLS handshake failed".to_string()),
        }
    }
    Ok(LinkStream {
        inner: LinkInner::Server(Box::new(tls)),
        peer,
    })
}

#[derive(Debug)]
struct PinnedVerifier {
    pin: String,
}

impl ServerCertVerifier for PinnedVerifier {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp_response: &[u8],
        _now: UnixTime,
    ) -> Result<ServerCertVerified, Error> {
        let expected = self.pin.trim().to_ascii_lowercase();
        if expected.len() == 64 && fingerprint_hex(end_entity.as_ref()) == expected {
            Ok(ServerCertVerified::assertion())
        } else {
            Err(Error::General("pinned certificate mismatch".to_string()))
        }
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, Error> {
        let provider = rustls::crypto::ring::default_provider();
        rustls::crypto::verify_tls12_signature(
            message,
            cert,
            dss,
            &provider.signature_verification_algorithms,
        )
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, Error> {
        let provider = rustls::crypto::ring::default_provider();
        rustls::crypto::verify_tls13_signature(
            message,
            cert,
            dss,
            &provider.signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        rustls::crypto::ring::default_provider()
            .signature_verification_algorithms
            .supported_schemes()
    }
}

/// Connect to a peer and trust it only when its certificate DER matches [pin].
pub fn connect_tls(
    stream: TcpStream,
    pin: &str,
    server_name: &str,
    read_timeout: Duration,
    write_timeout: Duration,
) -> Result<LinkStream, String> {
    init_provider();
    let expected = pin.trim().to_ascii_lowercase();
    if expected.len() != 64 {
        return Err("no pinned certificate".to_string());
    }
    let _ = stream.set_read_timeout(Some(read_timeout));
    let _ = stream.set_write_timeout(Some(write_timeout));
    let peer = stream
        .peer_addr()
        .map_err(|_| "no peer address".to_string())?;
    let config = ClientConfig::builder()
        .dangerous()
        .with_custom_certificate_verifier(Arc::new(PinnedVerifier { pin: expected }))
        .with_no_client_auth();
    let name = ServerName::try_from(server_name.to_string())
        .map_err(|_| "bad server name".to_string())?;
    let conn = ClientConnection::new(Arc::new(config), name)
        .map_err(|_| "TLS client setup failed".to_string())?;
    let mut tls = StreamOwned::new(conn, stream);
    while tls.conn.is_handshaking() {
        if tls.conn.complete_io(&mut tls.sock).is_err() {
            return Err("TLS handshake failed".to_string());
        }
    }
    Ok(LinkStream {
        inner: LinkInner::Client(Box::new(tls)),
        peer,
    })
}

/// The file holding the dedicated Ed25519 update signing key (32 raw bytes,
/// base64 text). Never in the repo; created 0600 on first use.
pub fn update_signing_key_path() -> PathBuf {
    nexus::app_support_dir()
        .join("nexus")
        .join("update_signing.key")
}

pub fn load_or_create_update_signing_key_at(path: &Path) -> SigningKey {
    if let Ok(raw) = fs::read_to_string(path) {
        if let Ok(bytes) = STANDARD.decode(raw.trim()) {
            if bytes.len() == 32 {
                let mut seed = [0u8; 32];
                seed.copy_from_slice(&bytes);
                set_0600(path);
                return SigningKey::from_bytes(&seed);
            }
        }
    }
    let mut seed = [0u8; 32];
    OsRng.fill_bytes(&mut seed);
    let encoded = STANDARD.encode(seed);
    let _ = write_0600(path, encoded.as_bytes());
    SigningKey::from_bytes(&seed)
}

pub fn load_or_create_update_signing_key() -> SigningKey {
    load_or_create_update_signing_key_at(&update_signing_key_path())
}

pub fn update_public_key_b64(key: &SigningKey) -> String {
    STANDARD.encode(key.verifying_key().to_bytes())
}

pub fn sign_update_payload(key: &SigningKey, payload: &str) -> String {
    STANDARD.encode(key.sign(payload.as_bytes()).to_bytes())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_dir(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("nexus-link-tls-{tag}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn mismatched_or_corrupt_identity_files_are_replaced_not_fatal() {
        let base = temp_dir("mismatch");
        let a_dir = base.join("a");
        let b_dir = base.join("b");
        let mix_dir = base.join("mix");
        let a = load_or_create_identity_at(&a_dir).unwrap();
        let b = load_or_create_identity_at(&b_dir).unwrap();
        assert_ne!(a.fingerprint, b.fingerprint);
        fs::create_dir_all(&mix_dir).unwrap();
        fs::write(mix_dir.join("link.crt"), &a.cert_pem).unwrap();
        fs::write(mix_dir.join("link.key"), &b.key_pem).unwrap();
        let loaded = load_or_create_identity_at(&mix_dir).unwrap();
        // A mismatched cert/key pair must never be served or panic the PC.
        assert_ne!(loaded.fingerprint, a.fingerprint, "stale cert kept with wrong key");
        let _ = server_config(&loaded);
        let _ = fs::remove_dir_all(&base);
    }
}
