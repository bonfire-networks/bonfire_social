defmodule Bonfire.Social.RequestsRoutingTest do
  @moduledoc """
  `Requests.accept/2` and `Requests.ignore/2` decide a request by what it asked for, which only its edge records: a follow request goes to `Follows`, a quote request to `Quotes`, a join request to whatever declares it (events, groups: tested where those live). Every kind is declared by the extension that decides it, under `Bonfire.Social.Requests` `deciders` in its runtime config. A kind nobody declares is refused when accepted, and only marked ignored when ignored.
  """
  use Bonfire.Social.DataCase, async: true
  @moduletag :backend

  alias Bonfire.Social.Graph.Follows
  alias Bonfire.Social.Requests
  alias Bonfire.Me.Fake
  import Bonfire.Posts.Fake

  setup do
    # the followed account asks for approval, which is what makes a follow a request
    asker = Fake.fake_user!()
    followed = Fake.fake_user!(%{}, %{}, request_before_follow: true)

    {:ok, asker: asker, followed: followed}
  end

  defp like_request!(asker, followed) do
    like_verb = Bonfire.Boundaries.Verbs.get_id!(:like)
    assert {:ok, request} = Requests.request(asker, like_verb, followed)
    {like_verb, request}
  end

  describe "a follow request" do
    test "is accepted by id as a follow, and no longer pending", %{
      asker: asker,
      followed: followed
    } do
      {:ok, request} = Follows.follow(asker, followed)

      assert {:ok, _follow} = Requests.accept(request.id, current_user: followed)

      assert Follows.following?(asker, followed)
      refute Follows.requested?(asker, followed)
    end

    test "is ignored by id, which only the one asked may do", %{asker: asker, followed: followed} do
      {:ok, request} = Follows.follow(asker, followed)

      assert {:error, _} = Requests.ignore(request.id, current_user: Fake.fake_user!())
      assert Follows.requested?(asker, followed), "control: a refusal leaves it pending"

      assert {:ok, %{ignored_at: %DateTime{}}} =
               Requests.ignore(request.id, current_user: followed)

      refute Follows.following?(asker, followed)
      refute Follows.requested?(asker, followed)
    end

    test "is not accepted by someone it was not asked of", %{asker: asker, followed: followed} do
      {:ok, request} = Follows.follow(asker, followed)

      assert {:error, _} = Requests.accept(request.id, current_user: Fake.fake_user!())
      assert Follows.requested?(asker, followed)
    end
  end

  describe "a request that is not a follow request" do
    test "Follows refuses to accept it as a follow", %{asker: asker, followed: followed} do
      {like_verb, request} = like_request!(asker, followed)

      assert {:error, _} = Follows.accept(request.id, current_user: followed)

      assert Requests.requested?(asker, like_verb, followed)
      refute Follows.following?(asker, followed)
    end

    test "a quote request is handed to Quotes and the quote accepted" do
      alice = Fake.fake_user!()
      bob = Fake.fake_user!()

      {:ok, quoted} =
        Bonfire.Posts.publish(
          current_user: alice,
          boundary: "public",
          post_attrs: %{post_content: %{html_body: "to be quoted"}}
        )

      {:ok, post} =
        Bonfire.Posts.publish(
          current_user: bob,
          boundary: "public",
          quotes: [quoted],
          post_attrs: %{post_content: %{html_body: "quoting"}}
        )

      assert {:ok, request} = Bonfire.Social.Quotes.requested(post, quoted)
      opts = [current_user: alice]
      assert Bonfire.Social.Quotes.count([in_thread: quoted.id], opts) == 0, "control: pending"

      assert {:ok, _} = Requests.accept(request.id, opts)

      assert Bonfire.Social.Quotes.count([in_thread: quoted.id], opts) == 1
    end

    test "a kind nobody declares is refused and stays pending, where a follow request is not", %{
      asker: asker,
      followed: followed
    } do
      {like_verb, request} = like_request!(asker, followed)

      assert {:error, _} = Requests.accept(request.id, current_user: followed)

      assert Requests.requested?(asker, like_verb, followed),
             "a refusal must leave the ask pending, since the caller is told it failed"

      refute Follows.following?(asker, followed)

      {:ok, follow_request} = Follows.follow(asker, followed)

      assert {:ok, _} = Requests.accept(follow_request.id, current_user: followed),
             "control: the same call accepts a follow request, so the refusal above is about the kind"
    end

    test "a kind nobody declares is only marked ignored", %{asker: asker, followed: followed} do
      {like_verb, request} = like_request!(asker, followed)

      assert {:ok, %{ignored_at: %DateTime{}}} =
               Requests.ignore(request.id, current_user: followed)

      refute Requests.requested?(asker, like_verb, followed)
    end

    test "a kind an extension declares is decided by the functions it names", %{
      asker: asker,
      followed: followed
    } do
      {like_verb, request} = like_request!(asker, followed)

      Process.put([:bonfire_social, Bonfire.Social.Requests, :deciders],
        likes: [
          types: [:like],
          module: Bonfire.Social.Requests,
          accept: :mark_accepted,
          decline: :mark_ignored
        ]
      )

      assert {:ok, %{accepted_at: %DateTime{}, ignored_at: nil}} =
               Requests.accept(request.id, current_user: followed)

      assert {:ok, %{accepted_at: nil, ignored_at: %DateTime{}}} =
               Requests.ignore(request.id, current_user: followed)

      refute Requests.requested?(asker, like_verb, followed)
    end
  end
end
