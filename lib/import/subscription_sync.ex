defmodule Bonfire.Social.Import.SubscriptionSync do
  @moduledoc """
  The job that fetches one kept link again (`Bonfire.Social.Import.Subscriptions.sync/1`), queued by `Bonfire.Social.Import.SubscriptionsTick` for each subscription that is due, on the `import` queue.

  A subscription already waiting or running is not queued twice. A subscription that was deleted since is skipped. A sync that fails is not retried: the subscription's next fetch is one interval after, as for one that worked.
  """
  use Oban.Worker,
    queue: :import,
    max_attempts: 1,
    unique: [
      keys: [:subscription_id],
      period: :infinity,
      states: [:available, :scheduled, :executing, :retryable]
    ]

  alias Bonfire.Social.Import.Subscriptions

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"subscription_id" => id}}) do
    case Subscriptions.get(id) do
      nil ->
        :ok

      subscription ->
        case Subscriptions.sync(subscription) do
          {:error, reason} -> {:error, reason}
          _ -> :ok
        end
    end
  end
end
