-- Lets the dashboard's page read what watching.sql needs and nothing else: no addresses, no devices' ids, not
-- Jellystat's settings (they hold Jellyfin's API key). Run as postgres in Jellystat's database, any number of times.
-- The role logs in through the socket as the system user of the same name.
do $$
begin
  if to_regclass('jf_activity_watchdog') is null or to_regclass('jf_playback_activity') is null
     or to_regclass('jf_library_episodes') is null then
    raise notice 'Jellystat has no tables yet: nothing granted';
    return;
  end if;
  if not exists (select from pg_roles where rolname = 'nas-dashboard') then
    create role "nas-dashboard" login connection limit 3;
  end if;
  alter role "nas-dashboard" set statement_timeout = '5s';
  grant select ("UserName", "NowPlayingItemName", "SeriesName", "EpisodeId", "DeviceName", "IsPaused", "PlayMethod",
                "PlaybackDuration", "ActivityDateInserted") on jf_activity_watchdog to "nas-dashboard";
  grant select ("UserName", "NowPlayingItemName", "SeriesName", "EpisodeId", "ActivityDateInserted")
    on jf_playback_activity to "nas-dashboard";
  grant select ("EpisodeId", "ParentIndexNumber", "IndexNumber") on jf_library_episodes to "nas-dashboard";
end
$$;
