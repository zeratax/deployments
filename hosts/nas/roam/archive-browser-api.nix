# The "Archive Browser" folder's way to the live archive: its VM (./archive-browser.nix) works on the
# items through the running service, never on the database file. SQLite's WAL needs memory shared by all
# its users, which a VM's virtiofs share can't give: two kernels writing would corrupt it.
#
# The service itself (:8234) asks for no sign-in and also deletes playlists and stories, hides items and
# starts downloads. So the VM gets this site instead, which passes on only what is listed here; anything
# else is a 403. Requests are logged (Caddy's access log for the site). In the VM: http://10.77.2.1:8236.
#
# Reachable from the VM alone: the port is open on its tap only, and only its address is let in.
{ config, ... }:
let
  vmIp = "10.77.2.2"; # net = 2 in ./archive-browser.nix
  port = 8236;
in
{
  services.caddy.virtualHosts."http://:${toString port}".extraConfig = ''
    @stranger not remote_ip ${vmIp}
    handle @stranger {
      respond 403
    }

    # Look things up. Not here: media files, play and search history, games.
    @read {
      method GET
      path_regexp ^/api/(items|albums|creators|tags|playlists|stories|sources|health|search|notes)(/.*)?$
      not path /api/search/history /api/search/history/*
    }
    # Edit an item's fields and its tags; mark and resolve notes. Nothing here deletes an item or a file.
    @write {
      method PATCH
      path_regexp ^/api/items/[0-9]+$
    }
    @tags {
      method PUT POST
      path_regexp ^/api/items/[0-9]+/tags$
    }
    @notes {
      method POST
      path_regexp ^/api/notes(/[a-z0-9/-]*)?$
    }

    handle @read {
      reverse_proxy 127.0.0.1:${toString config.services.archive-browser.port}
    }
    handle @write {
      reverse_proxy 127.0.0.1:${toString config.services.archive-browser.port}
    }
    handle @tags {
      reverse_proxy 127.0.0.1:${toString config.services.archive-browser.port}
    }
    handle @notes {
      reverse_proxy 127.0.0.1:${toString config.services.archive-browser.port}
    }
    handle {
      respond 403
    }
  '';

  networking.firewall.interfaces."vm-roam-archive".allowedTCPPorts = [ port ];
}
