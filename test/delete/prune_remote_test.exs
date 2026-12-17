defmodule Bonfire.Social.PruneRemoteTest do
  @moduledoc "Pruning old remote content in bulk (scope `:remote`): the forced filters, who may ask, what is counted, previewed and deleted, and that nothing is sent to other instances."
  use Bonfire.Social.DataCase, async: false
  use Bonfire.Common.Utils
  use Oban.Testing, repo: Bonfire.Common.Repo

  @moduletag :backend
  @moduletag :federation
  @moduletag capture_log: true

  import Bonfire.Posts.Fake
  import Tesla.Mock

  alias ActivityPub.Federator.Transformer
  alias Bonfire.Federate.ActivityPub.Simulate
  alias Bonfire.Posts
  alias Bonfire.Social.BulkDelete
  alias Bonfire.Social.BulkDeleteWorker
  alias Bonfire.Social.FeedFilters
  alias Bonfire.Social.FeedLoader

  @karen "https://mocked.local/users/karen"
  @kip "https://mocked.local/users/kip"
  @zed "https://other.local/users/dave"
  @public "https://www.w3.org/ns/activitystreams#Public"

  setup do
    mock(fn
      %{method: :get, url: @karen} -> json(Simulate.actor_json(@karen))
      %{method: :get, url: @kip} -> json(Simulate.actor_json(@kip))
      %{method: :get, url: @zed} -> json(Simulate.actor_json(@zed))
      %{method: :get} -> %Tesla.Env{status: 404, body: ""}
    end)

    # a remote activity delivered to us is only dated up to a few days back, so old ones are asked to keep the date they claim
    previous = Application.get_env(:activity_pub, :published_within)
    Application.put_env(:activity_pub, :published_within, to_timeout(day: 1000))

    on_exit(fn ->
      if previous,
        do: Application.put_env(:activity_pub, :published_within, previous),
        else: Application.delete_env(:activity_pub, :published_within)
    end)

    account = fake_account!()
    admin = fake_admin!(account)
    local = fake_user!(account)

    # the preview is one page, the pages and the worker take several
    Process.put([:bonfire, :default_pagination_limit], 20)
    Process.put([:bonfire_social, BulkDelete, :page_size], 2)
    # the fixtures below are 40 to 50 days old: the tests of the default age unset this
    Process.put([:bonfire_social, BulkDelete, :remote_older_than_days], 30)

    {:ok, admin: admin, local: local}
  end

  describe "selection_filters(:remote, ...)" do
    test "forces its own filters over what is submitted", %{admin: admin} do
      assert {:ok, %FeedFilters{} = filters} =
               BulkDelete.selection_filters(:remote, admin, %{
                 activity_types: [:boost],
                 creators: ["01JXXXXXXXXXXXXXXXXXXXXXXX"],
                 objects: [:any],
                 visibility: [:public, :custom_boundaries],
                 time_limit_before: 7
               })

      assert filters.origin == [:remote]
      assert filters.visibility == [:public]
      assert filters.activity_types == [:create]
      assert filters.creators == [:remote]
      assert filters.objects == [:remote]
      # not forced: the caller's own age
      assert filters.time_limit_before == 7

      assert {:ok, %FeedFilters{creators: [:remote], objects: [:remote]}} =
               BulkDelete.selection_filters(:remote, admin, %{creators: [:any], objects: [:any]})
    end

    test "a submitted visibility, of any kind or empty, is replaced by public only", %{
      admin: admin
    } do
      for submitted <- [[:custom_boundaries], [:public, :local_instance_only], []] do
        assert {:ok, %FeedFilters{visibility: [:public]}} =
                 BulkDelete.selection_filters(:remote, admin, %{visibility: submitted})
      end
    end

    test "the keep rules take their defaults when absent", %{admin: admin} do
      for submitted <- [%{}, %{"time_limit_before" => 7}] do
        assert {:ok, %FeedFilters{} = filters} =
                 BulkDelete.selection_filters(:remote, admin, submitted)

        assert filters.exclude_interacted == [:local]
        assert filters.exclude_threads == [:local]
        assert filters.exclude_followed_by == [:local]
      end
    end

    test "a submitted keep rule is kept, and an empty one switches the rule off", %{
      admin: admin
    } do
      assert {:ok, %FeedFilters{} = filters} =
               BulkDelete.selection_filters(:remote, admin, %{
                 exclude_interacted: :remote,
                 exclude_threads: [:any],
                 exclude_followed_by: "remote"
               })

      assert filters.exclude_interacted == [:remote]
      assert filters.exclude_threads == [:any]
      assert filters.exclude_followed_by == [:remote]

      for key <- [:exclude_interacted, :exclude_threads, :exclude_followed_by] do
        assert {:ok, %FeedFilters{} = off} =
                 BulkDelete.selection_filters(:remote, admin, %{key => []})

        assert Map.fetch!(off, key) == []
        assert off.origin == [:remote]
        assert off.creators == [:remote]
      end
    end

    test "remote_defaults/0 is what an absent key gets" do
      assert %{
               exclude_interacted: [:local],
               exclude_threads: [:local],
               exclude_followed_by: [:local]
             } == BulkDelete.remote_defaults()
    end

    test "origin defaults to remote, and `remote` or `all` submitted change nothing", %{
      admin: admin
    } do
      for submitted <- [%{}, %{origin: :remote}, %{origin: [:remote]}, %{origin: :all}] do
        assert {:ok, %{origin: [:remote]}} =
                 BulkDelete.selection_filters(:remote, admin, submitted)
      end
    end

    test "a picked list of instances narrows origin, whatever else is listed with them", %{
      admin: admin
    } do
      for submitted <- [["mocked.local", "other.local"], ["mocked.local", :remote, "other.local"]] do
        assert {:ok, %{origin: origin}} =
                 BulkDelete.selection_filters(:remote, admin, %{origin: submitted})

        assert Enum.sort(Enum.map(origin, &to_string/1)) == ["mocked.local", "other.local"]
      end
    end

    test "a local entry is refused, alone or among instances", %{admin: admin} do
      for submitted <- [
            :local,
            [:local],
            "local",
            [:local, "mocked.local"],
            ["mocked.local", "local"]
          ] do
        assert {:error, _} = BulkDelete.selection_filters(:remote, admin, %{origin: submitted})
        assert {:error, _} = BulkDelete.count(:remote, admin, %{origin: submitted})
        assert {:error, _} = BulkDelete.page(:remote, admin, %{origin: submitted})
        assert {:error, _} = BulkDelete.enqueue(:remote, admin, %{origin: submitted})
      end

      assert [] = all_enqueued(worker: BulkDeleteWorker)
    end

    test "the age defaults to the prune's own setting, from config", %{admin: admin} do
      Process.put([:bonfire_social, BulkDelete, :remote_older_than_days], nil)
      assert {:ok, %{time_limit_before: 180}} = BulkDelete.selection_filters(:remote, admin, %{})

      Process.put([:bonfire_social, BulkDelete, :remote_older_than_days], 12)
      assert {:ok, %{time_limit_before: 12}} = BulkDelete.selection_filters(:remote, admin, %{})
      assert 12 == BulkDelete.remote_older_than_days()
    end

    test "with no config the default is 180 days: a 100-day-old remote post stays, a 200-day-old one is selected",
         %{admin: admin} do
      Process.put([:bonfire_social, BulkDelete, :remote_older_than_days], nil)
      young = remote_post(@kip, days: 100)
      old = remote_post(@kip, days: 200)

      assert 180 == BulkDelete.remote_older_than_days()
      ids = page_object_ids(admin, %{})
      assert old in ids
      refute young in ids
    end
  end

  describe "exclude_creators: :local" do
    test "keeps only what a remote creator made, and changes nothing when absent", %{
      admin: admin,
      local: local
    } do
      remote = remote_post(@kip, days: 40)
      local_post = old_local_post!(local, 40)

      ids = fn extra ->
        {:ok, filters} = FeedFilters.validate(Map.merge(%{time_limit: 0}, extra))

        %{edges: edges} = FeedLoader.feed_filtered(:custom, filters, current_user: admin)
        Enum.map(edges, &e(&1, :activity, :object_id, nil))
      end

      with_key = ids.(%{exclude_creators: :local})
      assert remote in with_key
      refute local_post.id in with_key

      without_key = ids.(%{})
      assert remote in without_key
      assert local_post.id in without_key
    end
  end

  describe "creators: [:remote]" do
    test "an old object with no Created row is not selected, one with a remote creator is", %{
      admin: admin
    } do
      remote = remote_post(@kip, days: 40)
      no_creator = remote_post(@kip, days: 41)

      # no real path writes an object without its `Created` row (publishing and ingesting both do), so the row of a real ingest is deleted
      {1, _} =
        Bonfire.Common.Repo.delete_all(
          from(c in Bonfire.Data.Social.Created, where: c.id == ^no_creator)
        )

      selected = selected(admin, %{})
      assert remote in selected
      refute no_creator in selected
    end
  end

  # the prune's own filters with `creators` off, so that what is left out is left out by the other forced rules (origin, `:create` only, the keep rules, `visibility: :public`) alone
  describe "origin: remote instances" do
    test "a picked instance narrows to its posts, and none picked selects every remote instance's",
         %{admin: admin} do
      from_kip = remote_post(@kip, days: 40)
      from_zed = remote_post(@zed, days: 40)

      # control: with no instance picked, both are selected
      all = selected(admin, %{})
      assert from_kip in all
      assert from_zed in all

      assert [from_kip] == selected(admin, %{}, %{origin: ["mocked.local"]})
      assert [from_zed] == selected(admin, %{}, %{origin: ["other.local"]})

      assert Enum.sort([from_kip, from_zed]) ==
               Enum.sort(selected(admin, %{}, %{origin: ["mocked.local", "other.local"]}))

      # the count and the page agree on the narrowed selection
      assert 1 == BulkDelete.count(:remote, admin, %{origin: ["mocked.local"]})
      assert [from_kip] == page_object_ids(admin, %{origin: ["mocked.local"]})
    end

    test "a local entry cannot widen the selection to local posts", %{admin: admin, local: local} do
      remote = remote_post(@kip, days: 40)
      local_post = old_local_post!(local, 60)

      assert remote in selected(admin, %{})
      refute local_post.id in selected(admin, %{})

      for submitted <- [:local, [:local], ["mocked.local", :local]] do
        assert {:error, _} = BulkDelete.count(:remote, admin, %{origin: submitted})
        assert {:error, _} = BulkDelete.page(:remote, admin, %{origin: submitted})
      end
    end

    test "the keep rules still apply to a picked instance", %{admin: admin, local: local} do
      kept = remote_post(@kip, days: 40)
      liked = remote_post(@kip, days: 41)
      assert {:ok, _} = Bonfire.Social.Likes.like(local, liked)

      ids = selected(admin, %{}, %{origin: ["mocked.local"]})
      assert kept in ids
      refute liked in ids
    end
  end

  describe "without creators" do
    test "positive control: an old remote post is selected with the same filters, with the key on or off",
         %{admin: admin} do
      remote = remote_post(@kip, days: 40)

      assert remote in selected(admin, %{})
      assert remote in selected(admin, %{creators: nil})
    end

    test "a local user's post in a remote group is not selected", %{admin: admin, local: local} do
      remote = remote_post(@kip, days: 40)
      group = remote_group()

      in_group = old_local_object!(local, 40, %{}, context_id: group.id, boundary: "public")

      assert remote in selected(admin, %{creators: nil})
      refute in_group.id in selected(admin, %{creators: nil})
      refute in_group.id in selected(admin, %{})
    end

    test "a local user's reply in a remote thread is not selected", %{admin: admin, local: local} do
      opener = remote_post(@kip, days: 50)
      reply = old_local_object!(local, 40, %{reply_to_id: opener}, boundary: "public")

      remote = remote_post(@kip, days: 40)

      assert remote in selected(admin, %{creators: nil})
      # the thread's opener is kept too, as it has a local reply
      refute opener in selected(admin, %{creators: nil})
      refute reply.id in selected(admin, %{creators: nil})
      refute reply.id in selected(admin, %{})
    end

    test "a local user's mentions-only post to a remote user is not selected", %{
      admin: admin,
      local: local
    } do
      remote = remote_post(@kip, days: 40)
      {:ok, karen} = Simulate.fake_remote_user(@karen)

      mention =
        old_local_object!(local, 40, %{}, boundary: "mentions", mentions: [karen.id])

      assert remote in selected(admin, %{creators: nil})
      refute mention.id in selected(admin, %{creators: nil})
      refute mention.id in selected(admin, %{})
    end

    test "a local user's DM to a remote user is not selected", %{admin: admin, local: local} do
      remote = remote_post(@kip, days: 40)
      {:ok, karen} = Simulate.fake_remote_user(@karen)

      id = DatesTimes.past(40, :day) |> DatesTimes.generate_ulid()

      assert {:ok, dm} =
               Bonfire.Messages.send(
                 local,
                 %{id: id, post_content: %{html_body: "a local DM"}},
                 [karen.id]
               )

      assert dm.id == id

      assert remote in selected(admin, %{creators: nil})
      refute dm.id in selected(admin, %{creators: nil})
      refute dm.id in selected(admin, %{})
    end

    test "a local user's quote of a remote post is not selected", %{admin: admin, local: local} do
      remote = remote_post(@kip, days: 40)
      {:ok, remote_object} = Bonfire.Common.Needles.get(remote, skip_boundary_check: true)
      url = Bonfire.Common.URIs.canonical_url(remote_object, preload_if_needed: true)

      quote_post =
        old_local_object!(local, 40, %{post_content: %{html_body: "quoting #{url}"}},
          boundary: "public"
        )

      assert remote in selected(admin, %{creators: nil})
      refute quote_post.id in selected(admin, %{creators: nil})
      refute quote_post.id in selected(admin, %{})
    end

    # the one way the write code puts a local object in a remote bucket: this boundary is routed to `remote_public` whoever the creator is (feeds.ex `addressed_feed_ids/3`, "public_remote"), and only Boosts.do_boost (boosts.ex:194-198) and the federation ingest (adapter_utils.ex:3263) ask for it
    test "a local user's post published with the public_remote boundary is not selected", %{
      admin: admin,
      local: local
    } do
      remote = remote_post(@kip, days: 40)
      odd = old_local_object!(local, 40, %{}, boundary: "public_remote")

      assert remote in selected(admin, %{creators: nil})

      # a lone post is not protected by `exclude_threads: :local` (its own author does not count), so each net alone keeps it: the remote creator and the remote object are independent checks
      refute odd.id in selected(admin, %{creators: nil})
      refute odd.id in selected(admin, %{objects: nil})
      refute odd.id in selected(admin, %{})

      # control: with both nets lifted it is selected, so the nets are what keep it
      assert odd.id in selected(admin, %{creators: nil, objects: nil})
    end
  end

  describe "objects: [:remote]" do
    test "an ordinary old remote post is still selected by the real prune filters", %{
      admin: admin
    } do
      remote = remote_post(@kip, days: 40)

      assert {:ok, %{objects: [:remote]}} = BulkDelete.selection_filters(:remote, admin, %{})
      assert remote in selected(admin, %{})
    end

    test "a submitted objects is replaced", %{admin: admin} do
      assert {:ok, %{objects: [:remote]}} =
               BulkDelete.selection_filters(:remote, admin, %{
                 objects: [:local, "01JXXXXXXXXXXXXXXXXXXXXXXX"]
               })
    end

    test "with objects alone, a remote post is selected and a local one is not", %{
      admin: admin,
      local: local
    } do
      remote = remote_post(@kip, days: 40)
      local_post = old_local_post!(local, 60)

      ids = fn objects -> selected(admin, Map.put(lifted_but_objects(), :objects, objects)) end

      # the other keys are lifted, so the objects key is the only thing that tells them apart; `[:any]` is the control that both are there
      assert remote in ids.([:any])
      assert local_post.id in ids.([:any])

      assert remote in ids.([:remote])
      refute local_post.id in ids.([:remote])

      assert local_post.id in ids.([:local])
      refute remote in ids.([:local])
    end

    test "ids and origins mix: each entry matches", %{admin: admin, local: local} do
      remote = remote_post(@kip, days: 40)
      local_post = old_local_post!(local, 60)
      other_local = old_local_post!(local, 61)

      lifted = lifted_but_objects()

      ids = selected(admin, Map.put(lifted, :objects, [:remote, local_post.id]))
      assert remote in ids
      assert local_post.id in ids
      refute other_local.id in ids

      # plain ids still work as before
      assert [local_post.id] == selected(admin, Map.put(lifted, :objects, [local_post.id]))
    end

    test "strings cast to origins, and ids stay ids" do
      assert {:ok, %{objects: [:remote]}} = FeedFilters.validate(%{objects: "remote"})

      assert {:ok, %{objects: [:local, :any]}} =
               FeedFilters.validate(%{objects: ["local", "any"]})

      assert {:ok, %{objects: [id]}} =
               FeedFilters.validate(%{objects: "01JXXXXXXXXXXXXXXXXXXXXXXX"})

      assert to_string(id) == "01JXXXXXXXXXXXXXXXXXXXXXXX"
    end
  end

  describe "keep rules an admin switches off" do
    test "a liked old remote post is kept by default and selected with exclude_interacted off", %{
      admin: admin,
      local: local
    } do
      plain = remote_post(@kip, days: 40)
      liked = remote_post(@kip, days: 41)
      assert {:ok, _} = Bonfire.Social.Likes.like(local, liked)

      # control: by default only the plain one
      assert plain in selected(admin, %{})
      refute liked in selected(admin, %{})

      ids = selected(admin, %{}, %{exclude_interacted: []})
      assert plain in ids
      assert liked in ids

      # the count and the page agree
      assert 2 == BulkDelete.count(:remote, admin, %{exclude_interacted: []})

      assert Enum.sort([plain, liked]) ==
               Enum.sort(page_object_ids(admin, %{exclude_interacted: []}))
    end

    test "a submitted visibility is replaced by public: a custom-boundary post is never selected",
         %{
           admin: admin
         } do
      public = remote_post(@kip, days: 40)
      {:ok, admin_actor} = ActivityPub.Actor.get_cached(pointer: admin)
      # followers-only, and addressed to the admin too, so the admin can see it
      custom = remote_post(@kip, days: 42, to: ["#{@kip}/followers", admin_actor.ap_id])

      # control: with the forced visibility lifted after the filters are built, the admin's feed does return it
      assert custom in selected(admin, %{visibility: [:public, :custom_boundaries]})

      for submitted <- [[:public, :custom_boundaries], [:custom_boundaries], []] do
        ids = selected(admin, %{}, %{visibility: submitted})
        assert public in ids
        refute custom in ids

        assert 1 == BulkDelete.count(:remote, admin, %{visibility: submitted})
        assert [public] == page_object_ids(admin, %{visibility: submitted})
      end
    end

    test "an old post by a followed author is selected with exclude_followed_by off", %{
      admin: admin,
      local: local
    } do
      plain = remote_post(@kip, days: 40)
      followed = remote_post(@karen, days: 41)
      {:ok, karen} = Simulate.fake_remote_user(@karen)
      assert {:ok, _} = Bonfire.Social.Graph.Follows.follow(local, karen)

      assert plain in selected(admin, %{})
      refute followed in selected(admin, %{})

      ids = selected(admin, %{}, %{exclude_followed_by: []})
      assert plain in ids
      assert followed in ids
    end

    test "a post in a thread with a local post is selected with exclude_threads off", %{
      admin: admin,
      local: local
    } do
      opener = remote_post(@kip, days: 40)

      # the local reply is to a remote reply, so the opener itself is not interacted with, only its thread has a local post
      remote_reply = remote_post(@kip, days: 40, in_reply_to: opener)
      _local_reply = local_reply(local, remote_reply)
      plain = remote_post(@kip, days: 41)

      # control: by default the opener of a thread with a local post is kept
      assert plain in selected(admin, %{})
      refute opener in selected(admin, %{})

      ids = selected(admin, %{}, %{exclude_threads: []})
      assert plain in ids
      assert opener in ids
    end

    test "switching every rule off still never selects a local post, and creators and objects cannot be overridden",
         %{admin: admin, local: local} do
      remote = remote_post(@kip, days: 40)
      local_post = old_local_post!(local, 60)

      off = %{
        exclude_interacted: [],
        exclude_threads: [],
        exclude_followed_by: [],
        creators: [:any],
        objects: [:any]
      }

      ids = selected(admin, %{}, off)
      assert remote in ids
      refute local_post.id in ids
    end
  end

  describe "count" do
    test "counts only old remote posts, leaving out what locals care about", ctx do
      %{admin: admin, local: local} = ctx

      old = [
        remote_post(@kip, days: 40),
        remote_post(@kip, days: 50),
        remote_post(@kip, days: 45)
      ]

      # not counted
      _recent = remote_post(@kip, days: 2)
      local_post = old_local_post!(local, 60)
      _boost_of_local = remote_boost(@kip, local_post, days: 40)
      liked = remote_post(@kip, days: 40)
      assert {:ok, _} = Bonfire.Social.Likes.like(local, liked)
      followed = remote_post(@karen, days: 40)
      {:ok, karen} = Simulate.fake_remote_user(@karen)
      assert {:ok, _} = Bonfire.Social.Graph.Follows.follow(local, karen)
      _reply_in_local_thread = remote_post(@kip, days: 40, in_reply_to: local_post)

      assert 3 == BulkDelete.count(:remote, admin, %{time_limit_before: 30})
      assert Enum.sort(old) == Enum.sort(page_object_ids(admin, %{time_limit_before: 30}))

      refute liked in page_object_ids(admin, %{time_limit_before: 30})
      refute followed in page_object_ids(admin, %{time_limit_before: 30})
    end

    test "the age defaults to the retention days when not given", %{admin: admin} do
      old = remote_post(@kip, days: 40)
      _recent = remote_post(@kip, days: 5)

      assert 1 == BulkDelete.count(:remote, admin, %{})
      assert [old] == page_object_ids(admin, %{})
    end
  end

  describe "permission" do
    test "a user who may not delete on the instance is refused, and nothing is queued", %{
      local: local
    } do
      remote_post(@kip, days: 40)

      assert {:error, _} = BulkDelete.selection_filters(:remote, local, %{})
      assert {:error, _} = BulkDelete.count(:remote, local, %{})
      assert {:error, _} = BulkDelete.enqueue(:remote, local, %{})
      assert [] = all_enqueued(worker: BulkDeleteWorker)
    end

    test "an admin can enqueue", %{admin: admin} do
      remote_post(@kip, days: 40)

      assert {:ok, _job} = BulkDelete.enqueue(:remote, admin, %{})
      assert [_] = all_enqueued(worker: BulkDeleteWorker)
    end
  end

  describe "preview, count and deletion agree" do
    test "the preview feed, every page, the count and what the worker deletes are the same",
         ctx do
      %{admin: admin, local: local} = ctx

      old = for n <- 1..5, do: remote_post(@kip, days: 40 + n)
      kept = remote_post(@kip, days: 40)
      assert {:ok, _} = Bonfire.Social.Likes.like(local, kept)
      _recent = remote_post(@kip, days: 1)

      filters = %{time_limit_before: 30}

      {:ok, selection} = BulkDelete.selection_filters(:remote, admin, filters)
      %{edges: preview} = FeedLoader.feed_filtered(:custom, selection, current_user: admin)
      preview_ids = Enum.map(preview, &e(&1, :activity, :object_id, nil))

      paged_ids = page_object_ids(admin, filters)
      count = BulkDelete.count(:remote, admin, filters)

      assert Enum.sort(old) == Enum.sort(preview_ids)
      assert Enum.sort(old) == Enum.sort(paged_ids)
      assert count == length(old)

      assert {:ok, %{args: args}} = BulkDelete.enqueue(:remote, admin, filters)
      assert :ok = perform_job(BulkDeleteWorker, args)

      gone = Enum.filter(old ++ [kept], &gone?/1)
      assert Enum.sort(gone) == Enum.sort(paged_ids)
    end
  end

  describe "worker" do
    test "prunes the counted posts and keeps the others, sending nothing", ctx do
      %{admin: admin, local: local} = ctx

      old = for n <- 1..3, do: remote_post(@kip, days: 40 + n)
      recent = remote_post(@kip, days: 2)
      liked = remote_post(@kip, days: 40)
      assert {:ok, _} = Bonfire.Social.Likes.like(local, liked)
      followed = remote_post(@karen, days: 40)
      {:ok, karen} = Simulate.fake_remote_user(@karen)
      assert {:ok, _} = Bonfire.Social.Graph.Follows.follow(local, karen)
      local_post = old_local_post!(local, 60)

      # a local reply in a thread whose remote opener is old: the thread is kept as a whole
      opener = remote_post(@kip, days: 40)
      local_reply = local_reply(local, opener)
      remote_reply = remote_post(@kip, days: 40, in_reply_to: opener)

      # control: deleting a local post of mine, with a remote follower, through the own scope with federation on does queue a delivery job
      {:ok, kip_actor} = ActivityPub.Actor.get_cached_or_fetch(ap_id: @kip)
      {:ok, follower} = Bonfire.Federate.ActivityPub.AdapterUtils.return_pointable(kip_actor)
      someone = fake_user!()
      {:ok, _} = Bonfire.Social.Graph.Follows.follow(follower, someone, skip_boundary_check: true)
      mine = fake_post!(someone, "public", %{post_content: %{html_body: "to delete"}})

      control_before = all_enqueued(queue: :federator_outgoing) |> Enum.map(& &1.id)
      assert {:ok, %{args: own_args}} = BulkDelete.enqueue(:own, someone, %{}, federate: true)
      assert :ok = perform_job(BulkDeleteWorker, own_args)
      assert gone?(mine.id)

      assert [_ | _] =
               (all_enqueued(queue: :federator_outgoing) |> Enum.map(& &1.id)) -- control_before,
             "control: a federating delete queues a delivery job"

      jobs_before = all_enqueued(queue: :federator_outgoing) |> Enum.map(& &1.id)

      # asked to federate, which a prune never does
      assert {:ok, %{args: args}} = BulkDelete.enqueue(:remote, admin, %{}, federate: true)
      assert :ok = perform_job(BulkDeleteWorker, args)

      assert Enum.all?(old, &gone?/1)

      for kept <- [recent, liked, followed, opener, remote_reply, local_post.id, local_reply.id] do
        refute gone?(kept), "#{kept} should be kept"
      end

      jobs_after = all_enqueued(queue: :federator_outgoing) |> Enum.map(& &1.id)
      assert jobs_after -- jobs_before == []
    end

    test "a keep rule switched off is stored in the job, and the worker deletes what it no longer keeps",
         %{admin: admin, local: local} do
      plain = remote_post(@kip, days: 40)
      liked = remote_post(@kip, days: 41)
      assert {:ok, _} = Bonfire.Social.Likes.like(local, liked)

      assert {:ok, _} = BulkDelete.enqueue(:remote, admin, %{exclude_interacted: []})

      # as stored in the database
      assert [%{args: args}] = all_enqueued(worker: BulkDeleteWorker)
      assert args["filters"]["exclude_interacted"] == []

      assert :ok = perform_job(BulkDeleteWorker, args)
      assert gone?(plain)
      assert gone?(liked)
    end
  end

  # the object ids of every page of what would be deleted, following the cursor
  defp page_object_ids(admin, filters, acc \\ [], cursor \\ nil) do
    opts = if cursor, do: [after: cursor], else: []

    assert {:ok, %{edges: edges, page_info: page_info}} =
             BulkDelete.page(:remote, admin, filters, opts)

    acc = acc ++ Enum.map(edges, &e(&1, :activity, :object_id, nil))

    case e(page_info, :end_cursor, nil) do
      nil -> acc
      next -> page_object_ids(admin, filters, acc, next)
    end
  end

  defp gone?(id),
    do: match?({:error, _}, Bonfire.Common.Needles.get(id, skip_boundary_check: true))

  defp old_local_post!(user, days) do
    fake_post!(user, "public", %{
      post_content: %{html_body: "a local post"},
      id: DatesTimes.past(days, :day) |> DatesTimes.generate_ulid()
    })
  end

  # the object ids the prune selects, through the paths of `BulkDelete.page/4` and `BulkDelete.count/3` (which must agree), from the real `:remote` filters with `overrides` applied after
  defp selected(admin, overrides, submitted \\ %{}) do
    {:ok, filters} = BulkDelete.selection_filters(:remote, admin, submitted)
    filters = Map.merge(filters, overrides)

    %{edges: edges} =
      FeedLoader.feed_filtered(
        :custom,
        %{filters | sort_by: :date_created, sort_order: :asc},
        current_user: admin,
        preload: [:with_object, :with_verb],
        paginate: [
          limit: 100,
          cursor_fields: [id: :asc],
          fetch_cursor_value_fun: &Bonfire.Social.Activities.fetch_cursor_value_fun/2
        ]
      )

    ids = Enum.map(edges, &e(&1, :activity, :object_id, nil))

    {counted_filters, opts} =
      FeedLoader.prepare_filters_and_opts(filters, [], current_user: admin)

    assert FeedLoader.count(counted_filters, opts) == length(ids)
    ids
  end

  # the prune's forced filters with every one lifted but `objects` and the `:create` verb, so `objects` alone tells local and remote apart
  defp lifted_but_objects do
    %{
      origin: nil,
      creators: nil,
      exclude_interacted: nil,
      exclude_threads: nil,
      exclude_followed_by: nil,
      visibility: nil
    }
  end

  # a local object made through the real API, `days` old (its id carries the date), asserted to have kept that id
  defp old_local_object!(user, days, attrs, opts) do
    id = DatesTimes.past(days, :day) |> DatesTimes.generate_ulid()

    post_attrs = Map.merge(%{id: id, post_content: %{html_body: "a local object"}}, attrs)

    assert {:ok, object} =
             Posts.publish([post_id: id, current_user: user, post_attrs: post_attrs] ++ opts)

    assert object.id == id
    object
  end

  # a group hosted on another instance, known here as a remote actor
  defp remote_group do
    group_id = "https://mocked.local/groups/cooks"

    group_json =
      Simulate.actor_json(group_id, "cooks", %{"type" => "Group", "openness" => "open"})

    mock(fn
      %{method: :get, url: ^group_id} -> json(group_json)
      %{method: :get, url: @karen} -> json(Simulate.actor_json(@karen))
      %{method: :get, url: @kip} -> json(Simulate.actor_json(@kip))
      %{method: :get} -> %Tesla.Env{status: 404, body: ""}
    end)

    {:ok, group} = Bonfire.Federate.ActivityPub.Adapter.maybe_create_remote_actor(group_json)
    {:ok, group} = Bonfire.Classify.Categories.get(id(group), skip_boundary_check: true)
    group
  end

  defp local_reply(user, reply_to_id) do
    assert {:ok, reply} =
             Posts.publish(
               current_user: user,
               post_attrs: %{
                 reply_to_id: reply_to_id,
                 post_content: %{html_body: "a local reply"}
               },
               boundary: "public"
             )

    reply
  end

  defp published(days),
    do: DateTime.utc_now() |> DateTime.add(-days, :day) |> DateTime.to_iso8601()

  # ingests a remote Note by `author` (public unless `to:` says otherwise), `days` old, optionally a reply to a post we hold, returning its id
  defp remote_post(author, opts) do
    post_id = "#{author}/statuses/prune-#{System.unique_integer([:positive])}"
    published = published(opts[:days])
    to = opts[:to] || [@public]

    object =
      %{
        "id" => post_id,
        "type" => "Note",
        "attributedTo" => author,
        "content" => "a remote post",
        "published" => published,
        "to" => to
      }
      |> maybe_in_reply_to(opts[:in_reply_to])

    ingest!(%{
      "type" => "Create",
      "id" => post_id <> "/activity",
      "actor" => author,
      "published" => published,
      "to" => to,
      "object" => object
    })
  end

  # a remote user's boost of a post of ours
  defp remote_boost(author, %{id: object_id}, opts) do
    {:ok, object} = ActivityPub.Object.get_cached(pointer: object_id)

    ingest!(%{
      "type" => "Announce",
      "id" => "#{author}/statuses/prune-boost-#{System.unique_integer([:positive])}/activity",
      "actor" => author,
      "published" => published(opts[:days]),
      "to" => [@public],
      "object" => object.data["id"]
    })
  end

  defp maybe_in_reply_to(object, nil), do: object

  defp maybe_in_reply_to(object, %{id: parent_id}), do: maybe_in_reply_to(object, parent_id)

  defp maybe_in_reply_to(object, parent_id) do
    {:ok, parent} = ActivityPub.Object.get_cached(pointer: parent_id)
    Map.put(object, "inReplyTo", parent.data["id"])
  end

  defp ingest!(activity) do
    assert {:ok, %{pointer: %{id: pointer_id}}} = Transformer.handle_incoming(activity)
    pointer_id
  end
end
