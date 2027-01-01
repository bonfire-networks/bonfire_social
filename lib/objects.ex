defmodule Bonfire.Social.Objects do
  @moduledoc """
  Generic helpers for querying and mutating objects.

  This module provides functions for working with social objects, including:
  - Casting common associations when creating objects
  - Reading and querying objects
  - Deleting objects
  - Publishing and setting boundaries
  - Handling ActivityPub federation
  """

  use Arrows

  use Bonfire.Common.Repo,
    schema: Needle.Pointer,
    searchable_fields: [:id],
    sortable_fields: [:id]

  use Bonfire.Common.Utils
  import Untangle
  import Bonfire.Boundaries.Queries

  alias Bonfire.Common
  alias Bonfire.Data.Identity.Caretaker
  alias Bonfire.Data.Social.Activity
  alias Bonfire.Data.Social.PostContent

  alias Bonfire.Boundaries.Acls
  alias Bonfire.Social.Activities
  alias Bonfire.Social.FeedLoader
  alias Bonfire.Social.Tags
  alias Bonfire.Social.Threads

  alias Needle.Changesets
  alias Needle.Pointer

  @behaviour Bonfire.Federate.ActivityPub.FederationModules
  def federation_module,
    do: [
      "Delete",
      {"Create", "Tombstone"},
      # a group elsewhere refusing one of our moderators' removals from it
      {"Reject", "Delete"}
    ]

  @doc """
  Casts various attributes for an object changeset.

  Handles casting:
  - Creator
  - Caretaker
  - Threaded replies (when present)
  - Tags/Mentions (when present)
  - ACLs
  - Activity

  ## Examples

      iex> cast(changeset, %{}, user, [])
      %Ecto.Changeset{}

  """
  def cast(changeset, attrs, creator, opts) do
    # debug(creator, "creator")
    changeset
    |> cast_creator_caretaker(creator)
    # record replies & threads. preloads data that will be checked by `Acls`
    |> Threads.cast(attrs, creator, opts)
    # record tags & mentions. uses data preloaded by `PostContents`
    |> Tags.maybe_cast(attrs, creator, opts)
    # apply boundaries on all objects, note that ORDER MATTERS, as it uses data preloaded by `Threads` and `PostContents`
    |> cast_acl(creator, opts)
    |> cast_activity(attrs, creator, opts)

    # |> debug()
  end

  def cast_acl(changeset, creator, opts) do
    Acls.cast(changeset, creator, opts)
  end

  defp cast_activity(changeset, %{id: id} = attrs, creator, opts)
       when is_binary(id) do
    changeset
    # manually set the ULID of the object (which will be the same as the Activity ID)
    |> Changeset.cast(attrs, [:id])
    # create activity & put in feeds
    |> Activities.cast(Map.get(attrs, :verb, :create), creator, opts)
  end

  defp cast_activity(changeset, attrs, creator, opts) do
    # TODO: generate
    Map.put_new_lazy(attrs, :id, fn -> Needle.UID.generate(Activity) end)
    |> cast_activity(changeset, ..., creator, opts)
  end

  def cast_creator(changeset, creator),
    do: cast_creator(changeset, creator, uid(creator))

  defp cast_creator(changeset, _creator, nil), do: changeset

  defp cast_creator(changeset, _creator, creator_id) do
    Changesets.put_assoc(changeset, :created, %{creator_id: creator_id})
  end

  def cast_caretaker(changeset, caretaker),
    do: cast_caretaker(changeset, caretaker, uid(caretaker))

  defp cast_caretaker(changeset, _caretaker, nil), do: changeset

  defp cast_caretaker(changeset, _caretaker, caretaker_id) do
    Changesets.put_assoc(changeset, :caretaker, %{caretaker_id: caretaker_id})
  end

  def cast_creator_caretaker(changeset, user) do
    changeset
    |> cast_creator(user)
    |> cast_caretaker(user)
  end

  @doc """
  Reads an object by its ID.

  ## Examples

      iex> read("123", [])
      {:ok, %{id: "123", activity: %{}}}

  """
  def read(object_id_or_query, opts \\ [])

  def read(object_id, opts) when is_binary(object_id) do
    # |> debug
    opts =
      to_options(opts)
      |> Keyword.merge(skip_opts_check: true, verbs: [:read])

    Common.Needles.pointer_query([id: object_id], opts)
    # |> debug()
    |> Activities.read(
      opts
      |> Keyword.put(:skip_boundary_check, true)
      # ^ skipping because Needles.pointer_query already checks the boundary
    )
    # |> debug("object with activity")
    ~> maybe_preload_activity_object(opts)
    |> ok()

    # |> debug("final object")
  end

  def read(%Ecto.Query{} = query, opts) do
    opts =
      to_options(opts)
      |> Keyword.put(:verbs, [:read])

    with {:ok, object} <-
           query
           |> repo().maybe_filter_out_future_ulids(opts)
           |> Activities.read_query(opts)
           |> as_permitted_for(opts)
           #  |> debug("q")
           |> repo().single() do
      {:ok,
       object
       |> maybe_preload_activity_object(opts)}
    end
  end

  @doc "Reads many objects by id, each with its create activity, as `read/2` does for one, in one query. Ids the viewer may not read are left out; the order of `ids` is kept."
  def read_many([], _opts), do: []

  def read_many(ids, opts) when is_list(ids) do
    opts =
      to_options(opts)
      |> Keyword.merge(skip_opts_check: true, verbs: [:read])

    by_id =
      Common.Needles.pointer_query([id: ids], opts)
      |> Activities.read_query(
        opts
        |> Keyword.put(:skip_boundary_check, true)
        # ^ skipping because Needles.pointer_query already checks the boundary, as in `read/2`
      )
      |> repo().many()
      |> Activities.prepare_subject_and_creator(opts)
      |> Common.Needles.Preload.maybe_preload_nested_pointers([activity: [:object]], opts)
      |> Enum.map(
        &(&1
          |> maybe_preload_direct_creator(opts)
          |> Activities.activity_under_object())
      )
      |> Map.new(&{&1.id, &1})

    Enum.flat_map(ids, &List.wrap(by_id[&1]))
  end

  def maybe_preload_activity_object(
        %{activity: %{object: %{id: _}}} = pointer,
        opts
      ) do
    pointer
    |> Activities.prepare_subject_and_creator(opts)
    |> Common.Needles.Preload.maybe_preload_nested_pointers(
      [activity: [:object]],
      opts
    )
    |> maybe_preload_direct_creator(opts)
    |> Activities.activity_under_object()
  end

  def maybe_preload_activity_object(pointer, opts),
    do:
      pointer
      |> Activities.prepare_subject_and_creator(opts)
      |> Activities.activity_under_object()

  defp maybe_preload_direct_creator(%{activity: %{object: media} = activity} = pointer, opts)
       when is_struct(media, Bonfire.Files.Media) do
    if match?(%{creator: %{profile: %{id: _}}}, media) do
      pointer
    else
      # `character: [:peered]` (nested — locality lives on `character.peered`) because the UI classifies the creator's locality: rendering the reply action calls `can_interact_or_unloaded?(..., target_user: creator)` → `is_local?`, which refuses to lazy-load `:peered` and raises in test if it wasn't preloaded at the source
      media =
        repo().maybe_preload(media, [creator: [profile: [:icon], character: [:peered]]], opts)

      %{pointer | activity: %{activity | object: media}}
    end
  end

  defp maybe_preload_direct_creator(other, _opts), do: other

  @doc """
  Preloads the reply creator for an object.

  ## Examples

      iex> preload_reply_creator(%Object{})
      %Object{replied: %{reply_to: ...}}

  """
  def preload_reply_creator(object) do
    object
    # |> debug
    |> repo().maybe_preload(replied: [reply_to: [created: [creator: [:character]]]])
    # |> repo().maybe_preload([replied: [:reply_to]]) #|> debug
    # |> debug
    #  FIXME: is this loaded the same creator twice?
    |> repo().maybe_preload(replied: [reply_to: [creator: [:character]]])
  end

  @doc """
  Preloads the creator for an object.

  With `creator_settings: true` it also loads a local creator's `settings`, for a caller that reads them (eg. an incoming interaction asking whether the local creator federates). A remote creator's are left unloaded: `Bonfire.Social.federating?/1` doesn't read them.

  ## Examples

      iex> preload_creator(%Object{})
      %Object{}

  """
  def preload_creator(activity, opts \\ [])
  # TODO: does not take permissions into consideration
  def preload_creator(%Activity{} = activity, opts) do
    activity
    |> repo().maybe_preload(
      [:subject, object: [created: [creator: [character: [:peered]]]]],
      preload_opts(opts)
    )
    |> maybe_local_creator_settings([:object, :created, :creator], opts)
  end

  def preload_creator(%{created: _} = object, opts) do
    object
    |> repo().maybe_preload([created: [creator: [character: [:peered]]]], preload_opts(opts))
    |> maybe_local_creator_settings([:created, :creator], opts)
  end

  def preload_creator(%{creator: _} = object, opts) do
    # objects with a direct `belongs_to(:creator)` (e.g. `Bonfire.Files.Media`,
    # which has no `created` mixin) still need `profile` for the name/avatar
    object
    |> repo().maybe_preload(
      [creator: [character: [:peered], profile: :icon]],
      preload_opts(opts)
    )
    |> maybe_local_creator_settings([:creator], opts)
  end

  def preload_creator(%{activity: _} = object, opts) do
    # debug("preload_creator starting with type: #{inspect(object.__struct__)}")

    # NOTE: not sure we need this? First resolve if it's a Pointer using Bonfire.Common.Needles
    # case object do
    #   %Needle.Pointer{} ->
    #     # Use Bonfire.Common.Needles for proper pointer resolution
    #     Common.Needles.follow!(object) || object

    #   _ ->
    #     object
    # end

    # Preload all creator-related associations at once
    object
    |> repo().maybe_preload(
      [activity: [:subject, object: [created: [creator: [character: [:peered]]]]]],
      preload_opts(opts)
    )
    |> maybe_local_creator_settings([:activity, :object, :created, :creator], opts)
  end

  def preload_creator(object, _opts) do
    warn(object, "unrecognised object, skipping creator preload")
    object
  end

  defp preload_opts(opts), do: Keyword.delete(opts, :creator_settings)

  # with `creator_settings: true`, loads the settings of the creator found at `path`, if they're local (`peered` loaded as nil, so telling costs no query)
  defp maybe_local_creator_settings(object, path, opts) do
    if opts[:creator_settings],
      do: update_loaded_at(object, path, &maybe_preload_local_settings/1),
      else: object
  end

  defp maybe_preload_local_settings(%{character: %{peered: nil}} = creator),
    do: repo().maybe_preload(creator, :settings)

  defp maybe_preload_local_settings(creator), do: creator

  # applies `fun` to what's at `path`, only through keys that are there and loaded
  defp update_loaded_at(%{} = data, [key], fun) do
    case data do
      %{^key => %{} = value} -> Map.put(data, key, fun.(value))
      _ -> data
    end
  end

  defp update_loaded_at(%{} = data, [key | rest], fun) do
    case data do
      %{^key => %{} = inner} -> Map.put(data, key, update_loaded_at(inner, rest, fun))
      _ -> data
    end
  end

  defp update_loaded_at(data, _path, _fun), do: data

  @doc """
  Gets the creator of an object (if preloaded)

  ## Examples

      iex> object_creator(%Object{})
      %User{}

  """
  def object_creator(%{} = object_or_activity) do
    # debug(object_or_activity, "object_creator: checking object")

    e(object_or_activity, :created, :creator, nil) || e(object_or_activity, :creator, nil) ||
      e(object_or_activity, :object, :created, :creator, nil) ||
      e(object_or_activity, :activity, :object, :created, :creator, nil) ||
      e(object_or_activity, :post_content, :created, :creator, nil) ||
      e(object_or_activity, :subject, nil) || e(object_or_activity, :activity, :subject, nil)
  end

  def object_creator(object_id) when is_binary(object_id) do
    repo().get(Bonfire.Data.Social.Created, object_id)
    |> repo().maybe_preload([:creator])
    |> e(:creator, nil)
  end

  def query_maybe_time_limit(query, 0), do: query

  def query_maybe_time_limit(query, x_days) when is_integer(x_days) do
    # we add 12h of leeway
    with limit_pointer when is_binary(limit_pointer) <- ulid_for_x_days_ago(x_days) do
      where(query, [activity: activity], activity.id > ^limit_pointer)
    else
      e ->
        error(e)
        raise ArgumentError, "Invalid time limit"
    end
  end

  def query_maybe_time_limit(query, x_days) when is_binary(x_days) do
    query_maybe_time_limit(query, Types.maybe_to_integer(x_days))
  end

  def query_maybe_time_limit(query, _), do: query

  @doc """
  Keeps only the activities published before `x_days` ago, by activity id, the counterpart of `query_maybe_time_limit/2`. Both together select the window between the two. `nil` (or anything that is not a number of days) leaves the query as it is.

  Limitations: as `query_maybe_time_limit/2`, it goes by when the activity was created (its id), not when its object was published or edited, and the cutoff has the same 12 hours of leeway, here towards older.
  """
  def query_maybe_time_limit_before(query, x_days) when is_integer(x_days) and x_days >= 0 do
    with limit_pointer when is_binary(limit_pointer) <- ulid_for_x_days_ago(x_days) do
      where(query, [activity: activity], activity.id < ^limit_pointer)
    else
      e ->
        error(e)
        raise ArgumentError, "Invalid time limit"
    end
  end

  def query_maybe_time_limit_before(query, x_days) when is_binary(x_days) do
    case Types.maybe_to_integer(x_days, nil) do
      nil -> query
      days -> query_maybe_time_limit_before(query, days)
    end
  end

  def query_maybe_time_limit_before(query, _), do: query

  def ulid_for_x_days_ago(x_days) do
    DatesTimes.past(x_days * 24 + 12, :hour)
    # |> info("from date")
    |> DatesTimes.generate_ulid()
    |> debug("date-based UID")
  end

  @doc """
  Lists objects in a paginated manner.

  ## Examples

      iex> list_paginated([object_types: :post], [])
      %Page{}

  """
  def list_paginated(filters, opts \\ [])

  def list_paginated(%Ecto.Query{} = query, opts) do
    # debug(opts)
    list_query(query, opts)
    |> FeedLoader.feed_many_paginated(%{}, opts)
  end

  def list_paginated(filters, opts)
      when is_list(filters) or is_struct(filters) do
    # debug(opts)
    list_query(filters, opts)
    |> FeedLoader.feed_many_paginated(filters, opts)
  end

  def list_query(type_or_query \\ nil, opts)

  def list_query(%Ecto.Query{} = query, opts) do
    query
    |> FeedLoader.query_object_extras_boundarised(opts)
  end

  def list_query(type, opts) when is_atom(type) do
    debug(type)

    query_base(type)
    |> list_query(opts)
  end

  def list_query(filters, opts) do
    warn(filters, "TODO: do something with these?")

    query_base()
    |> list_query(opts)
  end

  defmacro translated_as_override(module, binding, locales) do
    module_atom = Macro.expand(module, __CALLER__)

    quote do
      # NOTE: uses postgres function
      # `translate_field(record record, container varchar, field varchar, default_locale varchar, locales varchar[])`
      # or
      # `translate_field(record record, container varchar, default_locale varchar, locales varchar[])`

      fragment(
        "translate_field(?, ?::varchar, ?::varchar, ?::varchar[])",
        unquote(binding),
        ^to_string(unquote(module_atom).__trans__(:container)),
        ^"en",
        ^Cldr.Trans.QueryBuilder.list_to_sql_array(unquote(locales))
      )
    end
  end

  def select_preferred_language(query, locales) when is_list(locales) or is_atom(locales) do
    import Cldr.Trans.QueryBuilder

    # ++ [Bonfire.Common.Localise.default_locale()] # add the default locale as a fallback?
    locales = List.wrap(locales)

    if locales == [] do
      query
    else
      post_content_subquery =
        from post_content in Bonfire.Data.Social.PostContent,
          select: %{
            post_content
            | translations: nil,
              translation:
                translated_as_override(Bonfire.Data.Social.PostContent, post_content, locales)
          }

      query
      |> proload(activity: [:object])
      |> join(:left, [object: object], post_content in subquery(post_content_subquery),
        on: post_content.id == object.id,
        as: :post_content
      )
      |> preload(
        [activity: activity, object: object, post_content: post_content],
        activity: {activity, object: {object, post_content: post_content}}
      )

      # |> select([main_object, activity: activity, object: object, post_content: post_content],
      #   %{
      #     main_object
      #     | activity: %{
      #         activity
      #         | object: %{
      #             object
      #             | post_content: %{
      #                 post_content
      #                 | translations: nil,
      #                   translation: selected_as(
      #                     translated_as_override(Bonfire.Data.Social.PostContent, post_content, locales),
      #                     :post_content_translation
      #                   )
      #               }
      #           }
      #       }
      #   }
      # )
    end
  end

  # When something ends: its end, else the end of the day it starts (the next midnight, in its time zone, else UTC), as something with no end lasts that day.
  defmacrop time_span_end(ts) do
    quote do
      fragment(
        "COALESCE(?, (date_trunc('day', ? AT TIME ZONE COALESCE(?, 'UTC')) + interval '1 day') AT TIME ZONE COALESCE(?, 'UTC'))",
        unquote(ts).has_end,
        unquote(ts).has_beginning,
        unquote(ts).timezone,
        unquote(ts).timezone
      )
    end
  end

  def maybe_filter(query, filters, opts \\ [])

  def maybe_filter(query, filters, opts) when is_list(filters) or is_map(filters) do
    # filters = Keyword.new(filters)
    # |> debug("filters")

    Enum.reduce(filters, query, &maybe_filter(&2, &1, opts))
    # |> query_filter(Keyword.drop(filters, @skip_warn_filters))
    |> debug()
  end

  def maybe_filter(query, {:preferred_language, locales}, _opts)
      when is_list(locales) or is_atom(locales) do
    locales = List.wrap(locales)

    query
    # |> proload(activity: [object: {"object_", [:post_content]}:post_content])
    |> select_preferred_language(locales)
    |> where(
      [post_content: post_content],
      # Cast the translation jsonb value to text and uses NULLIF to convert the string 'null' (which is what 'null'::jsonb casts to as text) into SQL NULL. So that:
      # - A post with a real translation → NULLIF('{"summary":"Hola mundo",...}', 'null') → non-null → IS NOT NULL → TRUE → included
      # - A post without translation → NULLIF('null', 'null') → NULL → IS NOT NULL → FALSE → excluded
      # - A post with no post_content at all → is_nil(post_content.id) → TRUE → included (no filtering needed)
      is_nil(post_content.id) or
        fragment("NULLIF(?::text, 'null') IS NOT NULL", post_content.translation)
    )

    # |> where([post_content: post_content], not is_nil(translated_as_override(PostContent, post_content, locales))) # NOTE: we could do a where clause here, but better to just check what we selected in select_preferred_language
    # |> where([post_content: post_content], not is_nil(translated(PostContent, post_content, locales))) # NOTE: if using compile-time list of locales we could use this macro from cldr_trans
  end

  # activities whose object one of these people created: a create or reply by them, where the subject is the creator, and for any other verb (a boost, a like) an object they created, read from its `created`. No top-level check: it dates from before replies had their own verb, and every reply is now stored as `:reply` (`Bonfire.Social.Acts.Threaded`, incoming ones too), so a caller that wants only posts excludes that verb
  # creator ids, and/or origins (`:local`, `:remote`, `:any`): an object matches if any entry does
  def maybe_filter(query, {:creators, creators}, _opts) do
    {origins, ids} =
      creators |> List.wrap() |> Enum.split_with(&(&1 in [:local, :remote, :any]))

    scope = Bonfire.Social.Activities.origin_scope(origins)

    case {Types.uids(ids) || [], scope} do
      {[], nil} -> query
      {ids, nil} -> where_creator_ids(query, ids)
      {ids, scope} -> where_creator_ids_or_origin(query, ids, scope)
    end
  end

  # creator ids, and/or origins (`:local`, `:remote`, `:any`): each entry excludes
  def maybe_filter(query, {:exclude_creators, creators}, _opts) do
    {origins, ids} =
      creators |> List.wrap() |> Enum.split_with(&(&1 in [:local, :remote, :any]))

    query
    |> exclude_creator_ids(ids)
    |> exclude_creator_origin(Bonfire.Social.Activities.origin_scope(origins))
  end

  # Replaced 2026-09-27 by the clause above: creates only, and top-level only
  # def maybe_filter(query, {:creators, user}, _opts) do
  #   case uid(user) do
  #     nil ->
  #       query
  #
  #     id ->
  #       verb_id = Verbs.get_id!(:create)
  #
  #       query
  #       |> proload(activity: [:object, :replied])
  #       |> where(
  #         [activity: activity, replied: replied],
  #         is_nil(replied.reply_to_id) and
  #           activity.verb_id == ^verb_id and
  #           activity.subject_id == ^id
  #       )
  #   end
  # end

  # def maybe_filter(query, {:objects, object}, _opts) do
  #   # TODO? for cases where we're not already filtering by object_id in Activities.maybe_filter
  #   query
  #   # case Types.uid_or_uids(object) do
  #   #   id when is_binary(id) ->
  #   #     where(query, [object: object], object.id == ^id)

  #   #   ids when is_list(ids) and ids != [] ->
  #   #     where(query, [object: object], object.id in ^ids)

  #   #   _ ->
  #   #     query
  #   # end
  # end

  # def maybe_filter(query, {:exclude_object_types, types}, opts) do
  #   # TODO? for cases where we're not already filtering by table_ids in Activities.maybe_filter
  #   case prepare_object_types(types)
  #        |> debug("exclude_object_types_tables") do
  #     {table_ids, []} when is_list(table_ids) and table_ids != [] ->
  #       maybe_filter(query, {:exclude_table_ids, table_ids}, opts)

  #       other ->
  #         warn(other, "Unrecognised prepare_object_types for '#{inspect types}'")
  #       query
  #   end
  # end

  # def maybe_filter(query, {:exclude_object_types, types}, _opts) do
  #   # TODO? for cases where we're not already filtering by object_id in Activities.maybe_filter
  #   query
  # end

  # def maybe_filter(query, {:exclude_table_ids, table_ids}, _opts)
  #     when is_list(table_ids) and table_ids != [] do
  #   # TODO? for cases where we're not already filtering by table_ids in Activities.maybe_filter
  #   query
  #   # |> reusable_join(:inner, [activity: activity], object in Pointer,
  #   #   as: :object,
  #   #   # Don't show certain object types (like messages) or anything deleted
  #   #   on:
  #   #     object.id == activity.object_id and
  #   #       is_nil(object.deleted_at) and object.table_id not in ^table_ids
  #   # )
  # end

  # the `tags` filter moved to `Bonfire.Tag.FeedFilters`, which is the extension that owns a Tagged row, and reaches feed queries through `Bonfire.Common.FeedFilterModule`

  # when things happen (the `time_span` mixin, eg. events): which side of now. Something with no end lasts until the end of the day it starts, in its time zone (`time_span_end/1`).
  def maybe_filter(query, {:time_span, side}, _opts)
      when side in [:upcoming, :current, :past, :past_and_current, :current_and_upcoming] do
    now = DateTime.utc_now()

    query
    |> join_time_span()
    |> where(^time_span_where(side, now))
  end

  # happening during a period: still going after its start, or starting right at it. Not what ends at that very moment, as something with no end does at midnight (`time_span_end/1`), or each day would have the day before's...
  def maybe_filter(query, {:happening_from, %DateTime{} = from}, _opts) do
    query
    |> join_time_span()
    |> where([object_time_span: ts], time_span_end(ts) > ^from or ts.has_beginning >= ^from)
  end

  # ...and begun before its end, which is the start of the next period (eg. the next midnight)
  def maybe_filter(query, {:happening_until, %DateTime{} = until}, _opts) do
    query
    |> join_time_span()
    |> where([object_time_span: ts], ts.has_beginning < ^until)
  end

  def maybe_filter(query, filters, _opts) do
    debug(filters, "no supported object-related filters defined")
    query
  end

  @doc "Joins the object's time span (the `time_span` mixin, eg. of an event) as `:object_time_span`, once; objects without one drop out. It is joined as the object's association, so it comes loaded with the object (no extra query), which a pagination cursor on the start date reads."
  def join_time_span(query) do
    if has_named_binding?(query, :object_time_span) do
      query
    else
      proload(query, :inner, activity: [object: {"object_", [:time_span]}])
    end
  end

  @doc "The condition for a side of now (`:upcoming`, `:current`, `:past`, `:past_and_current`, `:current_and_upcoming`), on the time span bound as `:object_time_span` (`join_time_span/1`, or a join of the object's `:time_span` association with that name), with something with no end lasting until the end of the day it starts. For a context with its own query on a time span, eg. the events list."
  def time_span_where(side, now \\ DateTime.utc_now())

  def time_span_where(:upcoming, now),
    do: dynamic([object_time_span: ts], ts.has_beginning > ^now)

  def time_span_where(:current, now),
    do:
      dynamic(
        [object_time_span: ts],
        ts.has_beginning <= ^now and time_span_end(ts) >= ^now
      )

  def time_span_where(:past, now),
    do: dynamic([object_time_span: ts], time_span_end(ts) < ^now)

  def time_span_where(:past_and_current, now),
    do: dynamic([object_time_span: ts], ts.has_beginning <= ^now)

  def time_span_where(:current_and_upcoming, now),
    do: dynamic([object_time_span: ts], time_span_end(ts) >= ^now)

  def prepare_object_types(types) do
    cond do
      "*" in types ->
        {[], [], false}

      :* in types ->
        {[], [], false}

      true ->
        partition_table_types(types)
    end
  end

  @doc """
  Takes a list of types and returns a tuple containing:
  1. A list of valid table type IDs extracted from the types
  2. A list of types that couldn't be converted to table IDs

  This is useful when you need to process known table types and unknown types differently.

  ## Examples

      iex> partition_table_types([Bonfire.Data.Social.Post, "unknown_type", %{table_id: "30NF1REAPACTTAB1ENVMBER0NE"}])
      {["30NF1REP0STTAB1ENVMBER0NEE", "30NF1REAPACTTAB1ENVMBER0NE"], ["unknown_type"]}

      iex> partition_table_types(Bonfire.Data.Social.Post)
      {["30NF1REP0STTAB1ENVMBER0NEE"], []}

      iex> partition_table_types("unknown_type")
      {[], ["unknown_type"]}

      iex> partition_table_types([])
      {[], []}
  """
  def partition_table_types(types) do
    case types do
      nil ->
        {[], [], nil}

      [] ->
        {[], [], nil}

      types ->
        # Prepare the types
        types = List.wrap(types) |> List.flatten()

        # Process each item to attempt table type extraction
        Enum.reduce(types, {[], []}, fn type, {valid_table_ids, unknown_types} ->
          case Types.table_type(type) do
            table_id when is_binary(table_id) ->
              # Successfully extracted a table ID
              {valid_table_ids ++ [table_id], unknown_types}

            _ ->
              if is_binary(type) or (is_atom(type) and not is_nil(type) and type != false) do
                {valid_table_ids, unknown_types ++ [to_string(type)]}
              else
                warn(type, "Unrecognised type")
                {valid_table_ids, unknown_types}
              end
          end
        end)
        # Return the accumulated lists with duplicates removed
        |> then(fn {valid_table_ids, unknown_types} ->
          unknown_types = unknown_types |> Enum.dedup() |> Enums.filter_empty([])

          {
            valid_table_ids |> Enum.dedup() |> Enums.filter_empty([]),
            unknown_types,
            Enum.any?(unknown_types, &(&1 in ["article", :article]))
          }
        end)
    end
  end

  @doc """
  Returns a basic query over undeleted pointable objects in the system,
  optionally limited to one or more types.
  """
  def query_base(type \\ nil), do: Bonfire.Common.Needles.query_base(type)

  @doc """
  Sets the name/title of an object.

  ## Examples

      iex> set_name("123", "New Name", [])
      {:ok, %Object{id: "123", named: %{name: "New Name"}}}
  """
  def set_name(id, name, opts) when is_binary(id) do
    opts = to_options(opts)

    # loading it with the `:describe` verb is the permission check, so it is not asked again
    Bonfire.Common.Needles.one(id, Keyword.put(opts, :verbs, [:describe]))
    ~> do_set_name(name)
  end

  def set_name(%{} = object, name, opts) do
    opts = to_options(opts)
    user = current_user(opts)

    # naming a thread is describing it, the `:describe` verb the title button is shown for
    if Keyword.get(opts, :skip_boundary_check) == true or
         (not is_nil(user) and Bonfire.Boundaries.can?(user, :describe, object) == true) do
      do_set_name(object, name)
    else
      error(object, "No permission to rename this")
      {:error, :not_permitted}
    end
  end

  defp do_set_name(object, name) do
    object
    |> repo().maybe_preload(:named)
    |> changeset_named(%{named: %{id: uid(object), name: name}})
    |> repo().update()
  end

  def changeset_named(object \\ %{}, attrs) do
    Needle.Changesets.cast(object, attrs, [])
    |> Needle.Changesets.cast_assoc(:named, [])
    |> debug("cs")
  end

  # `[:see]`: whether it may be LISTED; opening one object asks for `[:read]` (`read/2`)
  def as_permitted_for(q, opts \\ [], verbs \\ [:see]) do
    to_options(opts)
    |> Keyword.put_new(:verbs, verbs)
    |> boundarise(q, main_object.id, ...)
  end

  @doc """
  Deletes an object if the current users (provided in opts) has permission to, along with related associations (such as mixins).

  ## Examples

      iex> delete(%Object{}, current_user: me)
      {:ok, %Object{}}

  """
  def delete(object, opts) when is_map(object) do
    opts = to_options(opts)

    # load & check permission
    with true <-
           Bonfire.Boundaries.can?(
             current_user(opts),
             :delete,
             object
           ) or may_delete_anything?(opts) do
      do_delete(object, opts)
    else
      _ ->
        error("No permission to delete this")
    end
  end

  def delete(object, opts) when is_binary(object) do
    opts =
      to_options(opts)
      |> Keyword.put(:verbs, [:delete])

    opts =
      Keyword.put_new(
        opts,
        :skip_boundary_check,
        if(may_delete_anything?(opts), do: true, else: :admins)
      )

    # load & check permission
    # TODO: don't load if being passed an obj
    with %{__struct__: _type} = object <-
           Bonfire.Common.Needles.get(
             object,
             opts
           )
           ~> debug("WIP: deletion") do
      do_delete(object, opts)
    else
      _ ->
        error(object, l("Object not found or you have no permission to delete it"))
        {:error, :not_found}
    end
  end

  # admins and instance moderators may delete anything, as they are offered to (`DeleteObjectLive.can_delete?/3`, through `Bonfire.Social.maybe_can?/4`)
  defp may_delete_anything?(opts),
    do: Bonfire.Boundaries.can?(current_user(opts), :delete, :instance) == true

  # for internal use, please call `delete/2` which checks for permissiom
  def do_delete(objects, opts \\ [])

  def do_delete(objects, opts) when is_list(objects) do
    Enum.map(objects, &do_delete(&1, opts))
  end

  def do_delete(%{__struct__: type, id: id} = object, opts) do
    always_delete_associations = [
      :created,
      :caretaker,
      :activities,
      :peered,
      # deleting the Replied mixin is what fires the DB trigger that decrements reply counts 
      :replied,
      :controlled
    ]

    opts =
      opts
      |> to_options()
      |> Keyword.put(:action, :delete)
      # generic assocs to delete from all object types if they exist
      |> Keyword.update(:delete_associations, always_delete_associations, fn
        false ->
          []

        extra_delete_associations ->
          Enum.uniq(extra_delete_associations ++ always_delete_associations)
      end)

    # TODO? these mixins should be deleted if their associated pointer is deleted
    # [
    #   Bonfire.Data.AccessControl.InstanceAdmin,
    #   Bonfire.Data.Identity.Email,
    #   Bonfire.Data.Identity.Accounted,
    #   Bonfire.Data.Identity.Named,
    #   Bonfire.Data.Identity.ExtraInfo,
    #   Bonfire.Data.Social.Inbox,
    #   Bonfire.Data.Social.Profile,
    #   Bonfire.Data.ActivityPub.Peered,
    #   Bonfire.Data.Social.Created,
    #   Bonfire.Data.ActivityPub.Actor,
    #   Bonfire.Data.Identity.Credential,
    #   Bonfire.Boundaries.Stereotype,
    #   Bonfire.Data.Social.Replied,
    #   Bonfire.Tag.Tagged,
    #   Bonfire.Data.Identity.Caretaker,
    #   Bonfire.Data.Identity.Self,
    #   Bonfire.Data.Social.PostContent
    # ]

    # WIP: load Activity if we don't have it, get the verb, check for a context module for the verb with `Bonfire.Common.ContextModule.context_module(verb)` and call the `delete_activity` function on that module if it exists
    # (generic delete path: not every deletable type has :activity — pruned per schema)
    object = repo().maybe_preload(object, [:activity], prune: true)

    if verb = e(object, :activity, :verb_id, nil) |> debug() do
      if verb_slug = Bonfire.Boundaries.Verbs.get_slug(verb) |> debug() do
        with {:ok, verb_context} <-
               Bonfire.Common.ContextModule.context_module(verb_slug) |> debug() do
          maybe_apply(
            verb_context,
            :delete_activity,
            [object, opts],
            &delete_apply_error/2
          )
        end
      end
    end

    # before anything is deleted, since the boost goes with the object and its `Undo` then has nothing left to be sent from
    maybe_unboost_in_group(object)

    Activities.delete_by_object(id, opts)
    |> debug("Delete the object's Activity and remove from feeds first")

    # the schema, which is what context modules are registered by: without `only_schemas` a group is `:group`, which has none, so it fell through to the generic deletion and was deleted outright with everything attached rather than archived by `Categories`
    object_type = Bonfire.Common.Types.object_type_schema(object)

    with object_type when not is_nil(object_type) <- object_type,
         context_module when not is_nil(context_module) <-
           Bonfire.Common.ContextModule.maybe_context_module(object_type),
         {:none, _} <-
           maybe_apply(
             context_module,
             :delete,
             [object, opts],
             &delete_apply_error/2
           ),
         {:none, _} <-
           maybe_apply(
             context_module,
             :soft_delete,
             [object, opts],
             &delete_apply_error/2
           ),
         {:none, _} <-
           maybe_apply(
             context_module,
             :soft_delete,
             [object],
             &delete_apply_error/2
           ),
         {:error, e} <-
           try_generic_delete(
             object_type || type,
             object,
             opts,
             "there's no delete function defined for this type, so try with generic deletion"
           ) do
      error(e, "Unable to delete this")
    else
      nil ->
        try_generic_delete(
          object_type || type,
          object,
          opts,
          "could not find the type or context module for this object, so try with generic deletion"
        )

      {:ok, del} ->
        debug(del, "deleted!")
        if opts[:socket_connected], do: Activities.maybe_remove_for_deleters_feeds(id)
        {:ok, del}

      %{id: deleted_id} = del when deleted_id == id ->
        debug(del, "deleted!")
        if opts[:socket_connected], do: Activities.maybe_remove_for_deleters_feeds(id)
        {:ok, del}

      other ->
        error(other, "Unknown deletion error")
    end
  end

  # A group's followers hear of a post being deleted through the group's relay of the `Delete` (`Announce{Delete}`), which Lemmy and the threadiverse act on but Mastodon, GoToSocial, Akkoma and Misskey ignore, so they keep the group's boost of a post that is gone. The group taking its boost back federates its `Undo{Announce}` (`Boosts.unboost/3`), which every server understands.
  defp maybe_unboost_in_group(object) do
    with {:ok, _object, %{} = group} <-
           maybe_apply(Bonfire.Classify.Categories, :group_of_object, [object],
             fallback_return: nil
           ),
         true <- Bonfire.Social.Boosts.boosted?(group, object) do
      Bonfire.Social.Boosts.unboost(group, object, skip_boundary_check: true)
    end
  end

  defp try_generic_delete(type, object, options, msg) do
    warn(
      type,
      msg
    )

    maybe_generic_delete(type, object, options)
  end

  @doc """
  Attempts a generic deletion of an object, to be used when no specific delete function is defined for a schema.

  ## Parameters

  - `type`: The type of the object to delete.
  - `object`: The object to delete.
  - `options`: A keyword list of options for the deletion.

  ## Examples

      iex> maybe_generic_delete(MyApp.SomeType, %MyApp.SomeType{}, [])
      {:ok, %MyApp.SomeType{}}

  """
  def maybe_generic_delete(type, object, options \\ [])

  def maybe_generic_delete(_type, object, options) do
    options =
      to_options(options)
      |> Keyword.put(:action, :delete)

    # cover our bases with some more common mixins
    delete_extras =
      Bonfire.Common.Needles.Tables.schema_mixin_assocs(object) ++
        [
          :post_content,
          :profile,
          :character,
          :named
        ]

    if options[:delete_caretaken] do
      debug("first delete all objects that we're the caretaker of")
      delete_caretaken(object)
      # TODO: handle returns?
    end

    # generic delete path: not every deletable type has :media — pruned per schema
    object = repo().maybe_preload(object, [:media], prune: true)
    delete_media = e(object, :media, [])

    options
    |> Keyword.update(
      :delete_associations,
      delete_extras,
      &Enum.uniq(&1 ++ delete_extras)
    )
    |> Keyword.update(
      :delete_media,
      delete_media,
      &Enum.uniq(List.wrap(&1) ++ delete_media)
    )
    |> debug("deletion opts")
    |> Keyword.put(:object, object)
    |> run_epic(:delete, ..., :object)
    |> debug("fini")
  end

  # def maybe_generic_delete(type, _object, _options) do
  #   warn(type, "Deletion not implemented for")
  #   nil
  # end

  @doc """
  Deletes objects that are taken care of by the given main object(s).

  This function recursively deletes caretakers and their objects, except for the original object (i.e if Alice is a user who takes care of some posts but also a group that in turn takes care of some posts or boosts, it will delete all of those except Alice herself).

  ## Parameters

  - `main`: The main object or list of objects to start the deletion from.

  ## Examples

      iex> delete_caretaken(%Object{id: "main_id"})
      {:ok, [%Object{}, %Object{}]}

  """
  def delete_caretaken(main, opts \\ [skip_boundary_check: true]) do
    mains = List.wrap(main)
    main_ids = Enums.ids(mains)

    caretakers =
      (care_closures(main) ++ mains)
      |> Enums.uniq_by_id()
      |> debug(
        "First of all, we must collate a list of recursive caretakers, plus ID(s) provided"
      )

    caretaker_ids = Types.uids(caretakers)

    # TODO: some types of Objects (eg. Feed, Circle) may not need to use a whole Epic but can simply be deleted from DB directly, as long as they cascade deletes to eg. FeedPublish and Encircle

    care_taken(caretaker_ids, opts)
    |> Enum.reject(&(Enums.id(&1) in caretaker_ids))
    |> debug(
      "then delete list things they are caretaker of (and don't federate deletion of those things individually, as hopefully that cascades from the Actor deletion)"
    )
    |> do_delete(skip_boundary_check: true, skip_federation: true)
    |> debug("deleted care_taken")

    caretakers
    |> Enum.reject(&(Enums.id(&1) in main_ids))
    |> debug(
      "then delete the caretakers themselves (except the main one since that one should be handled by the caller)"
    )
    |> do_delete(skip_boundary_check: true, delete_caretaken: false)
    |> debug("deleted caretakers")

    # Bonfire.Ecto.Acts.Delete.maybe_delete(main, repo()) # main thing should be deleted by the caller
  end

  @doc """
  Returns the starting pointers and their recursive dependents, once each. Traversal is scoped to the supplied IDs so deleting one account does not build a closure over every pointer in the instance.
  """
  def care_closures(ids) do
    ids
    |> query_care_closures()
    |> repo().all()
  end

  @doc """
  Builds the scoped caretaker traversal for `care_closures/1`. The recursive union tracks only IDs, so duplicate roots, overlapping branches and cycles cannot revisit a pointer.
  """
  def query_care_closures(ids) do
    ids = Types.uids(ids)

    roots = from(p in Pointer, where: p.id in ^ids, select: %{id: p.id})

    descendants =
      from(c in Caretaker,
        join: tree in "care_tree",
        on: c.caretaker_id == tree.id,
        select: %{id: c.id}
      )

    tree = roots |> union(^descendants)

    Pointer
    |> recursive_ctes(true)
    |> with_cte("care_tree", as: ^tree)
    |> join(:inner, [p], tree in "care_tree", on: p.id == tree.id)
  end

  @doc """
  Retrieves a list of objects that are taken care of by the given caretaker IDs.

  ## Parameters

  - `ids`: A list of caretaker IDs.

  ## Examples

      iex> care_taken(["caretaker1", "caretaker2"])
      [%Object{}, %Object{}]

  """
  def care_taken(ids, opts \\ []),
    do:
      repo().all(
        from(c in Caretaker, where: c.caretaker_id in ^Types.uids(ids))
        |> proload(:pointer)
      )
      # opts are threaded into the pointer→pointed preload so the caller's authorisation applies: when it is boundarised but the caller already established permission, the preload silently returns nothing and those objects never get deleted
      |> repo().maybe_preload(:pointer, opts)
      |> Enum.map(&(e(&1, :pointer, nil) || Enums.id(&1)))

  @doc """
  Runs an epic for a given type and options.

  ## Parameters

  - `type`: The type of epic to run.
  - `options`: A keyword list of options for the epic.
  - `on`: The key in the epic's assigns to return (default: `:object`).

  ## Examples

      iex> run_epic(:delete, [object: %Object{}])
      {:ok, %Object{}}

  """
  def run_epic(type, options \\ [], on \\ :object) do
    # settings: acts read the user's settings (eg. to check which modules are enabled for them)
    options = repo().maybe_preload_in_opts(options, :current_user, :settings)

    Bonfire.Epics.run_epic(__MODULE__, type, Keyword.put(options, :on, on))
  end

  def delete_apply_error(error, _args) do
    debug(error, "no delete function match")

    {:none, error}
  end

  @doc """
  Shares an object into a boundary and/or circles by re-publishing it as a `:boost` — extending its
  visibility to whoever the target boundary/circles grant access. Only the object's own
  creator/caretaker may share it.

  Extracted from the LiveView `handle_event("share", ...)` so the permission + publish logic lives in
  the context (the LiveView keeps socket assigns resolution + flash/redirect). `opts`:
  `:to_boundaries` (the target boundary) and `:to_circles`.

  NOTE (kept verbatim from the handler to preserve behavior — a follow-up TDD refactor should replace
  this inline creator resolution with `object_creator/1`, guarded by these tests).
  """
  def share(sharer, thing, opts \\ [])

  def share(_sharer, nil, _opts), do: error(l("No object to share"))

  def share(sharer, thing, opts) do
    creator =
      e(thing, :creator, nil) || e(thing, :created, :creator, nil) ||
        e(thing, :created, :creator_id, nil) || e(thing, :caretaker, :caretaker, nil) ||
        e(thing, :caretaker, :caretaker_id, nil) || e(thing, :provider, nil)

    cond do
      is_nil(creator) ->
        error(l("Oops, an error occured when trying to share"))

      id(creator) != id(sharer) ->
        error(creator, l("Not allowed"))

      is_struct(thing) ->
        # TODO: check permission
        publish(sharer, :boost, thing, opts)

      true ->
        error(l("No object to share"))
    end
  end

  @doc """
  Publishes an object.

  ## Examples

      iex> publish(%User{}, :create, %Object{}, [], __MODULE__)
      {:ok, %Activity{}}

  """
  # used in Classify, Geolocate, etc
  def publish(creator, verb, thing, opts_or_attrs \\ nil, for_module \\ __MODULE__)

  def publish(creator, verb, thing, opts_or_attrs, for_module) do
    creator =
      creator || e(thing, :creator, nil) || e(thing, :created, :creator, nil) ||
        e(thing, :created, :creator_id, nil) || e(thing, :provider, nil)

    # make visible but don't put in feeds
    opts_with_boundaries =
      set_boundaries(
        creator,
        thing,
        opts_or_attrs,
        for_module
      )

    # add to activity feed + maybe federate
    if creator do
      Bonfire.Social.FeedActivities.publish(creator, verb, thing, opts_with_boundaries)
    else
      warn("No creator for object so we can't publish it")
      {:ok, nil}
    end
  end

  @doc """
  Sets boundaries for an object.

  ## Examples

      iex> set_boundaries(%User{}, %Object{}, [], __MODULE__)
      [boundary: "public", to_circles: [], to_feeds: []]

  """
  def set_boundaries(creator, thing, opts_or_attrs \\ [], for_module \\ __MODULE__),
    do: do_set_boundaries(creator, thing, opts_or_attrs, for_module, false)

  # the acting user is checked by `Bonfire.Boundaries.set_boundaries/3`, unless the caller says `skip_boundary_check: true`, or has checked already (`checked?`)
  defp do_set_boundaries(creator, thing, opts_or_attrs, for_module, checked?) do
    # TODO: make default audience configurable & per object audience selectable by user in API and UI (note: also in `Federation.ap_prepare_activity`)
    context_id =
      e(opts_or_attrs, :context_id, nil) || e(opts_or_attrs, :attrs, :context_id, nil)

    # no explicit boundary: `"private"` when addressing specific `to_circles` (so a share to a
    # circle/user isn't silently made public), else the configured default — one shared helper
    boundary_preset =
      e(opts_or_attrs, :boundary, nil) || e(opts_or_attrs, :attrs, :to_boundaries, nil) ||
        e(opts_or_attrs, :to_boundaries, nil) ||
        if(e(opts_or_attrs, :is_public, nil) == false or e(opts_or_attrs, :public, nil) == false,
          do: "mentions"
        ) ||
        if(is_binary(context_id), do: {:clone, context_id}) ||
        Acls.default_boundary_preset(
          e(opts_or_attrs, :attrs, :to_circles, nil) || e(opts_or_attrs, :to_circles, nil),
          for_module
        )

    to_circles =
      e(opts_or_attrs, :attrs, :to_circles, nil) || e(opts_or_attrs, :to_circles, nil) ||
        Bonfire.Common.Config.get_ext(for_module, :publish_to_default_circles, [])

    to_feeds =
      Bonfire.Social.Feeds.feed_ids(:notifications, [
        e(thing, :context_id, nil) || e(opts_or_attrs, :attrs, :context_id, nil) ||
          e(opts_or_attrs, :context_id, nil)
      ])

    opts =
      to_options(opts_or_attrs) ++
        [
          boundary: boundary_preset,
          to_circles: to_circles,
          to_feeds: to_feeds,
          for_module: for_module
        ]

    (opts ++
       [
         boundaries_as_set:
           if(module_enabled?(Bonfire.Boundaries),
             do:
               if(checked?,
                 do:
                   Bonfire.Boundaries.do_set_boundaries(
                     opts[:boundaries_caretaker] || creator,
                     thing,
                     opts
                   ),
                 else:
                   Bonfire.Boundaries.set_boundaries(
                     opts[:boundaries_caretaker] || creator,
                     thing,
                     # a named caretaker (eg. a group) is a stand-in for whoever acts, so there is no person to check
                     if(opts[:boundaries_caretaker],
                       do: Keyword.put(opts, :skip_boundary_check, true),
                       else: opts
                     )
                   )
               )
           )
       ])
    |> debug(
      "boundaries set & recipients to include (should include scope, provider, and receiver if any)"
    )
  end

  @doc """
  Resets the preset boundary for an object, if the user may configure it (or with `skip_boundary_check: true` in the options, for callers that have checked already, such as the system or a group's moderators).

  Whatever audience the object has now is replaced. `previous_preset` only counts with a `boundaries_caretaker` (groups), whose other ACLs have to stay.

  ## Examples

      iex> reset_preset_boundary(%User{}, %Object{}, "public", [to_boundaries: "local"], __MODULE__)
      {:ok, %Boundary{}}

  """
  def reset_preset_boundary(
        creator,
        thing,
        previous_preset,
        opts_or_attrs \\ [],
        for_module \\ nil
      ) do
    skip? = is_list(opts_or_attrs) and Keyword.get(opts_or_attrs, :skip_boundary_check) == true

    if skip? or
         Bonfire.Boundaries.Controlleds.may_configure?(creator, thing) do
      do_reset_preset_boundary(creator, thing, previous_preset, opts_or_attrs, for_module)
      |> tap(&if match?({:ok, _}, &1), do: reindex_post(thing))
      |> maybe_purge_circle_members_embed(thing)
    else
      error(thing, "No permission to change the boundary of this")
      {:error, :not_permitted}
    end
  end

  @doc "Moves a post to the search index its current audience calls for, as one narrowed from public would otherwise stay in the public index. Does nothing for other types."
  def reindex_post(thing) do
    with {:ok, %Bonfire.Data.Social.Post{} = post} <-
           Bonfire.Common.Needles.get(uid(thing), skip_boundary_check: true) do
      # with its creator, whose choice to be indexed or not applies, whoever changes the audience
      post = repo().maybe_preload(post, [:post_content, :replied, created: [:creator]])
      maybe_apply(Bonfire.Search, :maybe_index, [post, nil, []], fallback_return: nil)
    end
  end

  # a circle's boundary decides whether guests see its members and their events, so the saved copies of those widgets' embeds go; passes the result through
  defp maybe_purge_circle_members_embed(result, thing) do
    if Bonfire.Common.Types.object_type(thing) == Bonfire.Data.AccessControl.Circle,
      do: Bonfire.Boundaries.Circles.purge_members_embeds()

    result
  end

  defp do_reset_preset_boundary(
         creator,
         thing,
         previous_preset,
         opts_or_attrs,
         for_module
       ) do
    to_boundaries =
      e(opts_or_attrs, :attrs, :to_boundaries, nil) || e(opts_or_attrs, :to_boundaries, nil)

    cond do
      # its text has one of the instance's filtered keywords: it stays with its author, whatever is asked, and its author isn't told. Once the keyword is edited out, they can widen it
      kept_to_author?(thing) ->
        {:ok, :kept_to_author}

      to_boundaries == "private" ->
        # do it here to skip the rest of the logic
        with {num, nil} <- Bonfire.Boundaries.Controlleds.remove_all_acls(thing) do
          {:ok, num}
        end

      true ->
        # debug(thing, "reset boundary of")
        set_opts =
          [
            # a group's ACLs also say who may join and post, so its callers name what to remove
            remove_previous_preset:
              if(e(opts_or_attrs, :boundaries_caretaker, nil),
                do: previous_preset,
                else: :current_audience
              ),
            to_boundaries: to_boundaries,
            to_circles:
              e(opts_or_attrs, :attrs, :to_circles, nil) || e(opts_or_attrs, :to_circles, nil),
            context_id:
              e(thing, :context_id, nil) || e(opts_or_attrs, :attrs, :context_id, nil) ||
                e(opts_or_attrs, :context_id, nil)
          ]
          |> debug("opts")
          # permission has been checked above (or the caller skips), so it is not checked again
          |> do_set_boundaries(
            creator,
            thing,
            ...,
            for_module || object_type_schema(thing) || __MODULE__,
            true
          )

        set_opts[:boundaries_as_set] || error("Boundaries not enabled")
    end
  end

  # its current text against the instance's keywords to hide completely (one only warned about can be widened as usual), read from the database: a loaded `post_content` may be from before an edit (and `thing` may be an id, as the boundary editor passes it)
  defp kept_to_author?(thing) do
    post_content = uid(thing) && repo().get(Bonfire.Data.Social.PostContent, uid(thing))

    Bonfire.Boundaries.BlockKeywords.instance_verdict([
      e(post_content, :html_body, nil),
      e(post_content, :summary, nil),
      e(post_content, :name, nil)
    ]) == :reject
  end

  @doc """
  Casts the object sensitivity on a changeset.

  ## Examples

      iex> cast_sensitivity(%Changeset{}, true)
      %Changeset{}

  """
  def cast_sensitivity(changeset, skip) when skip in [nil, false, "false"] do
    changeset
  end

  def cast_sensitivity(changeset, sensitive?) do
    changeset
    |> Changesets.put_assoc!(:sensitive, %{
      is_sensitive: if(sensitive?, do: true)
    })
  end

  @doc """
  Sets the sensitivity of an existing object.

  ## Examples

      iex> set_sensitivity(%Object{sensitive: %{}}, true)
      {:ok, %Object{}}

  """
  def set_sensitivity(pointer, nil), do: set_sensitivity(pointer, false)

  def set_sensitivity(%{sensitive: _} = pointer, new_sensitive) do
    pointer =
      pointer
      |> repo().preload([:sensitive])

    # Check if sensitivity has actually changed to avoid unnecessary updates
    current_sensitive = e(pointer, :sensitive, :is_sensitive, false)

    if new_sensitive != current_sensitive do
      do_set_sensitivity(pointer, new_sensitive)
    else
      {:ok, pointer}
    end
  end

  @doc "Whether any of these objects (or ids) is marked sensitive, with one `exists?` query on the `Sensitive` mixin rather than loading them. Eg. the groups a post is published in."
  def any_sensitive?(objects_or_ids) do
    case objects_or_ids |> List.wrap() |> Enums.ids() |> Enum.reject(&is_nil/1) do
      [] ->
        false

      ids ->
        repo().exists?(
          from(s in Bonfire.Data.Social.Sensitive, where: s.id in ^ids and s.is_sensitive == true)
        )
    end
  end

  # TODO: also support setting with an ID, or with an object that doesn't have a `sensitive` assoc?
  # def set_sensitivity(pointer, new_sensitive) do
  #   pointer
  #   |> set_sensitivity(new_sensitive)
  # end

  defp do_set_sensitivity(pointer, true) do
    pointer
    |> Changesets.put_assoc(:sensitive, %{
      is_sensitive: true
    })
    |> debug()
    |> repo().update()
  end

  defp do_set_sensitivity(pointer, _) do
    # delete mixin
    pointer
    |> Map.get(:sensitive)
    |> debug()
    |> repo().delete()

    {:ok, pointer |> Map.put(:sensitive, nil)}
  end

  # The group elsewhere REFUSED our moderator's removal from it: its request is refused, and the post put back in the group here in case it was taken out at once (`apply_now:`), by the group boosting it again, only on this instance (the group's own instance decides what it announces, and it refused)
  def ap_receive_activity(
        _rejecter,
        %{data: %{"type" => "Reject"} = reject} = _activity,
        %{local: true, data: %{"type" => "Delete", "object" => removed} = data} = ours
      ) do
    Bonfire.Social.Moderations.refuse_applied(
      ours,
      ActivityPub.Object.get_ap_id(reject["actor"]),
      fn _record ->
        with {:ok, %{pointer_id: post_id}} when is_binary(post_id) <-
               ActivityPub.Object.get_cached(ap_id: ActivityPub.Object.get_ap_id(removed)),
             {:ok, post} <- Bonfire.Common.Needles.get(post_id, skip_boundary_check: true),
             %{} = group <- removed_from_group(data, post_id),
             false <- Bonfire.Social.Boosts.boosted?(group, post) do
          Bonfire.Social.Boosts.boost(group, post,
            skip_federation: true,
            skip_boundary_check: true
          )
        end
      end
    )
  end

  # A moderator's REMOVAL, which the threadiverse sends as a `Delete` of the post (Lemmy with the reason in `summary`: "if summary is present, this is a mod action (Remove in Lemmy terms)"). It takes the post out of the group and nothing more: a group's moderator has no standing to erase someone's post from their own profile, so it never deletes it. `remove_post_from_group/3` checks the moderator's `:mediate` on the group, as an incoming `Lock` does.
  # Told apart from a deletion by its object: the AP layer tombstones what it has VERIFIED as deleted at its origin before handing the `Delete` over, and hands a removal over with the object untouched, since its origin still has it (`Transformer.handle_remote_delete/4`). So whatever the sender marked it with, an object that is not a `Tombstone` here is one that still exists
  def ap_receive_activity(
        creator,
        %{data: %{"type" => "Delete"} = data} = activity,
        %{data: %{"type" => object_type}} = object
      )
      when object_type != "Tombstone" do
    with pointer_id when is_binary(pointer_id) <-
           maybe_apply(
             Bonfire.Federate.ActivityPub.AdapterUtils,
             :pointer_id_from_ap_object,
             [object],
             fallback_return: nil
           ),
         {:ok, post} <- Bonfire.Common.Needles.get(pointer_id, skip_boundary_check: true),
         {:author_delete?, false} <-
           {:author_delete?, deleted_by_signed_author?(creator, activity, pointer_id)},
         %{} = group <- removed_from_group(data, pointer_id) do
      if e(activity, :local, nil) == true do
        # OUR moderator's removal, relayed back by the group elsewhere that applied it (`Categories.remove_post_from_group/4` sent it, pending): that is what takes it out of the group here, if it's still waiting
        Bonfire.Social.Moderations.confirm_applied(
          activity,
          e(activity, :relayed_by, nil),
          fn _record ->
            Bonfire.Social.Boosts.unboost(group, post)
          end
        )
      else
        receive_removal(creator, group, post, activity)
      end
    else
      # the post's own author deleting it, with a signature that says so, while its origin still serves a copy (the AP rows it was made from are pruned): no word from the origin is needed
      {:author_delete?, true} ->
        ap_maybe_delete(
          creator,
          maybe_apply(
            Bonfire.Federate.ActivityPub.AdapterUtils,
            :pointer_id_from_ap_object,
            [object],
            fallback_return: nil
          )
        )

      _ ->
        debug(
          object,
          "a moderator's removal of something we hold in no group, so nothing to remove"
        )

        {:ok, :skip}
    end
  end

  def ap_receive_activity(creator, _activity, object) do
    # TODO: double check for Delete activity type?
    case maybe_apply(
           Bonfire.Federate.ActivityPub.AdapterUtils,
           :pointer_id_from_ap_object,
           [object],
           fallback_return: nil
         ) do
      pointer_id when is_binary(pointer_id) ->
        ap_maybe_delete(creator, pointer_id)

      _e ->
        # We received a Delete for an object we don't have locally, so there's nothing to
        # delete. Skip cleanly rather than returning an error (which the federation Oban
        # worker would retry 3x and log as a federation error). See bonfire-app#1784.
        debug(object, "Delete received for an unknown object, skipping (nothing to delete)")
        {:ok, :skip}
    end
  end

  # The author of the post, vouched for by a signature (their HTTP signature, proof or LD signature) of the delivery: only they can delete it without its origin saying it is gone.
  defp deleted_by_signed_author?(creator, %{data: %{"actor" => actor_id}} = activity, pointer_id)
       when is_binary(actor_id) do
    e(activity, :local, nil) != true and
      e(activity, :authenticated, nil) in [:http_signature, :ld_signature, :integrity_proof] and
      e(activity, :signed_by, nil) == actor_id and
      not is_nil(id(creator)) and id(object_creator(pointer_id)) == id(creator)
  end

  defp deleted_by_signed_author?(_creator, _activity, _pointer_id), do: false

  defp receive_removal(creator, group, post, activity) do
    # refused, it is tried again after re-syncing the group's moderators from its origin, for a moderator added since we last synced them
    case maybe_apply(Bonfire.Classify.Categories, :with_moderators_resynced, [
           group,
           fn ->
             maybe_apply(Bonfire.Classify.Categories, :remove_post_from_group, [
               creator,
               group,
               post
             ])
           end
         ]) do
      {:ok, _} = removed ->
        # a group we host passes it on to its followers (`Incoming`), as Lemmy's communities do
        removed

      # naming a group the post is not in: ignored, with nothing to refuse or pass on
      {:error, :not_in_group} ->
        {:ok, :skip}

      refused ->
        # tells the moderator's instance, so it takes back what it applied (only for a group we host)
        maybe_apply(Bonfire.Federate.ActivityPub.Outgoing, :send_reject, [group, activity],
          fallback_return: nil
        )

        refused
    end
  end

  # The group a removal is from: the one its `audience` names, as Lemmy and we both send it, since a post from a group we only FOLLOW belongs to it through the group's boost and was not published in our mirror of it. Else the group the post was published in. Through `maybe_apply` since groups and AP lookups live in extensions social doesn't depend on
  defp removed_from_group(data, pointer_id) do
    with audience when is_binary(audience) <- ActivityPub.Object.get_ap_id(data["audience"]),
         {:ok, %{} = group} <-
           maybe_apply(
             Bonfire.Federate.ActivityPub.AdapterUtils,
             :get_by_url_ap_id_or_username,
             [audience],
             fallback_return: nil
           ) do
      group
    else
      _ ->
        case maybe_apply(Bonfire.Classify.Categories, :group_of_object, [pointer_id],
               fallback_return: nil
             ) do
          {:ok, _post, %{} = group} -> group
          _ -> nil
        end
    end
  end

  def ap_maybe_delete(_creator, nil) do
    {:ok, :none}
  end

  def ap_maybe_delete(creator, object) do
    debug(creator, "creator")
    debug(object, "object")

    # Authorisation for an INCOMING delete is established by the AP layer (the origin is re-fetched and must report the object gone/Tombstone by `Transformer.check_remote_object_deleted/2`), not by local ACLs: a remote author holds no local `:delete` grant, so a boundarised load silently finds nothing and the delete becomes a no-op (the object survives with no error).
    case delete(object, current_user: creator, skip_boundary_check: true) do
      {:error, :not_found} ->
        # The object couldn't be deleted (e.g. already gone locally). For incoming
        # federation this is a no-op, not an error to retry. See bonfire-app#1784.
        info(object, "Delete received but the object was not found locally, skipping")
        {:ok, :skip}

      other ->
        other
        |> info("ap_maybe_deleted")
    end
  end

  @doc """
  Translates an object's translatable fields to the target language.

  If given an ID, uses `read/2` to load the object (which checks permissions).
  Then finds the context module for the object type and calls its `translate/3` function.

  ## Options
    * `:source_lang` - Optional source language code (auto-detected if not provided)
    * `:format` - `:text` or `:html` (default depends on field)
    * Other options are passed through to the translation adapter

  ## Examples

      iex> translate("post_id_123", "es", current_user: me)
      {:ok, %{name: "Título traducido", html_body: "<p>Contenido traducido</p>"}}

      iex> translate(%Post{}, "fr", source_lang: "en")
      {:ok, %{html_body: "Bonjour le monde"}}

  """
  def translate(object_or_id, target_lang, opts \\ [])

  def translate(object_id, target_lang, opts) when is_binary(object_id) do
    with {:ok, object} <- read(object_id, opts) do
      translate(object, target_lang, opts)
    end
  end

  def translate(%{post_content: %PostContent{} = object}, target_lang, opts),
    do: translate(object, target_lang, opts)

  def translate(%{__struct__: _} = object, target_lang, opts) do
    object_type = Bonfire.Common.Types.object_type(object)

    with context_module when not is_nil(context_module) <-
           Bonfire.Common.ContextModule.maybe_context_module(object_type),
         {:ok, _} = result <-
           Utils.maybe_apply(
             context_module,
             :translate,
             [object, target_lang, opts],
             &translate_apply_error/2
           ) do
      result
    else
      nil ->
        {:error, :not_translatable}

      {:none, _} ->
        {:error, :not_translatable}

      {:error, _} = error ->
        error
    end
  end

  def translate(_, _, _), do: {:error, :invalid_object}

  defp translate_apply_error(error, _args) do
    warn(error, "no translate function match")
    {:none, error}
  end

  @doc """
  Casts the object language (locale) on a changeset, with validation.

  ## Examples

      iex> cast_language(%Changeset{}, "en")
      %Changeset{valid?: true}

      iex> cast_language(%Changeset{}, "xx")
      %Changeset{valid?: false}
  """
  def cast_language(changeset, nil), do: changeset

  def cast_language(changeset, locale) when is_binary(locale) or is_atom(locale) do
    allowed = Bonfire.Common.Localise.known_locales()

    if Types.maybe_to_atom(locale) in allowed do
      Changesets.put_assoc!(changeset, :language, %{locale: locale})
    else
      Ecto.Changeset.add_error(
        changeset,
        :locale,
        l(
          "Sorry, that language code is not supported, please select another or ask the instance operators or app maintainers if they can add it."
        )
      )
    end
  end

  def cast_language(changeset, %{locale: locale}), do: cast_language(changeset, locale)

  defp where_creator_ids(query, ids) do
    verb_ids = Bonfire.Social.Activities.families_verb_ids([:create, :reply])

    query
    # the same `:object_created` binding `Activities.maybe_join_creator/3` uses, so a query that already has it doesn't join it twice
    |> proload(activity: [object: {"object_", [:created]}])
    |> where(
      [activity: activity, object_created: object_created],
      (activity.verb_id in ^verb_ids and activity.subject_id in ^ids) or
        (activity.verb_id not in ^verb_ids and object_created.creator_id in ^ids)
    )
  end

  # the object has a `Created` row of that origin, or (when there are ids) one of those people created it. An object with no `Created` row matches no origin
  defp where_creator_ids_or_origin(query, ids, scope) do
    created_by_origin =
      from(c in Bonfire.Data.Social.Created,
        as: :included_created,
        where: c.id == parent_as(:activity).object_id
      )
      |> Activities.where_origin(scope, :included_created, :creator_id)

    case ids do
      [] ->
        where(query, exists(created_by_origin))

      ids ->
        verb_ids = Bonfire.Social.Activities.families_verb_ids([:create, :reply])

        query
        |> proload(activity: [object: {"object_", [:created]}])
        |> where(
          [activity: activity, object_created: object_created],
          (activity.verb_id in ^verb_ids and activity.subject_id in ^ids) or
            (activity.verb_id not in ^verb_ids and object_created.creator_id in ^ids) or
            exists(created_by_origin)
        )
    end
  end

  defp exclude_creator_ids(query, ids) do
    case Types.uids(ids) do
      [_ | _] = ids ->
        verb_ids = Bonfire.Social.Activities.families_verb_ids([:create, :reply])

        query
        |> proload(activity: [object: {"object_", [:created]}])
        |> where(
          [activity: activity, object_created: object_created],
          not ((activity.verb_id in ^verb_ids and activity.subject_id in ^ids) or
                 (activity.verb_id not in ^verb_ids and
                    coalesce(object_created.creator_id in ^ids, false)))
        )

      _ ->
        query
    end
  end

  defp exclude_creator_origin(query, nil), do: query

  # the object has a `Created` row of that origin (shared with the keep rules, which also probe `Created` and `Peered`). An object with no `Created` row is never excluded
  defp exclude_creator_origin(query, scope) do
    created_by_origin =
      from(c in Bonfire.Data.Social.Created,
        as: :excluded_created,
        where: c.id == parent_as(:activity).object_id
      )
      |> Activities.where_origin(scope, :excluded_created, :creator_id)

    where(query, [activity: activity], not exists(created_by_origin))
  end
end
