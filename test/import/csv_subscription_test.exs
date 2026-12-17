defmodule Bonfire.Social.Import.CSVSubscriptionTest do
  @moduledoc "A CSV list kept in sync from its link: each sync imports what was added to the list. An admin's blocklist link is kept for the whole instance, listed for every admin, and syncs only while its admin may still block for the instance. A person's list syncs for them alone."
  use Bonfire.Social.DataCase, async: false

  alias Bonfire.Common.Import
  alias Bonfire.Social.Import.Subscriptions
  alias Bonfire.Federate.ActivityPub.Instances

  @moduletag :backend

  @link "https://lists.example.local/blocklist.csv"
  @header "#domain,#severity,#reject_media,#reject_reports,#public_comment,#obfuscate\n"

  # serves `body` at the link, and nothing from the listed instances
  defp serve(body) do
    Tesla.Mock.mock(fn
      %{url: @link} ->
        %Tesla.Env{status: 200, headers: [{"content-type", "text/csv"}], body: body}

      _ ->
        %Tesla.Env{status: 404, body: ""}
    end)
  end

  defp queued_import_jobs,
    do:
      Oban.Testing.all_enqueued(repo: Bonfire.Common.Repo, prefix: false, worker: Import)
      |> Enum.reject(&(&1.args["op"] in ["archive_cleanup", "import_materialize"]))

  defp blocked?(domain, type),
    do: Instances.instance_blocked?("https://#{domain}", type, :instance_wide)

  defp keep_for_instance!(admin) do
    {:ok, subscription} =
      Subscriptions.subscribe(admin, %{
        link: @link,
        source: :blocks,
        keys: [:blocks, :silences],
        scope: :instance_wide
      })

    subscription
  end

  defp next_due(subscription),
    do: Subscriptions.get(subscription.id).time_span.has_beginning

  test "an admin's blocklist link kept from an import is the instance's: listed for every admin, not in the admin's own list" do
    admin = fake_admin!()
    serve(@header <> "suspended.example.local,suspend,false,false,,false\n")
    {:ok, staged} = Import.stage_archive(:blocks, {:url, @link})
    on_exit(fn -> File.rm_rf(staged.dir) end)

    assert {:ok, _} =
             Import.import_staged(admin, staged,
               only: [:blocks],
               keep_importing: true,
               scope: :instance_wide
             )

    assert [%{} = kept] = Subscriptions.list_instance_wide()
    assert Subscriptions.data(kept)["scope"] == "instance_wide"
    assert Subscriptions.list(admin) == []
  end

  test "a link kept from an import is checked as often as was picked" do
    me = fake_user!()
    serve(@header <> "suspended.example.local,suspend,false,false,,false\n")
    {:ok, staged} = Import.stage_archive(:blocks, {:url, @link})
    on_exit(fn -> File.rm_rf(staged.dir) end)

    assert {:ok, _} =
             Import.import_staged(me, staged,
               only: [:blocks],
               keep_importing: true,
               interval: "60"
             )

    assert [kept] = Subscriptions.list(me)
    assert Subscriptions.data(kept)["interval"] == 60
    # how often isn't one of the options a sync passes on
    refute Map.has_key?(Subscriptions.data(kept)["options"], "interval")
  end

  test "an admin keeping the same link another admin keeps for the instance updates the one subscription" do
    keep_for_instance!(fake_admin!())
    keep_for_instance!(fake_admin!())

    assert [_] = Subscriptions.list_instance_wide()
  end

  test "a sync of an instance-wide blocklist blocks a domain added to the list, for the whole instance" do
    subscription = keep_for_instance!(fake_admin!())
    serve(@header <> "added.example.local,suspend,false,false,,false\n")

    assert {:ok, %{}} = Subscriptions.sync(subscription)

    assert [%{args: %{"op" => "blocks_import", "user_id" => "instance_wide"}}] =
             queued_import_jobs()

    Oban.drain_queue(queue: :import)
    assert blocked?("added.example.local", :ghost)
  end

  test "once its admin may no longer block for the instance, a sync imports nothing and is next due after its interval" do
    admin = fake_admin!()
    # the instance keeps an admin, so this one's rights can be revoked
    _other_admin = fake_admin!()
    subscription = keep_for_instance!(admin)
    before = next_due(subscription)
    {:ok, _} = Bonfire.Me.Users.revoke_admin(admin, skip_boundary_check: true)
    serve(@header <> "added.example.local,suspend,false,false,,false\n")

    assert {:error, :not_permitted} = Subscriptions.sync(subscription)

    assert queued_import_jobs() == []
    assert DateTime.compare(next_due(subscription), before) != :lt
    assert Subscriptions.data(Subscriptions.get(subscription.id))["last_fetched"]
  end

  test "a sync leaves out the domains the instance already blocks as the list says" do
    subscription = keep_for_instance!(fake_admin!())
    serve(@header <> "old.example.local,suspend,false,false,,false\n")
    {:ok, _} = Subscriptions.sync(subscription)
    Oban.drain_queue(queue: :import)
    assert blocked?("old.example.local", :ghost), "control: blocked by the first sync"

    serve(
      @header <>
        "old.example.local,suspend,false,false,,false\nnew.example.local,suspend,false,false,,false\n"
    )

    {:ok, _} = Subscriptions.sync(Subscriptions.get(subscription.id))

    assert [%{args: %{"identifier" => "new.example.local"}}] = queued_import_jobs()
  end

  test "a sync of a person's follows list follows a newly listed account, for that person only" do
    me = fake_user!()
    other = fake_user!()
    listed = fake_user!()

    {:ok, subscription} =
      Subscriptions.subscribe(me, %{link: @link, source: :following, keys: [:following]})

    serve("Account address,Show boosts\n#{Bonfire.Me.Characters.character_url(listed)},true\n")

    assert {:ok, %{}} = Subscriptions.sync(subscription)
    Oban.drain_queue(queue: :import)

    assert Bonfire.Social.Graph.Follows.following?(me, listed)
    refute Bonfire.Social.Graph.Follows.following?(other, listed)
  end
end
