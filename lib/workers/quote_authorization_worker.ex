# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Social.QuoteAuthorizationWorker do
  @moduledoc """
  Checks the quote authorization of an incoming post, which has to be fetched from the quoted author's server, so that receiving the post doesn't wait for it. See `Bonfire.Social.Quotes.apply_authorization_check/2`.

  Tried again only when the authorization couldn't be checked, not when it isn't valid. As other federation jobs (`ActivityPub.Federator.Worker.run_job/2`), it waits when rate limited, and is cancelled when a retry wouldn't help: eg. for a quoted post that isn't there, or that is by someone we block or on an instance we don't federate with. The post then stays without its quote, also if the quoted one appears later (eg. it wasn't bridged yet).
  """
  use Oban.Worker,
    queue: :remote_fetcher,
    max_attempts: 3

  @impl Oban.Worker
  def perform(%{args: %{"quote_post_id" => quote_post_id, "quoted_url" => quoted_url}} = job) do
    ActivityPub.Federator.Worker.run_job(job, fn ->
      case Bonfire.Social.Quotes.apply_authorization_check(quote_post_id, quoted_url) do
        {:ok, _} -> :ok
        {:not_authorized, _reason} -> :ok
        not_checked -> not_checked
      end
    end)
  end
end
