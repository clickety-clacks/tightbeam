use ureq::rustls::{ClientConfig, NamedGroup, RootCertStore};

#[test]
fn default_tls_config_prefers_hybrid_with_classical_fallback() {
    // WebSocket TLS builds this default config; the vendored HTTP client uses
    // the same aws-lc-rs provider explicitly.
    let config = ClientConfig::builder()
        .with_root_certificates(RootCertStore::empty())
        .with_no_client_auth();
    let groups: Vec<_> = config
        .crypto_provider()
        .kx_groups
        .iter()
        .map(|group| group.name())
        .collect();
    assert_eq!(groups[0], NamedGroup::X25519MLKEM768);
    assert_eq!(groups[1], NamedGroup::X25519);
}
