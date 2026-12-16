defmodule Bonfire.Social.Import.SubscriptionsTick do
  @moduledoc """
  Wakes up when a kept link is due to be fetched again (see `Bonfire.Common.ObanTick`): `run_due/0` queues one `Bonfire.Social.Import.SubscriptionSync` job for each subscription that is due, and the next tick is one smallest interval in use from then, so each sync is at most that late. Creating a subscription, or changing its interval, moves the tick earlier when the subscription is due sooner. Run daily by `Oban.Plugins.Cron` as well, which restarts the chain if it was lost.

  Limitation: the tick waits one smallest interval, so a subscription with a longer interval is looked at, and left, at each tick.
  """
  use Bonfire.Common.ObanTick

  alias Bonfire.Social.Import.SubscriptionSync
  alias Bonfire.Social.Import.Subscriptions

  @impl Bonfire.Common.ObanTick
  def run_due do
    for subscription <- Subscriptions.due() do
      Oban.insert(SubscriptionSync.new(%{subscription_id: subscription.id}))
    end
  end

  @impl Bonfire.Common.ObanTick
  def next_tick_at do
    case Subscriptions.smallest_interval() do
      nil -> nil
      minutes -> DateTime.add(DateTime.utc_now(), minutes * 60, :second)
    end
  end
end
