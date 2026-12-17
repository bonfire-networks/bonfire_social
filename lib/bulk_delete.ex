defmodule Bonfire.Social.BulkDelete do
  @moduledoc """
  Deletes many of a user's activities at once, selected with the same filters as a feed.

  `selection_filters/3` is the only place that builds the filters, so a preview of them as a feed, `count/3` and `page/4` all agree on what gets deleted. `delete_activity/3` deletes one selected activity through the checked function for its verb.

  Two scopes exist. `:own`: the subject is the current user, and only verbs in the allowlist are selected. `:remote`: an instance admin prunes old remote posts that nobody local cares about, and nothing is sent to other instances.
  """
  use Bonfire.Common.Utils
  import Untangle

  alias Bonfire.Social.FeedFilters
  alias Bonfire.Social.FeedLoader
  alias Bonfire.Social.Objects

  # the verbs `delete_activity/3` knows how to undo
  # a reply is its own verb in the feed, though it is a create of an object too
  @activity_types_allowed [:create, :reply]

  @default_page_size 100
  @default_remote_older_than_days 180

  # what the `:remote` scope keeps unless the admin changes it: only public posts, and nothing a local person liked, took part in a thread of, or follows the author of
  @remote_defaults %{
    exclude_interacted: [:local],
    exclude_threads: [:local],
    exclude_followed_by: [:local]
  }

  @doc """
  Builds the filters that select what a bulk delete touches: `{:ok, %FeedFilters{}}`, or `{:error, _}`.

  For the `:own` scope the subject is forced to `current_user`, whatever `filters` say, and `activity_types` is intersected with the allowed verbs (`[:create, :reply]`, or all of them if none are asked for). A request for only other verbs, or filters that do not validate, is an error.

  The feed's default exclusions are cleared, so that e.g. replies are selected too, but messages stay out.

  For the `:remote` scope (old copies of other instances' posts), `current_user` must be allowed to delete on the instance (`can?(user, :delete, :instance)`, the check `Objects.delete/2` makes), else it is an error. The filters are then forced to `origin: [:remote]` (a submitted list of instances narrows it to them; a `:local` entry is an error, so the selection cannot widen to local posts), `activity_types: [:create]`, a remote object (`objects: [:remote]`, a second safety net judging the object's own `Peered` row, at the cost of one probe per row; a submitted `objects` is replaced), a remote creator (`creators: [:remote]`, a safety net: the object needs a `Created` row whose creator has a `Peered` row, so a local object that landed in a remote bucket, or one with no `Created` row, is never selected; a `creators` in `filters` is replaced, `exclude_creators` still narrows), `visibility: [:public]` (only the public buckets, so no DMs, followers-only or custom-boundary posts; a submitted `visibility` is replaced), and, as defaults only (see `remote_defaults/0`), the keep rules for what locals care about (`exclude_interacted`, `exclude_threads`, `exclude_followed_by`, each `[:local]`). A default applies when the key is absent from `filters`; a submitted value is kept, and an empty list switches that rule off. `time_limit_before` defaults to config `[Bonfire.Social.BulkDelete, :remote_older_than_days]` (180, see `remote_older_than_days/0`; separate from the ActivityPub pruner's own `remote_post_retention_days`) when not given. Other filters (object types, time range, hashtags, specific instances...) only narrow what is selected.

  Limitations: switching a keep rule off widens what is deleted, up to a post a local person liked, took part in a thread of, or follows the author of, and the deletion cannot be undone. Still forced for `:remote`, whatever `filters` say: `origin` (remote only), `activity_types: [:create]`, `creators: [:remote]`, `objects: [:remote]` and `visibility: [:public]` (so custom-boundary posts cannot be pruned). Only `:own` and `:remote` are supported, and `current_user` must be a user (not just an id). A remote DM is never selected (it is written to its addressee's inbox only), and neither is a boost or a like (only `:create`). For the rows or the number selected, use `page/4` or `count/3` rather than loading with these filters directly, which would not set the sort and cursor that `page/4` needs.
  """
  def selection_filters(:own, current_user, filters) do
    with {:ok, user_id} <- user_id(current_user),
         {:ok, filters} <- FeedFilters.validate(filters),
         {:ok, activity_types} <- allowed_activity_types(filters) do
      {:ok,
       %{
         filters
         | subjects: [user_id],
           activity_types: activity_types,
           exclude_activity_types: [],
           exclude_object_types: [],
           # each activity is its own row, or a feed would show several replies to one post as one
           show_objects_only_once: false
       }}
    end
  end

  def selection_filters(:remote, current_user, filters) do
    with {:ok, _user_id} <- user_id(current_user),
         :ok <- may_prune_remote?(current_user),
         {:ok, filters} <- FeedFilters.validate(filters),
         {:ok, origin} <- remote_origin(filters.origin) do
      {:ok,
       %{
         filters
         | origin: origin,
           activity_types: [:create],
           exclude_activity_types: [],
           exclude_object_types: [],
           creators: [:remote],
           objects: [:remote],
           visibility: [:public],
           time_limit_before: filters.time_limit_before || remote_older_than_days(),
           show_objects_only_once: false
       }
       |> put_defaults(@remote_defaults)}
    end
  end

  @doc "The keep rules that `selection_filters(:remote, ...)` applies when `filters` leave a key out: `%{exclude_interacted: [:local], exclude_threads: [:local], exclude_followed_by: [:local]}`. An empty list (the editor's \"Nobody\") is not left out: it switches that rule off. `visibility` is not here: it is always forced to `[:public]`."
  def remote_defaults, do: @remote_defaults

  # a key only gets its default when it was left out (nil); `[]` is an explicit "off"
  defp put_defaults(filters, defaults) do
    Enum.reduce(defaults, filters, fn {key, default}, acc ->
      if Map.get(acc, key) == nil, do: Map.put(acc, key, default), else: acc
    end)
  end

  def selection_filters(scope, _current_user, _filters),
    do: error(scope, "Unsupported bulk delete scope")

  # no origin, `:remote` or `:all` is every remote instance; a list of instances narrows to them; `:local` is refused, so a caller cannot widen the selection to local posts
  defp remote_origin(origin) do
    origin = List.wrap(origin)
    named = Enum.map(origin, &to_string/1)

    if "local" in named do
      error(origin, "Only remote instances may be picked to prune")
    else
      case Enum.reject(origin, &(to_string(&1) in ["remote", "all", "any"])) do
        [] -> {:ok, [:remote]}
        instances -> {:ok, instances}
      end
    end
  end

  # the same check `Objects.delete/2` makes for anyone who is not the author
  defp may_prune_remote?(current_user) do
    if Bonfire.Boundaries.can?(current_user, :delete, :instance) == true,
      do: :ok,
      else: error(current_user, "Only an instance admin may prune remote content")
  end

  @doc "The age in days that the `:remote` scope selects older than when `time_limit_before` is not given: config `[Bonfire.Social.BulkDelete, :remote_older_than_days]`, default #{@default_remote_older_than_days} (6 months). Limitations: it is separate from the ActivityPub pruner's own `remote_post_retention_days`, so changing one does not change the other."
  def remote_older_than_days,
    do: Config.get([__MODULE__, :remote_older_than_days], @default_remote_older_than_days)

  @doc """
  The number of activities `selection_filters/3` selects, or `{:error, _}` if the filters are refused.

  Limitations: it counts with `FeedLoader.count/2`, so it is as expensive as the feed query itself, and it counts activities, not distinct objects.
  """
  def count(scope, current_user, filters) do
    with {:ok, filters} <- selection_filters(scope, current_user, filters) do
      # prepared as `feed_filtered/3` does, so that e.g. `object_types` become the table ids the query filters on
      {filters, opts} =
        FeedLoader.prepare_filters_and_opts(filters, [], current_user: current_user)

      FeedLoader.count(filters, opts)
    end
  end

  @doc """
  One page of the activities to delete, oldest first: `{:ok, %{edges: rows, page_info: page_info}}`. Each row is a feed row, so its activity, with the verb and object preloaded, is `row.activity`.

  Options: `:limit` (the page size, default #{@default_page_size}, or config `[Bonfire.Social.BulkDelete, :page_size]`) and `:after` (the `page_info.end_cursor` of the previous page, which is `nil` on the last page). Deleting the rows of a page does not disturb the cursor of the next, so a caller may delete as it pages.

  Limitations: each page is read with the current user's permissions, so activities the user may not see are not paged. An alternative that shows the same rows newest first is the preview: `FeedLoader.feed_filtered(:custom, filters, current_user: user)` on `selection_filters/3`.
  """
  def page(scope, current_user, filters, opts \\ []) do
    with {:ok, filters} <- selection_filters(scope, current_user, filters) do
      paginate = [
        limit: opts[:limit] || page_size(),
        cursor_fields: [id: :asc],
        fetch_cursor_value_fun: &Bonfire.Social.Activities.fetch_cursor_value_fun/2
      ]

      paginate = if opts[:after], do: Keyword.put(paginate, :after, opts[:after]), else: paginate

      {:ok,
       FeedLoader.feed_filtered(
         :custom,
         %{filters | sort_by: :date_created, sort_order: :asc},
         current_user: current_user,
         preload: [:with_object, :with_verb],
         paginate: paginate
       )}
    end
  end

  @doc """
  Queues a `Bonfire.Social.BulkDeleteWorker` job that deletes what `selection_filters/3` selects: `{:ok, job}`, or `{:error, _}` (and nothing queued) when the scope or the filters are refused, so the job never starts with filters it would have to drop.

  Options: `:federate` (default `true`): when `false`, the deletions are not sent to other instances. It makes no difference for `:remote`, which never sends anything, as the posts are other instances' own.

  Limitations: only `:own` and `:remote` are supported; the filters are stored in the job as given and checked again when it runs, so what is deleted is what matches then, not what matched now. The user is not asked to confirm: the caller must do that. To delete one object right away, use `Bonfire.Social.Objects.delete/2`.
  """
  def enqueue(scope, current_user, filters, opts \\ []) do
    with {:ok, _selection} <- selection_filters(scope, current_user, filters),
         {:ok, user_id} <- user_id(current_user) do
      %{
        # names the job on the status page, which lists and cancels jobs by their op
        "op" => "bulk_delete",
        "scope" => to_string(scope),
        "user_id" => user_id,
        "filters" => stored_filters(filters),
        "federate" => opts[:federate] != false
      }
      |> Bonfire.Social.BulkDeleteWorker.new()
      |> Bonfire.Common.TestInstanceRepo.oban_insert()
    end
  end

  @doc "The filters as a job or a signed link stores them: what the user asked for, with nothing the filters default to. An empty list is dropped, except for the keys of `remote_defaults/0`, where it means \"off\" and dropping it would bring the default back. Limitations: for those keys `[]` is stored for the `:own` scope too, where it changes nothing."
  def stored_filters(%{__struct__: _} = filters),
    do: filters |> Map.from_struct() |> stored_filters()

  def stored_filters(filters) when is_map(filters) do
    off_keys = Map.keys(@remote_defaults)

    filters
    |> Enum.reject(fn {k, v} ->
      v in [nil, %{}] or (v == [] and to_atom_key(k) not in off_keys)
    end)
    |> Map.new()
  end

  def stored_filters(filters), do: filters |> Map.new() |> stored_filters()

  defp to_atom_key(key) when is_atom(key), do: key
  defp to_atom_key(key) when is_binary(key), do: maybe_to_atom(key)
  defp to_atom_key(key), do: key

  @doc """
  Deletes the object of one selected activity, checking that `current_user` may.

  Takes a row of `page/4` (or the activity inside it). The `:scope` option (default `:own`) says whose activities are deleted: for `:own` the activity's subject must be `current_user`; for `:remote` it is not checked, as `selection_filters/3` only selects other instances' posts, and `current_user` must be allowed to delete on the instance. `current_user` is required. Other `opts` (such as `skip_federation: true`) are passed to the delete. For a `:create` or `:reply` activity it calls `Bonfire.Social.Objects.delete/2`, which checks the `:delete` permission, and there is no way to skip that check.

  Limitations: a verb with no entry here (anything but `:create` and `:reply`) returns `{:error, _}`, and the activity needs its `:verb` and `:object` loaded (as `page/4` gives them). To delete an object outside a bulk run, call `Bonfire.Social.Objects.delete/2` directly.
  """
  def delete_activity(activity, current_user, opts \\ [])

  def delete_activity(row, current_user, opts) do
    # a feed row wraps its activity (`row.activity`), which holds the subject, verb and object
    activity = e(row, :activity, nil) || row

    {scope, opts} = Keyword.pop(to_options(opts), :scope, :own)

    with {:ok, user_id} <- user_id(current_user),
         :ok <- may_delete_activity?(scope, activity, current_user, user_id) do
      do_delete_activity(verb(activity), activity, current_user, opts)
    end
  end

  defp may_delete_activity?(:own, activity, _current_user, user_id),
    do: own_activity?(activity, user_id)

  # `Objects.delete/2` then checks the permission once more, for each object
  defp may_delete_activity?(:remote, _activity, current_user, _user_id),
    do: may_prune_remote?(current_user)

  defp may_delete_activity?(scope, _activity, _current_user, _user_id),
    do: error(scope, "Unsupported bulk delete scope")

  defp page_size, do: Config.get([__MODULE__, :page_size], @default_page_size)

  defp do_delete_activity(verb, activity, current_user, opts) when verb in [:create, :reply] do
    case e(activity, :object, nil) do
      %{id: _} = object ->
        Objects.delete(object, Keyword.put(to_options(opts), :current_user, current_user))

      _ ->
        error(activity, "The activity has no loaded object to delete")
    end
  end

  defp do_delete_activity(verb, _activity, _current_user, _opts),
    do: error(verb, "Bulk delete does not support this verb yet")

  defp verb(activity) do
    case e(activity, :verb, :verb, nil) do
      verb when is_binary(verb) -> verb |> String.downcase() |> maybe_to_atom()
      verb -> verb
    end
  end

  defp own_activity?(activity, user_id) do
    if e(activity, :subject_id, nil) == user_id,
      do: :ok,
      else: error(activity, "Not your activity")
  end

  defp user_id(current_user) do
    case current_user && Enums.id(current_user) do
      id when is_binary(id) -> {:ok, id}
      _ -> error(current_user, "A current user is required")
    end
  end

  # no verbs asked for means all the allowed ones
  defp allowed_activity_types(filters) do
    case List.wrap(filters.activity_types) |> Enum.map(&maybe_to_atom/1) do
      [] ->
        {:ok, @activity_types_allowed}

      asked ->
        case Enum.filter(asked, &(&1 in @activity_types_allowed)) do
          [] -> error(asked, "None of these activity types can be bulk deleted")
          allowed -> {:ok, allowed}
        end
    end
  end
end
