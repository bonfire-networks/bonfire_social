# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Social.QuoteAuthorizationWorker do
  @moduledoc """
  Checks the quote authorization of an incoming post, which has to be fetched from the quoted author's server, so that receiving the post doesn't wait for it. See `Bonfire.Social.Quotes.apply_authorization_check/2`.

  Tried again only when the authorization couldn't be checked, not when it isn't valid.
  """
  use Oban.Worker,
    queue: :remote_fetcher,
    max_attempts: 3

  @impl Oban.Worker
  def perform(%{args: %{"quote_post_id" => quote_post_id, "quoted_url" => quoted_url}}) do
    case Bonfire.Social.Quotes.apply_authorization_check(quote_post_id, quoted_url) do
      {:ok, _} -> :ok
      {:not_authorized, _reason} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end
end
