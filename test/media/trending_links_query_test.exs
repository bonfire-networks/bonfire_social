defmodule Bonfire.Social.Media.TrendingLinksQueryTest do
  # the trending links aggregate groups its activities by object (`max` and `count(DISTINCT …)`), so an activity read twice changes nothing, and it needs no dedup: the dedup a popularity sort gets in a feed (a semi-join of `pointers_pointer` on the feed's activity ids) made Postgres join every pointer row before filtering, and the dashboard's trending links timed out
  use Bonfire.Social.DataCase, async: false

  alias Bonfire.Social.Media

  @moduletag :backend

  # the SQL of every query the calling process runs while `fun` runs
  defp queries_run(fun) do
    test_pid = self()
    handler_id = {__MODULE__, make_ref()}
    event = Bonfire.Common.Config.repo().config()[:telemetry_prefix] ++ [:query]

    :telemetry.attach(
      handler_id,
      event,
      fn _event, _measurements, metadata, _config ->
        if self() == test_pid, do: send(test_pid, {handler_id, metadata.query})
      end,
      nil
    )

    try do
      fun.()
      drain(handler_id, [])
    after
      :telemetry.detach(handler_id)
    end
  end

  defp drain(handler_id, acc) do
    receive do
      {^handler_id, sql} -> drain(handler_id, [sql | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  test "the trending links query reads the feed without a semi-join of pointers on it" do
    media_sql =
      queries_run(fn -> Media.list_trending_paginated(cache: false, limit: 5) end)
      |> Enum.filter(&(&1 =~ "bonfire_files_media"))

    assert [_ | _] = media_sql, "expected a trending links query to run"

    for sql <- media_sql do
      assert sql =~ "bonfire_data_social_feed_publish",
             "expected the query to read the feed, got: #{sql}"

      refute sql =~ ~r/ IN \(SELECT \w+\."id" FROM "bonfire_data_social_feed_publish"/,
             "expected no semi-join on the feed's activity ids, got: #{sql}"
    end
  end
end
