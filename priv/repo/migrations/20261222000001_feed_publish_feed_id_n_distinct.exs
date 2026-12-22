defmodule Bonfire.Social.Repo.Migrations.FeedPublishFeedIdNDistinct do
  @moduledoc false
  use Ecto.Migration

  # `ANALYZE` samples 300 rows per statistics target (30,000 by default), which on a large `feed_publish` with a few huge feeds (notifications, the local feed) and many small outboxes guesses far too few distinct feeds: 19,169 instead of 849,032 on a 17M-row table. Postgres then expects hundreds of rows per outbox, and a feed of many outboxes (eg. every known group's) reads the whole activity table instead of looking up each outbox by index (1.7 s instead of 0.26 s).
  #
  # This counts this database's real share of distinct feeds and stores it as a negative `n_distinct` (a fraction of the rows), so the estimate follows the table's growth and every later `ANALYZE` keeps it. The count reads the whole table once (2.6 s on 17M rows). An empty table is skipped, and its estimate left to `ANALYZE`.
  #
  # Limit: the fraction is a snapshot. If the share of distinct feeds changes a lot later, re-run the count and set it again by hand, or remove it with `ALTER TABLE bonfire_data_social_feed_publish ALTER COLUMN feed_id RESET (n_distinct)` then `ANALYZE bonfire_data_social_feed_publish`.
  def up do
    # run now, not buffered like `execute`, so the count isn't cancelled by the usual statement timeout (the migration runs in a transaction, so this ends with it)
    repo().query!("SET LOCAL statement_timeout = 0")

    %{rows: [[distinct, total]]} =
      repo().query!(
        "SELECT count(DISTINCT feed_id), count(*) FROM bonfire_data_social_feed_publish",
        [],
        timeout: :infinity
      )

    if total > 0 do
      fraction = Float.round(-distinct / total, 4) |> min(-0.0001)

      repo().query!(
        "ALTER TABLE bonfire_data_social_feed_publish ALTER COLUMN feed_id SET (n_distinct = #{fraction})"
      )

      repo().query!("ANALYZE bonfire_data_social_feed_publish", [], timeout: :infinity)
    end
  end

  def down do
    execute("ALTER TABLE bonfire_data_social_feed_publish ALTER COLUMN feed_id RESET (n_distinct)")
    execute("ANALYZE bonfire_data_social_feed_publish")
  end
end
