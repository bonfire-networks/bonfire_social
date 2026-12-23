defmodule Bonfire.Social.FeedUnnamedPageQueryTest do
  @moduledoc """
  A feed's page query must be sent as an unnamed statement, so Postgres plans it for its values every time: under the generic plan of a named statement it can't see the `feed_id = ANY($n)` list or the LIMIT, and reads and sorts every publish of the listed feeds. Every other query stays named, so its plan stays cached.

  Named statements are the ones Postgres lists in `pg_prepared_statements` for the connection (the SQL sandbox gives the test a single one); unnamed statements are never listed there.
  """
  use Bonfire.Social.DataCase, async: false
  @moduletag :backend

  alias Bonfire.Common.Repo
  alias Bonfire.Social.FeedLoader

  import Bonfire.Posts.Fake
  import Ecto.Query, only: [from: 2]

  setup do
    author = fake_user!("feed unnamed page query author")

    for i <- 1..3 do
      fake_post!(author, "public", %{
        post_content: %{name: "Unnamed #{i}", html_body: "Unnamed #{i}"}
      })
    end

    {:ok, author: author}
  end

  # the SQL of the queries run by `fun`, captured from the repo's telemetry
  defp capture_queries(fun) do
    event = Repo.config()[:telemetry_prefix] ++ [:query]
    me = self()
    handler_id = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler_id,
      event,
      fn _event, _measurements, %{query: sql}, _config ->
        if self() == me or me in List.wrap(Process.get(:"$callers")),
          do: send(me, {handler_id, sql})
      end,
      nil
    )

    try do
      result = fun.()
      {result, drain(handler_id, [])}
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

  defp named_statements do
    %{rows: rows} = Repo.query!("SELECT statement FROM pg_prepared_statements")
    MapSet.new(rows, &List.first/1)
  end

  # either a page of activities from a list of feeds, or a page of media aggregated from a feed's activities
  defp page_query?(sql) do
    sql =~ "bonfire_data_social_feed_publish" and sql =~ ~r/LIMIT \$\d+/ and
      (sql =~ ~r/"feed_id" = ANY\(\$\d+\)/ or sql =~ "newest_activity_id")
  end

  for {label, feed, opts} <- [
        {"explore feed", :explore, []},
        {"my feed", :my, []},
        {"my feed without deferred join", :my, [query_with_deferred_join: false]},
        {"feed of media", :images, []}
      ] do
    test "the #{label}'s page query is sent unnamed, and other queries named", %{author: author} do
      {_, queries} =
        capture_queries(fn ->
          FeedLoader.feed(
            unquote(feed),
            %{},
            [current_user: author, paginate: [limit: 2]] ++ unquote(opts)
          )

          # an ordinary lookup as the control, since some feeds run nothing but their page query
          Repo.all(from(p in Needle.Pointer, where: p.id == ^author.id))
        end)

      {page_queries, other_queries} = Enum.split_with(queries, &page_query?/1)

      assert page_queries != [], "no feed page query ran, got: #{inspect(queries)}"

      named = named_statements()

      for sql <- page_queries do
        refute sql in named, "expected the page query to be unnamed:\n#{sql}"
      end

      assert Enum.any?(other_queries, &(&1 in named)),
             "expected other queries to stay named, got: #{inspect(other_queries)}"
    end
  end
end
