-- Who watches something right now, and who did last: one JSON object. Jellystat keeps the first table while
-- something plays (it asks Jellyfin every second) and moves the row to the second when it ends.
-- What this may read is in watching-grant.sql.
select json_build_object(
  'now', coalesce((
    select json_agg(json_build_object(
      'user', w."UserName", 'title', w."NowPlayingItemName", 'series', w."SeriesName",
      'season', e."ParentIndexNumber", 'episode', e."IndexNumber",
      'device', w."DeviceName", 'paused', w."IsPaused", 'converting', w."PlayMethod" = 'Transcode',
      -- Its own count stands still between a start or resume and the next pause.
      'seconds', w."PlaybackDuration" + case when w."IsPaused" then 0
        else greatest(0, extract(epoch from now() - w."ActivityDateInserted"))::int end
    ) order by w."UserName", w."DeviceName")
    from jf_activity_watchdog w
    left join lateral (
      select "ParentIndexNumber", "IndexNumber" from jf_library_episodes where "EpisodeId" = w."EpisodeId" limit 1
    ) e on true
  ), '[]'::json),
  'last', (
    select json_build_object(
      'user', p."UserName", 'title', p."NowPlayingItemName", 'series', p."SeriesName",
      'season', e."ParentIndexNumber", 'episode', e."IndexNumber",
      'ended', extract(epoch from p."ActivityDateInserted")::bigint
    )
    from jf_playback_activity p
    left join lateral (
      select "ParentIndexNumber", "IndexNumber" from jf_library_episodes where "EpisodeId" = p."EpisodeId" limit 1
    ) e on true
    order by p."ActivityDateInserted" desc limit 1
  )
);
