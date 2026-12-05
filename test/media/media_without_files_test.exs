defmodule Bonfire.Social.Media.WithoutFilesTest do
  use Bonfire.Social.DataCase, async: false

  use Bonfire.Common.Utils

  @moduletag :backend

  import Bonfire.Social.Fake
  import Bonfire.Posts.Fake
  import Bonfire.Common.Testing, only: [with_extension_disabled: 2]

  alias Bonfire.Me.Fake
  alias Bonfire.Social.Boosts
  alias Bonfire.Social.FeedLoader
  alias Bonfire.Social.Media

  setup do
    Bonfire.Social.Test.FakeHelpers.setup_url_mocks()
    :ok
  end

  describe "with bonfire_files" do
    test "the media presets are offered, merged in with the other presets" do
      user = Fake.fake_user!("preset user")

      offered = Bonfire.Social.Feeds.feed_presets_permitted(current_user: user) |> Keyword.keys()

      for preset <-
            [
              :images,
              :videos,
              :audio,
              :documents,
              :research,
              :local_media,
              :trending_links,
              :my_media
            ] do
        assert preset in offered, "#{preset} is not offered"
      end

      # social's own presets are still there
      assert :my in offered
      assert :trending in offered

      assert {:ok, %{filters: %{media_types: ["image"]}}} =
               Bonfire.Social.Feeds.feed_preset_if_permitted(:images, current_user: user)

      assert {:ok, %{filters: %{media_types: [:link]}}} =
               Bonfire.Social.Feeds.feed_preset_if_permitted(:trending_links, current_user: user)
    end

    test "the preset test params list the media presets" do
      presets = Bonfire.Social.Fake.feed_preset_test_params() |> Enum.map(& &1.preset)
      assert :images in presets
      assert :trending_links in presets
    end

    test "a media preset loads a media that a fixture created" do
      user = Fake.fake_user!("media user")
      media = upload_media(:images, user, "Image Media without_files")
      post = post_with_media(user, media, "without_files")

      feed =
        FeedLoader.feed(:images, %{}, current_user: user, show_objects_only_once: false)
        |> Media.preload_newest_activity()

      assert FeedLoader.feed_contains?(feed, media, current_user: user, postload: false) ||
               FeedLoader.feed_contains?(feed, post, current_user: user, postload: false)
    end

    test "trending links lists a link that was shared and boosted" do
      user = Fake.fake_user!("sharer")
      booster = Fake.fake_user!("booster")

      post =
        fake_post!(user, "public", %{
          post_content: %{html_body: "Look https://example.com/without-files-link"}
        })

      {:ok, _} = Boosts.boost(booster, post)

      assert Enum.any?(
               Media.trending_links(cache: false),
               &String.contains?(to_string(e(&1, :path, "")), "without-files-link")
             )
    end
  end

  describe "without bonfire_files" do
    test "trending links is empty and does not raise" do
      user = Fake.fake_user!("sharer")
      booster = Fake.fake_user!("booster")

      post =
        fake_post!(user, "public", %{
          post_content: %{html_body: "Look https://example.com/without-files-link-2"}
        })

      {:ok, _} = Boosts.boost(booster, post)

      with_extension_disabled(:bonfire_files, fn ->
        assert Media.trending_links(cache: false) == []
        assert Media.list_trending_paginated(cache: false) == %{edges: [], page_info: %{}}
        assert {:ok, 0} = Media.warm_cache(cache: false)
      end)
    end

    test "the media queries are not built and nothing raises" do
      with_extension_disabled(:bonfire_files, fn ->
        filters = %{media_types: ["image"]}
        opts = [limit: 5]

        assert Media.build_media_aggregated_query(
                 Ecto.Queryable.to_query(Bonfire.Data.Social.Activity),
                 filters,
                 opts
               ) ==
                 nil

        assert Media.candidate_media_ids_query(filters, opts) == nil
        assert Media.more_candidate_media?(filters, opts) == false

        query = Ecto.Queryable.to_query(Bonfire.Data.Social.Activity)
        assert Media.restrict_to_candidate_media(query, filters, opts) == query
      end)
    end
  end
end
