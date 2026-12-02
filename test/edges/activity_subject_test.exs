defmodule Bonfire.Social.EdgesActivitySubjectTest do
  @moduledoc "An edge's activity is by the edge's subject, unless `activity_subject:` names someone else."
  use Bonfire.Social.DataCase

  import Ecto.Query
  alias Bonfire.Me.Fake
  alias Bonfire.Posts
  alias Bonfire.Social.Edges

  defp post!(user) do
    {:ok, post} =
      Posts.publish(
        current_user: user,
        post_attrs: %{post_content: %{html_body: "<p>epic html message</p>"}},
        boundary: "public"
      )

    post
  end

  defp activity_of(%{id: id}),
    do: Bonfire.Common.Repo.one!(from(a in Bonfire.Data.Social.Activity, where: a.id == ^id))

  test "without `activity_subject:`, the activity is the edge subject's, as before" do
    alice = Fake.fake_user!()
    post = post!(Fake.fake_user!())

    assert {:ok, like} =
             Edges.insert_and_publish(Bonfire.Data.Social.Like, alice, :like, post,
               boundary: "mentions",
               skip_federation: true
             )

    assert like.edge.subject_id == alice.id
    assert activity_of(like).subject_id == alice.id
  end

  test "with `activity_subject:`, the activity is theirs and the edge keeps its own subject" do
    alice = Fake.fake_user!()
    bob = Fake.fake_user!()
    post = post!(Fake.fake_user!())

    assert {:ok, like} =
             Edges.insert_and_publish(Bonfire.Data.Social.Like, alice, :like, post,
               boundary: "mentions",
               skip_federation: true,
               activity_subject: bob
             )

    assert like.edge.subject_id == alice.id
    assert activity_of(like).subject_id == bob.id
    assert like.activity.subject.id == bob.id
  end
end
