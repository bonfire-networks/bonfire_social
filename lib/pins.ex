defmodule Bonfire.Social.Pins do
  @moduledoc """
  Mutate or query pins (which make an activity or object appear at the beginning of feeds or other lists).

  This module provides functionality to manage and query pins, including creating, deleting, and listing pins.

  Pins are implemented on top of the `Bonfire.Data.Edges.Edge` schema (see `Bonfire.Social.Edges` for shared functions)
  """

  # alias Bonfire.Data.Identity.User
  alias Bonfire.Data.Social.Pin
  # alias Bonfire.Data.Social.PinCount
  # alias Bonfire.Boundaries.Verbs

  alias Bonfire.Social.Activities
  alias Bonfire.Social.Edges
  alias Bonfire.Social.Feeds
  # alias Bonfire.Social.FeedActivities
  alias Bonfire.Social
  alias Bonfire.Social.Objects

  alias Bonfire.Social.Edges
  alias Bonfire.Social.Objects
  alias Bonfire.Social.Feeds

  import Ecto.Query
  alias Bonfire.Social
  use Bonfire.Common.Utils
  use Bonfire.Common.Repo

  # TODO: check for :pin boundary verb instead?
  @boundary_verb :boost

  # `is_struct/2` rather than matching `%Category{}`: this extension compiles without bonfire_classify
  # a group pinned to someone's sidebar: a private bookmark, so no `:boost`, no activity, no notification, never federated
  defguardp sidebar_pin?(object) when is_struct(object, Bonfire.Classify.Category)

  # a post pinned in a group or topic: moderators decide, and it federates as the moderator to the group's `featured`
  defguardp group_scope?(scope) when is_struct(scope, Bonfire.Classify.Category)

  @behaviour Bonfire.Common.QueryModule
  @behaviour Bonfire.Common.ContextModule
  def schema_module, do: Pin
  def query_module, do: __MODULE__

  @behaviour Bonfire.Federate.ActivityPub.FederationModules
  def federation_module,
    do: [
      "Pin",
      {"Create", "Pin"},
      {"Undo", "Pin"},
      {"Delete", "Pin"},
      # owns the Mastodon-compatible `featured` collection (a user's pinned objects):
      # served via collection_items/collection_total, mutated via Add/Remove
      {:collection, "featured"},
      {"Add", "featured"},
      {"Remove", "featured"}
    ]

  defp instance_scope,
    do: Bonfire.Boundaries.Circles.get_id(:local) || "3SERSFR0MY0VR10CA11NSTANCE"

  @doc "Subject id for instance-wide pins (the local instance circle, or a fallback constant)."
  def instance_scope_id, do: instance_scope()

  @spotlight_cache_key "instance_pins_activities"

  @doc """
  The spotlight: the instance's pinned activities that `opts[:current_user]` may see. Instance-wide data that rarely changes, so cached for 6 hours, once for guests and once for everyone signed in, each loaded as that circle (`Bonfire.Boundaries.Circles.query_as_circle/1`), so a pinned post that only local users may see never reaches a guest; the widget then drops what each viewer may not see, eg. from someone they blocked. Forgotten whenever an instance pin changes. Takes the standard `:cache` opt (eg. `cache: :reset`, which forgets both lists).
  """
  def list_spotlight_activities(opts \\ []) do
    opts = to_options(opts)

    if opts[:cache] == :reset do
      forget_spotlight()
    else
      {circle, as_circle_opts} =
        Bonfire.Boundaries.Circles.query_as_circle(current_user(opts))

      Bonfire.Common.Cache.maybe_apply_cached(
        &do_list_spotlight_activities/1,
        [as_circle_opts],
        opts
        |> Keyword.delete(:current_user)
        |> Keyword.put_new(:expire, :timer.hours(6))
        |> Keyword.put(:cache_key, spotlight_cache_key(circle))
      )
    end
  end

  defp do_list_spotlight_activities(as_circle_opts) do
    list_pinned_activities(
      :instance,
      [limit: 5] ++
        as_circle_opts ++
        [
          # loaded as a circle, not a user, so no viewer for `Activities` to match subjects against
          skip_err: true,
          # the spotlight is a content widget, so it follows the instance's choice of local only or everywhere
          widget_origin: true
        ]
    )
    |> e(:edges, [])
  end

  defp spotlight_cache_key(circle, origin \\ Bonfire.Social.Feeds.widget_origin_key()),
    do: "#{@spotlight_cache_key}:#{circle}:#{origin}"

  defp forget_spotlight do
    for circle <- [:guest, :local],
        origin <- ["local", "all"],
        do: Bonfire.Common.Cache.remove(spotlight_cache_key(circle, origin))

    # and the copies of the Spotlight's embed that guests and other sites are served
    maybe_apply(Bonfire.UI.Common.Widgets, :bust_embed, [:instance_pinned], fallback_return: nil)

    :ok
  end

  defp forget_spotlight({:ok, _} = result) do
    forget_spotlight()
    result
  end

  defp forget_spotlight(result), do: result

  @doc "The PubSub topic a scope's pin changes go out on: `:instance` for the spotlight and the groups pinned to everyone's sidebar, else the pins' subject (a group, a topic, a user). Pages that show a scope's pins subscribe to it."
  def pins_topic(:instance), do: pins_topic(instance_scope())
  def pins_topic(scope), do: "pins:#{uid(scope) || scope}"

  @doc "The topics carrying group and sidebar pin changes for a viewer: the instance's, and the viewer's own."
  def group_pins_topics(user_id), do: [pins_topic(:instance), pins_topic(user_id)]

  # sent from the context rather than the UI handler, so that pins made without the UI are heard too, as `forget_spotlight/1` is
  defp broadcast_change({:ok, _} = result, scope, object) do
    Bonfire.Common.PubSub.broadcast(
      pins_topic(scope),
      {{Bonfire.Social.Pins.LiveHandler, :pins_changed},
       %{
         scope_id: uid(scope) || scope,
         object_id: uid(object) || object,
         kind: pinned_kind(object)
       }}
    )

    result
  end

  defp broadcast_change(result, _scope, _object), do: result

  # what was pinned, so each surface reloads only for its own kind: `:unknown` when there's only an id (a reorder)
  defp pinned_kind(object) when is_binary(object), do: :unknown
  defp pinned_kind(object), do: if(sidebar_pin?(object), do: :group, else: :post)

  defp pins_ranked_query(subjects, scope) do
    from(p in Pin,
      join: e in Bonfire.Data.Edges.Edge,
      as: :edge,
      on: e.id == p.id,
      left_join: r in Bonfire.Data.Assort.Ranked,
      as: :ranked,
      on: r.item_id == e.object_id and r.scope_id == ^scope,
      where: e.subject_id in ^List.wrap(subjects)
    )
  end

  @doc "Instance-pinned object ids, in admin order (`rank_pin(_, :instance, pos)`), unranked last."
  def instance_pinned_object_ids do
    scope = instance_scope()

    pins_ranked_query([scope], scope)
    |> order_by([edge: e, ranked: r], asc_nulls_last: r.rank, asc: e.id)
    |> select([edge: e], e.object_id)
    |> repo().many()
    |> Enum.uniq()
  end

  @doc """
  Ordered object ids for a user's groups sidebar, fetched in ONE query: instance-pinned groups first
  (admin order via `rank_pin`), then the user's own pins (newest first). No boundary check.
  """
  def sidebar_pinned_object_ids(user) do
    scope = instance_scope()
    subjects = Enum.uniq(Enum.reject([scope, uid(user)], &is_nil/1))

    {instance, user_rows} =
      pins_ranked_query(subjects, scope)
      |> select([edge: e, ranked: r], {e.subject_id, e.object_id, r.rank, e.id})
      |> repo().many()
      |> Enum.split_with(fn {subject_id, _, _, _} -> subject_id == scope end)

    instance_ids =
      instance
      |> Enum.sort_by(fn {_, _, rank, edge_id} -> {is_nil(rank), rank, edge_id} end)
      |> Enum.map(&elem(&1, 1))
      |> Enum.uniq()

    instance_set = MapSet.new(instance_ids)

    user_ids =
      user_rows
      |> Enum.sort_by(fn {_, _, _, edge_id} -> edge_id end, :desc)
      |> Enum.map(&elem(&1, 1))
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(instance_set, &1))

    instance_ids ++ user_ids
  end

  defp skip_federation?(pinned), do: sidebar_pin?(pinned)

  @doc """
  Checks if an object is pinned by the instance.

  ## Parameters

    - scope: The scope to check for pinning (eg. `:instance` or a user)
    - object: The object to check for pinning.

  ## Examples

      iex> Bonfire.Social.Pins.pinned?(:instance, %Post{id: "post123"})
      true

      iex> Bonfire.Social.Pins.pinned?(%User{id: "user123"}, %Post{id: "post456"})
      false
  """
  def pinned?(:instance, object),
    do: Edges.exists?(__MODULE__, instance_scope(), object, skip_boundary_check: true)

  def pinned?(scope, object),
    do: Edges.exists?(__MODULE__, scope, object, skip_boundary_check: true)

  @doc "Which of `scopes` (ids or structs) `object` is pinned in, as a `MapSet` of their ids, in one query (eg. for a menu offering several places to pin it)."
  def pinned_in(scopes, object),
    do: Edges.batch_subjects_exist?(Pin, object, Enum.map(scopes, &uid/1))

  @doc """
  Retrieves a Pin edge between a subject and an object.

  ## Parameters

    - subject: The subject (usually a user) of the Pin edge.
    - object: The object that was pinned.
    - opts: Additional options for the query (optional).

  ## Examples

      iex> Bonfire.Social.Pins.get(%User{id: "user123"}, %Post{id: "post456"})
      {:ok, %Pin{}}

  """
  def get(subject, object, opts \\ []),
    do: Edges.get(__MODULE__, subject, object, opts)

  @doc """
    Similar to `get/3`, but raises an error if the Pin edge is not found.
  """
  def get!(subject, object, opts \\ []),
    do: Edges.get!(__MODULE__, subject, object, opts)

  @doc """
  Lists pins by a specific subject.

  ## Parameters

    - subject: The subject (usually a user) who created the pins.
    - opts: Additional options for the query (optional).

  ## Examples

      iex> Bonfire.Social.Pins.by_pinner(%User{id: "user123"})
      [%Pin{}, ...]

  """
  def by_pinner(%{} = subject, opts \\ []),
    do:
      (opts ++ [subjects: subject])
      |> query([current_user: subject] ++ List.wrap(opts))
      |> repo().many()

  @doc """
  Lists pins of a specific object.

  ## Parameters

    - object: The object that was pinned.
    - opts: Additional options for the query (optional).

  ## Examples

      iex> Bonfire.Social.Pins.by_pinned(%Post{id: "post456"})
      [%Pin{}, ...]

  """
  def by_pinned(%{} = object, opts \\ []),
    do: (opts ++ [objects: object]) |> query(opts) |> repo().many()

  @doc """
  Creates a pin for an object.

  ## Parameters

    - pinner: The user creating the pin.
    - object: The object to be pinned.
    - scope: The scope of the pin (eg. `:instance`, optional).
    - opts: Additional options for creating the pin (optional).

  ## Examples

      iex> Bonfire.Social.Pins.pin(%User{id: "user123"}, %Post{id: "post456"})
      {:ok, %Pin{}}

      iex> Bonfire.Social.Pins.pin(%User{id: "user123"}, %Post{id: "post456"}, :instance)
      {:ok, %Pin{}}

  """
  def pin(pinner, object, scope \\ nil, opts \\ [])

  def pin(pinner, object, :instance, opts) do
    if Bonfire.Boundaries.can?(pinner, :mediate, :instance) do
      pin(instance_scope(), object, nil, opts ++ [skip_boundary_check: true, to_feeds: []])
      |> forget_spotlight()
    else
      refused(l("to pin to the instance"))
    end
  end

  def pin(pinner, %{} = object, scope, opts) do
    if may_pin_object?(pinner, object, opts),
      do: pin_into(pinner, object, scope, opts),
      else: refused(l("to pin this"))
  end

  def pin(pinner, object, scope, opts) when is_binary(object) do
    scope = load_scope(scope)

    # the scope first, so a refused pin doesn't load the object
    with true <- may_pin_in?(pinner, scope, opts),
         {:ok, object} <-
           Bonfire.Common.Needles.get(object,
             current_user: pinner,
             skip_boundary_check: opts[:skip_boundary_check]
           ),
         # loaded with `:see` first, so a group by id is judged as the struct would be
         true <- may_pin_object?(pinner, object, opts) do
      do_pin_into(pinner, object, scope, opts)
    else
      _ -> refused(l("to pin this"))
    end
  end

  # a `Bonfire.Fail` rather than a string, so federation can tell a refusal that a retry won't change (it cancels the job) from an error
  defp refused(what), do: {:error, Bonfire.Fail.fail(:not_permitted, what)}

  defp may_pin_object?(pinner, object, opts),
    do:
      opts[:skip_boundary_check] == true or sidebar_pin?(object) or
        Bonfire.Boundaries.can?(pinner, @boundary_verb, object) == true

  defp pin_into(pinner, object, scope, opts) do
    scope = load_scope(scope)

    if may_pin_in?(pinner, scope, opts),
      do: do_pin_into(pinner, object, scope, opts),
      else: refused(l("to pin this"))
  end

  defp do_pin_into(pinner, object, scope, opts) do
    do_pin(scope || pinner, object, Keyword.put(opts, :pinned_by, pinner))
    |> broadcast_change(scope || pinner, object)
  end

  defp do_pin(pinner, %{} = pinned, opts) do
    skip_federation? = skip_federation?(pinned)
    # before `opts` is rebound below
    federate_as = federating_actor(pinner, opts)

    object_creator =
      opts[:object_creator] ||
        (
          # an incoming pin (`local: false`) asks whether the creator federates, which reads their settings
          pinned = Objects.preload_creator(pinned, creator_settings: opts[:local] == false)
          Objects.object_creator(pinned)
        )

    opts = [
      # TODO: make configurable
      boundary: "mentions",
      to_circles: [uid(object_creator)],
      # category pins are private sidebar markers — don't notify the group creator
      to_feeds:
        opts[:to_feeds] ||
          if(skip_federation?,
            do: [],
            else: Feeds.maybe_creator_notification(pinner, object_creator, opts)
          )
    ]

    case create(pinner, pinned, opts) do
      {:ok, pin} when skip_federation? ->
        {:ok, pin}

      {:ok, pin} ->
        # preload pinner + object `:peered` for federation's locality check; `prune`, since a thread scope is a post, with no character
        Social.maybe_federate_and_gift_wrap_activity(
          repo().maybe_preload(federate_as, [character: [:peered]], prune: true),
          repo().maybe_preload(pin,
            edge: [object: [:peered, created: [creator: [character: [:peered]]]]]
          )
        )

      {:error, e} ->
        case get(pinner, pinned, verbs: [:see]) do
          {:ok, pin} ->
            debug(pin, "the user already pinned this object")
            {:ok, pin}

          _ ->
            error(e)
            {:error, e}
        end
    end
  rescue
    e in Ecto.ConstraintError ->
      # `:see`, as above
      case get(pinner, pinned, verbs: [:see]) do
        {:ok, pin} ->
          debug(pin, "the user already pinned this object")
          {:ok, pin}

        _ ->
          error(e)
      end
  end

  # a group's or topic's pins federate as the moderator who pinned them, as Lemmy's do; other pins as their scope
  defp federating_actor(scope, opts) when group_scope?(scope), do: opts[:pinned_by]
  defp federating_actor(scope, _opts), do: scope

  @doc """
  Removes a pin for an object.

  ## Parameters

    - user: The user removing the pin.
    - object: The object to be unpinned.
    - scope: The scope of the pin (eg. `:instance`, optional).

  ## Examples

      iex> Bonfire.Social.Pins.unpin(%User{id: "user123"}, %Post{id: "post456"})
      {:ok, nil}

      iex> Bonfire.Social.Pins.unpin(%User{id: "user123"}, %Post{id: "post456"}, :instance)
      {:ok, nil}

  """
  def unpin(user, object, scope \\ nil)

  def unpin(user, object, :instance) do
    if Bonfire.Boundaries.can?(user, :mediate, :instance) do
      unpin(instance_scope(), object, nil)
      |> forget_spotlight()
    else
      refused(l("to pin to the instance"))
    end
  end

  def unpin(subject, %{} = pinned, scope) do
    if may_pin_in?(subject, scope),
      do: do_unpin(subject, pinned, scope || subject),
      else: refused(l("to unpin this"))
  end

  def unpin(subject, pinned, scope) when is_binary(pinned) do
    # removing a pin doesn't need a read-boundary check on the object, and `subject` may be the
    # instance scope (a circle id, not a real user) which would otherwise fail the load.
    with {:ok, pinned} <-
           Bonfire.Common.Needles.get(pinned, current_user: subject, skip_boundary_check: true) do
      unpin(subject, pinned, scope)
    end
  end

  @doc """
  Whether `pinner` may pin into (or unpin from) `scope`: their own pins (no scope, or themselves as the scope); the spotlight (`:instance`) if they hold `:mediate` on the instance; a group or topic they moderate (`:mediate` on the group, or a topic's group, through `Categories.moderates?/2`), since its members also hold `:pin`; or another scope where they hold `:pin`, such as a thread they started.

  The scope becomes the pin's subject and federates as that actor's `featured` collection, so holding `:boost` on the object isn't enough: without this, anyone could pin onto someone else's profile, thread or group.
  """
  def may_pin_in?(pinner, scope, opts \\ [])
  def may_pin_in?(_pinner, nil, _opts), do: true

  # the spotlight is for instance admins, while every user holds `:pin` on the instance
  def may_pin_in?(pinner, :instance, opts),
    do:
      opts[:skip_boundary_check] == true or
        Bonfire.Boundaries.can?(pinner, :mediate, :instance) == true

  def may_pin_in?(pinner, scope, opts) do
    scope = load_scope(scope)

    opts[:skip_boundary_check] == true or uid(scope) == uid(pinner) or
      if(group_scope?(scope),
        do:
          maybe_apply(Bonfire.Classify.Categories, :moderates?, [pinner, scope],
            fallback_return: false
          ) == true,
        else: Bonfire.Boundaries.can?(pinner, :pin, scope) == true
      )
  end

  # a bare id is loaded, so `may_pin_in?/3` can tell a group from a thread
  defp load_scope(scope) when is_binary(scope) do
    case Bonfire.Common.Needles.get(scope, skip_boundary_check: true) do
      {:ok, loaded} -> loaded
      _ -> scope
    end
  end

  defp load_scope(scope), do: scope

  defp do_unpin(subject, pinned, scope) do
    # federate a `Remove` from the owner's `featured` collection *before* deleting locally — the
    # Remove activity is built synchronously from the pin, so the pin row is safe to delete
    # afterwards. We force the Pins federation module and use `:remove` (not `:delete`, which
    # `Outgoing` intercepts into a generic object-`Delete` instead of a collection `Remove`).
    # category pins never federate, so skip the `Remove`
    with false <- skip_federation?(pinned),
         # `:see`: the scope's own pin, and the instance scope may pin what it can't read
         {:ok, pin} <- get(scope, pinned, verbs: [:see]) do
      # federate as the pinner (like `do_pin`), not `scope` which may be a bare container id (not a
      # valid AP actor); preload actor + object `:peered` for the locality check
      Social.maybe_federate(
        repo().maybe_preload(subject, character: [:peered]),
        :remove,
        repo().maybe_preload(pin,
          edge: [object: [:peered, created: [creator: [character: [:peered]]]]]
        ),
        nil,
        federation_module: __MODULE__
      )
    end

    # delete the Pin
    Edges.delete_by_both(scope, Pin, pinned)
    # delete the pin activity & feed entries
    Activities.delete_by_subject_verb_object(scope, :pin, pinned)
    |> broadcast_change(scope, pinned)

    # Note: the pin count is automatically decremented by DB triggers
  end

  @doc """
  Sets the rank/position of a pinned thing within a scope (idempotent upsert).

  `item` is the id you want to order and MUST match what the reader joins on — the groups sidebar
  ranks by the pinned OBJECT id (`Pins.instance_pinned_object_ids/0` joins `Ranked.item_id ==
  edge.object_id`), so pass the object id, not the Pin edge id.
  """
  def rank_pin(pin, :instance, position) do
    rank_pin(pin, instance_scope(), position)
    |> forget_spotlight()
  end

  def rank_pin(pin, scope, position) do
    scope_id = uid(scope)
    alias Bonfire.Data.Assort.Ranked

    # Ordering is keyed by `scope_id` (here the instance circle, or a user) with `rank_type_id` left
    # nil — the same convention `bonfire_poll` uses (it scopes by the question id). Distinct scope_ids
    # never share an ordering, so sidebar-pin order can't collide with other ranked features.
    #
    # Upsert: update the existing rank for this (item, scope) if present, else insert. Matching the
    # `[item_id, scope_id, rank_type_id]` unique index exactly needs an explicit `is_nil` (a keyword
    # `get_by(rank_type_id: nil)` would emit `= NULL`, which matches nothing). The old "poor man's
    # upsert" re-`update`d a pkey-less changeset on conflict → NoPrimaryKeyValueError.
    existing =
      repo().one(
        from(r in Ranked,
          where: r.item_id == ^pin and r.scope_id == ^scope_id and is_nil(r.rank_type_id)
        )
      )

    case existing do
      nil ->
        Ranked.changeset(%{item_id: pin, scope_id: scope_id, rank_set: position})
        |> repo().insert()

      existing ->
        Ranked.changeset(existing, %{rank_set: position}) |> repo().update()
    end
    |> broadcast_change(scope, pin)
  end

  defp query_base(filters, opts) do
    Edges.query_parent(Pin, filters, opts)

    # |> proload(edge: [
    #   # subject: {"pinner_", [:profile, :character]},
    #   # object: {"pinned_", [:profile, :character, :post_content]}
    #   ])
    # |> query_filter(filters)
  end

  def query([my: :pins], opts),
    do: query([subjects: current_user_required!(opts)], opts)

  def query(filters, opts) do
    query_base(filters, opts)
  end

  defp list_paginated(filters, opts) do
    query(filters, opts)
    |> repo().many_maybe_paginated(opts[:paginate?], opts)

    # |> Activities.query_object_preload_activity(:pin, :pinned_id, opts)
    # |> Activities.as_permitted_for(opts, [:see])
    # |> debug()
    # |> repo().many_paginated(opts)
    # |> maybe_load_pointer(opts[:load_pointer])
  end

  # TODO: unused, its only caller is the commented-out `maybe_load_pointer(opts[:load_pointer])` line in `list_paginated`
  # defp maybe_load_pointer(data, true),
  #   do: repo().maybe_preload(data, [edge: [:object]], skip_boundary_check: true)
  #
  # defp maybe_load_pointer(data, _), do: data

  @doc """
  Lists pins for the current user.

  ## Parameters

    - opts: Additional options for the query.

  ## Examples

      iex> Bonfire.Social.Pins.list_my(current_user: %User{id: "user123"})
      %{edges: [%Pin{}, ...], page_info: %{}}

  """
  def list_my(opts) do
    list_by(current_user_required!(opts), opts)
  end

  @doc """
  Lists pins for the instance.

  ## Parameters

    - opts: Additional options for the query.

  ## Examples

      iex> Bonfire.Social.Pins.list_instance_pins(limit: 10)
      %{edges: [%Pin{}, ...], page_info: %{}}

  """
  def list_instance_pins(opts) when is_list(opts) do
    opts = to_options(opts)

    list_by(
      instance_scope(),
      Keyword.put(opts, :preload, [:object_with_creator, :object_post_content])
    )
  end

  @doc """
  Lists the original activities for instance-pinned objects.

  Returns full activity structs (with preloaded subject, object, etc.) suitable
  for rendering with `ActivityLive`, rather than pin edge structs.

  ## Examples

      iex> Bonfire.Social.Pins.list_instance_pins_activities(current_user: %User{})
      %{edges: [%Activity{}, ...], page_info: %{}}

  """
  def list_instance_pins_activities(opts) when is_list(opts) do
    list_pinned_activities(
      :instance,
      Keyword.merge([limit: 5], to_options(opts)) ++ [skip_boundary_check: true]
    )
  end

  @doc """
  The activities pinned to `scope` (a group, topic, user, or `:instance`), in `rank_pin/3` order (unranked last, newest pin first), that the viewer may read, at most `opts[:limit]` (3).

  Returns the original (create) activities, for rendering with `ActivityLive`, rather than pin edges.
  """
  def list_pinned_activities(scope, opts \\ []) do
    opts = to_options(opts)
    scope_id = if scope == :instance, do: instance_scope(), else: uid(scope)
    create_verb_id = Activities.verb_id(:create)

    pins_ranked_query([scope_id], scope_id)
    |> join(:inner, [edge: e], a in Bonfire.Data.Social.Activity,
      as: :activity,
      on: a.object_id == e.object_id and a.verb_id == ^create_verb_id
    )
    # in the same query as the limit, so pins the viewer can't read don't use up places; a no-op with `skip_boundary_check` (the instance pins feed)
    |> Activities.as_permitted_for(opts, [:see, :read])
    |> then(fn query ->
      if opts[:widget_origin],
        do:
          Bonfire.Social.Feeds.maybe_widget_local_only(query, [
            {:activity, :object_id},
            {:activity, :subject_id}
          ]),
        else: query
    end)
    |> order_by([edge: e, ranked: r], asc_nulls_last: r.rank, desc: e.id)
    |> limit(^(opts[:limit] || 3))
    |> select([activity: a], a)
    |> repo().many()
    # `:with_object_peered` as in the feed's own default preloads: the card's Copy link and where the post came from are read from the object's `:peered`
    |> Activities.activity_preloads(
      [:default, :with_object_more, :with_subject, :with_media, :with_object_peered],
      opts
    )
    |> Enum.map(&%{activity: &1})
    |> then(&%{edges: &1, page_info: %{}})
  end

  @doc """
  Lists pins by a specific user.

  ## Parameters

    - by_user: The user whose pins to list.
    - opts: Additional options for the query (optional).

  ## Examples

      iex> Bonfire.Social.Pins.list_by(%User{id: "user123"})
      %{edges: [%Pin{}, ...], page_info: %{}}

  """
  def list_by(by_user, opts \\ [])
      when is_binary(by_user) or is_list(by_user) or is_map(by_user) do
    opts = to_options(opts)

    list_paginated(
      Edges.filters_from_opts(opts)
      |> Map.put(:subjects, by_user),
      opts
      |> Keyword.put_new(:preload, :object)
      |> Keyword.put(:subject_user, :by_user)
    )

    # list_paginated(
    #   Edges.filters_from_opts(opts) |> Map.put(:subjects, by_user),
    #   opts ++ [preload: [object: [created: [creator: [:profile, :character]]]]]
    # )

    # edges =
    #   for %{edge: %{} = edge} <- e(feed, :edges, []),
    #       do: edge |> Map.put(:verb, %{verb: "Pin"})

    # %{page_info: e(feed, :page_info, []), edges: edges}
  end

  @doc """
  Lists pinners of a specific object or objects.

  ## Parameters

    - object: The object or objects to find pinners for.
    - opts: Additional options for the query (optional).

  ## Examples

      iex> Bonfire.Social.Pins.list_of(%Post{id: "post456"})
      %{edges: [%Pin{}, ...], page_info: %{}}

  """
  def list_of(object, opts \\ [])
      when is_binary(object) or is_list(object) or is_map(object) do
    opts = to_options(opts)

    list_paginated(
      Edges.filters_from_opts(opts) |> Map.put(:objects, object),
      opts ++ [preload: :subject]
    )
  end

  defp create(pinner, pinned, opts) when sidebar_pin?(pinned) do
    # Sidebar preferences must not become activities, even in feeds without publication filters.
    Edges.changeset_base(Pin, pinner, pinned, opts)
    |> Bonfire.Boundaries.Acls.cast(pinner, opts)
    |> Objects.cast_creator_caretaker(pinner)
    |> Edges.insert(pinner, pinned)
  end

  defp create(pinner, pinned, opts) do
    Edges.insert(Pin, pinner, :pin, pinned, opts)
  end

  # def ap_publish_activity(subject, :delete, pin) do
  #   with {:ok, pinner} <-
  #          ActivityPub.Actor.get_cached(pointer: subject || pin.edge.subject_id),
  #        {:ok, object} <-
  #  ActivityPub.Object.get_cached(pointer: e(pin.edge, :object, nil)) do
  #     ActivityPub.unlike(%{actor: pinner, object: object})
  #   end
  # end

  # MLS-over-AP / Mastodon `featured`: this module owns the `featured` collection type. The generic
  # adapter routes `collection_items`/`collection_total` here by type (see
  # `Bonfire.Federate.ActivityPub.Adapter`). We return the owner's pinned objects' **pointer ids**;
  # the AP lib resolves ids → ap_ids/objects when serving (so no per-item lookups here).

  @doc "Member refs (pointer ids) of a user's `featured` collection — their pinned objects. Supports `limit:`/`offset:`."
  def collection_items(collection, opts \\ []) do
    pinned_object_ids(collection, opts) || []
  end

  @doc "`totalItems` for a `featured` collection."
  def collection_total(collection, _opts \\ []) do
    case featured_pins_subject(collection) do
      subject when is_binary(subject) -> pins_query(subject) |> repo().aggregate(:count)
      _ -> nil
    end
  end

  defp pinned_object_ids(collection, opts) do
    case featured_pins_subject(collection) do
      subject when is_binary(subject) ->
        pins_query(subject)
        |> select([_p, e], e.object_id)
        |> order_by([_p, e], desc: e.id)
        |> maybe_limit(opts[:limit])
        |> maybe_offset(opts[:offset])
        |> repo().many()

      _ ->
        nil
    end
  end

  # the `featured` collection id encodes the owner actor's id as its uuid → the pins subject.
  # The service/Application actor's featured maps to instance-wide pins (subject = instance scope).
  defp featured_pins_subject(collection) do
    with %{data: %{"id" => id}} <- collection,
         {:ok, "featured", uuid} <- ActivityPub.Utils.parse_collection_ap_id(id) do
      case ActivityPub.Utils.service_actor() do
        {:ok, %{id: ^uuid}} -> instance_scope()
        _ -> uuid
      end
    else
      _ -> nil
    end
  end

  defp pins_query(uuid) do
    from(p in Pin,
      join: e in Bonfire.Data.Edges.Edge,
      on: e.id == p.id,
      where: e.subject_id == ^uuid
    )
  end

  defp maybe_limit(query, limit) when is_integer(limit), do: limit(query, ^limit)
  defp maybe_limit(query, _), do: query
  defp maybe_offset(query, offset) when is_integer(offset), do: offset(query, ^offset)
  defp maybe_offset(query, _), do: query

  @doc """
  Publishes an ActivityPub activity for a pin: an `Add` (pin) or `Remove` (unpin) against the
  pinner's `featured` collection (MLS-over-AP / Mastodon featured).

  ## Examples

      iex> Bonfire.Social.Pins.ap_publish_activity(%User{id: "user123"}, :create, %Pin{})
      {:ok, %ActivityPub.Object{}}
  """
  def ap_publish_activity(subject, verb, pin) do
    # user pins federate on the user's `featured`; instance-wide pins (subject = instance scope) on
    # the instance's service/Application actor's `featured`
    adapter_utils = maybe_module(Bonfire.Federate.ActivityPub.AdapterUtils)

    with {:ok, pinner} <- pin_federating_actor(subject || pin.edge.subject_id),
         true <- featured_owner?(pin.edge.subject_id, pinner) || :ignore,
         true <- not is_nil(adapter_utils) || :ignore do
      # preload locality at the binding so `canonical_url` classifies without an on-demand raise
      # (pinned objects vary — superset pruned per schema; no-op when we only have the id)
      object =
        (e(pin.edge, :object, nil) || pin.edge.object_id)
        |> repo().maybe_preload([character: [:peered], created: [:peered]], prune: true)

      object_ap_id = adapter_utils.federated_object_id(object)

      # a group's `featured` when a moderator pins to it: the lib then cc's the group, which announces it (`ActivityPub.add/2`)
      owner_id =
        if pin.edge.subject_id == instance_scope(), do: uid(pinner), else: pin.edge.subject_id

      target = ActivityPub.Utils.collection_ap_id("featured", owner_id)
      remove? = verb in [:remove, :delete, :undo, :unpin]

      params = %{
        actor: pinner,
        object: object_ap_id,
        target: target,
        # only the Add (pin creation) is anchored to the Pin's pointer; a Remove (unpin) isn't a
        # persistent object and must not reuse the pin's pointer (unique `ap_object.pointer_id`)
        pointer: if(remove?, do: nil, else: uid(pin)),
        local: true
      }

      if remove?, do: ActivityPub.remove(params), else: ActivityPub.add(params)
    end
  end

  # whether a pin's scope has a `featured` collection: the pinner's own, the instance's, or a group's or topic's. A thread's pins (its root post as scope) stay local, so pin and unpin agree
  defp featured_owner?(scope_id, pinner) do
    scope_id == uid(pinner) or scope_id == instance_scope() or
      not is_nil(featured_group(scope_id))
  end

  defp pin_federating_actor(subject_id) do
    if subject_id == instance_scope(),
      do: ActivityPub.Utils.service_actor(),
      else: ActivityPub.Actor.get_cached(pointer: subject_id)
  end

  @doc """
  Receives an incoming `Add`/`Remove` to an actor's `featured` collection (MLS-over-AP / Mastodon featured) and reflects it as a (remote-originated) pin/unpin. Routed here by `incoming.ex` via the `{activity_type, "featured"}` federation_module key. `local: false` so it is not re-federated.

  The pin goes to whoever owns the `target` collection, never to the sender by default: their own, or a group's when the sender is the group or one of its moderators (`Categories.listed_moderator?/2`; sharing the group's host is not enough, as the pin is applied as the activity says), as a Lemmy moderator features a post with an `Add` to the community's `featured`. Anything else is refused.
  """
  def ap_receive_activity(creator, %{data: %{"type" => type} = data}, object)
      when type in ["Add", "Remove"] do
    with object_id when is_binary(object_id) <-
           e(object, :pointer_id, nil) || e(object, :pointer, :id, nil),
         {:ok, pinned} <-
           Bonfire.Common.Needles.get(object_id, current_user: creator, skip_boundary_check: true),
         {:ok, scope} <- featured_scope(creator, data) do
      case {type, scope} do
        {"Add", nil} -> pin(creator, pinned, nil, local: false)
        {"Remove", nil} -> unpin(creator, pinned)
        {"Add", group} -> pin(creator, pinned, group, local: false, skip_boundary_check: true)
        {"Remove", group} -> do_unpin(creator, pinned, group)
      end
    end
  end

  # `{:ok, nil}` for the sender's own `featured`, `{:ok, group}` for a group they may feature into
  defp featured_scope(creator, data) do
    with owner_id when is_binary(owner_id) <- featured_owner_id(data) do
      cond do
        owner_id == uid(creator) ->
          {:ok, nil}

        group = featured_group(owner_id) ->
          if uid(group) == uid(creator) or
               maybe_apply(Bonfire.Classify.Categories, :listed_moderator?, [creator, group],
                 fallback_return: false
               ) == true,
             do: {:ok, group},
             else: refused(l("to change this group's featured posts, as only its moderators may"))

        true ->
          refused(l("to pin into someone else's featured posts"))
      end
    else
      _ -> error(:not_found, "no known owner for the featured collection")
    end
  end

  # the owner of the target `featured`: ours from the minted id, else an actor we already know (`get_cached`, never a fetch) that advertises it
  defp featured_owner_id(data) do
    with target_id when is_binary(target_id) <-
           maybe_apply(Bonfire.Federate.ActivityPub.AdapterUtils, :collection_target_id, [data],
             fallback_return: nil
           ) do
      # `parse_collection_ap_id/1` ignores the host, so it's only trusted for our own URLs; the `/` stops `https://example.org.evil.net` passing for `https://example.org`
      local? =
        String.starts_with?(
          target_id,
          String.trim_trailing(Bonfire.Common.URIs.base_url(), "/") <> "/"
        )

      case local? and ActivityPub.Utils.parse_collection_ap_id(target_id) do
        {:ok, "featured", uuid} ->
          uuid

        _ ->
          maybe_apply(
            Bonfire.Federate.ActivityPub.AdapterUtils,
            :collection_owner_candidates,
            [data],
            fallback_return: []
          )
          |> Enum.find_value(fn ap_id ->
            case ActivityPub.Actor.get_cached(ap_id: ap_id) do
              {:ok, %{data: %{"featured" => ^target_id}, pointer_id: pointer_id}} -> pointer_id
              _ -> nil
            end
          end)
      end
    end
  end

  defp featured_group(owner_id) do
    group = load_scope(owner_id)
    if group_scope?(group), do: group
  end

  # def ap_receive_activity(
  #       creator,
  #       %{data: %{"type" => "Pin"}} = _activity,
  #       object
  #     ) do
  #   with {:ok, pinned} <-
  #          Bonfire.Common.Needles.get(object.pointer_id, current_user: creator) do
  #     pin(creator, pinned, local: false)
  #   end
  # end

  # def ap_receive_activity(
  #       creator,
  #       %{data: %{"type" => "Undo"}} = _activity,
  #       %{data: %{"object" => pinned_object}} = _object
  #     ) do
  #   with {:ok, object} <-
  #          ActivityPub.Object.get_cached(ap_id: pinned_object),
  #        {:ok, pinned} <-
  #          Bonfire.Common.Needles.get(object.pointer_id, current_user: creator),
  #        [id] <- unpin(creator, pinned) do
  #     {:ok, id}
  #   end
  # end
end
