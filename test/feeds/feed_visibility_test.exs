defmodule Bonfire.Social.Feeds.VisibilityTest do
  @moduledoc "The bucket feed presets (explore, local, remote, public, local_instance_only, custom_boundaries) each return their slice of one fixture per bucket, and the `visibility` filter selects the same slice on a `:custom` feed, alone or with `origin`."
  use Bonfire.Social.DataCase, async: false
  use Bonfire.Common.Utils

  @moduletag :backend
  @moduletag :federation
  @moduletag capture_log: true

  import Bonfire.Posts.Fake
  import Tesla.Mock

  alias ActivityPub.Federator.Transformer
  alias Bonfire.Federate.ActivityPub.Simulate
  alias Bonfire.Posts
  alias Bonfire.Social.FeedFilters
  alias Bonfire.Social.FeedLoader

  @karen "https://mocked.local/users/karen"
  @public "https://www.w3.org/ns/activitystreams#Public"

  setup do
    mock(fn
      %{method: :get, url: @karen} -> json(Simulate.actor_json(@karen))
      %{method: :get} -> %Tesla.Env{status: 404, body: ""}
    end)

    account = fake_account!()
    author = fake_user!(account)
    viewer = fake_user!(account)

    Process.put([:bonfire, :default_pagination_limit], 30)

    # one post per bucket: the boundary decides the bucket a local post is written to, and a remote post by its audience
    fixtures = %{
      local_public: local_post(author, "public"),
      local_instance_only: local_post(author, "local"),
      local_custom: local_post(author, "mentions"),
      remote_public: remote_post(@karen, [@public]),
      remote_custom: remote_post(@karen, ["#{@karen}/followers"])
    }

    # what is under test is the bucket a row is in, not what a viewer's boundaries let through
    opts = [current_user: viewer, skip_boundary_check: true]

    {:ok, fixtures: fixtures, opts: opts}
  end

  describe "bucket presets" do
    test "explore returns every bucket", ctx do
      assert_slice(preset_ids(:explore, ctx.opts), ctx.fixtures, [
        :local_public,
        :local_instance_only,
        :local_custom,
        :remote_public,
        :remote_custom
      ])
    end

    test "local returns the local buckets only", ctx do
      assert_slice(preset_ids(:local, ctx.opts), ctx.fixtures, [
        :local_public,
        :local_instance_only,
        :local_custom
      ])
    end

    test "remote returns the remote buckets only", ctx do
      assert_slice(preset_ids(:remote, ctx.opts), ctx.fixtures, [:remote_public, :remote_custom])
    end

    test "public returns the public buckets only", ctx do
      assert_slice(preset_ids(:public, ctx.opts), ctx.fixtures, [:local_public, :remote_public])
    end

    test "local_instance_only returns the instance-only bucket only", ctx do
      assert_slice(preset_ids(:local_instance_only, ctx.opts), ctx.fixtures, [
        :local_instance_only
      ])
    end

    test "custom_boundaries returns the custom buckets only", ctx do
      assert_slice(preset_ids(:custom_boundaries, ctx.opts), ctx.fixtures, [
        :local_custom,
        :remote_custom
      ])
    end
  end

  describe "visibility on a custom feed" do
    test "alone, it returns what the matching preset returns", ctx do
      for {visibility, preset} <- [
            public: :public,
            local_instance_only: :local_instance_only,
            custom_boundaries: :custom_boundaries
          ] do
        assert fixture_ids(custom_ids(%{visibility: visibility}, ctx.opts), ctx.fixtures) ==
                 fixture_ids(preset_ids(preset, ctx.opts), ctx.fixtures),
               "visibility: #{inspect(visibility)} should match the #{inspect(preset)} preset"
      end
    end

    test "a list is the union of its buckets", ctx do
      ids = custom_ids(%{visibility: [:public, :local_instance_only]}, ctx.opts)

      assert_slice(ids, ctx.fixtures, [:local_public, :remote_public, :local_instance_only])
    end

    test "public with origin: :remote returns remote public posts, not local or custom ones",
         ctx do
      ids = custom_ids(%{visibility: :public, origin: :remote}, ctx.opts)

      assert_slice(ids, ctx.fixtures, [:remote_public])
    end

    test "public with origin: :local returns local public posts only", ctx do
      ids = custom_ids(%{visibility: :public, origin: :local}, ctx.opts)

      assert_slice(ids, ctx.fixtures, [:local_public])
    end

    test "custom_boundaries with origin: :remote returns the remote custom post only", ctx do
      ids = custom_ids(%{visibility: :custom_boundaries, origin: :remote}, ctx.opts)

      assert_slice(ids, ctx.fixtures, [:remote_custom])
    end

    test "the feed name :public with origin: :remote returns remote public posts", ctx do
      ids = preset_ids(:public, ctx.opts, %{origin: :remote})

      assert_slice(ids, ctx.fixtures, [:remote_public])
    end
  end

  describe "preset lookup from prepared filters" do
    test "filters prepared from a bucket preset find that preset, with its visibility", ctx do
      for preset <- [
            :explore,
            :local,
            :remote,
            :public,
            :local_instance_only,
            :custom_boundaries
          ] do
        {:ok, by_name} = Bonfire.Social.Feeds.feed_preset_if_permitted(preset, ctx.opts)
        {:ok, filters} = FeedLoader.prepare_feed_filters(preset, ctx.opts)

        assert {:ok, found} = Bonfire.Social.Feeds.feed_preset_if_permitted(filters, ctx.opts)

        assert found.filters.visibility == by_name.filters.visibility,
               "#{inspect(preset)} should be found again from its prepared filters"

        assert found.name == by_name.name
      end
    end

    test "a feed loaded from the prepared filters of public returns the public slice", ctx do
      {:ok, filters} = FeedLoader.prepare_feed_filters(:public, ctx.opts)

      assert_slice(
        FeedLoader.feed(filters, ctx.opts) |> object_ids(),
        ctx.fixtures,
        [:local_public, :remote_public]
      )
    end
  end

  # the fixture names whose post is in `ids` (other activities in the test DB are not ours to judge)
  defp fixture_ids(ids, fixtures),
    do: for({name, id} <- fixtures, id in ids, do: name) |> Enum.sort()

  defp assert_slice(ids, fixtures, expected) do
    assert fixture_ids(ids, fixtures) == Enum.sort(expected)
  end

  defp preset_ids(preset, opts, filters \\ %{}) do
    FeedLoader.feed(preset, filters, opts) |> object_ids()
  end

  defp custom_ids(filters, opts) do
    {:ok, filters} = FeedFilters.validate(Map.merge(%{time_limit: 0}, filters))

    FeedLoader.feed_filtered(:custom, filters, opts) |> object_ids()
  end

  defp object_ids(%{edges: edges}), do: Enum.map(edges, &e(&1, :activity, :object_id, nil))

  defp local_post(author, boundary) do
    assert {:ok, post} =
             Posts.publish(
               current_user: author,
               post_attrs: %{post_content: %{html_body: "visibility #{boundary}"}},
               boundary: boundary
             )

    post.id
  end

  defp remote_post(author, to) do
    post_id = "#{author}/statuses/visibility-#{System.unique_integer([:positive])}"

    assert {:ok, %{pointer: %{id: pointer_id}}} =
             Transformer.handle_incoming(%{
               "type" => "Create",
               "id" => post_id <> "/activity",
               "actor" => author,
               "to" => to,
               "object" => %{
                 "id" => post_id,
                 "type" => "Note",
                 "attributedTo" => author,
                 "content" => "a remote post",
                 "to" => to
               }
             })

    pointer_id
  end
end
