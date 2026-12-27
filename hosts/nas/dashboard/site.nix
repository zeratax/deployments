# The dashboard's Caddy site, without its name and certificate: used by ../caddy.nix and by the VM test.
# `allow`: the client addresses that get as far as the login (the LAN and the tailnet); the name resolves
# to a LAN address, but Caddy's 443 is public, so anyone can ask for it by name.
# `route`: in this order. A visitor's own Remote-* headers go first, Authelia then sets the real ones.
{ lib, allow }:
''
  # An open page asks every few seconds: not worth a line each.
  @polls path /api/state /api/traffic
  log_skip @polls
  @home remote_ip ${lib.concatStringsSep " " allow}
  handle @home {
  	route {
  		request_header -Remote-User
  		request_header -Remote-Groups
  		forward_auth 127.0.0.1:9091 {
  			uri /api/authz/forward-auth
  			copy_headers Remote-User Remote-Groups
  		}
  		reverse_proxy unix//run/nas-dashboard/web.sock
  	}
  }
  handle {
  	respond 403
  }
''
