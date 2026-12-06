defmodule Bonfire.Social.Edges do
  @moduledoc """
  Shared helpers for modules that implemented Edges to mutate or query them, preload relevant associations, etc.

  This is a shared [context](https://hexdocs.pm/phoenix/contexts.html) for `Bonfire.Data.Edges.Edge`, which has these fields:
  - id: primary key which matches the related Activity
  - subject: the who (eg. a user)
  - table: what kind of action (eg. references Like or Follow in `Needle.Table` ...)
  - object: the what (eg. a specific post)
  """

  use Arrows
  use Bonfire.Common.Utils
  use Bonfire.Common.Repo
  import Bonfire.Boundaries.Queries
  import Untangle
  alias Bonfire.Boundaries.Acls
  alias Bonfire.Data.Edges.Edge
  alias Bonfire.Social.Activities
  alias Bonfire.Social.FeedActivities
  alias Bonfire.Social.Objects

  alias Needle.Changesets
  # alias Needle.ULID

  @skip_warn_filters [
    :preload,
    :objects,
    :subjects,
    :activity_types,
    :preload_type,
    :object_types,
    :exclude_object_types,
    :subject_types,
    :current_user,
    :current_account,
    :id,
    :table_id,
    :after,
    :before,
    :paginate,
    :paginate?,
    :return,
    :stream_callback
  ]

  @doc """
  Inserts a new edge with the given schema, subject, verb, and object.

  ## Examples

      > insert(MySchema, %User{id: 1}, :like, %Post{id: 2}, [])
      {:ok, %Edge{}}
  """
  def insert(schema, subject, verb, object, options) do
    changeset(schema, subject, verb, object, options)
    |> insert(subject, object)
    |> preload_activity_subject(options[:activity_subject])
  end

  # the activity's subject is the one named, not the edge's, which is what the insert preloaded
  defp preload_activity_subject(
         {:ok, %{activity: %Bonfire.Data.Social.Activity{} = activity} = inserted},
         %{} = activity_subject
       ),
       do: {:ok, %{inserted | activity: %{activity | subject: activity_subject}}}

  defp preload_activity_subject(result, _activity_subject), do: result

  @doc """
  Inserts a changeset with optional subject and object.

  ## Examples

      iex> insert(%Changeset{}, %User{id: 1}, %Post{id: 2})
      {:ok, %Edge{}}
  """
  def insert(changeset, subject \\ nil, object \\ nil) do
    changeset
    |> Changeset.unique_constraint([:subject_id, :object_id, :table_id])
    |> debug("Inserting edge")
    |> repo().insert()
    |> preload_inserted(subject, object)
  end

  @doc """
  Inserts an edge of any type (a like, a boost, ...) and then publishes it: finds the object's creator, builds the feeds to publish to (the given ones, plus a notification for the creator), inserts the edge with `insert/5`, pushes it live, and federates it.

  `schema` is what `insert/5` takes: the edge's schema, or `{schema, table_id}` for an edge whose `table_id` is not the schema's own.

  Options (all others go on to `insert/5`):
  - `:boundary` - the preset the edge is created with
  - `:activity_subject` - who the activity is by, when that is not the edge's subject (default: the edge's subject)
  - `:to_feeds` - feeds to publish to, besides the creator's notification (default none)
  - `:object_creator` - the object's creator, if the caller has it already (default: loaded from the object)
  - `:notify_creator` - whether to notify the object's creator (default true)
  - `:skip_live_push` - don't push the edge to live feeds
  - `:skip_federation` - don't federate, return the edge
  - `:skip_delivery` - store the federated activity without sending it to anyone
  - `:find_existing` - a 0-arity function which finds the subject's existing edge: when the insert fails (a clash with an existing edge), its `{:ok, edge}` is returned instead of the error. Without it, the insert's error is returned as is.

  ## Examples

      > insert_and_publish(Like, %User{id: 1}, :like, %Post{id: 2}, boundary: "mentions")
      {:ok, %Like{}}
  """
  def insert_and_publish(schema, subject, verb, object, opts \\ []) do
    do_insert_and_publish(schema, subject, verb, object, opts)
  rescue
    e in Ecto.ConstraintError ->
      if opts[:find_existing],
        do: existing_or_error(opts[:find_existing], e),
        else: reraise(e, __STACKTRACE__)
  end

  defp do_insert_and_publish(schema, subject, verb, object, opts) do
    object_creator =
      opts[:object_creator] ||
        (
          # an incoming interaction (`local: false`) asks whether the creator federates, which reads their settings
          object_with_creator =
            Objects.preload_creator(object, creator_settings: opts[:local] == false)

          Objects.object_creator(object_with_creator)
        )

    notify_creator? = e(opts, :notify_creator, true)

    opts =
      Keyword.put(
        opts,
        :to_feeds,
        List.wrap(opts[:to_feeds]) ++
          if(notify_creator?,
            do: Bonfire.Social.Feeds.maybe_creator_notification(subject, object_creator, opts),
            else: []
          )
      )

    case insert(schema, subject, verb, object, opts) do
      {:ok, edge} ->
        # livepush will need a list of feed IDs we published to
        feed_ids =
          for fp <- e(edge, :feed_publishes, []),
              do: e(fp, :feed_id, nil)

        # only notify the object's creator (not the subject themselves)
        creator_notify_feeds =
          if notify_creator? and id(subject) != id(object_creator),
            do: [Bonfire.Social.Feeds.feed_id(:notifications, object_creator)],
            else: []

        if !opts[:skip_live_push] do
          maybe_apply(Bonfire.Social.LivePush, :emit_live, [
            edge,
            feed_ids,
            [
              # shown as being about the object, rather than about the edge
              object: Objects.preload_creator(object, force: true),
              push_to_thread: false,
              notify: creator_notify_feeds
            ]
          ])
        end

        if !opts[:skip_federation],
          do:
            Bonfire.Social.maybe_federate_and_gift_wrap_activity(subject, edge,
              skip_delivery: opts[:skip_delivery]
            )
            |> debug("maybe_federated the edge"),
          else: {:ok, edge}

      {:error, e} = error ->
        if opts[:find_existing], do: existing_or_error(opts[:find_existing], e), else: error

      other ->
        other
    end
  end

  defp existing_or_error(find_existing, e) do
    case find_existing.() do
      {:ok, edge} ->
        debug(edge, "the subject already has this edge")
        {:ok, edge}

      _ ->
        error(e)
    end
  end

  # superset lists: not every edge-ish record has every assoc (e.g. Alias has no :activity) —
  # `prune: true` fits the list to the actual schema
  defp preload_inserted(inserted, %{} = subject, %{} = object) do
    inserted
    |> repo().maybe_preload(
      [
        edge: [
          subject: fn _ -> [subject] end,
          object: fn _ -> [object] end
        ],
        activity: [
          subject: fn _ -> [subject] end,
          object: fn _ -> [object] end
        ]
      ],
      prune: true
    )
  end

  defp preload_inserted(inserted, %{} = subject, _object) do
    inserted
    |> repo().maybe_preload(
      [
        edge: [
          :object,
          subject: fn _ -> [subject] end
        ],
        activity: [
          :object,
          subject: fn _ -> [subject] end
        ]
      ],
      prune: true
    )
  end

  defp preload_inserted(inserted, _subject, _object) do
    inserted
    |> repo().maybe_preload([edge: [:subject, :object], activity: [:subject, :object]],
      prune: true
    )
  end

  @doc """
  Prepares a full changeset for the given schema, subject, verb, object, and options.

  ## Examples

      iex> changeset(MySchema, %User{id: 1}, :like, %Post{id: 2}, [])
      %Ecto.Changeset{}
  """
  def changeset({main_schema, existing_struct}, subject, _verb, object, options)
      when is_struct(main_schema) or is_struct(existing_struct) do
    changeset_base({main_schema, existing_struct}, subject, object, options)
  end

  def changeset(main_schema, subject, _verb, object, options) when is_struct(main_schema) do
    changeset_base(main_schema, subject, object, options)
  end

  def changeset(schema, subject, verb, object, options) do
    changeset_extra(schema, subject, verb, object, options)
    |> Objects.cast_creator_caretaker(current_user(options) || subject)
  end

  @doc """
   Prepares a changeset with creator but no caretaker, which avoids the edge being deleted when subject is deleted. Also includes Acls, Activities and FeedActivities.

  ## Examples

      iex> changeset_without_caretaker(MySchema, %User{id: 1}, :like, %Post{id: 2}, [])
      %Ecto.Changeset{}
  """
  def changeset_without_caretaker(schema, subject, verb, object, options) do
    changeset_extra(schema, subject, verb, object, options)
    |> Objects.cast_creator(current_user(options) || subject)
  end

  @doc """
   Prepares a changeset with creator but no caretaker, which avoids the edge being deleted when subject is deleted.

  ## Examples

      iex> changeset_base_with_creator(MySchema, %User{id: 1}, %Post{id: 2}, [])
      %Ecto.Changeset{}
  """
  def changeset_base_with_creator(schema, subject, object, options) do
    changeset_base(schema, subject, object, options)
    |> Objects.cast_creator(current_user(options) || subject)
  end

  @doc "Prepares a changeset with Acls, Activities and FeedActivities"
  def changeset_extra(schema, subject, verb, object, options) do
    changeset_base(schema, subject, object, options)
    |> Acls.cast(subject, options)
    |> Activities.put_assoc(
      verb,
      options[:activity_subject] || subject || current_user(options),
      object
    )
    |> FeedActivities.put_feed_publishes(Keyword.get(options, :to_feeds, []))
  end

  @doc """
  Prepares a basic schema, with the schema type as top-level and an Egde assoc

  iex> changeset_base(Like, %User{id: 1}, %Post{id: 2}, [])
      %Ecto.Changeset{}

  iex> changeset_base(Follow, %User{id: 1}, %User{id: 2}, [])
      %Ecto.Changeset{}

  iex> changeset_base({Request, Follow}, %User{id: 1}, %User{id: 2}, [])
      %Ecto.Changeset{}
  """

  # def changeset_base({main_schema, %{__struct__: type_of_edge_schema, id: pointer_id} = _existing_struct}, subject, object, options) do
  #   # for cases where we already have an object to use as Edge and don't need/want to create one
  #   %{
  #     # subject: subject,
  #     subject_id: uid(subject),
  #     # object: object,
  #     object_id: uid(object),
  #     table_id: Bonfire.Common.Types.table_id(type_of_edge_schema) # NOTE: table_id has to be a Pointable
  #   }
  #   |> Edge.changeset()
  #   |> maybe_overwrite_id(pointer_id)
  # end

  def changeset_base({main_schema, type_of_edge_schema}, subject, object, options) do
    Changesets.cast(struct(main_schema), %{}, [])
    |> maybe_overwrite_id(options[:pointer_id])
    |> put_edge_assoc(type_of_edge_schema, subject, object)
  end

  def changeset_base(schema, subject, object, options),
    do: changeset_base({schema, schema}, subject, object, options)

  defp maybe_overwrite_id(changeset, nil), do: changeset

  defp maybe_overwrite_id(changeset, id),
    do: Changeset.put_change(changeset, :id, id)

  def put_edge_assoc(changeset, subject, object),
    do: put_edge_assoc(changeset, changeset.data.__struct__, subject, object)

  def put_edge_assoc(
        changeset,
        %{__struct__: type_of_edge_schema} = _edge_schema,
        subject,
        object
      ) do
    put_edge_assoc(changeset, type_of_edge_schema, subject, object)
  end

  def put_edge_assoc(changeset, type_of_edge_schema, subject, object)
      when is_atom(type_of_edge_schema) and not is_nil(type_of_edge_schema) do
    # NOTE: type_of_edge_schema has to be a Pointable Ecto Schema

    # cut to 63 characters, as Postgres stores a longer identifier cut to that length, so a long name such as the bookmark one would never match and Ecto would raise instead
    unique_index =
      "bonfire_data_edges_edge_#{type_of_edge_schema.__schema__(:source)}_unique_index"
      |> String.slice(0, 63)

    # the constraint goes on the edge's own changeset, since that's the insert a duplicate violates: on the parent it never matches, and Ecto raises instead of returning an error
    put_edge_assoc(
      changeset,
      Bonfire.Common.Types.table_id(type_of_edge_schema),
      subject,
      object,
      &(Edge.changeset(&1, &2)
        |> Ecto.Changeset.unique_constraint([:subject_id, :object_id, :table_id],
          name: unique_index
        ))
    )
  end

  def put_edge_assoc(changeset, type_id, subject, object) when is_binary(type_id),
    do: put_edge_assoc(changeset, type_id, subject, object, &Edge.changeset/2)

  def put_edge_assoc(changeset, type_id, subject, object, edge_changeset)
      when is_binary(type_id) do
    %{
      # subject: subject,
      subject_id: uid(subject),
      # object: object,
      object_id: uid(object),
      # NOTE: table_id has to be a Pointable
      table_id: type_id
    }
    |> debug()
    # |> Changesets.put_assoc(changeset, :edge, ...)
    |> Ecto.Changeset.cast(changeset, %{edge: ...}, [])
    |> Ecto.Changeset.cast_assoc(:edge, with: edge_changeset)
    |> debug()
  end

  @doc """
  Retrieves the edge with either:
  - a schema/context, subject, and object(s)
  - a schema/context, filters, and options

  ## Examples

      > get(MySchema, %User{id: 1}, %Post{id: 2})

      > get(MySchema, [%{subject: %User{id: 1}}], [])
  """
  def get(schema_or_context, subject, object, opts \\ [])

  # in this clause the opts are the third argument
  def get(schema_or_context, filters, opts, []) when is_list(filters) and is_list(opts) do
    edge_query(schema_or_context, filters, opening(opts))
    # |> debug
    |> repo().single()
  end

  def get(schema_or_context, subject, object, opts) do
    edge_query(schema_or_context, subject, object, opening(opts))
    |> repo().single()
  end

  def get!(schema_or_context, subject, objects, opts \\ [])
  def get!(_, _subject, [], _opts), do: []

  def get!(schema_or_context, subject, objects, opts) when is_list(objects) do
    edge_query(schema_or_context, subject, objects, opening(opts))
    |> repo().all()
  end

  def get!(schema_or_context, subject, object, opts) do
    edge_query(schema_or_context, subject, object, opening(opts))
    |> limit(1)
    |> repo().one()
  end

  # loading an edge opens its object, so asks for `:read` as any single load does, where a listing asks for `:see`. A caller that only needs to know its own edge exists, such as a dedupe lookup, passes `verbs: [:see]`
  defp opening(opts), do: Keyword.put_new(to_options(opts), :verbs, [:read])

  @doc """
  Retrieves the last edge of a given type, subject, and object from the database.

  ## Examples

      iex> last(MySchema, %User{id: 1}, %Post{id: 2}, [])
  """
  def last(schema_or_context, subject, object, opts) do
    edge_query(schema_or_context, subject, object, opts)
    |> limit(1)
    |> repo().one()
  end

  @doc """
  Retrieves the date of the last edge of a given type, subject, and object from the database.

  ## Examples

      > last_date(:like, %User{id: 1}, %Post{id: 2}, [])
      ~N[2023-07-25 12:34:56]
  """
  def last_date(type, subject, object, opts) do
    last(type, subject, object, Keyword.put(opts, :preload, false))
    |> DatesTimes.date_from_pointer()
  end

  @doc """
  Checks if an edge exists with the given schema/context, subject, and object.

  ## Examples

      > exists?(MySchema, %User{id: 1}, %Post{id: 2}, [])
      true
  """
  def exists?(schema_or_context, subject, object, opts) do
    edge_query(schema_or_context, subject, object, Keyword.put(opts, :preload, false))
    # |> info()
    |> repo().exists?()
  end

  def exists_for_subject?(schema_or_context, subject, opts) do
    edge_query(schema_or_context, [subjects: subject], Keyword.put(opts, :preload, false))
    |> repo().exists?()
  end

  def exists_for_object?(schema_or_context, object, opts) do
    edge_query(schema_or_context, [objects: object], Keyword.put(opts, :preload, false))
    |> repo().exists?()
  end

  @doc """
  Batch check which objects have edges from a given subject.
  Returns a MapSet of object_ids that have the edge.

  ## Examples

      > batch_exists?(Like, user, ["post1", "post2", "post3"])
      #MapSet<["post1", "post3"]>
  """
  def batch_exists?(_schema_or_type, _subject, []), do: MapSet.new()

  def batch_exists?(schema_or_type, subject, object_ids) when is_list(object_ids) do
    table_id = Bonfire.Common.Types.table_id(schema_or_type)

    from(e in Edge,
      where: e.subject_id == ^uid(subject),
      where: e.object_id in ^object_ids,
      where: e.table_id == ^table_id,
      select: e.object_id
    )
    |> repo().all()
    |> MapSet.new()
  end

  @doc """
  Batch check which subjects have edges to a given object.
  Returns a MapSet of subject_ids that have the edge.

  This is the reverse of `batch_exists?/3` — checks subjects instead of objects.
  """
  def batch_subjects_exist?(_schema_or_type, _object, []), do: MapSet.new()

  def batch_subjects_exist?(schema_or_type, object, subject_ids) when is_list(subject_ids) do
    table_id = Bonfire.Common.Types.table_id(schema_or_type)

    from(e in Edge,
      where: e.subject_id in ^Enum.map(subject_ids, &uid(&1)),
      where: e.object_id == ^uid(object),
      where: e.table_id == ^table_id,
      select: e.subject_id
    )
    |> repo().all()
    |> MapSet.new()
  end

  @doc """
  Counts the edges for the given type, filters or object, and options.

  ## Examples

      > count(:like, %Post{id: 2}, [])
      42
  """
  def count(type, filters_or_object, opts \\ [])

  def count(type, object, _opts) when is_struct(object) do
    field_name = maybe_to_atom("#{type}_count")

    object
    |> repo().maybe_preload(field_name, follow_pointers: false)
    |> e(field_name, :object_count, nil)
  end

  def count(type, filters, opts) when is_list(filters) and is_list(opts) do
    edge_query(type, filters, Keyword.put(opts, :preload, :skip))
    |> Ecto.Query.exclude(:select)
    # |> Ecto.Query.exclude(:distinct)
    |> Ecto.Query.exclude(:preload)
    |> Ecto.Query.exclude(:order_by)
    |> select([type, edge], count(edge))
    # |> debug("Edge count query")
    |> repo().one()
  end

  @doc """
  Counts the edges for the given type, subject, object, and options.

  ## Examples

      > count_for_subject(:like, %User{id: 1}, %Post{id: 2}, [])
      42
  """
  def count_for_subject(type, subject, object, opts) do
    edge_query(type, subject, object, Keyword.put(opts, :preload, :skip))
    |> Ecto.Query.exclude(:select)
    # |> Ecto.Query.exclude(:distinct)
    |> Ecto.Query.exclude(:preload)
    |> Ecto.Query.exclude(:order_by)
    |> select([type, edge], count(edge))
    |> repo().one()
  end

  def edge_query(schema_or_context, filters, opts)
      when is_list(filters) and is_list(opts) do
    edge_module_query(schema_or_context, [filters, opts])
  end

  def edge_query({schema_or_context, type}, subject, object, opts) do
    edge_module_query(schema_or_context, [
      [subjects: subject, objects: object],
      type,
      Keyword.put_new(opts, :current_user, subject)
    ])
  end

  def edge_query(schema_or_context, subject, object, opts) do
    edge_module_query(
      schema_or_context,
      [
        [subjects: subject, objects: object],
        Keyword.put_new(opts, :current_user, subject)
      ]
    )
  end

  defp edge_module_query(schema_or_context, args) do
    if function_exported?(schema_or_context, :query, length(args)) do
      apply(schema_or_context, :query, args)
    else
      Bonfire.Common.QueryModule.maybe_query(schema_or_context, args)
    end
    |> debug("Edge query")
  end

  @doc "TODOC"
  def query(filters, opts) do
    from(root in Edge, as: :edge)
    |> boundarise(root.object_id, opts)
    |> filter(filters, opts)
  end

  @doc "TODOC"
  def query_parent(query_schema, filters, opts) do
    debug(opts, "Edge query opts")

    from(root in query_schema)
    |> reusable_join([root], edge in assoc(root, :edge), as: :edge)
    |> boundarise(edge.object_id, opts)
    |> maybe_proload(opts[:preload], filters[:object_types])
    |> filter(filters, opts)
  end

  defp maybe_proload(query, _preload?, object_type \\ nil)
  defp maybe_proload(query, _preload? = :skip, _object_type), do: query
  defp maybe_proload(query, _preload? = false, _object_type), do: query |> proload(:edge)

  defp maybe_proload(query, preload?, [object_type]),
    do: maybe_proload(query, preload?, object_type)

  defp maybe_proload(query, :subject_character, _object_type) do
    query
    # |> proload(:edge)
    |> proload(edge: [subject: {"subject_", [:character]}])
  end

  # like :subject_character but also loads `character.peered` so locality (`is_local?`) can be
  # classified without an on-demand (raising) preload
  defp maybe_proload(query, :subject_character_peered, _object_type) do
    query
    |> proload(edge: [subject: {"subject_", [character: [:peered]]}])
  end

  defp maybe_proload(query, :subject_profile, _object_type) do
    query
    # |> proload(:edge)
    |> proload(edge: [subject: {"subject_", [:profile, :character]}])
  end

  defp maybe_proload(query, :subject, object_type) do
    maybe_proload(query, :subject_profile, object_type)
  end

  defp maybe_proload(query, :subject_id_only, _object_type) do
    query
    |> projoin(:edge)
    |> select([edge: edge], [edge.subject_id])
  end

  defp maybe_proload(query, :object_id_only, _object_type) do
    # TODO: support filtering by object type here?
    query
    |> projoin(:edge)
    |> select([edge: edge], [edge.object_id])
  end

  defp maybe_proload(query, :object, object_type)
       #  TODO: autogenerate list of pointables with these assocs?, or find a way to check if it has these assocs in runtime
       when object_type in [Bonfire.Data.Social.Post, Bonfire.Data.Social.Message] do
    maybe_join_type(query, :object, object_type)
    |> maybe_proload(:object_post_content, nil)
  end

  defp maybe_proload(query, :object_post_content, _object_type) do
    query
    |> proload(edge: [object: {"object_", [:post_content]}])
  end

  defp maybe_proload(query, :object, object_type)
       when object_type in [Bonfire.Data.Identity.User, Bonfire.Classify.Category] do
    maybe_proload(query, :object_profile, object_type)
  end

  defp maybe_proload(query, :object_character, object_type) do
    maybe_join_type(query, :object, object_type)
    |> proload(edge: [object: {"object_", [:character]}])
  end

  defp maybe_proload(query, :object_profile, object_type) do
    maybe_join_type(query, :object, object_type)
    |> proload(edge: [object: {"object_", [:profile, :character]}])
  end

  defp maybe_proload(query, :object, nil) do
    maybe_join_type(query, :object, nil)
    |> maybe_proload(:object_post_content, nil)
  end

  defp maybe_proload(query, :object, object_type) do
    maybe_join_type(query, :object, object_type)
    |> proload(edge: [:object])
  end

  defp maybe_proload(query, :object_with_creator, object_type) do
    query
    |> maybe_proload(:object, object_type)
    |> proload(
      edge: [
        object:
          {"object_",
           [
             created: [creator: {"creator_", [:profile, :character]}]
           ]}
      ]
    )
  end

  defp maybe_proload(query, preloads, _object_type) when is_list(preloads) do
    Enum.reduce(preloads, query, fn preload, query ->
      maybe_proload(query, preload)
    end)
  end

  # default
  defp maybe_proload(query, _, object_type) do
    query
    |> maybe_proload(:object, object_type)
    |> maybe_proload(:subject)
  end

  defp maybe_join_type(query, :object, object_type)
       when is_atom(object_type) and not is_nil(object_type) do
    query
    |> projoin(:edge)
    |> reusable_join(:left, [edge: edge], object in ^object_type,
      as: :object,
      on: edge.object_id == object.id
    )
  end

  defp maybe_join_type(query, :object, nil) do
    query
    |> projoin(edge: [:object])
  end

  defp maybe_join_type(query, :object, object_type) do
    warn(object_type, "unrecognised object_type for filtering")

    query
    |> projoin(edge: [:object])
  end

  @doc "TODOC"
  def filters_from_opts(%{assigns: assigns}) do
    input_to_atoms(
      e(assigns, :feed_filters, nil) || e(assigns, :__context__, :current_params, nil) || %{}
    )
    |> Map.new()
  end

  def filters_from_opts(%{__context__: _} = assigns) do
    filters_from_opts(%{assigns: assigns})
  end

  def filters_from_opts(opts) when is_list(opts) do
    Map.new(opts)
    |> filters_from_opts()
  end

  def filters_from_opts(opts) do
    Map.new(opts)
  end

  defp filter(query, filters, opts) when is_list(filters) or is_map(filters) do
    filters = Keyword.new(filters)
    # |> debug("filters")

    Enum.reduce(filters, query, &filter(&2, &1, opts))
    |> query_filter(Keyword.drop(filters, @skip_warn_filters))
    |> debug()
  end

  defp filter(query, {:subjects, subject}, opts) do
    case subject do
      :visible ->
        boundarise(query, edge.subject_id, opts)

      _ when is_map(subject) or is_binary(subject) or is_list(subject) ->
        where(query, [edge: edge], edge.subject_id in ^uids(subject))

      _ ->
        warn(subject, "unrecognised subject")
        query
    end
  end

  defp filter(query, {:objects, object}, opts) do
    case object do
      :visible ->
        boundarise(query, edge.object_id, opts)

      _ when is_map(object) or is_binary(object) or is_list(object) ->
        where(query, [edge: edge], edge.object_id in ^uids(object))

      _ ->
        warn(object, "unrecognised object")
        query
    end
  end

  defp filter(query, {:activity_types, types}, _opts) do
    debug(types, "filter by activity_types")

    case Bonfire.Common.Types.table_types(types) do
      table_ids when is_list(table_ids) and table_ids != [] ->
        where(query, [edge: edge], edge.table_id in ^table_ids)

      _ ->
        query
    end
  end

  defp filter(query, {:exclude_object_types, types}, _opts) do
    case Bonfire.Common.Types.table_types(types) do
      table_ids when is_list(table_ids) and table_ids != [] ->
        where(query, [object: object], object.table_id not in ^table_ids)

      _ ->
        query
    end
  end

  defp filter(query, {:in_thread, thread_ids}, _opts) do
    query
    |> proload(edge: [:replied])
    |> Bonfire.Social.Threads.filter(:in_thread, thread_ids, ...)
  end

  defp filter(query, {:tree_parent, parents}, _opts) do
    query
    |> proload(edge: [:tree])
    |> where([tree: tree], tree.parent_id in ^uids(parents))
  end

  defp filter(query, {common, _}, _opts)
       when common in @skip_warn_filters do
    query
  end

  defp filter(query, filters, _opts) do
    warn(filters, "Filter params not recognised")
    query
  end

  @doc """
  Deletes edges where the given user is the subject.

  ## Examples

      iex> delete_by_subject(%User{id: 1})
      {:ok, 1}
  """
  def delete_by_subject(user),
    do: query([subjects: user], skip_boundary_check: true) |> do_delete()

  @doc """
  Deletes edges where the given user is the object.

  ## Examples

      iex> delete_by_object(%User{id: 1})
      {:ok, 1}
  """
  def delete_by_object(user),
    do: query([objects: user], skip_boundary_check: true) |> do_delete()

  # doc "Delete edges where i am the subject and/or the object."
  # defp delete_by_any(me), do: do_delete(by_any_q(me))

  @doc """
  Deletes edges by subject, type, and object.

  `type` is a Pointable schema, or a table id directly, which is what an edge typed by a VERB rather than by a schema carries (eg. a join request, typed `{Request, <the :join verb id>}`).

  ## Examples

      iex> delete_by_both(%User{id: 1}, MySchema, %User{id: 2})
      {:ok, 1}
  """
  def delete_by_both(me, type, object),
    do:
      [subjects: me, objects: object]
      |> query(skip_boundary_check: true)
      |> where([edge: edge], edge.table_id == ^edge_table_id(type))
      |> do_delete()

  @doc """
  Deletes edges by their ids.

  ## Examples

      iex> delete_by_ids([edge_id])
      {:ok, 1}
  """
  def delete_by_ids(ids),
    do:
      []
      |> query(skip_boundary_check: true)
      |> where([edge: edge], edge.id in ^List.wrap(ids))
      |> do_delete()

  # mirrors what `put_edge_assoc/4` accepts when the edge is created, so anything that can be inserted can be deleted by the same argument
  defp edge_table_id(type) when is_binary(type), do: type
  defp edge_table_id(type), do: Bonfire.Common.Types.table_id(type)

  # `{:ok, count}`, the shape `Activities.delete_by_subject_verb_object/3` gives, so a caller deleting an edge and its activity together gets one answer from both rather than having to know which it is holding
  defp do_delete(q),
    do:
      q
      |> Ecto.Query.exclude(:preload)
      |> Ecto.Query.exclude(:order_by)
      |> repo().delete_many()
      |> elem(0)
      |> ok()
end
