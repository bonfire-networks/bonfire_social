defmodule Bonfire.Social.Feeds.CachedPresetGuardTest do
  # a preset with `cache: true` (eg. `trending_links`, `trending`) is loaded inside the page's process when its cached list expires, so a load that fails (eg. a query that times out) must give an empty page, and the failure must be kept for a few minutes, or every page load waits out the same failing query again
  use Bonfire.Social.DataCase, async: false

  alias Bonfire.Social.FeedLoader

  @moduletag :backend

  # a limit no other caller uses, so the cache key is this test's own
  @limit 13

  test "a load that raises gives an empty page, and is not run again while its failure is kept" do
    test_pid = self()

    Repatch.patch(FeedLoader, :feed_from_filters, [mode: :shared], fn _filters, _opts ->
      send(test_pid, :loaded)
      raise "the query timed out"
    end)

    # `:reset` removes any list a previous run left, without loading one
    FeedLoader.feed(:trending, %{}, paginate: [limit: @limit], cache: :reset)

    for _ <- 1..2 do
      assert %{edges: []} = FeedLoader.feed(:trending, %{}, paginate: [limit: @limit])
    end

    assert_received :loaded
    refute_received :loaded, "the failed load ran again instead of being served from the cache"
  end
end
