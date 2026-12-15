# ../paperless.nix (STAGE-B row 11) without private data, next to the real users.nix and
# samba.nix: the hold-back stamp, the refusals of ./paperless.nix' prepare step (no secret key,
# media not chowned), the cutover's ownership on a tree shaped like the NAS's (owners, modes,
# consume's ACL from the installer), then OCR of an image-only PDF, an office file through the Tika
# container + Gotenberg (and failing without the container), a scan dropped over SMB by the `paperless` account into a consume subdir, and SMB's
# view of the result. The real-dump rehearsal is in ../PAPERLESS-CUTOVER.md. Script: ./paperless.py.
{ pkgs, inputs }:
let
  # The Tika container the NAS runs (apache/tika 3.4.0.0-full, ../paperless.nix), loaded into the VM's
  # docker offline: the VM has no network, so the image is fetched at build time. The tag is what
  # `docker load` knows it by; the digest pin in ../paperless.nix is replaced by it here (a loaded
  # image has no registry digest to resolve), which is the one thing this test cannot prove.
  tikaImage = pkgs.dockerTools.pullImage {
    imageName = "apache/tika";
    imageDigest = "sha256:33d96e4c936b4bc716e9ca310a2e8d93f609be55571e9f777ae247e85462306f";
    finalImageTag = "3.4.0.0-full";
    sha256 = "sha256-P194W0FIzi7fY98Qi0iqQ+muoSFKiq5R5ioDMKKHoho=";
  };
  # Built here, not downloaded: every probe word is unique, so a hit can only come from that file.
  font = "${pkgs.dejavu_fonts}/share/fonts/truetype/DejaVuSans.ttf";
  fixtures =
    pkgs.runCommand "paperless-fixtures"
      {
        nativeBuildInputs = [
          pkgs.imagemagick
          pkgs.pandoc
        ];
      }
      ''
        mkdir $out
        # Image-only PDFs (no text layer): only OCR can find the words.
        for f in "scan OCRPROBE Rechnung 4711" "scan2 SCANNERPROBE Steuerbescheid 0042"; do
          set -- $f
          magick -size 1240x1754 xc:white -font ${font} -pointsize 56 \
            -annotate +120+300 "$2 $3 $4" -density 150 -units PixelsPerInch "$out/$1.pdf"
        done
        printf '# Brief\n\nTIKAPROBE Versicherung 0815\n' | pandoc -o $out/letter.docx
        cat > $out/mail.eml <<'EOF'
        From: Versicherung <post@example.org>
        To: jonaa@example.org
        Subject: MAILPROBE Beitrag
        Date: Mon, 09 Nov 2026 10:00:00 +0100
        MIME-Version: 1.0
        Content-Type: text/plain; charset=utf-8

        MAILPROBE Ihr Beitrag 2027.
        EOF
      '';
in
pkgs.testers.runNixOSTest {
  name = "nas-paperless";

  nodes.machine =
    { lib, pkgs, ... }:
    {
      imports = [
        ../paperless.nix
        ../users.nix # the paperless account (uid 1002, group users) and its assertions
        ../samba.nix # the Paperless share as Jona and the scanner use it
        (import ./fake-ha.nix { inherit inputs; }) # nas.notify, sops without a host key
      ];
      _module.args.inputs = inputs; # ../paperless.nix builds Gotenberg 8 from inputs.nixpkgs-gotenberg8
      system.stateVersion = lib.mkForce "26.11"; # selects the postgres major the NAS gets
      time.timeZone = "Europe/Berlin";

      # secrets/nas.yaml has no paperless-env until the operator adds it (PAPERLESS-CUTOVER.md);
      # the test writes the file itself (setupSecrets is off in fake-ha.nix).
      sops.validateSopsFiles = false;

      # The Tika container, from the store instead of the registry.
      virtualisation.oci-containers.containers.tika = {
        image = lib.mkForce "apache/tika:3.4.0.0-full";
        imageFile = tikaImage;
      };

      # The pools as mount units (Requisite= / AssertPathIsMountPoint= need them), on tmpfs.
      virtualisation.fileSystems = {
        "/volume1" = {
          device = "tmpfs";
          fsType = "tmpfs";
          options = [ "mode=0755" ];
        };
        "/home" = {
          device = "tmpfs";
          fsType = "tmpfs";
          options = [ "mode=0755" ];
        };
        # jonaa's home is a mount of its own inside /home (users.nix's user manager needs it)
        "/home/jonaa" = {
          device = "tmpfs";
          fsType = "tmpfs";
          options = [ "mode=0755" ];
        };
      };

      virtualisation = {
        memorySize = 8192;
        cores = 4;
        diskSize = 12288; # the docker image
      };
      # The NAS's lan0 (network.nix renames the NIC): samba.nix binds smbd/nmbd to it, and nmbd
      # waits for it forever otherwise. Same stand-in as tests/base.nix.
      systemd.services.test-lan0 = {
        wantedBy = [ "multi-user.target" ];
        before = [
          "samba-nmbd.service"
          "samba-smbd.service"
          "samba-wsdd.service"
        ];
        path = [ pkgs.iproute2 ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          ip link add lan0 type veth peer name lan0-peer
          ip addr add 192.168.178.161/24 dev lan0
          ip link set lan0-peer up
          ip link set lan0 up
        '';
      };

      environment.systemPackages = [
        pkgs.curl
        pkgs.jq
        pkgs.acl
        pkgs.samba # smbclient
      ];
    };

  testScript = ''
    fixtures = "${fixtures}"
  ''
  + builtins.readFile ./paperless.py;
}
