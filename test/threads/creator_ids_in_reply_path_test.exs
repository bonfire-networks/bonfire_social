defmodule Bonfire.Social.Threads.CreatorIdsInReplyPathTest do
  @moduledoc """
  `Threads.query_creator_ids_in_reply_path/1` gives the creators of a post and of every post above it in its thread. It runs for each remote reply we receive, to find whose followers to forward it to, so it has to read `bonfire_data_social_created` by its primary key, not scan the whole table.
  """
  use Bonfire.Social.DataCase, async: false

  alias Bonfire.Common.Repo
  alias Bonfire.Posts
  alias Bonfire.Social.Threads
  alias Bonfire.Me.Fake

  defp publish(user, reply_to_id \\ nil) do
    {:ok, post} =
      Posts.publish(
        current_user: user,
        post_attrs: %{post_content: %{html_body: "<p>a post</p>"}, reply_to_id: reply_to_id},
        boundary: "public"
      )

    post
  end

  test "gives the creators of a reply and of each post above it" do
    alice = Fake.fake_user!()
    bob = Fake.fake_user!()
    carol = Fake.fake_user!()

    root = publish(alice)
    reply = publish(bob, root.id)
    reply_to_reply = publish(carol, reply.id)

    ids = reply_to_reply |> Threads.query_creator_ids_in_reply_path() |> Repo.all()

    assert Enum.sort(ids) == Enum.sort([alice.id, bob.id, carol.id])
  end

  test "gives only the creator of a post that is not a reply" do
    alice = Fake.fake_user!()
    root = publish(alice)

    assert [alice.id] == root |> Threads.query_creator_ids_in_reply_path() |> Repo.all()
  end

  test "reads the created table by its primary key" do
    alice = Fake.fake_user!()
    reply = publish(alice, publish(alice).id)

    {sql, params} = Repo.to_sql(:all, Threads.query_creator_ids_in_reply_path(reply))

    # A test table is so small that a scan is always cheapest, so the scan is disabled to ask whether the query CAN use the index
    plan =
      Repo.transaction(fn ->
        Repo.query!("SET LOCAL enable_seqscan = off")
        %{rows: rows} = Repo.query!("EXPLAIN " <> sql, params)
        Enum.map_join(rows, "\n", &List.first/1)
      end)
      |> elem(1)

    refute plan =~ "Seq Scan on bonfire_data_social_created",
           "expected an index lookup on bonfire_data_social_created, got:\n#{plan}"
  end
end
