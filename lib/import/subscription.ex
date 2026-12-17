defmodule Bonfire.Social.Import.Subscription do
  @moduledoc """
  A link kept in sync: a person's import of a file at a link, to be fetched again on a schedule (see `Bonfire.Social.Import.Subscriptions`). It is generic, for any import source that can be staged from a link.

  A `Needle.Virtual` (a DB view over the shared pointers table, filtered by `table_id`) with no columns of its own: its owner is in the `Created` mixin, when it is next due in the `TimeSpan` mixin (`has_beginning`, indexed), and the rest in the `info` map of `ExtraInfo`: `"link"`, `"source"`, `"keys"` and `"options"` (what was picked), `"interval"` (minutes), `"etag"`, `"last_modified"` and `"last_fetched"`.

  Its associations are injected via `config :bonfire_social, Bonfire.Social.Import.Subscription, code: …` in `config/bonfire_data.exs`.
  """
  use Needle.Virtual,
    otp_app: :bonfire_social,
    table_id: "7SYNCSBSCR1PT10NSF0RFEEDS0",
    source: "bonfire_import_subscription"

  alias Bonfire.Social.Import.Subscription
  alias Needle.Changesets

  virtual_schema do
  end

  @doc "Casts the mixins: who owns it (`created`, with `creator_id`), when it is next due (`time_span`, with `has_beginning`) and what it holds (`extra_info`)."
  def changeset(subscription \\ %Subscription{}, params) do
    subscription
    |> Changesets.cast(params, [])
    |> Ecto.Changeset.cast_assoc(:created,
      required: true,
      with: &Bonfire.Data.Social.Created.changeset/2
    )
    |> Ecto.Changeset.cast_assoc(:time_span,
      required: true,
      with: &Bonfire.Data.Time.TimeSpan.changeset/2
    )
    |> Ecto.Changeset.cast_assoc(:extra_info,
      required: true,
      with: &Bonfire.Data.Identity.ExtraInfo.changeset/2
    )
  end
end

defmodule Bonfire.Social.Import.Subscription.Migration do
  @moduledoc false
  import Needle.Migration
  alias Bonfire.Social.Import.Subscription

  def migrate_subscription(), do: migrate_virtual(Subscription)
end
