# checks.x86_64-linux.caddy: ../caddy.nix + ../crowdsec.nix without secrets and without the
# internet. Three VMs:
#   acme: pebble (fake Let's Encrypt) + pebble-challtestsrv (DNS for the DNS-01 TXT records, every
#         name resolves to the NAS), and the "internet" client.
#   ha:   a fake Home Assistant (plain HTTP on 8123, an ACME-answering :80 the NAS must not use),
#         and a LAN client (192.168.178.50).
#   nas:  the two modules, stub backends on the production ports, nas.notify via fake-ha.
# What it proves and what it cannot: ../TESTS.md. The test script is ./caddy.py.
{ pkgs, inputs }:
let
  lib = pkgs.lib;
  testCerts = import "${pkgs.path}/nixos/tests/common/acme/server/snakeoil-certs.nix";

  # Test CA + leaf for the fake HA (smart.abdinghoff.org) and a self-signed one for zellij.
  tlsFixtures = pkgs.runCommand "caddy-test-tls" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out && cd $out
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=ha-test-ca \
      -keyout ca.key -out ca.pem
    openssl req -newkey rsa:2048 -nodes -subj /CN=smart.abdinghoff.org -keyout ha.key -out ha.csr
    printf 'subjectAltName=DNS:smart.abdinghoff.org\n' > ext
    openssl x509 -req -in ha.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 3650 \
      -extfile ext -out ha.pem
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=zellij \
      -keyout zellij.key -out zellij.pem
    chmod 644 *
  '';

  # Echo backend: answers with what it was asked (port, Host, X-Forwarded-*), does Range on
  # /big, a websocket handshake on /socket, and counts uploaded bytes.
  echoServer = pkgs.writeText "echo.py" ''
    import base64, hashlib, http.server, json, os, socketserver, ssl, sys, threading

    BIG = bytes(range(256)) * 8192  # 2 MiB


    class H(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def info(self, **extra):
            d = {"port": self.server.server_address[1], "path": self.path,
                 "host": self.headers.get("Host"), "xff": self.headers.get("X-Forwarded-For"),
                 "xfp": self.headers.get("X-Forwarded-Proto"), "xfh": self.headers.get("X-Forwarded-Host"),
                 "cookie": self.headers.get("Cookie"),
                 "ce": self.headers.get("Content-Encoding"), "peer": self.client_address[0]}
            d.update(extra)
            return d

        def send(self, code, body, ctype="application/json", headers=()):
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            # Backends may send their own HSTS (Immich 4 does, a year): the edge's value must win.
            self.send_header("Strict-Transport-Security", "max-age=31536000")
            for k, v in headers:
                self.send_header(k, v)
            self.end_headers()
            self.wfile.write(body)

        def do_GET(self):
            if self.headers.get("Upgrade", "").lower() == "websocket":
                key = self.headers["Sec-WebSocket-Key"]
                acc = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
                self.send_response(101)
                self.send_header("Upgrade", "websocket")
                self.send_header("Connection", "Upgrade")
                self.send_header("Sec-WebSocket-Accept", acc)
                self.send_header("X-Echo-Port", str(self.server.server_address[1]))
                self.end_headers()
                self.wfile.flush()
                return
            if self.path.startswith("/.well-known/acme-challenge/"):
                return self.send(200, ("ha-challenge:" + self.path).encode(), "text/plain")
            if self.path == "/big":
                rng = self.headers.get("Range")
                if rng and rng.startswith("bytes="):
                    a, b = rng[6:].split("-")
                    a = int(a); b = int(b) if b else len(BIG) - 1
                    part = BIG[a:b + 1]
                    return self.send(206, part, "application/octet-stream",
                                     [("Content-Range", f"bytes {a}-{b}/{len(BIG)}"), ("Accept-Ranges", "bytes")])
                return self.send(200, BIG, "application/octet-stream", [("Accept-Ranges", "bytes")])
            self.send(200, json.dumps(self.info()).encode())

        def do_POST(self):
            n = int(self.headers.get("Content-Length", 0))
            got = 0
            while got < n:
                chunk = self.rfile.read(min(65536, n - got))
                if not chunk:
                    break
                got += len(chunk)
            self.send(200, json.dumps(self.info(received=got)).encode())

        do_PUT = do_POST

        def log_message(self, *a):
            pass


    class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
        daemon_threads = True
        allow_reuse_address = True


    def serve(addr, port, cert=None, key=None):
        s = S((addr, port), H)
        if cert:
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.load_cert_chain(cert, key)
            s.socket = ctx.wrap_socket(s.socket, server_side=True)
        threading.Thread(target=s.serve_forever, daemon=True).start()


    # argv: addr port[:cert:key] ...
    addr = sys.argv[1]
    for spec in sys.argv[2:]:
        p = spec.split(":")
        serve(addr, int(p[0]), *(p[1:3] if len(p) == 3 else []))
    threading.Event().wait()
  '';

  # lego's exec provider against challtestsrv. It also checks that each name got the token of
  # the zone that owns its _acme-challenge record (photos: dmnd.sh, by the CNAME delegation),
  # and logs only the verdict.
  dnsHook = pkgs.writeShellScript "dns-hook.sh" ''
    set -euo pipefail
    tok=$(cat "$HETZNER_API_TOKEN_FILE")
    case "$2" in
      *.dmnd.sh. | _acme-challenge.photos.abdinghoff.org.) want=fake-dmnd-token ;;
      *) want=fake-abdinghoff-token ;;
    esac
    if [ "$tok" != "$want" ]; then
      echo "ZONE-MISMATCH $2" >&2
      exit 1
    fi
    echo "ZONE-OK $1 $2" >&2
    if [ "$1" = present ]; then
      ${pkgs.curl}/bin/curl -sf --data @- http://acme.test:8055/set-txt <<EOF
    {"host": "$2", "value": "$3"}
    EOF
    else
      ${pkgs.curl}/bin/curl -sf --data @- http://acme.test:8055/clear-txt <<EOF
    {"host": "$2"}
    EOF
    fi
  '';
in
pkgs.testers.runNixOSTest {
  name = "nas-caddy";

  nodes = {
    acme =
      { nodes, ... }:
      {
        imports = [ "${pkgs.path}/nixos/tests/common/acme/server" ];
        networking.nameservers = lib.mkForce [ "127.0.0.1" ];
        networking.firewall.allowedTCPPorts = [
          53
          8055
        ];
        networking.firewall.allowedUDPPorts = [ 53 ];
        systemd.services.pebble-challtestsrv = {
          wantedBy = [ "multi-user.target" ];
          before = [ "pebble.service" ];
          serviceConfig = {
            # pebble 2.10 renamed -dns01 to -dnsserver and added a DoH listener (off here: no cert).
            ExecStart = "${pkgs.pebble}/bin/pebble-challtestsrv -dnsserver :53 -doh '' -defaultIPv6 '' -defaultIPv4 ${nodes.nas.networking.primaryIPAddress}";
            AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
          };
        };
        environment.systemPackages = [
          pkgs.curl
          pkgs.openssl
        ];
      };

    ha =
      { ... }:
      {
        # Second address on the shared segment: the LAN client for zellij's allow-list.
        networking.interfaces.eth1.ipv4.addresses = [
          {
            address = "192.168.178.50";
            prefixLength = 24;
          }
        ];
        networking.firewall.allowedTCPPorts = [
          80
          8123
        ];
        # HA serves plain HTTP on 8123 since 2026-12-05 (LAN-only, no cert of its own). Its :80
        # answers ACME paths, so the test can prove the NAS no longer passes them through.
        systemd.services.fake-ha = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${echoServer} 0.0.0.0 80 8123";
        };
        environment.systemPackages = [ pkgs.curl ];
      };

    nas =
      { lib, nodes, ... }:
      {
        imports = [
          ../caddy.nix
          ../crowdsec.nix
          (import ./fake-ha.nix { inherit inputs; }) # nas.notify (onFailure of acme + caddy)
        ];
        networking.interfaces.eth1.ipv4.addresses = [
          {
            address = "192.168.178.161";
            prefixLength = 24;
          }
        ];

        nas.caddy = {
          acme = {
            staging = false; # pebble instead
            useSops = false;
            credentialFiles = {
              dmnd = pkgs.writeText "dmnd-token" "fake-dmnd-token";
              abdinghoff = pkgs.writeText "abdinghoff-token" "fake-abdinghoff-token";
            };
          };
          homeAssistant.address = nodes.ha.networking.primaryIPAddress;
          # One host in the list (the matcher), photos not (the production default).
          brotliBlockHosts = [ "seerr.dmnd.sh" ];
        };

        # pebble and challtestsrv instead of Let's Encrypt and Hetzner.
        security.acme.defaults = {
          server = lib.mkForce "https://acme.test/dir";
          dnsProvider = lib.mkForce "exec";
          dnsResolver = lib.mkForce "${nodes.acme.networking.primaryIPAddress}:53";
          dnsAuthoritativePropagationCheck = false;
          dnsRecursivePropagationCheck = false;
          environmentFile = lib.mkForce (
            pkgs.writeText "exec.env" ''
              EXEC_PATH=${dnsHook}
              EXEC_POLLING_INTERVAL=1
              EXEC_PROPAGATION_TIMEOUT=1
              EXEC_SEQUENCE_INTERVAL=1
            ''
          );
        };
        # pebble's web front end (acme.test) and the fake HA's CA.
        security.pki.certificateFiles = [
          testCerts.ca.cert
          "${tlsFixtures}/ca.pem"
        ];

        # Offline: no hub (collections, parsers) and no Central API. LAPI, bouncer, acquisition
        # and decisions work without them.
        services.crowdsec.settings.config.api.server.online_client.credentials_path = lib.mkForce null;
        systemd.services.crowdsec-setup.serviceConfig.ExecStart = lib.mkForce (
          pkgs.writeShellScript "crowdsec-setup-offline" ''
            set -eu
            # An empty hub index: the engine refuses to start without one (`cscli hub update`
            # downloads the real one on the NAS).
            mkdir -p /var/lib/crowdsec/data/hub
            idx=/var/lib/crowdsec/data/hub/.index.json
            [ -s $idx ] || echo '{"parsers":{},"scenarios":{},"collections":{},"postoverflows":{},"contexts":{},"appsec-configs":{},"appsec-rules":{}}' > $idx
            f=/var/lib/crowdsec/data/local_api_credentials.yaml
            [ -s $f ] || ${pkgs.crowdsec}/bin/cscli machines add nas --auto --file $f
          ''
        );
        services.crowdsec.autoUpdateService = lib.mkForce false;

        # The reader of the alert export (security-watch runs as jonaa).
        users.users.jonaa.isNormalUser = true;

        # A host port outside the edge (stands in for ssh/SMB): a ban must not close it.
        networking.firewall.allowedTCPPorts = [ 9999 ];
        systemd.services.other-port = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${echoServer} 0.0.0.0 9999";
        };

        # The projects' VM (roam/projects.nix), as far as Caddy sees it.
        networking.interfaces.lo.ipv4.addresses = [
          {
            address = "10.77.5.2";
            prefixLength = 32;
          }
          # Archive Browser's (roam/archive-browser.nix).
          {
            address = "10.77.2.2";
            prefixLength = 32;
          }
        ];
        systemd.services.dev-server = {
          wantedBy = [ "multi-user.target" ];
          after = [ "network.target" ];
          serviceConfig = {
            ExecStart = "${pkgs.python3}/bin/python3 ${echoServer} 10.77.5.2 3000 2999";
            Restart = "on-failure";
          };
        };

        systemd.services.archive-dev-server = {
          wantedBy = [ "multi-user.target" ];
          after = [ "network.target" ];
          serviceConfig = {
            ExecStart = "${pkgs.python3}/bin/python3 ${echoServer} 10.77.2.2 5180 5179 8180";
            Restart = "on-failure";
          };
        };

        # The backends on their production ports, loopback only (zellij over TLS).
        systemd.services.backends = {
          wantedBy = [ "multi-user.target" ];
          before = [ "caddy.service" ];
          serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${echoServer} 127.0.0.1 8096 8989 7878 5055 2283 28981 5232 8234 9091 17170 8082:${tlsFixtures}/zellij.pem:${tlsFixtures}/zellij.key";
        };

        environment.systemPackages = [
          pkgs.curl
          pkgs.openssl
          pkgs.jq
        ];
        virtualisation.memorySize = 2048;
      };
  };

  testScript = builtins.readFile ./caddy.py;
}
