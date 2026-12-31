"""Prepare the macOS viewer's pinned RustDesk client sources in the build tree.

No install, network runtime, or upstream checkout modifications. The separately
fetched source can be replaced with local checkouts using the two options.
"""
import argparse
import hashlib
from pathlib import Path
import shutil
import subprocess

HERE = Path(__file__).resolve().parent
OUT = HERE.parent / ".build" / "sdk-check"
CLIENT = "c8fcee54fa301850cbe22190e0c2dc38ba4f67bf"
COMMON = "4aa4ed26519b15ede45ca3fa5b955c687b4cd3ae"


def checkout(repo, name, rev):
    if repo is None:
        repo = OUT.parent / ("source-" + name)
        if not (repo / ".git").exists():
            repo.mkdir(parents=True, exist_ok=True)
            subprocess.run(["git", "init", "-q", repo], check=True)
        if subprocess.run(["git", "-C", repo, "cat-file", "-e", rev], stderr=subprocess.DEVNULL).returncode:
            subprocess.run(["git", "-C", repo, "fetch", "--depth=1", "--no-tags",
                            f"https://github.com/rustdesk/{name}.git", rev], check=True)
    return repo


def blob(repo, rev, path):
    return subprocess.check_output(["git", "-C", repo, "show", f"{rev}:{path}"])


def export(repo, rev, dest, paths):
    dest.mkdir(parents=True, exist_ok=True)
    archive = subprocess.run(["git", "-C", repo, "archive", rev, *paths],
                             stdout=subprocess.PIPE, check=True)
    subprocess.run(["tar", "-xf", "-", "-C", dest], input=archive.stdout, check=True)


def section(lines, start, end):
    return "".join(lines[start - 1:end])


def prepare(client, common):
    src = OUT / "src"
    src.mkdir(parents=True, exist_ok=True)
    export(client, CLIENT, OUT, ["libs/base", "LICENCE"])
    export(common, COMMON, OUT / "libs/hbb_common", ["src", "protos", "build.rs", "Cargo.toml"])
    # Explicit intermediate pointer for the macOS libc signature on Rust 1.95.
    platform = OUT / "libs/base/src/platform/mod.rs"
    platform.write_text(platform.read_text().replace(
        "breakdown_signal_handler as _", "breakdown_signal_handler as *const () as _"))
    # The workspace, not the submodule, supplies the pinned upstream patches.
    submanifest = OUT / "libs/hbb_common/Cargo.toml"
    submanifest.write_text(submanifest.read_text().split("[patch.crates-io]")[0])
    # This edition must not ship any public coordinator, STUN or TURN defaults.
    cfg = OUT / "libs/hbb_common/src/config.rs"
    config = cfg.read_text()
    start = config.index("pub const RENDEZVOUS_SERVERS:")
    end = config.index("\n", start)
    cfg.write_text(config[:start] + "pub const RENDEZVOUS_SERVERS: &[&str] = &[];" + config[end:])
    ice = OUT / "libs/hbb_common/src/webrtc.rs"
    webrtc = ice.read_text()
    start = webrtc.index("static DEFAULT_ICE_SERVERS:")
    end = webrtc.index("];", start) + 2
    ice.write_text(webrtc[:start] + "static DEFAULT_ICE_SERVERS: [&str; 0] = [];" + webrtc[end:])
    # No unconfigured external resolution service, even on an IPv6-only Mac.
    sockets = OUT / "libs/hbb_common/src/socket_client.rs"
    net = sockets.read_text()
    before = net.index("                let resolved_target = query_nip_io")
    after = net.index("\n            }", before)
    sockets.write_text(net[:before] + '                anyhow::bail!("Incompatible address families");' + net[after:])
    shutil.copyfile(HERE / "Cargo.toml.in", OUT / "Cargo.toml")
    shutil.copyfile(HERE / "Cargo.lock", OUT / "Cargo.lock")
    for f in (HERE / "src").glob("*.rs"):
        shutil.copyfile(f, src / f.name)

    def source(name, expected):
        data = blob(client, CLIENT, "src/" + name + ".rs")
        if hashlib.sha256(data).hexdigest() != expected:
            raise ValueError("Unexpected upstream source: " + name)
        return data.decode().splitlines(keepends=True)

    c = source("client", "e167cb2af787f02f8ec2ba192c5fc519fd87231cb6b34b9d87f13e61d47f9399")
    helpers = source("common", "62dd4afe60f965d286353b93c8de6edd73d40194ad6188f1e676535dfca2cd8c")
    kcp = source("kcp_stream", "3970bfdce2874808a595492520a20dcde12412cbd28ba74e45dea39cc15b038b")
    (src / "kcp_stream.rs").write_text(section(kcp, 1, 194))
    (src / "protocol.rs").write_text("".join(section(helpers, a, b) for a, b in [
        (1017, 1020), (1027, 1039), (2161, 2165), (2204, 2225), (2312, 2383), (2397, 2465), (2902, 3017)]))
    # Keep upstream transport races, KCP and identity verification. Replace the
    # desktop entry points only. No direct-IP route, alternate ID or public pool.
    segments = [
        section(c, 190, 370), section(c, 373, 435),
        '        let rendezvous_server = request()?.directory()?;\n',
        '        let servers = Vec::<String>::new();\n        let contained = true;\n',
        section(c, 498, 839), '        }\n',
        # Encrypted TCP remains mandatory unless the user has explicitly
        # imported a classic OSS profile. Both paths check the peer signature.
        section(c, 844, 844),
        '        let mut socket = socket.map_err(|_| TransportFailure::DirectoryUnavailable)?;\n',
        '        let my_addr = socket.local_addr();\n',
        section(c, 847, 862), section(c, 864, 866),
        '        prepare_directory(&mut socket, request()?).await?;\n',
        section(c, 894, 1005),
        '                            return Err(TransportFailure::lookup(&ph).into());\n',
        section(c, 1024, 1354),
        '            return Err(TransportFailure::DirectoryUnavailable.into());\n',
        section(c, 1356, 1568),
        '                    if e.is::<TransportFailure>() { return Err(e); }\n',
        '                    return Err(TransportFailure::RelayUnavailable.into());\n',
        section(c, 1570, 1573),
        '                return Err(TransportFailure::DirectUnavailable.into());\n',
        section(c, 1575, 1799),
        '        let relay_server = request()?.relay(&relay_server)?;\n',
        section(c, 1800, 1807),
        '                .map_err(|_| TransportFailure::DirectoryUnavailable)?;\n',
        '            prepare_directory(&mut socket, request()?).await?;\n',
        section(c, 1813, 1864),
        '        let relay_server = request()?.relay(&relay_server)?;\n',
        section(c, 1866, 1871),
        '        .map_err(|_| TransportFailure::RelayUnavailable)?;\n',
        section(c, 1873, 1883), '}\n', section(c, 5476, 5594)
    ]
    viewer = "".join(segments).replace("impl Interface", "NativeViewer")
    # Classic OSS sends the signed peer binding in its response rather than
    # authenticating a TCP stream. Never consume an unsigned route as trusted.
    for token, guard in [
        ("peer_nat_type = ph.nat_type();",
         "verify_oss_answer(request()?, &ph.pk, Some(&ph.socket_addr))?;"),
        ("Some(rendezvous_message::Union::RelayResponse(rr)) => {",
         "verify_oss_answer(request()?, rr.pk(), None)?;"),
    ]:
        if viewer.count(token) != 1:
            raise ValueError("Upstream rendezvous response changed")
        if token.endswith("{"):
            viewer = viewer.replace(token, token + "\n                        " + guard)
        else:
            viewer = viewer.replace(token, guard + "\n                            " + token)
    # A TCP proxy may accept the socket and close without delivering
    # the host's first signed packet. Retry only this pre-auth condition,
    # never a bad signature or any response involving a password.
    patches = [
        ("'punch_attempts: for i in 1..=3 {",
         """let auto_oss = request()?.oss() && request()?.strategy == Strategy::PreferDirect && !interface.is_force_relay();
        let deadline = start + Duration::from_millis(DIRECT_MS);
        'punch_attempts: for i in 1..=3 {
            if auto_oss && Instant::now() >= deadline { return Err(PunchExpired.into()); }"""),
        ("let attempt_deadline = Instant::now() + Duration::from_millis((i * 3000) as u64);",
         """let attempt_deadline = Instant::now() + Duration::from_millis((i * 3000) as u64);
            let attempt_deadline = if auto_oss { deadline.min(attempt_deadline) } else { attempt_deadline };"""),
        ("if peer_addr.port() == 0 {", """if auto_oss && peer_addr.port() == 0 && Instant::now() >= deadline {
            return Err(PunchExpired.into());
        }
        if peer_addr.port() == 0 {"""),
        ("let mut direct_futures = Vec::new();", """let bounded = !interface.is_force_relay() && may_retry_absent_greeting(request()?, true, "TCP", relay_server);
        if bounded { connect_timeout = connect_timeout.min(remaining_direct(punch_time_used, start.elapsed())); }
        let mut direct_futures = Vec::new();"""),
        ("if allow_tcp_punch {\n            let fut = connect_tcp_local",
         "if allow_tcp_punch && !interface.is_force_relay() && connect_timeout > 0 {\n            let fut = connect_tcp_local"),
        ("if (interface.is_force_relay() && typ != \"WebRTC\") || conn.is_err() {",
         """if (interface.is_force_relay() && typ != "WebRTC") || conn.is_err() {
            if bounded { record_path("dial", punch_time_used + start.elapsed().as_millis() as u64); }"""),
        ("let res = Self::secure_connection(peer_id, signed_id_pk.clone(), key, &mut conn).await;",
         "let retry = may_retry_absent_greeting(request()?, direct, typ, relay_server);\n        let res = Self::secure_with_path(peer_id, signed_id_pk.clone(), key, &mut conn, direct, if retry { remaining_direct(punch_time_used, start.elapsed()) } else { READ_TIMEOUT }).await;"),
        ("Err(e) if typ == \"WebRTC\" && !relay_server.is_empty() => {",
         "Err(e) if (typ == \"WebRTC\" && !relay_server.is_empty())\n                || (retry && matches!(e.downcast_ref::<TransportFailure>(), Some(TransportFailure::DirectUnavailable))) => {\n                if retry { record_path(\"noGreeting\", punch_time_used + start.elapsed().as_millis() as u64); }"),
        ("Err(relay_e) => {\n                        interface.update_direct(Some(direct));",
         "Err(relay_e) => {\n                        interface.update_direct(Some(direct));\n                        if retry {\n                            if relay_e.is::<TransportFailure>() { return Err(relay_e); }\n                            return Err(TransportFailure::RelayUnavailable.into());\n                        }"),
        ("let rs_pk = get_rs_pk(if key.is_empty() {",
         "Self::secure_with_path(peer_id, signed_id_pk, key, conn, false, READ_TIMEOUT).await\n    }\n\n    async fn secure_with_path(peer_id: &str, signed_id_pk: Vec<u8>, key: &str,\n        conn: &mut Stream, direct: bool, budget: u64) -> ResultType<Option<Vec<u8>>> {\n        let rs_pk = get_rs_pk(if key.is_empty() {"),
        ("match timeout(READ_TIMEOUT, conn.next()).await? {\n            Some(res) => {\n                let bytes = res?;",
         "{\n                let bytes = identity_packet(conn, budget, direct).await?;"),
        ("            }\n            None => {\n                bail!(\"Reset by the peer\");\n            }\n        }\n        Ok(option_pk)",
         "        }\n        Ok(option_pk)"),
    ]
    for token, replacement in patches:
        if viewer.count(token) != 1:
            raise ValueError("Upstream identity handling changed: " + token[:28])
        viewer = viewer.replace(token, replacement)
    # A configured key is required even for the default ID directory. Reject
    # incompatible NAT64 routes instead of using a third-party DNS translator.
    viewer = viewer.replace("config::RS_PUB_KEY", 'bail!("Missing server key")')
    viewer = viewer.replace("ipv4_to_ipv6(relay_server, ipv4 || use_ws_proxy)", "relay_server")
    viewer = viewer.replace("let use_ws_proxy = Config::is_proxy() && is_ws_endpoint(&check_ws(&relay_server));", "")
    viewer = viewer.replace("contained: bool,", "_contained: bool,").replace("ipv4: bool,", "_ipv4: bool,")
    (src / "client.rs").write_text(viewer)


if __name__ == "__main__":
    options = argparse.ArgumentParser()
    options.add_argument("--client", type=Path)
    options.add_argument("--common", type=Path)
    args = options.parse_args()
    prepare(checkout(args.client, "rustdesk", CLIENT), checkout(args.common, "hbb_common", COMMON))
