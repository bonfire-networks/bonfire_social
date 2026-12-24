defmodule Bonfire.Social.BulkDeleteTest do
  @moduledoc "Selecting and deleting a user's own activities in bulk: the filters, the count, the pages and the per-activity delete."
  use Bonfire.Social.DataCase, async: true
  use Bonfire.Common.Utils
  use Oban.Testing, repo: Bonfire.Common.Repo

  @moduletag :backend
  @moduletag capture_log: true

  @events? Bonfire.Common.Extend.extension_enabled?(:bonfire_gatherings)
  @no_events "needs events, from `bonfire_gatherings`"

  import Bonfire.Posts.Fake

  alias Bonfire.Gatherings.Events
  alias Bonfire.Federate.ActivityPub.Simulate
  alias Bonfire.Me.Fake
  alias Bonfire.Posts
  alias Bonfire.Common.PubSub
  alias Bonfire.Social.BulkDelete
  alias Bonfire.Social.BulkDeleteWorker
  alias Bonfire.Social.FeedLoader

  setup do
    me = Fake.fake_user!()
    other = Fake.fake_user!()
    {:ok, me: me, other: other}
  end

  defp create_event!(user, name \\ "Garden party") do
    assert {:ok, event} =
             Events.create(
               current_user: user,
               event_attrs: %{
                 post_content: %{name: name, summary: "Bring snacks"},
                 time_span: %{
                   has_beginning: ~U[2030-06-01 18:00:00.000000Z],
                   has_end: ~U[2030-06-01 23:00:00.000000Z]
                 }
               },
               boundary: "public"
             )

    event
  end

  defp create_post!(user, body \\ "a post") do
    fake_post!(user, "public", %{post_content: %{html_body: body}})
  end

  defp reply!(user, parent, body \\ "a reply") do
    assert {:ok, reply} =
             Posts.publish(
               current_user: user,
               post_attrs: %{reply_to_id: parent.id, post_content: %{html_body: body}},
               boundary: "public"
             )

    reply
  end

  # every page, following the cursor
  defp all_pages(me, filters, limit \\ 2) do
    Stream.unfold(:start, fn
      nil ->
        nil

      cursor ->
        opts = [limit: limit] ++ if(cursor == :start, do: [], else: [after: cursor])

        assert {:ok, %{edges: edges, page_info: page_info}} =
                 BulkDelete.page(:own, me, filters, opts)

        {edges, e(page_info, :end_cursor, nil)}
    end)
    |> Enum.to_list()
    |> List.flatten()
  end

  defp activity_id(row), do: e(row, :activity, :id, nil)

  describe "count" do
    if !@events?, do: @tag(skip: @no_events)

    test "counts only my events when asked for events", %{me: me, other: other} do
      create_event!(me)
      create_event!(me, "Second party")
      create_event!(other)
      create_post!(me)
      create_post!(me, "another post")
      create_post!(other)

      assert 2 == BulkDelete.count(:own, me, %{object_types: [:Event]})
    end

    test "a submitted subject other than me is ignored", %{me: me, other: other} do
      create_post!(me)
      create_post!(other)
      create_post!(other, "more from them")

      assert 1 == BulkDelete.count(:own, me, %{subjects: [other.id]})

      assert {:ok, filters} = BulkDelete.selection_filters(:own, me, %{subjects: [other.id]})
      assert filters.subjects == [me.id]

      assert [row] = all_pages(me, %{subjects: [other.id]})
      assert e(row, :activity, :subject_id, nil) == me.id
    end

    test "asking for only a verb that is not allowed is an error", %{me: me} do
      assert {:error, _} = BulkDelete.selection_filters(:own, me, %{activity_types: [:like]})
      assert {:error, _} = BulkDelete.count(:own, me, %{activity_types: [:like]})
    end

    test "other scopes are not supported", %{me: me} do
      assert {:error, _} = BulkDelete.selection_filters(:remote, me, %{})
    end
  end

  describe "preview and pages" do
    if !@events?, do: @tag(skip: @no_events)

    test "the preview feed, the pages and the count select the same activities", %{
      me: me,
      other: other
    } do
      for n <- 1..3, do: create_event!(me, "Party #{n}")
      create_post!(me)
      create_post!(other)
      create_event!(other)

      filters = %{object_types: [:Event]}
      assert {:ok, selection} = BulkDelete.selection_filters(:own, me, filters)

      preview_ids = preview_ids(me, selection)
      page_ids = all_pages(me, filters) |> Enum.map(&activity_id/1)

      assert length(page_ids) == 3
      assert Enum.sort(preview_ids) == Enum.sort(page_ids)
      assert MapSet.size(MapSet.new(preview_ids)) == BulkDelete.count(:own, me, filters)
    end

    defp preview_ids(me, selection) do
      Stream.unfold(:start, fn
        nil ->
          nil

        cursor ->
          paginate = if cursor == :start, do: [limit: 2], else: [limit: 2, after: cursor]

          page =
            FeedLoader.feed_filtered(:custom, selection, current_user: me, paginate: paginate)

          {Enum.map(e(page, :edges, []), &activity_id/1), e(page, :page_info, :end_cursor, nil)}
      end)
      |> Enum.to_list()
      |> List.flatten()
    end

    if !@events?, do: @tag(skip: @no_events)

    test "every page carries the object of each activity", %{me: me} do
      objects = [
        create_post!(me),
        create_event!(me),
        create_post!(me, "third"),
        create_post!(me, "fourth"),
        create_post!(me, "fifth")
      ]

      rows = all_pages(me, %{}, 2)
      assert length(rows) == 5

      assert Enum.sort(Enum.map(rows, &e(&1, :activity, :object, :id, nil))) ==
               Enum.sort(Enum.map(objects, & &1.id))
    end

    test "several replies of mine to one post are all selected", %{me: me, other: other} do
      parent = create_post!(other)
      reply!(me, parent, "first reply")
      reply!(me, parent, "second reply")
      reply!(me, parent, "third reply")

      assert 3 == BulkDelete.count(:own, me, %{})
      assert 3 == length(all_pages(me, %{}))
    end
  end

  describe "delete_activity" do
    if !@events?, do: @tag(skip: @no_events)

    test "removes my post, my reply and my event", %{me: me, other: other} do
      post = create_post!(me)
      someone_elses = create_post!(other)
      reply = reply!(me, someone_elses)
      event = create_event!(me)

      activities = all_pages(me, %{})
      assert length(activities) == 3

      for activity <- activities do
        assert {:ok, _} = BulkDelete.delete_activity(activity, me, skip_federation: true)
      end

      assert {:error, _} = Posts.read(post.id, skip_boundary_check: true)
      assert {:error, _} = Posts.read(reply.id, skip_boundary_check: true)
      assert {:error, _} = Events.read(event.id, skip_boundary_check: true)
      assert {:ok, _} = Posts.read(someone_elses.id, skip_boundary_check: true)
    end

    test "someone else's reply to my post survives when my post is deleted", %{
      me: me,
      other: other
    } do
      post = create_post!(me)
      their_reply = reply!(other, post, "their reply")

      assert [activity] = all_pages(me, %{})
      assert {:ok, _} = BulkDelete.delete_activity(activity, me, skip_federation: true)

      assert {:error, _} = Posts.read(post.id, skip_boundary_check: true)
      assert {:ok, _} = Posts.read(their_reply.id, skip_boundary_check: true)
    end

    test "refuses another user's activity", %{me: me, other: other} do
      post = create_post!(other)

      assert [activity] = all_pages(other, %{})
      assert {:error, _} = BulkDelete.delete_activity(activity, me, skip_federation: true)
      assert {:ok, _} = Posts.read(post.id, skip_boundary_check: true)
    end

    test "refuses without a current user", %{me: me} do
      create_post!(me)

      assert [activity] = all_pages(me, %{})
      assert {:error, _} = BulkDelete.delete_activity(activity, nil, [])
    end
  end

  describe "worker" do
    # runs the job as Oban would, from the args `enqueue/4` stored
    defp run_worker(me, filters, opts \\ []) do
      assert {:ok, %{args: args}} = BulkDelete.enqueue(:own, me, filters, opts)
      perform_job(BulkDeleteWorker, args)
    end

    defp gone?(%{__struct__: Bonfire.Data.Social.Post} = post),
      do: match?({:error, _}, Posts.read(post.id, skip_boundary_check: true))

    defp gone?(event), do: match?({:error, _}, Events.read(event.id, skip_boundary_check: true))

    setup do
      # pages of 2, so that the 3 events and 5 posts take several pages
      Process.put([:bonfire_social, Bonfire.Social.BulkDelete, :page_size], 2)
      :ok
    end

    if !@events?, do: @tag(skip: @no_events)

    test "deletes my events over several pages, and leaves my posts and other people's events", %{
      me: me,
      other: other
    } do
      posts = for n <- 1..5, do: create_post!(me, "post #{n}")
      events = for n <- 1..3, do: create_event!(me, "Party #{n}")
      their_event = create_event!(other)

      assert :ok = run_worker(me, %{object_types: [:Event]})

      assert Enum.all?(events, &gone?/1)
      refute Enum.any?(posts, &gone?/1)
      refute gone?(their_event)
    end

    if !@events?, do: @tag(skip: @no_events)

    test "tells me how many it deleted and how many failed", %{me: me} do
      PubSub.subscribe(me.id, current_user: me)
      create_event!(me)
      create_event!(me, "Second party")

      assert :ok = run_worker(me, %{object_types: [:Event]})

      assert_receive {Bonfire.UI.Common.Notifications, %{message: message}}
      assert message =~ "2"
    end

    test "asking for a verb that is not allowed queues nothing", %{me: me} do
      create_post!(me)

      for types <- [[:like], [:follow]] do
        assert {:error, _} = BulkDelete.enqueue(:own, me, %{activity_types: types})
      end

      assert [] = all_enqueued(worker: BulkDeleteWorker)
    end

    @remote "https://mocked.local/users/dave"

    # a remote person following me, so that what I send has an inbox to go to
    defp remote_follower!(me) do
      Tesla.Mock.mock(fn
        %{method: :get, url: @remote} -> Tesla.Mock.json(Simulate.actor_json(@remote, "dave"))
        env -> flunk_http(env)
      end)

      {:ok, actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @remote)
      {:ok, follower} = Bonfire.Federate.ActivityPub.AdapterUtils.return_pointable(actor)
      {:ok, _} = Bonfire.Social.Graph.Follows.follow(follower, me, skip_boundary_check: true)
      follower
    end

    # any other call gets reported to the test, and answered, so that it can be refused afterwards
    defp flunk_http(env) do
      send(self(), {:http_call, env})
      %Tesla.Env{status: 200, body: ""}
    end

    # the method and url of each call the mock got since the last time
    defp http_calls(acc \\ []) do
      receive do
        {:http_call, env} -> http_calls([{env.method, env.url} | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end

    # the per-inbox deliveries the publish jobs queue once run
    defp inbox_deliveries do
      Oban.drain_queue(queue: :federator_outgoing, with_recursion: false)

      all_enqueued(queue: :federator_outgoing)
      |> Enum.filter(&(&1.args["op"] == "publish_one"))
    end

    if !@events?, do: @tag(skip: @no_events)

    test "with federation on, each deletion queues a delivery for me", %{me: me} do
      remote_follower!(me)
      create_event!(me)
      create_event!(me, "Second party")
      # whatever the setup fetched is not the job's
      http_calls()

      assert :ok = run_worker(me, %{object_types: [:Event]}, federate: true)

      assert [] == http_calls(), "the bulk job sends nothing itself"

      # the publish jobs the creations and the deletions queued, run now, queue one delivery per inbox
      jobs = inbox_deliveries()

      assert length(jobs) >= 4,
             "control: the follower is delivered the creations and the deletions"

      assert [_, _ | _] =
               deletes = Enum.filter(jobs, &String.contains?(inspect(&1.args), "Delete"))

      assert Enum.all?(deletes, &(&1.args["user_id"] == me.id))
    end

    if !@events?, do: @tag(skip: @no_events)

    test "with federation off, no delivery is queued", %{me: me} do
      # the same setup as with federation on, where the deletions are delivered
      remote_follower!(me)
      create_event!(me)
      create_event!(me, "Second party")
      http_calls()

      assert :ok = run_worker(me, %{object_types: [:Event]}, federate: false)

      assert [] == http_calls()

      jobs = inbox_deliveries()
      assert length(jobs) >= 2, "control: the creations are delivered to the follower"
      refute Enum.any?(jobs, &String.contains?(inspect(&1.args), "Delete"))
    end

    test "a time limit keeps the items it does not reach", %{me: me} do
      recent = create_post!(me, "recent")

      old =
        for days <- [10, 20, 30] do
          fake_post!(me, "public", %{
            post_content: %{html_body: "old #{days}"},
            id: DatesTimes.past(days, :day) |> DatesTimes.generate_ulid()
          })
        end

      assert :ok = run_worker(me, %{time_limit: 3})

      assert gone?(recent)
      refute Enum.any?(old, &gone?/1)
    end
  end

  describe "time_limit_before" do
    defp recent_and_old_posts!(me) do
      recent = create_post!(me, "recent")

      old =
        Map.new([10, 20, 30], fn days ->
          {days,
           fake_post!(me, "public", %{
             post_content: %{html_body: "old #{days}"},
             id: DatesTimes.past(days, :day) |> DatesTimes.generate_ulid()
           })}
        end)

      {recent, old}
    end

    defp selected_object_ids(me, filters),
      do: all_pages(me, filters) |> Enum.map(&e(&1, :activity, :object_id, nil)) |> Enum.sort()

    test "selects only the items from before N days ago", %{me: me} do
      {recent, old} = recent_and_old_posts!(me)

      # with no cutoff all four are selected, so the cutoff is what leaves the recent one out
      assert recent.id in selected_object_ids(me, %{})

      assert Enum.sort(Enum.map(Map.values(old), & &1.id)) ==
               selected_object_ids(me, %{time_limit_before: 5})

      assert 3 == BulkDelete.count(:own, me, %{time_limit_before: 5})
    end

    test "with time_limit, selects the window between the two", %{me: me} do
      {_recent, old} = recent_and_old_posts!(me)

      assert Enum.sort([old[10].id, old[20].id]) ==
               selected_object_ids(me, %{time_limit: 25, time_limit_before: 5})
    end

    test "a negative number of days is refused", %{me: me} do
      assert {:error, _} = BulkDelete.selection_filters(:own, me, %{time_limit_before: -1})
    end

    test "the worker deletes the old items and keeps the recent one", %{me: me} do
      {recent, old} = recent_and_old_posts!(me)

      assert :ok = run_worker(me, %{time_limit_before: 5})

      refute gone?(recent)
      assert Enum.all?(Map.values(old), &gone?/1)
    end

    # a feed only goes back its default number of days when no time limit is asked for, but the selection is of everything
    test "an item older than a feed's default window is selected, previewed and deleted", %{
      me: me
    } do
      ancient =
        fake_post!(me, "public", %{
          post_content: %{html_body: "ancient"},
          id: DatesTimes.past(400, :day) |> DatesTimes.generate_ulid()
        })

      assert ancient.id in selected_object_ids(me, %{})
      assert 1 == BulkDelete.count(:own, me, %{})

      assert {:ok, selection} = BulkDelete.selection_filters(:own, me, %{})

      assert %{edges: edges} = FeedLoader.feed_filtered(:custom, selection, current_user: me)

      assert ancient.id in Enum.map(edges, &e(&1, :activity, :object_id, nil)),
             "control: the preview (the feed on these filters) lists it"

      assert :ok = run_worker(me, %{})
      assert gone?(ancient)
    end
  end

  describe "visibility, exclude_interacted and exclude_threads (own scope)" do
    defp visibility_posts!(me) do
      %{
        public: create_post!(me, "public one"),
        local: fake_post!(me, "local", %{post_content: %{html_body: "local one"}}),
        custom: fake_post!(me, "mentions", %{post_content: %{html_body: "custom one"}})
      }
    end

    test "the selection keeps the keys", %{me: me} do
      assert {:ok, selection} =
               BulkDelete.selection_filters(:own, me, %{
                 visibility: [:public],
                 exclude_interacted: [:local],
                 exclude_threads: [:remote]
               })

      assert selection.visibility == [:public]
      assert selection.exclude_interacted == [:local]
      assert selection.exclude_threads == [:remote]
    end

    test "visibility narrows the selection and the count, and the worker deletes only those", %{
      me: me
    } do
      posts = visibility_posts!(me)

      assert [posts.public.id] == selected_object_ids(me, %{visibility: [:public]})
      assert 1 == BulkDelete.count(:own, me, %{visibility: [:public]})

      assert [posts.custom.id] == selected_object_ids(me, %{visibility: [:custom_boundaries]})

      assert :ok = run_worker(me, %{visibility: [:public]})

      assert gone?(posts.public)
      refute gone?(posts.local)
      refute gone?(posts.custom)
    end

    test "exclude_interacted keeps what a local user liked", %{me: me, other: other} do
      liked = create_post!(me, "liked")
      plain = create_post!(me, "plain")
      assert {:ok, _} = Bonfire.Social.Likes.like(other, liked)

      assert Enum.sort([liked.id, plain.id]) == selected_object_ids(me, %{}),
             "control: with no keep rule both are selected"

      assert [plain.id] == selected_object_ids(me, %{exclude_interacted: [:local]})
      assert 1 == BulkDelete.count(:own, me, %{exclude_interacted: [:local]})

      assert :ok = run_worker(me, %{exclude_interacted: [:local]})
      assert gone?(plain)
      refute gone?(liked)
    end

    # my own posts in a thread do not count, so only a post another local user replied to is kept for local; a thread with a remote participant is covered by the remote prune's tests
    test "exclude_threads keeps a post another local user replied to, and selects one in a thread of only my posts",
         %{
           me: me,
           other: other
         } do
      threaded = create_post!(me, "threaded")
      plain = create_post!(me, "plain")
      reply!(other, threaded)

      assert Enum.sort([plain.id, threaded.id]) == selected_object_ids(me, %{})

      assert [plain.id] == selected_object_ids(me, %{exclude_threads: [:local]})
      assert 1 == BulkDelete.count(:own, me, %{exclude_threads: [:local]})

      assert Enum.sort([plain.id, threaded.id]) ==
               selected_object_ids(me, %{exclude_threads: [:remote]})

      assert :ok = run_worker(me, %{exclude_threads: [:local]})
      assert gone?(plain)
      refute gone?(threaded)

      assert :ok = run_worker(me, %{exclude_threads: [:remote]})
      assert gone?(threaded)
    end
  end
end
