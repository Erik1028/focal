//! The local CA and the HTTPS certificate.
//!
//! The iPhone already trusts "PhoneCam Local CA" (the Python app made it), so that CA is kept: it is
//! imported once into the app's own data folder. Only the server (leaf) certificate is issued here, and
//! it is re-issued by itself whenever the PC's address is not in it or it is about to expire.

use rcgen::{
    BasicConstraints, CertificateParams, DnType, ExtendedKeyUsagePurpose, IsCa, Issuer, KeyPair, PublicKeyData,
    KeyUsagePurpose, SanType, PKCS_ECDSA_P256_SHA256, PKCS_RSA_SHA256,
};
use rustls::pki_types::{pem::PemObject, CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
use std::{
    fs,
    net::{IpAddr, Ipv4Addr},
    path::{Path, PathBuf},
    sync::Arc,
};
use time::{Duration, OffsetDateTime};
use x509_parser::prelude::{FromDer, GeneralName, X509Certificate};

type Res<T> = Result<T, String>;

fn err<E: std::fmt::Display>(what: &'static str) -> impl Fn(E) -> String {
    move |e| format!("{what}: {e}")
}

pub struct Certs {
    pub tls: Arc<rustls::ServerConfig>,
    /// The CA in DER form: what the iPhone installs.
    pub ca_der: Vec<u8>,
}

/// Loads (or creates) everything needed to serve HTTPS on `ip`.
#[allow(deprecated)] // ring: small, and all a LAN page needs (the deprecation is about post-quantum key exchange)
pub fn prepare(dir: &Path, ip: Ipv4Addr) -> Res<Certs> {
    fs::create_dir_all(dir).map_err(err("certificate folder"))?;
    let ca_pem = dir.join("ca.pem");
    let ca_key = dir.join("ca.key");
    if !(ca_pem.exists() && ca_key.exists()) && !import_ca(dir) {
        create_ca(&ca_pem, &ca_key)?;
    }
    let ca_der = CertificateDer::from_pem_file(&ca_pem).map_err(err("ca.pem"))?;

    let leaf_pem = dir.join("leaf.pem");
    let leaf_key = dir.join("leaf.key");
    if !leaf_is_good(&leaf_pem, &leaf_key, &ca_der, ip) {
        issue_leaf(&ca_der, &ca_key, &leaf_pem, &leaf_key, ip)?;
    }

    let cert = CertificateDer::from_pem_file(&leaf_pem).map_err(err("leaf.pem"))?;
    let key = PrivateKeyDer::from_pem_file(&leaf_key).map_err(err("leaf.key"))?;
    let mut tls = rustls::ServerConfig::builder_with_provider(Arc::new(
        rustls::crypto::ring::default_provider(),
    ))
    .with_safe_default_protocol_versions()
    .map_err(err("TLS"))?
    .with_no_client_auth()
    .with_single_cert(vec![cert], key)
    .map_err(err("TLS certificate"))?;
    tls.alpn_protocols = vec![b"http/1.1".to_vec()]; // WebSockets need HTTP/1.1
    Ok(Certs { tls: Arc::new(tls), ca_der: ca_der.to_vec() })
}

/// Copies the CA of the Python version, so the phone doesn't have to install a new one: from where the
/// single-file editions unpacked themselves (2.0 and older were called PhoneCam), or from the portable
/// folder if this exe was put into it.
fn import_ca(dir: &Path) -> bool {
    let appdata = dir.parent().and_then(Path::parent);
    let mut homes: Vec<PathBuf> = appdata.iter().flat_map(|d| [d.join("Focal"), d.join("PhoneCam")]).collect();
    if let Ok(exe) = std::env::current_exe() {
        homes.extend(exe.parent().map(Path::to_owned));
    }
    let found = homes.into_iter().map(|h| h.join("app").join("server")).find(|p| is_our_ca(p));
    let Some(src) = found else { return false };
    let ok = fs::copy(src.join("ca.pem"), dir.join("ca.pem")).is_ok()
        && fs::copy(src.join("ca.key"), dir.join("ca.key")).is_ok();
    if ok {
        crate::log(&format!("imported the existing CA from {}", src.display()));
    }
    ok
}

/// The phone will trust this CA for every website, so take only one that Focal itself made.
fn is_our_ca(dir: &Path) -> bool {
    let Ok(der) = CertificateDer::from_pem_file(dir.join("ca.pem")) else { return false };
    let Ok((_, ca)) = X509Certificate::from_der(&der) else { return false };
    let named = ca.subject().iter_common_name().any(|n| matches!(n.as_str(), Ok("PhoneCam Local CA")));
    let Ok(key) = load_ca_key(&dir.join("ca.key")) else { return false };
    named && ca.public_key().raw == key.subject_public_key_info()
}

fn create_ca(pem: &Path, key: &Path) -> Res<()> {
    let kp = KeyPair::generate_for(&PKCS_ECDSA_P256_SHA256).map_err(err("CA key"))?;
    let mut p = CertificateParams::default();
    p.distinguished_name = Default::default();
    p.distinguished_name.push(DnType::CommonName, "PhoneCam Local CA");
    p.is_ca = IsCa::Ca(BasicConstraints::Unconstrained);
    p.key_usages = vec![KeyUsagePurpose::KeyCertSign, KeyUsagePurpose::CrlSign];
    p.not_before = OffsetDateTime::now_utc() - Duration::days(1);
    p.not_after = OffsetDateTime::now_utc() + Duration::days(3650);
    let cert = p.self_signed(&kp).map_err(err("CA"))?;
    fs::write(key, kp.serialize_pem()).map_err(err("ca.key"))?;
    fs::write(pem, cert.pem()).map_err(err("ca.pem"))?;
    crate::log("created a new local CA");
    Ok(())
}

/// Still ours, still valid for a month, and made for this address?
fn leaf_is_good(pem: &Path, key: &Path, ca: &CertificateDer, ip: Ipv4Addr) -> bool {
    if !key.exists() {
        return false;
    }
    let Ok(der) = CertificateDer::from_pem_file(pem) else { return false };
    let (Ok((_, leaf)), Ok((_, ca))) = (X509Certificate::from_der(&der), X509Certificate::from_der(ca))
    else {
        return false;
    };
    let soon = (OffsetDateTime::now_utc() + Duration::days(30)).unix_timestamp();
    if leaf.issuer().as_raw() != ca.subject().as_raw() || leaf.validity().not_after.timestamp() < soon {
        return false;
    }
    match leaf.subject_alternative_name() {
        Ok(Some(san)) => san
            .value
            .general_names
            .iter()
            .any(|n| matches!(n, GeneralName::IPAddress(b) if *b == ip.octets())),
        _ => false,
    }
}

fn issue_leaf(ca_der: &CertificateDer, ca_key: &Path, pem: &Path, key: &Path, ip: Ipv4Addr) -> Res<()> {
    let issuer = Issuer::from_ca_cert_der(ca_der, load_ca_key(ca_key)?).map_err(err("CA certificate"))?;
    let kp = KeyPair::generate_for(&PKCS_ECDSA_P256_SHA256).map_err(err("key"))?;
    let mut p = CertificateParams::new(vec!["localhost".to_string(), "phonecam.local".to_string()])
        .map_err(err("names"))?;
    p.subject_alt_names.push(SanType::IpAddress(IpAddr::V4(Ipv4Addr::LOCALHOST)));
    // all of this PC's addresses, so a saved link keeps working when the PC switches between them
    let mut ips = crate::server::all_ips();
    ips.push(ip);
    ips.sort();
    ips.dedup();
    for ip in ips.into_iter().filter(|ip| !ip.is_loopback()) {
        p.subject_alt_names.push(SanType::IpAddress(IpAddr::V4(ip)));
    }
    p.distinguished_name = Default::default();
    p.distinguished_name.push(DnType::CommonName, "PhoneCam");
    // iOS: a name in the SAN, serverAuth, and at most 398 days
    p.key_usages = vec![KeyUsagePurpose::DigitalSignature];
    p.extended_key_usages = vec![ExtendedKeyUsagePurpose::ServerAuth];
    p.use_authority_key_identifier_extension = true;
    p.not_before = OffsetDateTime::now_utc() - Duration::days(1);
    p.not_after = OffsetDateTime::now_utc() + Duration::days(396);
    let cert = p.signed_by(&kp, &issuer).map_err(err("signing"))?;
    fs::write(key, kp.serialize_pem()).map_err(err("leaf.key"))?;
    fs::write(pem, cert.pem()).map_err(err("leaf.pem"))?;
    crate::log(&format!("issued a certificate for {ip}"));
    Ok(())
}

/// The Python CA key is "BEGIN RSA PRIVATE KEY" (PKCS#1); ring only takes PKCS#8, so wrap it.
fn load_ca_key(path: &Path) -> Res<KeyPair> {
    match PrivateKeyDer::from_pem_file(path).map_err(err("ca.key"))? {
        PrivateKeyDer::Pkcs1(k) => {
            let der = PrivatePkcs8KeyDer::from(pkcs1_to_pkcs8(k.secret_pkcs1_der()));
            KeyPair::from_pkcs8_der_and_sign_algo(&der, &PKCS_RSA_SHA256).map_err(err("CA key"))
        }
        PrivateKeyDer::Pkcs8(k) => KeyPair::try_from(&k).map_err(err("CA key")),
        _ => Err("CA key: unsupported format".into()),
    }
}

fn pkcs1_to_pkcs8(rsa: &[u8]) -> Vec<u8> {
    fn tlv(tag: u8, body: &[u8]) -> Vec<u8> {
        let mut out = vec![tag];
        let n = body.len();
        if n < 0x80 {
            out.push(n as u8);
        } else {
            let be: Vec<u8> = n.to_be_bytes().into_iter().skip_while(|b| *b == 0).collect();
            out.push(0x80 | be.len() as u8);
            out.extend(be);
        }
        out.extend_from_slice(body);
        out
    }
    // version 0, algorithm rsaEncryption + NULL, then the key itself
    const ALG: &[u8] = &[
        0x30, 0x0d, 0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, 0x05, 0x00,
    ];
    let mut body = vec![0x02, 0x01, 0x00];
    body.extend_from_slice(ALG);
    body.extend(tlv(0x04, rsa));
    tlv(0x30, &body)
}
