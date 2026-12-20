defmodule Bonfire.Social.Likes do
  @moduledoc """
  Mutate, query, and federate likes (indicating appreciation for an activity or object).

  This module provides functionality to manage and query likes, including creating, deleting, and listing likes.
  It also handles federation of likes using ActivityPub.

  Likes are implemented on top of the `Bonfire.Data.Edges.Edge` schema (see `Bonfire.Social.Edges` for shared functions)
  """

  # alias Bonfire.Data.Identity.User
  alias Bonfire.Data.Social.Like
  # alias Bonfire.Data.Social.LikeCount
  # alias Bonfire.Boundaries.Verbs

  alias Bonfire.Social
  alias Bonfire.Social.Activities
  alias Bonfire.Social.Edges
  # alias Bonfire.Social.FeedActivities

  # import Ecto.Query
  # import Bonfire.Social
  use Bonfire.Common.Utils
  use Bonfire.Common.Repo

  @behaviour Bonfire.Common.QueryModule
  @behaviour Bonfire.Common.ContextModule
  def schema_module, do: Like
  def query_module, do: __MODULE__

  @behaviour Bonfire.Federate.ActivityPub.FederationModules
  def federation_module,
    do: [
      "Like",
      "EmojiReact",
      {"Create", "Like"},
      {"Create", "EmojiReact"},
      {"Delete", "EmojiReact"},
      {"Undo", "Like"},
      {"Delete", "Like"}
    ]

  @doc """
  Checks if a user has liked an object.

  ## Parameters

    - user: The user to check.
    - object: The object to check for likes.

  ## Examples

      iex> Bonfire.Social.Likes.liked?(%User{id: "user123"}, %Post{id: "post456"})
      true
  """
  def liked?(%{} = user, object),
    do: Edges.exists?(__MODULE__, user, object, skip_boundary_check: true)

  @doc """
  Retrieves a Like edge between a subject and an object.

  ## Parameters

    - subject: The subject (usually a user) of the Like edge.
    - object: The object that was liked.
    - opts: Additional options for the query (optional).

  ## Examples

      iex> Bonfire.Social.Likes.get(%User{id: "user123"}, %Post{id: "post456"})
      {:ok, %Like{}}

  """
  def get(subject, object, opts \\ []),
    do: Edges.get(__MODULE__, subject, object, opts)

  @doc """
    Similar to `get/3`, but raises an error if the Like edge is not found.
  """
  def get!(subject, object, opts \\ []),
    do: Edges.get!(__MODULE__, subject, object, opts)

  @doc """
  Lists likes created by a specific subject.

  ## Parameters

    - subject: The subject (usually a user) who created the likes.
    - opts: Additional options for the query (optional).

  ## Examples

      iex> Bonfire.Social.Likes.by_liker(%User{id: "user123"})
      [%Like{}, ...]

  """
  def by_liker(subject, opts \\ []) when is_map(subject) or is_binary(subject),
    do:
      (opts ++ [subjects: subject])
      |> query([current_user: subject] ++ List.wrap(opts))
      |> repo().many()

  @doc """
  Lists likes for a specific object.

  ## Parameters

    - object: The object that was liked.
    - opts: Additional options for the query (optional).

  ## Examples

      iex> Bonfire.Social.Likes.by_liked(%Post{id: "post456"})
      [%Like{}, ...]

  """
  def by_liked(object, opts \\ []) when is_map(object) or is_binary(object),
    do: (opts ++ [objects: object]) |> query(opts) |> repo().many()

  @doc """
  Counts likes based on filters or for a specific user-object pair.

  ## Parameters

    - filters: A list of filters to apply when counting likes.
    - opts: Additional options for the query.

  ## Examples

      iex> Bonfire.Social.Likes.count([object: %Post{id: "post456"}])
      5

      iex> Bonfire.Social.Likes.count(%User{id: "user123"}, %Post{id: "post456"})
      1

  """
  def count(filters \\ [], opts \\ [])

  def count(filters, opts) when is_list(filters) and is_list(opts) do
    Edges.count(__MODULE__, filters, opts)
  end

  def count(%{} = user, object) when is_struct(object) or is_binary(object),
    do: Edges.count_for_subject(__MODULE__, user, object, skip_boundary_check: true)

  def count(%{} = object, _), do: Edges.count(:like, object, skip_boundary_check: true)

  @doc """
  Records a like for an object.

  ## Parameters

    - liker: The user creating the like.
    - object: The object to be liked.
    - opts: Additional options for creating the like (optional).

  ## Examples

      iex> Bonfire.Social.Likes.like(%User{id: "user123"}, %Post{id: "post456"})
      {:ok, %Like{}}

  """
  def like(liker, object, opts \\ [])

  def like(%{} = liker, %{} = object, opts) do
    if Bonfire.Boundaries.can?(liker, :like, object) do
      do_like(liker, object, opts)
    else
      # a `Bonfire.Fail` rather than a string, so federation can tell a refusal that a retry won't change (it cancels the job) from an error
      {:error, Bonfire.Fail.fail(:not_permitted, l("to react to this"))}
    end
  end

  def like(%{} = liker, liked, opts) when is_binary(liked) do
    with {:ok, object} <-
           Bonfire.Common.Needles.get(
             liked,
             opts ++
               [
                 current_user: liker,
                 verbs: [:like]
               ]
           ) do
      # debug(liked)
      do_like(liker, object, opts)
    else
      # the load can't say a missing object from one the boundaries hide (both are `:not_found`), and either way the liker can't react to it
      _ ->
        {:error, Bonfire.Fail.fail(:not_permitted, l("to react to this"))}
    end
  end

  def do_like(%{} = liker, %{} = liked, opts \\ []) do
    opts =
      Keyword.merge(opts,
        # TODO: make configurable
        boundary: "mentions",
        # to_circles: [id(object_creator)], # NOTE: commented out to avoid creating per-object ACLs - preset is sufficient
        # no feeds besides the creator's notification, whatever the caller gave
        to_feeds: [],
        # `:see` rather than the `:read` a single load asks for: this only finds the liker's own like, and `:like` can be granted without `:read`
        find_existing: fn -> get(liker, liked, verbs: [:see]) end
      )

    Edges.insert_and_publish(like_schema(opts), liker, :like, liked, opts)
  end

  @doc """
  Removes a like for an object.

  ## Parameters

    - liker: The user removing the like.
    - object: The object to be unliked.
    - opts: Additional options (optional).

  ## Examples

      iex> Bonfire.Social.Likes.unlike(%User{id: "user123"}, %Post{id: "post456"})
      {:ok, nil}

  """
  def unlike(liker, object, opts \\ [])

  def unlike(%{} = liker, %{} = liked, opts) do
    # loaded before it goes, since federating its undo reads who liked what off its edge
    like =
      with {:ok, like} <- get(liker, liked, skip_boundary_check: true),
           do: repo().maybe_preload(like, :edge)

    # delete the Like
    Edges.delete_by_both(liker, Like, liked)
    # delete the like activity & feed entries
    # Note: the like count is automatically decremented by DB triggers
    with {:ok, _} = deleted <- Activities.delete_by_subject_verb_object(liker, :like, liked) do
      # servers the like reached keep counting it until told, by an `Undo{Like}`
      if match?(%Like{}, like) and !opts[:skip_federation],
        do: Social.maybe_federate(liker, :delete, like)

      deleted
    end
  end

  def unlike(%{} = liker, liked, opts) when is_binary(liked) do
    with {:ok, liked} <- Bonfire.Common.Needles.get(liked, opts ++ [current_user: liker]) do
      unlike(liker, liked, opts)
    end
  end

  defp query_base(filters, opts) do
    Edges.query_parent(Like, filters, opts)

    # |> proload(edge: [
    #   # subject: {"liker_", [:profile, :character]},
    #   # object: {"liked_", [:profile, :character, :post_content]}
    #   ])
    # |> query_filter(filters)
  end

  @doc """
  Creates a query for Like edges based on the given filters and options.

  ## Parameters

    - filters: A keyword list of filters to apply to the query.
    - opts: Additional options for the query.

  ## Examples

      iex> filters = [subjects: %User{id: "user123"}]
      iex> opts = [limit: 10]
      iex> Bonfire.Social.Likes.query(filters, opts)
      #Ecto.Query<...>

  """
  def query([my: :likes], opts),
    do: query([subjects: current_user_required!(opts)], opts)

  def query(filters, opts) do
    query_base(filters, opts)
  end

  # FIXME: This was defp
  def list_paginated(filters, opts) do
    query(filters, opts)
    # |> Activities.query_object_preload_activity(:like, :liked_id, opts)
    # |> Activities.as_permitted_for(opts, [:see])
    # |> debug()
    |> repo().many_maybe_paginated(opts[:paginate?], opts)

    # |> Activities.activity_preloads(opts)
  end

  @doc """
  List the current user's likes.

  ## Parameters

    - opts: Additional options for the query.

  ## Examples

      iex> Bonfire.Social.Likes.list_my(current_user: %User{id: "user123"})
      %{edges: [%Like{}, ...], page_info: %{}}

  """
  def list_my(opts) do
    opts = to_options(opts)
    list_by(current_user_required!(opts), Keyword.put(opts, :preload, :object_with_creator))
  end

  @doc """
  Lists likes created by a specific user.

  ## Parameters

    - by_user: The user whose likes to list.
    - opts: Additional options for the query (optional).

  ## Examples

      iex> Bonfire.Social.Likes.list_by(%User{id: "user123"})
      %{edges: [%Like{}, ...], page_info: %{}}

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
  end

  @doc """
  Lists likers of a specific object or objects.

  ## Parameters

    - object: The object or objects to find likers for.
    - opts: Additional options for the query (optional).

  ## Examples

      iex> Bonfire.Social.Likes.list_of(%Post{id: "post456"})
      %{edges: [%Like{}, ...], page_info: %{}}

  """
  def list_of(object, opts \\ [])
      when is_binary(object) or is_list(object) or is_map(object) do
    opts = to_options(opts)

    list_paginated(
      Edges.filters_from_opts(opts) |> Map.put(:objects, object),
      Keyword.put_new(opts, :preload, :subject)
    )
  end

  # the schema to insert the like with: a reaction's like holds the emoji's (or the media's) id as its `table_id`
  defp like_schema(opts), do: like_schema(opts[:reaction_emoji], opts[:reaction_media])

  defp like_schema(emoji_id, _) when is_binary(emoji_id) do
    {Like, Types.uid!(emoji_id)}
  end

  defp like_schema({emoji, meta}, _) when is_binary(emoji) and emoji != "" do
    # TODO put in separate Virtual instead so they can be reused:
    with {:ok, emoji} <-
           get_or_create_emoji(emoji, meta)
           |> debug() do
      {Like, Types.uid!(emoji)}
    else
      e ->
        error(e)
        like_schema(nil, nil)
    end
  end

  defp like_schema(_, media_id) when is_binary(media_id) do
    {Like, media_id}
  end

  defp like_schema(_, _) do
    Like
  end

  def get_or_create_emoji(emoji, meta) do
    # TODO: put somewhere reusable 
    Bonfire.Data.Social.Emoji.changeset(%{})
    |> Ecto.Changeset.cast(%{extra_info: %{summary: emoji, info: meta}}, [])
    |> Needle.Changesets.cast_assoc(:extra_info,
      with: &Bonfire.Data.Identity.ExtraInfo.changeset/2
    )
    |> debug("cssss")
    |> repo().insert()
  end

  @doc """
  Publishes an ActivityPub activity for a like.

  ## Parameters

    - subject: The subject of the like activity.
    - verb: The verb of the activity (:delete or other).
    - like: The like object.

  ## Examples

      iex> Bonfire.Social.Likes.ap_publish_activity(%User{id: "user123"}, :create, %Like{})
      {:ok, %ActivityPub.Object{}}

  """
  def ap_publish_activity(subject, :delete, like) do
    with {:ok, liker} <-
           ActivityPub.Actor.get_cached(pointer: subject || like.edge.subject_id),
         {:ok, object} <-
           maybe_apply(
             Bonfire.Federate.ActivityPub.AdapterUtils,
             :ap_object_for_federation,
             [e(like.edge, :object, nil) || like.edge.object_id],
             fallback_return: {:error, :not_found}
           ) do
      # only the liker's own instance can undo their like, so an incoming `Undo` isn't sent back out as them; `== false` because `local` is nil on a tombstoned actor
      if liker.local == false,
        do: {:ignore, "Not our like to undo, so nothing to federate"},
        else: ActivityPub.unlike(%{actor: liker, object: object})
    else
      {:error, :not_found} ->
        :ignore

      e ->
        error(e)
    end
  end

  def ap_publish_activity(subject, _verb, like) do
    like = repo().maybe_preload(like, :edge)

    with {:ok, liker} <-
           ActivityPub.Actor.get_cached(pointer: subject || like.edge.subject_id),
         {:ok, object} <-
           maybe_apply(
             Bonfire.Federate.ActivityPub.AdapterUtils,
             :ap_object_for_federation,
             [e(like.edge, :object, nil) || like.edge.object_id],
             fallback_return: {:error, :not_found}
           ) do
      ActivityPub.like(%{actor: liker, object: object, pointer: uid(like)})
    else
      {:error, :not_found} ->
        :ignore

      e ->
        error(e)
    end
  end

  @doc """
  Receives and processes an ActivityPub like activity.

  ## Parameters

    - liker: The user performing the like action.
    - activity: The ActivityPub activity data.
    - object: The object being liked.

  ## Examples

      iex> activity = %{data: %{"type" => "Like"}}
      iex> object = %ActivityPub.Object{}
      iex> Bonfire.Social.Likes.ap_receive_activity(%User{id: "user123"}, activity, object)
      {:ok, %Like{}}

  """
  def ap_receive_activity(
        liker,
        %{data: %{"type" => "Like"}} = _activity,
        object
      ) do
    debug(object, "Like object")

    with {:ok, pointable} <-
           maybe_apply(
             Bonfire.Federate.ActivityPub.AdapterUtils,
             :return_pointable,
             [object, [current_user: liker, verbs: [:like]]],
             fallback_return: {:error, :not_found}
           )
           |> debug("returned pointable"),
         {:ok, _} = done <- like(liker, pointable, local: false) do
      done
    end
  end

  # TODO: also support custom emoji
  def ap_receive_activity(
        liker,
        %{data: %{"type" => "EmojiReact", "content" => emoji}} = _activity,
        object
      )
      when is_binary(emoji) do
    maybe_apply(
      Bonfire.Federate.ActivityPub.AdapterUtils,
      :return_pointable,
      [object, [current_user: liker, verbs: [:like]]],
      fallback_return: {:error, :not_found}
    )
    ~> like(liker, ...,
      local: false,
      reaction_emoji: {emoji, %{label: emoji}}
    )
  end

  def ap_receive_activity(
        liker,
        %{data: %{"type" => "Undo"}} = _activity,
        %{data: %{"object" => liked_object}} = _object
      ) do
    with {:ok, pointable} <-
           maybe_apply(
             Bonfire.Federate.ActivityPub.AdapterUtils,
             :undone_pointable,
             [liker, liked_object, :like],
             fallback_return: {:error, :not_found}
           ),
         # the `Undo` being applied IS the federated one (from another server, or posted by a local actor through C2S), so applying it sends nothing more as the liker, though a group we host still passes it on (`Incoming`)
         {:ok, _} = done <-
           unlike(liker, pointable, skip_boundary_check: true, skip_federation: true) do
      done
    end
  end
end
