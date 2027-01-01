# nas: native Caddy replaces the Traefik container (STAGE-B row 3), plus Home Assistant behind it.
# Not imported from ./default.nix yet: ./CADDY-CUTOVER.md says when, ./caddy-cutover.sh is the
# window. CrowdSec is its own module (./crowdsec.nix), imported together with this one.
#
# Shape (inventory of the live Traefik 2026-11-11 in CADDY-CUTOVER.md):
# - Certificates: security.acme (lego, DNS-01, provider `hetzner`), one cert per public hostname,
#   as Traefik has them. Two Hetzner Cloud projects = two tokens = two credential files from sops,
#   picked per cert by the zone that answers its `_acme-challenge` name. photos.abdinghoff.org uses
#   the dmnd.sh token: `_acme-challenge.photos.abdinghoff.org` is a CNAME into dmnd.sh and lego
#   follows it (that is how Traefik's `letsencrypt` resolver holds that cert today). No exec script.
#   Propagation is checked against Hetzner's authoritative servers (the NXDOMAIN negative-cache
#   lesson of DOCKER.md § TLS). `acme.staging` (default ON) sends every order to Let's Encrypt's
#   staging CA: the rehearsal. Production is a deliberate one-line change.
# - Caddy itself never touches ACME: `auto_https off` stays (archive-browser's module sets it, its
#   `http://:5173` site is untouched), every public site is an explicit `https://` address with the
#   cert files from /var/lib/acme, and :80 is an explicit site that redirects (301, as Traefik).
# - The public sites are NOT in the main Caddyfile. They live in /etc/caddy/edge.caddyfile, which
#   the main config imports through the gate /var/lib/caddy-edge/*.caddyfile (a glob, so an empty
#   gate dir is valid and Caddy only serves :5173). Importing this module therefore changes nothing
#   on 80/443/8083 and Traefik keeps them; certificates are ordered in the background. The window
#   (caddy-cutover.sh) stops Traefik, links the edge file into the gate and reloads Caddy: seconds of
#   downtime, and the rollback is the reverse. A later change drops the gate and Traefik for good.
# - Backends: native services on loopback; the containers that stay on docker through their
#   published ports on 127.0.0.1 (native Caddy cannot resolve container names, and their bridge
#   IPs are not pinned). Radicale publishes nothing today: the window adds a compose override
#   with 127.0.0.1:5232 (CADDY-CUTOVER.md).
# - Home Assistant: smart.abdinghoff.org on 443 -> http://192.168.178.181:8123. Since 2026-12-05
#   HA serves plain HTTP on 8123, LAN-only (the Fritz!Box forward is gone): this edge is the only
#   way in from outside and holds the only certificate; HA has no cert and no ACME of its own.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nas.caddy;
  inherit (lib) mkOption types;

  gateDir = "/var/lib/caddy-edge";
  logDir = config.services.caddy.logDir;

  # Caddy's admin API, on a unix socket instead of localhost:2019. On TCP any local process (and
  # every host-network container) could GET the config or POST /load a new one, unauthenticated.
  # The socket is 0200 caddy (Caddy's default for unix sockets) in a 0700 caddy directory: only
  # Caddy itself and root. The module's reload (`caddy reload`, run as caddy) reads this address
  # from the config, so reloads keep working; anything else that wants the API runs as root.
  adminSocket = "/run/caddy/admin.sock";

  # LAN, tailnet, loopback: zellij's allow-list on :8083, Traefik's local-only@file plus the IPv6
  # forms Traefik never saw (its IPv6 clients arrived as the docker gateway): ::1, Tailscale's ULA.
  localOnly = [
    "192.168.178.0/24"
    "100.64.0.0/10"
    "127.0.0.1/32"
    "::1/128"
    "fd7a:115c:a1e0::/48"
  ];

  # Browsers send Authelia's cookie (sso.nix, all of abdinghoff.org) to every site under that name. Only
  # the sites with `login` get it: an app that had it could use the others as that person.
  dropLogin = ''request_header Cookie "authelia_session=[^;]*;? ?" ""'';

  robots = "noindex,nofollow,nosnippet,noarchive,notranslate,noimageindex";

  # Every public route of Traefik (14 routers, 9 of them public, see the runbook), plus Home
  # Assistant. zone: which token can write the `_acme-challenge` record (after CNAMEs). address: what the
  # site and its certificate are for, when that is not the name itself (a wildcard).
  sites = {
    "media.dmnd.sh" = {
      zone = "dmnd";
      # Jellyfin streams: flush every write at once (Traefik: flushinterval label). Range/seek
      # requests pass through untouched (no encode on any edge site).
      proxy = ''
        reverse_proxy 127.0.0.1:8096 {
        		flush_interval -1
        	}'';
      # The jellyfin-headers middleware. X-Forwarded-Proto https is what Caddy sends anyway.
      extra = ''header X-Robots-Tag "${robots}"'';
    };
    "sonarr.dmnd.sh" = {
      zone = "dmnd";
      proxy = "reverse_proxy 127.0.0.1:8989";
    };
    "radarr.dmnd.sh" = {
      zone = "dmnd";
      proxy = "reverse_proxy 127.0.0.1:7878";
    };
    "seerr.dmnd.sh" = {
      zone = "dmnd";
      proxy = "reverse_proxy 127.0.0.1:5055";
    };
    # media-vote (./media-vote.nix): its web unit on loopback. It trusts X-Forwarded-For only
    # from loopback, i.e. from here. The port falls back to the module default where
    # media-vote.nix is not imported (the caddy VM test).
    "vote.dmnd.sh" = {
      zone = "dmnd";
      proxy = "reverse_proxy 127.0.0.1:${toString (config.services.media-vote.port or 8240)}";
      extra = ''header X-Robots-Tag "${robots}"'';
    };
    "photos.abdinghoff.org" = {
      zone = "dmnd"; # CNAME delegation of _acme-challenge.photos into dmnd.sh
      proxy = "reverse_proxy 127.0.0.1:${toString config.services.immich.port}";
    };
    "paperless.abdinghoff.org" = {
      zone = "abdinghoff";
      proxy = "reverse_proxy 127.0.0.1:${toString config.services.paperless.port}";
    };
    # Authelia's login page (sso.nix).
    "auth.abdinghoff.org" = {
      zone = "abdinghoff";
      login = true;
      proxy = "reverse_proxy 127.0.0.1:9091";
      extra = ''header X-Robots-Tag "${robots}"'';
    };
    # The dashboard (dashboard.nix), LAN and tailnet only and behind Authelia.
    "nas.internal.abdinghoff.org" = {
      zone = "abdinghoff";
      login = true;
      proxy = import ./dashboard/site.nix {
        inherit lib;
        allow = localOnly;
      };
    };
    # p<port>.dev.internal.abdinghoff.org: a dev server in the projects' VM (roam/projects.nix);
    # archive-<port>.dev…: a test server in Archive Browser's (roam/archive-browser.nix), whose media and
    # thumbnails come from the live archive, read-only: the VM doesn't have them.
    # LAN and tailnet only, behind Authelia (who: sso.nix). Agents run what answers there, so it must not see
    # the login's cookie: with it, they could use the other apps as that person.
    "dev.internal.abdinghoff.org" = {
      zone = "abdinghoff";
      address = "*.dev.internal.abdinghoff.org";
      login = true; # dropped below, after Authelia has seen it
      proxy = ''
        @home remote_ip ${lib.concatStringsSep " " localOnly}
        	handle @home {
        		@port header_regexp port Host ^p([3-9][0-9][0-9][0-9])\.dev\.
        		@archive header_regexp archive Host ^archive-(51[89][0-9])\.dev\.
        		@archiveFiles {
        			header_regexp Host ^archive-51[89][0-9]\.dev\.
        			method GET HEAD
        			path /media/* /display/* /thumbs/*
        		}
        		route {
        			forward_auth 127.0.0.1:9091 {
        				uri /api/authz/forward-auth
        			}
        			${dropLogin}
        			reverse_proxy @port 10.77.5.2:{re.port.1} {
        				flush_interval -1
        			}
        			reverse_proxy @archiveFiles 127.0.0.1:8234
        			reverse_proxy @archive 10.77.2.2:{re.archive.1} {
        				flush_interval -1
        			}
        			respond 404
        		}
        	}
        	handle {
        		respond 403
        	}'';
      extra = ''header X-Robots-Tag "${robots}"'';
    };
    "dav.abdinghoff.org" = {
      zone = "abdinghoff";
      proxy = "reverse_proxy 127.0.0.1:5232";
    };
    "roam.abdinghoff.org" = {
      zone = "abdinghoff";
      # Pi Roam, native (pi-roam.nix, loopback only; the container on 8799 until 2026-12-26). Roam refuses Hosts
      # not listed in its Public address settings, so the name must be added there too.
      # Streams agent output: flush at once.
      proxy = ''
        reverse_proxy 127.0.0.1:8801 {
        		flush_interval -1
        	}'';
      extra = ''header X-Robots-Tag "${robots}"'';
    };
    "smart.abdinghoff.org" = {
      zone = "abdinghoff";
      # HA on the LAN over plain HTTP (Host passes through unchanged). Websockets need nothing
      # extra in Caddy. Without HA's use_x_forwarded_for + trusted_proxies (its storage-managed
      # http config), HA answers 400 to every request that carries X-Forwarded-For:
      # `homeAssistant.forwardedFor = false` strips it (HA then sees the NAS as the client for
      # everyone, so only as a stopgap).
      proxy =
        "reverse_proxy http://${cfg.homeAssistant.address}:8123"
        + lib.optionalString (!cfg.homeAssistant.forwardedFor) " {\n\t\theader_up -X-Forwarded-For\n\t}";
    };
  };

  certDir = host: config.security.acme.certs.${host}.directory;

  # Every edge log name (<name>.edge.log): one per site, the :8123 site, :80 and zellij.
  edgeLogs = lib.attrNames sites ++ [
    "smart-8123"
    "http"
    "zellij"
    "lldap"
  ];

  site = host: s: ''
    https://${s.address or host} {
    	tls ${certDir host}/cert.pem ${certDir host}/key.pem
    	import edge_log ${host}
    	header >Strict-Transport-Security "max-age=${toString cfg.hstsMaxAge}"
    ${lib.optionalString (lib.elem host cfg.brotliBlockHosts) ''
      	# CVE-2026-111497 stopgap (Traefik's brotli-block.yml): no Brotli request bodies.
      	@brotli header_regexp Content-Encoding (?i)br
      	respond @brotli 403
    ''}	${s.extra or ""}
    ${lib.optionalString (!(s.login or false)) "	${dropLogin}"}
    	${s.proxy}
    }
  '';

  edgeCaddyfile = pkgs.writeText "edge.caddyfile" ''
    # Public sites of the NAS (hosts/nas/caddy.nix). Live only while linked into ${gateDir}.

    (edge_log) {
    	log {
    		# <host>.edge.log; rolled files are <host>.edge-<time>.log, which CrowdSec's glob skips.
    		output file ${logDir}/{args[0]}.edge.log {
    			roll_size 100MiB
    			roll_keep 5
    			mode 0640
    		}
    		format json
    	}
    }

    ${lib.concatStrings (lib.mapAttrsToList site sites)}
    # Home Assistant also on :8123: the Fritz!Box forwards 8123 here instead of to HA, so companion
    # apps still configured with smart.abdinghoff.org:8123 keep working through the edge. Same
    # cert and backend as the 443 site; HA's own 8123 is LAN-only.
    https://smart.abdinghoff.org:8123 {
    	tls ${certDir "smart.abdinghoff.org"}/cert.pem ${certDir "smart.abdinghoff.org"}/key.pem
    	import edge_log smart-8123
    	header >Strict-Transport-Security "max-age=${toString cfg.hstsMaxAge}"
    	${dropLogin}
    	${sites."smart.abdinghoff.org".proxy}
    }

    # :80 is redirected like Traefik's web entrypoint (301, any host, path and query kept).
    http:// {
    	import edge_log http
    	redir https://{host}{uri} permanent
    }

    # zellij web, LAN and tailnet only (Traefik's zellij entrypoint + local-only@file). zellij
    # serves a self-signed cert on loopback, hence no verification on this one hop.
    http://:8083 {
    	import edge_log zellij
    	@local remote_ip ${lib.concatStringsSep " " localOnly}
    	handle @local {
    		reverse_proxy https://127.0.0.1:8082 {
    			transport http {
    				tls_insecure_skip_verify
    			}
    		}
    	}
    	respond 403
    }

    # LLDAP's page (sso.nix: people, passwords, groups), LAN and tailnet only.
    http://:8084 {
    	import edge_log lldap
    	@local remote_ip ${lib.concatStringsSep " " localOnly}
    	handle @local {
    		reverse_proxy 127.0.0.1:17170
    	}
    	respond 403
    }
  '';

  ensureCerts = pkgs.writeShellScript "caddy-ensure-certs" ''
    for host in ${lib.escapeShellArgs (lib.attrNames sites)}; do
      [ -s "/var/lib/acme/$host/cert.pem" ] || ${config.systemd.package}/bin/systemctl start "acme-$host.service"
    done
  '';

  # Fails the build if the edge file does not adapt (syntax, unknown directives). Cert files are
  # not loaded by `adapt`, so this works without them.
  checkedEdge =
    pkgs.runCommand "edge.caddyfile-checked"
      {
        nativeBuildInputs = [ config.services.caddy.package ];
      }
      ''
        HOME=$TMPDIR caddy adapt --adapter caddyfile --config ${edgeCaddyfile} > /dev/null
        cp ${edgeCaddyfile} $out
      '';

  # Non-secret lego settings for the hetzner provider. The default propagation timeout (60 s) is
  # short for a fresh record; Traefik never hit it only because it retried.
  hetznerEnv = pkgs.writeText "acme-hetzner.env" ''
    HETZNER_PROPAGATION_TIMEOUT=300
    HETZNER_POLLING_INTERVAL=5
    HETZNER_TTL=60
  '';

  stagingCA = "https://acme-staging-v02.api.letsencrypt.org/directory";
in
{
  imports = [ ./notify.nix ];

  options.nas.caddy = {
    acme = {
      staging = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Order every certificate from Let's Encrypt's STAGING CA (the rehearsal). Set false on
          purpose once staging issued all of them (CADDY-CUTOVER.md); caddy-cutover.sh refuses a
          window while any edge cert is from staging.
        '';
      };
      useSops = mkOption {
        type = types.bool;
        default = true;
        description = "Take the token files from sops (off only in the VM test).";
      };
      credentialFiles = {
        dmnd = mkOption {
          type = types.path;
          default = config.sops.secrets."acme-hetzner-dmnd".path;
          defaultText = lib.literalExpression ''config.sops.secrets."acme-hetzner-dmnd".path'';
          description = "File holding the Hetzner Cloud API token of the dmnd.sh project (token only).";
        };
        abdinghoff = mkOption {
          type = types.path;
          default = config.sops.secrets."acme-hetzner-abdinghoff".path;
          defaultText = lib.literalExpression ''config.sops.secrets."acme-hetzner-abdinghoff".path'';
          description = "File holding the Hetzner Cloud API token of the abdinghoff.org project.";
        };
      };
    };
    brotliBlockHosts = mkOption {
      type = types.listOf (types.enum (lib.attrNames sites));
      # Empty: Immich runs node 24.22.2 and Seerr's image 22.23.4, both past CVE-2026-111497
      # (the block's own removal condition). The assertion below and the preflight check that.
      default = [ ];
      description = "Edge hosts that answer 403 to requests with a Brotli Content-Encoding.";
    };
    hstsMaxAge = mkOption {
      type = types.ints.unsigned;
      # 180 days, no includeSubDomains, no preload: per host, and reversible within half a year.
      default = 15552000;
      description = "Strict-Transport-Security max-age on every edge site.";
    };
    homeAssistant = {
      address = mkOption {
        type = types.str;
        default = "192.168.178.181";
        description = "Home Assistant (HA OS) on the LAN.";
      };
      forwardedFor = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Send X-Forwarded-For to HA. Needs `use_x_forwarded_for` + `trusted_proxies` in HA's
          http: config (HA answers 400 otherwise). false strips the header: a stopgap.
        '';
      };
    };
    edgeFile = mkOption {
      type = types.path;
      readOnly = true;
      default = checkedEdge;
      description = "The checked edge Caddyfile (for the cutover and the test).";
    };
    sites = mkOption {
      type = types.listOf types.str;
      readOnly = true;
      default = lib.attrNames sites;
      description = "The public hostnames (one ACME cert each).";
    };
  };

  config = {
    assertions = [
      {
        # Immich's Express decompresses Brotli request bodies with node's zlib, before auth.
        assertion =
          lib.elem "photos.abdinghoff.org" cfg.brotliBlockHosts
          || lib.versionAtLeast pkgs.nodejs-slim_24.version "24.22.1";
        message = "nodejs 24 is older than 24.22.1 (CVE-2026-111497): add photos.abdinghoff.org to nas.caddy.brotliBlockHosts.";
      }
      {
        assertion =
          lib.elem "paperless.abdinghoff.org" cfg.brotliBlockHosts
          || lib.versionAtLeast config.services.paperless.package.python.pkgs.brotli.version "1.2.1";
        message = "Paperless' python brotli is older than 1.2.1: add paperless.abdinghoff.org to nas.caddy.brotliBlockHosts.";
      }
    ];

    sops.secrets = lib.mkIf cfg.acme.useSops {
      # root:root 0400: lego reads them through systemd's LoadCredential=, as root.
      "acme-hetzner-dmnd".sopsFile = ./secrets/nas.yaml;
      "acme-hetzner-abdinghoff".sopsFile = ./secrets/nas.yaml;
    };

    security.acme = {
      acceptTerms = true;
      defaults = {
        email = "cert@zera.tax"; # Traefik's ACME_EMAIL
        server = lib.mkIf cfg.acme.staging stagingCA;
        dnsProvider = "hetzner";
        # Authoritative for both zones (abdinghoff.org and dmnd.sh): no recursor's negative cache,
        # and the photos CNAME is answered from the source.
        dnsResolver = "hydrogen.ns.hetzner.com:53,helium.ns.hetzner.de:53";
        environmentFile = hetznerEnv;
        group = config.services.caddy.group;
        reloadServices = [ "caddy.service" ];
      };
      # One cert per name. A later *.internal.abdinghoff.org wildcard is one more entry here
      # (zone abdinghoff, extraDomainNames) and its sites `useACMEHost` it: CADDY-CUTOVER.md.
      certs = lib.mapAttrs (host: s: {
        domain = s.address or host;
        credentialFiles.HETZNER_API_TOKEN_FILE = cfg.acme.credentialFiles.${s.zone};
      }) sites;
    };

    # A renewal that keeps failing reaches Jona's phone (lego retries every 15 min until then).
    systemd.services = lib.mkMerge [
      # A deploy that adds an edge log creates it while CrowdSec runs: its one tail attempt can race
      # the file's creation (2026-12-05, smart-8123: "permission denied", never retried). Restart
      # CrowdSec whenever the set of edge logs changes, after tmpfiles has created them.
      (lib.mkIf config.services.crowdsec.enable {
        crowdsec = {
          restartTriggers = [ (lib.concatStringsSep " " edgeLogs) ];
          after = [ "systemd-tmpfiles-resetup.service" ];
        };
      })
      (lib.mapAttrs' (
        host: _: lib.nameValuePair "acme-order-renew-${host}" { onFailure = [ config.nas.notify.onFailure ]; }
      ) sites)
      {
        caddy = {
          # The edge file is imported at runtime: a change to it must reload Caddy too.
          reloadTriggers = [ checkedEdge ];
          onFailure = [ config.nas.notify.onFailure ];
          serviceConfig = {
            # CrowdSec (crowdsec.nix) reads the edge logs through the caddy group. 0750: the logs
            # hold client IPs and URLs.
            LogsDirectoryMode = "0750";
            # The admin socket's directory. A unit change, so the deploy that moves the admin API
            # restarts Caddy instead of reloading it: a reload could not work across the move (the
            # new `caddy reload` talks to the socket, the old process only has :2019).
            RuntimeDirectory = "caddy";
            RuntimeDirectoryMode = "0700";
            # As root, before the module's own reload. A switch reloads changed units before it starts
            # new ones, so a new site has no cert file yet and the reload fails (the deployer then
            # rolls back). Its acme unit puts a placeholder there; the order replaces it and reloads.
            # The last line is the module's; its list starts with a reset, so it cannot be extended.
            ExecReload = lib.mkForce [
              ""
              "+${ensureCerts}"
              "${lib.getExe config.services.caddy.package} reload --config /etc/caddy/caddy_config --adapter caddyfile --force"
            ];
          };
        };
      }
    ];

    services.caddy = {
      enable = true;
      # Appended to archive-browser's `auto_https off`.
      globalConfig = ''
        admin unix/${adminSocket}
        servers {
        	timeouts {
        		read_header 1m
        	}
        }
      '';
      extraConfig = ''
        # Public sites: empty until caddy-cutover.sh links ${edgeCaddyfile.name} in (a glob that
        # matches nothing is allowed).
        import ${gateDir}/*.caddyfile
      '';
    };

    environment.etc."caddy/edge.caddyfile".source = checkedEdge;
    systemd.tmpfiles.settings."10-caddy-edge" =
      {
        "${gateDir}".d = {
          user = "root";
          group = "root";
          mode = "0755";
        };
        "${logDir}".d = {
          user = config.services.caddy.user;
          group = config.services.caddy.group;
          mode = "0750";
        };
      }
      # The edge logs exist from the deploy on, long before the window writes to them: CrowdSec
      # only tails files its glob matched when it started (it logs "No matching files" and never
      # looks again), so files that first appear in the window would go unread until a restart.
      // lib.genAttrs (map (n: "${logDir}/${n}.edge.log") edgeLogs) (_: {
        f = {
          user = config.services.caddy.user;
          group = config.services.caddy.group;
          mode = "0640";
        };
      });

    # Real client IPs for Paperless: Caddy connects from loopback (Traefik and its docker range are
    # gone since 2026-12-12).
    services.paperless.settings.PAPERLESS_TRUSTED_PROXIES = lib.mkForce "127.0.0.1,::1";

    # docker.nix opens these too while Traefik publishes them; they stay Caddy's afterwards.
    networking.firewall.allowedTCPPorts = [
      80
      443
      8083
      8084 # LLDAP's page (the site answers 403 outside the LAN and the tailnet)
      8123 # Home Assistant through the edge (see the :8123 site)
    ];
  };
}
