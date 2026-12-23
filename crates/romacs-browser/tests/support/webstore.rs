//! The Chrome Web Store's install API, on a page at the store's own origin
//! that a loopback server answers for.
use std::net::TcpStream;
use std::sync::Arc;
use std::sync::atomic::Ordering;

use romacs_browser_proto::{Push, Request};
use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, PrivateKeyDer};

use crate::http::{answer, http_response, serve};
use crate::runtime::cef;
use crate::session::{Launch, evaluate_call, scratch, shut, spawn_with, staged, value_of, viewport};

/// The loopback certificate, whose names Chromium is told not to check.
fn tls() -> Arc<rustls::ServerConfig> {
    let chain = CertificateDer::from_pem_slice(include_bytes!("../../../romacs-vm/tests/fixtures/tls/server.pem")).expect("certificate");
    let key = PrivateKeyDer::from_pem_slice(include_bytes!("../../../romacs-vm/tests/fixtures/tls/server-key.pem")).expect("key");
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    Arc::new(rustls::ServerConfig::builder_with_provider(provider).with_safe_default_protocol_versions().expect("protocols")
        .with_no_client_auth().with_single_cert(vec![chain], key).expect("config"))
}

/// "Add to Chrome" calls `chrome.webstorePrivate`, whose install prompt
/// libcef shows on a browser window a windowless page lacks, and crashed the
/// helper. Chromium gives the API to the store's own origin alone, which may
/// not see it, from the document's first script on.
#[test]
fn the_web_store_cannot_prompt_an_install() {
    const STORE: &str = "https://chromewebstore.google.com";
    let Some(runtime) = cef() else { return };
    let dir = scratch("webstore");
    let config = tls();
    let (port, stop) = serve(move |stream: TcpStream| {
        let tls = rustls::ServerConnection::new(Arc::clone(&config)).expect("connection");
        answer(rustls::StreamOwned::new(tls, stream), |_| http_response("200 OK", "Content-Type: text/html\r\n",
            "<!doctype html><title>Store</title><script>window.first = typeof chrome.webstorePrivate</script>"));
    });
    // Every name is the loopback server's, past any system proxy: the page needs no network.
    let switches = vec!["--ignore-certificate-errors".into(), "--no-proxy-server".into(), format!("--host-resolver-rules=MAP * 127.0.0.1:{port}")];
    let staged = staged(&runtime, &dir.join("staged"));
    let (child, mut session, _) = spawn_with(&staged, &dir.join("profile"), &Launch { switches, ..Launch::default() });
    session.until("Ready", |push| matches!(push, Push::Ready { .. }));
    session.send(&Request::Open { page: 1, url: format!("{STORE}/"), viewport: viewport(), hidden: false, load: 1 });
    session.wait_for_load(1, 1);
    evaluate_call(&mut session, 1, "[location.origin, window.first, typeof chrome.webstorePrivate]");
    assert_eq!(value_of(&mut session, 1), serde_json::json!([STORE, "undefined", "undefined"]));
    stop.store(true, Ordering::Release);
    shut(child, session);
}
