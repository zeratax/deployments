# roam/projects.nix with stand-ins for the VM and for GitHub, and a real virtiofsd in microvm.nix's unit:
# the list decides what the token covers and which notes the running share shows.
{ pkgs }:
let
  inherit (pkgs) lib;
in
pkgs.testers.runNixOSTest {
  name = "roam-projects";
  nodes.nas =
    { ... }:
    {
      imports = [ ../roam/projects.nix ];
      options.microvm = {
        stateDir = lib.mkOption { default = "/var/lib/microvms"; };
        vms = lib.mkOption { type = lib.types.raw; };
      };
      options.nas.notify = {
        onFailure = lib.mkOption { default = "none.service"; };
        command = lib.mkOption { default = "true"; };
      };
      config = {
        _module.args = {
          inputs = { };
          piRoamGithub.mintToken = pkgs.writeShellScriptBin "mint" ''printf '%s' "$1" >"$RUNTIME_DIRECTORY/token"'';
        };
        users.groups.roam.gid = 1120;
        users.groups.admin.gid = 10;
        users.users.roam = {
          isSystemUser = true;
          uid = 1120;
          group = "roam";
        };
        users.users.jonaa = {
          isNormalUser = true;
          uid = 1000;
          group = "admin";
        };
        environment.systemPackages = [ pkgs.jq ];
        systemd.services."microvm-virtiofsd@roam-proj" = {
          overrideStrategy = "asDropin";
          unitConfig.StopWhenUnneeded = lib.mkForce false; # no VM here that needs it
        };
        # As in microvm.nix: what of the unit decides which mounts virtiofsd sees.
        systemd.services."microvm-virtiofsd@".serviceConfig = {
          PrivateTmp = "yes";
          ExecStart = pkgs.writeShellScript "virtiofsd-run" ''
            ${lib.getExe pkgs.virtiofsd} --socket-path=/run/a2f.sock --shared-dir=/run/roam-proj-a2f --readonly &
            exec ${lib.getExe pkgs.virtiofsd} --socket-path=/run/notes.sock --shared-dir=/run/roam-proj-notes
          '';
        };
      };
    };
  testScript = ''
    import json

    LIST = "/var/lib/pi-roam/.config/house/projects-vm.list"
    VAULT = "/var/lib/pi-roam/atlas/projects"
    TOKEN = "/run/roam-proj/token"

    def write(*lines):
        text = "".join(f"{line}\n" for line in lines)
        nas.succeed(f"printf '%s' '{text}' >{LIST}.new && chown roam {LIST}.new && chmod 600 {LIST}.new && mv {LIST}.new {LIST}")

    def share(tag):
        """The root directory as the virtiofsd of this share sees it."""
        pids = nas.succeed(f"pgrep -f -- 'virtiofsd --socket-path=/run/{tag}.sock'").split()
        for pid in reversed(pids):  # the sandboxed child
            if nas.execute(f"test -e /proc/{pid}/root/proc/1/root/etc/passwd || test ! -e /proc/{pid}/root/etc")[0] == 0:
                return f"/proc/{pid}/root"
        raise Exception(pids)

    nas.succeed(
        f"mkdir -p {VAULT}/one/AGENTS {VAULT}/two /var/lib/pi-roam/.config/house /home/jonaa/a2f-data/review /secret",
        f"touch {VAULT}/one/NOTES.md {VAULT}/one/AGENTS/CONTEXT.md {VAULT}/two/NOTES.md /secret/key",
        f"ln -s /secret {VAULT}/link",
        "chown -R roam:roam /var/lib/pi-roam && chmod 700 /var/lib/pi-roam",
        "echo x >/home/jonaa/a2f-data/clip.sfx && echo x >/home/jonaa/a2f-data/review/token",
        "chown -R jonaa:admin /home/jonaa && chmod 600 /home/jonaa/a2f-data/clip.sfx",
    )

    with subtest("without a list: no token, and the shares start all the same"):
        nas.succeed("systemctl start roam-proj-github-token.service")
        nas.fail(f"test -e {TOKEN}")
        nas.succeed("systemctl start microvm-virtiofsd@roam-proj.service")
        nas.wait_for_file("/run/notes.sock")
        nas.wait_for_file("/run/a2f.sock")
        nas.sleep(2)
        notes, data = share("notes"), share("a2f")
        assert nas.succeed(f"ls {notes}") == "", nas.succeed(f"ls {notes}")

    with subtest("a2f-data: roam's, read-only, without review/"):
        assert nas.succeed(f"stat -c %u:%g {data}/clip.sfx").strip() == "1120:1120"
        nas.fail(f"touch {data}/new")
        nas.fail(f"cat {data}/review/token")
        nas.fail("touch /run/roam-proj-a2f/new")

    with subtest("a line on the list: in the token and in the running share"):
        write("# a comment", "repo beta", "repo alpha", "notes one")
        nas.wait_until_succeeds(f"grep -q alpha {TOKEN}", timeout=20)
        request = json.loads(nas.succeed(f"cat {TOKEN}"))
        assert request["repositories"] == ["alpha", "beta"] and request["permissions"]["contents"] == "write", request
        nas.wait_until_succeeds(f"test -e {notes}/one/NOTES.md", timeout=20)
        nas.succeed(f"touch {notes}/one/new", f"test -e {VAULT}/one/new", f"test -e {notes}/one/AGENTS/CONTEXT.md")
        nas.fail(f"touch {notes}/one/AGENTS/new")

    with subtest("nothing but names of folders in the vault"):
        write("repo alpha", "repo ../x", "notes two", "notes link", "notes ..", "notes ../../..", "notes one/AGENTS", "notes gone")
        nas.wait_until_succeeds(f"test -e {notes}/two/NOTES.md", timeout=20)
        nas.wait_until_fails(f"test -e {notes}/one", timeout=20)
        assert nas.succeed(f"ls {notes}").split() == ["two"], nas.succeed(f"ls {notes}")
        nas.succeed(f"test -e {VAULT}/one/NOTES.md")
        nas.wait_until_fails(f"grep -q beta {TOKEN}", timeout=20)
        assert json.loads(nas.succeed(f"cat {TOKEN}"))["repositories"] == ["alpha"]

    with subtest("an empty list takes the token away"):
        write("")
        nas.wait_until_fails(f"test -e {TOKEN}", timeout=20)
        nas.wait_until_fails(f"test -e {notes}/two", timeout=20)

    with subtest("a second run of tmpfiles leaves the mounted data alone"):
        nas.succeed("systemd-tmpfiles --create --prefix=/run/roam-proj-a2f")
  '';
}
