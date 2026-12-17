defmodule Bonfire.Social.BulkDeleteWorker do
  @moduledoc """
  Runs a bulk delete queued by `Bonfire.Social.BulkDelete.enqueue/4`, on the `deletion` queue.

  Args: `"scope"`, `"user_id"`, `"filters"` and `"federate"`. The job selects with `Bonfire.Social.BulkDelete.page/4`, oldest first, and deletes each activity with `Bonfire.Social.BulkDelete.delete_activity/3` as the user. A failure is logged with the activity's id, and the run carries on. At the end it tells the user how many were deleted and how many failed.

  Deletions are local: nothing is sent to other instances from this job. For the `"remote"` scope (an admin pruning other instances' posts) nothing is ever queued for delivery, whatever `"federate"` says. With `"federate"` on, each delete queues its own delivery on the federation queue, so this job stays short. With it off, no delivery is queued.

  Limitations: the job is tried once, as running it again would only count the leftovers; filters that are no longer valid cancel it; a job that is cancelled or stops half-way leaves what it deleted deleted. The user is told through a live notification, so one who is not connected is not told.
  """
  use Oban.Worker,
    queue: :deletion,
    max_attempts: 1

  use Bonfire.Common.Utils
  use Bonfire.Common.Localise
  import Untangle

  alias Bonfire.Social.BulkDelete

  @impl Oban.Worker
  def perform(%{args: %{"scope" => scope, "user_id" => user_id, "filters" => filters} = args}) do
    with {:ok, user} <- user(user_id),
         scope <- maybe_to_atom(scope),
         {:ok, _} <- BulkDelete.selection_filters(scope, user, filters) do
      # the remote scope never federates, whatever the job says: they are other instances' posts
      opts =
        if args["federate"] == false or scope == :remote,
          do: [scope: scope, skip_federation: true],
          else: [scope: scope]

      case delete_pages(scope, user, filters, opts, nil, %{deleted: 0, failed: 0}) do
        {:ok, counts} ->
          notify(user_id, counts)
          :ok

        other ->
          other
      end
    else
      # nothing that a second attempt could change
      {:error, reason} -> {:cancel, reason}
    end
  end

  defp delete_pages(scope, user, filters, opts, cursor, counts) do
    page_opts = if cursor, do: [after: cursor], else: []

    case BulkDelete.page(scope, user, filters, page_opts) do
      {:ok, %{edges: edges, page_info: page_info}} ->
        counts = Enum.reduce(edges, counts, &delete_one(&1, user, opts, &2))

        case e(page_info, :end_cursor, nil) do
          nil -> {:ok, counts}
          next -> delete_pages(scope, user, filters, opts, next, counts)
        end

      other ->
        error(other, "Could not read the next page to delete")
    end
  end

  defp delete_one(row, user, opts, counts) do
    case BulkDelete.delete_activity(row, user, opts) do
      {:ok, _} ->
        Map.update!(counts, :deleted, &(&1 + 1))

      other ->
        error(other, "Bulk delete failed for activity #{e(row, :activity, :id, nil)}")
        Map.update!(counts, :failed, &(&1 + 1))
    end
  end

  defp user(user_id) do
    case maybe_apply(Bonfire.Me.Users, :by_username, [user_id, [preload: :current]]) do
      {:ok, user} -> {:ok, user}
      %{id: _} = user -> {:ok, user}
      other -> error(other, "Could not find the user to delete for")
    end
  end

  defp notify(user_id, %{deleted: deleted, failed: failed}) do
    maybe_apply(Bonfire.UI.Common.Notifications, :notify_broadcast, [
      user_id,
      l("Deletion finished"),
      l("%{deleted} deleted, %{failed} failed", deleted: deleted, failed: failed)
    ])
  end
end
