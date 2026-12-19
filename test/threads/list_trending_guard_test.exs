defmodule Bonfire.Social.Threads.ListTrendingGuardTest do
  # the "Top discussions" widget renders inside the page's process, so a load that failed (eg. a query that timed out) must give an empty list, not take the page down. The cache turns a raise into an error it keeps for a few minutes (see `Bonfire.Common.CacheTest`, "with guard: true"); this checks what the widget's loader gives while that error is kept
  use Bonfire.Social.DataCase, async: false

  alias Bonfire.Common.Cache
  alias Bonfire.Social.Threads
  alias Bonfire.Me.Fake

  @moduletag :backend

  # a limit no widget uses, so the key is this test's own
  @limit 7

  test "while a failed load is kept in the cache, the loader gives no discussions" do
    viewer = Fake.fake_user!("trending guard viewer")
    key = Threads.trending_cache_key(viewer, @limit)
    on_exit(fn -> Cache.remove(key) end)

    Cache.put(key, {:error, %RuntimeError{message: "the query timed out"}}, async: false)

    assert Threads.list_trending(viewer, @limit) == []
  end

  test "control: a load that works gives a list" do
    viewer = Fake.fake_user!("trending guard control viewer")
    on_exit(fn -> Cache.remove(Threads.trending_cache_key(viewer, @limit)) end)

    assert is_list(Threads.list_trending(viewer, @limit, cache: :refresh))
  end
end
