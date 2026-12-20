defmodule Bonfire.Social.Feeds do
  @moduledoc """
  Helpers to create or query (though that's usually done through `Bonfire.Social.FeedActivities`) feeds.

  This is the [context](https://hexdocs.pm/phoenix/contexts.html) for `Bonfire.Data.Social.Feed`, a virtual schema with just one field:
  - id
  """

  use Bonfire.Common.Utils
  use Arrows
  use Untangle
  # import Ecto.Query
  import Bonfire.Social
  import Untangle
  alias Bonfire.Data.Identity.Character
  alias Bonfire.Data.Social.Feed
  alias Bonfire.Social.Graph.Follows
  alias Bonfire.Social.Objects
  alias Bonfire.Me.Characters

  @global_feeds %{
    "public" => [:guest, :local],
    "public_remote" => [:guest, :activity_pub],
    "local" => [:local]
  }

  @behaviour Bonfire.Common.ContextModule
  @behaviour Bonfire.Common.QueryModule
  def schema_module, do: Feed

  @doc "Whether content widgets (top discussions, recent articles, polls, the spotlight…) show only what was posted on this instance. An instance setting, so that each widget's list can stay cached once for everyone."
  def widget_origin_local? do
    Bonfire.Common.Config.declare_and_get(
      [
        category: :identity_visitors,
        order: 4,
        name: l("Widgets show"),
        description:
          l(
            "Whether widgets such as top discussions, recent articles, polls and the spotlight show only what was posted on this instance, or content from everywhere."
          ),
        scopes: [:instance],
        type: {:enum, [:everywhere, :local]},
        labels: %{
          everywhere: l("Content from everywhere"),
          local: l("Only content from this instance")
        }
      ],
      [__MODULE__, :widget_origin],
      :everywhere
    ) in [:local, "local"]
  end

  @doc "The filters a content widget adds to its feed, per `widget_origin_local?/0`."
  def widget_origin_filters, do: if(widget_origin_local?(), do: %{origin: :local}, else: %{})

  @doc "The part of a content widget's cache key that its origin setting changes, so a change shows at once."
  def widget_origin_key, do: if(widget_origin_local?(), do: "local", else: "all")

  @doc """
  Leaves out of `query` what came from another instance, per `widget_origin_local?/0`, for a content widget whose query is not a feed: each `{binding, field}` is an id (eg. the object, its creator) that must not be a remote one, ie. have no `Peered` row.
  """
  def maybe_widget_local_only(query, refs) do
    import Ecto.Query, only: [from: 2, where: 3]

    if widget_origin_local?() do
      remote_ids = from(p in Bonfire.Data.ActivityPub.Peered, select: p.id)

      Enum.reduce(refs, query, fn {binding, field}, query ->
        where(query, [{^binding, x}], field(x, ^field) not in subquery(remote_ids))
      end)
    else
      query
    end
  end

  def feed_presets(opts) do
    if current_user = current_user(opts) do
      Settings.get([__MODULE__, :feed_presets], [],
        current_user: current_user,
        name: l("Feed Presets"),
        description: l("Predefined feed configurations.")
      )
    else
      Config.get([__MODULE__, :feed_presets], [],
        name: l("Feed Presets"),
        description: l("Predefined feed configurations available to users.")
      )
    end
  end

  @doc """
  Normalizes string and legacy atom feed names for comparison.

  ## Examples

      iex> normalize_feed_name("  Test ")
      "test"

      iex> normalize_feed_name(:test)
      "test"

      iex> normalize_feed_name(nil)
      nil
  """
  def normalize_feed_name(name) when is_binary(name) do
    name
    |> String.trim()
    |> String.downcase()
  end

  def normalize_feed_name(nil), do: nil

  def normalize_feed_name(name) when is_atom(name) do
    name
    |> Atom.to_string()
    |> normalize_feed_name()
  end

  def normalize_feed_name(_name), do: nil

  @doc """
  The presets to offer somebody, which is not every preset that exists.

  A preset declared `hidden: true` is for code to ask for by name, not for a person to pick: the notifications-class feed is one query the Mastodon API needs and nothing anybody would choose from a list. `feed_preset_if_permitted/2` still finds it, so hiding it costs nothing but its place in the pickers.
  """
  def feed_presets_permitted(opts) do
    Bonfire.Social.Feeds.feed_presets(opts)
    |> Enum.filter(fn {_slug, preset} ->
      e(preset, :hidden, nil) != true and
        case check_feed_preset_permitted(preset, opts) |> debug(inspect(preset)) do
          true -> true
          _error -> false
        end
    end)
    |> localise_tree(__MODULE__)
  end

  def feed_preset_if_permitted(%{feed_name: name}, opts) when is_atom(name) or is_binary(name) do
    feed_preset_if_permitted(name, opts)
  end

  def feed_preset_if_permitted(%{feed_name: {name, _}}, opts)
      when is_atom(name) or is_binary(name) do
    feed_preset_if_permitted(name, opts)
  end

  def feed_preset_if_permitted(name, opts)
      when not is_nil(name) and not is_boolean(name) and not is_struct(name) do
    presets = feed_presets(opts)

    case e(presets, Types.maybe_to_atom(name), nil) do
      nil ->
        debug(presets, "Feed `#{inspect(name)}` not found")
        {:error, :not_found}

      preset ->
        case check_feed_preset_permitted(preset, opts) do
          # true -> {:ok, localise_tree(preset, __MODULE__)}
          # replaced: a saved feed also takes the filters of the feed it was saved from
          true ->
            with {:ok, preset} <- with_base_filters(preset, name, opts) do
              {:ok, localise_tree(preset, __MODULE__)}
            end

          other ->
            other
        end
    end
  end

  def feed_preset_if_permitted(other, _opts) do
    debug(other, "Feed preset name is not valid")
    {:error, :not_found}
  end

  @doc """
  `:ok` unless the preset is about one character (it takes `by:`, eg. `user_activities`) and `opts[:subject_user]` is nil, then `{:error, :not_found}`. Use it before loading such a feed for a URL whose character is missing or resolved to none, as `FeedLoader` raises without one. Costs no query.

  Limits: it checks only that a character was given, not that the viewer may see it (`FeedLoader` does that with the feed's boundaries).
  """
  def require_subject(preset, opts) do
    if by_parameterized?(preset) and is_nil(opts[:subject_user]) do
      {:error, :not_found}
    else
      :ok
    end
  end

  @doc """
  Scopes a preset that does not take `by:` (eg. `recent_discussions`) to the feeds `opts[:subject_user]`'s own page shows: for a group, its outbox and its subtopics' (`Bonfire.Classify.Categories.group_feed_ids_with_subtopics/2`, one extra query), else the character's outbox, put in `opts[:feed_ids]`. Without it such a preset ignores the character and serves the whole instance.

  Returns `opts` unchanged when there is no character, or when the preset takes `by:` (it scopes itself). Limits: only a group's subtopics are added, not other related feeds; a character with no outbox gets no `:feed_ids`, so its feed is not scoped. For a group feed the GraphQL API calls `group_feed_ids_with_subtopics/2` directly.
  """
  def scope_to_subject_feeds(preset, opts) do
    character = opts[:subject_user]

    cond do
      is_nil(character) or by_parameterized?(preset) ->
        opts

      Types.object_type(character, only_schemas: true) == Bonfire.Classify.Category ->
        feed_ids =
          maybe_apply(Bonfire.Classify.Categories, :group_feed_ids_with_subtopics, [
            character,
            [current_user: opts[:current_user]]
          ])

        Enums.maybe_put(opts, :feed_ids, feed_ids)

      true ->
        Enums.maybe_put(opts, :feed_ids, e(character, :character, :outbox_id, nil))
    end
  end

  defp by_parameterized?(preset) do
    (preset[:parameterized] || %{})
    |> Map.values()
    |> List.flatten()
    |> Enum.member?(:by)
  end

  # A saved feed's `filters.feed_name` names the feed it was saved from (its base), and the saved filters merge over the base's. Built-in presets are not resolved, as some name another feed in their filters (eg. `my_requests`). A name that is no preset leaves the saved filters as they are
  defp with_base_filters(%{built_in: true} = preset, _name, _opts), do: {:ok, preset}

  defp with_base_filters(%{filters: filters} = preset, name, opts) do
    case e(filters, :feed_name, nil) do
      base when is_atom(base) and not is_nil(base) and base != :custom ->
        if to_string(base) == to_string(name) do
          {:ok, preset}
        else
          case feed_preset_if_permitted(base, opts) do
            {:ok, %{filters: base_filters}} ->
              # a saved feed takes only its base's filters: the base's `opts`, `base_query_fun`, `parameterized` and `current_user_required` don't carry over, which is fine for the last two (saved filters are already parameterized, and only their signed-in owner loads them), but a base that relies on `opts` or `base_query_fun` behaves differently once saved
              {:ok,
               Map.put(
                 preset,
                 :filters,
                 Enums.merge_as_map(base_filters, without_runtime_ids(filters))
               )}

            {:error, :not_found} ->
              {:ok, preset}

            other ->
              other
          end
        end

      _ ->
        {:ok, preset}
    end
  end

  defp with_base_filters(preset, _name, _opts), do: {:ok, preset}

  # Feed ids a page worked out for its reader are no part of a saved feed: feeds saved before they were kept apart hold them, frozen at the time of saving. They are dropped, and a filter whose value names `:feed_ids` (eg. a scope meaning "the groups given in `feed_ids`") is dropped too, so it takes the base's value
  defp without_runtime_ids(filters) do
    filters
    |> Map.new()
    |> Map.delete(:feed_ids)
    |> Map.reject(fn {_key, value} -> :feed_ids in List.wrap(value) end)
  end

  # Preset `name`/`description` and the `assigns` display keys (`page_title`/`feed_title`/`feedback_*`)
  # use `l/1` in `RuntimeConfig.config/0`, so they're frozen to the boot locale. `localise_tree/3`
  # re-translates them per-request against the `bonfire_social` domain — the single point of
  # translation, applied at both preset-fetch chokepoints above.

  defp check_feed_preset_permitted(nil, _opts), do: {:error, :not_found}

  defp check_feed_preset_permitted(preset, opts) do
    case preset do
      # NOTE: the order of these matters

      %{instance_permission_required: verbs} ->
        Bonfire.Boundaries.can?(current_user(opts), verbs, :instance) || {:error, :not_permitted}

      %{current_user_required: true} ->
        if !current_user(opts), do: {:error, :unauthorized}, else: true

      _ ->
        true
    end
  end

  @doc """
  Determines the feed IDs to publish based on the provided parameters.

  ## Examples

  ### When called with the `"admins"` boundary:

      iex> Bonfire.Social.Feeds.feed_ids_to_publish(nil, "admins", nil)
      [] # List of admin feed IDS

  ### When called with a different boundary and some optional feeds:

      > Bonfire.Social.Feeds.feed_ids_to_publish(me, "public", %{reply_to: true}, [some_feed_id])
      [] # List of feed IDs for the provided boundary
  """
  def feed_ids_to_publish(me, boundary, assigns, notify_feeds \\ nil)

  def feed_ids_to_publish(_me, "admins", _, _) do
    admins_notifications()
    |> debug("posting to admin feeds")
  end

  def feed_ids_to_publish(me, boundary, assigns, notify_feeds) do
    fan_out_feed_ids(
      me,
      boundary,
      e(assigns, :mentions, []),
      e(assigns, :reply_to, :created, :creator, nil),
      e(assigns, :reply_to, :replied, :thread, :id, nil),
      notify_feeds: notify_feeds,
      skip_global_feeds: e(assigns, :options, :skip_global_feeds, nil)
    )
  end

  @doc """
  THE single source of truth for "boundary + context → feed ids". Both `feed_ids_to_publish/4`
  (the Epic Act path, from the epic's `assigns`) and `target_feeds/3` (the publish/federation-ingest
  path, from a changeset or object) extract their context — mentions, reply_to_creator, thread_id —
  and delegate here, so the two can never drift apart again (plan: local-remote-feeds.md Phase 0).

  `boundary` is a boundary preset name. `opts` may carry `:notify_feeds` (precomputed notify feeds
  that OVERRIDE the computed ones — the Act passes these) and `:to_feeds` (extra custom feeds, via
  `maybe_custom_feeds/1`). The notify pipeline is `notifications_feeds_of_this/4`
  (boundary-aware `within_boundary` filtering + uniform user resolution), and the creator's own
  notifications feed is always dropped (no self-notify).
  """
  def fan_out_feed_ids(
        creator,
        boundary,
        mentions \\ [],
        reply_to_creator \\ nil,
        thread_id \\ nil,
        opts \\ []
      )

  def fan_out_feed_ids(creator, boundary, mentions, reply_to_creator, thread_id, opts),
    do: fan_out_feeds(creator, boundary, mentions, reply_to_creator, thread_id, opts).all

  @doc """
  Same as `fan_out_feed_ids/6`, but also returns which of those feeds are notifications-class.

  The fan-out already knows: notifying is two of the entries it concatenates. Keeping the answer
  saves every later reader from working it out again, whether that is the notify job deciding
  whether there is anyone to notify at all, or a caller wanting to publish without
  notifying. Returns `%{all: [feed_id], notifications: [feed_id]}`, where `notifications` is a
  subset of `all`.
  """
  def fan_out_feeds(
        creator,
        boundary,
        mentions \\ [],
        reply_to_creator \\ nil,
        thread_id \\ nil,
        opts \\ []
      )

  def fan_out_feeds(_creator, "admins", _mentions, _reply_to_creator, _thread_id, _opts) do
    admins = admins_notifications()
    %{all: admins, notifications: admins, notify_users: []}
  end

  def fan_out_feeds(creator, boundary, mentions, reply_to_creator, thread_id, opts) do
    own_notifications = feed_id(:notifications, creator)

    # the people, where we resolved them: notifying is done per person, so passing them on saves turning their feed ids back into them later. Empty when the caller precomputed feeds, or for the circle path below, and then whoever notifies resolves the feeds instead
    {notify_users, wrote_above} =
      if opts[:notify_feeds],
        do: {List.wrap(opts[:notify_users]), List.wrap(opts[:wrote_above])},
        else:
          users_and_wrote_above(creator, boundary, mentions, reply_to_creator, [],
            thread_id: thread_id,
            ancestors: opts[:ancestors]
          )

    notifications =
      [
        # notifications of reply_to creator + mentions (boundary-filtered), unless the caller
        # precomputed them (the Act passes `notify[:notify_feeds]`)
        opts[:notify_feeds] || notify_feeds(notify_users),
        # when the caller sets `notify_to_circles` (e.g. a deliberate share), also ping the explicit
        # `to_circles` recipients — their notifications feed, which also surfaces in their home feed
        if(opts[:notify_to_circles],
          do: feed_ids(:notifications, maybe_from_opts(opts, :to_circles, [])),
          else: []
        )
      ]
      |> flatten_feed_ids(own_notifications)

    all =
      [
        maybe_custom_feeds(opts) || [],
        # thread feed (TODO: so the thread can be followed)
        # thread_id,
        # author's timeline
        maybe_my_outbox_feed_id(creator, boundary),
        # guest/local/federated instance feeds for this boundary class (origin-aware when addressed)
        global_feed_ids(creator, boundary, opts),
        notifications
      ]
      |> flatten_feed_ids(own_notifications)
      |> debug("fan-out feed ids")

    %{
      all: all,
      notifications: notifications,
      notify_users: notify_users,
      wrote_above: wrote_above
    }
  end

  defp flatten_feed_ids(lists, own_notifications) do
    lists
    |> List.flatten()
    |> Enum.uniq()
    # avoid self-notifying (do_target_feeds did this explicitly; the Act relies on `mentioned_others/2` and `Bells.subscribers/2` leaving the author out)
    |> Enum.reject(&(&1 == own_notifications))
    |> Enums.filter_empty([])
  end

  @doc """
  Returns the feed ID of the outbox depending on the boundary. 

  ## Examples

  ### When the boundary is `"public"`:

      > Bonfire.Social.Feeds.maybe_my_outbox_feed_id(me, "public")
      # Feed ID of the outbox

  ### When the boundary is `"mentions"` or `"admins"`:

      > Bonfire.Social.Feeds.maybe_my_outbox_feed_id(me, "mentions")
      nil
  """
  def maybe_my_outbox_feed_id(me, boundary) do
    if boundary != "admins" do
      case my_feed_id(:outbox, me) do
        nil ->
          warn("Cannot find my outbox to publish!")
          nil

        id ->
          debug(boundary, "Publishing to my outbox, boundary")
          id
      end
    else
      debug(boundary, "Not publishing to my outbox, boundary")
      nil
    end
  end

  # `skip_global_feeds` (eg. an incoming Mastodon "unlisted" post): no instance-wide feed, only its author's outbox (their profile) and its followers' feeds, while its boundary still lets anyone read it
  defp global_feed_ids(creator, boundary, opts) do
    if opts[:skip_global_feeds] == true do
      []
    else
      do_global_feed_ids(creator, boundary, opts)
    end
  end

  defp do_global_feed_ids(creator, boundary, opts) do
    if opts[:feed_addressing] || Config.get([__MODULE__, :feed_addressing], false) do
      addressed_feed_ids(creator, boundary, opts)
    else
      Config.get([__MODULE__, :global_feeds], @global_feeds)
      |> Map.get(boundary, [])
      |> Enum.map(&named_feed_id/1)
    end
  end

  # origin×boundary bucket for a NEW write. Public/local/public_remote are origin-determined by the
  # boundary preset itself; only the custom catch-all needs the author's origin (`is_local?`) to split
  # `local_custom` vs `remote_custom` — a remote non-public ingest also gets a custom boundary, and the
  # fetcher service character classifies as remote, so this routes remote content to the remote bucket.
  defp addressed_feed_ids(_creator, "public", _opts), do: [named_feed_id(:local_public)]
  defp addressed_feed_ids(_creator, "local", _opts), do: [named_feed_id(:local_instance_only)]
  defp addressed_feed_ids(_creator, "public_remote", _opts), do: [named_feed_id(:remote_public)]
  defp addressed_feed_ids(_creator, "admins", _opts), do: []

  defp addressed_feed_ids(creator, _custom, opts) do
    # config `:addressing_origin_by` picks whose locality decides for mixed-locality activities (boosts/quotes): `:subject` (the actor's feed) or `:object` (the referenced content's origin). Falls back to the subject when `:object` is set but no object was passed.
    origin_thing =
      case opts[:addressing_origin_by] || Config.get([__MODULE__, :addressing_origin_by], :object) do
        :object -> maybe_from_opts(opts, :object, nil) || creator
        _ -> creator
      end

    if is_local?(origin_thing),
      do: [named_feed_id(:local_custom)],
      else: [named_feed_id(:remote_custom)]
  end

  @doc """
  The feed NAMES (atoms) that make up each multi-bucket feed concept. 

  Note the singular `named_feed_id` gives the ONE legacy id for a name (`named_feed_id(:local)` = 3SERS), so it and `feed_names(:local)` (= all local buckets) are complementary, not the same thing.

    * `:local` — legacy `:local` ∪ local buckets
    * `:remote` — legacy `:activity_pub` ∪ remote buckets
    * `:public` — guest-visible: legacy `:guest` ∪ the public buckets
    * `:custom_boundaries` — custom content, both origins (local `to_circles`/`mentions` ∪ non-public remote ingests)
    * `:explore` — all activities: guest ∪ local ∪ remote
  """
  def feed_names(:local), do: [:local, :local_public, :local_instance_only]
  def feed_names(:remote), do: [:activity_pub, :remote_public]
  def feed_names(:public), do: [:guest, :local_public, :remote_public]
  def feed_names(:custom_boundaries), do: [:local_custom, :remote_custom]
  def feed_names(:explore), do: [:guest | feed_names(:local) ++ feed_names(:remote)]

  @doc """
  The bucket feed ids that a `visibility` filter value (an atom, a string or a list of them) stands for: `:public` is `[:guest, :local_public, :remote_public]`, `:local_instance_only` its one bucket (it has no `feed_names/1` clause, so it is resolved as a single named feed), `:custom_boundaries` is `[:local_custom, :remote_custom]`. A list is the union.

  Limit: an unknown value stands for no bucket, so a query on only it matches nothing. `FeedFilters` validation rejects those first.
  """
  def visibility_feed_ids(visibility) do
    visibility
    |> List.wrap()
    |> Enum.flat_map(fn
      :public ->
        named_feed_ids(:public)

      :custom_boundaries ->
        named_feed_ids(:custom_boundaries)

      :local_instance_only ->
        List.wrap(named_feed_id(:local_instance_only))

      other ->
        warn(other, "not a known visibility")
        []
    end)
    |> Enum.uniq()
  end

  @doc """
  The bucket ids that an `origin` filter value reads under `feed_origin_strategy: :addressed`: a signed-in viewer reads all the buckets of the origin (legacy ids included), a guest only its public one. `nil` when the origin is not `:local` or `:remote` (eg. instances), as those are not told by a bucket.
  """
  def origin_feed_ids(origin, opts) do
    origin = List.wrap(origin)

    cond do
      :local in origin ->
        if current_user(opts), do: named_feed_ids(:local), else: [named_feed_id(:local_public)]

      :remote in origin ->
        if current_user(opts), do: named_feed_ids(:remote), else: [named_feed_id(:remote_public)]

      true ->
        nil
    end
  end

  @doc """
  The origin×boundary bucket ids that the origin filter (`Activities.maybe_filter/3` `:origin`) covers.

  When a feed query carries BOTH an `origin` filter and an explicit feed-id list, these ids are stripped
  from the list (the origin filter already scopes locality), leaving only non-locality ids (e.g. a group
  outbox) to apply alongside the origin filter. See `FeedLoader.feed_query/3`.
  """
  def locality_feed_ids, do: named_feed_ids(:local) ++ named_feed_ids(:remote)

  @doc """
  Generates a list of notification feed IDs based on mentions and replies.

  ## Examples

  ### When there are mentions and a reply to creator:

      > Bonfire.Social.Feeds.notifications_feeds_of_this(me, "public", ["mention1"], "creator_id")
      # List of notification feed IDs

  ### When no mentions and no reply to creator:

      > Bonfire.Social.Feeds.notifications_feeds_of_this(me, "local", [], nil)
      # List of notification feed IDs for local boundary
  """
  def notifications_feeds_of_this(
        me,
        boundary,
        mentions,
        reply_to_creator,
        to_circles \\ []
      ) do
    users_to_notify_of_this(me, boundary, mentions, reply_to_creator, to_circles)
    |> notify_feeds()
  end

  @doc """
  The users a post notifies, boundary-filtered, before they are reduced to feed ids: whoever it replies to, whoever it mentions, and whoever enabled a bell (`Bonfire.Notify.Bells`): for a new post, on its author or on a group it is posted in (`opts[:in]`); for a reply, on its thread (`opts[:thread_id]`, the thread's first post).

  The one place both publishing paths ask (the Act's `to_notify_of_this/6`, and `fan_out_feeds/6` for everything else), so bells reach notifications feeds and delivery alike. Bell subscribers go through the same boundary filter as mentions.

  Callers that only want somewhere to write rows take `notifications_feeds_of_this/5`;
  this exists because whoever is going to notify these people needs the people, and resolving them
  once here is cheaper than turning feed ids back into users later.
  """
  def users_to_notify_of_this(
        me,
        boundary,
        mentions,
        reply_to_creator,
        to_circles \\ [],
        opts \\ []
      ) do
    {users, _wrote_above} =
      users_and_wrote_above(me, boundary, mentions, reply_to_creator, to_circles, opts)

    users
  end

  # the users to notify, and, of those following the discussion, the ids of the ones who wrote the post they follow it by: what tells a reply below something they wrote from one in a discussion they only follow (`Activities.experienced_as/3`'s `wrote_above:`), known from the query that found them
  defp users_and_wrote_above(me, boundary, mentions, reply_to_creator, to_circles, opts) do
    named =
      mentioned_others(me, mentions)
      |> debug("filtered")
      |> within_boundary(boundary, to_circles)

    {subscribers, wrote_above} = bell_subscribers(me, boundary, reply_to_creator, opts)

    # not through the custom-boundary rule above, which keeps only those named in `to_circles` and so would drop every subscriber of a post with its own boundaries (a group's posts, for one). Whether a subscriber may read the post is checked at delivery and when their feed is read, as for anyone
    bells = within_boundary(subscribers, if(boundary == "local", do: "local", else: "public"), [])

    users =
      (named ++
         bells ++ moderators_of_mentioned_service_character(boundary, mentions, to_circles))
      # someone both mentioned and with a bell on the author is one person to notify
      |> Enum.uniq_by(&id/1)
      |> debug("users to notify")

    {users, wrote_above}
  end

  # A post that mentions the instance's federation bot is for the people who can moderate the instance too. Only where they can read it: a post anyone may read, or a `mentions` one, for which `Acls.mentions_grants/3` grants them. For any other boundary (an incoming private post has none: its readers are the `to_circles`, which include them: `AdapterUtils.recipients_boundary_circles/4`) only those `to_circles` names. Not through the boundary filter above, which keeps only those named in `to_circles`
  defp moderators_of_mentioned_service_character(boundary, mentions, _to_circles)
       when boundary in ["public", "public_remote", "local", "mentions"],
       do: moderators_if_mentioned_service_character(mentions)

  defp moderators_of_mentioned_service_character(_boundary, mentions, to_circles) do
    granted = to_circles |> List.wrap() |> Enum.reject(&is_tuple/1) |> Enum.map(&id/1)

    mentions
    |> moderators_if_mentioned_service_character()
    |> Enum.filter(&(id(&1) in granted))
  end

  defp moderators_if_mentioned_service_character(mentions),
    do:
      maybe_apply(
        Bonfire.Federate.ActivityPub.AdapterUtils,
        :moderators_if_service_character,
        [mentions],
        fallback_return: []
      )
      |> List.wrap()

  # whoever enabled a bell on the author or a group the post is in, for a new post, or on any post above a reply: a bell on a person or group covers new posts, not replies, which belong to the threads they are in, and a bell on a post covers the replies below it, however deep (the thread's first post is the top of every path, so a thread bell covers the whole thread). The author of the post being answered is here too, through the bell their post rang when they wrote it. Not for a post only its mentions may read, since the boundary filter lets everyone it is given through for those, and a subscriber was not mentioned
  # Returns `{subscribers, wrote_above_ids}`, the ids only for a reply
  defp bell_subscribers(_me, "mentions", _reply_to_creator, _opts), do: {[], []}

  defp bell_subscribers(me, _boundary, nil = _reply_to_creator, opts),
    do: {bell_subscribers_of([me | List.wrap(opts[:in])], me), []}

  defp bell_subscribers(me, _boundary, _reply_to_creator, opts) do
    case Enums.filter_empty(List.wrap(opts[:ancestors]) ++ List.wrap(opts[:thread_id]), []) do
      [] ->
        {[], []}

      object_ids ->
        with_authorship = bell_subscribers_of(Enum.uniq(object_ids), me, authorship: true)

        {Enum.map(with_authorship, &elem(&1, 0)),
         for({subscriber, true} <- with_authorship, do: id(subscriber))}
    end
  end

  defp bell_subscribers_of(object_ids, author, opts \\ []),
    do:
      maybe_apply(Bonfire.Notify.Bells, :subscribers, [object_ids, author, opts],
        fallback_return: []
      )
      |> List.wrap()

  def to_notify_of_this(
        me,
        boundary,
        mentions,
        reply_to_creator,
        to_circles \\ [],
        opts \\ []
      ) do
    {users, wrote_above} =
      users_and_wrote_above(me, boundary, mentions, reply_to_creator, to_circles, opts)

    %{
      # kept as well as their feeds, so whoever notifies them doesn't have to look them up again
      notify_users: users,
      notify_feeds: notify_feeds(users),
      # carried to the fan-out, which reads each recipient's experience with it
      wrote_above: wrote_above
      # nothing reads it, and it cost a settings read and an account preload per notified user on every post. The email preference will be read by `Bonfire.Notify.Preferences.enabled?/3` on the `:email` channel, when there is an email channel
      # notify_emails: notify_emails(users)
    }
    |> debug("to notify")
  end

  # whoever the post names, but its author. The author of the post being answered used to be added here too, and is now notified through their bell on it (`bell_subscribers/4`), which they can turn off for that post
  defp mentioned_others(me, mentions) do
    my_id = Enums.id(me)

    # ([reply_to_creator] ++ mentions)
    mentions
    # avoid self-notifying
    |> Enum.reject(&(Enums.id(&1) == my_id))
  end

  defp within_boundary(users, boundary, to_circles) do
    # Drop unresolved entries: a mention can be a bare id string rather than a user struct
    # (e.g. a group posts to itself via `mentions: [group_id]`, which drives tagging/auto-boost
    # into the group feed but is not a user to notify). Passing a bare id to `maybe_preload`
    # raises `BadMapError`, so reject them here — as the `public_remote` branch already did.
    users = Enum.reject(users, &(is_nil(&1) || is_binary(&1)))

    # debug(epic, act, users, "users going in")
    cond do
      boundary in ["public", "mentions"] ->
        users
        |> filter_empty([])
        # `prune: true` because this list is legitimately heterogeneous: a mention resolves to a `User` or to a bare `Needle.Pointer`, and a post in a group mentions the GROUP alongside whoever it replies to. A batch preload spanning two schemas raises, so fit the preload to each schema present rather than to the first
        |> repo().maybe_preload([:character, :settings], prune: true)

      boundary in ["public_remote"] ->
        users
        |> repo().maybe_preload([:character, :settings], prune: true)

      boundary == "local" ->
        users
        |> filter_empty([])
        |> repo().maybe_preload([:character, :peered, :settings], prune: true)
        # notify only local users
        |> Enum.filter(&is_local?/1)

      true ->
        # for custom boundaries we should only notify mentions & reply_to_creator IF they are included in the object's boundaries
        # TODO: check also if they can read the object otherwise (for example, by being member of an included circle)

        to_circles_ids = Enums.ids(to_circles)

        users
        |> filter_empty([])
        |> Enum.filter(&(id(&1) in to_circles_ids))
        |> repo().maybe_preload([:character, :settings], prune: true)
    end

    # |> debug()
  end

  defp notify_feeds(users) do
    users
    |> Enum.map(&feed_id(:notifications, &1))
    |> Enums.filter_empty([])
    |> Enum.uniq()
  end

  # unused, see `to_notify_of_this/5`
  # defp notify_emails(users) do
  #   users
  #   |> Enum.filter(
  #     &(Settings.get([:email_notifications, :reply_or_mentions], false,
  #         context: &1,
  #         name: l("Email on Mentions/Replies"),
  #         description: l("Get email notifications for replies or mentions.")
  #       )
  #       |> debug("notify_enabled?"))
  #   )
  #   |> repo().maybe_preload(accounted: [account: [:email]])
  #   |> Enum.map(&e(&1, :accounted, :account, :email, :email_address, nil))
  #   |> Enums.filter_empty([])
  #   |> Enum.uniq()
  # end

  @doc """
  Determines the target feeds for a given changeset, creator, and options.

  ## Examples

  ### When given a changeset:

      > Bonfire.Social.Feeds.target_feeds(changeset, creator, opts)
      # List of target feed IDs based on the changeset

  ### When given an object:

      > Bonfire.Social.Feeds.target_feeds(object, creator, opts)
      # List of target feed IDs based on the object
  """
  def target_feeds(changeset_or_object, creator, opts),
    do: target_feeds_classified(changeset_or_object, creator, opts).all

  @doc """
  Same as `target_feeds/3`, but keeps the notifications-class subset (see `fan_out_feeds/6`).

  What publishes and what notifies are different questions, and the fan-out answers both at once, so
  a caller that needs to know whether anyone is being notified doesn't have to ask again.
  """
  def target_feeds_classified(%Ecto.Changeset{} = changeset, creator, opts) do
    # extract context from the (not-yet-inserted) changeset, then delegate to the shared interpreter
    mentions = e(changeset, :changes, :post_content, :changes, :mentions, [])

    reply_to_creator =
      e(changeset, :changes, :replied, :changes, :replying_to, :created, :creator, nil)

    thread_id =
      e(changeset, :changes, :replied, :changes, :thread_id, nil) ||
        e(changeset, :changes, :replied, :changes, :replying_to, :thread_id, nil)

    fan_out_feeds(
      creator,
      maybe_from_opts(opts, :boundary, opts),
      mentions,
      reply_to_creator,
      thread_id,
      with_ancestors(opts, e(changeset, :changes, :replied, :changes, :path, nil))
    )
  end

  def target_feeds_classified(%{} = object, creator, opts) do
    object =
      object
      |> repo().maybe_preload([replied: [reply_to: [created: :creator]]], prune: true)
      |> repo().maybe_preload(:tags, prune: true)

    tags = e(object, :tags, [])
    reply_to_creator = e(object, :replied, :reply_to, :created, :creator, nil)

    thread_id =
      e(object, :replied, :thread_id, nil) ||
        e(object, :replied, :reply_to, :thread_id, nil)

    # carry the published object so the `:addressing_origin_by == :object` policy can classify a
    # boost/ingest by the boosted/referenced object's locality (for original posts object==subject)
    opts = if(Keyword.keyword?(opts), do: Keyword.put(opts, :object, object), else: opts)

    fan_out_feeds(
      creator,
      maybe_from_opts(opts, :boundary, opts),
      tags,
      reply_to_creator,
      thread_id,
      with_ancestors(opts, e(object, :replied, :path, nil))
    )
  end

  def target_feeds_classified({_, %{} = object}, creator, opts),
    do: target_feeds_classified(object, creator, opts)

  # the posts above a reply, from the thread's first post to the one it answers, whose bells cover it (`bell_subscribers/4`)
  defp with_ancestors(opts, path) when is_list(opts) and is_list(path) and path != [],
    do: Keyword.put_new(opts, :ancestors, path)

  defp with_ancestors(opts, _), do: opts

  @doc """
  Retrieves custom feeds if specified in the options.

  ## Examples

  ### With custom feeds specified:

      iex> Bonfire.Social.Feeds.maybe_custom_feeds(to_feeds: ["custom_feed_id"])
      ["custom_feed_id"]
  """
  def maybe_custom_feeds(preset_and_custom_boundary),
    do:
      preset_and_custom_boundary
      # |> debug("preset_and_custom_boundary")
      |> maybe_from_opts(:to_feeds, [])

  def user_named_or_feed_id(name, opts) do
    if current_user = current_user(opts) do
      feed_id(name, current_user)
    end ||
      named_feed_id(name, opts)
  end

  @doc """
  Resolve the PubSub topic(s) for a `feedActivity` GraphQL subscription, given the
  subscription args (`%{feed_name: ...}` or `%{thread_id: ...}`) and the current
  user. Returns a list of feed/thread ids matching what `LivePush` broadcasts to:

    * a `thread_id` → that thread's topic
    * `feed_name: "my"` → the viewer's home feeds (`my_home_feed_ids/1`)
    * any other `feed_name` (`notifications`, `local`, `remote`, …) → its feed id

  Empty list when nothing resolves (e.g. a user feed requested without a user).
  """
  def subscription_topics(args, current_user) do
    cond do
      is_binary(args[:thread_id]) ->
        # Only subscribe to a thread the viewer can actually read — otherwise a
        # client could receive replies to a private/DM thread just by knowing its
        # id (the subscription delivers what LivePush publishes to the topic, with
        # no later per-activity boundary check). Empty = no topic = denied.
        case Objects.read(args[:thread_id], current_user: current_user) do
          {:ok, _} -> [args[:thread_id]]
          _ -> []
        end

      is_binary(args[:feed_name]) ->
        case Bonfire.Common.Types.maybe_to_atom(args[:feed_name]) do
          :my ->
            if(current_user, do: my_home_feed_ids(current_user: current_user), else: [])

          other ->
            # resolve the SAME way the query does (`named_feed_ids`) 
            named_feed_ids(other, current_user: current_user) |> List.wrap()
        end

      true ->
        []
    end
    |> List.flatten()
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  @doc """
  Gets the feed ID for a named feed.

  ## Examples

  ### For an existing named feed:

      iex> Bonfire.Social.Feeds.named_feed_id(:notifications, [])
      # Feed ID for notifications

  ### For a binary name:

      iex> Bonfire.Social.Feeds.named_feed_id("notifications", [])
      # Feed ID for notifications
  """
  def named_feed_id(name, opts \\ [])
  def named_feed_id(:explore, _), do: nil
  def named_feed_id(:remote, _), do: named_feed_id(:activity_pub)

  # origin×boundary feed buckets: the `_custom` buckets reuse the legacy feed ids (no separate pointer)
  def named_feed_id(:local_custom, _), do: named_feed_id(:local)
  def named_feed_id(:remote_custom, _), do: named_feed_id(:activity_pub)

  def named_feed_id(:notifications, opts) do
    if current_user = current_user(opts) do
      my_feed_id(:notifications, current_user)
    end
  end

  def named_feed_id(name, _) when is_atom(name) and not is_nil(name),
    do: Bonfire.Boundaries.Circles.get_id(name) || name

  def named_feed_id(name, _) when is_binary(name) do
    case maybe_to_atom(name) do
      named when is_atom(named) ->
        named_feed_id(named)

      _ ->
        warn("Feed: doesn't seem to be a named feed: #{inspect(name)}")
        nil
    end
  end

  @doc """
  The plural of `named_feed_id/2`: resolves a feed NAME to its feed id(s), use it for feeds that map to a list of buckets (e.g. `:local` → `[:local, :local_public, :local_instance_only]`). Returns a list of feed ids or an empty list if none are found.
  """
  def named_feed_ids(feed_name, opts \\ [])

  def named_feed_ids(concept, _opts)
      when concept in [:local, :remote, :public, :custom_boundaries, :explore],
      do: Enum.map(feed_names(concept), &named_feed_id/1)

  # the trending presets rank what explore lists
  def named_feed_ids(trending, opts) when trending in [:trending, :trending_links],
    do: named_feed_ids(:explore, opts)

  # everything somebody was notified about, wherever it was delivered: a direct message arrives in the inbox rather than the notifications feed, and it is still a notification
  def named_feed_ids(:notifications_class, opts), do: notifications_class_ids(opts)

  def named_feed_ids(feed_name, opts) when is_atom(feed_name) and not is_nil(feed_name) do
    case named_feed_id(feed_name, opts) || my_feed_id(feed_name, opts) do
      feed when is_binary(feed) or is_list(feed) ->
        feed

      itself when itself == feed_name ->
        my_feed_id(feed_name, opts)

      e ->
        error(e, "not a known feed: `#{inspect(feed_name)}`")
        nil
    end
  end

  @doc """
  Generates the home feed IDs for a user, including extra feeds if specified.

  ## Examples

  ### With socket options and extra feeds:

      > Bonfire.Social.Feeds.my_home_feed_ids(socket_or_opts, [extra_feed_id])
      # List of home feed IDs including extra feeds

  ### Without socket options:

      > Bonfire.Social.Feeds.my_home_feed_ids(_, [extra_feed_id])
      # List of home feed IDs including extra feeds
  """
  @decorate time()
  def my_home_feed_ids(socket_or_opts, extra_feeds \\ [])
  # TODO: make configurable if user wants notifications included in home feed

  def my_home_feed_ids(socket_or_opts, extra_feeds) do
    # debug(my_home_feed_ids_user: socket_or_opts)

    current_user = current_user(socket_or_opts)

    if current_user do
      # include my outbox
      # |> debug("my_outbox_id")
      my_outbox_id =
        if Bonfire.Common.Settings.get(
             [Bonfire.Social.Feeds, :include, :outbox],
             true,
             current_user: current_user,
             name: l("Include my content"),
             description: l("Include my own posts in your feed.")
           ),
           do: my_feed_id(:outbox, current_user)

      # include my notifications?
      my_notifications_id =
        if Bonfire.Common.Settings.get(
             [Bonfire.Social.Feeds, :include, :notifications],
             true,
             current_user: current_user,
             name: l("Include Notifications"),
             description: l("Include notifications in my main feed.")
           ),
           do: my_feed_id(:notifications, current_user)

      extra_feeds = extra_feeds ++ [my_outbox_id] ++ [my_notifications_id]

      # include outboxes of everyone I follow
      with _ when not is_nil(current_user) <- current_user,
           follows when not is_nil(follows) <- maybe_module(Follows),
           followings when is_list(followings) <-
             follows.all_followed_outboxes(current_user,
               include_followed_categories:
                 Bonfire.Common.Settings.get(
                   [Bonfire.Social.Feeds, :include, :followed_categories],
                   true,
                   current_user: current_user,
                   name: l("Include Followed Categories"),
                   description: l("Include content from categories you follow in your feed.")
                 ),
               skip_boundary_check: true
             ) do
        # debug(followings, "followings")
        extra_feeds ++ followings
      else
        _e ->
          # debug(e: e)
          extra_feeds
      end
      |> Enums.filter_empty([])
      |> Enum.uniq()
    else
      # debug("no current user, just returning extra feeds")
      extra_feeds
    end

    # |> debug("final")
  end

  # TODO: shadowed by the clause above, which matches the same args
  # def my_home_feed_ids(_, extra_feeds), do: extra_feeds

  @doc """
  The feeds whose arrivals are *delivered* to somebody: their notifications feed, and their inbox.

  Two feeds rather than one because a direct message lands in the inbox and is still pushed, and because Mastodon models a DM as a `mention` notification, so its API has to see both or a DM is missing from the list and a fetch by its id answers "not found".

  **Not what the notification centre counts.** Bonfire keeps direct messages in `/messages`, with their own unread state, and the bell counts the notifications feed alone. So this answers "would this reach them as a notification", not "does this belong in their notifications feed", and the two have deliberately different answers.
  """
  def notifications_class_ids(user) do
    [my_feed_id(:notifications, user), my_feed_id(:inbox, user)]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  @doc """
  Retrieves the feed ID for a given type and subject.

  ## Examples

  ### For a user:

      > Bonfire.Social.Feeds.my_feed_id(:notifications, user)
      # Feed ID for notifications of the user
  """

  def my_feed_id(type, other) do
    case current_user(other) do
      nil ->
        debug(other, "no user found")
        nil

      current_user ->
        # debug(current_user, "looking up feed for user")
        feed_id(type, current_user)
    end
  end

  @doc """
  Retrieves a list of feed IDs based on the feed name and subjects.

  ## Examples

  ### For a list of subjects:

      > Bonfire.Social.Feeds.feed_ids(:notifications, [subject1, subject2])
      # List of notification feed IDs for the subjects

  ### For a single subject:

      > Bonfire.Social.Feeds.feed_ids(:notifications, subject)
      [feed_id]
  """
  def feed_ids(feed_name, for_subjects) when is_list(for_subjects) do
    # a list can mix loaded subjects with bare ids (a caller passing `context_id`, say), and
    # `maybe_preload` raises `BadMapError` on an id. Preload the structs in ONE call and leave the
    # ids alone — `feed_id/2` looks those up itself.
    {structs, ids} = Enum.split_with(filter_empty(for_subjects, []), &is_map/1)

    (repo().maybe_preload(structs, [:character]) ++ ids)
    |> Enum.map(&feed_id(feed_name, &1))
    |> List.flatten()
    |> filter_empty([])
  end

  def feed_ids(feed_name, for_subject), do: [feed_id(feed_name, for_subject)]

  @doc """
  Gets the feed ID for a given feed name and subject.

  ## Examples

  ### For a character:

      > Bonfire.Social.Feeds.feed_id(:notifications, character)
      # Feed ID for notifications of the character

  ### For a binary feed name:

      > Bonfire.Social.Feeds.feed_id("notifications", subject)
      # Feed ID for notifications
  """
  # def feed_id(type, for_subjects) when is_list(for_subjects), do: feed_ids(type, for_subjects)
  def feed_id(type, %{character: _} = object),
    do: object |> repo().maybe_preload(:character) |> e(:character, nil) |> feed_id(type, ...)

  def feed_id(feed_name, for_subject) do
    cond do
      is_binary(for_subject) ->
        with {:ok, character} <- Characters.get(for_subject) do
          feed_id(feed_name, character)
        else
          e ->
            error(e, "character not found, so no feed")
            nil
        end

      is_atom(feed_name) and is_map(for_subject) ->
        # debug(for_subject, "subject before looking for feed")

        # |> debug()
        feed_key(feed_name)
        |> e(for_subject, ..., nil)

      # || maybe_create_feed(feed_name, for_subject) # shouldn't be needed because feeds are cast into Character changeset

      # is_list(feed_name) ->
      #   Enum.map(feed_name, &feed_id!(user, &1))
      #   |> Enum.reject(&is_nil/1)

      is_binary(feed_name) ->
        case maybe_to_atom(feed_name) do
          feed_name when is_atom(feed_name) ->
            feed_id(feed_name, for_subject)

          _ ->
            error(for_subject, "Could not get #{inspect(feed_name)} feed_id for")
            nil
        end

      true ->
        error(for_subject, "Could not get #{inspect(feed_name)} feed_id for")
        nil
    end
  end

  @doc """
  Gets the feed ID for a given feed name and subject, raising an error if not found.

  ## Examples

  ### For a valid feed:

      > Bonfire.Social.Feeds.feed_id!(:notifications, subject)
      # Feed ID for notifications

  ### For an invalid feed:

      > Bonfire.Social.Feeds.feed_id!(:invalid, subject)
      ** (RuntimeError) Expected feed name and user or character, got :invalid
  """
  def feed_id!(feed_name, for_subject) do
    feed_id(feed_name, for_subject) ||
      raise "Expected feed name and user or character, got #{inspect(feed_name)}"
  end

  @typedoc "Names a predefined feed attached to a user"
  @type feed_name :: :inbox | :outbox | :notifications

  defp feed_key(:my), do: :inbox_id
  defp feed_key(:inbox), do: :inbox_id
  defp feed_key(:outbox), do: :outbox_id
  defp feed_key(:notifications), do: :notifications_id
  # just in case
  defp feed_key(:notification), do: :notifications_id

  defp feed_key(other) do
    debug(other, "Unknown feed key")
    nil
  end

  @doc """
  Checks if a creator notification should be sent for a subject.

  ## Examples

  ### When creator is different:

      > Bonfire.Social.Feeds.maybe_creator_notification(subject, other_creator)
      [{:notifications, other_creator}]

  ### When creator is the same:

      > Bonfire.Social.Feeds.maybe_creator_notification(subject, subject)
      []
  """
  def maybe_creator_notification(subject, object_creator, opts \\ []) do
    if is_nil(object_creator) do
      debug("Creator notification: no creator found, returning empty list")
      []
    else
      if id(subject) != id(object_creator) and
           (opts[:local] != false or Bonfire.Social.federating?(object_creator)) do
        debug("Creator notification: notifying creator #{inspect(id(object_creator))}")
        [notifications: object_creator]
      else
        debug("Creator notification: skipping (same user or federation check failed)")
        []
      end
    end
  end

  @doc """
  Gets the inbox feed ID of the creator of the given object.

  ## Examples

  ### For an object:

      > Bonfire.Social.Feeds.inbox_of_obj_creator(object)
      # Inbox feed ID of the object's creator
  """
  def inbox_of_obj_creator(object) do
    # |> debug
    Objects.preload_creator(object) |> Objects.object_creator() |> feed_id(:notifications, ...)
  end

  # def admins_inboxes(), do: Bonfire.Me.Users.list_admins() |> admins_inboxes()
  # def admins_inboxes(admins) when is_list(admins), do: Enum.map(admins, fn x -> admin_inbox(x) end)
  # def admin_inbox(admin) do
  #   admin = admin |> repo().maybe_preload([:character]) # |> debug
  #   #|> debug()
  #   e(admin, :character, :inbox_id, nil)
  #     || feed_id(:inbox, admin)
  # end

  @doc """
  Retrieves the notifications feed IDs for all admins.
  """
  def admins_notifications(),
    do:
      Bonfire.Me.Users.list_admins()
      |> repo().maybe_preload([:character])
      |> admins_notifications()

  @doc """
  Retrieves the notifications feed IDs for the provided admin(s).

  ## Examples

  ### For an admin:

      > Bonfire.Social.Feeds.admin_notifications(admin)
      # Notifications feed ID for the admin

  ### For a list of admins:

      > Bonfire.Social.Feeds.admins_notifications([admin1, admin2])
      # List of notifications feed IDs for the admins
  """
  def admins_notifications(admins) when is_list(admins),
    do: Enum.map(admins, fn x -> admin_notifications(x) end)

  def admin_notifications(admin) do
    e(admin, :character, :notifications_id, nil) ||
      feed_id(:notifications, admin)
  end

  @doc """
  Creates a feed for the given subject if it doesn't already exist.

  ## Examples

  ### For a new feed:

      > Bonfire.Social.Feeds.maybe_create_feed(:notifications, subject)
      {:ok, feed_id}

  ### For an existing feed:

      > Bonfire.Social.Feeds.maybe_create_feed(:notifications, existing_subject)
      {:ok, existing_feed_id}
  """
  def maybe_create_feed(type, for_subject) do
    with feed_id when is_binary(feed_id) <- create_box(type, for_subject) do
      # debug(for_subject)
      debug(
        "created new #{inspect(type)} with id #{inspect(feed_id)} for #{inspect(uid(for_subject))}"
      )

      feed_id
    else
      e ->
        error("could not find or create feed (#{inspect(e)}) for #{inspect(uid(for_subject))}")
        nil
    end
  end

  # Creates an inbox or outbox for a character.
  #
  # ## Examples
  #
  #     > Bonfire.Social.Feeds.create_box(:inbox, %Character{id: 1})
  #     {:ok, box_id}
  #
  #     > Bonfire.Social.Feeds.create_box(:outbox, %Character{id: 2})
  #     {:ok, box_id}
  defp create_box(type, %Character{id: _} = character) do
    # TODO: optimise using cast_assoc?
    with {:ok, %{id: feed_id} = _feed} <- create(),
         {:ok, _character} <- save_box_feed(type, character, feed_id) do
      feed_id
    else
      e ->
        debug(e, "could not create_box")
        nil
    end
  end

  defp create_box(_type, other) do
    debug(other, "no clause match for function create_box")
    nil
  end

  defp save_box_feed(:outbox, character, feed_id) do
    Characters.update(character, %{outbox_id: feed_id})
  end

  defp save_box_feed(:inbox, character, feed_id) do
    Characters.update(character, %{inbox_id: feed_id})
  end

  defp save_box_feed(:notifications, character, feed_id) do
    Characters.update(character, %{notifications_id: feed_id})
  end

  # @doc "Create a new generic feed"
  defp create() do
    do_create(%{})
  end

  # @doc "Create a new feed with a specific ID"
  # defp create(%{id: id}) do
  #   do_create(%{id: id})
  # end

  defp do_create(attrs) do
    repo().put(changeset(attrs))
  end

  defp changeset(activity \\ %Feed{}, %{} = attrs) do
    Feed.changeset(activity, attrs)
  end
end
