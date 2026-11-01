# nas: sshd. Keys only, the three UGOS host keys, the ABDINGHOFF SSH CA, deploy access for root.
# Public keys only in this file (source: vault reference/Network.md § SSH keys & CA).
{ lib, ... }:
let
  ca = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOYo5DYEVEzpcBwde4pKzslSLl0PQK4HCkPi9CEXdIwg ABDINGHOFF SSH CA";
  surface = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOKkOZNideZQpc+HVcPt/UcAyOMYAuMNuCK5JZ/kxm8w jonaa@surface";
  kaine = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDJglbBLef/tTnJjRk0/6CwC5S5QFMR+6FONlarCzxc0 jonaa@kaine";
in
{
  services.openssh = {
    enable = true;

    # All three UGOS host keys, at the standard paths. They are copied over at install, so
    # known_hosts everywhere stays valid and the sops age recipient (derived from the ed25519
    # one) keeps working. sshd-keygen only creates a key whose file is missing; NixOS' default
    # list has no ecdsa entry, which would silently drop that key. If a key is ever missing at
    # boot, sshd generates a new one (clients get a host key warning, sops cannot decrypt).
    hostKeys = [
      {
        type = "ed25519";
        path = "/etc/ssh/ssh_host_ed25519_key";
      }
      {
        type = "rsa";
        bits = 4096;
        path = "/etc/ssh/ssh_host_rsa_key";
      }
      {
        type = "ecdsa";
        bits = 256;
        path = "/etc/ssh/ssh_host_ecdsa_key";
      }
    ];

    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      # deploy-rs activates as root; key or certificate only.
      PermitRootLogin = "prohibit-password";
      AllowTcpForwarding = "yes"; # ssh -L to the loopback-only services (ttyd, agent-bridge, ...)
      # A certificate signed by the CA is accepted when one of its principals equals the login
      # name (no AuthorizedPrincipalsFile): a `jonaa` certificate logs in as jonaa, a `root`
      # one as root. No per-user cert-authority line is needed for that.
      TrustedUserCAKeys = "/etc/ssh/trusted_user_ca.pub";
    };
  };

  environment.etc."ssh/trusted_user_ca.pub".text = ca + "\n";

  # sshd silently ignores a host key that is group- or world-readable, and a sloppy copy at
  # install (cp, rsync without -p, a tar as another user) produces exactly that. Make the
  # modes right on every boot instead of finding out from a host key warning.
  systemd.tmpfiles.rules = [ "z /etc/ssh/ssh_host_*_key 0600 root root -" ];

  # Certificates expire; plain keys are the fallback, for root (deploys) and for jonaa. Lists
  # merge with whatever users.nix adds. The isNormalUser default only lets this file evaluate
  # on its own; users.nix owns the real definition of jonaa.
  users.users.root.openssh.authorizedKeys.keys = [
    surface
    kaine
    ''cert-authority,principals="root" ${ca}''
  ];
  users.users.jonaa = {
    isNormalUser = lib.mkDefault true;
    openssh.authorizedKeys.keys = [
      surface
      kaine
    ];
  };
}
