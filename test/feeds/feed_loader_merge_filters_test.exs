defmodule Bonfire.Social.FeedLoaderMergeFiltersTest do
  @moduledoc """
  The filters a caller passes are merged onto the preset's, and cast when the preset's are already a `%FeedFilters{}`. Whatever the caller passes, the feed has to load. (Filters given as a `%FeedFilters{}` are covered by `Bonfire.UI.Social.ProfileFeedFilterReloadTest`, which reaches the cast the way a live view does.)
  """
  use Bonfire.Social.DataCase, async: true
  @moduletag :backend

  alias Bonfire.Social.FeedLoader
  alias Bonfire.Posts

  setup do
    me = fake_user!()

    {:ok, post} =
      Posts.publish(
        current_user: me,
        post_attrs: %{post_content: %{html_body: "merge filters"}},
        boundary: "public"
      )

    %{me: me, post: post}
  end

  test "filters given as a plain map are merged onto the preset's", %{me: me, post: post} do
    assert FeedLoader.feed_contains?(
             FeedLoader.feed(:user_activities, %{by: id(me), time_limit: 0}, current_user: me),
             post
           )
  end

  test "a struct that isn't filters is ignored rather than crashing the feed", %{
    me: me,
    post: post
  } do
    assert FeedLoader.feed_contains?(
             FeedLoader.feed(:explore, %Bonfire.Data.Social.Request{}, current_user: me),
             post
           )
  end
end
