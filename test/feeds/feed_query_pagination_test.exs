defmodule Bonfire.Social.FeedPaginationTest do
  use Bonfire.Social.DataCase, async: true
  use Bonfire.Common.Utils

  import Bonfire.Social.Fake
  import Bonfire.Posts.Fake
  import Ecto.Query

  alias Bonfire.Social.FeedActivities
  alias Bonfire.Social.FeedLoader
  alias Bonfire.Social.Feeds
  alias Bonfire.Posts
  alias Needle.Pointer

  # :local/:remote produce structurally different queries per strategy: the legacy `:or_filter` 4-join
  # `feed_id == ^ OR <peered joins>` vs the addressed `feed_id in ^[buckets]`. These shape assertions
  # branch on the active strategy so they hold under both.
  defp addressed?,
    do:
      Bonfire.Common.Config.get([Bonfire.Social.Feeds, :feed_origin_strategy], :or_filter) ==
        :addressed

  test "return: :query returns an Ecto.Query struct" do
    # Get a query using the return: :query option
    query = FeedLoader.feed(:local, return: :query)

    # Test that it returns an Ecto.Query
    assert %Ecto.Query{} = query

    # Convert query to string for inspection
    query_string = Inspect.Ecto.Query.to_string(query)

    # Check for expected query components
    assert query_string =~ "from f0 in Bonfire.Data.Social.FeedPublish"
    assert query_string =~ "join: a1 in Bonfire.Data.Social.Activity,\n  as: :activity,"
    assert query_string =~ "preload: ["

    # Should have ordering
    assert query_string =~ "order_by: [desc: a1.id]"
  end

  test "guest local feed origin filter keeps local feed membership fast path" do
    query = FeedLoader.feed(:local, return: :query, preload: false)

    query_string = Inspect.Ecto.Query.to_string(query)

    # guest :local = the fast single-feed membership path either way (legacy `== local_public`, addressed
    # `in [local_public]`) — never the peered origin joins
    assert query_string =~ if(addressed?(), do: "feed_id in ^", else: "feed_id == ^")
    refute query_string =~ "subject_peered"
    refute query_string =~ "object_peered"
  end

  describe "feed_ids filter scopes the query" do
    # the preset form is the group page's call; the other two must scope the same way
    for {label, call} <- [
          preset: {:recent_discussions},
          custom: {:custom},
          map_only: {}
        ] do
      test "when called as #{label}" do
        user = fake_user!("feed_ids scope viewer")
        outbox_id = Feeds.feed_id(:outbox, fake_user!("feed_ids scope author"))

        query =
          case unquote(Macro.escape(call)) do
            {name} ->
              FeedLoader.feed(name, %{feed_ids: [outbox_id]},
                current_user: user,
                return: :query
              )

            {} ->
              FeedLoader.feed(%{feed_ids: [outbox_id]}, current_user: user, return: :query)
          end

        assert %Ecto.Query{} = query
        {_sql, params} = Ecto.Adapters.SQL.to_sql(:all, Bonfire.Common.Repo, query)

        assert Needle.ULID.dump!(outbox_id) in List.flatten(params),
               "the query should filter by the given feed_ids"
      end
    end
  end

  test "authenticated local feed origin filter also includes visible local actor activities" do
    user = fake_user!("viewer")
    query = FeedLoader.feed(:local, return: :query, preload: false, current_user: user)

    query_string = Inspect.Ecto.Query.to_string(query)

    if addressed?() do
      # addressed authenticated :local = `fp.feed_id in [local_public, local_instance_only, local_custom]`
      # — the bucket list already encodes "local-authored + visible", so no origin OR / peered joins
      assert query_string =~ "feed_id in ^"
      refute query_string =~ "subject_peered"
      refute query_string =~ "object_peered"
    else
      assert query_string =~ "feed_id == ^"
      assert query_string =~ " or "
      assert query_string =~ "subject_peered"
      assert query_string =~ "object_peered"

      assert query_string =~ "as: :subject_character" and
               query_string =~ "as: :subject_peered" and
               query_string =~ "as: :object_peered" and
               query_string =~ "is_nil(" and
               query_string =~ "peer_id"
    end
  end

  describe "feed pagination with deferred join" do
    setup do
      # Create a user
      user = fake_user!("pagination_tester")

      # Create a large number of posts
      posts =
        for i <- 1..20 do
          fake_post!(user, "public", %{
            post_content: %{
              name: "Test post #{i}",
              html_body: "Content for post #{i}"
            }
          })
        end

      # Ensure deferred join is enabled for these tests, for this test process only, so async tests running alongside keep the global value
      Process.put([:bonfire_social, Bonfire.Social.Feeds, :query_with_deferred_join], true)

      # Return the context for tests
      %{
        user: user,
        posts: posts
      }
    end

    test "works with default settings", %{
      user: user,
      posts: posts
    } do
      # Get the first page of posts
      feed = FeedLoader.feed(:custom, %{}, current_user: user, limit: 5, preload: false)

      # Ensure we got some results
      assert length(feed.edges) > 0
      # Should be limited to 5
      assert length(feed.edges) <= 5
      # Should have pagination info
      assert feed.page_info
      assert feed.page_info.end_cursor
    end

    test "correctly handles empty results from deferred join", %{
      user: user
    } do
      # Force an empty result set by using a filter that won't match anything
      feed =
        FeedLoader.feed(
          :custom,
          %{tags: ["nonexistent_tag"]},
          current_user: user,
          limit: 5,
          query_with_deferred_join: true
        )

      # Should have empty edges
      assert feed.edges == []
    end

    test "has correct query structure and pagination behaviour", %{user: user} do
      # Set up common options
      opts = [
        current_user: user,
        query_with_deferred_join: true,
        limit: 5,
        #  to avoid deduping messing with the count
        show_objects_only_once: false,
        preload: false
      ]

      # PART 1: Verify the structure of the first page query
      # -----------------------------------------------------
      query = FeedLoader.feed(:local, opts ++ [return: :query])

      assert %Ecto.Query{} = query
      query_string = Inspect.Ecto.Query.to_string(query)

      # Verify query structure
      assert query_string =~ "from f0 in Bonfire.Data.Social.FeedPublish"
      assert query_string =~ " in subquery(from "
      assert query_string =~ "preload: ["
      assert query_string =~ "order_by: [desc: a1.id]"

      # First page should have a limit but not cursor-based filtering
      assert query_string =~ "limit: ^6"
      refute query_string =~ "where: f0.id < ^"

      # PART 2: Execute the first page query and get pagination info
      # -----------------------------------------------------
      assert %{edges: first_edges, page_info: %{end_cursor: after_cursor}} =
               FeedLoader.feed_many_paginated(query, %{}, opts)

      # Verify first page results
      assert is_list(first_edges)
      assert length(first_edges) > 0
      # Should respect the limit
      assert length(first_edges) <= 5
      assert is_binary(after_cursor)

      # PART 3: Verify the structure of the second page query
      # -----------------------------------------------------
      query2 =
        FeedLoader.feed(
          :local,
          opts ++
            [
              return: :query,
              after: after_cursor
            ]
        )

      assert %Ecto.Query{} = query2
      query2_string = Inspect.Ecto.Query.to_string(query2)

      # Verify second page query structure
      assert query2_string =~ " in subquery(from"
      assert query_string =~ "order_by: [desc: a1.id]"
      # Second page should have cursor-based filtering
      assert query2_string =~ "limit: ^6"
      assert query2_string =~ "where: f0.id < ^\""

      # the id is never null, so its bound stays a plain comparison that Postgres can use as an index condition
      refute query2_string =~ "is_nil(f0.id)"
      # TODO: The ID corresponding to the cursor value should be in the query
      # assert query2_string =~ after_cursor

      # PART 4: Execute the second page query and verify results
      # -----------------------------------------------------
      assert %{edges: second_edges, page_info: _} =
               FeedLoader.feed_many_paginated(query2, %{}, opts)

      # Verify second page results
      assert is_list(second_edges)
      assert length(second_edges) > 0
      # Should respect the limit
      assert length(second_edges) <= 5

      # PART 5: Verify pagination works correctly (no overlap between pages)
      # -----------------------------------------------------
      # Get IDs from both pages
      first_ids = Enum.map(first_edges, fn edge -> edge.activity.id end)
      second_ids = Enum.map(second_edges, fn edge -> edge.activity.id end)

      # There should be no overlap in IDs between pages
      common_ids = MapSet.intersection(MapSet.new(first_ids), MapSet.new(second_ids))
      assert MapSet.size(common_ids) == 0, "Expected no overlap between page 1 and page 2"

      # PART 6: Verify we can navigate through the high-level API as well
      # -----------------------------------------------------
      api_first_page = FeedLoader.feed(:local, %{}, opts)

      # Verify API results match query results
      assert length(api_first_page.edges) == length(first_edges)

      api_second_page =
        FeedLoader.feed(
          :local,
          %{},
          opts ++
            [after: api_first_page.page_info.end_cursor]
        )

      # Verify API results match query results
      assert length(api_second_page.edges) == length(second_edges)

      # Again ensure no overlap
      api_first_ids = Enum.map(api_first_page.edges, fn edge -> edge.activity.id end)
      api_second_ids = Enum.map(api_second_page.edges, fn edge -> edge.activity.id end)
      api_common_ids = MapSet.intersection(MapSet.new(api_first_ids), MapSet.new(api_second_ids))
      assert MapSet.size(api_common_ids) == 0, "Expected no overlap between API page 1 and page 2"
    end
  end

  #  NOTE: not sure if behaviour broken or test out of date?
  @tag :todo
  test "attempts pagination to next window before falling back to non-deferred query" do
    limit = 4
    user = fake_user!()
    other_user = fake_user!()
    default_join_multiply_limit = 2

    # Use a unique tag to ensure we control the results
    unique_tag = "next_window_test"

    # Create posts with this tag that should appear in later windows
    tagged_posts =
      for i <- 1..limit do
        fake_post!(user, "public", %{
          post_content: %{
            name: "Next Window Test #{i}",
            # Adding the tag in content
            html_body: "Content with ##{unique_tag}"
          }
        })
      end

    # Create (more recent) posts that would appear in the first window but won't be included by boundaries
    for i <- 1..(limit * 2 + 1) do
      fake_post!(other_user, "mentions", %{
        post_content: %{
          name: "First Window Test #{i}",
          html_body: "Hidden Content"
        }
      })
    end

    # Get the query with return: :query to inspect it
    first_window_query =
      FeedLoader.feed(
        :explore,
        %{},
        current_user: user,
        limit: limit,
        query_with_deferred_join: true,
        return: :query
      )

    # Verify first window query structure
    assert %Ecto.Query{} = first_window_query
    query_string = Inspect.Ecto.Query.to_string(first_window_query)

    # Should have a subquery with deferred join
    assert query_string =~ " in subquery(from"
    assert query_string =~ "order_by: [desc:"
    assert query_string =~ "limit: ^#{limit + 1}"

    # Execute the query to simulate first window being empty
    assert %{edges: edges, page_info: %{end_cursor: next_cursor}} =
             FeedLoader.feed_many_paginated(first_window_query, %{},
               current_user: user,
               limit: limit,
               query_with_deferred_join: true,
               # infinite_pages: true,
               #  to avoid deduping messing with the count
               show_objects_only_once: false
             )

    # Will be empty because our tagged posts are not in first window
    refute FeedLoader.feed_contains?(edges, "next_window_test")
    refute FeedLoader.feed_contains?(edges, "First Window Test")
    assert edges == []

    deferred_join_multiply_limit = 4

    # Now get the next window query. The offset has to be asked for explicitly: `multiply_limit` alone only widens the window, it must never skip rows, or every load_more would leave a hole in the feed (issue #2245).
    next_window_query =
      FeedLoader.feed(
        :explore,
        %{},
        current_user: user,
        limit: limit,
        query_with_deferred_join: true,
        return: :query,
        deferred_join_multiply_limit: deferred_join_multiply_limit,
        deferred_join_offset: default_join_multiply_limit * limit
      )

    # Verify next window query structure
    assert %Ecto.Query{} = next_window_query
    next_query_string = Inspect.Ecto.Query.to_string(next_window_query)

    # Should still have a subquery structure
    assert next_query_string =~ " in subquery(from"

    # Should offset limit but NOT have cursor-based filtering
    assert next_query_string =~ "offset: ^#{default_join_multiply_limit * limit}"
    refute next_query_string =~ "where: (a1.id < ^"

    # ...and a multiply_limit on its own must NOT produce an offset
    plain_query =
      FeedLoader.feed(
        :explore,
        %{},
        current_user: user,
        limit: limit,
        query_with_deferred_join: true,
        return: :query,
        deferred_join_multiply_limit: deferred_join_multiply_limit
      )

    refute Inspect.Ecto.Query.to_string(plain_query) =~ "offset: ^"

    # Should have larger limit (multiply_limit: 3)
    # The limit parameter will be bound
    assert next_query_string =~
             "limit: ^#{limit * deferred_join_multiply_limit + 1}"

    # but not in outer query
    assert next_query_string =~ "limit: ^#{limit + 1}"

    # Execute the next window query - should find our tagged posts
    next_window_results =
      FeedLoader.feed_many_paginated(next_window_query, %{},
        current_user: user,
        limit: limit,
        after: next_cursor,
        query_with_deferred_join: true,
        deferred_join_multiply_limit: 3,
        #  to avoid deduping messing with the count
        show_objects_only_once: false,
        preload: false
      )

    assert %{edges: next_edges} = next_window_results
    assert length(next_edges) > 0
    assert FeedLoader.feed_contains?(next_edges, "next_window_test")

    # Execute a normal query - should also find our tagged posts using the high-level API which automatically attempts to load next window or removed the deferred join if nothing is found the 2nd time
    automatic_next_window_results =
      FeedLoader.feed(:explore, %{},
        current_user: user,
        limit: limit,
        after: next_cursor,
        query_with_deferred_join: true,
        # deferred_join_multiply_limit: 3,
        #  to avoid deduping messing with the count
        show_objects_only_once: false,
        preload: false
      )

    assert %{edges: next_edges} = next_window_results
    assert length(next_edges) > 0
    assert FeedLoader.feed_contains?(next_edges, "next_window_test")
  end

  describe "like_count sorting paged through `paginate:`" do
    # load more passes the cursor as `paginate: [after: …]`, so the sort's cursor fields must reach Paginator from there; counts run opposite to id order so an id-only cursor can't pass by accident
    test "pages in like order when the oldest post has the most likes" do
      viewer = fake_user!("like paging viewer")
      author = fake_user!("like paging author")
      likers = for n <- 1..3, do: fake_user!("like paging liker #{n}")

      [oldest, middle, newest] =
        for name <- ["oldest", "middle", "newest"] do
          fake_post!(author, "public", %{post_content: %{name: name, html_body: name}})
        end

      for {post, like_count} <- [{oldest, 3}, {middle, 2}, {newest, 1}],
          liker <- Enum.take(likers, like_count) do
        {:ok, _} = Bonfire.Social.Likes.like(liker, post)
      end

      filters = %{
        feed_ids: [Feeds.feed_id(:outbox, author)],
        sort_by: :like_count,
        sort_order: :desc,
        time_limit: 0
      }

      pages =
        Stream.unfold({:first, 0}, fn
          {nil, _} ->
            nil

          {_, 5} ->
            nil

          {cursor, n} ->
            paginate = if cursor == :first, do: [limit: 1], else: [limit: 1, after: cursor]

            %{edges: edges, page_info: page_info} =
              FeedLoader.feed(:custom, filters, current_user: viewer, paginate: paginate)

            {Enum.map(edges, &e(&1, :activity, :object_id, nil)), {page_info.end_cursor, n + 1}}
        end)
        |> Enum.to_list()

      assert List.flatten(pages) == [oldest.id, middle.id, newest.id],
             "expected pages [oldest], [middle], [newest] (oldest=#{oldest.id} middle=#{middle.id} newest=#{newest.id}), got: #{inspect(pages)}"
    end
  end

  describe "paging all the way down" do
    # pages after the first bound the cursor field with a plain comparison (no `OR … IS NULL`, which Postgres can't use as an index condition), so the pages together must still equal one big page
    for {name, extra_filters} <- [
          {"the id sort", %{}},
          {"a thread-grouped feed", %{dedup_by_thread: true}},
          {"a thread-grouped feed, newest first",
           %{dedup_by_thread: true, sort_by: :date_created}},
          {"a thread-grouped feed, most replies", %{dedup_by_thread: true, sort_by: :reply_count}}
        ] do
      test "#{name} returns what one big page does" do
        viewer = fake_user!("deep paging viewer")
        author = fake_user!("deep paging author")

        posts =
          for n <- 1..7,
              do: fake_post!(author, "public", %{post_content: %{html_body: "deep paging #{n}"}})

        # a reply-count feed lists only posts with replies
        if unquote(extra_filters[:sort_by]) == :reply_count do
          replier = fake_user!("deep paging replier")

          for post <- posts,
              do:
                fake_post!(replier, "public", %{
                  post_content: %{html_body: "reply"},
                  reply_to_id: post.id
                })
        end

        filters =
          Map.merge(
            %{feed_ids: [Feeds.feed_id(:outbox, author)], time_limit: 0},
            unquote(Macro.escape(extra_filters))
          )

        object_ids = fn %{edges: edges} -> Enum.map(edges, &e(&1, :activity, :object_id, nil)) end

        all =
          FeedLoader.feed(:custom, filters, current_user: viewer, paginate: [limit: 10])
          |> object_ids.()

        assert length(all) == 7

        paged =
          Stream.unfold({:first, 0}, fn
            {nil, _} ->
              nil

            {_, 8} ->
              nil

            {cursor, n} ->
              paginate = if cursor == :first, do: [limit: 2], else: [limit: 2, after: cursor]

              page = FeedLoader.feed(:custom, filters, current_user: viewer, paginate: paginate)
              {object_ids.(page), {page.page_info.end_cursor, n + 1}}
          end)
          |> Enum.to_list()

        assert List.flatten(paged) == all,
               "expected the pages to add up to the big page #{inspect(all)}, got: #{inspect(paged)}"

        assert length(paged) == 4
      end
    end
  end

  describe "popularity sort time window" do
    # the score is computed over three joins, so no index can give its order: without a window Postgres scores every post (35s on a real instance), so asking for none gets the max window instead
    test "popularity_score with no window gets the max window" do
      max = Bonfire.Common.Config.get([Bonfire.Social.FeedLoader, :max_sort_window_days], 30)

      assert feed_sql(%{sort_by: :popularity_score, time_limit: 0}, []) ==
               feed_sql(%{sort_by: :popularity_score, time_limit: max}, []),
             "expected time_limit 0 to be clamped to #{max} days"
    end

    test "unbounded_sort keeps popularity_score without a window" do
      refute feed_sql(%{sort_by: :popularity_score, time_limit: 0}, unbounded_sort: true) ==
               feed_sql(%{sort_by: :popularity_score, time_limit: 30}, unbounded_sort: true)
    end

    test "count sorts keep no window (their index gives the order)" do
      refute feed_sql(%{sort_by: :like_count, time_limit: 0}, []) ==
               feed_sql(%{sort_by: :like_count, time_limit: 30}, [])
    end

    defp feed_sql(filters, opts) do
      query = FeedLoader.feed(:custom, filters, [return: :query, preload: false] ++ opts)
      {sql, _params} = Ecto.Adapters.SQL.to_sql(:all, Bonfire.Common.Repo, query)
      sql
    end
  end

  # a feed of media aggregates every activity in its window, boundary checks included, so a popularity or count sort gets a tighter cap than the 30 days of an activity feed; a date sort pages by media id, so it keeps the instance's window
  describe "media feed sort windows" do
    @default 7
    @max 30

    test "a popularity or count sort asked for no window at all gets the short default" do
      for sort_by <- [:popularity_score, :like_count, :boost_count, :reply_count] do
        assert_days(media_window_days(%{sort_by: sort_by}), @default)
      end
    end

    test "a window asked for is kept up to the max, and a wider one or none is cut to it" do
      assert_days(media_window_days(%{sort_by: :like_count, time_limit: 3}), 3)
      assert_days(media_window_days(%{sort_by: :like_count, time_limit: 20}), 20)
      assert_days(media_window_days(%{sort_by: :like_count, time_limit: 365}), @max)

      for sort_by <- [:popularity_score, :like_count, :boost_count, :reply_count] do
        assert_days(media_window_days(%{sort_by: sort_by, time_limit: 0}), @max)
      end
    end

    test "control: a date sort keeps the window asked for, or none" do
      assert_days(media_window_days(%{time_limit: 365}), 365)
      assert media_window_days(%{time_limit: 0}) == nil
    end

    test "control: an activity feed's count sort is not capped" do
      assert_days(activity_window_days(%{sort_by: :like_count, time_limit: 365}), 365)
    end

    # the cutoff is up to a day wider than the days asked for
    defp assert_days(days, expected),
      do:
        assert(
          days in [expected, expected + 1],
          "expected a #{expected} day window, got #{inspect(days)}"
        )

    defp media_window_days(filters), do: window_days(:local_media, filters)
    defp activity_window_days(filters), do: window_days(:explore, filters)

    # the days back of the oldest activity the query reads: the time of the id it compares activity ids with
    defp window_days(feed, filters) do
      query = FeedLoader.feed(feed, filters, return: :query)
      {_sql, params} = Ecto.Adapters.SQL.to_sql(:all, Bonfire.Common.Repo, query)
      now = System.system_time(:millisecond)

      params
      |> Enum.flat_map(fn
        <<ms::48, _::80>> when ms > 0 ->
          days = (now - ms) / 86_400_000
          if days > 0.5 and days < 1500, do: [round(days)], else: []

        _ ->
          []
      end)
      |> Enum.max(fn -> nil end)
    end
  end

  # the feed's rows are one per activity already, so a sort other than by id checks membership of the feed with a semi-join: a `DISTINCT ON (activity.id)` subquery joined in made Postgres build and sort every row of the feed (4M on a large instance, 9.8s) before the page limit applied
  describe "sorts other than by id check the feed with a semi-join" do
    test "count sorts have no dedup subquery over the feed, and a semi-join on it" do
      for sort_by <- [:like_count, :boost_count, :reply_count, :popularity_score] do
        sql = feed_sql(%{sort_by: sort_by, time_limit: 30}, [])

        refute sql =~ "DISTINCT ON", "#{sort_by}: expected no DISTINCT ON, got: #{sql}"
        assert sql =~ ~r/ IN \(SELECT /, "#{sort_by}: expected an IN (SELECT …), got: #{sql}"
      end
    end

    test "control: the default sort by id keeps its dedup in place" do
      assert feed_sql(%{time_limit: 30}, []) =~ "DISTINCT ON"
    end

    # the deferred join already picked one row per activity in its candidate subquery, so the outer query joins it directly. Wrapping the outer query in a semi-join that repeats the subquery made Postgres join every activity with its preloads first (7M rows, minutes on a large instance) and only then filter to the 31 candidates
    test "count sorts with a deferred join don't repeat the candidate subquery inside a semi-join" do
      for sort_by <- [:like_count, :boost_count, :reply_count, :popularity_score] do
        sql =
          feed_sql(%{sort_by: sort_by, time_limit: 30}, query_with_deferred_join: true)

        assert sql =~ ~r/ INNER JOIN \(SELECT /,
               "#{sort_by}: expected the candidate subquery to be joined, got: #{sql}"

        refute sql =~ ~r/ IN \(SELECT [^;]*INNER JOIN \(SELECT /s,
               "#{sort_by}: expected no semi-join around the candidate subquery, got: #{sql}"
      end
    end
  end

  describe "count sort indexes" do
    # a count-sorted feed orders by `desc_nulls_last` and keeps only posts with a count, so an index in that same order lets Postgres walk the posts from the most counted and stop at the page limit, with no time window
    for {table, expected} <- [
          {"bonfire_data_edges_edge_total", ["(table_id, object_count DESC NULLS LAST)"]},
          {"bonfire_data_social_replied",
           ["(total_replies_count DESC NULLS LAST)", "WHERE (total_replies_count > 0)"]}
        ] do
      test "#{table} has an index in count-sort order" do
        %{rows: rows} =
          Bonfire.Common.Repo.query!(
            "SELECT indexdef FROM pg_indexes WHERE tablename = $1",
            [unquote(table)]
          )

        assert Enum.any?(rows, fn [indexdef] ->
                 Enum.all?(unquote(expected), &String.contains?(indexdef, &1))
               end),
               "expected an index on #{unquote(table)} with #{inspect(unquote(expected))}, got: #{inspect(rows)}"
      end
    end
  end

  describe "count sorts list only posts with a count" do
    # a post nobody reacted to isn't trending, and leaving it out lets the count index drive the sort (with posts that have no count row in the result, Postgres has to sort every post in the window)
    for sort_by <- [:like_count, :boost_count, :reply_count] do
      test "#{sort_by}: pages from the most to the least, without the post with none" do
        viewer = fake_user!("count paging viewer")
        author = fake_user!("count paging author")
        others = for n <- 1..2, do: fake_user!("count paging other #{n}")

        [none, one, two] =
          for name <- ["none", "one", "two"] do
            fake_post!(author, "public", %{post_content: %{name: name, html_body: name}})
          end

        for {post, count} <- [{two, 2}, {one, 1}], other <- Enum.take(others, count) do
          react(unquote(sort_by), other, post)
        end

        filters = %{
          feed_ids: [Feeds.feed_id(:outbox, author)],
          sort_by: unquote(sort_by),
          sort_order: :desc,
          time_limit: 0
        }

        pages =
          Stream.unfold({:first, 0}, fn
            {nil, _} ->
              nil

            {_, 5} ->
              nil

            {cursor, n} ->
              paginate = if cursor == :first, do: [limit: 1], else: [limit: 1, after: cursor]

              %{edges: edges, page_info: page_info} =
                FeedLoader.feed(:custom, filters, current_user: viewer, paginate: paginate)

              {Enum.map(edges, &e(&1, :activity, :object_id, nil)), {page_info.end_cursor, n + 1}}
          end)
          |> Enum.to_list()

        assert List.flatten(pages) == [two.id, one.id],
               "expected pages [two], [one] and never none (two=#{two.id} one=#{one.id} none=#{none.id}), got: #{inspect(pages)}"
      end
    end

    defp react(:like_count, user, post), do: {:ok, _} = Bonfire.Social.Likes.like(user, post)
    defp react(:boost_count, user, post), do: {:ok, _} = Bonfire.Social.Boosts.boost(user, post)

    defp react(:reply_count, user, post),
      do: fake_post!(user, "public", %{post_content: %{html_body: "reply"}, reply_to_id: post.id})
  end

  describe "reply_count sorting with exclude_activity_types: [:reply]" do
    setup do
      user = fake_user!("reply_sort_tester")
      replier = fake_user!("replier")

      # Create 12 root posts (more than one page of 5)
      posts =
        for i <- 1..12 do
          fake_post!(user, "public", %{
            post_content: %{
              name: "Discussion #{i}",
              html_body: "Content for discussion #{i}"
            }
          })
        end

      # Add replies to some posts so they have varying reply counts
      # Post 12 gets 5 replies, post 11 gets 4, ..., post 8 gets 1
      for {post, reply_count} <- Enum.zip(Enum.reverse(Enum.take(posts, -5)), 1..5) do
        for j <- 1..reply_count do
          fake_post!(replier, "public", %{
            post_content: %{html_body: "Reply #{j} to #{post.id}"},
            reply_to_id: post.id
          })
        end
      end

      %{user: user, posts: posts}
    end

    test "pagination has no overlap between pages", %{user: user} do
      # 5 posts have replies, so a limit of 2 leaves a second page
      opts = [
        current_user: user,
        limit: 2,
        show_objects_only_once: false,
        preload: false
      ]

      filters = %{
        sort_by: :reply_count,
        sort_order: :desc,
        exclude_activity_types: [:reply]
      }

      # First page
      first_page = FeedLoader.feed(:custom, filters, opts)
      assert length(first_page.edges) > 0
      assert first_page.page_info.end_cursor

      # Second page
      second_page =
        FeedLoader.feed(:custom, filters, opts ++ [after: first_page.page_info.end_cursor])

      assert length(second_page.edges) > 0

      # No overlap
      first_ids = Enum.map(first_page.edges, & &1.activity.id)
      second_ids = Enum.map(second_page.edges, & &1.activity.id)
      overlap = MapSet.intersection(MapSet.new(first_ids), MapSet.new(second_ids))

      assert MapSet.size(overlap) == 0,
             "Pages overlap on IDs: #{inspect(MapSet.to_list(overlap))}"
    end

    test "pagination returns all items across pages", %{user: user} do
      opts = [
        current_user: user,
        limit: 2,
        show_objects_only_once: false,
        preload: false
      ]

      filters = %{
        sort_by: :reply_count,
        sort_order: :desc,
        exclude_activity_types: [:reply]
      }

      all_ids =
        Stream.unfold(nil, fn
          :done ->
            nil

          cursor ->
            page_opts = if cursor, do: opts ++ [after: cursor], else: opts
            page = FeedLoader.feed(:custom, filters, page_opts)

            case page.edges do
              [] -> nil
              edges -> {edges, page.page_info.end_cursor || :done}
            end
        end)
        |> Enum.flat_map(fn edges -> Enum.map(edges, & &1.activity.id) end)

      # the 5 root posts that have replies: no replies (excluded) and no posts without replies (not trending)
      assert length(Enum.uniq(all_ids)) == 5,
             "Expected 5 unique items across all pages, got #{length(Enum.uniq(all_ids))}"
    end
  end

  # not needed because the query already only uses necessary joins
  @tag :todo
  test "optimizes the feed query" do
    # Arrange: Create the exact query as specified
    user_query = test_query()

    # Act: Optimize the query
    optimized_query = EctoSparkles.remove_unused_joins(user_query)
    optimized_string = Inspect.Ecto.Query.to_string(optimized_query)

    # Assert: Check the actual resulting query string
    assert optimized_string =~ "from p0 in Needle.Pointer"
    assert optimized_string =~ "left_join: a1 in assoc(p0, :activity)"
    assert optimized_string =~ "join: f2 in subquery("
    assert optimized_string =~ "on: f2.id == p0.id"
    assert optimized_string =~ "where: is_nil(p0.deleted_at)"
    assert optimized_string =~ "order_by: [desc: a1.id]"
    assert optimized_string =~ "limit: ^41"
    assert optimized_string =~ "offset: ^0"
    assert optimized_string =~ "select: p0"
    # refute optimized_string =~ ":peered"
  end

  # The exact subquery provided by the user
  defp test_query do
    from f0 in Bonfire.Data.Social.FeedPublish,
      as: :main_object,
      join: a1 in Bonfire.Data.Social.Activity,
      as: :activity,
      on: a1.id == f0.id,
      left_join: p2 in Needle.Pointer,
      as: :activity_pointer,
      on: a1.object_id != a1.id and p2.id == a1.id,
      join: p3 in Needle.Pointer,
      as: :object,
      on:
        p3.id == a1.object_id and is_nil(p3.deleted_at) and
          p3.table_id not in ^["6R1VATEMESAGEC0MMVN1CAT10N"],
      left_join: s4 in assoc(a1, :subject),
      as: :subject,
      left_join: c5 in assoc(s4, :character),
      as: :subject_character,
      left_join: p6 in assoc(c5, :peered),
      as: :subject_peered,
      left_join: p7 in assoc(p3, :peered),
      as: :object_peered,
      where: a1.id > ^"01HWJ60VT79357QBDB3KKW2EVM",
      where:
        is_nil(p2.deleted_at) and
          (is_nil(p2.table_id) or p2.table_id not in ^["6R1VATEMESAGEC0MMVN1CAT10N"]),
      where:
        (f0.feed_id == ^"3SERSFR0MY0VR10CA11NSTANCE" or (is_nil(p6.id) and is_nil(p7.id))) and
          a1.subject_id != ^"1ACT1V1TYPVBREM0TESFETCHER",
      where:
        a1.verb_id not in ^[
          "11KES1ND1CATEAM11DAPPR0VA1",
          "20SVBSCR1BET0THE0VTPVT0F1T",
          "7PDATETHESTATVS0FS0METH1NG",
          "71AGSPAM0RVNACCEPTAB1E1TEM",
          "40NTACTW1THAPR1VATEMESSAGE"
        ],
      distinct: [desc: a1.id],
      select: [:id]
  end
end
