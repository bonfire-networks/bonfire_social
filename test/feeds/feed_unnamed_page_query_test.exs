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

  describe "a page newer than a cursor, with nothing to show" do
    setup %{author: author} do
      %{edges: [newest | _]} = posts_by(author, author, limit: 5)

      {:ok, reader: fake_user!("feed empty page reader"), cursor: newest.activity.id}
    end

    test "reads no further window when nothing is newer", %{
      author: author,
      reader: reader,
      cursor: cursor
    } do
      {page, queries} =
        capture_queries(fn -> posts_by(author, reader, before: cursor, limit: 1) end)

      assert page.edges == []
      assert %{end_cursor: nil, start_cursor: nil} = page.page_info
      assert_only_first_window(queries)
    end

    test "reads no further window when the few newer posts are all hidden from the reader", %{
      author: author,
      reader: reader,
      cursor: cursor
    } do
      publish_many(author, "mentions", 2)

      assert length(posts_by(author, author, before: cursor, limit: 5).edges) == 2,
             "the newer posts should be in the feed for their author"

      {page, queries} =
        capture_queries(fn -> posts_by(author, reader, before: cursor, limit: 1) end)

      assert page.edges == []
      assert_only_first_window(queries)
    end

    test "still finds a visible post behind more hidden ones than a window holds", %{
      author: author,
      reader: reader,
      cursor: cursor
    } do
      # with `limit: 1` each of the two windows holds 7 activities
      publish_many(author, "mentions", 14)
      visible = fake_post!(author, "public", %{post_content: %{html_body: "Behind the hidden"}})

      {page, queries} =
        capture_queries(fn -> posts_by(author, reader, before: cursor, limit: 1) end)

      assert FeedLoader.feed_contains?(page, visible)

      # shows that `whole_feed_page_query?/1`, which the other tests refute, does recognise that query
      assert Enum.any?(queries, &whole_feed_page_query?/1)
    end

    test "doesn't skip a visible post just after a first window of hidden ones, when the page is smaller than the default",
         %{author: author, reader: reader, cursor: cursor} do
      Process.put([:bonfire, :default_pagination_limit], 6)

      # with `limit: 1` the first window holds 7 activities, and twice the default page size is 12
      publish_many(author, "mentions", 8)
      nearest = fake_post!(author, "public", %{post_content: %{html_body: "Nearest visible"}})
      publish_many(author, "mentions", 4)
      further = fake_post!(author, "public", %{post_content: %{html_body: "Further visible"}})

      # control: a page big enough to need no second window has both, the newest first
      assert %{edges: [first, second]} = posts_by(author, reader, before: cursor, limit: 6)
      assert first.activity.object_id == further.id
      assert second.activity.object_id == nearest.id

      assert %{edges: [entry]} = posts_by(author, reader, before: cursor, limit: 1)

      assert entry.activity.object_id == nearest.id,
             "expected the visible post nearest the cursor, got #{if entry.activity.object_id == further.id, do: "the further one, so the nearest was skipped", else: "another"}"
    end
  end

  # bookmarks are published to no feed, so their page can't be read from `FeedPublish`
  test "the bookmarks feed finds its page in the first window, and the next page after it", %{
    author: author
  } do
    reader = fake_user!("feed bookmarks reader")

    [first, second] =
      for i <- 1..2 do
        post = fake_post!(author, "public", %{post_content: %{html_body: "Bookmarked #{i}"}})
        assert {:ok, _} = Bonfire.Social.Bookmarks.bookmark(reader, post)
        post
      end

    {page, queries} =
      capture_queries(fn ->
        FeedLoader.feed(:bookmarks, %{}, current_user: reader, paginate: [limit: 1])
      end)

    assert [%{activity: %{object_id: object_id}}] = page.edges
    assert object_id == second.id

    # one page query, so neither the wider window nor the query without one had to run
    assert [_] = Enum.filter(queries, &(&1 =~ "INNER JOIN (SELECT" and &1 =~ ~r/LIMIT \$\d+$/))

    assert %{edges: [%{activity: %{object_id: next_object_id}}]} =
             FeedLoader.feed(:bookmarks, %{},
               current_user: reader,
               paginate: [limit: 1, after: page.page_info.end_cursor]
             )

    assert next_object_id == first.id
  end

  defp posts_by(author, reader, paginate) do
    FeedLoader.feed(
      :custom,
      %{subjects: [author.id], activity_types: [:create], time_limit: 0},
      current_user: reader,
      query_with_deferred_join: true,
      paginate: paginate
    )
  end

  defp publish_many(author, boundary, count) do
    for i <- 1..count do
      fake_post!(author, boundary, %{post_content: %{html_body: "Newer #{i}"}})
    end
  end

  # the page is read through a subquery that picks a window of candidates first
  defp windowed_page_query?(sql),
    do: sql =~ "bonfire_data_social_feed_publish" and sql =~ "INNER JOIN (SELECT"

  # the last resort, with no window: checks boundaries and joins preloads over the whole feed
  defp whole_feed_page_query?(sql),
    do:
      sql =~ "bonfire_data_social_feed_publish" and sql =~ ~r/LIMIT \$\d+$/ and
        not windowed_page_query?(sql)

  defp assert_only_first_window(queries) do
    assert [_] = Enum.filter(queries, &windowed_page_query?/1)
    refute Enum.any?(queries, &whole_feed_page_query?/1)

    named = named_statements()

    refute Enum.any?(queries, &(&1 =~ "bonfire_data_social_feed_publish" and &1 in named)),
           "expected every query on the feed to be unnamed"
  end
end
