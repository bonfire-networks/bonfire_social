defmodule Bonfire.Social.Import.Subscriptions do
  @moduledoc """
  The links people keep in sync (`Bonfire.Social.Import.Subscription`): saving one when an import from a link asks for it, and finding a person's.
  """
  use Bonfire.Common.Repo
  use Bonfire.Common.E
  import Bonfire.Common.Enums, only: [id: 1]

  alias Bonfire.Social.Import.Subscription

  # the interval when the source doesn't say how often its link changes: daily, in minutes
  @default_interval 24 * 60

  @doc """
  Saves `user`'s subscription to `attrs.link` (or updates the one they have, so the same link is never subscribed twice by the same person). `link` is the link as it was pasted, and what the subscription is listed under, with its `name` (what the first source staged it as, such as a calendar's title; kept at the top of the saved data as `"name"`, and none when the source gave none; `sync/1` updates it). Each source it is imported with is one of its `sources` (see `sources/1`): `source` (the import source's key), `source_link` (the link that source staged, such as the feed a pasted page links; `link` when not given), `keys` and `options` (what was picked), `stage_options`, and `etag` and `last_modified` (the headers the source's link answered with). Subscribing again with the same `source` and `source_link` replaces that source's entry, and with another one adds it. `interval` is in minutes, else `refresh_minutes` as the source's feed gives it, else a day.

  It is next due after one interval. Returns `{:ok, subscription}`.

  `scope: :instance_wide` keeps the link for the whole instance (kept as `"scope"`): `sync/1` imports it for the instance, while `user` (its owner, an admin) may still block for the instance. It is found by `list_instance_wide/0`, never by the owner's `list/1` or `get_by_link/2`, and an admin keeping a link the instance already keeps updates that one subscription, whoever owns it. Only the caller checks that `user` may do this (`Bonfire.Common.Import.import_staged/3` does).

  Limitations: finding the same link is a JSON lookup narrowed by owner (or by scope, for the instance), with no index; the link is compared as given, so the same feed under two spellings is two subscriptions. The first source's `source`, `keys`, `options`, `stage_options`, `etag` and `last_modified` are also kept at the top of the saved data, as they were before a subscription could have several sources; a reader should use `sources/1`.
  """
  def subscribe(user, %{link: link} = attrs) when is_binary(link) do
    interval = attrs[:interval] || attrs[:refresh_minutes] || @default_interval

    entry = %{
      "source" => to_string(attrs[:source]),
      "link" => attrs[:source_link] || link,
      "keys" => Enum.map(List.wrap(attrs[:keys]), &to_string/1),
      "options" => Map.new(attrs[:options] || %{}, fn {k, v} -> {to_string(k), v} end),
      "stage_options" =>
        Map.new(attrs[:stage_options] || %{}, fn {k, v} -> {to_string(k), v} end),
      "etag" => attrs[:etag],
      "last_modified" => attrs[:last_modified]
    }

    instance_wide? = attrs[:scope] == :instance_wide

    existing =
      if instance_wide?, do: get_instance_wide_by_link(link), else: get_by_link(user, link)

    sources =
      case existing do
        nil -> [entry]
        existing -> put_source(sources(existing), entry)
      end

    info =
      %{"link" => link, "interval" => interval, "sources" => sources}
      |> Map.merge(if instance_wide?, do: %{"scope" => "instance_wide"}, else: %{})
      |> mirror_first(sources)
      |> put_name(attrs[:name], existing)

    case existing do
      nil ->
        %{
          created: %{creator_id: id(user)},
          time_span: %{has_beginning: due_in(interval)},
          extra_info: %{info: info}
        }
        |> Subscription.changeset()
        |> repo().insert()

      existing ->
        update_info(existing, info)
    end
    |> tap(fn
      {:ok, subscription} -> reschedule_tick(subscription)
      _ -> nil
    end)
  end

  # the name of the first source, kept at the top of the data; one that was saved stays when a later source adds none or another
  defp put_name(info, name, existing) when is_binary(name) and name != "" do
    if existing && data(existing)["name"], do: info, else: Map.put(info, "name", name)
  end

  defp put_name(info, _name, _existing), do: info

  @source_keys ~w(source link keys options stage_options etag last_modified)

  @doc """
  What a subscription imports: a list of `%{"source", "link", "keys", "options", "stage_options", "etag", "last_modified"}`, one per source, each fetched from its own `link` (which is not the subscription's own link when a pasted page led to a feed).

  A subscription saved before it could have several is read as one, from the same keys at the top of its data.
  """
  def sources(subscription) do
    info = data(subscription)

    case info["sources"] do
      [_ | _] = sources -> sources
      _ -> [Map.take(info, @source_keys)]
    end
  end

  defp put_source(sources, %{"source" => source, "link" => link} = entry) do
    if Enum.any?(sources, &(&1["source"] == source and &1["link"] == link)),
      do:
        Enum.map(sources, &if(&1["source"] == source and &1["link"] == link, do: entry, else: &1)),
      else: sources ++ [entry]
  end

  # the first source's fields at the top of the data too, where they were kept before a subscription could have several sources
  defp mirror_first(info, [first | _]), do: Map.merge(info, Map.delete(first, "link"))

  # the tick wakes when the subscription is next due, not one smallest interval later
  defp reschedule_tick(subscription) do
    with %DateTime{} = at <-
           e(repo().preload(subscription, :time_span), :time_span, :has_beginning, nil) do
      Bonfire.Common.ObanTick.reschedule(Bonfire.Social.Import.SubscriptionsTick, at)
    end
  end

  @doc """
  Changes how often a subscription is fetched, to `minutes` (kept as given, raised to `min_interval/0` when the next fetch is set), and sets the next fetch one interval from now. Returns the subscription as it is now.

  Limitation: it does not check that `subscription` is the caller's, so the caller must (`list/1` and `get_by_link/2` give only a person's own).
  """
  def set_interval(subscription, minutes) when is_integer(minutes) and minutes > 0 do
    with {:ok, _} <- update_info(subscription, %{"interval" => minutes}),
         {:ok, _} <-
           subscription.time_span
           |> Bonfire.Data.Time.TimeSpan.changeset(%{has_beginning: due_in(minutes)})
           |> repo().update() do
      subscription = get(subscription.id)
      reschedule_tick(subscription)
      {:ok, subscription}
    end
  end

  @doc """
  Makes a subscription due now and wakes the tick (`Bonfire.Social.Import.SubscriptionsTick`), which queues its sync in the background. Returns `{:ok, subscription}`. Nothing is fetched here.

  Limitations: the sync runs when the tick job and then the sync job get their turn in the queue, not at once; it does not check that `subscription` is the caller's, so the caller must (`list/1` and `get_by_link/2` give only a person's own); a subscription already waiting or running is not queued twice.
  """
  def sync_now(subscription) do
    now = DateTime.utc_now()

    with {:ok, _} <-
           subscription.time_span
           |> Bonfire.Data.Time.TimeSpan.changeset(%{has_beginning: now})
           |> repo().update() do
      subscription = get(subscription.id)
      reschedule_tick(subscription)
      {:ok, subscription}
    end
  end

  @doc """
  Stops keeping a link in sync: removes the subscription. What was imported from it stays, and is no longer updated or hidden by a sync.

  Limitation: like `set_interval/2`, it does not check whose it is.
  """
  def stop(subscription) do
    repo().delete_all(from(p in Needle.Pointer, where: p.id == ^subscription.id))
    :ok
  end

  @doc "How many things came in from the subscription's link for its owner, counted by what they record of where they came from (`imported_from` in their `extra_info`, as an event of `Bonfire.Gatherings.Import.ICal` does)."
  def imported_count(subscription) do
    # what came in from the pasted link, or from the link of any of its sources
    links =
      Enum.uniq([data(subscription)["link"] | Enum.map(sources(subscription), & &1["link"])])

    owner_id = e(subscription, :created, :creator_id, nil)

    from(x in Bonfire.Data.Identity.ExtraInfo,
      join: c in Bonfire.Data.Social.Created,
      on: c.id == x.id,
      where:
        c.creator_id == ^owner_id and
          fragment("?->>'imported_from'", x.info) in type(^links, {:array, :string})
    )
    |> repo().aggregate(:count)
  end

  @doc "The subscription with this id, or nil."
  def get(id) when is_binary(id), do: Subscription |> repo().get(id) |> preload()
  def get(_), do: nil

  @doc "The subscriptions that are due to be fetched: those whose next fetch time has come."
  def due do
    now = DateTime.utc_now()

    from(s in Subscription,
      join: t in assoc(s, :time_span),
      where: t.has_beginning <= ^now
    )
    |> repo().all()
  end

  @doc """
  The shortest interval in use, in minutes, with none shorter than `min_interval/0`, or nil with no subscription. The tick waits this long.

  Limitation: it reads every subscription's interval from its JSON, with no index.
  """
  def smallest_interval do
    from(s in Subscription,
      join: x in assoc(s, :extra_info),
      select: min(fragment("(?->>'interval')::integer", x.info))
    )
    |> repo().one()
    |> case do
      nil -> nil
      minutes -> max(minutes, min_interval())
    end
  end

  @doc "The shortest time between two fetches of a link, in minutes: `[Bonfire.Social.Import.Subscriptions, :min_interval]` (a duration in milliseconds, an hour by default). An interval below it, as a feed's own may be, is raised to it when the next fetch is set."
  def min_interval do
    ms = Bonfire.Common.Config.get([__MODULE__, :min_interval], to_timeout(hour: 1))
    max(div(ms, 60_000), 1)
  end

  @doc """
  Fetches each source of a subscription again, from the link that source staged (see `sources/1`; the pasted page is not fetched again), and imports what changed, as its owner: the new items are imported, the ones the source says changed are updated (the source reads `sync: true` in `materialize/3`), and the source's `sync_gone/3`, if it has one, hides what left the link.

  Each link is asked with the `ETag` and `Last-Modified` it last gave, and `{:ok, :not_modified}` is returned when all answer `304 Not Modified`, changing nothing. Otherwise it returns `{:ok, staged}` (the fresh staging, whose `dir` holds the queued jobs' files), or with several sources `{:ok, [staged]}`, one for each that gave a file. Either way, and when the fetch fails (`{:error, reason}`), the subscription is next due after its interval, and its last fetched time is set.

  A subscription kept for the instance (see `subscribe/2`) is imported for the instance. Once its owner may no longer block for the instance, nothing is fetched or imported, and `{:error, :not_permitted}` is returned, while its next due and last fetched times still move on, so it is not tried again at every tick.

  Limitations: a feed with several keys (`keys`) is imported for them all in one go; the subscription's saved options are those of the first import; it does not queue itself, a worker calls it; a subscription kept for the instance stops syncing when its owner is no longer an admin, even when other admins remain, until one of them keeps the link again.
  """
  def sync(subscription) do
    info = data(subscription)
    owner_id = e(subscription, :created, :creator_id, nil)
    sources = sources(subscription)
    instance_wide? = info["scope"] == "instance_wide"

    results =
      case Bonfire.Me.Users.by_id(owner_id) do
        {:ok, owner} ->
          if instance_wide? and Bonfire.Boundaries.can?(owner, :block, :instance) != true do
            Enum.map(sources, fn _ -> {:error, :not_permitted} end)
          else
            # the importing source reads the owner's settings
            owner = repo().maybe_preload(owner, :settings)
            scope = if instance_wide?, do: [scope: :instance_wide], else: []
            Enum.map(sources, &sync_source(owner, subscription, &1, scope))
          end

        other ->
          Enum.map(sources, fn _ -> other end)
      end

    record_fetch(subscription, info, Enum.zip(sources, results))

    case Enum.filter(results, &match?({:ok, %{}}, &1)) do
      [] ->
        # nothing changed, or nothing could be fetched
        if Enum.all?(results, &(&1 == :not_modified)),
          do: {:ok, :not_modified},
          else: Enum.find(results, &match?({:error, _}, &1)) || hd(results)

      [only] when length(results) == 1 ->
        only

      fresh ->
        for {:error, reason} <- results,
            do: warn(reason, "A source of a kept link could not be fetched")

        {:ok, Enum.map(fresh, fn {:ok, staged} -> staged end)}
    end
  end

  # one source of the subscription, from its own link, with the headers it last gave
  defp sync_source(owner, subscription, entry, scope) do
    with source when not is_nil(source) <- Bonfire.Common.Import.archive_source(entry["source"]),
         {:ok, staged} <-
           Bonfire.Common.Import.stage_archive(
             entry["source"],
             {:url, entry["link"]},
             [headers: conditional_headers(entry)] ++ stage_options(entry)
           ) do
      if staged == :not_modified,
        do: staged,
        else: import_changes(owner, source, subscription, entry, staged, scope)
    else
      nil -> {:error, "This kind of import isn't available any more"}
      other -> other
    end
  end

  defp import_changes(owner, source, subscription, info, staged, scope) do
    keys = Enum.map(info["keys"] || [], &String.to_existing_atom/1)
    options = Enum.map(info["options"] || %{}, fn {k, v} -> {String.to_existing_atom(k), v} end)
    importable = for %{importable?: true, key: key} <- staged.items, do: key
    picked = Enum.filter(keys, &(&1 in importable))

    # what the feed lists, however much of it there is to import
    if picked != [] do
      Bonfire.Common.Import.import_staged(
        owner,
        staged,
        [only: picked, sync: true] ++ options ++ scope
      )
    end

    if function_exported?(source, :sync_gone, 3),
      do: source.sync_gone(subscription, staged, current_user: owner)

    {:ok, staged}
  end

  # the extra fields the link was staged with (eg. a booking site), as the source's `stage_link/2` takes them
  defp stage_options(info),
    do: Enum.map(info["stage_options"] || %{}, fn {k, v} -> {String.to_existing_atom(k), v} end)

  defp conditional_headers(info) do
    Enum.reject(
      [{"if-none-match", info["etag"]}, {"if-modified-since", info["last_modified"]}],
      fn {_k, v} -> is_nil(v) end
    )
  end

  # the validators of a fetch that gave a file replace the old ones; the next fetch is one interval from now
  defp record_fetch(subscription, info, fetched) do
    # `fetched` is each source's entry with what its fetch gave
    sources =
      for {entry, result} <- fetched do
        case result do
          {:ok, %{} = staged} ->
            Map.merge(entry, %{"etag" => staged[:etag], "last_modified" => staged[:last_modified]})

          _ ->
            entry
        end
      end

    # the first source's fresh name replaces the saved one when it differs
    info =
      case fetched do
        [{_entry, {:ok, %{name: name}}} | _] when is_binary(name) and name != "" ->
          Map.put(info, "name", name)

        _ ->
          info
      end

    {:ok, _} =
      subscription.extra_info
      |> Bonfire.Data.Identity.ExtraInfo.changeset(%{
        info:
          info
          |> Map.put("sources", sources)
          |> mirror_first(sources)
          |> Map.put("last_fetched", DateTime.to_iso8601(DateTime.utc_now()))
      })
      |> repo().update()

    {:ok, _} =
      subscription.time_span
      |> Bonfire.Data.Time.TimeSpan.changeset(%{
        has_beginning: due_in(info["interval"] || @default_interval)
      })
      |> repo().update()
  end

  @doc "The person's subscription to `link`, or nil."
  def get_by_link(user, link) when is_binary(link) do
    user
    |> query()
    |> where([_s, x, _c], fragment("?->>'link'", x.info) == ^link)
    |> repo().one()
    |> preload()
  end

  @doc "The person's own subscriptions, newest first, leaving out those they keep for the instance (see `list_instance_wide/0`)."
  def list(user) do
    user
    |> query()
    |> order_by([s], desc: s.id)
    |> repo().all()
    |> preload()
  end

  @doc """
  The subscriptions kept for the whole instance (see `subscribe/2`), newest first, whichever admin keeps each.

  Limitation: it does not check that the caller may block for the instance, so the caller must.
  """
  def list_instance_wide do
    instance_wide_query()
    |> order_by([s], desc: s.id)
    |> repo().all()
    |> preload()
  end

  defp get_instance_wide_by_link(link) do
    instance_wide_query()
    |> where([_s, x], fragment("?->>'link'", x.info) == ^link)
    |> repo().one()
    |> preload()
  end

  @doc "What a subscription holds, as the map it keeps in `extra_info`, with string keys."
  def data(subscription), do: e(subscription, :extra_info, :info, nil) || %{}

  defp query(user) do
    from(s in Subscription,
      join: x in assoc(s, :extra_info),
      join: c in assoc(s, :created),
      where: c.creator_id == ^id(user) and is_nil(fragment("?->>'scope'", x.info))
    )
  end

  defp instance_wide_query do
    from(s in Subscription,
      join: x in assoc(s, :extra_info),
      where: fragment("?->>'scope'", x.info) == "instance_wide"
    )
  end

  defp preload(nil), do: nil

  defp preload(subscriptions),
    do: repo().maybe_preload(subscriptions, [:extra_info, :created, :time_span])

  defp update_info(subscription, info) do
    extra_info = subscription.extra_info
    merged = Map.merge(data(subscription), info)

    with {:ok, _} <-
           extra_info
           |> Bonfire.Data.Identity.ExtraInfo.changeset(%{info: merged})
           |> repo().update() do
      {:ok, get(subscription.id) || subscription}
    end
  end

  defp due_in(minutes),
    do: DateTime.add(DateTime.utc_now(), max(minutes, min_interval()) * 60, :second)
end
