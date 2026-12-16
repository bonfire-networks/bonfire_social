defmodule Bonfire.Social.Repo.Migrations.ImportSubscription do
  @moduledoc false
  use Ecto.Migration
  require Bonfire.Social.Import.Subscription.Migration

  # a virtual is created on the way up and dropped on the way down by `migrate_virtual`, each only when needed so a re-run is harmless
  def up do
    if not view_exists?(), do: Bonfire.Social.Import.Subscription.Migration.migrate_subscription()
  end

  def down do
    if view_exists?(), do: Bonfire.Social.Import.Subscription.Migration.migrate_subscription()
  end

  defp view_exists? do
    %{rows: [[found]]} =
      repo().query!("select to_regclass('bonfire_import_subscription') is not null")

    found
  end
end
