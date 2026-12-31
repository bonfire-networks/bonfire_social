defmodule Bonfire.Social.FeedActivities do
  @moduledoc """
  Helpers to create or query a feed's activities.

  This is the [context](https://hexdocs.pm/phoenix/contexts.html) for `Bonfire.Data.Social.FeedPublish`, which has two foreign fields:
  - id (of the activity, see `Bonfire.Social.Activities`)
  - feed (see `Bonfire.Social.Feeds`)
  """

  use Arrows
  use Untangle
  use Bonfire.Common.Utils
  use Bonfire.Common.Repo
  import Ecto.Query
  # alias Bonfire.Boundaries
  alias Bonfire.Data.Social.Activity
  alias Bonfire.Data.Social.FeedPublish
  alias Bonfire.Data.Social.Replied
  alias Bonfire.Data.Social.Seen
  alias Bonfire.Data.Edges.Edge
  alias Bonfire.Social.Activities
  alias Bonfire.Social.FeedLoader
  alias Bonfire.Social.Feeds

  alias Needle.Changesets

  @behaviour Bonfire.Common.QueryModule
  @behaviour Bonfire.Common.ContextModule
  def schema_module, do: FeedPublish
  def query_module, do: __MODULE__

  # Helper to get the FeedPublish module from config, defaulting to Bonfire.Data.Social.FeedPublish
  def feed_activities_schema do
    Config.get([:bonfire_social, :feed_activities_schema], Bonfire.Data.Social.FeedPublish)
  end

  @doc """
  Casts the changeset to publish an activity to the feeds this creator and opts imply.

  Works out the target feeds here rather than at the call site, so deciding which feeds an activity
  belongs in stays a feeds concern; `opts[:feed_ids]` overrides it. Mirrors `Acls.cast/3`, and the
  rows themselves are built by `put_feed_publishes/2`, the one place every changeset route goes
  through, which is what gives a notify job a single place to hang from.

  ## Examples

      > cast(changeset, creator, opts)
      %Ecto.Changeset{}
  """
  def cast(changeset, creator, opts) do
    case opts[:feed_ids] do
      nil ->
        # the fan-out already worked out who is notified and which feeds that is, so pass both along rather than making a later reader ask again
        %{all: feeds, notifications: notifications, notify_users: notify_users} =
          classified = Feeds.target_feeds_classified(changeset, creator, opts)

        put_feed_publishes(changeset, feeds,
          notifications_class: notifications,
          notify_users: notify_users,
          wrote_above: Map.get(classified, :wrote_above)
        )

      feeds ->
        # a caller that resolved the feeds itself (the Epic's activity Act) tells us which ones notify, and who
        put_feed_publishes(changeset, feeds,
          notifications_class: opts[:notifications_class],
          notify_users: opts[:notify_users],
          wrote_above: opts[:wrote_above],
          enqueue_notify: opts[:enqueue_notify]
        )
    end
  end

  defdelegate feed(name \\ nil, opts \\ []), to: FeedLoader
  defdelegate feed(name, filters, opts), to: FeedLoader

  def base_query(opts \\ []) do
    # feeds = from fp in FeedPublish, # why the subquery?..
    #   where: fp.feed_id in ^feed_ids,
    #   group_by: fp.id,
    #   select: %{id: fp.id, dummy: count(fp.feed_id)}

    fp_mod = feed_activities_schema()

    from(fp in fp_mod,
      as: :main_object,
      # join: fp in subquery(feeds), on: p.id == fp.id,
      join: activity in Activity,
      as: :activity,
      on: activity.id == fp.id
      # distinct: [desc: activity.id],
      # order_by: [desc: activity.id]
    )
    |> repo().maybe_filter_out_future_ulids(opts)
  end

  def query_order(query, sort_by, sort_order, fallback_sort_field \\ :id, with_pins? \\ false)

  def query_order(query, :reply_count = sort_by, sort_order, fallback_sort_field, with_pins?) do
    query
    # preload replied (NOTE: Threads calls Activities.query_order to skip this because it already has that data)
    |> maybe_preload_replied()
    |> Activities.query_order(sort_by, sort_order, fallback_sort_field, with_pins?)
  end

  def query_order(query, sort_by, sort_order, fallback_sort_field, with_pins?) do
    Activities.query_order(query, sort_by, sort_order, fallback_sort_field, with_pins?)
  end

  def query_maybe_exclude_mine(query, me) do
    if not is_nil(me) and
         !Bonfire.Common.Settings.get(
           [Bonfire.Social.Feeds, :include, :outbox],
           true,
           me
         ) do
      where(query, [activity: activity], activity.subject_id != ^id(me))
    else
      query
    end
  end

  def maybe_preload_replied(%{aliases: %{replied: _}} = query) do
    query
  end

  def maybe_preload_replied(query) do
    query
    |> proload(activity: [:replied])
  end

  @doc """
  Gets a list of feed ids this activity was published to from the database.

  Currently only used by the ActivityPub integration.

  ## Examples

      > feeds_for_activity(%{id: id})
      [feed_id1, feed_id2]

      > feeds_for_activity(id)
      [feed_id1, feed_id2]

      > feeds_for_activity(activity)
      []
  """
  def feeds_for_activity(%{id: id}), do: feeds_for_activity(id)

  def feeds_for_activity(id) when is_binary(id) do
    repo().all(from(f in FeedPublish, where: f.id == ^id, select: f.feed_id))
  end

  def feeds_for_activity(activity) do
    error(activity, "dunno how to get feeds for this")
    []
  end

  @doc "Whether an activity was published to any of these feeds, in one query (`feeds_for_activity/1` would list every feed it reached, thousands for a widely delivered post)."
  def published_in_any?(_activity_id, []), do: false

  def published_in_any?(activity_id, feed_ids) when is_list(feed_ids) do
    from(f in FeedPublish, where: f.id == ^activity_id and f.feed_id in ^feed_ids)
    |> repo().exists?()
  end

  @doc """
  Creates a new local activity and publishes to appropriate feeds
  TODO: make this re-use the changeset-based code like in Epics instead of duplicating logic (currently it is only used in VF extension anyway)

  ## Examples

      > subject = %{id: "user123"}
      > verb = :create
      > object = %{id: "post456"}
      > Bonfire.Social.FeedActivities.publish(subject, verb, object, [])
      {:ok, %Bonfire.Data.Social.Activity{}}
  """
  def publish(subject, verb_or_activity, object, opts \\ [])

  def publish(subject, verb_or_activity, object, opts)
      when is_atom(verb_or_activity) or is_struct(verb_or_activity) do
    # debug("FeedActivities: just making visible for and putting in these circles/feeds: #{inspect circles}")
    # Bonfire.Boundaries.maybe_make_visible_for(subject, object, circles) # |> debug("grant")
    Feeds.target_feeds(the_object(object), subject, opts)
    |> debug("feeds to publish to")
    |> maybe_feed_publish(subject, verb_or_activity, object, ..., opts)
  end

  def publish(subject, verb, object, opts) do
    debug(verb, "Undefined verb, changing to :create")
    publish(subject, :create, object, opts)
  end

  # @doc "Records a remote activity and puts in appropriate feeds"
  # defp save_fediverse_incoming_activity(subject, verb, object)
  #      when is_atom(verb) and not is_nil(subject) do
  #   # TODO: use the appropriate preset (eg "public" for public activities?)
  #   publish(subject, verb, object, boundary: "public_remote")
  # end

  # @doc "Takes or creates an activity and publishes to object creator's inbox"
  # defp maybe_notify_creator(subject, %{activity: %{id: _} = activity}, object),
  #   do: maybe_notify_creator(subject, activity, object)

  # defp maybe_notify_creator(subject, verb_or_activity, object) do
  #   the_object = Objects.preload_creator(the_object(object))
  #   object_creator = Objects.object_creator(the_object)

  #   if uid(object_creator) && uid(subject) != uid(object_creator) do
  #     notify_characters(subject, verb_or_activity, object, [object_creator])
  #   else
  #     debug("no creator found, just creating an activity")
  #     publish(subject, verb_or_activity, object)
  #   end

  #   # TODO: notify remote users via AP
  # end

  @doc """
  Arranges for an insert changeset to also publish to feeds related to some objects.

  The one place FeedPublish rows are built, whichever route asked for them, which is what lets a
  notify job be enqueued in exactly one place.

  Options: see `get_publish_feed_ids/1`, plus `:notifications_class` — which of these feeds notify
  someone, when the caller already knows (`Feeds.fan_out_feeds/6` works it out while fanning out).

  ## Examples

      > changeset = %Ecto.Changeset{}
      > options = [feeds: ["feed123", "feed456"]]
      > put_feed_publishes(changeset, options)
      %Ecto.Changeset{}
  """
  def put_feed_publishes(changeset, options, opts \\ []) do
    %{all: feed_ids, notifications: notifications, notify_users: notify_users} =
      get_publish_feed_ids_classified(options)

    notifying = %{
      feeds: opts[:notifications_class] || notifications,
      users: List.wrap(opts[:notify_users] || notify_users),
      # who of them wrote the post they follow a discussion by (`Feeds.to_notify_of_this/6`), for the fan-out to tell Replies from a followed discussion
      wrote_above: opts[:wrote_above]
    }

    rows =
      feed_ids
      |> Enum.map(&%{feed_id: &1})
      |> debug("got_feed_publishes")
      |> Changesets.put_assoc!(changeset, :feed_publishes, ...)

    # `enqueue_notify: false` from a caller that notifies after its own transaction commits, where a failure can be reported to whoever caused it. Default is to enqueue, so a route that says nothing still notifies
    if opts[:enqueue_notify] == false,
      do: rows,
      else: maybe_enqueue_notify(rows, notifying)
  end

  @doc """
  Enqueues one notify job for an activity that reaches someone's notifications, or nothing when it reaches nobody's.

  Takes `%{feeds: [feed_id], users: [user]}`: the recipients where the write path resolved them,
  which it usually did, and the notifying feed ids either way, for the paths that only know those
  (a circle's notifications, the admin feeds). A no-op while `bonfire_notify` is disabled or not
  installed, so `bonfire_social` never depends on it.
  """
  def maybe_enqueue_notify(changeset, notifying)

  def maybe_enqueue_notify(changeset, %{feeds: [], users: []}), do: changeset

  def maybe_enqueue_notify(changeset, notifying) do
    # inside the insert's own transaction, so the job cannot outlive a publish that rolls back, and the activity id is available by then (`Activities.cast/4` sets it from the object, `Edges` set the edge id up front)
    Ecto.Changeset.prepare_changes(changeset, fn cs ->
      enqueue_notify(notifying, Ecto.Changeset.get_field(cs, :id))
      cs
    end)
  end

  # what a notify job is and how it is inserted belongs to the notify extension; here we only say who is being notified. A no-op when that extension isn't installed or is disabled
  defp enqueue_notify(notifying, activity_id) do
    recipients =
      Enum.map(notifying.users, fn
        {character, feed} -> %{user_id: uid(character), feed: feed}
        character -> %{user_id: uid(character), feed: :notifications}
      end)

    maybe_apply(
      Bonfire.Notify.Worker,
      :enqueue_fan_out,
      [
        activity_id,
        %{feeds: notifying.feeds, recipients: recipients, wrote_above: notifying[:wrote_above]}
      ],
      fallback_return: :skip
    )
  end

  @doc """
  Creates the underlying data for `put_feed_publishes/2`.

  Options: see `get_publish_feed_ids/1`

  ## Examples

      > options = [feeds: ["feed123", "feed456"]]
      > Bonfire.Social.FeedActivities.get_feed_publishes(options)
      [%{feed_id: "feed123"}, %{feed_id: "feed456"}]
  """
  def get_feed_publishes(options) do
    debug(options, "get_feed_publishes input")

    options
    |> get_publish_feed_ids()
    |> Enum.map(&%{feed_id: &1})
  end

  @doc """
  Computes the feed ids for `get_feed_publishes/2`.

  Options:
  * `:inbox` - list of users/characters whose inbox we should attempt to insert into.
  * `:outbox` - list of users/characters whose outbox we should attempt to insert into.
  * `:notifications` - list of users/characters whose notifications we should attempt to insert into.
  * `:feeds` - list of ids (or objects containing IDs) of feeds to post to.

  ## Examples

      > options = [outbox: [%{id: "author123"}], inbox: [%{id: "mention987"}], notifications: [%{id: "reply654"}], feeds: ["feed456"]]
      > Bonfire.Social.FeedActivities.get_publish_feed_ids(options)
      ["inbox_feed_id_for_user123", "feed456"]
  """
  def get_publish_feed_ids(options), do: get_publish_feed_ids_classified(options).all

  @doc """
  Same as `get_publish_feed_ids/1`, but keeps which of the feeds notify someone.

  Knowable from the option keys alone, since `:notifications` and `:inbox` name recipients while
  `:outbox` and `:feeds` are places to publish, so this costs nothing beyond the resolution that was
  happening anyway. Returns `%{all: [feed_id], notifications: [feed_id]}`, deduplicated and without
  nils, `notifications` being a subset of `all`. `Feeds.fan_out_feeds/6` answers the same question
  for the route that passes bare feed ids.
  """
  def get_publish_feed_ids_classified(options) do
    keys = [:inbox, :outbox, :notifications]
    # process all the specifications
    options = get_feed_publishes_options(options)
    debug(options, "processed feed options")
    # build an index to look up the feed types by id
    index = get_feed_publishes_index(options, keys)
    debug(index, "feed publish index")
    # preload them all together
    all = Enum.flat_map(keys, &Keyword.get(options, &1, []))
    debug(all, "all characters to preload")
    # deliberately-mixed list (publish targets: Users, group Pointers, ...) — `prune: true`
    # batches per schema, fitted to each one's assocs
    all = repo().maybe_preload(all, :character, prune: true)

    # and finally, look up the appropriate feed from the loaded characters, keeping the feed type each id came from
    resolved =
      for(
        character <- all,
        feed <- index[uid(character)],
        do: {feed, character, Feeds.feed_id(feed, character)}
      )

    debug(resolved, "resolved feed IDs")

    %{
      all:
        unique_feed_ids(
          for({_feed, _character, id} <- resolved, do: id) ++ Keyword.get(options, :feeds, [])
        ),
      notifications:
        unique_feed_ids(
          for({feed, _character, id} <- resolved, feed in [:notifications, :inbox], do: id)
        ),
      # the recipients themselves, already loaded here, so whoever notifies them doesn't start by turning feed ids back into people. Paired with the feed that reached them, since an inbox means a DM and those are delivered differently
      notify_users:
        for(
          {feed, character, _id} <- resolved,
          feed in [:notifications, :inbox],
          do: {character, feed}
        )
        |> Enum.uniq_by(fn {character, feed} -> {uid(character), feed} end)
    }
  end

  defp unique_feed_ids(ids), do: ids |> MapSet.new() |> MapSet.delete(nil) |> Enum.to_list()

  defp get_feed_publishes_options(options) do
    for item <- options, reduce: %{} do
      acc ->
        case item do
          # named feeds should be collated together
          {:inbox, item_or_items} ->
            items = List.wrap(item_or_items)
            Map.update(acc, :inbox, items, &(items ++ &1))

          {:outbox, item_or_items} ->
            items = List.wrap(item_or_items)
            Map.update(acc, :outbox, items, &(items ++ &1))

          {:notifications, item_or_items} ->
            items = List.wrap(item_or_items)
            Map.update(acc, :notifications, items, &(items ++ &1))

          {:feed, item_or_items} ->
            Enum.reduce(List.wrap(item_or_items), acc, &put_feed_publish_item/2)

          # Loose things are assumed to be :feed
          _ ->
            put_feed_publish_item(item, acc)
        end
    end
    # filter nils
    |> Enum.map(fn {k, v} -> {k, Enum.reject(v, &is_nil/1)} end)
  end

  defp put_feed_publish_item(item, acc) do
    case item do
      nil ->
        acc

      _ when is_atom(item) ->
        items = [Feeds.named_feed_id(item)]
        Map.update(acc, :feeds, items, &(items ++ &1))

      _ when is_binary(item) ->
        Map.update(acc, :feeds, [item], &[item | &1])

      %_{id: id} ->
        Map.update(acc, :feeds, [id], &[id | &1])

      _ ->
        error(item, "Not sure what to do with")
        acc
    end
  end

  # builds an index of object ids to the names of the feeds we should query for them
  defp get_feed_publishes_index(options, keys) do
    for k <- keys,
        v <- Keyword.get(options, k, []),
        reduce: %{} do
      acc ->
        id = uid(v)
        Map.update(acc, id, [k], &[k | &1])
    end
  end

  # @doc "Creates a new local activity or takes an existing one and publishes to object's notifications (if object is an actor)"
  # defp notify_characters(subject, verb_or_activity, object, characters) do
  #   # TODO: notify remote users via AP?
  #   # debug(characters)
  #   Feeds.feed_ids(:notifications, characters)
  #   |> Enums.filter_empty([])
  #   |> notify_to_feed_ids(subject, verb_or_activity, object, ...)
  # end

  # @doc "Creates a new local activity or takes an existing one and publishes to object's inbox (assuming object is a character)"
  # defp notify_object(subject, verb_or_activity, object) do
  #   notify_characters(subject, verb_or_activity, object, [the_object(object)])
  # end

  # @doc "Creates a new local activity or takes an existing one and publishes to creator's inbox"
  # defp notify_admins(subject, verb_or_activity, object) do
  #   inboxes = Feeds.admins_notifications()
  #   # |> debug()
  #   notify_to_feed_ids(subject, verb_or_activity, object, inboxes)
  # end

  # defp notify_to_feed_ids(subject, verb_or_activity, object, feed_ids) do
  #   # debug(feed_ids)
  #   # |> debug("notify_to_feed_ids")
  #   ret = publish(subject, verb_or_activity, object, to_feeds: feed_ids)
  #   maybe_apply(Bonfire.Social.LivePush, :notify, [
  #     subject, verb_or_activity, object, feed_ids
  #     ])
  #   ret
  # end

  @doc """
  Creates a new local activity or takes an existing one and publishes to specified feeds

  ## Examples

      > subject = %{id: "user123"}
      > verb = :create
      > object = %{id: "post456"}
      > feeds = ["feed789"]
      > opts = []
      > Bonfire.Social.FeedActivities.maybe_feed_publish(subject, verb, object, feeds, opts)
      {:ok, %Bonfire.Data.Social.Activity{}}
  """
  def maybe_feed_publish(subject, verb_or_activity, object, feeds, opts)

  def maybe_feed_publish(subject, verb, object, feeds, opts)
      when is_atom(verb),
      do: create_and_put_in_feeds(subject, verb, object, feeds, opts)

  def maybe_feed_publish(
        subject,
        %Bonfire.Data.Social.Activity{} = activity,
        object,
        feeds,
        opts
      ) do
    put_in_feeds_and_maybe_federate(
      feeds,
      subject,
      activity.verb.verb,
      object,
      activity,
      opts
    )

    # TODO: notify remote users via AP
  end

  def maybe_feed_publish(
        subject,
        %{activity: %{id: _} = activity},
        _,
        feeds,
        opts
      ),
      do: maybe_feed_publish(subject, activity, nil, feeds, opts)

  def maybe_feed_publish(
        subject,
        %{activity: _activity_not_loaded} = parent,
        _,
        feeds,
        opts
      ),
      do:
        maybe_feed_publish(
          subject,
          parent |> repo().maybe_preload(:activity) |> e(:activity, nil),
          nil,
          feeds,
          opts
        )

  def maybe_feed_publish(_, activity, _, _, _) do
    error(
      activity,
      "maybe_feed_publish: did not put in feeds or federate, expected an Activity or a Verb+Object, but got"
    )

    {:ok, activity}
  end

  defp create_activity(subject, verb, object, true) do
    # fallback
    Bonfire.Social.APActivities.ap_receive(subject, %{verb: verb}, uid(object))
  end

  defp create_activity(subject, verb, object, %{} = json),
    do:
      Bonfire.Social.APActivities.ap_receive(
        subject,
        Enum.into(json, %{verb: verb}),
        uid(object)
      )

  defp create_activity(subject, verb, object, _), do: Activities.create(subject, verb, object)

  defp create_and_put_in_feeds(subject, verb, %{} = object, feed_ids, opts)
       when is_binary(feed_ids) or is_list(feed_ids) do
    with {:ok, activity} <-
           create_activity(subject, verb, object, e(opts, :activity_json, nil))
           |> debug("created") do
      # publish in specified feed
      # meh
      with {:ok, published} <-
             put_in_feeds_and_maybe_federate(
               feed_ids,
               subject,
               verb,
               object,
               activity,
               opts
             ) do
        # debug(published, "create_and_put_in_feeds")
        {:ok, published}
      else
        publishes when is_list(publishes) and length(publishes) > 0 ->
          {:ok, activity}

        e ->
          warn(e, "did not put_in_feeds or federate: #{inspect(feed_ids)}")
          {:ok, activity}
      end
    end
  end

  defp create_and_put_in_feeds(
         subject,
         verb,
         object,
         %{feed_id: feed_id},
         opts
       ),
       do: create_and_put_in_feeds(subject, verb, object, feed_id, opts)

  defp create_and_put_in_feeds(subject, verb, object, _, opts)
       when is_map(object) do
    # fallback for activities with no target feed, still create the activity and push it to AP
    {:ok, activity} = Activities.create(subject, verb, object, e(opts, :activity_id, nil))

    try do
      # FIXME only run if ActivityPub is a target circle/feed?
      do_maybe_federate_activity(subject, verb, object, activity, opts)
    rescue
      e ->
        error(__STACKTRACE__, inspect(e))
        {:ok, activity}
    end
  end

  defp put_in_feeds_and_maybe_federate(
         feeds,
         subject,
         verb,
         object,
         activity,
         opts
       ) do
    # This makes sure it gets put in feed even if the
    # federation hook fails
    feeds = Enums.filter_empty(feeds, [])
    # ret =
    activity = put_in_feeds(feeds, activity) || activity
    # TODO: add ActivityPub feed for remote activities
    try do
      # FIXME only run if ActivityPub is a target circle/feed?
      # TODO: only run for non-local activity
      do_maybe_federate_activity(subject, verb, object, activity, opts)
    rescue
      e ->
        error("Error occurred when trying to federate, skip...")
        error(__STACKTRACE__, inspect(e))
        {:ok, activity}
    end
  end

  @doc "Puts an existing activity in these feeds, and pushes it to whoever is watching them unless `push?` is false. Sends nothing out: `maybe_feed_publish/5` is the one that also federates."
  def put_in_feeds(feeds, activity, push? \\ true)

  def put_in_feeds(feeds, activity, push?) do
    activity_id = uid(activity)

    case feeds |> List.wrap() |> Enum.map(&uid/1) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [] ->
        error(feeds, "FeedActivities: did not put_in_feeds")
        nil

      feed_ids when is_binary(activity_id) ->
        # one transaction for the batch, so a partly-published fan-out can't outlive the failure that interrupted it, and so the notify job has an open transaction to be co-inserted into. NOT `transact_with/2`: its `rescue Postgrex.Error` calls `rollback/1` after the transaction has already unwound, which raises "cannot call rollback outside of transaction" and hides the real error
        case repo().transaction(fn -> publish_to_feeds(feed_ids, activity_id) end) do
          {:ok, _} ->
            # only once the rows are committed: broadcasting first tells clients about activities that a rollback then takes away
            if push?,
              do: maybe_apply(Bonfire.Social.LivePush, :emit_live, [activity, feed_ids])

          e ->
            error(e, "FeedActivities: could not put_in_feeds")
            nil
        end

      _no_activity_id ->
        error(activity, "FeedActivities: did not put_in_feeds, no activity id")
        nil
    end
  end

  @doc """
  Puts an existing activity in these feeds, and tells `users` of it as for any other activity that reaches their notifications. For an activity that was published for someone else first, and later concerns another person too, such as an answer to their request. Sends nothing out, as `put_in_feeds/3`.
  """
  def put_in_feeds_and_notify(feeds, activity, users) do
    put = put_in_feeds(feeds, activity)

    enqueue_notify(
      %{
        feeds: get_publish_feed_ids(notifications: users),
        users: List.wrap(users),
        wrote_above: nil
      },
      uid(activity)
    )

    put
  end

  # one statement rather than a write per feed: a fan-out to a busy thread or a group addresses many feeds at once, and the rows are a two-column mixin with no timestamps, so there is nothing per-row to compute. `on_conflict: :nothing` keeps the upsert semantics of publishing the same activity twice
  defp publish_to_feeds(feed_ids, activity_id) do
    repo().insert_all(
      feed_activities_schema(),
      Enum.map(feed_ids, &%{id: activity_id, feed_id: &1}),
      on_conflict: :nothing
    )
  end

  def the_object({%{} = object, _mixin_object}), do: object
  def the_object(object), do: object

  @doc """
  Remove one or more activities from all feeds

  ## Examples

      > Bonfire.Social.FeedActivities.delete("123", :object_id)
      {1, nil}
  """
  def delete(objects, by_field) when is_atom(by_field) do
    case Types.uid_or_uids(objects) do
      # is_list(id_or_ids) ->
      #   Enum.each(id_or_ids, fn x -> delete(x, by_field) end)
      nil ->
        warn(objects, "No activities to delete from feed")

      objects ->
        debug(objects)
        delete({by_field || :id, objects})
    end
  end

  @doc """
  Remove activities from feeds, using specific filters

  ## Examples

      > filters = [object_id: "123"]
      > Bonfire.Social.FeedActivities.delete(filters)
      {5, nil}
  """
  def delete(filters) when is_list(filters) or is_tuple(filters) do
    q =
      FeedPublish
      |> query_filter(filters)

    publishes = repo().many(q)

    hide_activities(publishes)
    |> debug("pushed deletions to feeds")

    # with a `feed_id` it only leaves that feed
    if not Keyword.has_key?(List.wrap(filters), :feed_id), do: hide_deleted(publishes)

    q
    |> repo().delete_many()
    |> elem(0)
  end

  defp hide_activities(fp) when is_list(fp) do
    for %{id: activity, feed_id: feed_id} <- fp do
      maybe_apply(Bonfire.Social.LivePush, :hide_live, [
        feed_id,
        activity
      ])
    end
  end

  defp hide_deleted(fp) do
    for activity_id <- fp |> Enum.map(& &1.id) |> Enum.uniq() do
      maybe_apply(Bonfire.Social.LivePush, :hide_deleted_live, [activity_id])
    end
  end

  defp do_maybe_federate_activity(subject, verb, object, activity, opts) do
    if e(opts, :boundary, nil) != "public_remote",
      do:
        Bonfire.Social.maybe_federate_and_gift_wrap_activity(
          subject || e(activity, :subject, nil) || e(activity, :subject_id, nil),
          activity,
          verb: verb,
          object: object
        )
  end

  defp unseen_query(feed_id, opts) do
    table_id = Bonfire.Common.Types.table_id(Seen)
    opts = to_options(opts)
    current_user = current_user_or_id(opts)

    feed_id =
      if is_uid?(feed_id),
        do: feed_id,
        else: Bonfire.Social.Feeds.my_feed_id(feed_id, current_user)

    subject_id = Enums.id(Bonfire.Social.Seen.normalize_subject(opts))

    fp_mod = feed_activities_schema()

    if subject_id && table_id && feed_id,
      do:
        {:ok,
         from(fp in fp_mod,
           left_join: seen_edge in Edge,
           on:
             fp.id == seen_edge.object_id and seen_edge.table_id == ^table_id and
               seen_edge.subject_id == ^subject_id,
           where: fp.feed_id == ^feed_id,
           where: is_nil(seen_edge.id)
         )
         # callers pass a socket as opts too (`mark_all_seen/2` on a feed visit), which has no Access
         |> arrived_since(opts[:since])}

    # |> debug()
  end

  # an activity's id is a ULID, which sorts by when it was made, so "since" is a bound on the id and needs no join
  defp arrived_since(query, %DateTime{} = since),
    do: where(query, [fp], fp.id >= ^Bonfire.Common.DatesTimes.generate_ulid(since))

  defp arrived_since(query, _), do: query

  @doc """
  Returns the count of unseen items in a feed for the current user.

  With `since:` (a `DateTime`), only those that arrived from then on, which is how a digest counts what is new in its window rather than everything ever left unread.

  ## Examples

      > unseen_count(feed_id, current_user: me)
      5

      > unseen_count(:inbox, current_user: me, since: yesterday)
      2

      > unseen_count(feed_id, current_user: me, limit: 100)
      100
  """
  def unseen_count(feed_id, opts) do
    unseen_query(feed_id, opts)
    ~> bounded(to_options(opts)[:limit])
    ~> select(count())
    ~> repo().one()
  end

  # with `limit:`, the count stops at that many rows, so a capped count (Mastodon's `unread_count`, a "99+" badge) does not read every unseen row
  defp bounded(query, limit) when is_integer(limit) and limit > 0,
    do: from(q in subquery(query |> select([fp], %{id: fp.id}) |> limit(^limit)))

  defp bounded(query, _), do: query

  @doc """
  Whether a feed has at least one unseen item for the current user. Cheaper than `unseen_count/2` when a yes/no is enough.

  ## Examples

      > any_unseen?(feed_id, current_user: me)
      true
  """
  def any_unseen?(feed_id, opts) do
    unseen_query(feed_id, opts)
    ~> repo().exists?()
  end

  @doc """
  Returns the total count of activities in feeds.
  """
  def count_total() do
    fp_mod = feed_activities_schema()
    repo().one(select(fp_mod, [u], count(u.id)))
  end

  @doc """
  Marks all unseen items in a feed as seen for the current user.

  ## Examples

      > mark_all_seen(feed_id, current_user: me)
      {:ok, number_of_marked_items}
  """
  def mark_all_seen(feed_id, opts) do
    _current_user = current_user_required!(opts)

    unseen_query(feed_id, opts)
    ~> mark_query_seen(opts)
  end

  @doc """
  Marks the unseen items of one thread in a feed as seen for the current user, including what started the thread (which `Bonfire.Social.Threads.mark_all_seen/2` leaves out).

  ## Examples

      > mark_thread_seen(:inbox, thread_id, current_user: me)
      number_of_marked_items
  """
  def mark_thread_seen(feed_id, thread_id, opts) do
    _current_user = current_user_required!(opts)

    unseen_query(feed_id, opts)
    ~> join(:left, [fp], replied in Replied, on: replied.id == fp.id)
    ~> where(
      [fp, _seen_edge, replied],
      replied.thread_id == ^thread_id or fp.id == ^thread_id
    )
    ~> mark_query_seen(opts)
  end

  defp mark_query_seen(query, opts) do
    query
    |> select([c], %{id: c.id})
    |> repo().all()
    |> Bonfire.Social.Seen.mark_seen(opts, ...)
  end
end
