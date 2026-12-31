defmodule Bonfire.Social.Activities do
  @moduledoc """
  Helpers to create or query (though that's usually done through `Bonfire.Social.FeedActivities`) activities, preload relevant associations, and otherwise massage activity-related data.

  This is the [context](https://hexdocs.pm/phoenix/contexts.html) for `Bonfire.Data.Social.Activity`, which has these fields:
  - id: primary key (which when the verb is Create usually matches the related Object)
  - subject: references the who (eg. a user)
  - verb: what kind of action (eg. references Like or Follow in `Bonfire.Data.AccessControl.Verb`)
  - object: references the what (eg. a specific post)
  """

  use Arrows
  use Untangle
  use Bonfire.Common.Utils

  use Bonfire.Common.Repo,
    schema: Activity,
    searchable_fields: [:id, :subject_id, :verb_id, :object_id],
    sortable_fields: [:id, :subject_id, :verb_id, :object_id]

  import Bonfire.Boundaries.Queries
  import Ecto.Query
  alias Bonfire.Data.Social.Activity
  # alias Bonfire.Data.Social.Like
  # alias Bonfire.Data.Social.Boost
  # alias Bonfire.Data.Social.Flag
  # alias Bonfire.Data.Social.Replied
  alias Bonfire.Data.Social.Seen
  alias Bonfire.Data.Edges.Edge
  alias Bonfire.Data.ActivityPub.Peered
  alias Bonfire.Data.AccessControl.Verb
  alias Bonfire.Data.Identity.User
  # alias Bonfire.Boundaries
  alias Bonfire.Boundaries.Verbs
  alias Ecto.Changeset
  # alias Bonfire.Social.Edges
  alias Bonfire.Social.FeedActivities
  alias Bonfire.Social.Objects

  alias Needle.Changesets
  alias Needle.Pointer
  # alias Needle.ULID

  @behaviour Bonfire.Common.QueryModule
  @behaviour Bonfire.Common.ContextModule
  def schema_module, do: Activity
  def query_module, do: __MODULE__

  @doc """
  Casts a changeset with the provided verb, creator and options.

  ## Examples

      > cast(changeset, :like, %User{}, feed_ids: [])
      # Changeset with associations set

  """
  def cast(changeset, verb, creator, opts \\ []) do
    # verb_id = verb_id(verb)
    creator = repo().maybe_preload(creator, :character)
    # |> debug("creator")
    # debug(changeset)
    changeset
    |> put_assoc(verb, creator, opts[:object_id])
    |> FeedActivities.cast(creator, opts)

    # |> debug("csss")
  end

  def put_assoc(changeset, verb, subject, object_id \\ nil)

  def put_assoc(changeset, verb, subject, nil),
    do: put_assoc(changeset, verb, subject, changeset)

  def put_assoc(changeset, verb, subject, object_id) do
    verb = Changesets.set_state(struct(Verb, Verbs.get(verb)), :loaded)
    verb_id = verb.id

    %{subject_id: uid(subject), object_id: uid(object_id), verb_id: verb_id}
    |> Changesets.put_assoc(changeset, :activity, ...)
    |> Changeset.foreign_key_constraint(:activity_id,
      name: "bonfire_data_social_activity_object_id_fkey"
    )
    # |> Changeset.update_change(:activity, &put_data(&1, :subject, maybe_to_struct(subject, Needle.Pointer)))
    |> Changeset.update_change(:activity, &put_data(&1, :verb, verb))

    # |> Changeset.update_change(:activity, &put_data(&1, :subject, subject))
    # |> Changeset.update_change(:activity, &put_data(&1, :object, object))
  end

  def build_assoc(thing, verb, subject),
    do: build_assoc(thing, verb, subject, thing)

  def build_assoc(%Changeset{} = thing, verb, subject, object) do
    build_assoc(%{id: Changeset.get_field(thing, :id)}, verb, subject, object)
  end

  def build_assoc(%{} = thing, verb, subject, object) do
    verb = Changesets.set_state(struct(Verb, Verbs.get(verb)), :loaded)
    verb_id = verb.id

    %{subject_id: uid(subject), object_id: uid(object), verb_id: verb_id}
    |> Ecto.build_assoc(thing, :activity, ...)
    |> Map.put(:verb, verb)
  end

  defp put_data(changeset, key, value),
    do: Changesets.update_data(changeset, &Map.put(&1, key, value))

  @doc """
  Filters a query to include only permitted objects.

  ## Examples

      > as_permitted_for(query, [])
      # Filtered query

  """
  # `[:see]`: whether it may be LISTED; a card shows locked what the viewer may see but not read
  def as_permitted_for(q, opts \\ [], verbs \\ [:see]) do
    to_options(opts)
    |> Keyword.put_new(:verbs, verbs)
    |> boundarise(q, activity.object_id, ...)
  end

  def reply_to_as_permitted_for(q, opts \\ [], verbs \\ [:see]) do
    to_options(opts)
    |> Keyword.put_new(:verbs, verbs)
    |> boundarise(q, replied.reply_to_id, ...)
  end

  @doc """
  Create an Activity.
  NOTE: you will usually want to use `cast/3` instead or maybe `Objects.publish/5`

  ## Examples

      > create(%User{id: "1"}, :like, %Post{id: "1"})
      {:ok, %Activity{}}
  """
  def create(subject, verb, object, activity_id \\ nil)

  def create(
        %{id: subject_id} = subject,
        verb,
        %{id: object_id} = object,
        activity_id
      )
      when is_binary(subject_id) and is_binary(activity_id) do
    verb_id = verb_id(verb || :create)
    verb = Verbs.get(verb_id)

    attrs =
      debug(%{
        id: activity_id,
        subject_id: subject_id,
        verb_id: verb_id,
        object_id: object_id
      })

    with {:ok, activity} <- repo().upsert(changeset(attrs)) do
      # a subject given as a plain map (as ValueFlows passes its agents) is not kept as the loaded association, because Ecto's preloader only accepts a struct there; `subject_id` is set either way
      {:ok,
       %{
         activity
         | object: object,
           subject: if(is_struct(subject), do: subject, else: activity.subject),
           verb: verb
       }}
    end
  rescue
    e in Ecto.ConstraintError ->
      error(e, "Could not save the Activity")
      # TODO: get Activity instead?
      {:ok, object}

    e ->
      error(e, "Could not save the Activity")
  end

  def create(subject, verb, {object, %{id: id} = _mixin_object}, _) do
    # info(mixin_object, "mixin_object")
    create(subject, verb, object, id)
  end

  def create(%{id: _id} = subject, verb, %{id: id} = object, _) do
    # info(object, "create_object")
    create(subject, verb, object, id)
  end

  defp changeset(activity \\ %Activity{}, %{} = attrs) do
    Activity.changeset(activity, attrs)
    |> Ecto.Changeset.cast(attrs, [:id])
  end

  @doc """
  Deletes an activity by subject, verb, and object.

  Answers `{:ok, count}` so its callers can pass that on rather than each wrapping it themselves.

  ## Examples

      > delete_by_subject_verb_object(%User{id: "1"}, :like, %Post{id: "1"})
      {:ok, 1}
  """
  def delete_by_subject_verb_object(subject, verb, object) do
    q = by_subject_verb_object_q(subject, Verbs.get_id!(verb), object)
    ids = repo().many(q)
    # FIXME? does cascading delete take care of this?
    FeedActivities.delete(ids, :id)

    # also tell any open feed to drop the activity we just deleted, otherwise it lingers on screen with stale controls (eg. an accepted follow request keeps offering its Accept button, and clicking it again errors because the Request is already gone)
    Enum.each(ids, &maybe_remove_for_deleters_feeds/1)

    repo().delete_many(q)
    |> elem(0)
    |> ok()
  end

  @doc """
  Deletes activities by ID or struct, or using specific filters, if the current user (provided in opts) may delete them: they are the activity's subject, or may delete its object, or may delete anything on the instance. Pass `skip_boundary_check: true` for system paths that have checked already.

  ## Examples

      > delete(activity, current_user: me)
      # Number of deleted activities

      > delete("1", current_user: me)
      # Number of deleted activities

      > delete([id: "1"], skip_boundary_check: true)
      # Number of deleted activities

  """
  def delete(id_or_filters, opts)
      when is_binary(id_or_filters) or is_struct(id_or_filters) or is_list(id_or_filters) or
             is_tuple(id_or_filters) do
    opts = to_options(opts)

    filters =
      if is_binary(id_or_filters) or is_struct(id_or_filters),
        do: {:id, id_or_filters},
        else: id_or_filters

    q =
      Activity
      |> query_filter(filters)
      |> debug("gonna delete")

    activities = repo().many(q)

    if Keyword.get(opts, :skip_boundary_check) == true or
         may_delete_all?(current_user(opts), activities) do
      if is_binary(id_or_filters) or is_struct(id_or_filters),
        do: maybe_apply(Bonfire.Search, :maybe_unindex, [id_or_filters])

      do_delete(q, activities)
    else
      error(id_or_filters, "No permission to delete this activity")
      {:error, :not_permitted}
    end
  end

  defp may_delete_all?(nil, _activities), do: false

  defp may_delete_all?(user, activities) do
    user_id = uid(user)

    Bonfire.Boundaries.can?(user, :delete, :instance) == true or
      Enum.all?(activities, fn activity ->
        (not is_nil(user_id) and activity.subject_id == user_id) or
          (not is_nil(activity.object_id) and
             Bonfire.Boundaries.can?(user, :delete, activity.object_id) == true)
      end)
  end

  # for internal use, please call `delete/2` which checks for permission
  defp do_delete(q, activities) do
    # TODO: move call Objects.maybe_unindex here to delete from search index?

    # FIXME? does cascading delete take care of deleting the activities from feeds?
    FeedActivities.delete(activities, :id)

    # also tell any open feed to drop them, otherwise they linger on screen with stale controls (eg. an accepted request keeps offering its Accept button)
    Enum.each(activities, &maybe_remove_for_deleters_feeds/1)

    q
    |> repo().delete_many()
    |> elem(0)
  end

  @doc """
  Deletes an activity by object ID.

  ## Examples

      > delete_by_object("1", current_user: me)
      # Number of deleted objects
  """
  def delete_by_object(id, opts) when is_binary(id) or is_struct(id) do
    # maybe_remove_for_deleters_feeds(id)
    delete({:object_id, id}, opts)
  end

  def maybe_remove_for_deleters_feeds(id) do
    # TODO: use pubsub to send the deletion to all feeds / connected users, not just the current one
    # FIXME: only if socket is connected
    maybe_apply(Bonfire.Social.Feeds.LiveHandler, :remove_activity, id)
  end

  def by_subject_verb_object_q(subject, verb, object)
      when is_binary(verb) do
    from(f in Activity,
      where:
        f.subject_id == ^uid!(subject) and f.object_id == ^uid!(object) and
          f.verb_id == ^verb,
      select: f.id
    )
  end

  @doc """
  Preloads the creation activity for an object.

  ## Examples

      > object_preload_create_activity(%Post{})
      # Object with preloaded creation activity

  """
  def object_preload_create_activity(object),
    do: object_preload_activity(object, :create)

  @doc """
  Preloads the activity for an object and verb.

  ## Examples

      > object_preload_activity(%Post{}, :like)
      # Object with preloaded activity

  """
  def object_preload_activity(object, verb \\ :create) do
    verb_id = verb_id(verb)

    query =
      from(activity in Activity,
        as: :activity,
        where: activity.verb_id == ^verb_id
      )

    repo().preload(object, activity: query)
  end

  @doc """
  Preloads creation activity for objects in a query.

  ## Examples

      > query_object_preload_create_activity(query, [])
      # Query with preloaded creation activities
  """
  def query_object_preload_create_activity(q, opts \\ []) do
    query_object_preload_activity(q, :create, :id, opts)
  end

  @doc """
  Preloads activity for objects in a query using the specified verb and object ID field.

  ## Examples

      > query_object_preload_activity(query, :like, :post_id, [])
      # Query with preloaded activities

  """
  def query_object_preload_activity(
        q,
        verb \\ :create,
        object_id_field \\ :id,
        opts \\ []
      )

  def query_object_preload_activity(q, :create, object_id_field, opts) do
    q
    |> reusable_join(:left, [o], activity in Activity,
      as: :activity,
      on: activity.id == field(o, ^object_id_field)
    )
    |> activity_preloads(opts)
  end

  def query_object_preload_activity(q, verb, object_id_field, opts) do
    verb_id = verb_id(verb)

    q
    |> reusable_join(:left, [o], activity in Activity,
      as: :activity,
      on:
        activity.object_id == field(o, ^object_id_field) and
          activity.verb_id == ^verb_id
    )
    |> activity_preloads(opts)
  end

  # def preload_seen(object, opts) do # TODO
  #  if subject_id = Enums.id(current_account(current_user) || current_user) do
  #     preload_query = from seen in Seen, as: :activity_seen, where: activity.id == seen.object_id and seen.subject_id == ^subject_id
  #     repo().preload(object, [activity: [seen: preload_query]])
  #   else
  #     q
  #   end
  # end

  @doc """
  Applies preloads to a query or or post-loads to object(s) with the specified options. See `activity_preloads/3` for what preload options you can specify.

  ## Examples

      > activity_preloads(query, preload: [])
      # Query with applied activity preloads

  """
  def activity_preloads(query_or_object_or_objects, opts) do
    opts = to_options(opts)
    activity_preloads(query_or_object_or_objects, opts[:preload], opts)
  end

  @doc """
  Applies preloads to a query or or post-loads to object(s) with the specified preloads and options.

  ## Examples

      > activity_preloads(query, [], [])
      # Original query, with no extra joins/preloads

      > activity_preloads(object, [], [])
      # Original object, with no extra assocs preloads

      > activity_preloads(object_or_query, [:with_creator], [])
      # Object or query with extra assocs preloads

      > activity_preloads(object_or_query, [:feed, :with_reply_to, :with_media, :with_object_more, :maybe_with_labelled])
      # Object or query several extra assoc preloads

  """
  def activity_preloads([], _, _) do
    debug("skip because we have an empty list")
    []
  end

  def activity_preloads(query_or_object_or_objects, preloads, opts) when is_list(preloads) do
    # debug(query, "query or data")
    # debug(preloads, "preloads inputted")
    :telemetry.span([:bonfire, :activities, :preloads], %{preloads: preloads}, fn ->
      opts =
        to_options(opts)
        |> Keyword.put(:preload, preloads)
        |> debug("opts with preloads inputted")

      result =
        if not is_nil(query_or_object_or_objects) and
             Ecto.Queryable.impl_for(query_or_object_or_objects) do
          preloads
          |> Bonfire.Social.FeedLoader.map_activity_preloads()
          |> debug("accumulated preloads to proload")
          |> Enum.reduce(query_or_object_or_objects, &prepare_activity_preloads(&2, &1, opts))
          |> debug("query with accumulated proloads")
        else
          already_preloaded = already_preloaded_from_opts(opts)

          preloads
          |> Bonfire.Social.FeedLoader.map_activity_preloads(already_preloaded)
          |> Enum.flat_map(&prepare_activity_preloads(nil, &1, opts))
          |> Enum.uniq()
          |> debug("accumulated postloads to try")
          |> maybe_repo_preload_activity(query_or_object_or_objects, ..., opts)
          # the UI shows keyword matches as a placeholder when it renders each card, so it asks to skip this (`skip_keyword_filter`); APIs, email and search still get the text replaced here
          |> then(fn loaded ->
            if opts[:skip_keyword_filter] == true,
              do: loaded,
              else:
                Bonfire.Social.filter_by_keywords(loaded, l("[Content blocked by filters]"), opts)
          end)

          # |> debug()
        end

      {result, %{}}
    end)
  end

  def activity_preloads(query, false, _opts) do
    query
  end

  def activity_preloads(query, preloads, opts) do
    activity_preloads(query, [preloads], opts)
  end

  defp prepare_activity_preloads(query, preload, opts) when is_atom(preload) do
    current_user_id = current_user_id(opts)

    skip_loading_user_ids =
      [current_user_id, id(opts[:subject_user])]
      |> filter_empty([])
      |> debug("skip_loading_user_ids")

    # pre-loading on a query
    if not is_nil(query) and Ecto.Queryable.impl_for(query) do
      case preload do
        :with_creator ->
          # This actually loads the creator of the object:
          # * In the case of a post, creator of the post
          # * In the case of like of a post, creator of the post
          # in feeds, we join the creator with a where clause to skip it when creator==subject
          query
          |> proload(:inner,
            activity: [
              :object
              # object: {"object_", [:created]}
            ]
          )
          |> maybe_preload_creator(skip_loading_user_ids, opts)

        :tags ->
          #   # Tags/mentions (this actual needs to be done by Repo.preload to be able to list more than one)
          query

        # |> proload( activity: [tags:  {"tag_", [:character, profile: :icon]}])

        :quote_tags ->
          # this actual needs to be done by Repo.preload to be able to list more than one
          query

        # |> proload(activity: [tags: {"tag_",   [:character, :post_content, created: [creator: {"creator_",   [:profile, :character]}]]}]
        # )

        :with_subject ->
          query
          |> maybe_preload_subject(skip_loading_user_ids, opts)

        :with_verb ->
          proload(query, activity: [:verb])

        :with_object ->
          proload(query, :inner, activity: [:object])

        :with_post_content ->
          proload(query,
            activity: [
              :sensitive,
              object: {"object_", [:post_content]}
            ]
          )

        :with_object_more ->
          proload(query,
            activity: [
              :sensitive,
              object: {"object_", [:post_content, :character, profile: :icon]}
            ]
          )

        :with_object_peered ->
          proload(query,
            activity: [
              object: {"object_", [:peered]}
            ]
          )

        :with_replied ->
          proload(query, activity: [:replied])

        :with_thread_name ->
          # the title is read straight off the root's `Named`, whether or not the viewer can read the root itself
          proload(query, activity: [replied: [:thread_named]])

        :with_thread ->
          query
          |> proload(activity: [:replied])
          |> preload(activity: [replied: [thread: ^maybe_preload_thread(opts)]])

        :with_thread_post ->
          # Preload the thread's full post content for showing thread start in feeds
          debug("thread post should be preloaded with custom query so boundaries can be applied")

          query
          |> proload(activity: [:replied])
          |> preload(
            activity: [
              replied: [
                thread: ^maybe_preload_thread_post(skip_loading_user_ids, opts)
              ]
            ]
          )
          |> debug("with thread_post")

        :with_parent ->
          # TODO: make proload check if the schema module of an assoc is enabled to avoid having to add conditionals like this?
          debug(
            Extend.module_enabled?(Bonfire.Classify.Tree, opts),
            "with_parent proload: Classify.Tree enabled?"
          )

          if Extend.module_enabled?(Bonfire.Classify.Tree, opts),
            do:
              proload(query, activity: [tree: [parent: [character: [:peered], profile: :icon]]])
              |> debug("with_parent proload: query with proload"),
            else: query

        :with_reply_to ->
          # If the root replied to anything, fetch that and its creator too. e.g.
          # * Alice's post that replied to Bob's post
          # * Bob liked alice's post

          # reply_query = fn reply_to_ids -> Bonfire.Common.Needles.list!(reply_to_ids, opts ++ [preload: [
          #            :post_content,
          #            :creator_of_reply_to
          #          ]]) end

          debug("reply_to should be preloaded with custom query so boundaries can be applied")

          if is_struct(query, Ecto.Query) and
               Enum.any?(query.preloads, fn
                 {:activity,
                  [
                    replied: [
                      reply_to: _
                    ]
                  ]} ->
                   true

                 other ->
                   debug(other)
                   false
               end) do
            warn("reply_to is already being preloaded")
            query
          else
            query
            |> proload(activity: [:replied])
            |> preload(
              activity: [
                replied: [
                  reply_to: ^maybe_preload_reply_to(skip_loading_user_ids, opts)
                ]
              ]
            )
            |> debug("with reply_to")
          end

        # |> Ecto.Query.preload([activity: {activity, [replied: ^reply_query]}])
        # |> proload(
        #   activity: [
        #     replied: [
        #       reply_to:
        #         {"reply_",
        #          [
        #            :post_content,
        #            created: [
        #              creator: {"reply_to_creator_", [:character, profile: :icon]}
        #            ]
        #          ]}
        #     ]
        #   ]
        # )
        # |> Ecto.Query.preload([activity: {activity, [replied: {replied, [reply_to: ^reply_query]}]}])
        # |> proload(activity: [replied: [reply_to: ^reply_query]] )

        # proload(query,
        #   activity: [
        #     replied: [
        #       reply_to:
        #         {"reply_",
        #          [
        #            :post_content,
        #            created: [
        #              creator: {"reply_to_creator_", [:character, profile: :icon]}
        #            ]
        #          ]}
        #     ]
        #   ]
        # )

        :with_media ->
          query
          |> proload(activity: [:sensitive])
          # the join is `bonfire_files`', an optional dependency here, so without it this loads no media
          |> then(
            &maybe_apply(Bonfire.Files.FeedFilters, :join_media, [&1, :left], fallback_return: &1)
          )
          # use preload (postload) instead of proload (join) because there can be many media, and with a function so each media has the cover flag of its link row (`Bonfire.Files.media_preloader/0`)
          |> preload(
            activity: [
              media: ^maybe_apply(Bonfire.Files, :media_preloader, [], fallback_return: [])
            ]
          )

        :per_media ->
          query
          |> proload(activity: [:sensitive])
          # Note: FeedLoader queries the Media at top level for :per_media feeds, so we don't re-join or preload it

          # |> join_media(:inner)
          # # use proload (join) instead of preload include the media in the query itself
          # |> proload(activity: [:media])

          |> debug("per_media preload applied")

        :sensitivity ->
          query
          |> proload(activity: [:sensitive])

        :activity_name ->
          query
          |> proload(activity: [:named])

        # |> Ecto.Query.exclude(:distinct)
        # |> distinct([media: media], desc: media.id)
        # ^ NOTE: the media id should be equivalent to the object id so not necessary to customise

        :maybe_with_labelled ->
          if Extend.extension_enabled?(:bonfire_label),
            do:
              query
              |> proload(
                activity: [
                  labelled:
                    {"labelled_",
                     [
                       :post_content
                       # :media,
                       # subject: [:profile]
                     ]}
                ]
              ),
            else: query

        # NOTE: media attached to the label should be loaded separately as there can be several

        # proload query, activity: [:media] # FYI: proloading media only queries one attachment
        :with_seen ->
          query_preload_seen(query, opts)

        :emoji ->
          # TODO: optimise so we don't load the Edge for non-like activities
          query
          |> proload(activity: [:emoji])

        :extra_info ->
          query
          |> proload(activity: [object: [:extra_info]])

        # post-loaded only, see below
        :with_request_edge ->
          query

        :with_quote_post_requested ->
          # NOTE: better only as postload
          #   quote_table_id = Bonfire.Social.Quotes.quote_verb_id()
          #   posts_query = from e in Edge, where: e.table_id == ^quote_table_id
          query

        #   |> proload(activity: [edge: ^{posts_query, [subject: [:profile, :character]]}])

        nil ->
          query

        other ->
          warn(other, "Unknown preload")
          query
      end
    else
      # post-loading on an struct or list of structs

      case preload do
        :with_creator ->
          # This actually loads the creator of the object:
          # * In the case of a post, creator of the post
          # * In the case of like of a post, creator of the post

          # preload_fn = fn ids, assoc ->
          #   debug(ids)
          #   debug(assoc)

          #   %{related_key: related_key, queryable: queryable} = assoc

          #   ids = Enum.reject(ids, fn id -> id in skip_loading_user_ids end)
          #   # TODO: how to also exclude the activity's subject_id?

          #   repo().all(
          #     from q in queryable,
          #       where: field(q, ^related_key) in ^ids
          #   )
          #   |> debug()
          # end

          # `creator` is through the `created` mixin on most objects, and a field of its own on those without it (eg. `Media`); Ecto applies the custom loader to the last link of a through chain, so this is `created: [creator: …]` for a post
          [
            object: [
              creator:
                {repo().reject_preload_ids(skip_loading_user_ids),
                 [character: [:peered], profile: :icon]}
            ]
          ]

        :tags ->
          tags_preload()

        :quote_tags ->
          # Quote tags are mixed pointers (posts, actors, and hashtags), so their schema-specific children are loaded from the concrete tag list after this association is loaded.
          [:tags]

        :with_subject ->
          # Subject here is standing in for the creator of the root. One day it may be replaced with it.
          # (:peered loaded for locality classification)
          [subject: [character: [:peered], profile: :icon]]

        :with_verb ->
          [:verb]

        :with_object ->
          [:object]

        :with_post_content ->
          [
            # :replied,
            object: [:post_content]
          ]

        :with_object_more ->
          [
            :replied,
            object: [:post_content]
            # object: [:post_content, :peered, :character, profile: :icon]
          ]

        :with_object_peered ->
          #  NOTE: :peered info is needed to correctly render remote posts, but only loaded when unknown, depending on feed type
          [
            object: [:peered]
          ]

        :with_replied ->
          [:replied]

        :with_thread_name ->
          [replied: [:thread_named]]

        :with_thread ->
          [replied: [thread: maybe_preload_thread(opts)]]

        :with_thread_post ->
          [
            replied: [
              thread: maybe_preload_thread_post(skip_loading_user_ids, opts)
            ]
          ]

        :with_parent ->
          debug(
            Extend.module_enabled?(Bonfire.Classify.Tree, opts),
            "with_parent preload: Classify.Tree enabled?"
          )

          if Extend.module_enabled?(Bonfire.Classify.Tree, opts),
            do:
              [tree: [parent: [character: [:peered], profile: :icon]]]
              |> debug("with_parent: preload list"),
            else: [] |> debug("with_parent: Tree not enabled, skipping")

        :with_reply_to ->
          [
            replied: [
              reply_to: maybe_preload_reply_to(skip_loading_user_ids, opts)
            ]
          ]

        :with_media ->
          [
            # with the cover flag of each media (`Bonfire.Files.media_preloader/0`)
            {:media, maybe_apply(Bonfire.Files, :media_preloader, [], fallback_return: [])},
            :sensitive
          ]

        :sensitivity ->
          [:sensitive]

        :activity_name ->
          [:named]

        :maybe_with_labelled ->
          maybe_with_labelled()

        :with_seen ->
          subquery = subquery_preload_seen(opts)
          if subquery, do: [seen: subquery], else: []

        :emoji ->
          [:emoji]

        :extra_info ->
          [object: [:extra_info]]

        # every ask's edge, which is the only thing that says what was asked for (to follow, to join, to quote: `requested_as/1`), joined to Request so the other edges an activity can have (likes, boosts, follows) stay unloaded. The quote details come along for the quote asks, which `maybe_preload_quote_request_subject/4` then completes
        :with_request_edge ->
          [
            edge:
              {from(e in Edge, join: r in Bonfire.Data.Social.Request, on: r.id == e.id),
               [
                 :request,
                 subject: [created: [creator: [profile: :icon, character: [:peered]]]]
               ]}
          ]

        :with_quote_post_requested ->
          quote_table_id = Bonfire.Social.Quotes.quote_verb_id()

          quote_edge_query = from e in Edge, where: e.table_id == ^quote_table_id

          [
            edge:
              {quote_edge_query,
               [
                 :request,
                 subject: [created: [creator: [profile: :icon, character: [:peered]]]]
               ]}
          ]

        nil ->
          []

        other ->
          warn(other, "Unknown preload")
          []
      end
    end
  end

  # FYI: join_media moved to `Bonfire.Files.FeedFilters.join_media/2`, since media are `bonfire_files`', an optional dependency here; parked

  def join_per_ap_activity(query, _inner) do
    query
    |> reusable_join(
      :inner,
      [activity: activity],
      object in Bonfire.Data.Social.APActivity,
      as: :object,
      on: activity.object_id == object.id
    )

    # ^ adds a join to show ONLY APActivity objects in activities
  end

  defp query_preload_seen(q, opts) do
    if subject_id = Enums.id(Bonfire.Social.Seen.normalize_subject(opts)) do
      table_id = Bonfire.Common.Types.table_id(Seen)

      q
      |> reusable_join(:left, [activity: activity], seen_edge in Edge,
        as: :seen,
        on:
          activity.id == seen_edge.object_id and seen_edge.table_id == ^table_id and
            seen_edge.subject_id == ^subject_id
      )
      |> preload([activity: activity, seen: seen],
        activity: {activity, seen: seen}
      )
    else
      q
    end
  end

  defp subquery_preload_seen(opts) do
    if subject_id = Enums.id(Bonfire.Social.Seen.normalize_subject(opts)) do
      table_id = Bonfire.Common.Types.table_id(Seen)

      from(seen_edge in Edge,
        where: seen_edge.table_id == ^table_id and seen_edge.subject_id == ^subject_id
      )
    end
  end

  def maybe_with_labelled do
    if Extend.extension_enabled?(:bonfire_label),
      do: [labelled: [:post_content, :media, subject: [:profile]]],
      else: []
  end

  # A post by one of these people above the outer query's reply: its `Replied.path` holds every ancestor, from the thread's root to the post it answers, so this is primary-key lookups on `created`, as many as the thread is deep. Correlated through the `:replied` binding the caller proloads
  defp posts_above_by(creator_ids) do
    from(created in Bonfire.Data.Social.Created,
      # with no reply link (some clients, like the encrypted messaging ones, put a message in a conversation by its thread alone), the thread's first post is what it answers, unless it is that post. Where there is a path, it already holds the thread's first post
      where:
        (fragment("? = ANY(?)", created.id, parent_as(:replied).path) or
           (created.id == parent_as(:replied).thread_id and
              created.id != parent_as(:replied).id)) and
          created.creator_id in ^creator_ids,
      select: 1
    )
  end

  defp maybe_preload_reply_to([], opts) do
    # If the root replied to anything, fetch that and its creator too. e.g.
    # * Alice's post that replied to Bob's post
    # * Bob liked alice's post

    Common.Needles.pointer_query(
      [],
      Enums.merge_uniq(opts,
        skip_boundary_check: false
        # preload: [:with_content, :creator_of_reply_to]
      )
    )
    |> preload(
      # [{"reply_to_",
      [
        :post_content,
        :media,
        :sensitive,
        # peered needed: the thread preview shows the post replied to as the thread's root, with its canonical link (Copy link), which is read from its `:peered`
        :peered,
        created: [
          creator: [character: [:peered], profile: :icon]
        ]
      ]
      # }]
    )
    |> debug("query to attempt loading reply_to")
  end

  defp maybe_preload_reply_to(skip_loading_user_ids, opts) do
    # If the root replied to anything, fetch that and its creator too. e.g.
    # * Alice's post that replied to Bob's post
    # * Bob liked alice's post

    Common.Needles.pointer_query(
      [],
      Enums.merge_uniq(opts,
        skip_boundary_check: false
        # preload: [:with_content, :creator_of_reply_to]
      )
    )
    |> preload(
      # [{"reply_to_",
      [
        :post_content,
        :media,
        :sensitive,
        :peered
        # :peered # needed: the thread preview shows the post replied to as the thread's root, with its canonical link (Copy link), which is read from its `:peered`
      ]
      # }]
    )
    |> reusable_join(
      :left,
      [reply_to],
      created in assoc(reply_to, :created),
      as: :created,
      on: created.creator_id not in ^skip_loading_user_ids
    )
    |> preload(
      # [{"reply_to_",
      created: [
        creator: [character: [:peered], profile: :icon]
      ]
      # }]
    )
    |> debug("query to attempt loading reply_to")
  end

  # just the thread root itself, loaded only when the viewer can read it: for pages that need to know whether there is a readable root (its id, to link the reply into it), not its content
  defp maybe_preload_thread(opts) do
    Common.Needles.pointer_query(
      [],
      Enums.merge_uniq(opts,
        skip_boundary_check: false
      )
    )
  end

  defp maybe_preload_thread_post([], opts) do
    # Preload the thread's full post content for showing thread start in feeds
    Common.Needles.pointer_query(
      [],
      Enums.merge_uniq(opts,
        skip_boundary_check: false
      )
    )
    |> preload([
      :post_content,
      :media,
      :sensitive,
      # Also preload the thread root's replied record (for reply counts in DiscussionPreviewActionsLive).
      # This adds one batched query to feeds using :with_thread_post, but avoids a more complex
      # conditional preload in the post-processing pipeline where edges aren't Ecto-preloadable.
      :replied,
      created: [
        creator: [character: [:peered], profile: :icon]
      ]
    ])
    |> debug("query to attempt loading thread_post")
  end

  defp maybe_preload_thread_post(skip_loading_user_ids, opts) do
    # Preload the thread's full post content for showing thread start in feeds
    Common.Needles.pointer_query(
      [],
      Enums.merge_uniq(opts,
        skip_boundary_check: false
      )
    )
    |> preload([
      :post_content,
      :media,
      :sensitive,
      :replied
    ])
    |> reusable_join(
      :left,
      [thread],
      created in assoc(thread, :created),
      as: :created,
      on: created.creator_id not in ^skip_loading_user_ids
    )
    |> preload(
      created: [
        creator: [character: [:peered], profile: :icon]
      ]
    )
    |> debug("query to attempt loading thread_post")
  end

  @doc """
  Optimizes the query to optionally include the subject data.

  If `skip_loading_user_ids` is empty, the subject is always included. Otherwise, it is included only if it is different from the users in `skip_loading_user_ids`.

  ## Examples

      > maybe_preload_subject(query, [], [])
      # returns query with subject preloaded

      > maybe_preload_subject(query, [1, 2, 3], [])
      # returns query with subject included only if subject.id not in [1, 2, 3]
  """
  def maybe_preload_subject(query, [], _opts) do
    query
    |> proload(
      activity: [
        subject:
          {"subject_",
           [
             character: [
               # :peered
             ],
             profile: [:icon]
           ]}
      ]
    )
    # always preload actor peered (UI falls back to actor locality when object.peered is nil)
    |> maybe_preload_subject_peered(true)
  end

  def maybe_preload_subject(query, skip_loading_user_ids, _opts) do
    # optimisation: only includes the subject if different current_user
    query
    |> proload([:activity])
    |> reusable_join(
      :left,
      [activity: activity],
      subject in assoc(activity, :subject),
      as: :subject,
      on: activity.subject_id not in ^skip_loading_user_ids
    )
    |> proload(
      activity: [
        subject:
          {"subject_",
           [
             character: [
               # :peered
             ],
             profile: [:icon]
           ]}
      ]
    )
    # always preload actor peered (UI falls back to actor locality when object.peered is nil)
    |> maybe_preload_subject_peered(true)
  end

  defp maybe_preload_subject_peered(query, true) do
    query
    |> proload(
      activity: [
        subject:
          {"subject_",
           [
             character: [:peered]
           ]}
      ]
    )
  end

  defp maybe_preload_subject_peered(query, _false) do
    query
  end

  @doc """
  Optionally joins the creator.

  Performs a query optimization: only includes the creator if different from the subject or current user.

  If `skip_loading_user_ids` is empty, the creator is always included. Otherwise, it is included only if it is different from the users in `skip_loading_user_ids`.

  ## Examples

      > maybe_preload_creator(query, [], [])
      # returns query with creator preloaded if different from the subject

      > maybe_preload_creator(query, [1, 2, 3], [])
      # returns query with creator included only if creator.id not in [1, 2, 3]
  """
  def maybe_preload_creator(query, skip_loading_user_ids, opts) do
    query
    |> maybe_join_creator(skip_loading_user_ids, opts)
    |> proload(
      activity: [
        object:
          {"object_",
           [
             # reusable_join should mean the above is respected and the creator mixins are only loaded when needed
             created: [
               creator:
                 {"creator_",
                  [
                    character: [
                      # :peered
                    ],
                    profile: [:icon]
                  ]}
             ]
           ]}
      ]
    )
    # always preload actor peered (see maybe_preload_subject)
    |> maybe_preload_creator_peered(true)

    # |> IO.inspect(label: "maybe_preload_creator")
  end

  def maybe_join_creator(query, [], opts) do
    if :with_subject in e(opts, :preload, []) do
      query
      # first join subject, since creator will only be loaded if different from the subject
      |> maybe_preload_subject([], opts)
      |> reusable_join(
        :left,
        [activity: activity, object: object],
        object_created in assoc(object, :created),
        as: :object_created
        # on: object_created.creator_id != activity.subject_id
      )
      |> reusable_join(
        :left,
        [activity: activity, object_created: object_created],
        creator in assoc(object_created, :creator),
        as: :object_creator,
        # only includes the created with creator_id if different than the subject
        on: object_created.creator_id != activity.subject_id
      )
    else
      query
      |> proload(
        activity: [
          object:
            {"object_",
             [
               :created
             ]}
        ]
      )
      |> reusable_join(
        :left,
        [activity: activity, object_created: object_created],
        subject in assoc(activity, :subject),
        as: :subject,
        #  preload subject if the object has no created info
        on: is_nil(object_created.id)
      )
      |> maybe_preload_subject([], opts)
    end
  end

  def maybe_join_creator(query, skip_loading_user_ids, opts) do
    if :with_subject in e(opts, :preload, []) do
      query
      # first join subject, since creator will only be loaded if different from the subject
      |> maybe_preload_subject(skip_loading_user_ids, opts)
      |> reusable_join(
        :left,
        [activity: activity, object: object],
        object_created in assoc(object, :created),
        as: :object_created
        # only includes the created with creator_id if different than the subject
        # on: object_created.creator_id != activity.subject_id
      )
      |> reusable_join(
        :left,
        [activity: activity, object_created: object_created],
        creator in assoc(object_created, :creator),
        as: :object_creator,
        # only includes the created with creator_id if different than the subject AND not excluded
        on:
          object_created.creator_id != activity.subject_id and
            object_created.creator_id not in ^skip_loading_user_ids
      )
    else
      query
      |> proload(
        activity: [
          object:
            {"object_",
             [
               :created
             ]}
        ]
      )
      |> reusable_join(
        :left,
        [activity: activity, object_created: object_created],
        creator in assoc(object_created, :creator),
        as: :object_creator,
        # only includes the creator if not excluded
        on: object_created.creator_id not in ^skip_loading_user_ids
      )
      |> reusable_join(
        :left,
        [activity: activity, object_created: object_created],
        subject in assoc(activity, :subject),
        as: :subject,
        #  preload subject if the object has no created info
        on: is_nil(object_created.id) and activity.subject_id not in ^skip_loading_user_ids
      )
      |> maybe_preload_subject(skip_loading_user_ids, opts)
    end
  end

  defp maybe_preload_creator_peered(query, true) do
    query
    |> proload(
      activity: [
        object:
          {"object_",
           [
             created: [
               creator:
                 {"creator_",
                  [
                    character: [
                      :peered
                    ]
                  ]}
             ]
           ]}
      ]
    )
  end

  defp maybe_preload_creator_peered(query, _false) do
    query
  end

  defp maybe_repo_preload_activity(%{edges: list} = page, preloads, opts)
       when is_list(list) do
    # pages
    maybe_repo_preload_activity_cases(List.first(list), page, preloads, opts)
  end

  defp maybe_repo_preload_activity(list, preloads, opts) when is_list(list) and list != [] do
    maybe_repo_preload_activity_cases(List.first(list), list, preloads, opts)
  end

  defp maybe_repo_preload_activity(%{} = object, preloads, opts) do
    maybe_repo_preload_activity_cases(nil, object, preloads, opts)
  end

  defp maybe_repo_preload_activity(object, _preloads, _opts) do
    warn(object, "Could not recognise activity object(s) to preload activity assoc")
    object
  end

  defp preload_nested_throuple(opts) do
    already_preloaded =
      already_preloaded_from_opts(opts)

    preloads =
      ((opts[:preload] || []) ++ (already_preloaded || []))
      |> debug("preloads")

    {nested_under, preload_nested} = opts[:preload_nested] || {nil, []}

    {nested_under, preload_nested, :with_reply_to in preloads and !opts[:skip_follow_reply_to]}
    |> debug("preload_nested_throuple")
  end

  defp already_preloaded_from_opts(opts) do
    (is_tuple(opts[:activity_preloads]) &&
       elem(opts[:activity_preloads], 0))
    |> debug("already_preloaded_from_opts")
  end

  defp maybe_repo_preload_activity_cases(example_object, objects, preloads, opts) do
    # debug(example_object)

    {nested_under, preload_nested, with_reply_to?} = preload_nested_throuple(opts)

    case example_object || objects do
      %Bonfire.Data.Social.Activity{} ->
        debug("preload with Activity")

        do_maybe_repo_preload(objects, List.wrap(preloads), opts)
        |> maybe_preload_nested_activity_and_reply_to(
          [],
          nested_under,
          preload_nested,
          with_reply_to?,
          preloads,
          opts
        )

      %Bonfire.Data.Edges.Edge{} ->
        debug(
          "preload with Edge (special case possible as long as we declare all the same assocs as Activity)"
        )

        do_maybe_repo_preload(objects, List.wrap(preloads), opts)
        |> maybe_preload_nested_activity_and_reply_to(
          [],
          nested_under,
          preload_nested,
          with_reply_to?,
          preloads,
          opts
        )

      %{activity: _, __struct__: _} = _map ->
        debug("activity within a parent struct")

        do_maybe_repo_preload(objects, [activity: preloads], opts)
        |> maybe_preload_nested_activity_and_reply_to(
          [:activity],
          nested_under,
          preload_nested,
          with_reply_to?,
          preloads,
          opts
        )

      %{activity: %{__struct__: _} = _activity} = _map ->
        # if is_list(objects) do
        debug("list of maps with activities")

        do_maybe_repo_preload(objects, [activity: preloads], opts)
        |> maybe_preload_nested_activity_and_reply_to(
          [:activity],
          nested_under,
          preload_nested,
          with_reply_to?,
          preloads,
          opts
        )

      # else
      #   debug("activity within a map")
      #   do_maybe_repo_preload(objects, [activity: preloads], opts)
      #   Map.put(map, :activity, do_maybe_repo_preload(activity, List.wrap(preloads), opts))
      # end

      _ ->
        warn(objects, "Could not preload activity data")
        objects
    end
  end

  defp maybe_preload_nested_activity_and_reply_to(
         objects,
         activity_nested_under,
         object_nested_under,
         preload_nested,
         _with_reply_to? = true,
         preloads,
         opts
       ) do
    objects
    |> maybe_preload_nested_activity_and_reply_to(
      activity_nested_under,
      object_nested_under,
      preload_nested,
      nil,
      preloads,
      opts
    )
    |> Bonfire.Common.Repo.Preload.maybe_follow_pointer_schemas(
      activity_nested_under ++ [:replied, :reply_to],
      preload_nested,
      opts
    )
    # Handle APActivity pointer preloading if needed
    |> maybe_preload_ap_activity_nested_objects(opts)
    |> debug("attempted_reply_to_nested")
  end

  defp maybe_preload_nested_activity_and_reply_to(
         objects,
         activity_nested_under,
         object_nested_under,
         preload_nested,
         _,
         preloads,
         opts
       ) do
    # FIXME: this is causing n+1 queries for ap_activity when loading a feed with unknown-type remote posts
    objects
    |> maybe_preload_quote_tag_children(activity_nested_under, preloads, opts)
    |> maybe_preload_quote_request_subject(activity_nested_under, preloads, opts)
    |> Bonfire.Common.Repo.Preload.maybe_follow_pointer_schemas(
      object_nested_under || activity_nested_under ++ [:object],
      preload_nested,
      opts
    )
    # Handle APActivity pointer preloading if needed
    |> maybe_preload_ap_activity_nested_objects(opts)
  end

  defp maybe_preload_quote_tag_children(objects, activity_nested_under, _preloads, opts) do
    if :quote_tags in List.wrap(opts[:preload]) do
      path = activity_nested_under ++ [:tags]

      if is_list(objects) do
        # load the tag children for the WHOLE list in one pass (`prune: true` already handles the mixed schemas the tags can be), then hand each object back its own tags, previously this ran one `maybe_preload` per object
        case objects |> Enum.flat_map(&tags_at(&1, path)) |> Enum.uniq_by(&id/1) do
          [] ->
            objects

          tags ->
            # a quote shows the post it quotes, so quoted posts the viewer may not read are dropped here, for the whole page in one boundary query
            kept =
              tags
              |> preload_tag_children(opts)
              |> Bonfire.Social.Tags.drop_unreadable_quotes(opts)

            by_id = Map.new(kept, &{id(&1), &1})
            dropped = MapSet.new(tags, &id/1) |> MapSet.difference(MapSet.new(kept, &id/1))

            Enum.map(objects, &put_preloaded_tags(&1, path, by_id, dropped))
        end
      else
        case tags_at(objects, path) do
          [] ->
            objects

          tags ->
            put_in(
              objects,
              Enums.access_keys(path),
              tags
              |> preload_tag_children(opts)
              |> Bonfire.Social.Tags.drop_unreadable_quotes(opts)
            )
        end
      end
    else
      objects
    end
  end

  # NOTE: an object carrying no tags at this path is skipped rather than traversed. eg. a search hit for a user has no `activity` at all, and `Access.key/2`'s default only covers a *missing* key, so walking an explicit nil raised `BadMapError` (which 500'd every `@` mention autocomplete request)
  defp tags_at(object, path) do
    case ed(object, path, nil) do
      [_ | _] = tags -> tags
      _ -> []
    end
  end

  defp put_preloaded_tags(object, path, by_id, dropped) do
    case tags_at(object, path) do
      [] ->
        object

      tags ->
        # `maybe_preload` groups by schema, so match the loaded tags back up by id rather than position
        put_in(
          object,
          Enums.access_keys(path),
          tags
          |> Enum.reject(&MapSet.member?(dropped, id(&1)))
          |> Enum.map(&(by_id[id(&1)] || &1))
        )
    end
  end

  defp preload_tag_children(tags, opts) do
    repo().maybe_preload(
      tags,
      [:character, :post_content, created: [creator: [:profile, :character]]],
      opts |> Keyword.put(:prune, true) |> Keyword.put_new(:follow_pointers, false)
    )
  end

  defp maybe_preload_quote_request_subject(objects, activity_nested_under, _preloads, opts) do
    if Enum.any?(
         [:with_request_edge, :with_quote_post_requested],
         &(&1 in List.wrap(opts[:preload]))
       ) do
      Bonfire.Common.Repo.Preload.maybe_follow_pointer_schemas(
        objects,
        activity_nested_under ++ [:edge, :subject],
        [
          {Bonfire.Data.Social.Post,
           [:post_content, created: [creator: [profile: :icon, character: [:peered]]]]}
        ],
        opts
      )
    else
      objects
    end
  end

  defp maybe_preload_ap_activity_nested_objects(objects, opts) do
    if Keyword.get(opts, :preload_ap_activity_embedded, true) do
      # debug("we need to preload AP activity pointers")
      Bonfire.Social.APActivities.preload_nested_objects(objects, opts)
    else
      # debug("no need to preload AP activity pointers")
      objects
    end
  end

  defp do_maybe_repo_preload(objects, preloads, opts) do
    opts
    #  NOTE: avoid following all pointers (using preload_nested_throuple and maybe_preloads_per_nested_schema for specific ones instead)
    |> Keyword.put_new(:follow_pointers, false)
    # a feed is genuinely heterogeneous (posts, polls/votes, follows, media…) and this preload list is a superset, `prune: true` fits it per schema (proactive per-schema batching) instead of relying on the raise-and-recover path (which tripwires in test)
    |> Keyword.put(:prune, true)
    |> repo().maybe_preload(objects, preloads, ...)
  end

  @doc """
  Gets an activity by its ID.

  ## Examples

      > get("activity_id", [])
  """
  def get(id, opts) when is_binary(id), do: repo().single(read_query([id: id], opts))

  @doc "An activity's tags as the `:tags` postload loads them: mentioned characters with their profile, and a hashtag's name in `:named` (the API's `mentions`/`hashtags`, the web's chips)."
  def tags_preload, do: [tags: [:character, :named, profile: :icon]]

  @doc """
  Retrieves an activity based on a query and options.

  ## Examples

      > read(query)
      # returns an activity based on the provided query

      > read(object_id)
      # returns an activity for the provided object ID (usually a create activity)
  """
  def read(query, opts \\ []),
    do:
      read_query(query, opts)
      |> as_permitted_for(opts, [:read])
      # |> debug("a")
      |> repo().single()

  @doc """
  Constructs a query for reading activities based on input.

  ## Examples

      > read_query(query, opts)

      > read_query(object_id, opts)
  """
  def read_query(query, opts \\ [])

  def read_query(object_id, opts) when is_binary(object_id),
    do: read_query([object_id: object_id], opts)

  def read_query(%Ecto.Query{} = query, %User{} = user),
    do: read_query(query, current_user: user)

  def read_query(%Ecto.Query{} = query, opts) do
    opts = to_options(opts)
    # debug(opts, "opts")
    query
    |> debug("base query")
    |> query_object_preload_create_activity(
      Keyword.put_new(opts, :preload, [:default, :with_media, :with_reply_to, :with_parent])
    )
    |> debug("activity query")

    # |> debug("permitted query")

    #  #|> repo().maybe_preload(controlled: [acl: [grants: [access: [:interacts]]]])
    # |> debug
  end

  def read_query(filters, opts) when is_map(filters) or is_list(filters) do
    # current_user = current_user(opts)
    Activity
    |> maybe_filter(filters, opts)
    |> read_query(opts)
  end

  def maybe_filter(query, filters, opts \\ [])

  def maybe_filter(query, filters, opts) when is_list(filters) or is_map(filters) do
    # filters = Keyword.drop(filters, @skip_warn_filters)
    Enum.reduce(filters, query, &maybe_filter(&2, &1, opts))
    |> query_filter(filters)
    |> debug()
  end

  def maybe_filter(query, {:activity_types, types}, _opts) do
    debug(types, "filter by activity_types")

    case Verbs.ids(types) do
      verb_ids when is_list(verb_ids) and verb_ids != [] ->
        # debug(verb_ids, label: "filter by verb_ids")
        where(query, [activity: activity], activity.verb_id in ^verb_ids)

      _other ->
        # debug(other, label: "no verb_ids")
        query
    end
  end

  def maybe_filter(query, {:exclude_activity_types, types}, opts) do
    debug(types, "filter by exclude_activity_types")

    case Verbs.ids(types) do
      verb_ids when is_list(verb_ids) and verb_ids != [] ->
        # FIXME: would this work if any exclude_verb_ids are also set?
        maybe_filter(query, {:exclude_verb_ids, verb_ids}, opts)

      _ ->
        query
    end
  end

  def maybe_filter(query, {:exclude_verb_ids, exclude_verb_ids}, opts) do
    exclude_verb_ids =
      List.wrap(exclude_verb_ids)

    # |> debug("filter by exclude_verb_ids")

    current_user_id =
      current_user_id(opts)

    request_verb_id = "1NEEDPERM1SS10NT0D0TH1SN0W"

    cond do
      opts[:include_requests] ->
        where(query, [activity: activity], activity.verb_id not in ^exclude_verb_ids)

      current_user_id && request_verb_id not in exclude_verb_ids ->
        exclude_verb_ids = exclude_verb_ids ++ [request_verb_id]

        # FIXME: would this also be triggered if no exclude_activity_types or exclude_verb_ids are provided?
        query
        |> where(
          [activity: activity],
          activity.verb_id not in ^exclude_verb_ids or
            (activity.verb_id == ^request_verb_id and activity.object_id == ^current_user_id)
        )

      true ->
        exclude_verb_ids = exclude_verb_ids ++ [request_verb_id]
        where(query, [activity: activity], activity.verb_id not in ^exclude_verb_ids)
    end
  end

  def maybe_filter(query, {:object_types, types}, opts) when not is_nil(types) and types != [] do
    exclude_table_ids = e(opts, :filters, :exclude_table_ids, [])

    case Objects.partition_table_types(types) |> debug("object_type_tables") do
      {table_ids, [], false} when is_list(table_ids) and table_ids != [] ->
        query
        |> maybe_join_filter_activity(exclude_table_ids)
        |> proload(:inner, activity: [:object])
        |> where(
          [object: object],
          object.table_id in ^table_ids and
            is_nil(object.deleted_at) and object.table_id not in ^exclude_table_ids
        )

      {[], other_types, false} when is_list(other_types) and other_types != [] ->
        query
        |> maybe_join_filter_activity(exclude_table_ids)
        |> join_per_ap_activity(:inner)
        |> proload(:inner, activity: [:object])
        |> where(
          [object: object],
          fragment("(?)->'object'->>'type' = ANY(?)", object.json, ^other_types) or
            fragment("(?)->>'type' = ANY(?)", object.json, ^other_types)
        )

      {[], [], false} ->
        # no object types to filter by
        query

      {table_ids, other_types, false}
      when is_list(table_ids) and table_ids != [] and is_list(other_types) and
             other_types != [] ->
        # mixed table-backed types (e.g. articles) and APActivity JSON types (e.g. books):
        # OR the two checks, with the APActivity LEFT-joined under its own alias so
        # table-backed objects aren't dropped (join_per_ap_activity's inner join would)
        query
        |> maybe_join_filter_activity(exclude_table_ids)
        |> proload(:inner, activity: [:object])
        |> reusable_join(:left, [activity: activity], ap_object in Bonfire.Data.Social.APActivity,
          as: :ap_object,
          on: activity.object_id == ap_object.id
        )
        |> where(
          [object: object, ap_object: ap_object],
          is_nil(object.deleted_at) and object.table_id not in ^exclude_table_ids and
            (object.table_id in ^table_ids or
               fragment("(?)->'object'->>'type' = ANY(?)", ap_object.json, ^other_types) or
               fragment("(?)->>'type' = ANY(?)", ap_object.json, ^other_types))
        )

      other ->
        msg =
          l(
            "Sorry, you cannot currently combine these filters (%{types_list}), please try removing the last filter you added.",
            types_list: inspect(types)
          )

        error(other, msg)
        raise msg
    end
  end

  def maybe_filter(query, {:object_categories, categories}, _opts)
      when not is_nil(categories) and categories != [] do
    cats =
      categories
      |> List.wrap()
      # |> Enum.map(&(&1 |> to_string() |> Bonfire.Social.Events.Categories.normalize()))
      # the vocabulary moved to `bonfire_gatherings` (deprecated); without it a category is kept as given
      |> Enum.map(
        &maybe_apply(Bonfire.Gatherings.EventCategories, :normalize, [to_string(&1)],
          fallback_return: to_string(&1)
        )
      )
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    if cats == [] do
      query
    else
      # FEP-8a8e event `category` lives in the APActivity json (nested under "object" or flat)
      # with source-defined casing (e.g. Mobilizon emits lowercase "music"), so normalise both
      # sides to UPPER_SNAKE to match. Events are already inner-joined via the co-present
      # `object_types: ["Event"]` filter; the join here is reusable so it won't double up.
      # NOTE: matches a scalar `category` only — array-valued categories (allowed by FEP-8a8e)
      # aren't filtered yet.
      query
      |> join_per_ap_activity(:inner)
      |> proload(:inner, activity: [:object])
      |> where(
        [object: object],
        fragment(
          "upper(replace(replace((?)->'object'->>'category', ' ', '_'), '-', '_')) = ANY(?)",
          object.json,
          ^cats
        ) or
          fragment(
            "upper(replace(replace((?)->>'category', ' ', '_'), '-', '_')) = ANY(?)",
            object.json,
            ^cats
          )
      )
    end
  end

  def maybe_filter(query, {:exclude_object_types, types}, _opts) when not is_nil(types) do
    debug(types, "filter by exclude_object_types")

    # case Objects.prepare_exclude_object_types(
    #        types ++ Bonfire.Social.FeedLoader.skip_types_default()
    #      ) do
    #   exclude_table_ids when is_list(exclude_table_ids) and exclude_table_ids != [] ->
    #     debug(types, "filter by exclude_table_ids")
    #     maybe_filter(query, {:exclude_table_ids, exclude_table_ids}, [])

    #   #
    #   other ->
    # TODO: support custom APActivity types
    # debug(other, "other exclude_table_ids")
    query
    # end
  end

  def maybe_filter(query, {:exclude_table_ids, exclude_table_ids}, _opts)
      when is_list(exclude_table_ids) and exclude_table_ids != [] do
    debug(exclude_table_ids, "filter by exclude_table_ids")

    query
    |> maybe_join_filter_activity(exclude_table_ids)
    |> reusable_join(:inner, [activity: activity], object in Pointer,
      as: :object,
      # Don't show certain object types (like messages) or anything deleted
      on:
        object.id == activity.object_id and
          is_nil(object.deleted_at) and object.table_id not in ^exclude_table_ids
    )
  end

  # `creators` and `exclude_creators` are `Bonfire.Social.Objects.maybe_filter/3`'s, since they are about who created the object. `FeedLoader` runs both modules' clauses for every filter, so a second copy here would apply twice

  # replies with a post by one of these people anywhere above them in the thread
  def maybe_filter(query, {:reply_to_creators, creators}, _opts) do
    case Types.uids(creators) do
      nil ->
        query

      ids ->
        query
        |> proload(activity: [:replied])
        |> where(exists(posts_above_by(ids)))
    end
  end

  # the rest, including what is not a reply at all, whose `path` is empty
  def maybe_filter(query, {:exclude_reply_to_creators, creators}, _opts) do
    case Types.uids(creators) do
      nil ->
        query

      ids ->
        query
        |> proload(activity: [:replied])
        |> where(not exists(posts_above_by(ids)))
    end
  end

  def maybe_filter(query, {:subjects, subjects}, opts) do
    case subjects do
      :visible ->
        boundarise(query, activity.subject_id, opts)

      [:visible] ->
        boundarise(query, activity.subject_id, opts)

      _ ->
        current_user_id = current_user_id(opts)

        case subjects
             |> List.wrap()
             |> Enum.map(fn
               :me -> current_user_id
               id -> id
             end)
             |> Types.uids() do
          [] ->
            debug(subjects, "unrecognised subject")
            query

          ids ->
            where(query, [activity: activity], activity.subject_id in ^ids)
        end
    end
  end

  def maybe_filter(query, {:exclude_subjects, subjects}, opts) do
    current_user_id = current_user_id(opts)

    case subjects
         |> List.wrap()
         |> Enum.map(fn
           :me -> current_user_id
           id -> id
         end)
         |> Types.uids() do
      [] ->
        debug(subjects, "unrecognised subject")
        query

      ids ->
        where(query, [activity: activity], activity.subject_id not in ^ids)
    end
  end

  def maybe_filter(query, {:subject_types, types}, _opts) do
    case Bonfire.Common.Types.table_types(types) do
      table_ids when is_list(table_ids) and table_ids != [] ->
        where(query, [subject: subject], subject.table_id in ^table_ids)

      _ ->
        query
    end
  end

  def maybe_filter(query, {:exclude_subject_types, types}, _opts) do
    case Bonfire.Common.Types.table_types(types) |> debug("exclude_subject_types table_ids") do
      table_ids when is_list(table_ids) and table_ids != [] ->
        query
        |> proload(activity: [:subject])
        |> where([subject: subject], subject.table_id not in ^table_ids)

      _ ->
        query
    end
  end

  # A post published inside a group/topic keeps the person as its activity subject; its
  # category context lives on the object's Tree mixin. This complements
  # exclude_subject_types, which covers activities authored by a Category (for example a
  # group auto-boost), so the UI's "Group activities" switch can hide both representations.
  def maybe_filter(query, {:exclude_category_contexts, true}, opts) do
    if Extend.module_enabled?(Bonfire.Classify.Tree, opts) do
      query
      |> reusable_join(
        :left,
        [activity: activity],
        category_context in Bonfire.Classify.Tree,
        as: :category_context,
        on: category_context.id == activity.object_id
      )
      |> where([category_context: category_context], is_nil(category_context.parent_id))
    else
      query
    end
  end

  def maybe_filter(query, {:exclude_category_contexts, _}, _opts), do: query

  def maybe_filter(query, {:subject_circles, circle_ids}, opts) do
    case Types.uids(circle_ids, nil) do
      nil ->
        warn(circle_ids, "unrecognized circle_ids")
        query

      circle_ids ->
        case readable_circle_ids(circle_ids, opts) do
          # none readable: show nothing, rather than the whole feed
          [] -> where(query, false)
          circle_ids -> filter_subject_circles(query, circle_ids)
        end
    end
  end

  # an id is a ULID, which sorts by when it was made, so "known for at most n days" is a bound on the subject's id and needs no join
  def maybe_filter(query, {:subject_known_since_days, days}, _opts) when is_integer(days) do
    since = DateTime.add(DateTime.utc_now(), -days, :day)

    where(
      query,
      [activity: activity],
      activity.subject_id >= ^Bonfire.Common.DatesTimes.generate_ulid(since)
    )
  end

  def maybe_filter(query, {:exclude_subject_circles, circle_ids}, opts) do
    case Types.uids(circle_ids, nil) do
      nil ->
        warn(circle_ids, "unrecognized circle_ids")
        query

      circle_ids ->
        case readable_circle_ids(circle_ids, opts) do
          [] -> query
          circle_ids -> filter_exclude_subject_circles(query, circle_ids)
        end
    end
  end

  # object ids, and/or origins (`:local`, `:remote`, `:any`) judged on the object's own `Peered` row: an activity matches if any entry does
  def maybe_filter(query, {:objects, objects}, _opts) do
    {origins, ids} =
      objects |> List.wrap() |> Enum.split_with(&(&1 in [:local, :remote, :any]))

    objects_probe =
      from(p in Peered, where: p.id == parent_as(:activity).object_id)

    case {Types.uids(ids) || [], origin_scope(origins)} do
      {[], nil} ->
        query

      {ids, nil} ->
        where(query, [activity: activity], activity.object_id in ^ids)

      {[], scope} ->
        where_origin(query, scope, :activity, :object_id)

      {_ids, :any} ->
        query

      {ids, :remote} ->
        where(query, [activity: activity], activity.object_id in ^ids or exists(objects_probe))

      {ids, :local} ->
        where(
          query,
          [activity: activity],
          activity.object_id in ^ids or not exists(objects_probe)
        )
    end
  end

  def maybe_filter(query, {:exclude_objects, object}, _opts) do
    case Types.uid_or_uids(object) do
      id when is_binary(id) ->
        where(query, [activity: activity], activity.object_id != ^id)

      ids when is_list(ids) and ids != [] ->
        where(query, [activity: activity], activity.object_id not in ^ids)

      _ ->
        query
    end
  end

  # "Anywhere" (`:all`, which the feed filter editor sends to clear the origin) is no origin filter, here rather than in each page, so no host has to drop it first: left in, it was read as an instance's domain and the query raised
  def maybe_filter(query, {:origin, origin}, opts) when is_list(origin) and origin != [] do
    case origin -- [:all, "all"] do
      [] -> query
      ^origin -> filter_by_origin(query, origin, opts)
      rest -> maybe_filter(query, {:origin, rest}, opts)
    end
  end

  def maybe_filter(query, {:origin, origin}, opts) when not is_nil(origin),
    do: maybe_filter(query, {:origin, List.wrap(origin)}, opts)

  # Keep rules: each is a `NOT EXISTS` over the activity's object (or subject), by the origin of a creator or subject (`:local` has no `Peered` row, `:remote` has one, `:any` skips the test). See `Bonfire.Social.FeedFilters` for what each key counts and its limits.

  def maybe_filter(query, {key, value}, _opts)
      when key in [:exclude_interacted, :exclude_threads, :exclude_followed_by] do
    case origin_scope(value) do
      nil -> query
      scope -> exclude_by_origin(query, key, scope)
    end
  end

  @doc """
  The one origin a keep-rule value stands for: `:local`, `:remote` or `:any`, or `nil` when it names none (so the filter is not applied).

  The value is what `FeedFilters` casts it to, a list (`[:local]`), but one atom or a string works too. Both origins together are `:any`.

  ## Examples

      iex> origin_scope([:local])
      :local

      iex> origin_scope("remote")
      :remote

      iex> origin_scope([:local, :remote])
      :any

      iex> origin_scope([:foo])
      nil
  """
  def origin_scope(value) do
    scopes =
      value
      |> List.wrap()
      |> Enum.map(&maybe_to_atom/1)
      |> Enum.filter(&(&1 in [:local, :remote, :any]))
      |> Enum.uniq()

    case scopes do
      [] -> nil
      [scope] -> scope
      _ -> :any
    end
  end

  @doc """
  Keeps the rows of a (sub)query whose `field` on the named binding `as` points at a character of the given origin: `:local` has no `Peered` row, `:remote` has one, `:any` keeps every row. It is the "has / has no `Peered`" part the keep rules share.

  Limit: a row whose `field` is `nil` counts as local, as nothing proves it is remote. `as` has to be a named binding of the query it is applied to, as the `Peered` probe is a subquery correlated to it.
  """
  def where_origin(query, :any, _as, _field), do: query

  def where_origin(query, :local, as, field) do
    where(query, not exists(from(p in Peered, where: p.id == field(parent_as(^as), ^field))))
  end

  def where_origin(query, :remote, as, field) do
    where(query, exists(from(p in Peered, where: p.id == field(parent_as(^as), ^field))))
  end

  defp exclude_by_origin(query, :exclude_interacted, scope) do
    edge_table_ids =
      [
        Bonfire.Data.Social.Like,
        Bonfire.Data.Social.Boost,
        Bonfire.Data.Social.Bookmark,
        Bonfire.Data.Social.Pin
      ]
      |> Enum.map(&Types.table_id/1)

    # a like, boost, bookmark or pin on the object by a subject of the origin, other than the object's own creator
    edge =
      from(e in Edge,
        as: :keep_edge,
        where: e.object_id == parent_as(:activity).object_id and e.table_id in ^edge_table_ids,
        where:
          not exists(
            from(oc in Bonfire.Data.Social.Created,
              where:
                oc.id == parent_as(:keep_edge).object_id and
                  oc.creator_id == parent_as(:keep_edge).subject_id
            )
          )
      )
      |> where_origin(scope, :keep_edge, :subject_id)

    # a post by a creator of the origin quoting the object (`Tagged` with it), other than the object's own creator
    quote_post =
      from(t in Bonfire.Tag.Tagged,
        as: :keep_quote,
        join: c in Bonfire.Data.Social.Created,
        as: :keep_quote_created,
        on: c.id == t.id,
        where: t.tag_id == parent_as(:activity).object_id,
        where:
          not exists(
            from(oc in Bonfire.Data.Social.Created,
              where:
                oc.id == parent_as(:keep_quote).tag_id and
                  oc.creator_id == parent_as(:keep_quote_created).creator_id
            )
          )
      )
      |> where_origin(scope, :keep_quote_created, :creator_id)

    # a reply to the object by a creator of the origin, other than the object's own creator
    reply =
      from(r in Bonfire.Data.Social.Replied,
        as: :keep_reply,
        join: c in Bonfire.Data.Social.Created,
        as: :keep_reply_created,
        on: c.id == r.id,
        left_join: oc in Bonfire.Data.Social.Created,
        on: oc.id == r.reply_to_id,
        where: r.reply_to_id == parent_as(:activity).object_id,
        where: is_nil(oc.creator_id) or oc.creator_id != c.creator_id
      )
      |> where_origin(scope, :keep_reply_created, :creator_id)

    where(
      query,
      [activity: activity],
      not exists(edge) and not exists(quote_post) and not exists(reply)
    )
  end

  defp exclude_by_origin(query, :exclude_threads, scope) do
    # the object's thread is its `Replied.thread_id`, or itself when it has no `Replied` row (it opens a thread). Left join, not correlated to the replies searched, so each probe is one lookup by thread id
    in_thread_by_origin =
      from(r in Bonfire.Data.Social.Replied,
        as: :keep_thread_reply,
        join: c in Bonfire.Data.Social.Created,
        as: :keep_thread_created,
        on: c.id == r.id,
        left_join: own in Bonfire.Data.Social.Replied,
        as: :keep_thread_own,
        on: own.id == parent_as(:activity).object_id,
        left_join: oc in Bonfire.Data.Social.Created,
        on: oc.id == parent_as(:activity).object_id,
        where: r.thread_id == coalesce(own.thread_id, parent_as(:activity).object_id),
        where: is_nil(oc.creator_id) or oc.creator_id != c.creator_id
      )
      |> where_origin(scope, :keep_thread_created, :creator_id)

    # the thread's opener, which may have no `Replied` row of its own
    opener_by_origin =
      from(c in Bonfire.Data.Social.Created,
        as: :keep_opener_created,
        left_join: own in Bonfire.Data.Social.Replied,
        as: :keep_opener_own,
        on: own.id == parent_as(:activity).object_id,
        left_join: oc in Bonfire.Data.Social.Created,
        on: oc.id == parent_as(:activity).object_id,
        where: c.id == coalesce(own.thread_id, parent_as(:activity).object_id),
        where: is_nil(oc.creator_id) or oc.creator_id != c.creator_id
      )
      |> where_origin(scope, :keep_opener_created, :creator_id)

    where(
      query,
      [activity: activity],
      not exists(in_thread_by_origin) and not exists(opener_by_origin)
    )
  end

  defp exclude_by_origin(query, :exclude_followed_by, scope) do
    follow_table_id = Types.table_id(Bonfire.Data.Social.Follow)

    followed_by_origin =
      from(e in Edge,
        as: :keep_follow,
        where: e.object_id == parent_as(:activity).subject_id and e.table_id == ^follow_table_id
      )
      |> where_origin(scope, :keep_follow, :subject_id)

    where(query, [activity: activity], not exists(followed_by_origin))
  end

  # TODO? put somewhere more relevant:

  def maybe_filter(query, {:in_thread, threads}, _opts) do
    query
    # |> proload(activity: [:replied])
    |> Bonfire.Social.Threads.filter(:in_thread, threads, ...)
  end

  def maybe_filter(query, {:tree_parent, parents}, _opts) do
    query
    |> proload(activity: [:tree])
    |> where([tree: tree], tree.parent_id in ^uids(parents))
  end

  # an ask records its answer on the Request, and an Activity is a mixin, so for an ask the activity's own id is the request's. A LEFT join because `:pending` has to leave what is not an ask alone: a post has no request row, both timestamps come back null, and it counts as not answered
  def maybe_filter(query, {:request_status, statuses}, _opts)
      when is_list(statuses) and statuses != [] do
    query
    |> reusable_join(:left, [activity: activity], request in Bonfire.Data.Social.Request,
      as: :request_status,
      on: request.id == activity.id
    )
    |> where(^request_status_matches(statuses))
  end

  def maybe_filter(query, filters, _opts) do
    debug(filters, "no supported activity-related filters defined")
    query
  end

  # A circle filter only uses circles the reader may read (`Circles.readable_ids/2`, also the circle page's rule): filtering by anyone else's list or block circle, to include or to exclude, would show who is in it
  # A caller that already skips boundary checks (an admin or system load) keeps every circle
  defp readable_circle_ids(circle_ids, opts) do
    if skip_boundary_check?(opts),
      do: circle_ids,
      else: Bonfire.Boundaries.Circles.readable_ids(circle_ids, current_user(opts))
  end

  # include only members of the specified circles
  defp filter_subject_circles(query, circle_ids) do
    reusable_join(
      query,
      :inner,
      [activity: activity],
      subject_encircle in Bonfire.Data.AccessControl.Encircle,
      as: :subject_encircle,
      on:
        activity.subject_id == subject_encircle.subject_id and
          subject_encircle.circle_id in ^circle_ids
    )
  end

  # exclude members of all specified circles
  defp filter_exclude_subject_circles(query, circle_ids) do
    query
    |> reusable_join(
      :left,
      [activity: activity],
      subject_disencircle in Bonfire.Data.AccessControl.Encircle,
      as: :subject_disencircle,
      on:
        activity.subject_id == subject_disencircle.subject_id and
          subject_disencircle.circle_id in ^circle_ids
    )
    |> where([subject_disencircle: subject_disencircle], is_nil(subject_disencircle.id))
  end

  # several statuses are either of them. Accepting clears `ignored_at` and ignoring clears `accepted_at` (`Requests.mark_accepted/2`, `Requests.mark_ignored/2`), so at most one timestamp is ever set
  defp request_status_matches(statuses) do
    Enum.reduce(statuses, dynamic([], false), fn
      :pending, matches ->
        dynamic(
          [request_status: request],
          ^matches or (is_nil(request.accepted_at) and is_nil(request.ignored_at))
        )

      :accepted, matches ->
        dynamic([request_status: request], ^matches or not is_nil(request.accepted_at))

      :ignored, matches ->
        dynamic([request_status: request], ^matches or not is_nil(request.ignored_at))

      _unknown, matches ->
        matches
    end)
  end

  def maybe_join_filter_activity(query, exclude_table_ids) do
    query
    # |> proload([:activity])
    # this loads the Pointer for the Activity, only in cases where the Activity ID does not match the Object ID which means this isn't a Create activity, and allows us to check that the Object (which may be boosted/liked/flagged/etc in this Activity) is not deleted or an excluded type
    |> reusable_join(:left, [activity: activity], activity_pointer in Pointer,
      as: :activity_pointer,
      on: activity.object_id != activity.id and activity_pointer.id == activity.id
    )
    |> where(
      [activity_pointer: activity_pointer],
      is_nil(activity_pointer.deleted_at) and
        (is_nil(activity_pointer.table_id) or activity_pointer.table_id not in ^exclude_table_ids)
    )
  end

  @doc """
  Constructs a query based on filters and optional user context.

  ## Examples

      > query(filters)

      iex> query([my: :feed], [current_user: nil])
      ** (Bonfire.Fail.Auth) You need to log in first.
  """
  def query(filters \\ [], opts_or_current_user \\ [])

  def query([my: :feed], opts_or_current_user) do
    current_user = current_user_required!(opts_or_current_user)
    query([feed_id: uid(current_user)], opts_or_current_user)
  end

  def query(filters, opts_or_current_user) do
    # debug(filters, "filters")
    # debug(opts_or_current_user, "opts or user")
    FeedActivities.query(
      filters,
      opts_or_current_user,
      from(a in Activity, as: :main_object)
    )
  end

  @doc """
  Processes and structures activity data within an object.

  ## Examples

      iex> %{id: 1, activity: %{id: 2}} = activity_under_object(%{id: 1, activity: %Bonfire.Data.Social.Activity{id: 2}})

  """
  # this is a hack to mimic the old structure of the data provided to
  # the activity component, which will we refactor soon(tm)
  def activity_under_object(
        %{activity: %{object: %{id: _} = enclosed_object} = activity} = top_object
      ) do
    Map.drop(activity, [:object])
    # `maybe_merge_to_struct` (not a raw `Map.merge`) so the result stays a valid struct of the enclosed object's type: `struct/2` drops non-schema keys, so a `Needle.Pointer`'s virtual polymorphic fields (e.g. `:character`) are NOT bolted onto a typed `Post` (a phantom `:character` would make `canonical_url` mis-route and raise). It also keeps assocs the query loaded on the enclosed object when the outer pointer has the same mixin unloaded (`Needle.Pointer` declares them all, see `config/bonfire_data.exs`), while still letting the pointer's loaded-nils overlay — which locality classification relies on, eg. a local object's `:peered` == nil.
    |> activity_under_object(Enums.maybe_merge_to_struct(enclosed_object, top_object))
  end

  def activity_under_object(%{activity: %{id: _} = activity} = top_object) do
    activity_under_object(activity, top_object)
  end

  def activity_under_object(%{activities: [%{id: _} = activity]} = top_object) do
    activity_under_object(activity, Map.drop(top_object, [:activities]))
  end

  def activity_under_object(%Activity{object: %{id: _} = object} = activity) do
    activity_under_object(Map.drop(activity, [:object]), object)
  end

  def activity_under_object(%{} = object_without_activity) do
    Map.put(object_without_activity, :activity, %{})
  end

  def activity_under_object({:ok, object}) do
    {:ok, activity_under_object(object)}
  end

  def activity_under_object(nil), do: nil

  def activity_under_object(%Activity{} = activity, %{} = object) do
    Map.put(object, :activity, activity)
  end

  @doc """
  Processes and structures activity data within a media.

  ## Examples

      iex> %{id: 1, activity: %{id: 2}} = activity_under_media(%{activity: %Bonfire.Data.Social.Activity{id: 2, media: %{id: 1}}})

  """
  # this is a hack to mimic the old structure of the data provided to
  # the activity component, which will we refactor soon(tm)
  def activity_under_media(%{activity: %{media: %{id: _} = media} = activity}) do
    activity_under_media(activity, media)
  end

  def activity_under_media(%{activity: %{media: [%{id: _} = media]} = activity}) do
    activity_under_media(activity, media)
  end

  def activity_under_media(%Activity{media: %{id: _} = media} = activity) do
    activity_under_media(activity, media)
  end

  def activity_under_media(%Activity{media: [%{id: _} = media]} = activity) do
    activity_under_media(activity, media)
  end

  def activity_under_media(%{activity: %{id: _} = activity} = media) do
    activity_under_media(activity, media)
  end

  def activity_under_media(%{activities: [%{id: _} = activity]} = top_object) do
    activity_under_media(activity, Map.drop(top_object, [:activities]))
  end

  def activity_under_media(%{} = object_without_activity) do
    Map.put(object_without_activity, :activity, %{})
  end

  def activity_under_media({:ok, %{} = media}) do
    {:ok, activity_under_media(media)}
  end

  def activity_under_media(%Activity{} = activity, %{} = media) do
    Map.put(media, :activity, Map.drop(activity, [:media]))
  end

  def activity_under_media(%Activity{} = activity, [%{} = media]) do
    Map.put(media, :activity, Map.drop(activity, [:media]))
  end

  def object_under_activity(%{object: %{id: _}} = activity, nil) do
    activity
  end

  def object_under_activity(activity, nil) do
    activity
    # |> Map.put(
    #   :object,
    #   Activities.object_from_activity(activity) # risk of n+1
    # )
  end

  def object_under_activity(%{} = activity, object) do
    activity
    |> Map.put(
      :object,
      object
    )
  end

  def object_under_activity(activity, _) do
    activity
  end

  @decorate time()
  @doc """
  Retrieves or constructs the object from an activity.

  ## Examples

      iex> object_from_activity(%{object: %{id: 1}})
      %{id: 1}
  """
  def object_from_activity(activity)

  # special case for edges (eg. Boost) coming to us via LivePush
  # FIXME: do this somewhere else and use Feed preload functions
  def object_from_activity(%{object: %{edge: %{object: %{id: _} = object}}}),
    do: repo().maybe_preload(object, [:post_content, :profile, :character])

  # no need to load Post object
  def object_from_activity(%{
        object: %{post_content: %{id: _} = _content} = object
      }),
      do: object

  # get other pointable objects (only as fallback for unknown object types, most objects should already be preloaded by `Bonfire.Social.Feeds.LiveHandler.preload/2`)
  def object_from_activity(%{object: %Needle.Pointer{id: _} = object}),
    do: load_object(object, skip_boundary_check: true)

  # any other preloaded object
  def object_from_activity(%{object: %{id: _} = object}), do: object

  def object_from_activity(%{activity: activity}),
    do: object_from_activity(activity)

  # last fallback, load any non-preloaded pointable object
  def object_from_activity(%{object_id: id}), do: load_object(id, skip_boundary_check: true)

  # def object_from_activity(%Needle.Pointer{id: _} = object), do: load_object(object, skip_boundary_check: true) # get other pointable objects (only as fallback, should normally already be preloaded)
  def object_from_activity(object_or_activity), do: object_or_activity

  @doc """
  Loads an object based on its ID or pointer.

  ## Examples

      > load_object("object_id")
  """
  def load_object(id_or_pointer, opts \\ []) do
    # TODO: avoid so many queries
    # |> repo().maybe_preload([:post_content])
    # |> repo().maybe_preload([created: [:creator_profile, :creator_character]])
    # |> repo().maybe_preload([:profile, :character])
    with {:ok, obj} <-
           Bonfire.Common.Needles.get(id_or_pointer, opts) do
      obj
    else
      # {:ok, obj} -> obj
      _ -> nil
    end
  end

  # Helper to inject subject and creator data into activities
  def prepare_subject_and_creator(%{edges: edges}, opts) when is_list(edges) do
    prepare_subject_and_creator(edges, opts)
  end

  def prepare_subject_and_creator(edges, opts) when is_list(edges) do
    # Batch-preload the direct creators of any `Bonfire.Files.Media` objects in
    # ONE query across the whole list, so the per-activity clause below finds
    # them already loaded (its guard then skips, avoiding an N+1).
    edges
    |> batch_preload_media_creators(opts)
    |> Enum.map(&prepare_subject_and_creator(&1, opts))
  end

  def prepare_subject_and_creator(
        %{activity: %Bonfire.Data.Social.Activity{} = activity} = e,
        opts
      ) do
    Map.put(e, :activity, prepare_subject_and_creator(activity, opts))
  end

  def prepare_subject_and_creator(%Bonfire.Data.Social.Activity{object: object} = activity, opts) do
    object =
      if is_struct(object, Bonfire.Files.Media) do
        # preload needed for locality classification 
        repo().maybe_preload(
          object,
          [creator: [profile: [:icon], character: [:peered]]],
          opts
        )
      else
        object
      end

    activity = %{activity | object: object}

    # Find subject for this activity
    subject_id = e(activity, :subject_id, :nil!)

    subject = find_subject(activity, subject_id, opts)
    # |> ensure_completeness!(:subject, opts)

    subject_id = subject_id || id(subject)
    creator_id = creator_id(activity, object)

    # Update the activity with subject
    activity = if subject, do: Map.put(activity, :subject, subject), else: activity

    # Find creator for this activity
    if not is_nil(creator_id) do
      creator =
        if creator_id == subject_id do
          subject
        else
          find_creator(activity, object, creator_id, opts)
          # |> ensure_completeness!(:creator, opts)
        end

      cond do
        # Update the creator in the creator
        creator && is_map(object) ->
          created =
            e(object, :created, %{})
            |> Map.put(:creator, creator)

          object = Map.put(object, :created, created)

          Map.put(activity, :object, object)

        creator ->
          created =
            e(activity, :created, %{})
            |> Map.put(:creator, creator)

          Map.put(activity, :created, created)

        true ->
          debug(creator, "no creator found")
          nil
      end
    end || activity
  end

  def prepare_subject_and_creator(object, _opts) do
    # TODO media feeds land %Bonfire.Files.Media{} rows here on EVERY item, add a proper Media clause instead of falling through. 
    warn(object, "unrecognised object format, skipping subject and creator preload")
    object
  end

  defp batch_preload_media_creators(edges, opts) do
    medias =
      edges
      |> Enum.map(&media_needing_creator/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq_by(& &1.id)

    case medias do
      [] ->
        edges

      medias ->
        # include the creator's `character.peered` (in this one batched query, no N+1) so
        # locality classification has it loaded — must match the per-activity clause below,
        # otherwise its guard skips and the feed render hits an unloaded-`:peered` raise
        by_id =
          repo().maybe_preload(medias, [creator: [profile: [:icon], character: [:peered]]], opts)
          |> Map.new(fn m -> {m.id, m} end)

        Enum.map(edges, &put_preloaded_media(&1, by_id))
    end
  end

  defp media_needing_creator(edge) do
    media = e(edge, :activity, :object, nil) || e(edge, :object, nil)

    if is_struct(media, Bonfire.Files.Media) and
         not match?(%{creator: %{profile: %{id: _}}}, media),
       do: media
  end

  defp put_preloaded_media(edge, by_id) do
    media = e(edge, :activity, :object, nil) || e(edge, :object, nil)

    with true <- is_struct(media, Bonfire.Files.Media),
         %{} = loaded <- Map.get(by_id, media.id) do
      cond do
        match?(%{activity: %Bonfire.Data.Social.Activity{}}, edge) ->
          %{edge | activity: %{edge.activity | object: loaded}}

        match?(%Bonfire.Data.Social.Activity{}, edge) ->
          %{edge | object: loaded}

        true ->
          edge
      end
    else
      _ -> edge
    end
  end

  # TODO: unused, its only callers are commented-out `|> ensure_completeness!(...)` lines (a testing aid to flag activities whose subject or creator profile and character weren't preloaded)
  # NOTE: only for testing purposes, should be able to remove once preloads are all working
  # defp ensure_completeness!(data, type, opts) do
  #   if opts[:preload] != [] do
  #     if not is_map(data) do
  #       err(data, "#{type}'s data is invalid")
  #       data
  #     else
  #       # If subject has minimal data, check if profile and character are missing
  #       if !e(data, :profile, nil) || !e(data, :character, nil) do
  #         # We could preload here to ensure at least the character and profile are loaded, but that would cause n+1 queries, so we raise instead, to reveal the issue in dev/test so that the data can be preloaded in activity_preloads instead
  #         # repo().maybe_preload(subject_data, [:character, profile: :icon])
  #         err(data, "#{type}'s profile or character are not loaded")
  #         data
  #       else
  #         # Subject already has complete data
  #         data
  #       end
  #     end
  #   else
  #     data
  #   end
  # end

  def find_subject(opts) do
    find_subject(e(opts, :activity, nil), opts)
  end

  def find_subject(activity, opts) do
    find_subject(activity, e(activity, :subject_id, :nil!), opts)
  end

  def find_subject(activity, subject_id, opts) do
    subject =
      e(activity, :subject, nil)

    subject_id =
      (subject_id || id(subject))
      |> debug("subject_id")

    # Prefer a locality-marked `current_user`/`subject_user` (which carries `:peered`) when it
    # matches this subject, so a later `is_local?` classifies without a raising on-demand preload —
    # the query/postload-loaded `subject` often has `:character` but not `character.peered`.
    # Falls back to the loaded `subject` for any other subject.
    user_if_loaded(:subject, subject_id, opts) || subject
  end

  def find_creator(opts) do
    find_creator(e(opts, :activity, nil), opts)
  end

  def find_creator(activity, opts) do
    find_creator(activity, e(opts, :object, nil) || e(activity, :object, nil), opts)
  end

  def find_creator(activity, object, opts) do
    find_creator(activity, object, creator_id(activity, object), opts)
  end

  def find_creator(activity, object, creator_id, opts) do
    creator = creator(activity, object)

    creator_id = creator_id || id(creator)

    # |> debug("creator_id")

    # || creator_id
    creator || user_if_loaded(:creator, creator_id, opts)
  end

  def creator(activity, object),
    do:
      (e(object, :created, :creator, nil) || e(activity, :created, :creator, nil) ||
         e(object, :creator, nil))
      |> debug("maybe creator")

  def creator_id(activity, object),
    do:
      (e(object, :created, :creator_id, nil) ||
         e(activity, :created, :creator_id, nil) || e(object, :creator_id, nil))
      |> debug("creator_id")

  defp user_if_loaded(type, creator_or_subject_id, opts) do
    current_user =
      current_user(opts)

    debug(id(current_user), "current_user id")

    subject_user =
      e(opts, :subject_user, nil)

    debug(id(subject_user), "subject_user id")

    user_if_loaded(type, creator_or_subject_id, subject_user, current_user, opts)
  end

  defp user_if_loaded(type, creator_or_subject_id, subject_user, current_user, opts) do
    creator_or_subject_id = id(creator_or_subject_id)

    # Determine which user data to use based on matching IDs
    cond do
      current_user && creator_or_subject_id == id(current_user) ->
        current_user

      subject_user && creator_or_subject_id == id(subject_user) ->
        subject_user

      true ->
        # `skip_err: true` annotates a call site that deliberately reads with NO `current_user`/`subject_user` (e.g. rendering only public content), where the query already preloads `subject: [character: [:peered]]` (see `maybe_preload_subject/3`'s empty-skip-list clause) so locality still classifies without an on-demand preload. The strict default stays for every other caller.
        if opts[:skip_err] != true,
          do: ensure_user_loaded!(type, creator_or_subject_id, opts[:preload] || [])

        nil
    end
  end

  defp ensure_user_loaded!(_type, _creator_or_subject_id, []), do: :ok

  defp ensure_user_loaded!(:creator = type, creator_or_subject_id, preload) do
    if :with_creator in preload and :with_subject not in preload,
      do:
        err(
          creator_or_subject_id,
          "No current_user or subject_user found matching this #{type} ID"
        )
  end

  defp ensure_user_loaded!(:subject = type, creator_or_subject_id, preload) do
    if :with_subject in preload and :with_creator not in preload,
      do:
        err(
          creator_or_subject_id,
          "No current_user or subject_user found matching this #{type} ID"
        )
  end

  @doc """
  Returns the name of a verb based on its slug or identifier.

  ## Examples

      iex> verb_name(:create)
      "Create"
  """
  # TODO: put in Verbs module
  def verb_name(slug) when is_atom(slug),
    do: Bonfire.Boundaries.Verbs.get(slug)[:verb]

  def verb_name(%{verb: %{verb: verb}}), do: verb
  def verb_name(%{verb_id: id}), do: Bonfire.Boundaries.Verbs.get(id)[:verb]
  def verb_name(%{verb: verb}) when is_binary(verb), do: verb

  @doc """
  The ids of the verbs in these families of `config :bonfire, :verb_families`, the same families `Bonfire.UI.Social.ActivityLive` renders by. For example `[:create, :reply]` is the verbs whose subject wrote the object. A name in a family that isn't a stored verb (an experience such as `:write`) is skipped.
  """
  def families_verb_ids(families) do
    families
    |> List.wrap()
    |> Enum.flat_map(&List.wrap(Config.get([:verb_families, &1], [], :bonfire)))
    |> Verbs.ids()
  end

  @doc """
  The verb of an activity as its slug, whether or not the verb is preloaded.

  The slug is what the verb registry and every per-verb setting are keyed by, while a preloaded verb carries its display name ("Create") and an unloaded one only an id, so reading either directly gives two different answers for the same activity.

  ## Examples

      iex> verb_slug(%{verb: %{verb: "Create"}})
      :create
  """
  def verb_slug(%{verb: %{verb: name}}) when is_binary(name),
    do: Bonfire.Boundaries.Verbs.get_slug(name)

  def verb_slug(%{verb_id: id}) when is_binary(id), do: Bonfire.Boundaries.Verbs.get_slug(id)
  def verb_slug(%{verb: name}) when is_binary(name), do: Bonfire.Boundaries.Verbs.get_slug(name)
  def verb_slug(slug) when is_atom(slug) and not is_nil(slug), do: slug
  def verb_slug(_), do: nil

  @doc """
  What kind of thing an activity was for the person being told about it: `:reply`, `:respond`, `:write`, `:mention`, `:message`, `:follow_request`, `:join_request`, `:quote_request`, or whatever verb it was stored as.

  Not called a verb, because half of these are not one: no verb is declared for writing a post, for answering something that is not a post, or for asking to quote, since those are shapes an activity takes rather than permissions anyone grants. `experience_display_names/0` is what names the ones the verb registry cannot.

  Two things the stored verb cannot say on its own, which is why this takes a recipient. A `:create` is the same row whether it reached somebody because they wrote what it replies to, because it names them, or because it went to a circle they are in, and those are three different notifications. And a `:request` is stored once for asking anything, with what was asked for on the edge.

  One place answers it, because everything downstream has to agree: the notifications feed, what a push says, which preference decides whether to send it, and which Mastodon type a client is given. Callers that only have the activity (a feed row rendering for whoever is reading) pass that reader as the recipient.

  This is the in-memory half of what a notification category is. The query half is `Bonfire.Social.Notifications.query_filters_for/2`, which chips, the centre's switches and both APIs select by. The two cannot share code, since one judges a loaded activity and the other writes SQL, so `Bonfire.Social.NotificationCategoriesEquivalenceTest` holds them together: a change here that moves a kind of activity from one category to another needs the matching change to that category's `filters:` in config, and that test says so.

  A quote somebody made of your post is not here yet: an accepted quote is a `:request` edge with an `accepted_at`, not an activity of its own, so it arrives as `:quote_request` until that gets a row to point at.

  ## Examples

  A verb that says what it is needs no recipient:

      iex> experienced_as(%{verb: %{verb: "Like"}})
      :like

  Asking is one verb for every kind of ask, and a quote ask is the one whose edge a feed loads:

      iex> experienced_as(%{verb: %{verb: "Request"}, edge: %{table_id: Bonfire.Social.Quotes.quote_verb_id()}})
      :quote_request

  An ask to join a group is the one whose edge carries the join verb:

      iex> experienced_as(%{verb: %{verb: "Request"}, edge: %{table_id: Bonfire.Boundaries.Verbs.get_id!(:join)}})
      :join_request

  Anything else asked for is taken to be an ask to follow, which is the only other kind there is:

      iex> experienced_as(%{verb: %{verb: "Request"}})
      :follow_request

  A create that names the reader is a mention of them, and the same row is nothing in particular to anybody else:

      iex> experienced_as(%{verb: %{verb: "Create"}, tags: [%{id: "01ARZ3NDEKTSV4RRFFQ69G5FAV"}]}, "01ARZ3NDEKTSV4RRFFQ69G5FAV")
      :mention

      iex> experienced_as(%{verb: %{verb: "Create"}, tags: [%{id: "01ARZ3NDEKTSV4RRFFQ69G5FAV"}]}, "01BX5ZZKBKACTAV9WEVGEMMVRZ")
      :create

  A follow or a join is the same kind to everyone, including the one who made it (their request, granted); the wording tells them apart (`Bonfire.Social.Notifications.phrase_for/4`):

      iex> experienced_as(%{verb: %{verb: "Follow"}, subject_id: "01ARZ3NDEKTSV4RRFFQ69G5FAV"}, "01ARZ3NDEKTSV4RRFFQ69G5FAV")
      :follow

      iex> experienced_as(%{verb: %{verb: "Join"}, subject_id: "01ARZ3NDEKTSV4RRFFQ69G5FAV"}, "01BX5ZZKBKACTAV9WEVGEMMVRZ")
      :join

  An emoji on something is a reaction, whatever verb carried it:

      iex> experienced_as(%{verb: %{verb: "Like"}, emoji: %{media_type: "emoji"}})
      :react
  """
  def experienced_as(activity, recipient \\ nil, opts \\ []) do
    if reaction?(activity) do
      :react
    else
      case verb_slug(activity) do
        :request ->
          requested_as(activity, recipient)

        # a reply that names you is a mention, which is how Mastodon notifies anyone and so how every reply from there arrives; a reply of its own is one that names nobody
        :reply ->
          if mentions_recipient?(activity, recipient),
            do: :mention,
            else: replied_as(activity, recipient, opts)

        # a row does not always keep the verb it was stored with: a search hit arrives carrying what it answers and what it holds, and no verb at all. What it carries is what it was, which is the same question a create asks
        verb when verb in [:create, nil] ->
          created_as(activity, recipient, opts)

        # a follow or join the reader made themself (their request, granted) is the same kind as anyone's: the wording tells them apart by their role (`Notifications.phrase_for/4`)
        verb ->
          edge_experience(activity) || verb
      end
    end
  end

  # an edge type can name what its activity was for, beyond what its verb says (answers to an event are all a `:join`): extensions declare that as `edge_experiences`, from the experience to the edge's table id, or to `{table_id, verb}` where one edge type is used for several (a keyword list, so that what each extension declares is merged). Only where the activity's edge is loaded, which is nil elsewhere
  defp edge_experience(activity) do
    case e(activity, :edge, :table_id, nil) do
      nil ->
        nil

      table_id ->
        verb = verb_slug(activity)

        Enum.find_value(Config.get([__MODULE__, :edge_experiences], []), fn {experience, declared} ->
          if declared in [table_id, {table_id, verb}], do: experience
        end)
    end
  end

  # an emoji carries its own meaning, so what the activity was stored as says less than the emoji does. No verb declares this: reacting is a like or a boost with an emoji attached
  defp reaction?(activity) do
    case e(activity, :emoji, nil) do
      %{media_type: "emoji"} -> true
      %{summary: summary} -> not is_nil(summary)
      _ -> false
    end
  end

  # a reply carries what it answers, by id where the parent is not loaded
  defp replies_to_something?(activity) do
    not is_nil(
      e(activity, :replied, :reply_to_id, nil) || e(activity, :replied, :reply_to, :id, nil)
    )
  end

  # answering a post and answering anything else are one thing to be told about and two things to render, so they are two kinds here and one category there
  defp replied_as(activity) do
    case e(activity, :replied, :reply_to, nil) do
      %{post_content: %{id: _}} -> :reply
      %{id: _} -> :respond
      _ -> :reply
    end
  end

  # a reply with nothing the reader wrote above it reached them because they follow that discussion, not because they were answered: the line the Replies chip's `reply_to_creators` draws in SQL. Known only where the caller says (`wrote_above:`, which the fan-out takes from who wrote the post a subscriber follows); otherwise a reply stays what `replied_as/1` says
  defp replied_as(activity, recipient, opts) do
    if opts[:wrote_above] == false and not reply_to_recipient?(activity, recipient),
      do: :thread_reply,
      else: replied_as(activity)
  end

  # what was asked for lives on the edge, since asking is one verb for every kind of ask. The kinds somebody is told about separately get a key, and a category carries that same key; any other ask stays `:request`, is named after its edge when displayed, and belongs to whatever category catches what nothing else names
  # whether the reader is who asked, and so is being answered. The asking post's author comes with the ask's edge wherever asks are loaded (`:with_request_edge`), so nothing more is loaded for it. Where it isn't, the reader not being the author of what is quoted (the one asked) says the same if the object's `created` is loaded, and otherwise it reads as asked
  defp answer_to_recipient?(_activity, nil), do: false

  defp answer_to_recipient?(activity, recipient) do
    case e(activity, :edge, :subject, :created, :creator_id, nil) do
      nil ->
        creator_id = e(activity, :object, :created, :creator_id, nil)
        not is_nil(creator_id) and creator_id != uid(recipient)

      asker_id ->
        asker_id == uid(recipient)
    end
  end

  defp requested_as(activity, recipient) do
    quote_table_id = Bonfire.Social.Quotes.quote_verb_id()
    join_verb_id = Bonfire.Boundaries.Verbs.get_id(:join)
    # follow_table_id = Bonfire.Common.Types.table_id(Bonfire.Data.Social.Follow)

    case e(activity, :edge, :table_id, nil) do
      # the ask reaches only the author of what is quoted until it is approved, after which it reaches the one who asked too: read by anyone else, it is the answer to their ask
      ^quote_table_id ->
        if answer_to_recipient?(activity, recipient), do: :quote, else: :quote_request

      # an ask to join a group, whose edge carries the `:join` verb. Read from the edge rather than the object being a group, since a group can also be asked to be followed. Only where the edge is loaded (`:with_request_edge`, in the notifications views that show asks)
      table_id when not is_nil(table_id) and table_id == join_verb_id ->
        :join_request

      # matching the follow table is parked rather than used: a feed that does not load every ask's edge (anything but those notifications views) has a follow ask arrive carrying none, so this would not match there
      # ^follow_table_id -> :follow_request

      _ ->
        # so anything that is neither a quote ask nor a join ask is taken to be an ask to follow, the only other kind there is
        :follow_request
        # :request
    end
  end

  # the edge holds either the verb asked for (asking to quote) or the table of the thing granting it would make (asking to follow), so both are read back to a verb
  defp asked_for(id) when is_binary(id), do: Verbs.get_slug(id) || table_verb(id)
  defp asked_for(_), do: nil

  # an edge table is named after the verb it records, a `Follow` row being what asking to follow would make, so the name *is* the mapping; a table whose name is not a verb falls through
  defp table_verb(table_id) do
    with {:ok, schema} <- Needle.Tables.schema(table_id),
         verb when is_atom(verb) <-
           Module.split(schema) |> List.last() |> String.downcase() |> maybe_to_atom!(),
         %{} <- Verbs.get(verb) do
      verb
    else
      _ -> nil
    end
  end

  # the same row is a mention of one person and nothing in particular to another, so it is read per recipient. A direct message is told apart by what it is rather than by the feed it arrived in, so a DM quoted into a public thread does not read as one.
  # The reply check is here for a `:create` that carries a `reply_to` without having been stored as a reply, which is what a remote activity can arrive as; anything published here is already `:reply` by then (`Bonfire.Social.Acts.Threaded`)
  defp created_as(activity, recipient, opts) do
    cond do
      message?(activity) -> :message
      # naming you comes first, as on the `:reply` path above
      mentions_recipient?(activity, recipient) -> :mention
      reply_to_recipient?(activity, recipient) -> :reply
      # answering something stays an answer for whoever reads it, and is what a row has to say and show: the reader-relative part is the clause above, which is about being answered rather than about the answer
      replies_to_something?(activity) -> replied_as(activity, recipient, opts)
      # writing something to read is not the same kind of thing as creating an object, which is what a create is when it carries no post
      wrote_post?(activity) -> :write
      true -> :create
    end
  end

  # Carrying written content is what makes a create a `:write`, whatever kind of thing holds it: a post, an article, or whatever an extension adds. Recognised by the content rather than by the type where it is loaded, and by type where it is not, which is what the list is for
  defp wrote_post?(activity) do
    case e(activity, :object, nil) do
      %{post_content: %{id: _}} ->
        true

      object ->
        Types.object_type(object) in written_object_types()
    end
  end

  # Added to rather than replaced: config merges a list by replacing it, so an extension naming its own kind (an article) would otherwise drop the built-in ones. A post is written whatever else an instance installs
  defp written_object_types do
    [Bonfire.Data.Social.Post, Bonfire.Data.Social.PostContent] ++
      List.wrap(
        Config.get(
          [__MODULE__, :written_object_types],
          [],
          name: l("Other written things"),
          description:
            l(
              "Kinds of object that count as something written rather than something created, besides posts."
            )
        )
      )
  end

  defp message?(activity) do
    case e(activity, :object, nil) || e(activity, :object_id, nil) do
      %Bonfire.Data.Social.Message{} -> true
      object -> Types.object_type(object) == Bonfire.Data.Social.Message
    end
  end

  defp reply_to_recipient?(activity, recipient) do
    with recipient_id when is_binary(recipient_id) <- uid(recipient),
         reply_to when not is_nil(reply_to) <- e(activity, :replied, :reply_to, nil) do
      uid(e(reply_to, :created, :creator, nil) || e(reply_to, :created, :creator_id, nil)) ==
        recipient_id
    else
      _ -> false
    end
  end

  defp mentions_recipient?(activity, recipient) do
    with recipient_id when is_binary(recipient_id) <- uid(recipient) do
      e(activity, :tags, [])
      |> List.wrap()
      |> Enum.any?(&(uid(&1) == recipient_id))
    else
      _ -> false
    end
  end

  @doc """
  The name to display for what `experienced_as/2` decided this is, before it is conjugated by `verb_display/1`.

  Keyed on the atom rather than on a display string, so the wording is looked up from what the activity *is* instead of being pattern-matched back out of what some other locale already called it. Most kinds take the name the verb registry declares; the rest are named by `experience_display_names/0`.

  Two refinements stay in code, because they turn on the shape of the object rather than on wording: a `:reply` to something that is not a post reads as answering rather than replying, and a create that carries an economic action takes that action's own label.

  ## Examples

  A registry verb carries its own name:

      iex> experience_display_name(:like)
      "Like"

  Kinds no verb declares are named in config, which is also where a translator sees them:

      iex> experience_display_name(:respond)
      "Respond"

      iex> experience_display_name(:write)
      "Write"

      iex> experience_display_name(:quote_request)
      "Request to quote"

  An ask of a kind nothing names is named after what was asked for:

      iex> experience_display_name(:request, %{edge: %{table_id: Bonfire.Common.Types.table_id(Bonfire.Data.Social.Boost)}})
      "Request to boost"

  An economic event is named by the action it records:

      iex> experience_display_name(:create, %{object: %{action: %{label: "consume"}}})
      "consume"
  """
  def experience_display_name(experience, activity \\ nil)

  # the one case that is wording rather than a kind: an economic event is named by the action it records, which is data with no bounded set to be an atom of
  def experience_display_name(:create, activity) do
    case e(activity, :object, nil) do
      %{action: %{label: label}} when is_binary(label) -> label
      %{action: %{id: id}} when is_binary(id) -> id
      %{action_id: label} when is_binary(label) -> label
      %{action: label} when is_binary(label) -> label
      _ -> named_experience(:create)
    end
  end

  # a notification row says "mentioned you" instead of the word, so this word is the one a feed row shows, where "alice wrote" is right and "alice mentioned" is not
  def experience_display_name(:mention, activity) do
    experience_display_name(if(wrote_post?(activity), do: :write, else: :create), activity)
  end

  # an ask that is not one of the kinds with a key of its own names itself after what its edge points at, rather than reading as a bare "Request". Downcased to match the "Request to follow" that `Bonfire.Social.Localise` extracts, since `verb_display/1` is what localises this downstream
  def experience_display_name(:request, activity) do
    case asked_for(e(activity, :edge, :table_id, nil)) do
      nil -> named_experience(:request)
      verb -> "Request to #{String.downcase(verb_name(verb) || to_string(verb))}"
    end
  end

  def experience_display_name(experience, _activity)
      when is_atom(experience) and not is_nil(experience),
      do: named_experience(experience)

  def experience_display_name(_experience, _activity), do: nil

  @doc """
  The word a row prints for what an activity was: "wrote", "boosted", "requested to follow".

  Names the experience and conjugates the name into the reader's language, which is two steps a template should not have to know about. Call it where the word is printed rather than passing a word down the tree: a component that knows more can then say something else entirely, as a notification row does when it replaces the word with "mentioned you", and a locale cannot leave half the tree in English.

  ## Examples

      iex> experience_display(:boost)
      "boosted"

      iex> experience_display(:write)
      "wrote"
  """
  def experience_display(experience, activity \\ nil) do
    case experience_display_name(experience, activity) do
      name when is_binary(name) -> verb_display(name)
      # nothing names it, which is what a row rendered without an experience looks like
      _ -> nil
    end
  end

  defp named_experience(experience) do
    experience_display_names()
    |> Map.get(experience) || verb_name(experience) || to_string(experience)
  end

  @doc """
  What to call each kind `experienced_as/2` can return, where the name the verb registry declares is not what a reader should see.

  Declared in `Bonfire.Social.RuntimeConfig`, which is also where the reason for it being config rather than a map here is written. Holds only the differences: kinds no verb covers, and kinds whose verb names the mechanism rather than the experience. Everything absent falls through to the verb's own declared name, so this never becomes a second copy of the registry.
  """
  def experience_display_names(), do: Config.get([__MODULE__, :experience_display_names], %{})

  # @decorate time()
  @doc """
  Optionally modifies the verb based on activity context.

  ## Examples

      iex> verb_maybe_modify("Create", %{object: %{post_content: %{id: 1}}})
      "Write"
  """
  def verb_maybe_modify(verb, activity \\ nil)

  # FIXME: temporary as we may later request other things
  def verb_maybe_modify("Request", activity) do
    # `Follow` unqualified is no module at all here, so this comparison was against nil and every follow ask read as a bare "Request"
    follow_table_id = Bonfire.Common.Types.table_id(Bonfire.Data.Social.Follow)
    quote_table_id = Bonfire.Social.Quotes.quote_verb_id()

    case e(activity, :edge, :table_id, nil) do
      ^follow_table_id -> "Request to Follow"
      ^quote_table_id -> "Request to Quote"
      _ -> "Request"
    end
  end

  def verb_maybe_modify("Create", %{
        replied: %{reply_to: %{post_content: %{id: _}} = _reply_to}
      }),
      do: "Reply"

  def verb_maybe_modify("Create", %{replied: %{reply_to: %{id: _} = _reply_to}}),
    do: "Respond"

  def verb_maybe_modify("Create", %{replied: %{reply_to_id: reply_to_id}})
      when is_binary(reply_to_id),
      do: "Respond"

  # def verb_maybe_modify("Created", %{reply_to: %{id: _} = reply_to, object: %Bonfire.Data.Social.Post{}}), do: reply_to_display(reply_to)
  # def verb_maybe_modify("Created", %{reply_to: %{id: _} = reply_to}), do: reply_to_display(reply_to)
  def verb_maybe_modify("Create", %{object: %{post_content: %{id: _}}}),
    do: "Write"

  def verb_maybe_modify("Create", %{object: %Bonfire.Data.Social.PostContent{}}),
    do: "Write"

  def verb_maybe_modify("Create", %{object: %Bonfire.Data.Social.Post{} = _post}),
    do: "Write"

  def verb_maybe_modify("Create", %{object: %Bonfire.Data.Social.Message{}}),
    do: "Send"

  def verb_maybe_modify("Create", %{
        object: %{action: %{label: label}} = _economic_event
      }),
      do: label

  def verb_maybe_modify("Create", %{
        object: %{action: %{id: id}} = _economic_event
      }),
      do: id

  def verb_maybe_modify("Create", %{
        object: %{action_id: label} = _economic_event
      })
      when is_binary(label),
      do: label

  def verb_maybe_modify("Create", %{object: %{action: label} = _economic_event})
      when is_binary(label),
      do: label

  # def verb_maybe_modify(%{verb: verb}, activity) when is_binary(verb), do: verb |> verb_maybe_modify(activity)
  def verb_maybe_modify(%{verb: verb}, activity),
    do: verb_maybe_modify(verb, activity)

  def verb_maybe_modify(verb, activity) when is_atom(verb),
    do: maybe_to_string(verb) |> verb_maybe_modify(activity)

  def verb_maybe_modify(verb, activity) when is_binary(verb) do
    if is_uid?(verb) do
      verb_maybe_modify(Bonfire.Boundaries.Verbs.get!(verb)[:verb], activity)
    else
      verb
    end
  end

  @doc """
  Describes an activity for somewhere it appears out of context, away from the feed row that would otherwise explain it.

  Used by both things that tell someone about an activity when they are not looking at it: the in-app flash (`Bonfire.Social.LivePush`) and a notification's content (`Bonfire.Notify.Content`). It lives here because every choice in it is about this data model, which is also why both of those asking for it beats each keeping its own copy to drift.

  Returns `%{title:, body:, url:, icon:}`: who did what, what it said, where tapping it lands, and a picture of whoever did it (their avatar, or the instance's icon when they have none).

  Two things it deliberately leaves to the caller. It does not shorten the body, since how much room there is differs (a push payload has a size limit, a flash does not). And it does not decide whether the body may be shown at all: a direct message says who wrote rather than what they wrote, which belongs with the per-verb delivery data.
  """
  def describe(activity) do
    activity
    |> describe_parts()
    |> localise_describe()
  end

  @doc """
  The same description before any of it is put into words: `%{subject_name:, verb:, body:, url:, icon:}`.

  Everything here comes from the data and none of it from a language, so it can be sent somewhere else to be worded there. Which is what the live path does: it holds the activity, so it resolves the verb (`verb_maybe_modify/2` needs the activity to know that a "Create" is really a reply), and broadcasts these fields, while each person's own process turns the verb into words in their own language. Rendering it once in the publisher's language would tell everybody what the publisher reads.
  """
  def describe_parts(activity) do
    subject = e(activity, :subject, nil)
    object = e(activity, :object, nil)

    # a notification of a follow only ever reaches the one followed, so it is about the follower, as its row shows (`show_subject_instead_of_object?/1`): what it says and where it leads
    about_subject? = show_subject_instead_of_object?(experienced_as(activity))

    %{
      subject_name: e(subject, :profile, :name, nil) || e(subject, :character, :username, ""),
      verb: described_verb(activity),
      body: if(about_subject?, do: described_bio(subject), else: described_body(object)),
      # url:
      #   if(about_subject?,
      #     do: described_url(subject, nil),
      #     else: described_url(object, e(activity, :replied, nil))
      #   ),
      url:
        cond do
          # an ask (to follow, join or quote) opens where it can be accepted or declined, rather than at who asked, the group or the post
          verb_slug(activity) == :request -> "/notifications/requests"
          about_subject? -> described_url(subject, nil)
          true -> described_url(object, e(activity, :replied, nil))
        end,
      icon: described_icon(subject)
    }
  end

  @doc """
  Puts `describe_parts/1` into words, in the language of whoever is running this.

  Only the verb needs a language, so only it is replaced: everything else the parts carry passes through, which is also what keeps a new field from having to be listed here as well.
  """
  def localise_describe(%{} = parts) do
    parts
    |> Map.drop([:subject_name, :verb])
    |> Map.put(
      :title,
      String.trim("#{e(parts, :subject_name, "")} #{verb_display(e(parts, :verb, nil))}")
    )
  end

  # read in context, the way a feed row reads it: `verb_maybe_modify/2` is what turns a bare "Create" into "Reply", "Write" or "Send", and a "Request" into what was requested. Without it a notification would say somebody "created", which describes nothing. Not put into words here, since that happens wherever it is read
  defp described_verb(activity) do
    (e(activity, :verb, :verb, nil) || e(activity, :verb, nil) || e(activity, :verb_id, nil))
    |> verb_maybe_modify(activity)
  end

  defp described_body(object) do
    (e(object, :post_content, :name, nil) ||
       e(object, :named, :name, nil) ||
       e(object, :name, nil) ||
       e(object, :post_content, :summary, nil) ||
       Bonfire.Common.Text.maybe_markdown_to_html(e(object, :post_content, :html_body, nil)) ||
       e(object, :profile, :name, nil) ||
       e(object, :character, :username, nil))
    |> Bonfire.Common.Text.text_only()
  end

  @doc """
  Whether an activity of this kind, shown to the person it is about, shows whoever acted rather than its object: being followed, or asked to be followed, the object is the reader themselves, so what tells them something is who did it.

  The one place this is decided, for the feed's card of a character (`Bonfire.UI.Me.Preview.CharacterLive`) and for how a notification of it is described out of context (`describe_parts/1`).

      iex> show_subject_instead_of_object?(:follow)
      true

      iex> show_subject_instead_of_object?(:like)
      false
  """
  def show_subject_instead_of_object?(experience), do: experience in [:follow, :follow_request]

  defp described_bio(subject) do
    e(subject, :profile, :summary, nil)
    |> Bonfire.Common.Text.maybe_markdown_to_html()
    |> Bonfire.Common.Text.text_only()
  end

  # where tapping it should land. A link preview's own URL is the useful destination rather than the post wrapping it, when the instance prefers that
  # a reply opens at its place in the thread, as feeds link it, so a tapped notification shows the thread from its start
  defp described_url(object, replied) do
    external =
      if Config.get([Bonfire.Social.LivePush, :broadcast_media_canonical_link], false) do
        e(object, :path, nil)
      end

    if is_binary(external) and String.starts_with?(external, "http"),
      do: external,
      else: e(object, :quote, :path, nil) || Bonfire.Social.Threads.permalink(object, replied)
  end

  defp described_icon(subject) do
    avatar = Bonfire.Common.Media.avatar_url(subject)

    if is_binary(avatar) and avatar != Bonfire.Common.Media.avatar_fallback(),
      do: avatar,
      else: Config.get([:ui, :theme, :instance_icon], "/images/bonfire-icon.png")
  end

  # |> String.downcase()

  # @decorate time()
  @doc """
  Returns a localized and formatted display name for a verb.

  ## Examples

      iex> verb_display("create")
  """
  def verb_display(verb) do
    case verb_past_tense(verb) do
      past when is_binary(past) -> localise_dynamic(past, __MODULE__, "verb: past tense")
      _ -> nil
    end
  end

  @doc """
  The English past-tense form of a verb or phrase, which is the msgid `verb_display/1` looks up.

  `Bonfire.Social.Localise` builds what it hands to gettext extraction with this same function, so extraction and lookup cannot drift: conjugation, the `Verbs` workaround and the downcasing all happen in one place rather than being restated on each side and matching by luck.

  Downcased because these read mid-sentence ("alice boosted this") and the names they come from are capitalised. Downcasing the *translation* instead would flatten locales that capitalise.
  """
  def verb_past_tense(verb) when verb in [nil, ""], do: nil

  def verb_past_tense(verb) do
    case String.split(maybe_to_string(verb)) do
      [verb, "to", other_verb] ->
        # looked up as one whole phrase, not composed from parts. Interpolating the second verb
        # would hand the translator a placeholder they cannot inflect, where the first verb
        # governs its form — FR wants "a demandé à suivre" (à + lowercase infinitive), and
        # case-marking languages need more still
        Enum.join([verb_congugate(verb) |> sanitise_verb_name(), "to", other_verb], " ")

      _ ->
        verb_congugate(verb) |> sanitise_verb_name()
    end
    |> String.downcase()
  end

  def verb_congugate(verb) do
    :"Elixir.Verbs".conjugate(verb,
      tense: "past",
      person: "third",
      plurality: "plural"
    )
  end

  @doc """
  Retrieves or constructs an ID for a verb based on its name or identifier.

  ## Examples

      iex> verb_id(:create)
  """
  def verb_id(verb) when is_binary(verb),
    do: uid(verb) || Verbs.get_id(maybe_to_atom(verb))

  def verb_id(verb) when is_atom(verb),
    do: Verbs.get_id(verb) || Verbs.get_id!(:create)

  @doc """
  Outputs the names of all object verbs for localization, for the purpose of adding to the localisation strings, as long as the output is piped through to localise_strings/1 at compile time.
  """
  def all_verb_names() do
    case Bonfire.Common.Config.get(:verbs, nil, :bonfire) do
      verbs when is_map(verbs) or (is_list(verbs) and verbs != []) ->
        verb_names(verbs)

      other ->
        # nothing has loaded the config yet, which is the case while the extensions compile, and compiling is exactly when `Bonfire.Social.Localise` needs this to register what a feed row will ask gettext for
        debug(other, ":verbs not in config (as at compile time), reading the declaration itself")
        verb_names(Bonfire.Boundaries.RuntimeConfig.declared_verbs())
    end
  end

  defp verb_names(verbs), do: Enum.flat_map(verbs, fn {_key, data} -> List.wrap(data[:verb]) end)

  @doc """
  Returns every past-tense string `verb_display/1` can render: the conjugated verb on its own ("Boosted"), and the "requested to …" phrase built when a verb governs another ("Requested to follow").

  `Bonfire.Social.Localise` hands these to gettext extraction under the `"verb: past tense"` context. They have to be enumerated because there is no literal `l("Boosted")` call anywhere for `mix gettext.extract` to walk, the strings are assembled at runtime.

  The phrases are listed whole rather than interpolated (`"%{verb} to %{other}"`) on purpose: the second verb's required form is governed by the first, so a placeholder would give the translator something they cannot inflect. French wants "a demandé à suivre" — `à` plus a lowercase infinitive — and case-marking languages need more still. Interpolate data; enumerate phrases.

  Base forms ("Boost") are not included: `bonfire_boundaries` declares those, and emitting them here would duplicate them into a second gettext domain. Nor are the "Boosted by" forms, which are literal `l/4` calls in the UI components that render them.

  The names `experience_display_names/0` gives the kinds no verb declares are included too, or "wrote" and "sent" would read as English in every locale, in exactly the silent way this module's docs warn about. Built with `verb_past_tense/1`, the same function a render goes through, so what is extracted is what will be asked for.
  """
  def all_verb_names_conjugated() do
    verb_phrases =
      Enum.flat_map(all_verb_names(), fn verb ->
        # the governing verb is always "request" (as in "request to follow"), so only the governed verb varies
        [verb, "Request to #{verb}"]
      end)

    (verb_phrases ++ Map.values(experience_display_names()))
    |> Enum.map(&verb_past_tense/1)
    |> Enum.uniq()
  end

  @doc """
  Returns the un-conjugated "request to …" phrases — "Request to follow", "Request to create".

  Kept separate from `all_verb_names_conjugated/0` because these are the base form, not past tense, so they take no context (like the capability names `bonfire_boundaries` declares) rather than `"verb: past tense"`. Emitting both lists under one context would mislabel half of them, and `localise_strings/3` applies a single context per list.

  Listed whole rather than interpolated for the same reason as the past-tense phrases: the governed verb's form depends on the verb governing it, so a placeholder gives the translator nothing they can inflect.
  """
  def all_verb_names_request_phrases() do
    # the governed verb is downcased: `all_verb_names/0` returns them capitalised ("Follow"), but mid-phrase English usually wants "Request to follow" 
    Enum.map(all_verb_names(), &"Request to #{String.downcase(&1)}")
  end

  # workaround `Verbs` bug
  defp sanitise_verb_name("Editted"), do: "Edited"
  defp sanitise_verb_name(verb), do: verb

  def popularity_weights do
    Bonfire.Common.Config.get([:bonfire_social, :popularity_weights],
      likes: 1,
      boosts: 2,
      replies: 3,
      shares: 4
    )
  end

  @doc """
  Counts the total number of activities.
  """
  def count_total(), do: repo().one(select(Activity, [u], count(u.id)))

  @doc """
  Orders query results based on a specified field and sort order.

  ## Examples

      > query_order(query, :reply_count, :asc)
      # returns the query ordered by number of replies in ascending order
  """
  def query_order(query, sort_by, sort_order, fallback_sort_field \\ :id, with_pins? \\ false)

  def query_order(query, :popularity_score, sort_order, _fallback_sort_field, _with_pins?) do
    # preload all three signals so arrange_opts sorter can read them, then pre-sort by combined score
    weights = popularity_weights()
    w_likes = weights[:likes]
    w_boosts = weights[:boosts]
    w_replies = weights[:replies]

    query =
      if Map.has_key?(query.aliases, :replied),
        do: query,
        else: proload(query, activity: [:replied])

    query = proload(query, activity: [:like_count, :boost_count])

    if sort_order == :asc do
      order_by(query, [activity: activity, replied: replied, like_count: lc, boost_count: bc],
        asc_nulls_first:
          coalesce(bc.object_count, 0) * ^w_boosts +
            coalesce(lc.object_count, 0) * ^w_likes +
            coalesce(replied.total_replies_count, 0) * ^w_replies,
        asc: activity.id
      )
    else
      order_by(query, [activity: activity, replied: replied, like_count: lc, boost_count: bc],
        desc_nulls_last:
          coalesce(bc.object_count, 0) * ^w_boosts +
            coalesce(lc.object_count, 0) * ^w_likes +
            coalesce(replied.total_replies_count, 0) * ^w_replies,
        desc: activity.id
      )
    end
  end

  # when things start (the `time_span` mixin, eg. events), then the activity
  def query_order(query, :starts_at, sort_order, _fallback_sort_field, _with_pins?) do
    query =
      query
      |> proload(activity: [:object])
      |> Bonfire.Social.Objects.join_time_span()

    if sort_order == :desc do
      order_by(query, [activity: activity, object_time_span: ts],
        desc: ts.has_beginning,
        desc: activity.id
      )
    else
      order_by(query, [activity: activity, object_time_span: ts],
        asc: ts.has_beginning,
        asc: activity.id
      )
    end
  end

  # not yet over (its end, else its start, is after now) first, soonest first; then over, latest first: one ORDER BY, so a page limit drops the oldest past ones before any upcoming one
  def query_order(query, :upcoming_first, _sort_order, _fallback_sort_field, _with_pins?) do
    query
    |> proload(activity: [:object])
    |> Bonfire.Social.Objects.join_time_span()
    |> order_by([activity: activity, object_time_span: ts],
      asc: fragment("coalesce(?, ?) < now()", ts.has_end, ts.has_beginning),
      asc:
        fragment(
          "CASE WHEN coalesce(?, ?) < now() THEN -extract(epoch from ?) ELSE extract(epoch from ?) END",
          ts.has_end,
          ts.has_beginning,
          ts.has_beginning,
          ts.has_beginning
        ),
      asc: activity.id
    )
  end

  def query_order(query, :reply_count, sort_order, fallback_sort_field, _with_pins?) do
    query_order_with_metric(
      query,
      :reply_count,
      sort_order,
      fallback_sort_field,
      # Media aggregation field
      :reply_count,
      # Activity preload & binding
      :replied,
      # Field to sort by in activity query
      :total_replies_count
    )
  end

  def query_order(query, :boost_count, sort_order, fallback_sort_field, _with_pins?) do
    query_order_with_metric(
      query,
      :boost_count,
      sort_order,
      fallback_sort_field,
      # Media aggregation field
      :boost_count,
      # Activity preload & binding
      :boost_count,
      # Field to sort by in activity query
      :object_count
    )
  end

  def query_order(query, :like_count, sort_order, fallback_sort_field, _with_pins?) do
    query_order_with_metric(
      query,
      :like_count,
      sort_order,
      fallback_sort_field,
      # Media aggregation field
      :like_count,
      # Activity preload & binding
      :like_count,
      # Field to sort by in activity query
      :object_count
    )
  end

  def query_order(query, :object_count, :asc, :newest_activity_id, _with_pins?) do
    # For media-aggregated queries (trending links) - always uses newest_activity_id
    order_by(query, [], asc: selected_as(:object_count), asc: selected_as(:newest_activity_id))
  end

  def query_order(query, :object_count, _sort_order, :newest_activity_id, _with_pins?) do
    # For media-aggregated queries (trending links) - always uses newest_activity_id  
    order_by(query, [], desc: selected_as(:object_count), desc: selected_as(:newest_activity_id))
  end

  # TODO: these two clauses are shadowed by the `:popularity_score` clause above, which matches first, so they can never run; media orders popularity itself in `Bonfire.Social.Media`
  # def query_order(query, :popularity_score, :asc, :newest_activity_id, _with_pins?) do
  #   # For media-aggregated queries (trending links) - always uses newest_activity_id
  #   order_by(query, [],
  #     asc: selected_as(:popularity_score),
  #     asc: selected_as(:newest_activity_id)
  #   )
  # end
  #
  # def query_order(query, :popularity_score, _sort_order, :newest_activity_id, _with_pins?) do
  #   # For media-aggregated queries (trending links) - always uses newest_activity_id
  #   order_by(query, [],
  #     desc: selected_as(:popularity_score),
  #     desc: selected_as(:newest_activity_id)
  #   )
  # end

  def query_order(query, _, sort_order, _fallback_sort_field, true = _with_pins) do
    if sort_order == :asc do
      query
      |> projoin(:activity)
      |> order_by([activity: activity, pinned: pinned],
        desc_nulls_last: pinned.id,
        asc: activity.id
      )
    else
      query
      |> projoin(:activity)
      |> order_by([activity: activity, pinned: pinned],
        desc_nulls_last: pinned.id,
        desc: activity.id
      )
    end
  end

  def query_order(query, _, sort_order, :newest_activity_id, _with_pins?) do
    if sort_order == :asc do
      query
      |> projoin(:activity)
      |> order_by([],
        asc: selected_as(:newest_activity_id)
      )
    else
      query
      |> projoin(:activity)
      |> order_by([],
        desc: selected_as(:newest_activity_id)
      )
    end
  end

  def query_order(query, _, sort_order, _fallback_sort_field, _with_pins?) do
    if sort_order == :asc do
      query
      |> projoin(:activity)
      |> order_by([activity: activity],
        asc: activity.id
      )
    else
      query
      |> projoin(:activity)
      |> order_by([activity: activity],
        desc: activity.id
      )
    end
  end

  # Unified helper for sorting by metrics that works for both media aggregation and activity queries
  defp query_order_with_metric(
         query,
         metric_name,
         sort_order,
         fallback_sort_field,
         media_field,
         activity_assoc,
         activity_field
       ) do
    # Media aggregation queries use :newest_activity_id as fallback (instead of activity.id)
    if fallback_sort_field == :newest_activity_id do
      # Media aggregation: sort by aliased virtual fields using selected_as
      if sort_order == :asc do
        order_by(query, [], asc: selected_as(^media_field), asc: selected_as(:newest_activity_id))
      else
        order_by(query, [],
          desc: selected_as(^media_field),
          desc: selected_as(:newest_activity_id)
        )
      end
    else
      # Regular activity query: sort by association field - need explicit cases for proload macro
      query_order_activity_metric(
        query,
        metric_name,
        activity_assoc,
        activity_field,
        sort_order,
        fallback_sort_field
      )
    end
    |> debug("query_order_with_metric")
  end

  # Handle each metric explicitly since proload needs compile-time atoms
  defp query_order_activity_metric(
         query,
         :reply_count,
         _activity_assoc,
         activity_field,
         sort_order,
         fallback_sort_field
       ) do
    # skip join when :replied is already the root binding (e.g. thread queries) to avoid alias collision
    query =
      if Map.has_key?(query.aliases, :replied),
        do: query,
        else: proload(query, activity: [:replied])

    if sort_order == :asc do
      if fallback_sort_field == :newest_activity_id do
        order_by(query, [activity: activity, replied: replied, main: main],
          asc_nulls_first: field(replied, ^activity_field),
          asc: main.newest_activity_id
        )
      else
        order_by(query, [activity: activity, replied: replied],
          asc_nulls_first: field(replied, ^activity_field),
          asc: activity.id
        )
      end
    else
      if fallback_sort_field == :newest_activity_id do
        order_by(query, [activity: activity, replied: replied, main: main],
          desc_nulls_last: field(replied, ^activity_field),
          desc: main.newest_activity_id
        )
      else
        order_by(query, [activity: activity, replied: replied],
          desc_nulls_last: field(replied, ^activity_field),
          desc: activity.id
        )
      end
    end
  end

  defp query_order_activity_metric(
         query,
         :boost_count,
         _activity_assoc,
         activity_field,
         sort_order,
         fallback_sort_field
       ) do
    query = proload(query, activity: [:boost_count])

    if sort_order == :asc do
      if fallback_sort_field == :newest_activity_id do
        order_by(query, [activity: activity, boost_count: boost_count, main: main],
          asc_nulls_first: field(boost_count, ^activity_field),
          asc: main.newest_activity_id
        )
      else
        order_by(query, [activity: activity, boost_count: boost_count],
          asc_nulls_first: field(boost_count, ^activity_field),
          asc: activity.id
        )
      end
    else
      if fallback_sort_field == :newest_activity_id do
        order_by(query, [activity: activity, boost_count: boost_count, main: main],
          desc_nulls_last: field(boost_count, ^activity_field),
          desc: main.newest_activity_id
        )
      else
        order_by(query, [activity: activity, boost_count: boost_count],
          desc_nulls_last: field(boost_count, ^activity_field),
          desc: activity.id
        )
      end
    end
  end

  defp query_order_activity_metric(
         query,
         :like_count,
         _activity_assoc,
         activity_field,
         sort_order,
         fallback_sort_field
       ) do
    query = proload(query, activity: [:like_count])

    if sort_order == :asc do
      if fallback_sort_field == :newest_activity_id do
        order_by(query, [activity: activity, like_count: like_count, main: main],
          asc_nulls_first: field(like_count, ^activity_field),
          asc: main.newest_activity_id
        )
      else
        order_by(query, [activity: activity, like_count: like_count],
          asc_nulls_first: field(like_count, ^activity_field),
          asc: activity.id
        )
      end
    else
      if fallback_sort_field == :newest_activity_id do
        order_by(query, [activity: activity, like_count: like_count, main: main],
          desc_nulls_last: field(like_count, ^activity_field),
          desc: main.newest_activity_id
        )
      else
        order_by(query, [activity: activity, like_count: like_count],
          desc_nulls_last: field(like_count, ^activity_field),
          desc: activity.id
        )
      end
    end
  end

  @doc """
  Keeps only rows with a count above 0 for a like, boost or reply count sort, to call after `query_order/5` (which joins the count). A feed lists only posts with a count, since one nobody reacted to isn't trending; this also turns the count's left join into an inner one, so the count-sort index can give the order and Postgres stops at the page limit instead of sorting every post in the time window. Thread replies don't call it: a reply nobody reacted to still belongs in its thread.
  """
  def query_only_counted(query, :like_count),
    do: where(query, [like_count: like_count], like_count.object_count > 0)

  def query_only_counted(query, :boost_count),
    do: where(query, [boost_count: boost_count], boost_count.object_count > 0)

  def query_only_counted(query, :reply_count),
    do: where(query, [replied: replied], replied.total_replies_count > 0)

  def query_only_counted(query, _sort_by), do: query

  # The cursor fields (see `order_cursor_fields/3`) whose column can be null: the count sorts read a left-joined binding, so an object with no likes, boosts or replies has a null sort key. Paginator only keeps such rows in later pages if their field is listed here; the other cursor fields are ids, and a plain bound on them can use the index.
  defp order_cursor_fields_nullable(:like_count), do: [{:activity, :like_count, :object_count}]
  defp order_cursor_fields_nullable(:boost_count), do: [{:activity, :boost_count, :object_count}]

  defp order_cursor_fields_nullable(:reply_count),
    do: [{:activity, :replied, :total_replies_count}]

  defp order_cursor_fields_nullable(_), do: []

  @doc """
  Provides pagination options for ordering.

  ## Examples

      > order_pagination_opts(:like_count, :desc)
      # returns pagination options for ordering by number of likes in descending order
  """
  def order_pagination_opts(sort_by, sort_order) do
    [
      cursor_fields: order_cursor_fields(sort_by, sort_order || :desc),
      cursor_fields_nullable: order_cursor_fields_nullable(sort_by),
      fetch_cursor_value_fun: &fetch_cursor_value_fun/2
    ]
    |> debug("order_pagination_opts")
  end

  @doc """
  Retrieves the cursor value for pagination based on field or data structure.

  ## Examples

      > fetch_cursor_value_fun(%{nested_replies_count: 5}, :reply_count)
      # returns the cursor value based on the number of replies
  """
  def fetch_cursor_value_fun(%{nested_replies_count: _} = replied, :reply_count) do
    debug(:reply_count)
    e(replied, :nested_replies_count, 0) + e(replied, :direct_replies_count, 0)
  end

  def fetch_cursor_value_fun(%{replied: %{id: _} = replied}, :reply_count) do
    debug(:reply_count)
    e(replied, :nested_replies_count, 0) + e(replied, :direct_replies_count, 0)
  end

  def fetch_cursor_value_fun(%{activity: %{replied: %{id: _} = replied}}, :reply_count) do
    debug(:reply_count)
    e(replied, :nested_replies_count, 0) + e(replied, :direct_replies_count, 0)
  end

  def fetch_cursor_value_fun(%{object_count: object_count}, :object_count) do
    debug(:object_count)
    object_count
  end

  def fetch_cursor_value_fun(%{id: id}, :popularity_score) do
    # debug(:popularity_score)
    id
  end

  # the start date of the object, which the query loaded with it (`Objects.join_time_span/1`)
  def fetch_cursor_value_fun(d, {:object_time_span, :has_beginning}) do
    e(d, :activity, :object, :time_span, :has_beginning, nil) ||
      e(d, :object, :time_span, :has_beginning, nil)
  end

  def fetch_cursor_value_fun(d, list) when is_tuple(list) do
    debug(list, "with list")
    apply(E, :ed, [d] ++ Tuple.to_list(list) ++ [nil])
  end

  def fetch_cursor_value_fun(d, field) do
    # debug(d)
    debug(field)
    Paginator.default_fetch_cursor_value(d, field)
  end

  @doc """
  Provides cursor fields for ordering based on sort criteria.

  ## Examples

      > order_cursor_fields(:like_count, :asc)
      # returns cursor fields for ordering by number of likes in ascending order
  """
  def order_cursor_fields(nil, sort_order), do: [{:id, sort_order}]

  def order_cursor_fields(:like_count, sort_order) do
    [{{:activity, :like_count, :object_count}, sort_order}, {:id, sort_order}]
  end

  def order_cursor_fields(:boost_count, sort_order) do
    [{{:activity, :boost_count, :object_count}, sort_order}, {:id, sort_order}]
  end

  def order_cursor_fields(:reply_count, sort_order) do
    [{{:activity, :replied, :total_replies_count}, sort_order}, {:id, sort_order}]
  end

  def order_cursor_fields(:object_count, sort_order),
    do: [{:object_count, sort_order}, {:id, sort_order}]

  # paginated by main ID instead of computed score
  def order_cursor_fields(:popularity_score, sort_order), do: [{:id, sort_order}]

  def order_cursor_fields(:id, sort_order), do: [{:id, sort_order}]

  def order_cursor_fields(:starts_at, sort_order),
    do: [{{:object_time_span, :has_beginning}, sort_order}, {:id, sort_order}]

  # ordered by computed values, which a cursor can't hold: it takes one page (a calendar's), and a next page by id may repeat or skip items
  def order_cursor_fields(:upcoming_first, _sort_order), do: [{:id, :asc}]

  def order_cursor_fields(sort_field, sort_order) do
    debug(sort_field, "unhandled sort field in order_cursor_fields, defaulting to id")
    [{:id, sort_order}]
  end

  defp filter_by_origin(query, origin, opts) do
    # the instance's bots (the current one and earlier ones), whose activities are no local content
    fetcher_user_ids =
      maybe_apply(Bonfire.Federate.ActivityPub.AdapterUtils, :service_character_ids, [],
        fallback_return: ["1ACT1V1TYPVBREM0TESFETCHER"]
      )

    # When addressing is deployed AND backfilled, switch the origin filter from the query-time OR to a pure indexed `fp.feed_id IN [buckets]` probe.
    # TODO: when the query is limited to specific feeds (eg. a group's outbox), use the `peered` checks below instead: no row of those feeds is in a locality bucket, so the probe empties them
    addressed? =
      Bonfire.Common.Config.get([Bonfire.Social.Feeds, :feed_origin_strategy], :or_filter) ==
        :addressed

    cond do
      :local in origin ->
        debug("local feed")

        if addressed? do
          # authed viewers read all local buckets (incl. legacy 3SERS = local_custom, so unbackfilled + custom-boundary content still shows); guests read only the public bucket. No joins, no OR.
          feed_ids =
            if current_user(opts),
              do: Bonfire.Social.Feeds.named_feed_ids(:local),
              else: [Bonfire.Social.Feeds.named_feed_id(:local_public)]

          # no `subject != fetcher` guard needed: origin-aware addressing routes the fetcher/service
          # actor's content to the REMOTE buckets (verified in feed_addressing_origin_test), so it
          # can never be in these local buckets — the fetcher exclusion is handled at write time.
          query
          |> where([fp], fp.feed_id in ^feed_ids)
        else
          local_feed_id = Bonfire.Social.Feeds.named_feed_id(:local)

          # Guests only need the named local feed. Authenticated viewers also need visible local-user activities from other feed rows, such as circle/custom-boundary posts.
          if current_user(opts) do
            query
            |> proload(:inner, activity: [:object])
            |> reusable_join(
              :left,
              [activity: activity],
              subject in assoc(activity, :subject),
              as: :subject
            )
            |> reusable_join(
              :left,
              [subject: subject],
              subject_character in assoc(subject, :character),
              as: :subject_character
            )
            |> reusable_join(
              :left,
              [subject_character: subject_character],
              subject_peered in assoc(subject_character, :peered),
              as: :subject_peered
            )
            |> reusable_join(
              :left,
              [object: object],
              object_peered in assoc(object, :peered),
              as: :object_peered
            )
            |> where(
              [
                fp,
                activity: activity,
                subject_character: subject_character,
                subject_peered: subject_peered,
                object: object,
                object_peered: object_peered
              ],
              activity.subject_id not in ^fetcher_user_ids and
                (fp.feed_id == ^local_feed_id or
                   ((is_nil(subject_character.id) or is_nil(subject_peered.peer_id)) and
                      (is_nil(object.id) or is_nil(object_peered.peer_id))))
            )
          else
            query
            |> where(
              [fp, activity: activity],
              activity.subject_id not in ^fetcher_user_ids and fp.feed_id == ^local_feed_id
            )
          end
        end

      :remote in origin ->
        debug("remote/federated feed")

        if addressed? do
          # authed viewers read both remote buckets (incl. legacy 7EDER = remote_custom); guests read only the public bucket. Pure indexed IN, no joins/OR.
          feed_ids =
            if current_user(opts),
              do: Bonfire.Social.Feeds.named_feed_ids(:remote),
              else: [Bonfire.Social.Feeds.named_feed_id(:remote_public)]

          query
          |> where([fp], fp.feed_id in ^feed_ids)
        else
          federated_feed_id = Bonfire.Social.Feeds.named_feed_id(:activity_pub)

          query
          |> proload(
            activity: [
              subject: {"subject_", character: [:peered]},
              object: {"object_", [:peered]}
            ]
          )
          |> where(
            [
              fp,
              activity: activity,
              subject_peered: subject_peered,
              object_peered: object_peered
            ],
            fp.feed_id == ^federated_feed_id or activity.subject_id in ^fetcher_user_ids or
              not is_nil(subject_peered.peer_id) or not is_nil(object_peered.peer_id)
          )
        end

      true ->
        {instance_ids, instance_urls} =
          Enum.split_with(origin, &Types.uid/1)
          |> debug("list of instances")

        instance_ids =
          (instance_ids ++
             if instance_urls != [] do
               maybe_apply(
                 Bonfire.Federate.ActivityPub.Instances,
                 :list_by_domains,
                 [instance_urls],
                 fallback_return: []
               )
               |> Types.uids()
             else
               []
             end)
          |> debug("peers ids")

        query
        |> proload(
          activity: [subject: {"subject_", character: [:peered]}, object: {"object_", [:peered]}]
        )
        |> where(
          [subject_peered: subject_peered, object_peered: object_peered],
          subject_peered.peer_id in ^instance_ids or object_peered.peer_id in ^instance_ids
        )
    end
  end
end
