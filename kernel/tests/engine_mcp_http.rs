//! Public crate qualification for the isolated remote MCP Streamable HTTP + OAuth 2.0 server,
//! verifying complete port/credential isolation from `observer_http`.

use loop_decision_kernel::{
    engine::{
        EngineConfig, Store, federation, http,
        mcp_http::{self, McpHttpConfig},
        mcp_surface::Surface,
    },
    observer_http,
};
use serde_json::{Value, json};
use std::{
    io::{Read, Write},
    net::{SocketAddr, TcpStream},
    sync::{Arc, atomic::AtomicU64},
    time::Duration,
};

fn raw_http(
    addr: SocketAddr,
    method: &str,
    target: &str,
    auth: Option<&str>,
    content_type: Option<&str>,
    body: &str,
) -> (u16, String, String) {
    let mut stream = TcpStream::connect(addr).unwrap();
    stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .unwrap();
    let mut req = format!("{method} {target} HTTP/1.1\r\nHost: 127.0.0.1\r\n");
    if let Some(a) = auth {
        req.push_str(&format!("Authorization: {a}\r\n"));
    }
    if let Some(ct) = content_type {
        req.push_str(&format!("Content-Type: {ct}\r\n"));
    }
    if !body.is_empty() {
        req.push_str(&format!("Content-Length: {}\r\n", body.len()));
    }
    req.push_str("Connection: close\r\n\r\n");
    req.push_str(body);
    stream.write_all(req.as_bytes()).unwrap();
    stream.flush().unwrap();

    let mut resp = String::new();
    stream.read_to_string(&mut resp).unwrap();
    let (head, body_out) = resp.split_once("\r\n\r\n").unwrap();
    let status: u16 = head
        .lines()
        .next()
        .unwrap()
        .split_whitespace()
        .nth(1)
        .unwrap()
        .parse()
        .unwrap();
    (status, head.to_owned(), body_out.to_owned())
}

#[test]
fn mcp_http_and_observer_http_maintain_strict_port_and_token_isolation() {
    let dir = tempfile::tempdir().unwrap();
    let db_path = dir.path().join("engine.sqlite3");
    let pin_path = dir.path().join("mcp-oauth.pin");
    std::fs::write(&pin_path, "pin-isolation-9988\n").unwrap();

    let observer_token = "observer_private_token_0123456789abcdef";
    let mut cfg = EngineConfig::for_tests(db_path.clone(), observer_token, "claude".into(), "agy".into());
    cfg.mcp_http_enabled = true;
    cfg.mcp_http_port = 0;
    cfg.mcp_public_url = Some("https://loop-hub.example.ts.net".into());
    cfg.mcp_oauth_pin_file = pin_path;

    let store = Arc::new(Store::open(&db_path).unwrap().with_host("imac"));
    let router = Arc::new(federation::Router::new(
        federation::FederationConfig::local_only("imac"),
    ));
    let surface = Arc::new(
        Surface::new(Arc::clone(&store))
            .with_config(&cfg)
            .with_federation(router)
            .without_exec_socket(),
    );

    // Start private observer_http on port A.
    let obs_runtime = observer_http::Runtime::default();
    let heartbeat = Arc::new(AtomicU64::new(0));
    let make_cb = || {
        http::callback_with_surface(
            Arc::clone(&store),
            observer_token.to_owned(),
            Arc::clone(&heartbeat),
            Some(Arc::clone(&surface)),
        )
    };
    let bound = obs_runtime
        .invoke(
            "observer_http.bind",
            &json!({"port": 0, "audit_methods": false}),
            make_cb(),
        )
        .unwrap();
    obs_runtime
        .invoke("observer_http.start", &bound, make_cb())
        .unwrap();
    let obs_port = bound["address"][1].as_u64().unwrap() as u16;
    let obs_addr: SocketAddr = format!("127.0.0.1:{obs_port}").parse().unwrap();

    // Start remote mcp_http on port B.
    let mcp_cfg = McpHttpConfig::from_engine_config(&cfg).unwrap();
    let mcp_server = mcp_http::start(mcp_cfg, Arc::clone(&surface)).unwrap();
    let mcp_addr = mcp_server.local_addr();
    assert_ne!(obs_addr.port(), mcp_addr.port());

    // Private observer token MUST NOT authenticate on remote /mcp.
    let (status, head, _) = raw_http(
        mcp_addr,
        "POST",
        "/mcp",
        Some(&format!("Bearer {observer_token}")),
        Some("application/json"),
        r#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#,
    );
    assert_eq!(status, 401);
    assert!(head.contains(
        "WWW-Authenticate: Bearer resource_metadata=\"https://loop-hub.example.ts.net/.well-known/oauth-protected-resource\""
    ));

    // Mint an OAuth Bearer token on mcp_http and verify it works on /mcp,
    // while observer_http continues rejecting the OAuth token on /v1/nodes.
    let (_, _, dcr_body) = raw_http(
        mcp_addr,
        "POST",
        "/oauth/register",
        None,
        Some("application/json"),
        r#"{"redirect_uris":["https://oauth-redirect.googleusercontent.com/r/isolation-test"]}"#,
    );
    let client_id = serde_json::from_str::<Value>(&dcr_body).unwrap()["client_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let verifier = "isolation-verifier-0123456789abcdefghijklmnopqrstuvwxyz";
    let challenge = mcp_http::pkce_s256_challenge(verifier);

    let (auth_status, auth_head, _) = raw_http(
        mcp_addr,
        "POST",
        "/oauth/authorize",
        None,
        Some("application/x-www-form-urlencoded"),
        &format!(
            "response_type=code&client_id={client_id}&redirect_uri=https%3A%2F%2Foauth-redirect.googleusercontent.com%2Fr%2Fisolation-test&code_challenge={challenge}&code_challenge_method=S256&pin=pin-isolation-9988"
        ),
    );
    assert_eq!(auth_status, 302);
    let loc_line = auth_head
        .lines()
        .find(|l| l.to_ascii_lowercase().starts_with("location:"))
        .unwrap();
    let code = loc_line.split("code=").nth(1).unwrap().trim();

    let (tok_status, _, tok_body) = raw_http(
        mcp_addr,
        "POST",
        "/oauth/token",
        None,
        Some("application/x-www-form-urlencoded"),
        &format!(
            "grant_type=authorization_code&client_id={client_id}&code={code}&redirect_uri=https%3A%2F%2Foauth-redirect.googleusercontent.com%2Fr%2Fisolation-test&code_verifier={verifier}"
        ),
    );
    assert_eq!(tok_status, 200);
    let oauth_access = serde_json::from_str::<Value>(&tok_body).unwrap()["access_token"]
        .as_str()
        .unwrap()
        .to_owned();

    // OAuth token works on mcp_http /mcp...
    let (mcp_ok, _, mcp_body) = raw_http(
        mcp_addr,
        "POST",
        "/mcp",
        Some(&format!("Bearer {oauth_access}")),
        Some("application/json"),
        r#"{"jsonrpc":"2.0","id":10,"method":"ping"}"#,
    );
    assert_eq!(mcp_ok, 200);
    assert_eq!(
        serde_json::from_str::<Value>(&mcp_body).unwrap()["id"],
        json!(10)
    );

    // ...and OAuth token is rejected on private observer_http, while observer_token still works there!
    let (obs_reject, _, _) = raw_http(
        obs_addr,
        "GET",
        "/v1/nodes?node=local",
        Some(&format!("Bearer {oauth_access}")),
        None,
        "",
    );
    assert_eq!(obs_reject, 401);

    let (obs_ok, _, _) = raw_http(
        obs_addr,
        "GET",
        "/v1/nodes?node=local",
        Some(&format!("Bearer {observer_token}")),
        None,
        "",
    );
    assert_eq!(obs_ok, 200);

    mcp_server.stop();
    obs_runtime
        .invoke("observer_http.close", &bound, make_cb())
        .unwrap();
}
