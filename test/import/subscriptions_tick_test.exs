defmodule Bonfire.Social.Import.SubscriptionsTickTest do
  @moduledoc "Subscriptions are fetched again when they are due: each has its own interval, never shorter than the instance's minimum, and a tick wakes the worker when the next one is due."
  use Bonfire.Social.DataCase, async: false

  alias Bonfire.Social.Import.Subscriptions
  alias Bonfire.Social.Import.SubscriptionsTick
  alias Bonfire.Social.Import.SubscriptionSync

  setup do
    {:ok, user: Bonfire.Me.Fake.fake_user!(Bonfire.Me.Fake.fake_account!())}
  end

  defp subscribe!(user, link, attrs) do
    {:ok, subscription} =
      Subscriptions.subscribe(
        user,
        Map.merge(%{link: link, source: :ical, keys: [:events]}, attrs)
      )

    subscription
  end

  defp in_minutes(n), do: DateTime.add(DateTime.utc_now(), n * 60, :second)

  defp assert_near(%DateTime{} = actual, expected),
    do: assert(abs(DateTime.diff(actual, expected, :second)) <= 5)

  # makes the subscription due (or not) at `at`
  defp due_at!(subscription, at) do
    {:ok, _} =
      subscription.time_span
      |> Bonfire.Data.Time.TimeSpan.changeset(%{has_beginning: at})
      |> Bonfire.Common.Repo.update()
  end

  defp ticks,
    do:
      Oban.Testing.all_enqueued(
        repo: Bonfire.Common.Repo,
        prefix: false,
        worker: SubscriptionsTick
      )

  defp syncs,
    do:
      Oban.Testing.all_enqueued(
        repo: Bonfire.Common.Repo,
        prefix: false,
        worker: SubscriptionSync
      )

  test "a run queues a sync for each subscription that is due, and no other", %{user: user} do
    # fetched 2 hours ago with an hourly interval
    due = subscribe!(user, "https://a.example.local/a.ics", %{interval: 60})
    due_at!(due, in_minutes(-60))
    # fetched 10 minutes ago, hourly
    recent = subscribe!(user, "https://a.example.local/b.ics", %{interval: 60})
    due_at!(recent, in_minutes(50))
    # daily, fetched 2 hours ago
    daily = subscribe!(user, "https://a.example.local/c.ics", %{interval: 24 * 60})
    due_at!(daily, in_minutes(22 * 60))

    SubscriptionsTick.run_due()

    assert [%{args: %{"subscription_id" => id}}] = syncs()
    assert id == due.id
  end

  test "a subscription with no interval follows its feed's own, else a day", %{user: user} do
    own = subscribe!(user, "https://a.example.local/a.ics", %{refresh_minutes: 180})
    assert_near(own.time_span.has_beginning, in_minutes(180))
    assert Subscriptions.data(own)["interval"] == 180

    none = subscribe!(user, "https://a.example.local/b.ics", %{})
    assert_near(none.time_span.has_beginning, in_minutes(24 * 60))
  end

  test "an interval below the minimum is raised to it", %{user: user} do
    short = subscribe!(user, "https://a.example.local/a.ics", %{interval: 15})

    # what the person picked is kept, and the next fetch is an hour away, the minimum's default
    assert Subscriptions.data(short)["interval"] == 15
    assert_near(short.time_span.has_beginning, in_minutes(60))
  end

  test "creating a subscription schedules a tick at its first due time", %{user: user} do
    assert ticks() == []

    subscription = subscribe!(user, "https://a.example.local/a.ics", %{interval: 120})

    assert [tick] = ticks()
    assert_near(tick.scheduled_at, subscription.time_span.has_beginning)
  end

  test "the next tick is one smallest interval from now, and none with no subscription", %{
    user: user
  } do
    assert SubscriptionsTick.next_tick_at() == nil

    subscribe!(user, "https://a.example.local/a.ics", %{interval: 24 * 60})
    subscribe!(user, "https://a.example.local/b.ics", %{interval: 180})
    assert_near(SubscriptionsTick.next_tick_at(), in_minutes(180))

    # shorter than the minimum counts as the minimum
    subscribe!(user, "https://a.example.local/c.ics", %{interval: 15})
    assert_near(SubscriptionsTick.next_tick_at(), in_minutes(60))
  end
end
