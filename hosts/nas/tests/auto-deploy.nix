# checks.x86_64-linux.auto-deploy: auto-deploy.nix's lanes against stand-ins for GitHub and FlakeHub.
#   - the requests: a missing token, conditional polls (304), statuses posted only when they change,
#     a commit that is not on main, requests by an untrusted creator ignored
#   - window waits for every in-use check and then its quiet minutes; asap waits only for what the
#     release interrupts (dry-activate's lists); now waits for neither, but for hard locks
#   - a release takes now over window over asap from its requests: a window request holds an asap one
#   - a hand deploy holds every lane until a release is that system or a later `now` request
#   - a release that changes a stateful package is refused; a failed unit rolls back, but not once a
#     database may have migrated; dry-activate mode switches nothing
#   - running.json, what the dashboard shows: the release and its commit with jj's change IDs, a hand deploy
#   - real switches between NixOS systems, with the health check and pushes
# The releases are variants of the machine's own system (extendModules), registered in its store but
# not part of its closure. The test script itself is ./auto-deploy.py.
{ pkgs, inputs }:
let
  # GitHub's deployments API and FlakeHub's release API, as far as nas-auto-deploy and fh use them.
  # State comes from /var/lib/stub/state.json (written by the test); posted statuses go to
  # statuses.json, every request to requests.jsonl.
  stub = pkgs.writeText "auto-deploy-stub.py" ''
    import hashlib
    import json
    import re
    import urllib.parse
    from http.server import BaseHTTPRequestHandler, HTTPServer

    DIR = "/var/lib/stub"
    REPO = "/repos/zeratax/deployments"
    FLAKE = "/f/zeratax/deployments"


    def load(name, default):
        try:
            with open(f"{DIR}/{name}") as f:
                return json.load(f)
        except FileNotFoundError:
            return default


    class Handler(BaseHTTPRequestHandler):
        def reply(self, code, body=None, headers=None):
            data = b"" if body is None else json.dumps(body).encode()
            self.send_response(code)
            for k, v in (headers or {}).items():
                self.send_header(k, v)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return code

        def log(self, code):
            with open(f"{DIR}/requests.jsonl", "a") as f:
                f.write(json.dumps({"method": self.command, "path": self.path, "code": code}) + "\n")

        def do_GET(self):
            self.log(self.route("GET"))

        def do_POST(self):
            self.log(self.route("POST"))

        def route(self, method):
            state = load("state.json", {})
            url = urllib.parse.urlsplit(self.path)
            path = urllib.parse.unquote(url.path)
            query = urllib.parse.parse_qs(url.query)

            if path.startswith(FLAKE):
                if path == f"{FLAKE}/releases":
                    return self.reply(200, state.get("releases", []))
                m = re.fullmatch(rf"{FLAKE}/=([^/]+)/output/(.+)", path)
                if m and m.group(1) in state.get("paths", {}):
                    return self.reply(200, {"attribute_path": m.group(2), "store_path": state["paths"][m.group(1)]})
                return self.reply(404, {"message": "not found"})

            if self.headers.get("Authorization") != "Bearer test-gh-token":
                return self.reply(401, {"message": "Bad credentials"})

            if method == "GET" and path == f"{REPO}/deployments":
                env = query.get("environment", [None])[0]
                body = [d for d in reversed(state.get("deployments", [])) if d["environment"] == env]
                etag = '"' + hashlib.sha1(json.dumps(body).encode()).hexdigest() + '"'
                if self.headers.get("If-None-Match") == etag:
                    return self.reply(304, None, {"ETag": etag})
                return self.reply(200, body, {"ETag": etag})

            m = re.fullmatch(rf"{REPO}/deployments/(\d+)/statuses", path)
            if m:
                statuses = load("statuses.json", {})
                mine = statuses.setdefault(m.group(1), [])
                if method == "GET":
                    return self.reply(200, list(reversed(mine)))
                n = int(self.headers.get("Content-Length", 0))
                posted = json.loads(self.rfile.read(n))
                mine.append(posted)
                with open(f"{DIR}/statuses.json", "w") as f:
                    json.dump(statuses, f)
                return self.reply(201, posted)

            m = re.fullmatch(rf"{REPO}/compare/([0-9a-f]+)\.\.\.([0-9a-f]+)", path)
            if m:
                commits = state.get("commits", [])
                base, head = m.group(1), m.group(2)
                if base not in commits or head not in commits:
                    return self.reply(404, {"message": "No common ancestor"})
                b, h = commits.index(base), commits.index(head)
                status = "identical" if b == h else ("ahead" if b < h else "behind")
                return self.reply(200, {"status": status})

            return self.reply(404, {"message": "not found"})

        def log_message(self, *args):
            pass


    HTTPServer(("127.0.0.1", 18080), Handler).serve_forever()
  '';

  # A stateful package for the refused release: diff-closures prints it as "jellyfin: ∅ → 9.9".
  # (A file in bin/, so the system path links it and it lands in the closure.)
  fakeJellyfin =
    pkgs.runCommand "jellyfin-9.9" { }
      "mkdir -p $out/bin && touch $out/bin/jellyfin-test";
  fakeImmich = pkgs.runCommand "immich-9.9" { } "mkdir -p $out/bin && touch $out/bin/immich-test";
in
pkgs.testers.runNixOSTest {
  name = "nas-auto-deploy";

  nodes.machine =
    {
      config,
      lib,
      pkgs,
      extendModules,
      ...
    }:
    let
      sleep = "${pkgs.coreutils}/bin/sleep infinity";
      # A release: this system with a change. Not part of the machine's closure (that would put
      # every release's packages into the running system and into each closure diff).
      release =
        change:
        (extendModules {
          modules = [
            {
              nas.autoDeploy.action = lib.mkForce "switch";
              virtualisation.additionalPaths = lib.mkForce [ ];
              environment.etc."test-releases.json".enable = false;
            }
            change
          ];
        }).config.system.build.toplevel;
      broken = {
        imports = [
          (mark "pi-roam" "4")
          (mark "unrelated" "3")
        ];
        systemd.services.broken = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            Type = "oneshot";
            ExecStart = "${pkgs.coreutils}/bin/false";
          };
        };
      };
      mark = unit: value: { systemd.services.${unit}.environment.MARK = lib.mkForce value; };
      releases = {
        # what the owner switches to by hand: the deployer in switch mode, nothing else changed
        sw = release { };
        # restarts pi-roam
        sw-roam = release (mark "pi-roam" "2");
        # restarts pi-roam (again) and an unrelated unit
        sw-other = release {
          imports = [
            (mark "pi-roam" "3")
            (mark "unrelated" "2")
          ];
        };
        # changes a stateful package
        sw-jellyfin = release {
          imports = [
            (mark "pi-roam" "3")
            (mark "unrelated" "2")
          ];
          environment.systemPackages = [ fakeJellyfin ];
        };
        # a unit that fails
        sw-broken = release broken;
        # the same with a new Immich, whose database migrates on the first start
        sw-migrating = release {
          imports = [ broken ];
          environment.systemPackages = [ fakeImmich ];
        };
        # a hand deploy no release is
        hand = release {
          imports = [
            (mark "pi-roam" "3")
            (mark "unrelated" "2")
          ];
          environment.etc."hand-deploy".text = "by hand\n";
        };
      };
    in
    {
      imports = [
        (import ./fake-ha.nix { inherit inputs; })
        ../auto-deploy.nix
      ];

      networking.hostName = "nas"; # release paths must be nixos-system-nas-*
      system.switch.enable = true; # tests leave switch-to-configuration out by default
      boot.loader.grub.enable = false; # the VM boots its kernel directly; `switch` installs no loader
      virtualisation.memorySize = 2048;
      # In the VM's store, but not in this system's closure.
      virtualisation.additionalPaths = lib.attrValues releases;
      environment.etc."test-releases.json".text = builtins.unsafeDiscardStringContext (
        builtins.toJSON releases
      );

      nas.autoDeploy = {
        enable = true;
        github = {
          tokenFile = "/run/gh-token";
          apiUrl = "http://127.0.0.1:18080";
          webUrl = "file:///srv/git"; # the commits it describes for the dashboard
        };
        flakehubApiUrl = "http://127.0.0.1:18080";
        onCalendar = "2099-01-01"; # the test starts each run itself
        healthInterface = "eth1";
        vms = [ "testvm" ];
        statefulPackages = [ "jellyfin" ]; # none on the NAS today; the refusal has to keep working
      };
      # The test starts runs back to back, faster than systemd's default start limit allows.
      systemd.services.nas-auto-deploy.startLimitIntervalSec = 0;

      # fh reads Determinate's token when it finds no login of its own; the stand-in ignores it.
      systemd.tmpfiles.rules = [
        "d /nix/var/determinate 0755 root root -"
        "f /nix/var/determinate/token 0600 root root - fh-test-token"
        "d /var/lib/pi-roam/.local/share/pi/pis/default/server 0700 root root -"
      ];

      systemd.services = {
        stub = {
          description = "GitHub and FlakeHub stand-in";
          wantedBy = [ "multi-user.target" ];
          serviceConfig = {
            ExecStart = "${pkgs.python3}/bin/python3 ${stub}";
            StateDirectory = "stub";
          };
        };
        # Stand-ins for the units the in-use checks look at; MARK changes make a release restart them.
        pi-roam = {
          wantedBy = [ "multi-user.target" ];
          environment.MARK = "1";
          serviceConfig.ExecStart = sleep;
        };
        unrelated = {
          wantedBy = [ "multi-user.target" ];
          environment.MARK = "1";
          serviceConfig.ExecStart = sleep;
        };
        archive-enrich.serviceConfig.ExecStart = sleep;
        restic-backup.serviceConfig.ExecStart = sleep;
        # A VM's console: whatever the test appends to /run/console-<name>.
        "microvm@".serviceConfig.ExecStart = "${pkgs.coreutils}/bin/tail -n0 -F /run/console-%i";
      };

      services.openssh.enable = true;
      environment.systemPackages = [
        pkgs.gitMinimal
        pkgs.sqlite
      ];
    };

  testScript = builtins.readFile ./auto-deploy.py;
}
