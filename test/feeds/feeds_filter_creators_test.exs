defmodule Bonfire.Social.FeedsFilterCreatorsTest do
  @moduledoc """
  `creators` picks activities whose object one of the given people created, whatever the verb: their own posts, and also boosts and likes of those posts. It's how the Boosts chip shows boosts of the reader's posts, rather than every boost that reached them (a group's automatic boost of a member's post, brought by a bell on the group).

  Top-level posts only is not part of it: a caller that wants a person's posts without their replies excludes the `:reply` verb, since every reply is stored as `:reply`, as "User posts" does.
  """
  use Bonfire.Social.DataCase, async: true
  @moduletag :backend

  alias Bonfire.Social.FeedLoader
  alias Bonfire.Social.Boosts
  alias Bonfire.Me.Fake
  import Bonfire.Posts.Fake

  setup do
    Process.put([:bonfire, :default_pagination_limit], 20)

    me = Fake.fake_user!()
    them = Fake.fake_user!()
    booster = Fake.fake_user!()

    my_post = fake_post!(me, "public", %{post_content: %{html_body: "a post of mine"}})
    their_post = fake_post!(them, "public", %{post_content: %{html_body: "a post of theirs"}})

    {:ok, _} = Boosts.boost(booster, my_post)
    {:ok, _} = Boosts.boost(booster, their_post)

    my_reply =
      fake_post!(me, "public", %{
        post_content: %{html_body: "a reply of mine"},
        reply_to_id: id(their_post)
      })

    {:ok, me: me, my_post: my_post, their_post: their_post, my_reply: my_reply}
  end

  defp feed(me, filters) do
    FeedLoader.feed(:custom, Map.merge(%{show_objects_only_once: false}, filters),
      current_user: me
    )
  end

  defp in?(feed, object, me), do: FeedLoader.feed_contains?(feed, object, current_user: me)

  test "without it, both boosts are there, so the filter is what picks", %{
    me: me,
    my_post: my_post,
    their_post: their_post
  } do
    boosts = feed(me, %{activity_types: [:boost]})

    assert in?(boosts, my_post, me)
    assert in?(boosts, their_post, me)
  end

  test "with boosts, it keeps a boost of my post and drops a boost of someone else's", %{
    me: me,
    my_post: my_post,
    their_post: their_post
  } do
    boosts = feed(me, %{activity_types: [:boost], creators: [id(me)]})

    assert in?(boosts, my_post, me)
    refute in?(boosts, their_post, me)
  end

  test "with posts, it keeps my own post", %{me: me, my_post: my_post, their_post: their_post} do
    posts = feed(me, %{activity_types: [:create], creators: [id(me)]})

    assert in?(posts, my_post, me)
    refute in?(posts, their_post, me)
  end

  test "exclude_creators drops that person's posts and keeps everyone else's", %{
    me: me,
    my_post: my_post,
    their_post: their_post
  } do
    # control: the positive filter finds my post
    assert in?(feed(me, %{activity_types: [:create], creators: [id(me)]}), my_post, me)

    posts = feed(me, %{activity_types: [:create], exclude_creators: [id(me)]})

    refute in?(posts, my_post, me)
    assert in?(posts, their_post, me)
  end

  describe "creators with an origin" do
    setup do
      far = Fake.fake_user!()

      {:ok, _} =
        Bonfire.Federate.ActivityPub.Peered.save_canonical_uri(
          far,
          "https://far-away.local/actors/far"
        )

      far_post = fake_post!(far, "public", %{post_content: %{html_body: "a post from afar"}})

      {:ok, far: far, far_post: far_post}
    end

    test ":remote keeps what a remote person created, :local what a local one did", %{
      me: me,
      my_post: my_post,
      their_post: their_post,
      far_post: far_post
    } do
      # control: all three are there without the key
      all = feed(me, %{activity_types: [:create]})
      assert in?(all, my_post, me)
      assert in?(all, their_post, me)
      assert in?(all, far_post, me)

      remote = feed(me, %{activity_types: [:create], creators: [:remote]})
      assert in?(remote, far_post, me)
      refute in?(remote, my_post, me)
      refute in?(remote, their_post, me)

      local = feed(me, %{activity_types: [:create], creators: [:local]})
      refute in?(local, far_post, me)
      assert in?(local, my_post, me)
      assert in?(local, their_post, me)
    end

    test ":any keeps everything that has a creator, and the string form works", %{
      me: me,
      my_post: my_post,
      far_post: far_post
    } do
      any = feed(me, %{activity_types: [:create], creators: [:any]})
      assert in?(any, my_post, me)
      assert in?(any, far_post, me)

      as_string = feed(me, %{activity_types: [:create], creators: "remote"})
      assert in?(as_string, far_post, me)
      refute in?(as_string, my_post, me)
    end

    test "a list mixes origins and creator ids, an object matching if any entry does", %{
      me: me,
      my_post: my_post,
      their_post: their_post,
      far_post: far_post
    } do
      mixed = feed(me, %{activity_types: [:create], creators: [id(me), :remote]})
      assert in?(mixed, my_post, me)
      assert in?(mixed, far_post, me)
      refute in?(mixed, their_post, me)
    end

    test "with boosts, :remote keeps a boost of a remote person's post", %{
      me: me,
      far_post: far_post,
      my_post: my_post
    } do
      {:ok, _} = Boosts.boost(Fake.fake_user!(), far_post)

      boosts = feed(me, %{activity_types: [:boost], creators: [:remote]})
      assert in?(boosts, far_post, me)
      refute in?(boosts, my_post, me)
    end
  end

  describe "exclude_creators with an origin" do
    test ":local drops what local people created, :remote leaves it", %{
      me: me,
      my_post: my_post,
      their_post: their_post
    } do
      # control: both are there without the key
      all = feed(me, %{activity_types: [:create]})
      assert in?(all, my_post, me)
      assert in?(all, their_post, me)

      local = feed(me, %{activity_types: [:create], exclude_creators: :local})
      refute in?(local, my_post, me)
      refute in?(local, their_post, me)

      remote = feed(me, %{activity_types: [:create], exclude_creators: :remote})
      assert in?(remote, my_post, me)
      assert in?(remote, their_post, me)
    end

    test ":any drops everything that has a creator, and the string form works", %{
      me: me,
      my_post: my_post,
      their_post: their_post
    } do
      any = feed(me, %{activity_types: [:create], exclude_creators: :any})
      refute in?(any, my_post, me)
      refute in?(any, their_post, me)

      as_string = feed(me, %{activity_types: [:create], exclude_creators: "local"})
      refute in?(as_string, my_post, me)
    end

    test "a list mixes origins and creator ids, each one excluding", %{
      me: me,
      my_post: my_post,
      their_post: their_post
    } do
      # `:remote` drops nothing here, so only the id does
      mixed = feed(me, %{activity_types: [:create], exclude_creators: [:remote, id(me)]})
      refute in?(mixed, my_post, me)
      assert in?(mixed, their_post, me)

      # `:local` drops both, whatever the id
      both = feed(me, %{activity_types: [:create], exclude_creators: [:local, id(me)]})
      refute in?(both, my_post, me)
      refute in?(both, their_post, me)
    end
  end

  # activity on that person's posts (a boost of one) may show there too, which is fine: what it leaves out is their replies, and anything about someone else's posts
  test "\"User posts\" shows that person's posts, not their replies", %{
    me: me,
    my_post: my_post,
    their_post: their_post,
    my_reply: my_reply
  } do
    # viewed by someone else, as a profile is
    viewer = Fake.fake_user!()

    posts =
      FeedLoader.feed(:user_by_object_type, %{show_objects_only_once: false},
        current_user: viewer,
        by: id(me)
      )

    assert in?(posts, my_post, viewer)
    refute in?(posts, my_reply, viewer)
    # someone else's post, and the boost of it, are not about this person's posts
    refute in?(posts, their_post, viewer)
  end
end
