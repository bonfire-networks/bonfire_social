defmodule Bonfire.Social.FeedNewerBoundedTest do
  @moduledoc """
  A page newer than a `before` cursor (what Mastodon apps ask for with `min_id`/`since_id`) is read ascending from the cursor, so its query must carry a plain `id > cursor` bound and a LIMIT, and Postgres must be able to use the id index for that bound. Otherwise it scans the history below the cursor and hits the statement timeout.
  """
  use Bonfire.Social.DataCase, async: false
  @moduletag :backend

  alias Bonfire.Common.Repo
  alias Bonfire.Social.FeedLoader

  import Bonfire.Posts.Fake

  setup do
    author = fake_user!("feed newer bounded author")

    for i <- 1..4 do
      fake_post!(author, "public", %{
        post_content: %{name: "Bounded #{i}", html_body: "Bounded #{i}"}
      })
    end

    cursor =
      FeedLoader.feed(:local, current_user: author, paginate: [limit: 3])
      |> Map.fetch!(:edges)
      |> List.last()
      |> then(&(id(&1) || e(&1, :activity, :id, nil)))

    {:ok, author: author, cursor: cursor}
  end

  # the statements the feed ran, as `{sql, params}`, captured from the repo's telemetry
  defp capture_queries(fun) do
    event = Repo.config()[:telemetry_prefix] ++ [:query]
    me = self()
    handler_id = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler_id,
      event,
      fn _event, _measurements, %{query: sql, params: params}, _config ->
        if self() == me or me in List.wrap(Process.get(:"$callers")),
          do: send(me, {handler_id, sql, params})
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
      {^handler_id, sql, params} -> drain(handler_id, [{sql, params} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  for feed <- [:local, :explore, :my] do
    test "the #{feed} feed's newer-than query is bounded by the cursor and limited", %{
      author: author,
      cursor: cursor
    } do
      queries =
        capture_queries(fn ->
          FeedLoader.feed(unquote(feed), %{},
            current_user: author,
            paginate: [before: cursor, limit: 2]
          )
        end)

      {sql, params} =
        Enum.find(queries, fn {sql, _} ->
          sql =~ "bonfire_data_social_feed_publish" and sql =~ ~r/LIMIT \$\d+/
        end) ||
          flunk("no limited feed query ran, got: #{inspect(Enum.map(queries, &elem(&1, 0)))}")

      assert sql =~ ~r/\."id" > \$\d+/, "expected a plain `id > cursor` bound, got:\n#{sql}"

      refute sql =~ ~r/\."id" IS NULL/, "expected no `OR id IS NULL`, got:\n#{sql}"

      plan =
        Repo.transaction(fn ->
          Repo.query!("SET LOCAL enable_seqscan = off")
          %{rows: rows} = Repo.query!("EXPLAIN " <> sql, params)
          Enum.map_join(rows, "\n", &List.first/1)
        end)
        |> elem(1)

      IO.puts("PLAN #{unquote(feed)}:\n#{plan}\nSQL: #{sql}")
      assert plan =~ ~r/Index Cond: .*"?id"? > /, "expected an index range on id, got:\n#{plan}"
    end
  end
end
