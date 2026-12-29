defmodule Bonfire.Social.FeedLoader do
  @moduledoc """
  Determines the appropriate filters, joins, and/or preloads for feed queries based.

  Entrypoint for `Bonfire.Social.Feeds` and `Bonfire.Social.FeedActivities`, and `Bonfire.Social.Activities`.
  """

  use Arrows
  use Untangle
  use Bonfire.Common.E
  use Bonfire.Common.Localise
  use Bonfire.Common.Repo
  import Bonfire.Common.Utils
  use Bonfire.Common.Config
  use Bonfire.Common.Settings
  alias Bonfire.Common.Cache
  alias Bonfire.Common.Enums
  alias Bonfire.Common.Types
  alias Bonfire.Data.Social.Message
  alias Bonfire.Social
  alias Bonfire.Social.Activities
  alias Bonfire.Social.Feeds
  alias Bonfire.Social.FeedActivities
  alias Bonfire.Social.FeedFilters
  alias Bonfire.Social.Objects
  alias Bonfire.Social.Threads

  # which verbs aggregate comes from the notification categories now (`aggregated_verb_ids/0`)
  # @like_verb_id "11KES1ND1CATEAM11DAPPR0VA1"
  # the feeds whose scope is a set of buckets, and so can be told by `visibility` instead
  @bucket_feed_names [
    :custom,
    :explore,
    :local,
    :remote,
    :public,
    :local_instance_only,
    :custom_boundaries
  ]

  @boost_verb_id "300ST0R0RANN0VCEANACT1V1TY"
  @reply_verb_id "71TCREAT1NGA11NKEDRESP0NSE"

  # ==== START OF CODE TO REFACTOR ====
  def prepare_feed_filters(preset \\ nil, feed_name, opts) do
    with {:ok, _preset, filters} <- prepare_feed_preset_and_filters(preset, feed_name, opts) do
      {:ok, filters}
    end
  end

  def prepare_feed_preset_and_filters(preset \\ nil, feed_name, opts)

  def prepare_feed_preset_and_filters(%{} = preset, filters, opts) do
    prepare_feed_preset_and_filters({:ok, preset}, filters, opts)
  end

  def prepare_feed_preset_and_filters(preset, feed_name, opts)
      when (not is_nil(feed_name) and is_atom(feed_name)) or is_binary(feed_name) do
    prepare_feed_preset_and_filters(preset, %{feed_name: feed_name}, opts)
  end

  def prepare_feed_preset_and_filters(
        preset_tuple,
        %{feed_name: feed_name} = custom_filters,
        opts
      )
      when (not is_nil(feed_name) and is_atom(feed_name)) or is_binary(feed_name) or
             is_tuple(preset_tuple) do
    opts =
      to_options(opts)
      |> debug("opts with data for parameters")

    case (preset_tuple ||
            Bonfire.Social.Feeds.feed_preset_if_permitted(feed_name, opts))
         |> debug("feed_definition") do
      {:ok, %{parameterized: %{} = parameters, filters: preset_filters} = preset} ->
        preset_filters
        |> merge_feed_filters(custom_filters, opts[:feed_filters])
        |> keep_saved_feed_name(preset)
        |> parameterize_filters(parameters, opts)
        |> merge_some_defaults(opts)
        |> debug("merged feed_filters")
        # after merging, so types the caller asked for are visible and outrank the preference. A no-op for every feed but notifications
        |> Bonfire.Social.Notifications.exclude_hidden_categories(opts)
        |> Bonfire.Social.Notifications.exclude_hidden_audiences(opts)
        |> FeedFilters.validate()
        |> debug("validated & parameterized feed_filters")
        ~> {:ok, preset, ...}

      {:ok, %{filters: preset_filters} = preset} ->
        preset_filters
        |> merge_feed_filters(custom_filters, opts[:feed_filters])
        |> keep_saved_feed_name(preset)
        |> merge_some_defaults(opts)
        |> debug("merged feed_filters")
        |> Bonfire.Social.Notifications.exclude_hidden_categories(opts)
        |> Bonfire.Social.Notifications.exclude_hidden_audiences(opts)
        |> FeedFilters.validate()
        |> debug("validated feed_filters")
        ~> {:ok, preset, ...}

      {:error, :not_found} ->
        prepare_feed_preset_and_filters(nil, custom_filters |> Map.put(:feed_name, nil), opts)

      {:error, e} ->
        {:error, e}

      e ->
        error(e, "Could not find a preset feed")
    end
  end

  def prepare_feed_preset_and_filters(preset, %{feed_name: nil} = custom_filters, opts) do
    opts = to_options(opts)
    debug(custom_filters, "custom filters")

    custom_filters
    |> merge_feed_filters(opts[:feed_filters])
    |> merge_some_defaults(opts)
    |> debug("merged feed_filters")
    |> FeedFilters.validate()
    |> debug("validated custom feed_filters")
    ~> {:ok, preset, ...}
  end

  @doc """
  Gets a feed based on filters and options.

  ## Parameters
  - `name_or_filters` - A map of filter parameters (see `FeedFilters` for the list of supported filters) or a feed name atom/string if no other filters are needed
  - `opts` - Options that aren't filter-related

  ## Examples

      iex> %{edges: _, page_info: %Paginator.PageInfo{}} = feed(:explore)

      iex> %{edges: _, page_info: %Paginator.PageInfo{}} = feed(%{feed_name: :explore})

      > feed("feed123", [])
      %{edges: [%{activity: %{}}], page_info: %Paginator.PageInfo{}}

  """
  @spec feed(map() | atom() | String.t(), Keyword.t()) :: map()
  def feed(feed_name, %{feed_name: feed_name} = filters, opts) when is_list(opts) do
    feed(filters, opts)
  end

  # filters already prepared from a saved feed name the feed it was saved from, which stays the source: the saved feed is passed on as the preset instead of replacing that name
  def feed(feed_name, %FeedFilters{feed_name: source} = filters, opts)
      when is_list(opts) and (is_atom(feed_name) or is_binary(feed_name)) and
             is_atom(source) and not is_nil(source) and source != :custom and
             not is_nil(feed_name) do
    case Bonfire.Social.Feeds.feed_preset_if_permitted(feed_name, opts) do
      {:ok, %{} = preset} ->
        if preset[:built_in] == true,
          do: feed(Map.put(filters, :feed_name, feed_name), opts),
          else: feed(filters, Keyword.put_new(opts, :feed_preset, preset))

      _ ->
        feed(Map.put(filters, :feed_name, feed_name), opts)
    end
  end

  def feed(feed_name, filters, opts) when is_list(opts) do
    filters = if is_map(filters), do: filters, else: Map.new(filters)
    feed(Map.put(filters, :feed_name, feed_name), opts)
  end

  def feed(name_or_filters \\ nil, opts \\ [])

  def feed(:curated, opts) do
    Bonfire.Social.Pins.list_instance_pins_activities(opts)
  end

  # def feed(:likes, opts) do
  #   # TODO: refactor to use `feed_filtered` like any others rather than delegating to the context
  #   Bonfire.Social.Likes.list_my(opts)
  #   # |> debug()
  # end

  # def feed(:bookmarks, opts) do
  #   # TODO: refactor to use `feed_filtered` like any others rather than delegating to the context
  #   Bonfire.Social.Bookmarks.list_my(opts)
  #   # |> debug()
  # end

  # def feed(:flags, opts) do
  #   # TODO: refactor to use `feed_filtered` like any others rather than delegating to the context
  #   Bonfire.Social.Flags.list_preloaded(opts ++ [include_flags: :mediate])
  # end

  def feed(%FeedFilters{} = filters, opts) when is_list(opts) do
    preset =
      opts[:feed_preset] ||
        case Bonfire.Social.Feeds.feed_preset_if_permitted(filters, opts) do
          {:ok, preset} -> preset
          _ -> %{}
        end
        |> debug("using preset from opts or looked up from filters")

    if preset[:cache] && !opts[:loading_cached_preset] do
      cached_preset_feed(filters, preset, opts)
    else
      feed_from_filters(filters, Keyword.put(opts, :feed_preset, preset))
    end
  end

  def feed(%{} = filters, opts) when is_list(opts) do
    feed_name =
      filters[:feed_name]
      |> debug("feed_name")

    with {:ok, preset} <- Bonfire.Social.Feeds.feed_preset_if_permitted(filters, opts),
         {:ok, %FeedFilters{} = filters} <- prepare_feed_filters(preset, filters, opts) do
      feed(filters, Keyword.put(opts, :feed_preset, preset))
    else
      {:error, :not_found} when is_nil(feed_name) or feed_name == :custom ->
        filters
        |> Map.put(:feed_name, nil)
        |> prepare_feed_filters(opts)
        ~> feed(opts)

      # {:error, %Ecto.Changeset{} = cs} ->
      #   warn(filters, "Invalid filters")
      #   error(cs, "Could not validate feed filters")

      {:error, e} ->
        {:error, e}

      e ->
        err(e, "Could not find a preset for `#{feed_name}` or could not prepare filters")
        # feed(%{feed_name: nil}, opts)
    end
  end

  def feed([feed_name], opts)
      when ((not is_nil(feed_name) and is_atom(feed_name)) or is_binary(feed_name)) and
             is_list(opts),
      do: feed(feed_name, opts)

  def feed({feed_name, feed_id_or_ids}, opts)
      when is_atom(feed_name) and not is_nil(feed_name) and is_list(opts) do
    # Merge all filters with feed_name
    filters =
      if is_map(feed_id_or_ids) do
        Map.put(feed_id_or_ids, :feed_name, feed_name)
      else
        %{feed_name: feed_name}
      end

    feed(filters, opts)
  end

  def feed(feed_name, opts)
      when ((not is_nil(feed_name) and is_atom(feed_name)) or is_binary(feed_name)) and
             is_list(opts) do
    feed(%{feed_name: feed_name}, opts)
  end

  def feed(custom_filters, opts)
      when (is_list(custom_filters) or is_map(custom_filters) or is_nil(custom_filters)) and
             is_list(opts) do
    # debug(custom_filters)
    Enum.into(custom_filters || %{}, %{feed_name: default_feed_name(opts)})
    |> feed(opts)
  end

  # A preset with `cache: true` (eg. `trending`, whose ranking can't use an index) is served from a cached list of its ranked, preloaded entries, as the cached widgets are: one list for guests and one for everyone signed in, each loaded as that circle (`Circles.query_as_circle/1`), so nobody's restricted posts reach anyone else, and the cards drop what each viewer may not see when they render. The list holds `cached_preset_pages` pages (clamped to 1..50); a page is a slice of it, and the cursor is the position of the next one. A refresh replaces the list, so someone paging across it may see a few posts again or miss a few.
  defp cached_preset_feed(filters, preset, opts) do
    {circle, as_circle_opts} = Bonfire.Boundaries.Circles.query_as_circle(current_user(opts))
    paginate = opts[:paginate] || []
    limit = e(paginate, :limit, nil) || opts[:limit] || Config.get(:default_pagination_limit, 20)

    pages =
      Config.get([__MODULE__, :cached_preset_pages], 10)
      |> Types.maybe_to_integer(10)
      |> max(1)
      |> min(50)

    entries =
      Cache.maybe_apply_cached(
        &load_cached_preset_entries/3,
        [filters, preset, as_circle_opts ++ [paginate: [limit: limit * pages]]],
        # the filters are in the key: a caller may ask for another window, or the instance for another origin
        cache_key:
          "feed_preset:#{filters.feed_name}:#{circle}:#{limit}:#{pages}:#{:erlang.phash2(filters)}",
        cache: opts[:cache],
        expire: Config.get([__MODULE__, :cached_preset_ttl], to_timeout(minute: 15)),
        # the list is loaded inside the page's process (eg. a dashboard widget), so a load that raises (eg. a query that timed out) gives an empty page, and its failure is kept for a few minutes instead of every page load waiting out the same query again
        guard: true,
        fallback: [],
        # when the list expires, everyone who asks meanwhile waits for one query instead of each running it
        single_flight: true
      )
      # `cache: :reset` only removes the list, and returns that removal's result
      |> then(&if(is_list(&1), do: &1, else: []))

    position = cached_preset_position(e(paginate, :after, nil) || opts[:after])
    next = position + limit

    %{
      edges: Enum.slice(entries, position, limit),
      page_info: %{
        start_cursor: if(position > 0, do: cached_preset_cursor(position)),
        end_cursor: if(next < length(entries), do: cached_preset_cursor(next))
      }
    }
  end

  defp load_cached_preset_entries(filters, preset, opts) do
    case feed_from_filters(
           filters,
           opts ++
             [
               feed_preset: preset,
               loading_cached_preset: true,
               # loaded as a circle, not a user, so no viewer for `Activities` to match subjects against
               skip_err: true
             ]
         ) do
      %{edges: edges} when is_list(edges) -> edges
      _ -> []
    end
  end

  defp cached_preset_cursor(position), do: "position:#{position}"

  defp cached_preset_position("position:" <> position),
    do: Types.maybe_to_integer(position, 0) |> max(0)

  defp cached_preset_position(_), do: 0

  defp feed_from_filters(%FeedFilters{} = filters, opts) do
    with preset <- opts[:feed_preset] || %{},
         # NOTE: we're not calling prepare_feed_filters/3 here because they must have already been prepared/validated since we're getting a FeedFilters struct
         {filters, opts} <-
           prepare_filters_and_opts(filters, preset[:opts] || [], opts)
           |> debug("prepared filters and opts") do
      case preset[:base_query_fun] || opts[:base_query_fun] do
        fun when is_function(fun, 0) ->
          fun.()
          |> repo().maybe_filter_out_future_ulids(opts)

        fun when is_function(fun, 1) ->
          fun.(opts)
          |> repo().maybe_filter_out_future_ulids(opts)

        _ ->
          filters[:feed_name] || preset[:filters][:feed_name]
      end
      |> feed_filtered(with_runtime_filters(filters, opts), opts)
    else
      e ->
        error(e, "Could not process pre-prepared filters")
        # feed(%{feed_name: nil}, opts)
    end
  end

  @doc """
  Fetches a feed (with SQL-level preloads from the preset) and then runs postloads on the already-loaded edges via `Activities.activity_preloads/3`. This hits the object branch of `activity_preloads`, which applies `filter_by_keywords` and any other in-memory postprocessing.

  Preloads and postloads default to those derived from the preset filters via `contextual_preloads_from_filters/2`. Pass `preload:` or `postload:` opts to override.
  """
  def feed_postloaded(feed_name, opts \\ []) do
    with {:ok, _preset, filters} <- prepare_feed_preset_and_filters(feed_name, opts) do
      preload = opts[:preload] || contextual_preloads_from_filters(filters, :query)
      postload = opts[:postload] || contextual_preloads_from_filters(filters, :post)

      opts_with_preload = Keyword.put(opts, :preload, preload)

      case feed(feed_name, opts_with_preload) do
        %{edges: edges} = result ->
          Map.put(
            result,
            :edges,
            Activities.activity_preloads(edges, postload, opts_with_preload)
          )

        other ->
          other
      end
    end
  end

  # def feed(%{id: feed_id}, opts), do: feed(feed_id, opts)

  # def feed(%{feed_publishes: _} = feed_for, _) do
  #   repo().maybe_preload(feed_for, [feed_publishes: [activity: [:verb, :object, subject_user: [:profile, :character]]]]) |> Map.get(:feed_publishes)
  # end

  #  TODO
  # def feed(:media, opts) do
  #   feed(
  #     {:media, :all},
  #     opts
  #   )
  # end
  # def feed({:media, type}, opts) do
  #   opts =
  #     opts
  #     |> Keyword.merge(
  #       # per_media_type: type, # TODO for filtering different types of media
  #       preload: List.wrap(e(opts, :preload, [])) ++ [:per_media]
  #     )

  #   feed(:explore, opts)
  # end

  # Filters a page worked out for its reader (eg. the outboxes of the groups they joined) go in `opts[:runtime_filters]`: they scope the query only, and never reach the filters handed back to the caller, so saving a feed can't keep them. Only the keys given are merged, not the defaults validation fills in
  defp with_runtime_filters(filters, opts) do
    case opts[:runtime_filters] do
      %{} = runtime when runtime != %{} ->
        case FeedFilters.validate(runtime) do
          {:ok, validated} ->
            keys = Enum.map(Map.keys(runtime), &Types.maybe_to_atom/1)
            Map.merge(filters, Map.take(Map.from_struct(validated), keys))

          e ->
            error(e, "Invalid runtime filters, ignored")
            filters
        end

      _ ->
        filters
    end
  end

  # A saved feed's filters name the feed it was saved from, which stays the query's source: the saved feed's own name, merged in by the caller, is only how it was looked up. Built-in presets keep the caller's name, as some name another feed in their filters (eg. `my_requests`, whose filters say `:notifications`)
  defp keep_saved_feed_name(filters, %{built_in: true}), do: filters

  defp keep_saved_feed_name(filters, %{filters: preset_filters}) do
    case e(preset_filters, :feed_name, nil) do
      name when is_atom(name) and not is_nil(name) and name != :custom ->
        Map.put(filters, :feed_name, name)

      _ ->
        filters
    end
  end

  defp keep_saved_feed_name(filters, _preset), do: filters

  defp merge_some_defaults(filters, opts) do
    # Saved default sorting is suspended along with its settings control.
    # current_user = current_user(opts)

    filters
    |> Map.put(
      :sort_by,
      e(filters, :sort_by, nil) || e(filters, "sort_by", nil) || opts[:sort_by]
      # || Settings.get([Bonfire.UI.Social.FeedLive, :sort_by], nil,
      #   current_user: current_user,
      #   name: l("Default Sort Order"),
      #   description: l("Default sorting order for feeds.")
      # )
    )
    |> then(fn filters ->
      asked = e(filters, :time_limit, nil) || e(filters, "time_limit", nil) || opts[:time_limit]

      Map.put(
        filters,
        :time_limit,
        (asked || default_time_limit(filters, opts))
        |> maybe_clamp_sort_window(filters, opts, is_nil(asked))
      )
    end)
    |> debug("set sort_by and time_limit")
  end

  @metric_sorts [:popularity_score, :like_count, :boost_count, :reply_count, :object_count]

  # a feed of media aggregates every activity in its window, boundary checks included, so a popularity or count sort on one gets a short default window when none was asked for (not the instance's, which may be a year), and one asked for is kept up to `max_sort_window_days`, with none or a wider one cut to it (`unbounded_sort: true` skips this, eg. for benchmarks). A date sort pages by media id, so it keeps the window it was asked for
  defp maybe_clamp_sort_window(time_limit, filters, opts, not_asked?) do
    sort_by = filters[:sort_by] || opts[:sort_by]

    if media_metric_sort?(filters, sort_by) and !opts[:unbounded_sort] do
      max = max_sort_window_days()
      days = Types.maybe_to_integer(time_limit, nil)

      cond do
        not_asked? -> default_media_sort_window_days()
        days in [nil, 0] or days > max -> max
        true -> time_limit
      end
    else
      maybe_clamp_popularity_window(time_limit, sort_by, opts)
    end
  end

  defp media_metric_sort?(filters, sort_by) do
    is_list(e(filters, :media_types, nil)) and e(filters, :media_types, nil) != [] and
      (sort_by in @metric_sorts or sort_by in Enum.map(@metric_sorts, &to_string/1))
  end

  @doc "The time window (in days) a popularity or count sort of media gets when none was asked for (the aggregate reads every activity in it)."
  def default_media_sort_window_days,
    do: Config.get([__MODULE__, :default_media_sort_window_days], 7)

  # the popularity score is computed over three joins, so no index can give its order: without a window Postgres scores every post in the instance, so no window means the max one (`unbounded_sort: true` skips this, eg. for benchmarks)
  defp maybe_clamp_popularity_window(time_limit, sort_by, opts)
       when time_limit in [0, "0"] and sort_by in [:popularity_score, "popularity_score"] do
    if opts[:unbounded_sort] do
      time_limit
    else
      max = max_sort_window_days()
      warn(max, "A popularity sort needs a time window, so using the max (in days)")
      max
    end
  end

  defp maybe_clamp_popularity_window(time_limit, _sort_by, _opts), do: time_limit

  @doc "The widest time window (in days) a popularity-sorted feed gets: asked for none, it gets this, so the UI offers nothing older once there."
  def max_sort_window_days, do: Config.get([__MODULE__, :max_sort_window_days], 30)

  # the window is about when things were published, so with a Happening filter (when they happen: eg. an event announced long ago that is still to come) there is none, unless one is asked for
  defp default_time_limit(filters, opts) do
    if Enum.any?(
         [:time_span, :happening_from, :happening_until],
         &(not is_nil(e(filters, &1, nil)) or not is_nil(e(filters, to_string(&1), nil)))
       ),
       do: 0,
       else: default_time_limit(opts)
  end

  @doc "How many days back a feed goes when no time limit is asked for (0 for all time): the viewer's choice in `opts`, else the instance's, else 30."
  def default_time_limit(opts \\ []) do
    Settings.declare_and_get(
      [
        category: :discussions_feeds,
        order: 1,
        name: l("Feed time limit"),
        description:
          l("How far back feeds go by default (can always change in the feed controls options)"),
        scopes: [:user, :instance],
        type: {:enum, [1, 7, 30, 365, 0]},
        labels: %{
          1 => l("Day"),
          7 => l("Week"),
          30 => l("Month"),
          365 => l("Year"),
          0 => l("All time")
        }
      ],
      [Bonfire.UI.Social.FeedLive, :time_limit],
      30,
      opts
    )
  end

  defp merge_feed_filters(nil, feed_filters), do: feed_filters
  defp merge_feed_filters(custom_filters, nil), do: custom_filters

  defp merge_feed_filters(custom_filters, feed_filters) do
    # Enums.merge_to_struct(FeedFilters, custom_filters, opts[:feed_filters] || %{})
    Enums.merge_as_map(
      Enums.filter_empty_enum(feed_filters, true) |> Map.new() |> debug("m0"),
      Enums.filter_empty_enum(custom_filters, true) |> Map.new() |> debug("m1")
    )
    |> debug("m2")
  end

  # a preset's filters can already be a `%FeedFilters{}`, which `FeedFilters.validate/1` takes as checked, so the caller's filters merged into it (eg. `sort_by: "like_count"` from a URL) would reach the query uncast. Cast them onto the preset instead. Keys the schema doesn't have (eg. `:by`, which `parameterize_filters/3` reads), `feed_name` (which `FeedFilters.changeset/2` handles apart) and values that fail to cast are merged as they are, as before
  defp merge_feed_filters(%FeedFilters{} = preset_filters, custom_filters, feed_filters) do
    custom_filters =
      merge_feed_filters(filters_as_params(custom_filters), filters_as_params(feed_filters)) ||
        %{}

    # a feed named by a string (eg. from a URL) is the same feed as its atom: the name picks the feed's own rows in `feed_filtered_page/3`, which only an atom does, and `FeedFilters.validate/1` takes this struct as already cast
    custom_filters =
      case custom_filters do
        %{feed_name: name} when is_binary(name) ->
          Map.put(custom_filters, :feed_name, Types.maybe_to_atom(name))

        _ ->
          custom_filters
      end

    changeset = FeedFilters.changeset(preset_filters, Map.drop(custom_filters, [:feed_name]))

    if changeset.errors != [], do: warn(changeset.errors, "Could not cast some feed filters")

    cast_fields = FeedFilters.supported_filters() -- [:feed_name | Keyword.keys(changeset.errors)]

    Enums.merge_as_map(
      Ecto.Changeset.apply_changes(changeset),
      Map.drop(custom_filters, cast_fields)
    )
    |> debug("m3")
  end

  # TODO: optimise
  defp merge_feed_filters(preset_filters, custom_filters, feed_filters) do
    # Enums.merge_to_struct(FeedFilters, preset_filters, merge_feed_filters(custom_filters, feed_filters) |> debug("m1"))
    Enums.merge_as_map(
      preset_filters,
      merge_feed_filters(custom_filters, feed_filters)
    )
    |> debug("m3")
  end

  # `Ecto.Changeset.cast/4` takes no struct. Filters can be a `%FeedFilters{}`, also one with keys merged in that it doesn't have (eg. `:by`), which `Map.delete/2` handles where `Map.from_struct/1` would not; any other struct isn't filters
  defp filters_as_params(%{__struct__: FeedFilters} = filters),
    do: Map.delete(filters, :__struct__)

  defp filters_as_params(%{__struct__: other}) do
    warn(other, "Ignored a struct given as feed filters")
    %{}
  end

  defp filters_as_params(filters), do: filters

  def skip_verbs_default,
    do:
      Bonfire.Common.Config.get([Bonfire.Social.Feeds, :skip_verbs], [:flag, :message],
        name: l("Feeds"),
        description: l("Verbs to exclude by default")
      )

  def skip_types_default,
    do:
      Bonfire.Common.Config.get([Bonfire.Social.Feeds, :skip_types], [Message],
        name: l("Feeds"),
        description: l("Object types to exclude by default")
      )

  @doc """
  A page of a feed: named, by feed id(s), or from a query, with its filters.

  Given `paginate: [before: cursor]` (and no `after`), it returns the page just newer than the cursor, the one nearest it, still in reverse-chronological order: it queries ascending `after` the cursor and reverses the page. The paginator's own `before` reverses the ORDER BY but not the dedup's `DISTINCT ON (activity.id DESC)`, which would return the newest page instead of the adjacent one. Ascending keeps DISTINCT and ORDER BY aligned so the index scan stops at the limit, same as a normal "load more". Continue toward the newest activity with `page_info.start_cursor`.
  """
  def feed_filtered(source, filters, opts) do
    case opts[:paginate] do
      paginate when is_list(paginate) ->
        before = paginate[:before]

        if is_binary(before) and before != "" and is_nil(paginate[:after]),
          do: feed_newer_than(source, filters, before, paginate, opts),
          else: feed_filtered_page(source, filters, opts)

      _ ->
        feed_filtered_page(source, filters, opts)
    end
  end

  defp feed_newer_than(source, filters, cursor, paginate, opts) do
    filters =
      filters
      |> Map.put(:sort_by, :date_created)
      |> Map.put(:sort_order, :asc)

    paginate =
      paginate
      |> Keyword.take([:limit])
      |> Keyword.merge(
        after: cursor,
        cursor_fields: [id: :asc],
        fetch_cursor_value_fun: &Activities.fetch_cursor_value_fun/2
      )

    case feed_filtered_page(
           source,
           filters,
           opts
           |> Keyword.put(:paginate, paginate)
           # |> Keyword.put(:newer_than_id, cursor) # only fed `maybe_query_newer_than/3`, see below
         ) do
      %{edges: edges, page_info: page_info} = page when is_list(edges) ->
        # ascending page: its last entry is the newest, so `end_cursor` (nil once exhausted) is where to continue
        %{
          page
          | edges: Enum.reverse(edges),
            page_info: Map.put(page_info, :start_cursor, e(page_info, :end_cursor, nil))
        }

      other ->
        other
    end
  end

  defp feed_filtered_page(feed_name, filters, opts)
       when is_atom(feed_name) and not is_nil(feed_name) do
    debug(feed_name, "Starting feed with name")

    # a bucket feed (or a custom one) with a `visibility` is scoped by that filter alone (see `apply_visibility/3`), not by the buckets its name stands for
    {feed_ids, opts} =
      if feed_name in @bucket_feed_names and e(filters, :visibility, nil) not in [nil, []],
        do: {nil, opts},
        else: feed_ids_and_opts(feed_name, opts)

    debug(feed_ids, "feed_ids_and_opts")

    # Fall back to filters.feed_ids or opts[:feed_ids] when the named feed didn't resolve to any IDs
    # (e.g. preset names like :recent_discussions are not registered named feeds, but a caller may still want to scope the preset to specific feed_ids — like a group's outbox)
    feed_ids = feed_ids || e(filters, :feed_ids, nil) || opts[:feed_ids]

    feed_filtered_page(feed_ids, filters, opts)
  end

  defp feed_filtered_page({feed_name, feed_id_or_ids}, filters, opts)
       when is_atom(feed_name) and not is_nil(feed_name) and
              (is_binary(feed_id_or_ids) or is_list(feed_id_or_ids)) do
    {feed_ids, opts} =
      feed_ids_and_opts({feed_name, feed_id_or_ids}, opts)
      |> debug("feed_ids_and_opts")

    feed_filtered_page(feed_ids, filters, opts)
  end

  defp feed_filtered_page({feed_name, nil}, filters, opts) do
    feed_filtered_page(feed_name, filters, opts)
  end

  defp feed_filtered_page({feed_name, feed_name_again}, filters, opts)
       when is_atom(feed_name) and not is_nil(feed_name) and is_atom(feed_name_again) do
    feed_filtered_page(feed_name, filters, opts)
  end

  # def feed_filtered(
  #       _feed,
  #       %Bonfire.Social.FeedFilters{base_query_fun: base_query_fun} = filters,
  #       opts
  #     )
  #     when is_function(base_query_fun) do
  #   feed_filtered(base_query_fun.(), filters, opts)
  # end

  defp feed_filtered_page(%Ecto.Query{} = custom_query, filters, opts) do
    # opts = to_feed_options(filters, opts)

    custom_query
    |> proload([:activity])
    |> query_extras(filters, opts)
    |> debug("feed query before pagination/boundaries")
    |> paginate_and_boundarise_feed(filters, opts)
    |> prepare_feed(filters, opts)
  end

  defp feed_filtered_page({feed_name, %{} = extra_filters}, filters, opts) do
    feed_filtered_page(feed_name, Map.merge(filters, extra_filters), opts)
  end

  defp feed_filtered_page(id_or_ids, filters, opts)
       when is_binary(id_or_ids) or (is_list(id_or_ids) and id_or_ids != []) do
    if Keyword.keyword?(id_or_ids) do
      id_or_ids
      |> debug("id_or_idsss")
      |> feed_name_or_default(opts)
      |> debug("kkkk")
      |> feed_filtered_page(filters, opts)
    else
      debug(opts, "feed_opts for #{id_or_ids}")

      Types.uid_or_uids(id_or_ids)
      |> do_feed(filters, opts)
    end
  end

  defp feed_filtered_page(
         nil,
         %Bonfire.Social.FeedFilters{feed_name: {:notifications, _} = feed_name} = filters,
         opts
       )
       when not is_nil(feed_name) do
    feed_filtered_page(feed_name, filters, opts)
  end

  # no feed name (a `:custom` or filters-only call with no matching preset): scope by the filters' feed_ids, the same fallback named feeds use above
  defp feed_filtered_page(nil, %{feed_ids: [_ | _] = feed_ids} = filters, opts) do
    feed_filtered_page(feed_ids, filters, opts)
  end

  # TODO: delete, shadowed by the first `feed_filtered_page` clause (any atom feed name), so `:custom` goes through the named-feed lookup and then the `other` clause below, which builds the same query
  # defp feed_filtered_page(:custom, filters, opts) do
  #   # For custom feeds, directly use the filters without looking up presets
  #   query_extras(filters, opts)
  #   |> debug("feed query before pagination/boundaries")
  #   |> paginate_and_boundarise_feed(filters, opts)
  #   |> prepare_feed(filters, opts)
  # end

  defp feed_filtered_page(other, filters, opts) do
    debug(other, "Not a DB-based feed to query, defaulting to explore? with any provided filters")
    debug(filters, "provided filters")
    # raise e
    query_extras(filters, opts)
    |> debug("feed query before pagination/boundaries")
    |> paginate_and_boundarise_feed(filters, opts)
    |> prepare_feed(filters, opts)
  end

  @doc """
  Returns a page of feed activities (reverse chronological) + pagination metadata

  TODO: consolidate with `feed/2`?

  ## Examples

      iex> %{edges: _, page_info: %{}} = feed_paginated([], [])

      iex> query = Ecto.Query.from(f in Bonfire.Data.Social.FeedPublish)
      iex> %{edges: _, page_info: %{}} = feed_paginated([], base_query: query)

  """
  def feed_paginated(filters \\ %{}, opts \\ []) do
    opts = to_options(opts)
    filters = Map.new(filters)

    do_query(filters, opts, opts[:base_query] || default_query(opts))
    |> debug("feed query before pagination/boundaries")
    |> paginate_and_boundarise_feed(filters, opts)

    # |> prepare_feed(filters, opts)
  end

  @doc """
  Returns paginated results for the given query.

  ## Examples

      > feed_many_paginated(query, opts)
      %{edges: edges, page_info: page_info}
  """
  def feed_many_paginated(query, filters, opts) do
    opts = prepare_opts_for_pagination(query, filters, opts)
    query |> repo().many_maybe_paginated(opts[:paginate] || opts, opts)
  end

  defp prepare_opts_for_pagination(_query, filters, opts) do
    opts = to_options(opts)
    # read before the opts below are rebuilt from the pagination opts only
    per_media? = :per_media in List.wrap(opts[:preload])

    deferred_join_multiply_limit = opts[:deferred_join_multiply_limit]

    if is_integer(deferred_join_multiply_limit) and
         deferred_join_multiply_limit > 1 do
      # NOTE: widen the window only. Setting `deferred_join_offset` here (it belongs to `paginate_and_boundarise_feed_deferred_fallback`) offsets an already cursor-filtered subquery, dropping the `2 * limit` activities after the cursor, and LoadMoreLive sends `multiply_limit` with every load_more, so every page left a hole in the feed (issue #2245).
      Keyword.merge(repo().pagination_opts(opts),
        deferred_join_multiply_limit: deferred_join_multiply_limit
      )
      |> debug("widen the deferred join window from the get-go")
    else
      opts
    end
    |> put_pagination_order_opts(filters, per_media?)
    |> debug("prepared opts for pagination")
  end

  # The cursor fields matching the feed's ORDER BY go in the top-level opts and, when a caller passes `paginate:` (e.g. load more's cursor), in there too: Paginator then reads only that list for the outer query, while the deferred inner query reads the full opts, and both must encode and decode the same cursor. Thread-deduped feeds override the caller's cursor fields, because callers derive them from `sort_by` alone (feeds_live_handler) and don't know the feed is thread-deduped. For other feeds the caller's win (e.g. `feed_newer_than/5` pages ascending by id). The caller's `after`/`before`/`limit` always apply.
  defp put_pagination_order_opts(opts, filters, per_media?) do
    {order_opts, override_callers?} =
      cond do
        # media feeds page a Media-rooted aggregate, which activity cursor fields don't fit
        per_media? ->
          {Bonfire.Social.Media.pagination_opts(filters[:sort_by], filters[:sort_order]), true}

        order_threads_by_latest_activity?(filters) ->
          {Threads.latest_activity_pagination_opts(), true}

        e(filters, :dedup_by_thread, nil) ->
          {Activities.order_pagination_opts(filters[:sort_by], filters[:sort_order]), true}

        true ->
          {Activities.order_pagination_opts(filters[:sort_by], filters[:sort_order]), false}
      end

    opts = Keyword.merge(opts, order_opts)

    opts
    |> put_paginate_order_opts(order_opts, override_callers?)
    |> check_cursors()
  end

  # A cursor that can't be decoded, or that was made for other fields than the feed pages by (eg. a crawler making one up or reusing one from another feed), is refused here as a bad request, before any query is built, so it costs no feed query. Not dropped for the first page: a crawler would get a whole feed for its made-up cursor.
  # A caller's own `paginate:` cursor fields (eg. events paging by start date) are kept for its pages while the top-level opts get the feed's, so a cursor fits if it matches either: a made-up or foreign one matches neither.
  defp check_cursors(opts) do
    paginate =
      case opts[:paginate] do
        paginate when is_list(paginate) -> paginate
        %{} = paginate -> Map.to_list(paginate)
        _ -> []
      end

    cursor_fields_sets =
      Enum.uniq([paginate[:cursor_fields] || opts[:cursor_fields], opts[:cursor_fields]])

    check_cursors(opts, cursor_fields_sets)
    check_cursors(paginate, cursor_fields_sets)

    opts
  end

  defp check_cursors(opts, cursor_fields_sets) do
    Bonfire.Common.Repo.refuse_bad_cursors(opts, cursor_fields_sets)
  end

  defp put_paginate_order_opts(opts, order_opts, override_callers?) do
    case opts[:paginate] do
      paginate when is_list(paginate) ->
        Keyword.put(
          opts,
          :paginate,
          if(override_callers?,
            do: Keyword.merge(paginate, order_opts),
            else: Keyword.merge(order_opts, paginate)
          )
        )

      %{} = paginate ->
        order_opts = Map.new(order_opts)

        Keyword.put(
          opts,
          :paginate,
          if(override_callers?,
            do: Map.merge(paginate, order_opts),
            else: Map.merge(order_opts, paginate)
          )
        )

      _ ->
        opts
    end
  end

  # Runs a feed's page query as an unnamed statement, so Postgres parses and plans it for its values on every run (the cost: a few ms of planning each time). As a named statement it can switch to a generic plan, which can't see the `feed_id = ANY($n)` list or the LIMIT, so it reads and sorts every publish of every listed feed, and times out. The option also reaches the preload queries Ecto runs for that page. Limit: feed-shaped queries run outside `paginate_and_boundarise_feed/3` still use named statements.
  # Takes the same pagination opts as `repo().many_maybe_paginated(query, opts[:paginate] || opts, opts)`, which has no way to pass options on to `Repo.all`.
  defp paginate_page_query(query, opts) do
    pagination_opts =
      case opts[:paginate] do
        paginate when is_list(paginate) or is_map(paginate) -> paginate
        _ -> opts
      end

    repo().many_paginated(
      query,
      pagination_opts,
      Keyword.put(repo().default_repo_opts(), :prepare, :unnamed)
    )
  end

  @decorate time()
  defp paginate_and_boundarise_feed(query, filters, opts) do
    # query = maybe_query_newer_than(query, filters, opts) # no longer needed, see below
    per_media? = :per_media in List.wrap(opts[:preload])

    opts =
      prepare_opts_for_pagination(query, filters, opts)
      |> Keyword.put(
        :query_with_deferred_join,
        # Disable deferred join when using :per_media preload as it needs to filter in the main query
        # Respect explicit `false` (unlike `||` which treats false as falsy)
        # Thread dedup uses the deferred join too: the inner LIMIT tells Postgres it has one page of candidates, so boundaries and preloads probe them by primary key whatever the size of the instance
        # if e(filters, :dedup_by_thread, nil) ||
        #      Keyword.get(opts, :query_with_deferred_join) == false do
        if Keyword.get(opts, :query_with_deferred_join) == false do
          false
        else
          Keyword.get_lazy(opts, :query_with_deferred_join, fn ->
            Config.get([Bonfire.Social.Feeds, :query_with_deferred_join], true,
              name: l("Use Deferred Joins"),
              description: l("Technical setting for query performance optimization.")
            )
          end)
        end
      )
      |> debug("pagination opts")

    #   time_limit = e((filters), :time_limit, nil)

    # opts =
    #   opts
    #   |> Keyword.put_new(
    #     :infinite_pages,
    #     opts[:query_with_deferred_join] || (is_integer(time_limit) and
    #     time_limit != 0)
    #   )
    #   |> debug("prepared opts")

    case opts[:return] do
      :explain ->
        (maybe_prepare_per_media_query(query, filters, opts) ||
           maybe_prepare_and_boundarise_feed_deferred_query(query, filters, opts) ||
           paginate_and_boundarise_feed_non_deferred_query(query, filters, opts))
        |> Ecto.Adapters.SQL.explain(repo(), :all, ...,
          analyze: true,
          verbose: false,
          costs: true,
          timing: true,
          summary: true,
          format: :text
        )
        |> IO.puts()

        throw("Explanation printed.")

      :stream ->
        repo().many_stream(query, Social.maybe_set_pre_execute_fn(opts))

      _ when per_media? ->
        paginate_per_media_feed(query, filters, opts)

      _ ->
        # deferred_opts =
        #   opts
        #   |> Keyword.put(
        #     :infinite_pages,
        #     true
        #     # !!Settings.get([:ui, :infinite_scroll], :preload, opts)
        #   )

        # NOTE: `infinite_pages = true` tells Paginator to always give us an `after` cursor, needed with deferred join since there may be more activities available than those that the join window is allowing Paginator to see

        with %Ecto.Query{} = deferred_query <-
               maybe_prepare_per_media_query(query, filters, opts) ||
                 maybe_prepare_and_boundarise_feed_deferred_query(query, filters, opts),
             %{edges: []} = empty_page when per_media? != true <-
               paginate_page_query(deferred_query, opts) do
          {candidates, window} = deferred_window(deferred_query)

          if window_reached_end?(candidates, window) do
            debug("empty results in deferred join, and nothing left to read after it")
            empty_page
          else
            debug("empty results in deferred join, trying pagination to next window")
            # WIP: Try paginating to the next window of results if the initial one is empty
            paginate_and_boundarise_feed_deferred_fallback(
              query,
              filters,
              opts,
              (opts[:deferred_join_offset] || 0) + window
            )
          end
        else
          nil ->
            debug("deferred join is not enabled")

            paginate_and_boundarise_feed_non_deferred_query(query, filters, opts)
            |> paginate_page_query(opts)

          %Ecto.Query{} = query ->
            query

          result ->
            debug("we got results")

            result
        end
    end
  end

  # The window of candidates a deferred page query reads: its inner query (before boundaries), and how many ids that can hold.
  defp deferred_window(%Ecto.Query{joins: joins}) do
    # Ecto keeps a joined subquery as the `from` of a query
    %{source: %Ecto.Query{from: %{source: %Ecto.SubQuery{query: inner_query}}} = candidates} =
      Enum.find(joins, &(&1.as == :deferred_join_subquery))

    %{limit: %{params: [{window, _type}]}} = inner_query

    {candidates, window}
  end

  # Whether a window of candidates had fewer than it can hold, so there are none beyond it and a wider search can't find more. It matters most for an app polling for newer posts when there are none: the last fallback has no window, and Postgres overestimates the rows of an id range that ends past the newest one (it can't interpolate between uuids), so it joined whole tables and timed out.
  # Costs one query, which counts the window's ids.
  defp window_reached_end?(candidates, window) do
    repo().aggregate(
      candidates,
      :count,
      Keyword.put(repo().default_repo_opts(), :prepare, :unnamed)
    ) < window
  end

  # A date-sorted media page reads the activities of its newest candidate media only (see `Bonfire.Social.Media.candidate_media_ids_query/3`), and some of those may have none to show (out of the time window, not visible, not in the feed). A page that comes up short (Paginator gives no `end_cursor` for it, so the feed would end) is read again from the same cursor with twice as many candidates, until the page fills or no media remain beyond them.
  defp paginate_per_media_feed(query, filters, opts) do
    with %Ecto.Query{} = media_query <- maybe_prepare_per_media_query(query, filters, opts) do
      case paginate_page_query(media_query, opts) do
        %{page_info: page_info} = page ->
          if is_nil(e(page_info, :end_cursor, nil)) and
               Bonfire.Social.Media.more_candidate_media?(filters, opts) do
            paginate_per_media_feed(
              query,
              filters,
              Keyword.put(
                opts,
                :per_media_multiply_limit,
                2 * Bonfire.Social.Media.per_media_multiply_limit(opts)
              )
            )
          else
            page
          end

        other ->
          other
      end
    end
  end

  # Disabled: Paginator used to write the cursor bound as `id > cursor OR id IS NULL`, which can't be an index condition, so newer pages scanned the whole history below the cursor (2574 ms vs 15 ms on prod, 29 October 2026). This added a plain `id > cursor` bound on top (not for thread-deduped feeds, which page by latest activity). Paginator now writes plain bounds for every cursor field not listed in `cursor_fields_nullable`, `feed_newer_than/5`'s `[id: :asc]` included, so this repeats what it does.
  # defp maybe_query_newer_than(query, %{dedup_by_thread: true}, _opts), do: query
  #
  # defp maybe_query_newer_than(query, _filters, opts) do
  #   cursor = opts[:newer_than_id]
  #
  #   if Types.is_ulid?(cursor),
  #     do: where(query, [m], m.id > ^cursor),
  #     else: query
  # end

  defp maybe_prepare_and_boundarise_feed_deferred_query(query, filters, opts) do
    # tries to speed up queries by applying filters (incl. pagination) in a deferred join before boundarising and extra joins/preloads

    if Keyword.get(opts, :query_with_deferred_join) do
      if Enum.any?(query.joins, &(&1.as == :deferred_join_subquery)),
        do: throw("Feed query already deferred")

      initial_query =
        query
        # |> debug()
        |> apply_dedup_strategy(filters, opts)
        # # WIP: For show_objects_only_once apply dedup on the outer query; inner uses normal activity.id distinct
        # |> then(
        #   if filters[:show_objects_only_once] != false and not filters[:dedup_by_thread],
        #     do: &make_distinct_by_activity_id(&1, filters[:sort_by], filters[:sort_order], opts),
        #     else: &apply_dedup_strategy(&1, filters, opts)
        # )
        |> FeedActivities.query_order(
          filters[:sort_by],
          filters[:sort_order],
          :id,
          opts[:with_pins?]
        )
        # the outer query only gets what this inner query picked, so it needs no filter of its own
        |> Activities.query_only_counted(filters[:sort_by])
        |> repo().build_deferred_inner_subquery(
          filters,
          Keyword.put(
            opts,
            :deferred_join_multiply_limit,
            max(opts[:deferred_join_multiply_limit] || 2, 6)
          )
        )

      # |> debug("deferred subquery")

      # thread dedup roots the outer query on Pointer, like `make_distinct_by_activity_id_subquery`: a FeedPublish root returns one row per feed the entry was published to, and its outer query only orders, so nothing would collapse them
      # a sort other than by id is rooted on the pointer too: one row per activity, and the inner query already picked them, so the outer needs no dedup of its own (a semi-join repeating the inner query made Postgres join every activity with its preloads before filtering to the page's candidates)
      # and so is a feed whose own query doesn't read `FeedPublish` (eg. bookmarks, which are published to no feed): joined to `FeedPublish`, its page would always be empty
      pointer_rooted? = !activity_id_sort?(filters[:sort_by]) or !feed_publish_rooted?(query)

      if(e(filters, :dedup_by_thread, nil) || pointer_rooted?,
        do: default_query(opts),
        else: FeedActivities.base_query(opts)
      )
      |> default_or_filtered_query(opts)
      |> join(:inner, [fp], ^initial_query, on: [id: fp.id], as: :deferred_join_subquery)
      # NOTE: deduping needs to come before preloads as it may create a subquery.
      |> then(
        cond do
          # For thread dedup the outer query only needs ordering (inner already picked one entry per thread).
          e(filters, :dedup_by_thread, nil) ->
            &maybe_order_threads_by_latest_activity(&1, filters)

          pointer_rooted? ->
            & &1

          true ->
            &apply_dedup_strategy(&1, filters, opts)
        end
      )
      |> Activities.activity_preloads(
        opts[:preload],
        opts
      )
      |> FeedActivities.query_order(
        filters[:sort_by],
        filters[:sort_order],
        :id,
        opts[:with_pins?]
      )
      |> Activities.as_permitted_for(opts)
      |> debug("query with deferred join")
    end
  end

  defp feed_publish_rooted?(%Ecto.Query{from: %{source: {_table, schema}}}),
    do: schema == FeedActivities.feed_activities_schema()

  defp feed_publish_rooted?(_query), do: false

  defp maybe_prepare_per_media_query(initial_query, filters, opts) do
    # tries to speed up queries by applying filters (incl. pagination) in a deferred join before boundarising and extra joins/preloads
    if :per_media in List.wrap(opts[:preload]) do
      if Enum.any?(initial_query.joins, &(&1.as == :per_media_qualifying_fa)),
        do: throw("Feed query already deferred")

      sort_by = filters[:sort_by] || opts[:sort_by]
      sort_order = filters[:sort_order] || opts[:sort_order]

      subquery_sort_by =
        if sort_by == :popularity_score do
          :boost_count
        else
          sort_by
        end

      qualifying_activities_query =
        initial_query
        # a date-sorted page only needs the activities of its newest media, so they are chosen first
        |> Bonfire.Social.Media.restrict_to_candidate_media(filters, opts)
        # no dedup: the media aggregate groups the activities by object (`max`, `count(DISTINCT …)`), so one read twice changes nothing, while the dedup of a popularity sort (a semi-join of every pointer on the feed's activity ids) made the trending links query time out
        # |> apply_dedup_strategy(filters, opts)
        |> FeedActivities.query_order(subquery_sort_by, sort_order, :id, opts[:with_pins?])
        # |> do_feed_many_paginated(
        #   filters,
        #   subquery_opts
        #   |> Keyword.put_new(:paginate, true)
        #   |> Keyword.merge(
        #     return: :query,
        #     multiply_limit: opts[:per_media_multiply_limit] || 50
        #   )
        # )
        |> offset(^(opts[:deferred_join_offset] || 0))
        # |> raise_debug_query()
        |> Ecto.Query.exclude(:select)
        |> select([:id])
        |> Bonfire.Social.Activities.as_permitted_for(opts)
        |> debug("media boundarised query")

      # Check if we need media aggregation (for trending links feed)
      Bonfire.Social.Media.build_media_aggregated_query(
        qualifying_activities_query,
        filters,
        opts
      )
    end
  end

  #   defp raise_debug_query(query) do
  #     query
  #     |> debug("query for debug")
  #     |> repo().print_sql()
  #     |> proload([activity: [:media, object: {"object_", [:post_content]}]])
  #     |> repo().all()
  #     |> debug("fetched data for debug")
  #     |> Enum.each(fn %{activity: activity} ->
  #   ts = DatesTimes.to_date_time(activity.id)
  #   debug("Activity ID: #{activity.id} | Timestamp: #{ts}")
  # end)

  #     raise "Debugging query ^"

  #     query
  # end

  # Only for the "previous join window came back empty" retry: widens the window AND skips past the rows already scanned. Never call this for an ordinary cursor page, as the offset would drop activities the reader has not seen yet (issue #2245).
  defp paginate_and_boundarise_feed_deferred_multiplied_opts(
         deferred_join_multiply_limit,
         next_offset,
         opts
       ) do
    # Create new pagination options with the cursor from the empty result
    deferred_join_multiply_limit =
      case deferred_join_multiply_limit do
        0 -> 2
        limit when is_integer(limit) -> limit
        _ -> 2
      end

    Keyword.merge(
      repo().pagination_opts(opts),
      [
        # after: after_cursor,
        # Increase the limit to fetch more results
        deferred_join_multiply_limit: deferred_join_multiply_limit,
        # where the previous window ended: any further on would skip activities that no window has read
        deferred_join_offset: next_offset
      ]
      |> info("Empty results in first join window, attempting pagination to next window")
    )
  end

  defp paginate_and_boundarise_feed_deferred_fallback(query, filters, opts, next_offset) do
    # WIP: Try paginating to the next window of results if the initial one is empty

    next_page_opts =
      if :per_media in List.wrap(opts[:preload]) do
        # For media aggregation when none where found:
        # We need to get ALL qualifying activities first, then aggregate by media
        previous_limit = opts[:per_media_multiply_limit] || 5

        opts
        |> Keyword.put(:per_media_multiply_limit, 1000)
        |> Keyword.put(:deferred_join_offset, previous_limit)
        |> debug("unlimited opts for per_media non-deferred query")
      else
        paginate_and_boundarise_feed_deferred_multiplied_opts(
          (opts[:deferred_join_multiply_limit] || 2) * 2,
          next_offset,
          opts
        )
      end

    # Try the query again with the new cursor
    with %Ecto.Query{} = deferred_query <-
           maybe_prepare_per_media_query(query, filters, next_page_opts) ||
             maybe_prepare_and_boundarise_feed_deferred_query(query, filters, next_page_opts),
         %{edges: []} <- paginate_page_query(deferred_query, next_page_opts) do
      debug("No results in next window either, falling back to non-deferred query")

      paginate_and_boundarise_feed_non_deferred_query(query, filters, opts)
      |> paginate_page_query(opts)
    end
  end

  defp paginate_and_boundarise_feed_non_deferred_query(query, filters, opts) do
    maybe_prepare_per_media_query(query, filters, opts) ||
      query
      |> apply_dedup_strategy(filters, opts)
      |> Activities.activity_preloads(
        opts[:preload],
        opts
      )
      |> Activities.as_permitted_for(opts)
      |> FeedActivities.query_order(
        filters[:sort_by],
        filters[:sort_order],
        :id,
        opts[:with_pins?]
      )
      |> Activities.query_only_counted(filters[:sort_by])
      |> debug("non_deferred query")

    # |> debug()
  end

  @doc """
  Gets a user's home feed, a combination of all feeds the user is subscribed to.

  # TODO: should just be an alias to `feed(:my, opts)`

  ## Examples

      > Bonfire.Social.FeedActivities.my_feed([current_user: %{id: "user123"}])
      %{edges: [%{activity: %{}}], page_info: %{}}

      > Bonfire.Social.FeedActivities.my_feed([current_user: %{id: "user123"}], ["feed_id1", "feed_id2"])
      %{edges: [%{activity: %{}}], page_info: %{}}
  """
  def my_feed(opts, home_feed_ids \\ nil) do
    debug("1. Starting my_feed")

    opts =
      opts
      |> to_options()
      |> Keyword.put_new(:home_feed_ids, home_feed_ids)
      |> debug("1a. my_feed opts")

    feed(:my, opts)
  end

  defp do_feed(feed_id_or_ids_or_name, filters, opts) do
    debug("3. Starting do_feed")

    # opts =
    #   to_feed_options(filters, opts)
    #   |> debug("3a. feed options")

    if opts[:cache] do
      # FIXME: key should include filters
      key = feed_id_or_ids_or_name

      case Cache.get!(key) do
        nil ->
          debug(key, "querying and putting in cache")
          Cache.put(key, actually_do_feed(feed_id_or_ids_or_name, filters, opts))

        feed ->
          debug(key, "got from cache")
          feed
      end
    else
      debug("do not cache")
      |> debug("doof")

      actually_do_feed(feed_id_or_ids_or_name, filters, opts)
    end
  end

  defp actually_do_feed(feed_id_or_ids_or_name, filters, opts) do
    debug("4. Starting actually_do_feed")

    feed_id_or_ids_or_name
    |> feed_query(filters, opts)
    |> paginate_and_boundarise_feed(filters, opts)
    |> prepare_feed(filters, opts)
  end

  # def filters_from_opts(opts) do
  #   Enums.input_to_atoms(
  #     e(opts, :feed_filters, nil) || e(opts, :__context__, :current_params, nil) || %{}
  #   )
  # end

  # @decorate time()
  @doc """
  Gets feed ids and options for the given feed or list of feeds.

  # TODO: this should be replaced by feed presets
  ## Examples

      > feed_ids_and_opts(feed_name, opts)
      {feed_ids, opts}

      > feed_ids_and_opts({feed_name, feed_id}, opts)

      > feed_ids_and_opts(:my, [current_user: me])
      {["feed_id1", "feed_id2"], [exclude_activity_types: [:flag, :boost, :follow]]}

      > feed_ids_and_opts({:notifications, "feed_id3"}, [current_user: me])
      {"feed_id3", [include_flags: true, exclude_activity_types: false, show_objects_only_once: false, preload: [:notifications]]}


  """
  def feed_ids_and_opts(feed_name, opts)

  def feed_ids_and_opts({:my, feed_ids}, opts) do
    feed_ids_and_opts(:my, opts ++ [home_feed_ids: feed_ids])
  end

  def feed_ids_and_opts(:my, opts) do
    # opts = to_feed_options(filters, opts)

    home_feed_ids =
      if is_list(opts[:home_feed_ids]),
        do: opts[:home_feed_ids],
        else: Feeds.my_home_feed_ids(opts)

    {home_feed_ids, opts}
  end

  # def feed_ids_and_opts(:notifications = feed_name, opts) do
  #   feed_ids_and_opts(
  #     {:notifications,
  #      named_feed_ids(
  #        feed_name,
  #        opts
  #      )},
  #     opts
  #   )
  # end

  # def feed_ids_and_opts({:notifications, feed_id}, opts) do
  #   opts =
  #     opts
  #     |> Keyword.merge(
  #       # so we can show flags to admins in notifications
  #       skip_boundary_check: :admins,
  #       include_flags: true,
  #       exclude_verb_ids: false,
  #       exclude_activity_types: false,
  #       show_objects_only_once: false
  #       # preload: List.wrap(e(opts, :preload, [])) ++ [:notifications]
  #     )

  #   {feed_id, opts}
  # end

  # :all is the global query (boundary-gated, no `fp.feed_id IN` filter), nil means "don't scope by feed id".
  # This is what :explore used to do; kept as an explicit (unindexed, full-scan) escape hatch.
  def feed_ids_and_opts(:all, opts), do: {nil, opts}

  # :explore is now a bucket-union query (`fp.feed_id IN [all origin×boundary buckets]`).
  # The union includes the legacy ids (guest/local/activity_pub) so it matches under both write strategies.
  def feed_ids_and_opts(feed_name, opts) when is_atom(feed_name) and not is_nil(feed_name) do
    {Feeds.named_feed_ids(feed_name, opts), opts}
  end

  def feed_ids_and_opts({feed_name, feed_id}, opts)
      when is_atom(feed_name) and not is_nil(feed_name) and
             (is_binary(feed_id) or is_list(feed_id)) do
    {feed_id, opts}
  end

  def feed_ids_and_opts(feed, opts) when is_binary(feed) or is_list(feed) do
    {feed, opts}
  end

  def default_feed_name(opts) do
    if not is_nil(current_user(opts)), do: :my, else: :local
  end

  def feed_name_or_default(name, opts) when is_nil(name) or name == :default do
    default_feed_name(opts)
  end

  def feed_name_or_default(name, _opts) when is_atom(name) or is_binary(name) do
    name
  end

  def feed_name_or_default(filters, opts) do
    case e(filters, :feed_name, nil) || e(filters, :feed_id, nil) || e(filters, :feed_ids, nil) ||
           e(filters, :id, nil) |> debug("fffff") do
      nil ->
        throw("Unexpected feed id(s)")

      name ->
        feed_name_or_default(name, opts)
    end
  end

  defp default_query(opts),
    # FIXME: when/why is this used in some places instead of FeedActivities.base_query() ??
    do: select(Bonfire.Common.Needles.query_base(opts), [p], p)

  defp default_or_filtered_query(filtered \\ nil, default_query, opts) do
    case filtered || e(opts, :feed_filters, nil) do
      %Ecto.Query{} = query ->
        query
        |> repo().maybe_filter_out_future_ulids(opts)

      _ ->
        default_query
        |> proload(:activity)
    end
  end

  # defp make_distinct_by_activity_id(query, _) do
  # query
  # |> group_by([fp], fp.id)
  # |> select([fp], max(fp.feed_id))
  # end

  defp make_distinct_by_activity_id(%Ecto.Query{distinct: distinct} = query, _, _, _opts)
       when not is_nil(distinct) do
    debug("skip because we already have a distinct clause")
    query
  end

  # `:date_created` orders by `activity.id` too, so it must take this in-place DISTINCT path: the subquery branch below dedups the entire feed before the cursor and limit can apply (made "load newer" pages scan the whole feed)
  defp make_distinct_by_activity_id(query, id, :asc, _opts)
       when is_nil(id) or id == false or id == :id or id == :date_created do
    distinct(query, [activity: activity], asc: activity.id)
  end

  # the sorts that dedup with `DISTINCT ON (activity.id)`
  defp activity_id_sort?(sort_by),
    do: is_nil(sort_by) or sort_by == false or sort_by in [:id, :date_created]

  defp make_distinct_by_activity_id(query, id, _desc, _opts)
       when is_nil(id) or id == false or id == :id or id == :date_created do
    distinct(query, [activity: activity], desc: activity.id)
  end

  defp make_distinct_by_activity_id(query, other, :asc, opts) do
    debug(
      other,
      "making a subquery to show distinct activities with field other than :id, sorted by"
    )

    query
    |> semi_join_on_feed_activity_ids(opts)
  end

  defp make_distinct_by_activity_id(query, other, _desc, opts) do
    debug(
      other,
      "making a subquery to show distinct activities with field other than :id, sorted by"
    )

    query
    |> semi_join_on_feed_activity_ids(opts)
  end

  # the pointer query has one row per activity, so the feed is checked with a semi-join on its activity ids: no `DISTINCT ON`, which made Postgres build and sort every row of the feed before the page limit applied. A pointer probes the feed by activity id, and the order's index can drive the page
  defp semi_join_on_feed_activity_ids(query, opts) do
    # FIXME: if `query` already has some preloads those should be applied at the top level
    feed_activity_ids =
      query
      |> Ecto.Query.exclude(:preload)
      |> Ecto.Query.exclude(:distinct)
      |> Ecto.Query.exclude(:select)
      |> select([fp], fp.id)

    # TODO: why default_query instead of FeedActivities.base_query? what's the difference?
    default_or_filtered_query(default_query(opts), opts)
    |> where([fp], fp.id in subquery(feed_activity_ids))
  end

  # for a query whose `distinct` picks the row to keep (thread dedup: one row per thread, `Threads.distinct_by_thread/1`), so the subquery is joined with it intact
  defp make_distinct_by_activity_id_subquery(query, opts) do
    # FIXME: if `query` already has some preloads those should be applied at the top level
    subquery = repo().make_subquery(query)

    # TODO: why default_query instead of FeedActivities.base_query? what's the difference?
    default_or_filtered_query(default_query(opts), opts)
    |> join(:inner, [fp], ^subquery, on: [id: fp.id], as: :distinct_activity_id_subquery)
  end

  defp apply_dedup_strategy(query, filters, opts) do
    cond do
      # `e` rather than bracket access so string-keyed filter maps behave the same as in `query_optional_extras`
      e(filters, :dedup_by_thread, nil) ->
        make_distinct_by_thread(query, filters, opts)

      # filters[:show_objects_only_once] != false ->
      #   make_distinct_by_like_boost_object(query, opts)

      true ->
        make_distinct_by_activity_id(query, filters[:sort_by], filters[:sort_order], opts)
    end
  end

  # # WIP: Dedup likes and boosts by (verb_id, object_id) — applied to the outer/main query.
  # # Likes and boosts of the same object are kept separate per verb (counted independently).
  # defp make_distinct_by_like_boost_object(query, _opts) do
  #   query
  #   |> distinct([activity: activity], [desc: activity.verb_id, desc: activity.object_id])
  #   |> order_by([activity: activity],
  #     desc: activity.verb_id,
  #     desc: activity.object_id,
  #     desc: activity.id
  #   )
  # end

  # One feed entry per thread, ordered by each thread's latest activity, or by the entry itself with `sort_by: :date_created` (see `maybe_order_threads_by_latest_activity/2`, and `Threads.distinct_by_thread/1`). The thread-aware time window is applied upstream in `query_optional_extras` so it also bounds this inner query.
  defp make_distinct_by_thread(query, filters, opts) do
    query
    |> Threads.distinct_by_thread()
    # NOTE: the Pointer-rooted outer query (rather than a FeedPublish-rooted one) also collapses the same entry published to several of the queried feeds (e.g. a group and its topic) into one row
    |> make_distinct_by_activity_id_subquery(opts)
    |> maybe_order_threads_by_latest_activity(filters)
  end

  # A thread-grouped feed with no `sort_by` lists threads by latest activity. A chosen `sort_by` (eg. `:date_created` for "Recent threads", or `:reply_count`) orders each thread by its own entry (the root, or its earliest entry in this feed), so a reply doesn't move the thread up: that order comes from `FeedActivities.query_order/5`, which every caller applies next.
  defp maybe_order_threads_by_latest_activity(query, filters) do
    if order_threads_by_latest_activity?(filters),
      do: Threads.order_by_latest_activity(query),
      else: query
  end

  defp order_threads_by_latest_activity?(filters) do
    e(filters, :dedup_by_thread, nil) && is_nil(e(filters, :sort_by, nil))
  end

  # @decorate time()
  # PLEASE: note this query is not boundarised, it is your responsibility to do so in the calling function!
  defp feed_query(feed_id_or_ids, filters, opts) do
    debug("5. Starting feed_query")

    # opts = to_feed_options(filters, opts)

    # When an origin filter is ALSO present, it already scopes locality — so strip the locality bucket
    # ids out of the explicit list and let the origin filter cover them, keeping any NON-locality ids
    # (e.g. a group/user outbox) as an extra scope. This means :local/:remote (whose id-lists are ALL
    # locality buckets) collapse to a pure origin query, while a group+origin feed keeps its group id;
    # and it avoids the old trap where a legacy bucket id in the list silently disabled id-scoping.
    specific_feed_ids =
      case e(filters, :origin, nil) do
        nil -> Types.uids(feed_id_or_ids)
        _origin -> specific_feed_ids_beyond_origin(Types.uids(feed_id_or_ids))
      end

    cond do
      specific_feed_ids != [] ->
        debug(feed_id_or_ids, "specific feed(s)")

        query_extras(filters, opts)
        |> where([fp], fp.feed_id in ^specific_feed_ids)
        |> debug("generic with ids")

      true ->
        debug(
          feed_id_or_ids,
          "no (non-locality) feed ids — scope via filters (origin filter) / full scan"
        )

        query_extras(filters, opts)
    end
    |> debug("feed query")
  end

  # a list that covers all of explore (what the trending feeds rank) includes the guest bucket, which is not a locality bucket, so it would be kept as a scope and intersect with the origin's buckets into nothing: the whole explore set is dropped then, not only the locality buckets
  defp specific_feed_ids_beyond_origin(feed_ids) do
    explore_ids = Feeds.named_feed_ids(:explore)

    if explore_ids -- feed_ids == [],
      do: feed_ids -- explore_ids,
      else: feed_ids -- Feeds.locality_feed_ids()
  end

  @doc "Return a boundarised query for a feed"
  def query(filters \\ [], opts \\ [], query \\ nil) do
    do_query(filters, opts, query || default_query(opts))
    |> Activities.as_permitted_for(opts)
  end

  # NOT boundarised!
  # defp do_query(filters, opts, query)

  defp do_query(filters, opts, query) when is_list(filters) or is_map(filters) do
    (query || default_query(opts))
    |> query_extras(filters, opts)
    |> query_filter(filters, nil, nil)

    # |> debug("FeedActivities - query")
  end

  defp do_query(filters, _opts, query) do
    # |> query_extras(current_user)
    # |> query_filter(filters, nil, nil)
    warn(
      query,
      "invalid feed query with filters #{inspect(filters)}"
    )
  end

  # @doc "add assocs needed in timelines/feeds"
  # def query_extras_boundarised(query \\ nil, filters, opts) do
  #   query_extras(query, filters, opts)
  #   |> Activities.as_permitted_for(opts)
  #   |> Activities.activity_preloads(
  #     opts[:preload],
  #     opts
  #   )
  # end

  @doc "add assocs needed in lists of objects"
  def query_object_extras_boundarised(query \\ nil, filters, opts) do
    # opts = to_options(opts)

    (query || default_or_filtered_query(filters, FeedActivities.base_query(opts), opts))
    |> proload([:activity])
    |> repo().maybe_filter_out_future_ulids(opts)
    |> maybe_filter(filters, opts)
    |> query_optional_extras(filters, opts)
    |> Objects.as_permitted_for(opts)
    |> Activities.activity_preloads(
      opts[:preload],
      opts
    )
  end

  defp query_extras(query \\ nil, filters, opts) do
    # exclude_feed_ids = e(opts, :exclude_feed_ids, []) |> List.wrap() # WIP - to exclude activities that also appear in another feed

    (query || default_or_filtered_query(filters, FeedActivities.base_query(opts), opts))
    |> reusable_join(:inner, [root], assoc(root, :activity), as: :activity)
    |> proload([:activity])
    |> query_optional_extras(filters, opts)
    |> maybe_filter(filters, opts)

    # where: fp.feed_id not in ^exclude_feed_ids,

    # |> debug("pre-preloads")
    # preload all things we commonly want in feeds
    # |> Activities.activity_preloads(e(opts, :preload, :with_object), opts) # if we want to preload the rest later to allow for caching
    # |> Activities.activity_preloads(opts[:preload], opts)
    # |> debug("post-preloads")
  end

  @doc """
  Converts socket, assigns, or options to feed options.

  ## Examples

      > assigns = %{exclude_activity_types: [:flag, :boost]}
      > to_feed_options(filters, assigns)
      [exclude_activity_types: [:flag, :boost, :follow]]
  """
  def prepare_filters_and_opts(filters, preset_opts, caller_opts) do
    filters = expand_exclude_group_activities(filters)
    opts = Keyword.merge(caller_opts, preset_opts)

    current_user = current_user(opts)

    preload =
      case opts[:preload] do
        false ->
          []

        preloads when is_list(preloads) ->
          preloads

        _ ->
          contextual_preloads_from_filters(filters, opts[:preload_context] || :query)
          |> debug("preloads to apply based on filters")
      end

    # postload = opts[:postload] || contextual_preloads_from_filters(filters, :post)

    include_flags =
      opts[:include_flags]
      |> debug("include_flags?")

    skip_boundary_check =
      (case include_flags do
         :admins ->
           maybe_apply(Bonfire.Me.Accounts, :is_admin?, [opts], fallback_return: nil)

         nil ->
           nil

         false ->
           nil

         true ->
           Bonfire.Boundaries.can?(opts, :mediate, :instance)

         verb when is_atom(verb) or is_list(verb) ->
           Bonfire.Boundaries.can?(opts, verb, :instance)

         _ ->
           nil
       end || caller_opts[:skip_boundary_check] || false)
      |> debug("skip_boundary_check?")

    {exclude_table_ids, exclude_other_object_types, _show_articles?} =
      Objects.prepare_object_types(
        e(filters, :exclude_object_types, []) ++
          e(opts, :exclude_object_types, []) ++
          skip_types_default()
      )

    {filters
     |> Map.put(
       :exclude_table_ids,
       exclude_table_ids ++ e(filters, :exclude_table_ids, []) ++ e(opts, :exclude_table_ids, [])
     )
     |> Map.put(
       :exclude_object_types,
       exclude_other_object_types
     )
     |> Map.put_new_lazy(:exclude_verb_ids, fn ->
       exclude_activity_types =
         debug(
           opts[:exclude_activity_types] || filters[:exclude_activity_types],
           "exclude_activity_typess"
         )

       if exclude_activity_types == false or exclude_activity_types == [false] do
         []
       else
         exclude_activity_types =
           List.wrap(exclude_activity_types)
           |> List.flatten()

         activity_types =
           List.wrap(filters[:activity_types] || opts[:activity_types])
           |> List.flatten()

         #  if(
         #    :follow in exclude_activity_types or
         #      (:follow not in activity_types and
         #         !Bonfire.Common.Settings.get(
         #           [Bonfire.Social.Feeds, :include, :follow],
         #           false,
         #           current_user: current_user,
         #           name: l("Include Follows in Feed"),
         #           description: l("Show follow activities in your feed.")
         #         )),
         #    do: [:follow],
         #    else: [exclude_activity_types]
         #  ) ++
         #  if(
         #    :boost in exclude_activity_types or
         #      (:boost not in activity_types and
         #         !Bonfire.Common.Settings.get(
         #           [Bonfire.Social.Feeds, :include, :boost],
         #           true,
         #           current_user: current_user,
         #           name: l("Include Boosts in Feed"),
         #           description: l("Show boosted/reshared content in your feed.")
         #         )),
         #    do: [:boost],
         #    else: []
         #  ) ++
         #  if(
         #    :reply in exclude_activity_types or
         #      (:reply not in activity_types and
         #         !Bonfire.Common.Settings.get(
         #           [Bonfire.Social.Feeds, :include, :reply],
         #           true,
         #           current_user: current_user,
         #           name: l("Include Replies in Feed"),
         #           description: l("Show reply activities in your feed.")
         #         )),
         #    do: [:reply],
         #    else: []
         #  ) ++
         exclude_activity_types =
           exclude_activity_types ++
             if(:label in activity_types or opts[:include_labelling],
               do: [],
               else: [:label]
             ) ++
             (if include_flags == true or skip_boundary_check do
                []
              end || skip_verbs_default())

         # end

         exclude_activity_types
         |> List.flatten()
         |> Enums.filter_empty([])
         |> debug("computed exclude_activity_types")
         |> Enum.map(&Bonfire.Social.Activities.verb_id(&1))
         |> Enum.uniq()
       end
     end)
     #  |> Map.put_new(
     #    :skip_boundary_check,
     #    skip_boundary_check
     #  )
     |> Map.drop([
       # :exclude_object_types,
       :exclude_activity_types
     ]),
     opts
     |> Keyword.merge(
       preload: preload,
       skip_boundary_check: skip_boundary_check
       #  postload: postload
     )}
    |> debug("feed query filters & opts")
  end

  # The UI's "Group activities" switch is stored as the single compound
  # `exclude_group_activities` flag; expand it here (the query-building chokepoint) into its
  # two query-level representations — group/category-AUTHORED activities excluded by subject
  # type, person-authored objects published INSIDE a group excluded by their category context
  # — so every other filter surface only ever reads/writes the one flag and the pair can
  # never get out of sync.
  defp expand_exclude_group_activities(filters) do
    if e(filters, :exclude_group_activities, nil) do
      filters
      |> Map.put(
        :exclude_subject_types,
        # NB the schema module, not the :group/:category atom aliases, so
        # `Types.table_types/1` can resolve it to a table id
        Enums.merge_uniq(
          List.wrap(e(filters, :exclude_subject_types, [])),
          [Bonfire.Classify.Category]
        )
      )
      |> Map.put(:exclude_category_contexts, true)
    else
      filters
    end
  end

  @doc """
  Applies a map of feed filters to a query shaped like a feed's (`FeedActivities.base_query/1`), through every module that can turn a filter into query terms.

  Public so a filter can be applied somewhere other than a whole feed: a notification category used as a condition runs its own filters inside a correlated subquery of this shape (`Bonfire.Social.Notifications.query_filters_for/2`).
  """
  def maybe_filter(query, filters, opts \\ [])

  def maybe_filter(query, filters, opts) when is_list(filters) or is_map(filters) do
    opts
    #  so the rest of filters are available in filter functions
    |> Keyword.put(:filters, filters)

    #  TODO: put in config
    priority_filters_ordered = [:object_types, :exclude_object_types, :exclude_table_ids]

    {to_run_first, remaining} =
      Enums.struct_to_map(filters)
      |> Map.drop([:__typename])
      |> Map.split(priority_filters_ordered)
      |> debug("filters to apply")

    {query, remaining} = apply_visibility(query, remaining, opts)

    query
    |> do_apply_filters(priority_filters_ordered, to_run_first, opts)
    |> proload(activity: [:object])
    |> do_apply_filters(Map.keys(remaining), remaining, opts)
    # |> FeedActivities.query_filter(Keyword.drop(filters, @skip_warn_filters))
    |> debug("query with Activities & Objects filters applied")
  end

  def maybe_filter(query, filters, _opts) do
    # cond do

    #   # is_list(filters) or (is_map(filters) and Map.keys(filters) |> List.first() |> is_atom()) ->
    #   #   debug(filters, "no known extra filters defined")
    #   #   query

    #   # true ->
    #   #   filters
    #     # |> debug("filters")
    #     # |> Enums.input_to_atoms()
    #     # |> debug("as atoms")
    #     # |> maybe_filter(query, ...)

    #   true ->
    debug(filters, "no supported filters defined")
    query
    # end
  end

  # `visibility` is one `fp.feed_id IN` over its buckets. With an `origin` of `:local` or `:remote` under `feed_origin_strategy: :addressed`, it is the intersection of the two lists, and the origin filter is not applied again (it would add a second `IN` on the same row). Under `:or_filter` or with instances as origin, the origin filter stays and applies on its own.
  defp apply_visibility(query, %{visibility: visibility} = filters, opts)
       when visibility not in [nil, []] do
    ids = Feeds.visibility_feed_ids(visibility)

    addressed? =
      Bonfire.Common.Config.get([Bonfire.Social.Feeds, :feed_origin_strategy], :or_filter) ==
        :addressed

    origin_ids = if addressed?, do: Feeds.origin_feed_ids(e(filters, :origin, nil), opts)

    {ids, filters} =
      if origin_ids,
        do: {Enum.filter(ids, &(&1 in origin_ids)), Map.drop(filters, [:origin])},
        else: {ids, filters}

    {where(query, [fp], fp.feed_id in ^ids), Map.drop(filters, [:visibility])}
  end

  defp apply_visibility(query, filters, _opts), do: {query, filters}

  defp do_apply_filters(query, filter_keys, filter_map, opts) do
    Enum.reduce(filter_keys, query, fn filter_key, query ->
      filter = {filter_key, Map.get(filter_map, filter_key)}

      query
      # |> maybe_filter(filter, opts)
      |> Activities.maybe_filter(filter, opts)
      # |> debug("Activities filter #{inspect(filter_key)} applied")
      #  TODO: can we avoid loading the object if not needed by a filter?
      # |> proload(activity: [:object])
      |> Objects.maybe_filter(filter, opts)
      |> apply_registered_filter_modules(filter, opts)
    end)
  end

  # a filter belongs to whatever owns the thing it filters on, and that extension often cannot be named from here: `bonfire_tag` and `bonfire_files` register themselves instead (see `Bonfire.Common.FeedFilterModule`), the one because `bonfire_social` depends on it and so cannot be depended on back, the other because it is optional here. The two above stay named rather than discovered, so a feed cannot silently lose all of its filtering if discovery ever comes back empty
  defp apply_registered_filter_modules(query, filter, opts) do
    Bonfire.Common.FeedFilterModule.modules()
    |> Enum.reject(&(&1 in [Activities, Objects]))
    # a disabled module (eg. its tables are missing, or an admin turned it off) leaves the query as it is
    |> Enum.filter(&Bonfire.Common.Extend.module_enabled?(&1, opts))
    |> Enum.reduce(query, fn module, query -> module.maybe_filter(query, filter, opts) end)
  end

  defp query_optional_extras(query, filters, opts) do
    current_user = current_user(opts)

    query
    |> FeedActivities.query_maybe_exclude_mine(current_user)
    # |> Threads.maybe_filter(
    #   filters,
    #   opts |> Keyword.put(:replied_preload_fun, &FeedActivities.maybe_preload_replied/1)
    # )
    |> then(fn query ->
      if e(filters, :dedup_by_thread, nil) do
        # window on the thread's latest activity rather than each entry's own timestamp (which would hide threads started before the window even when they have recent replies); applied here rather than in `make_distinct_by_thread` so count/stream/object-list paths that never run the dedup strategy keep a time window too
        Threads.query_maybe_time_limit_by_latest_activity(
          query,
          (e(filters, :time_limit, nil) || opts[:time_limit])
          |> debug("apply_thread_time_limit")
        )
      else
        Objects.query_maybe_time_limit(
          query,
          (e(filters, :time_limit, nil) || opts[:time_limit])
          |> debug("apply_time_limit")
        )
      end
    end)
    |> Objects.query_maybe_time_limit_before(
      e(filters, :time_limit_before, nil) || opts[:time_limit_before]
    )
    |> debug("query_optional_extras result")
  end

  @doc "Runs `action` as the `current_user` in `opts` through `Bonfire.Federate.ActivityPub.Nomad`: `:feed_contains?` as `feed_contains?/3` does, for the post we hold at `uri` (never fetched: what we never received is in no feed of ours), or through the Mastodon API of a user from elsewhere with a token for it (`mastodon_api_token`, their home feed being `:my`)."
  def nomad(:feed_contains? = action, feed, uri, opts),
    do:
      maybe_apply(
        Bonfire.Federate.ActivityPub.Nomad,
        :run,
        [
          action,
          [feed, uri, opts],
          [
            local: fn feed, uri, opts ->
              case maybe_apply(
                     Bonfire.Federate.ActivityPub.AdapterUtils,
                     :get_pointer_id_by_ap_id,
                     [uri],
                     fallback_return: nil
                   ) do
                nil -> false
                id -> !!feed_contains?(feed, id, opts)
              end
            end,
            mastodon_api: action
          ]
        ],
        fallback_return: {:error, :not_found}
      )

  def feed_contains?(feed_name, object, opts \\ [])

  def feed_contains?({:error, e}, _object, _opts) do
    err(e, "Feed returned an error")
    false
  end

  # a feed without the object is an answer, not a problem (eg. a test checking that a post is not shown), so these log as a notice, not a warning
  def feed_contains?(%{edges: []}, _object, _opts) do
    notice("empty feed")
    false
  end

  def feed_contains?([], _object, _opts) do
    notice("empty list")
    false
  end

  def feed_contains?(%{edges: edges}, object, opts) when is_list(edges) and edges != [] do
    debug(edges, "edges")
    feed_contains?(edges, object, opts)
  end

  def feed_contains?(feed, objects_or_filters, opts)
      when is_list(objects_or_filters) and objects_or_filters != [] do
    debug(objects_or_filters, "some kinda list")

    if Keyword.keyword?(objects_or_filters) and is_atom(feed) do
      case feed_contains_many(feed, objects_or_filters, opts) do
        [] ->
          notice("feed did not contain any matching object")
          false

        items ->
          items
          |> debug("feed contained matching objects")
      end
    else
      Enum.all?(objects_or_filters, &feed_contains?(feed, &1, opts))
    end
  end

  def feed_contains?(feed, id_or_html_body, opts)
      when is_list(feed) and (is_binary(id_or_html_body) or is_struct(id_or_html_body)) do
    debug(id_or_html_body, "id_or_html_body")

    q_id =
      (e(id_or_html_body, :object_id, nil) || Enums.id(e(id_or_html_body, :object, nil)) ||
         e(id_or_html_body, :activity, :object_id, nil) ||
         Enums.id(e(id_or_html_body, :activity, :object, nil)) || Types.uid(id_or_html_body))
      |> info("id to look for in feed")

    q_body =
      if is_map(id_or_html_body) do
        e(id_or_html_body, :post_content, :html_body, nil) ||
          e(id_or_html_body, :object, :post_content, :html_body, nil) ||
          e(id_or_html_body, :activity, :object, :post_content, :html_body, nil)
      else
        if !q_id, do: id_or_html_body
      end
      |> info("body to look for in feed")

    feed =
      case opts[:postload] do
        false ->
          feed

        postloads when is_list(postloads) ->
          Activities.activity_preloads(feed, postloads, opts)

        _ ->
          feed |> repo().maybe_preload(activity: [object: [:post_content]])
      end

    feed
    |> Enum.find_value(fn fi ->
      if q_id do
        if fi.activity.object_id == q_id or fi.id == q_id,
          do: return_feed_contains_match(fi, opts[:return_match_fun] || opts[:return])
      else
        post_content = e(fi.activity, :object, :post_content, nil)

        a_text =
          (e(post_content, :html_body, nil) ||
             e(post_content, :summary, nil) ||
             e(post_content, :name, nil))
          |> debug("checking text in feed")

        if(
          a_text && q_body &&
            a_text =~ q_body,
          do: return_feed_contains_match(fi, opts[:return_match_fun] || opts[:return])
        )
      end
    end) ||
      (
        feed
        |> Enum.map(fn fi ->
          # e(fi, :activity, :object, nil) ||
          e(fi, :activity, :object, :post_content, :html_body, nil) ||
            e(fi, :activity, :object, :post_content, :name, nil) ||
            e(fi, :activity, :object, nil) ||
            e(fi, :activity, nil) || fi
        end)
        |> info("object `#{q_body}` with ID `#{q_id}` not found in feed containing")

        false
      )
  end

  def feed_contains?(feed, object, opts) when is_map(object) or is_binary(object) do
    # debug(object, "object")
    opts = to_options(opts)

    case Types.uid(object) do
      nil ->
        debug(
          object,
          "assume we want to look up a string in the object fields, so query the feed first"
        )

        feed_contains_many(feed, opts[:feed_filters] || %{}, opts)
        |> feed_contains?(object, opts)

      id ->
        debug(id, "lookup by ID")

        case feed_contains?(feed, [objects: id], opts) do
          result when is_list(result) ->
            feed_contains?(result, object, opts)

          other ->
            other
            #  |> debug("expected a list of results from feed_contains?")
        end
    end
  end

  def feed_contains_single?(feed_name, filters, opts)
      when (is_atom(feed_name) and is_list(filters)) or is_map(filters) do
    case feed_contains_query(feed_name, filters, opts) do
      %Ecto.Query{} = query ->
        repo().one(query)

      # |> id()
      e ->
        err(e, "expected a Query")
    end
  end

  def return_feed_contains_match(fi, fun) when is_function(fun, 1) do
    fun.(fi)
    # |> debug("returning match using custom function")
  end

  def return_feed_contains_match(
        %{activity: %{object: %{post_content: %{id: _} = post_content}}},
        :post_content
      ) do
    post_content
  end

  def return_feed_contains_match(%{activity: %{object: %{id: _} = object}}, :object) do
    object
  end

  def return_feed_contains_match(%{activity: %{id: _} = activity}, _) do
    activity
  end

  def return_feed_contains_match(fi, _) do
    fi
  end

  defp feed_contains_many(feed_name, filters, opts) do
    case feed_contains_query(feed_name, filters, opts) do
      %Ecto.Query{} = query ->
        query
        # |> debug("feed_contains_query")
        |> repo().many()

      e ->
        err(e, "Could not generate a valid query for feed_contains")
    end
  end

  defp feed_contains_query(feed_name, filters, opts) when is_list(filters) or is_map(filters) do
    opts = to_options(opts)
    feed(feed_name, Enum.into(filters, %{time_limit: 0}), Keyword.put(opts, :return, :query))

    # {feed_ids, opts} = feed_ids_and_opts(feed_name, to_options(opts) ++ [limit: 10])

    # feed_query(
    #   feed_ids,
    #   Map.new(filters),
    #   opts
    # )
    # |> Activities.as_permitted_for(opts)
  end

  @doc """
  Returns the number of distinct activities a feed with the given filters and options selects.

  It builds the query as `feed_filtered/3` does (the same base, filters and boundaries, but no pagination), so the count matches the rows the feed pages through.

  Limitations: pass filters already prepared by `prepare_filters_and_opts/3` if they carry `object_types` or default exclusions, as `feed_filtered/3` does itself. It is as expensive as the feed query, as there is no cached count. It counts activities, not distinct objects.

  ## Examples

      > count(filters, current_user: me)
      10
  """
  def count(filters \\ [], opts \\ []) do
    query_extras(opts[:query], filters, opts)
    |> Activities.as_permitted_for(opts)
    |> Ecto.Query.exclude(:select)
    |> Ecto.Query.exclude(:distinct)
    |> Ecto.Query.exclude(:preload)
    |> Ecto.Query.exclude(:order_by)
    ~> select([activity: activity], count(activity.id, :distinct))
    ~> debug()
    ~> repo().one()
  end

  @doc """
  Returns the count of distinct subjects in a feed based on given filters and options.

  ## Examples

      > count_subjects(filters, opts)
      3
  """
  def count_subjects(filters \\ [], opts \\ []) do
    query(filters, opts, opts[:query] || default_query(opts))
    |> Ecto.Query.exclude(:select)
    |> Ecto.Query.exclude(:distinct)
    |> Ecto.Query.exclude(:preload)
    |> Ecto.Query.exclude(:order_by)
    ~> select([subject: subject], count(subject.id, :distinct))
    ~> debug()
    ~> repo().one()
  end

  @decorate time()
  defp prepare_feed(result, filters, opts)

  defp prepare_feed(%{edges: edges, page_info: page_info}, filters, opts)
       when is_list(edges) and edges != [] do
    :telemetry.span([:bonfire, :feed, :prepare], %{count: length(edges)}, fn ->
      {do_prepare_feed(edges, page_info, filters, opts), %{}}
    end)
  end

  defp prepare_feed(%Ecto.Query{} = query, _filters, _opts) do
    query
  end

  defp prepare_feed(result, _filters, _opts) do
    info(result, "seems like empty feed")
    # debug(result, "seems like empty feed")
    result
  end

  # any other group: its most recent activity when each object shows once, else all of them
  defp keep_once({_key, [first | _rest] = items}, show_objects_only_once?) do
    if show_objects_only_once? do
      [
        first
        # Enum.min_by(items, fn {_item, idx} -> idx end)
      ]
    else
      items
    end
  end

  defp aggregated_verb_ids do
    Bonfire.Social.Notifications.aggregated_categories()
    |> Enum.flat_map(fn {key, _category} ->
      Bonfire.Social.Notifications.activity_types_for(key)
    end)
    |> Bonfire.Boundaries.Verbs.ids()
  end

  defp do_prepare_feed(edges, page_info, filters, opts) do
    # debug(length(edges), "Starting prepare_feed with N edges")

    show_objects_only_once? =
      filters[:show_objects_only_once] != false and opts[:show_objects_only_once] != false

    # NOTE: skipping because query-level dedup was already applied via make_distinct_by_thread
    dedup_by_thread? = false

    # NOTE: WIP like/boost dedup should be handled at query level via make_distinct_by_like_boost_object
    dedup_by_like_boost? =
      (filters[:dedup_by_like_or_boost] != false || show_objects_only_once?)
      |> debug("dedup_by_like_boost?")

    # NOTE: done somewhere else now?
    # dedup_replies_by_parent? = filters[:dedup_replies_by_parent] == true

    # the verbs whose activities on one object collapse into one row naming everyone ("A, B and 1 other"), as the notification categories declare (`aggregate:`), so the feed groups what a row says it groups
    aggregated_verb_ids = aggregated_verb_ids()

    # of those, the ones kept in a group of their own when each object shows once: a boost instead collapses with the post's own create, so a group's boost doesn't show the post twice
    own_group_verb_ids = aggregated_verb_ids -- [@boost_verb_id]

    # edges =
    #   if show_objects_only_once?,
    #     do: drop_boosts_of_present_originals(edges),
    #     else: edges

    edges =
      edges
      |> debug("feed resulst before preparing")
      |> Enum.with_index()
      |> Enum.group_by(fn {item, _idx} ->
        if dedup_by_thread? do
          # Group all activities by thread_id regardless of verb, so create + reply for the same thread collapse
          {:thread,
           e(item, :activity, :replied, :thread_id, nil) ||
             e(item, :activity, :replied, :reply_to_id, nil) ||
             e(item, :activity, :object_id, nil) || e(item, :activity, :id, nil) ||
             Enums.id(item)}
        else
          case e(item, :activity, :verb_id, nil) do
            @reply_verb_id = verb_id when show_objects_only_once? == true ->
              # TODO: add a setting to define whether to group by thread_id, reply_to_id, or not
              {verb_id,
               e(item, :activity, :replied, :reply_to_id, nil) ||
                 e(item, :activity, :replied, :thread_id, nil) ||
                 e(item, :activity, :object_id, nil) || e(item, :activity, :id, nil) ||
                 Enums.id(item)}

            verb_id when show_objects_only_once? == true ->
              # (a runtime list, so tested here rather than in a guard)
              if verb_id in own_group_verb_ids do
                # Likes (and the other aggregated verbs) stay in their own verb-specific group so they aggregate
                # (subjects_more) without collapsing with create/boost
                {verb_id,
                 e(item, :activity, :object_id, nil) || e(item, :activity, :id, nil) ||
                   Enums.id(item)}
              else
                # Collapse all other verbs (create, boost, announce, …) by object_id alone
                # so a group boost doesn't show the same post twice in the feed.
                # BUT if the (boosted) object is itself a reply, bucket it under the reply's
                # parent — same key as the `@reply_verb_id` branch above — so a group auto-boost
                # of a reply collapses with the reply's own Create. Otherwise the reply leaks
                # twice in the author's feed: its Create is keyed by `reply_to_id` while the
                # boost would key by the reply's own `object_id`.
                case e(item, :activity, :replied, :reply_to_id, nil) do
                  nil ->
                    {nil,
                     e(item, :activity, :object_id, nil) || e(item, :activity, :id, nil) ||
                       Enums.id(item)}

                  reply_to_id ->
                    {@reply_verb_id, reply_to_id}
                end
              end

            verb_id ->
              {verb_id,
               e(item, :activity, :object_id, nil) || e(item, :activity, :id, nil) ||
                 Enums.id(item)}
          end
        end
      end)
      |> Enum.flat_map(fn
        {{:thread, _thread_id}, [{first, idx} | _rest]} ->
          # dedup_by_thread: keep only the most recent activity per thread
          [{first, idx}]

        {{@reply_verb_id, _reply_to_or_thread_id}, [{first, idx} | rest]}
        when rest != [] ->
          [
            {Map.update(first, :activity, %{}, fn activity ->
               activity
               |> Map.put(:replies_more_count, length(rest))

               # TODO: also include the reply objects?
               # |> Map.put(
               #   :replies_more,
               #   rest
               # )
             end), idx}
          ]

        # an aggregated verb (a runtime list, so tested here rather than in a guard)
        {{verb_id, _object_id}, [{first, idx} | rest] = items} = group
        when rest != [] and is_binary(verb_id) ->
          if verb_id in aggregated_verb_ids do
            if dedup_by_like_boost? do
              [
                {Map.update(first, :activity, %{}, fn activity ->
                   Map.put(
                     activity,
                     :subjects_more,
                     Enum.map(rest, fn {item, _} ->
                       e(item, :activity, :subject, nil) || e(item, :activity, :subject_id, nil)
                     end)
                   )
                 end), idx}
              ]
            else
              items
            end
          else
            keep_once(group, show_objects_only_once?)
          end

        group ->
          keep_once(group, show_objects_only_once?)
      end)
      # Resort by original index
      |> Enum.sort_by(fn {_item, idx} -> idx end)
      |> Enum.map(fn {item, _idx} -> item end)

    # |> debug("7b. after dedup")

    # TODO: where best to do these postloads? and try to optimise into one call

    # |> Bonfire.Common.Needles.Preload.maybe_preload_nested_pointers(
    #   [activity: [replied: [:reply_to]]],
    #   opts
    # )
    # |> Bonfire.Common.Needles.Preload.maybe_preload_nested_pointers(
    #   [activity: [:object]],
    #   opts
    # )
    # |> repo().maybe_preload(
    #   # FIXME: this should happen in `Activities.activity_preloads`
    #   [activity: Activities.maybe_with_labelled()],
    #   opts |> Keyword.put_new(:follow_pointers, false)
    # )

    # run post-preloads to follow pointers and catch anything else missing - TODO: only follow some pointers
    # |> Activities.activity_preloads(opts[:preload], opts |> Keyword.put_new(:follow_pointers, true))
    # |> Activities.activity_preloads(opts[:preload], opts |> Keyword.put_new(:follow_pointers, false))

    # WIP
    # edges =
    #   if show_objects_only_once? do
    #     postload_subjects_more(edges, filters, opts)
    #   else
    #     edges
    #   end

    %{edges: Activities.prepare_subject_and_creator(edges, opts), page_info: page_info}
  end

  # Drops a boost/announce when an original (create/reply/…) of the same object is
  # also on the page. Boosts of objects with no original present are left untouched.
  # defp drop_boosts_of_present_originals(edges) do
  #   original_object_ids =
  #     edges
  #     |> Enum.flat_map(fn item ->
  #       case e(item, :activity, :verb_id, nil) do
  #         verb_id when verb_id in [@boost_verb_id, @like_verb_id] -> []
  #         _ -> [e(item, :activity, :object_id, nil)]
  #       end
  #     end)
  #     |> Enum.reject(&is_nil/1)
  #     |> MapSet.new()

  #   Enum.reject(edges, fn item ->
  #     e(item, :activity, :verb_id, nil) == @boost_verb_id and
  #       MapSet.member?(original_object_ids, e(item, :activity, :object_id, nil))
  #   end)
  # end

  # defp postload_subjects_more(edges, _filters, _opts) do
  #   like_verb_id = @like_verb_id
  #   boost_verb_id = @boost_verb_id

  #   # Collect object_ids from like/boost activities in this feed page
  #   object_ids =
  #     edges
  #     |> Enum.flat_map(fn edge ->
  #       case e(edge, :activity, :verb_id, nil) do
  #         verb_id when verb_id in [like_verb_id, boost_verb_id] ->
  #           [e(edge, :activity, :object_id, nil)]

  #         _ ->
  #           []
  #       end
  #     end)
  #     |> Enum.reject(&is_nil/1)
  #     |> Enum.uniq()

  #   if object_ids == [] do
  #     edges
  #   else
  #     # Single query: get all subject_ids grouped by (verb_id, object_id)
  #     rows =
  #       from(a in Activity,
  #         where: a.verb_id in ^[like_verb_id, boost_verb_id] and a.object_id in ^object_ids,
  #         group_by: [a.verb_id, a.object_id],
  #         select: %{
  #           verb_id: a.verb_id,
  #           object_id: a.object_id,
  #           subject_ids: fragment("array_agg(?)", a.subject_id)
  #         }
  #       )
  #       |> repo().many()

  #     subjects_by_verb_object =
  #       Map.new(rows, fn %{verb_id: v, object_id: o, subject_ids: ids} -> {{v, o}, ids} end)

  #     # Load all unique subject pointers in one query so we can populate :subjects_more
  #     all_subject_ids = rows |> Enum.flat_map(& &1.subject_ids) |> Enum.uniq()

  #     subjects_map =
  #       if all_subject_ids == [] do
  #         %{}
  #       else
  #         Bonfire.Common.Needles.list!(all_subject_ids) |> Map.new(&{&1.id, &1})
  #       end

  #     Enum.map(edges, fn edge ->
  #       verb_id = e(edge, :activity, :verb_id, nil)
  #       object_id = e(edge, :activity, :object_id, nil)
  #       own_subject_id = e(edge, :activity, :subject_id, nil)

  #       case Map.get(subjects_by_verb_object, {verb_id, object_id}) do
  #         nil ->
  #           edge

  #         all_ids ->
  #           other_ids = List.delete(all_ids, own_subject_id)

  #           if other_ids == [] do
  #             edge
  #           else
  #             other_subjects =
  #               other_ids |> Enum.map(&Map.get(subjects_map, &1)) |> Enum.reject(&is_nil/1)

  #             Map.update(edge, :activity, %{}, fn activity ->
  #               activity
  #               |> Map.put(:subjects_more_ids, other_ids)
  #               |> Map.put(:subjects_more, other_subjects)
  #             end)
  #           end
  #       end
  #     end)
  #   end
  # end

  # ==== END OF CODE TO REFACTOR ====

  @doc """
  Gets an aliased feed's filters by name, with optional parameters.

  ## Examples

      # 1: Retrieve a preset feed without parameters
      iex> {:ok, %{origin: :local}} = preset_feed_filters(:local, [])

      # 1: Retrieve a preset feed without parameters
      iex> {:ok, %{origin: :local}} =preset_feed_filters(:local, [])

      # 2: Retrieve a preset feed with parameters
      iex> {:ok, %{subjects: ["alice"]}} = preset_feed_filters(:user_activities, [by: "alice"])

      # 3: Feed not found (error case)
      iex> preset_feed_filters("unknown_feed", [])
      {:error, :not_found}

      # 4: Preset feed with parameterized filters (`settings: nil` is a user with no settings stored yet)
      iex> {:ok, %{activity_types: [:like], subjects: [%{id: "alice"}]}} = preset_feed_filters(:likes, current_user: %{id: "alice", settings: nil})

      # 5: Feed with `current_user_required` should check for current user
      iex> {:ok, %{activity_types: [:flag]}} = preset_feed_filters(:my_flags, current_user: %{id: "alice", settings: nil})

      # 6: Feed with `current_user_required` and no current user
      iex> preset_feed_filters(:my_flags, [])
      {:error, :unauthorized}
      # ** (Bonfire.Fail.Auth) You need to log in first.

      # 7: Custom feed with additional parameters
      iex> {:ok, %{activity_types: [:follow], objects: ["alice"]}} = preset_feed_filters(:user_followers, [by: "alice"])

  """
  @spec preset_feed_filters(String.t(), map()) :: {:ok, map()} | {:error, atom()}
  def preset_feed_filters(name, opts \\ []) do
    case Bonfire.Social.Feeds.feed_preset_if_permitted(name, opts) do
      {:error, e} ->
        {:error, e}

      {:ok, %{parameterized: %{} = parameters, filters: filters}} ->
        {:ok, parameterize_filters(filters, parameters, opts)}

      {:ok, %{filters: filters}} ->
        {:ok, filters}
    end
  end

  @doc """
  Parameterizes the filters by replacing parameterized values with values from `opts`.

  ## Examples

      # 1: Parameterizing a simple filter
      iex> parameterize_filters(%{}, %{subjects: [:me]}, current_user: %{id: "alice"})
      %{subjects: [%{id: "alice"}]}

      # 2: Parameterizing multiple filters
      iex> parameterize_filters(%{}, %{subjects: [:me], tags: [:tags]}, current_user: %{id: "alice"}, tags: "elixir")
      %{subjects: [%{id: "alice"}], tags: ["elixir"]}

      # 3: Parameterizing with undefined options
      iex> parameterize_filters(%{}, %{subjects: :me}, current_user: nil)
      %{subjects: nil}

      # 4: Handling filters that don't require parameterization
      iex> parameterize_filters(%{activity_types: ["like"]}, %{}, current_user: "bob")
      %{activity_types: ["like"]}
  """
  def parameterize_filters(filters, parameters, opts) when is_struct(parameters),
    do: parameterize_filters(filters, Enums.struct_to_map(parameters), opts)

  def parameterize_filters(filters, parameters, opts) when is_list(filters),
    do: parameterize_filters(Map.new(filters), parameters, opts)

  def parameterize_filters(filters, parameters, opts) do
    parameters =
      parameters
      |> debug()
      |> Enum.map(fn
        {k, v} when is_list(v) ->
          # TODO: optimise by not iterating over params already set in filters
          existing_v = ed(filters, k, :none) |> debug("existing?")

          {k,
           if existing_v == :none or existing_v == v or List.wrap(existing_v) == v do
             Enum.map(v, &replace_parameters(&1, filters, opts))
             |> List.flatten()
             |> debug("replaced")
           else
             existing_v
           end}

        {k, v} ->
          existing_v = ed(filters, k, :none) |> debug("existing?")

          {k,
           if existing_v == :none or existing_v == v or List.wrap(v) == existing_v do
             replace_parameters(v, filters, opts)
             |> debug("replaced")
           else
             existing_v
           end}
      end)
      |> Map.new()

    Map.merge(filters, parameters)
  end

  @doc """
  Replaces parameters in the filter value with the actual values from `opts`.

  ## Examples

      # Replacing a `me` parameter with the current user
      iex> replace_parameters(:me, %{}, current_user: %{id: "alice"})
      %{id: "alice"}

      # Replacing a `:current_user` parameter with the current user only if available
      iex> replace_parameters(:current_user, %{}, current_user: nil)
      nil

      # Replacing a `by` parameter with the a value from the filters
      iex> replace_parameters(:by, %{by: %{id: "alice"}}, [])
      %{id: "alice"}

      # Replacing a `by` parameter with the a value from the opts
      iex> replace_parameters(:by, %{}, by: %{id: "alice"})
      %{id: "alice"}

      # (Currently disabled:) Replacing a `:by` parameter with the current user as a fallback
      # iex> replace_parameters(:by, %{}, current_user: %{id: "alice"})
      # %{id: "alice"}

      # Failing with `:current_user_required` parameter if we have no current user
      iex> replace_parameters(:current_user_required, %{}, current_user: nil)
      ** (Bonfire.Fail.Auth) You need to log in first.

      # Handling a parameter that is in the opts
      iex> replace_parameters(:type, %{}, type: "post")
      "post"

      # Handling a parameter that is in the filters
      iex> replace_parameters(:type, %{type: "post"}, [])
      "post"

      # Handling a parameter that is in the filters with string key
      iex> replace_parameters(:type, %{"type"=> "post"}, [])
      "post"

      # # Handling a string key parameter that is in the filters
      # iex> replace_parameters("type", %{type: "post"}, [])
      # "post"

      # # Handling a string key parameter that is in the opts - FIXME
      # iex> replace_parameters("type", %{}, type: "post")
      # "post"

      # Handling a parameter that is not in the opts
      iex> replace_parameters(:unknown, %{}, current_user: "bob")
      :unknown
  """
  def replace_parameters(:current_user, _filters, opts) do
    current_user(opts)
  end

  def replace_parameters(:me, _filters, opts) do
    current_user(opts)
  end

  # the audiences the reader hides notifications from, for the view that shows them (the Hidden chip)
  def replace_parameters(:my_hidden_audiences, _filters, opts),
    do: Bonfire.Social.Notifications.hidden_audiences(opts)

  # the reader's own stereotype circles, for a circle filter relative to them (who they follow, who follows them)
  def replace_parameters(stereotype, _filters, opts)
      when stereotype in [:my_followed, :my_followers] do
    stereotype = if stereotype == :my_followed, do: :followed, else: :followers

    maybe_apply(
      Bonfire.Boundaries.Circles,
      :stereotype_circle_ids_for,
      [current_user(opts), [stereotype]],
      fallback_return: []
    )
  end

  def replace_parameters(:current_user_required, _filters, opts) do
    current_user_required!(opts)
  end

  def replace_parameters(:by, filters, opts) do
    e(filters, :by, fn ->
      debug(
        filters,
        "parameter `:by` was not found in filters"
      )

      e(opts, :by, fn ->
        error(
          opts,
          "parameter `:by` was not found in filters or opts, defaulting to current_user if available instead"
        )

        # current_user(opts)

        raise "Dunno who's feed to show"
      end)
    end)
  end

  def replace_parameters(value, filters, opts) do
    ed(filters, value, fn ->
      ed(opts, value, fn ->
        warn(filters, "parameter #{inspect(value)} was not found in filters")
        error(opts, "parameter #{inspect(value)} was not found (in filters or) opts")
        value
      end)
    end)
  end

  def preloads_from_filters_rules do
    # Default Rules, TODO: move to config
    Config.get([__MODULE__, :preload_rules], %{},
      name: l("Preload Rules"),
      description: l("Rules for preloading data based on filters (technical setting).")
    )
  end

  def preloads_by_context_rules do
    # Default Rules, TODO: move to config
    Config.get([__MODULE__, :preload_by_context], %{},
      name: l("Context Preload Rules"),
      description: l("Rules for preloading data based on context (technical setting).")
    )
  end

  def contextual_preloads_from_filters(
        feed_filters,
        context,
        context_rules \\ preloads_by_context_rules()
      ) do
    preloads_from_filters =
      preloads_from_filters(feed_filters)

    # |> debug("all preloads for filter")

    case context_rules[context] do
      context_preloads when is_list(context_preloads) and context_preloads != [] ->
        context_preloads = MapSet.new(context_preloads)

        preloads_from_filters
        |> Enum.filter(&MapSet.member?(context_preloads, &1))

      nil ->
        preloads_from_filters
    end
    |> debug("contextual (#{inspect(context)}) preloads for filter")
  end

  @doc """
  Computes the list of preloads to apply based on the provided filters.
  Returns a list of preload atoms.

  Uses rules defined in configuration rather than code.

  Multiple rules can match and their preloads will be merged, with exclusions applied last.

  ## Examples

      iex> filters = %{feed_name: "remote"}
      iex> preloads_from_filters(filters) |> Enum.sort()
      [:quote_tags, :with_creator, :with_media, :with_object_more, :with_object_peered, :with_parent, :with_replied, :with_reply_to, :with_subject, :with_thread_post]

      iex> filters = %{subjects: ["alice"]}
      iex> preloads_from_filters(filters) |> Enum.sort()
      [:quote_tags, :with_creator, :with_media, :with_object_more, :with_object_peered, :with_parent, :with_replied, :with_reply_to, :with_thread_post]

      iex> filters = %{feed_name: "unknown"}
      iex> preloads_from_filters(filters) |> Enum.sort()
      [:quote_tags, :with_creator, :with_media, :with_object_more, :with_object_peered, :with_parent, :with_replied, :with_reply_to, :with_subject, :with_thread_post]

  """
  def preloads_from_filters(feed_filters, filter_rules \\ preloads_from_filters_rules()) do
    preload_rules_from_filters(feed_filters, filter_rules)
    |> merge_rules()
    |> apply_exclusions()
    |> Enum.sort()
  end

  defp preload_rules_from_filters(feed_filters, rules) do
    Enum.filter(rules, fn {_name, %{match: rule_match}} ->
      matches_filter?(rule_match, feed_filters)
    end)
  end

  @doc """
  Match feed filters against rule criteria.

  ## Examples

      iex> matches_filter?(%{types: "*"}, %{types: "post"})
      true

      iex> matches_filter?(%{types: ["post", "comment"]}, %{types: ["comment", "reaction"]})
      true

      iex> matches_filter?(%{types: "post"}, %{types: ["comment", "post"]})
      true

      iex> matches_filter?(%{types: :post}, %{types: ["comment", "post"]})
      true

      iex> matches_filter?(%{types: "post"}, %{types: [:comment, :post]})
      true

      iex> matches_filter?(%{types: ["post"]}, %{types: "post"})
      true

      iex> matches_filter?(%{types: "post"}, %{types: "comment"})
      false

      iex> matches_filter?(%{types: :post}, %{types: "post"})
      true
  """
  def matches_filter?(rule_match_criteria, feed_filters) when is_map(feed_filters) do
    Enum.all?(rule_match_criteria, fn {key, rule_value} ->
      with filter_value <- ed(feed_filters, key, nil) do
        cond do
          is_nil(rule_value) and is_nil(filter_value) ->
            true

          is_nil(filter_value) ->
            false

          # Wildcard match
          rule_value == "*" ->
            true

          # Direct match
          filter_value == rule_value ->
            true

          # Both are lists - check for any intersection
          is_list(rule_value) and is_list(filter_value) ->
            rule_set = MapSet.new(rule_value, &normalize_value/1)
            filter_set = MapSet.new(filter_value, &normalize_value/1)
            not MapSet.disjoint?(rule_set, filter_set)

          # Rule is list, filter is single - check membership
          is_list(rule_value) ->
            MapSet.new(rule_value, &normalize_value/1)
            |> MapSet.member?(normalize_value(filter_value))

          # Filter is list, rule is single - check membership
          is_list(filter_value) ->
            MapSet.new(filter_value, &normalize_value/1)
            |> MapSet.member?(normalize_value(rule_value))

          # String equality after normalization
          true ->
            normalize_value(filter_value) == normalize_value(rule_value)
        end
      end
    end)
  end

  def matches_filter?(_, _), do: false

  # Helper to normalize values to strings for comparison
  defp normalize_value(value) when is_binary(value), do: value
  defp normalize_value(value), do: to_string(value)

  defp merge_rules([]), do: %{include: [], exclude: []}

  defp merge_rules(rules) do
    Enum.reduce(rules, %{include: [], exclude: []}, fn {_name, rule}, acc ->
      %{
        include: acc.include ++ Map.get(rule, :include, []),
        exclude: acc.exclude ++ Map.get(rule, :exclude, [])
      }
    end)
  end

  defp apply_exclusions(%{include: includes, exclude: excludes}) do
    includes
    |> MapSet.new()
    |> MapSet.difference(MapSet.new(excludes))
    |> MapSet.to_list()
  end

  def preload_presets do
    Config.get(
      [__MODULE__, :preload_presets],
      [],
      name: l("Feed Preload Presets"),
      description: l("Predefined preload settings for feeds (technical setting).")
    )
  end

  @doc """
  Maps high-level preload keys to their corresponding detailed preload lists.

  ## Examples

      # Single preload key
      iex> map_activity_preloads([:feed]) |> Enum.sort()
      [
        :with_creator,
        :with_media,
        :with_object_more,
        :with_replied,
        :with_subject
      ]

      # Multiple preload keys
      iex> map_activity_preloads([:feed, :notifications]) |> Enum.sort()
      [:notifications, :with_creator, :with_media, :with_object_more, :with_replied, :with_subject]

      # With :all key it includes all defined preloads
      iex> map_activity_preloads([:all]) |> Enum.sort()
      [
        :maybe_with_labelled,
        :quote_tags,
        :tags,
        :with_creator,
        :with_media,
        :with_object_more,
        :with_parent,
        :with_post_content,
        :with_replied,
        :with_reply_to,
        :with_seen,
        :with_subject,
        :with_verb
      ]

      # With unknown key
      iex> map_activity_preloads([:unknown_key])
      [:unknown_key]

      # Empty list returns empty list
      iex> map_activity_preloads([])
      []

      # Removes duplicates when preload lists overlap
      iex> map_activity_preloads([:posts, :posts_with_thread]) |> Enum.sort()
      [:posts_with_thread, :with_post_content, :with_subject]
  """
  def map_activity_preloads(
        preloads,
        already_preloaded \\ [],
        preload_presets \\ preload_presets()
      )

  def map_activity_preloads(preloads, already_preloaded, preload_presets)
      when (is_list(preloads) and is_list(preload_presets)) or is_map(preload_presets) do
    already_preloaded = MapSet.new(already_preloaded || [])

    if Enum.member?(preloads, :all) do
      Enums.fun(preload_presets, :keys)
    else
      preloads
      |> do_filter_already_preloaded(already_preloaded)
    end
    |> do_map_preloads(preload_presets, MapSet.new())
    # TODO: optimise
    |> do_filter_already_preloaded(already_preloaded)
  end

  defp do_map_preloads(preloads, mappings, seen) when is_list(preloads) do
    preloads
    |> Enum.flat_map(fn preload ->
      if MapSet.member?(seen, preload) do
        # Prevent infinite recursion
        []
      else
        case ed(mappings, preload, nil) do
          expanded when is_list(expanded) ->
            # Add current preload to seen set to prevent cycles
            seen = MapSet.put(seen, preload)
            # Recursively expand any mapped keys in the result
            do_map_preloads(expanded, mappings, seen)

          _ ->
            # Not a mapped key, return as-is
            [preload]
        end
      end
    end)
    |> Enum.uniq()
  end

  def filter_already_preloaded(preloads, already_preloaded) do
    already_preloaded = MapSet.new(already_preloaded || [])

    (preloads || [])
    |> Enum.reject(&(is_nil(&1) or MapSet.member?(already_preloaded, &1)))
  end

  defp do_filter_already_preloaded(preloads, already_preloaded) do
    (preloads || [])
    |> Enum.reject(&(is_nil(&1) or MapSet.member?(already_preloaded, &1)))
  end
end
