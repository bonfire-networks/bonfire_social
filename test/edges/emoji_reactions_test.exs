defmodule Bonfire.Social.EmojiReactionsTest do
  # Baseline for re-enabling emoji reactions (https://github.com/bonfire-networks/bonfire-app/issues/1280)
  use Bonfire.Social.DataCase

  # the `:todo` tests are the RED baseline for re-enabling emoji reactions, parked until then (team-docs/plans/emoji-reactions.md)

  import Bonfire.Files.Simulation

  alias Bonfire.Social.Likes
  alias Bonfire.Posts

  defp public_post(user) do
    {:ok, post} =
      Posts.publish(
        current_user: user,
        post_attrs: %{post_content: %{html_body: "<p>a post to react to</p>"}},
        boundary: "public"
      )

    post
  end

  defp my_reaction_emoji(me, post) do
    {:ok, like} = Likes.get(me, post)

    like
    |> repo().maybe_preload([edge: [:emoji]], skip_boundary_check: true)
    |> e(:edge, nil)
    |> repo().maybe_preload([emoji: [:extra_info]], skip_boundary_check: true, prune: true)
    |> e(:emoji, nil)
  end

  @tag :todo
  test "the same unicode emoji is stored once however many people react with it" do
    post = public_post(fake_user!())

    assert {:ok, _} = Likes.like(fake_user!(), post, reaction_emoji: {"🎉", %{label: "tada"}})
    count = repo().aggregate(Bonfire.Data.Social.Emoji, :count)

    assert {:ok, _} = Likes.like(fake_user!(), post, reaction_emoji: {"🎉", %{label: "tada"}})

    assert repo().aggregate(Bonfire.Data.Social.Emoji, :count) == count,
           "a second 🎉 reaction inserted another Emoji row"
  end

  @tag :todo
  test "reacting again with a different emoji replaces my earlier reaction" do
    me = fake_user!()
    post = public_post(fake_user!())

    assert {:ok, _} = Likes.like(me, post, reaction_emoji: {"🔥", %{label: "fire"}})
    assert {:ok, _} = Likes.like(me, post, reaction_emoji: {"🎉", %{label: "tada"}})

    assert %{extra_info: %{summary: "🎉"}} = my_reaction_emoji(me, post)
    assert %{edges: [_only_one]} = Likes.list_my(current_user: me)
  end

  @tag :todo
  test "reacting with an emoji after a plain like turns the like into that reaction" do
    me = fake_user!()
    post = public_post(fake_user!())

    assert {:ok, _} = Likes.like(me, post)
    assert {:ok, _} = Likes.like(me, post, reaction_emoji: {"🎉", %{label: "tada"}})

    assert %{extra_info: %{summary: "🎉"}} = my_reaction_emoji(me, post)
  end

  test "a custom emoji passed by id (as the picker does) is stored as that Media" do
    me = fake_user!()

    {:ok, context} =
      Bonfire.Files.EmojiUploader.add_emoji(me, icon_file(), "test custom emoji", ":test:")

    me = current_user(context)
    %{id: media_id} = Bonfire.Common.Settings.get([:custom_emoji, ":test:"], nil, me) |> Map.new()
    post = public_post(fake_user!())

    assert {:ok, like} = Likes.like(me, post, reaction_emoji: media_id)
    assert like.edge.table_id == media_id
    assert %Bonfire.Files.Media{id: ^media_id} = my_reaction_emoji(me, post)
  end

  @tag :todo
  test "taking back a reaction removes it" do
    me = fake_user!()
    post = public_post(fake_user!())

    assert {:ok, _} = Likes.like(me, post, reaction_emoji: {"🎉", %{label: "tada"}})
    assert {:ok, _} = Likes.unlike(me, post)

    refute Likes.liked?(me, post)
  end
end
