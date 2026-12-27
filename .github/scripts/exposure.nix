# What the NAS opens, lets in and runs, as lists of lines per heading. pr-plan.sh evaluates it for main
# and for the PR and shows what is added and removed, so a new open port can't hide in a long diff.
#   nix eval --json .#nixosConfigurations.nas.config --apply "$(cat .github/scripts/exposure.nix)"
# It sees options, not contents: a changed rule inside a Caddy site is only in the diff itself.
c:
let
  inherit (builtins)
    attrNames
    attrValues
    concatLists
    concatStringsSep
    filter
    isList
    isString
    mapAttrs
    match
    replaceStrings
    split
    stringLength
    substring
    toString
    unsafeDiscardStringContext
    ;
  each = f: set: concatLists (attrValues (mapAttrs f set));
  words = l: concatStringsSep ", " (map toString l);
  # Store hashes change with every nixpkgs bump and say nothing here.
  plain =
    s:
    concatStringsSep "" (
      filter isString (split "/nix/store/[a-z0-9]{32}-" (unsafeDiscardStringContext s))
    );
  lines =
    s:
    filter (l: l != "" && match "#.*" l == null) (
      map (
        l:
        let
          t = match "[[:space:]]*(.*[^[:space:]])[[:space:]]*" l;
        in
        if t == null then "" else builtins.head t
      ) (filter isString (split "\n" (plain s)))
    );
  ports =
    where: i:
    map (p: "tcp ${toString p}, ${where}") i.allowedTCPPorts
    ++ map (p: "udp ${toString p}, ${where}") i.allowedUDPPorts
    ++ map (r: "tcp ${toString r.from}-${toString r.to}, ${where}") i.allowedTCPPortRanges
    ++ map (r: "udp ${toString r.from}-${toString r.to}, ${where}") i.allowedUDPPortRanges;
  # The key's end tells keys apart; its comment may name a person.
  key =
    k:
    let
      m = match "(.*[[:space:]])?(AAAA[A-Za-z0-9+/=]+)([[:space:]].*)?" k;
      b = if m == null then k else builtins.elemAt m 1;
      options =
        if m == null then null else match "(.+)[[:space:]]+[a-z0-9@.-]+[[:space:]]+" (builtins.head m);
    in
    "…${substring (stringLength b - 8) 8 b}${
      if options == null then "" else ", with ${plain (builtins.head options)}"
    }";
  owner =
    id: name:
    toString (
      if name != null then
        name
      else if id == 0 then
        "root"
      else
        id
    );
  fw = c.networking.firewall;
in
{
  "Open ports" =
    ports "every interface" fw
    ++ each (n: ports "only ${n}") fw.interfaces
    ++ map (i: "everything, from ${i}") fw.trustedInterfaces
    ++ (if fw.enable then [ ] else [ "THE FIREWALL IS OFF" ]);
  "Firewall rules" = lines fw.extraCommands;
  # The public sites are in Caddy's edge file (hosts/nas/caddy.nix); each has a certificate.
  "Web sites" = attrNames c.services.caddy.virtualHosts ++ attrNames c.security.acme.certs;
  "Listening sockets" = each (
    n: s: map (l: "${toString l} (${n})") (filter (l: match "/.*" (toString l) == null) s.listenStreams)
  ) c.systemd.sockets;
  "Samba shares" = filter (n: n != "global") (attrNames c.services.samba.settings);
  "Users" = each (
    n: u:
    [ "${n}${if u.extraGroups == [ ] then "" else " (groups: ${words u.extraGroups})"}" ]
    ++ map (k: "${n}: SSH key ${key k}") u.openssh.authorizedKeys.keys
    ++ map (f: "${n}: SSH keys from ${plain (toString f)}") u.openssh.authorizedKeys.keyFiles
  ) c.users.users;
  "sudo and setuid" =
    concatLists (
      map (
        r:
        map (
          x:
          let
            cmd = if isString x then x else x.command;
            opts = if isString x then [ ] else x.options;
          in
          "${words (r.users ++ map (g: "%${toString g}") r.groups)} as ${r.runAs}: ${plain cmd}${
            if opts == [ ] then "" else " (${words opts})"
          }"
        ) r.commands
      ) c.security.sudo.extraRules
    )
    ++ lines c.security.sudo.extraConfig
    ++ (if c.security.sudo.wheelNeedsPassword then [ ] else [ "wheel needs no password" ])
    ++ each (
      n: w: if w.enable && (w.setuid || w.setgid || w.capabilities != "") then [ "wrapper ${n}" ] else [ ]
    ) c.security.wrappers;
  "Polkit rules" = lines c.security.polkit.extraConfig;
  "Secrets" = each (n: s: [
    "${n} (${owner s.uid s.owner}:${owner s.gid s.group} ${s.mode})"
  ]) c.sops.secrets;
  "Services" = each (
    n: s:
    let
      get = a: s.serviceConfig.${a} or null;
      user = get "User";
    in
    if !s.enable then
      [ ]
    else
      [
        "${n} (${
          if get "DynamicUser" == true then
            "own user"
          else if user == null || user == "root" then
            "root"
          else
            toString user
        })"
      ]
  ) c.systemd.services;
  "Containers" = each (n: o: [
    "${n}: ${o.image}${if o.ports == [ ] then "" else ", ports ${words o.ports}"}"
  ]) c.virtualisation.oci-containers.containers;
  "VMs" = attrNames c.microvm.vms;
  # A new one needs a person: a one-way database migration, all containers restarting, or a reboot
  # (nas.autoDeploy.statefulPackages; the kernel takes effect at the next one).
  "Versions that need care" = [
    "kernel ${c.boot.kernelPackages.kernel.version}"
    "Immich ${c.services.immich.package.version}"
    "Paperless ${c.services.paperless.package.version}"
    "PostgreSQL ${c.services.postgresql.package.version}"
    "Docker ${c.virtualisation.docker.package.version}"
  ];
}
