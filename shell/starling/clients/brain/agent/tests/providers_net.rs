//! The providers' reqwest transport against a local HTTP server: see providers_net_support/mod.rs. It runs when this
//! test binary has a TLS crypto provider (rustls-no-provider: the embedding app installs one at start).

mod providers_net_support;

#[test]
fn reqwest_transport_against_a_local_server() {
    providers_net_support::run(providers_net_support::reqwest_ready());
}
