defmodule Bonfire.Social.Threads do
  @moduledoc """
  Handle mutating and querying discussion threads and replies.

  Provides functionality for managing threaded discussions, including creating replies, querying threads, and handling participants.

  It is the context module for `Bonfire.Data.Social.Replied` which contains these fields:
  - id: object
  - reply_to: what object or activity are we replying to
  - thread: what discussion thread we're in, if any (usually same as the ID of the original object that started the thread)
  - direct_replies_count: number of direct replies to this object (automatically counted and updated)
  - nested_replies_count: number of nested replies to this object and any replies to it (automatically aggregated, counted and updated)
  - total_replies_count: direct replies + nested replies (automatically summed)
  - path: breadcrumbs leading from the `reply_to` all the way to the original object that started the thread. Powered by `EctoMaterializedPath`.
  """

  use Arrows
  use Bonfire.Common.Utils

  use Bonfire.Common.Repo,
    schema: Replied,
    searchable_fields: [:id, :thread_id, :reply_to_id],
    sortable_fields: [:id]

  import Bonfire.Boundaries.Queries

  alias Bonfire.Data.Social.Replied
  alias Bonfire.Data.ActivityPub.Peered
  alias Bonfire.Data.Social.Pin

  alias Bonfire.Social.Activities
  alias Bonfire.Social.FeedActivities

  alias Bonfire.Boundaries.Verbs
  alias Needle.Changesets
  alias Needle.Pointer
  # alias Needle.ULID
  alias Bonfire.Data.Social.Seen
  alias Bonfire.Data.Edges.Edge

  @behaviour Bonfire.Common.ContextModule
  @behaviour Bonfire.Common.QueryModule
  def schema_module, do: Replied
  def query_module, do: __MODULE__

  def base_query, do: from(Replied, as: :replied)

  @doc """
  Where a post is shown within its thread, as feeds link it: `/discussion/<thread id>/reply/<level>/<id>` for a reply, the level being how many posts are above it, and the post's own page for the start of a thread or anything not in one.

  `replied` is the post's thread info, when it is loaded somewhere other than on the post (on its activity, say).
  """
  def permalink(object, replied \\ nil) do
    # TODO: use only the boundary-filtered `replied.thread` (falling back to the post's own page, which redirects into the thread for whoever can read its root): the raw `thread_id` column puts a private root's id in the links of a reply others can see (feeds without the thread loaded, notification links)
    replied = replied || e(object, :replied, nil)
    thread_id = e(replied, :thread_id, nil) || id(e(replied, :thread, nil))
    object_id = id(object)

    if thread_id && thread_id != object_id do
      case length(e(replied, :path, nil) || []) do
        0 -> "/discussion/#{thread_id}/reply/#{object_id}"
        level -> "/discussion/#{thread_id}/reply/#{level}/#{object_id}"
      end
    else
      # never loads anything itself, so a list of these is no N+1: callers pass the object as they loaded it
      Bonfire.Common.URIs.path(object)
    end
  end

  @doc """
  Casts a changeset with reply_to and threading info.

  If it's not a reply or the user is not permitted to reply to the thing, a new thread will be created.

  ## Parameters

  - `changeset`: The changeset to be updated
  - `attrs`: Attributes for the reply
  - `user`: The user creating the reply
  - `_preset_or_custom_boundary`: Boundary setting (currently unused)

  ## Examples

      iex> cast(changeset, %{reply_to_id: "123"}, user, nil)
      %Ecto.Changeset{}
  """
  # def cast(changeset, attrs, user, "public"), do: cast_replied(changeset, attrs, user)
  # def cast(changeset, attrs, user, _), do: start_new_thread(changeset)
  def cast(changeset, attrs, user, _preset_or_custom_boundary),
    do: cast_replied(changeset, attrs, user)

  defp cast_replied(changeset, attrs, user) do
    debug(attrs, "cast_replied attrs and user")
    # TODO: dedup with function in Threaded act
    custom_thread = find_thread(attrs, user)

    case find_reply_to(attrs, user) do
      {:ok, %{replied: %{thread_id: thread_id, thread: %{}}} = reply_to} ->
        thread_id = uid(custom_thread) || thread_id

        debug(
          reply_to,
          "threading under the reply_to's thread (or using custom thread if specified): #{thread_id}, with reply_to"
        )

        make_threaded(changeset, thread_id, reply_to)

      # |> debug("cs with replied")
      {:ok, %{replied: %{thread_id: thread_id}} = reply_to}
      when is_binary(thread_id) ->
        thread_id = uid(custom_thread) || reply_to.id

        debug(
          thread_id,
          "we're permitted to reply to the thing, but not the thread root, so use either custom thread or use the thing we're replying to as new thread"
        )

        make_threaded(changeset, thread_id, reply_to)

      {:ok, %{} = reply_to} ->
        # debug(reply_to)
        thread_id = uid(custom_thread) || reply_to.id

        debug(
          thread_id,
          "parent has no thread, creating one (or using custom thread if specified)"
        )

        replied_attrs = %{id: reply_to.id, thread_id: reply_to.id}
        # pretend the replied already exists, because it will in a moment
        replied = Changesets.set_state(struct(Replied, replied_attrs), :loaded)
        reply_to = Map.put(reply_to, :replied, replied)

        changeset
        |> Changeset.prepare_changes(&create_parent_replied(&1, replied, replied_attrs))
        |> make_threaded(thread_id, reply_to)

      # |> put_in([:changes, :replied, :data, :reply_to, :replied], replied) # FIXME?
      nil ->
        if custom_thread do
          debug(custom_thread, "adding under thread but not as a reply")

          Changesets.put_assoc(changeset, :replied, %{thread_id: uid(custom_thread)})
        else
          debug("no valid reply_to_id or thread_id specified, starting new thread")

          start_new_thread(changeset)
        end
    end
    |> debug("changeset with replied")
  end

  @doc """
  Finds the object being replied to.

  ## Parameters

  - `attrs`: Attributes containing reply information
  - `user`: The user attempting to reply

  ## Returns

  - `{:ok, reply}` if the reply object is found and the user has permission
  - `{:error, reason}` otherwise, where reason may be `:not_found` or `:not_permitted`

  ## Examples

      iex> find_reply_to(%{reply_to_id: "123"}, user)
      {:ok, %{id: "123", ...}}
  """
  def find_reply_to(attrs, user) do
    attrs
    |> debug("attrs")
    |> find_reply_id()
    |> debug("reply_id")
    |> maybe_replyable(user, attrs)
    |> debug("maybe_replyable")
  end

  @doc """
  Finds the thread for a reply.

  ## Parameters

  - `attrs`: Attributes containing thread information
  - `user`: The user attempting to access the thread

  ## Examples

      iex> find_thread(%{thread_id: "456"}, user)
      {:ok, %{id: "456", ...}}
  """
  # old; not sure this is what forks will look like when we implement thread forking
  def find_thread(attrs, user) do
    find_thread_id(attrs)
    |> maybe_replyable(user, attrs)
  end

  defp maybe_replyable(id, user, attrs) do
    if is_binary(id) and id != "" do
      case load_replyable(user, id) do
        %{replied: %{thread_id: thread_id}} = reply
        when is_binary(thread_id) and thread_id != id ->
          # Also check if user can reply to the thread root, unless it is a placeholder, which has no boundary of its own (see `placeholder/1`)
          if Bonfire.Boundaries.can?(user, :reply, thread_id) or
               not is_nil(placeholder(thread_id)) do
            {:ok, reply}
          else
            debug(attrs || thread_id, "reply not permitted on thread")

            reply_not_permitted!()
          end

        %{} = reply ->
          {:ok, reply}

        _ ->
          case placeholder(id) do
            %{} = placeholder ->
              if may_reply_in_placeholder_thread?(user, placeholder) do
                {:ok, placeholder}
              else
                debug(attrs || id, "reply not permitted in the thread the placeholder stands in")

                reply_not_permitted!()
              end

            nil ->
              debug(attrs || id, "reply not permitted on reply_to")

              reply_not_permitted!()
          end
      end
    else
      nil
    end
  end

  # A post known by its URL but not fetched yet, standing in its thread (`Bonfire.Federate.ActivityPub.AdapterUtils.get_or_create_placeholder/1`): a soft-deleted pointer that still has its `Peered`, which a deleted post loses. Replied to without a boundary check, as it has no boundary of its own: whether a reply is welcome is its remote author's server's call, and there is nothing in it to leak.
  # With its thread loaded, so a reply takes the branch of `cast_replied/3` that keeps the thread rather than starting one at it
  defp placeholder(id) do
    from(p in Pointer,
      join: peered in assoc(p, :peered),
      left_join: replied in Replied,
      on: replied.id == p.id,
      left_join: thread_peered in Peered,
      on: thread_peered.id == replied.thread_id,
      where: p.id == ^id and not is_nil(p.deleted_at),
      select: {replied, thread_peered}
    )
    |> repo().all()
    |> case do
      [] ->
        nil

      [{replied, thread_peered}] ->
        replied =
          replied ||
            Changesets.set_state(%Replied{id: id, thread_id: id, path: []}, :loaded)

        %{
          id: id,
          replied: Map.put(replied, :thread, %{id: replied.thread_id, peered: thread_peered})
        }
    end
  end

  # A placeholder has no boundary of its own, but under an opener we host (`place_placeholder/2`) a reply to it joins that opener's thread, so it needs what replying there needs. That opener is named by the sender of the reply (its `context`) or is the thread of a placeholder a user replied to, so it is checked here, where a reply to the opener itself would be. Under a remote opener, or none, whether a reply is welcome stays its author's server's call
  defp may_reply_in_placeholder_thread?(
         user,
         %{id: id, replied: %{thread_id: thread_id, thread: thread}}
       ) do
    thread_id == id or not Bonfire.Social.is_local?(thread) or
      Bonfire.Boundaries.can?(user, :reply, thread_id)
  end

  defp may_reply_in_placeholder_thread?(_user, _placeholder), do: true

  @doc """
  Where a placeholder (`placeholder/1`) stands in its thread: under the thread's opener when we hold it, as the post it stands for is somewhere below it, otherwise as the opener of a thread of its own. Its own parent isn't known, so it is no one's reply.
  """
  def place_placeholder(id, opener_id \\ nil) do
    repo().insert_all(
      Replied,
      [%{id: id, thread_id: opener_id || id, path: if(opener_id, do: [opener_id], else: [])}],
      on_conflict: :nothing
    )
  end

  @doc "Takes away where a placeholder stood (`place_placeholder/2`), before the post it stands for is created under its id with a `Replied` of its own. The replies under it keep pointing at it."
  def unplace_placeholder(id) do
    from(r in Replied, where: r.id == ^id) |> repo().delete_all()
  end

  @doc """
  A placeholder's post has arrived, created under its id (`Bonfire.Federate.ActivityPub.Incoming`): the replies that were waiting under it already point at it, so only what depends on where the post itself landed is put right. Its reply counts, as its `Replied` is new, and the `thread_id` and `path` of everything under it, which follow where it landed rather than where its placeholder stood.
  """
  def placeholder_filled(id) do
    with %Replied{} = replied <- repo().get(Replied, id) do
      repo().transact_with(fn ->
        # what is above it in each path below it is replaced by its own path
        from(r in Replied,
          where: fragment("? @> ?", r.path, type(^[id], {:array, Needle.ULID})),
          update: [
            set: [
              thread_id: ^replied.thread_id,
              path:
                fragment(
                  "? || (?)[array_position(?, ?):]",
                  type(^replied.path, {:array, Needle.ULID}),
                  r.path,
                  r.path,
                  type(^id, Needle.ULID)
                )
            ]
          ]
        )
        |> repo().update_all([])

        recount_replies(id)
        {:ok, id}
      end)
    end
  end

  # what the `Replied` trigger counts for `id`, over the rows there are now: a direct reply, and every other row in its thread or below it in a path
  defp recount_replies(id) do
    direct = from(r in Replied, where: r.reply_to_id == ^id) |> repo().aggregate(:count)

    nested =
      from(r in Replied,
        where:
          r.id != ^id and (is_nil(r.reply_to_id) or r.reply_to_id != ^id) and
            (r.thread_id == ^id or fragment("? = ANY(?)", type(^id, Needle.ULID), r.path))
      )
      |> repo().aggregate(:count)

    from(r in Replied, where: r.id == ^id)
    |> repo().update_all(set: [direct_replies_count: direct, nested_replies_count: nested])
  end

  defp reply_not_permitted! do
    if !Config.get([__MODULE__, :start_new_thread_if_reply_not_allowed], false) do
      raise Bonfire.Fail, :not_permitted
    end

    nil
  end

  @doc """
  Initializes a parent replied record.

  ## Parameters

  - `replied_attrs`: Attributes for the replied record

  ## Examples

      iex> init_parent_replied(%{id: "789", thread_id: "456"})
      {:ok, %Replied{}}
  """
  # TODO: can we do this in the transaction?
  def init_parent_replied(replied_attrs) do
    repo().insert(replied_attrs, on_conflict: :nothing)
  end

  @doc """
  Creates a parent replied record within a changeset.

  ## Parameters

  - `changeset` or `object`: The changeset to update
  - `replied`: The replied struct
  - `replied_attrs`: Attributes for the replied record

  ## Examples

      iex> create_parent_replied(changeset, %Replied{}, %{id: "789", thread_id: "456"})
      %Ecto.Changeset{}
  """
  def create_parent_replied(%Changeset{} = changeset, replied, replied_attrs) do
    changeset.repo.insert_all(Replied, [replied_attrs], on_conflict: :nothing)

    Changesets.update_data(changeset, &Map.put(&1, :replied, replied))
  end

  def create_parent_replied(object, replied, replied_attrs) do
    Changeset.cast(object, %{}, [])
    |> create_parent_replied(replied, replied_attrs)
  end

  defp start_new_thread(%Changeset{} = changeset) do
    Needle.Changesets.get_field(changeset, :id)
    |> Changesets.put_assoc(changeset, :replied, %{
      reply_to_id: nil,
      thread_id: ...
    })
  end

  defp start_new_thread(object) do
    # TODO: support threading non-changesets
    id(object)
    |> Changesets.put_assoc(Changeset.cast(object, %{}, []), :replied, %{
      reply_to_id: nil,
      thread_id: ...
    })
  end

  defp make_threaded(%Changeset{} = changeset, thread, reply_to) do
    Changesets.put_assoc(
      changeset,
      :replied,
      make_child_of(reply_to, %{thread_id: uid(thread), reply_to: reply_to})
    )
  end

  defp make_threaded(object, thread, reply_to) do
    Changeset.cast(object, %{}, [])
    |> make_threaded(thread, reply_to)
  end

  @doc """
  Moves the replies that reached us before `parent` under it, now that it has arrived.

  A federated reply whose parent we could not fetch starts a thread of its own (see `cast_replied/3`). Once the parent arrives (its `ap_object` is linked to it), each such reply, found by its AP `inReplyTo`, becomes a reply to `parent` in `parent`'s thread, and the replies under it move along. The `Replied` trigger recounts the replies as the rows move. A reply whose author may not reply to `parent` stays a thread of its own, as it would have if the two had arrived in order.

  Returns `{:ok, ids}` of the replies moved.
  """
  def adopt_orphaned_replies(parent, ap_object)

  def adopt_orphaned_replies(%{id: parent_id} = parent, %{data: %{"id" => ap_id}})
      when is_binary(ap_id) do
    # TODO: the replies moved here are not filed into `parent`'s group, as `maybe_publish_in/3` only runs when a reply is created
    # TODO: if `parent` and a reply are received at the same moment, this can run before the reply is linked to its AP object, and the reply stays a thread of its own
    case orphaned_replies(ap_id, parent_id) do
      [] ->
        {:ok, []}

      orphans ->
        {adoptable, refused} =
          Enum.split_with(orphans, fn {_id, creator_id} ->
            Bonfire.Boundaries.can?(creator_id, :reply, parent)
          end)

        if refused != [],
          do:
            warn(refused, "not permitted to reply to #{parent_id}, so left as their own threads")

        %{path: parent_path} = parent_replied = parent_replied(parent_id)
        thread_id = parent_replied.thread_id || parent_id
        path = (parent_path || []) ++ [parent_id]
        ids = Enum.map(adoptable, &elem(&1, 0))

        repo().transact_with(fn ->
          Enum.each(ids, &move_thread_under(&1, parent_id, thread_id, path))
          {:ok, ids}
        end)
        |> debug("adopted orphaned replies")
    end
  end

  def adopt_orphaned_replies(_parent, _ap_object), do: {:ok, []}

  # `{id, creator_id}` of the objects that reply to `ap_id` over ActivityPub but started threads of their own
  defp orphaned_replies(ap_id, parent_id) do
    ActivityPub.Queries.replies(%{"id" => ap_id}, [])
    |> join(:inner, [o], r in Replied, on: r.id == o.pointer_id)
    |> join(:left, [o, r], c in Bonfire.Data.Social.Created, on: c.id == r.id)
    |> where([o, r], is_nil(r.reply_to_id) and r.id != ^parent_id)
    |> select([o, r, c], {r.id, c.creator_id})
    |> repo().all()
  end

  defp parent_replied(parent_id) do
    repo().get(Replied, parent_id) ||
      (
        replied_attrs = %{id: parent_id, thread_id: parent_id}
        init_parent_replied(struct(Replied, replied_attrs))
        struct(Replied, Map.put(replied_attrs, :path, []))
      )
  end

  # `id` was the opener of its own thread, so the path of every reply under it starts with `id`
  defp move_thread_under(id, parent_id, thread_id, path) do
    from(r in Replied, where: r.id == ^id)
    |> repo().update_all(set: [reply_to_id: parent_id, thread_id: thread_id, path: path])

    from(r in Replied,
      where: fragment("? @> ?", r.path, type(^[id], {:array, Needle.ULID})),
      update: [
        set: [
          thread_id: ^thread_id,
          path: fragment("? || ?", type(^path, {:array, Needle.ULID}), r.path)
        ]
      ]
    )
    |> repo().update_all([])
  end

  defp make_child_of(%{id: id, replied: %{path: path}}, attrs) when is_list(path) do
    make_child_of(%{id: id, path: path}, attrs)
  end

  defp make_child_of(%{id: id, path: path}, attrs) when is_list(path) do
    #  Reimplementation of a function from EctoMaterializedPath to work with our nested changesets
    (path ++ [id])
    |> Map.put(attrs, :path, ...)
    |> debug()
  end

  defp make_child_of(%{id: id}, attrs) do
    #  Reimplementation of a function from EctoMaterializedPath to work with our nested changesets
    [id]
    |> Map.put(attrs, :path, ...)
    |> debug()
  end

  # defp do_cast_replied(changeset, attrs) do
  #   # debug(attrs)
  #   changeset
  #   |> Changeset.cast(%{replied: attrs}, [])
  #   # |> debug()
  #   |> Changeset.cast_assoc(:replied, with: &changeset_casted/2)
  # end

  # defp changeset_casted(cs \\ %Replied{}, attrs) do
  #   # debug(attrs)
  #   changeset(cs, attrs)
  #   |> Changeset.cast(Map.put(attrs, :replying_to, attrs[:reply_to]), [:replying_to]) # ugly hack to pass the data along so it can be used by Acls.cast and Feeds.target_feeds
  # end

  def changeset(replied \\ %Replied{}, %{} = attrs) do
    Replied.changeset(replied, attrs)
  end

  defp find_reply_id(%{reply_to_id: id}), do: Enums.id(id)
  defp find_reply_id(%{reply_to: %{reply_to_id: id}}), do: Enums.id(id)
  defp find_reply_id(%{reply_to: attrs_or_object}), do: Enums.id(attrs_or_object)
  # defp find_reply_id(%{thread_id: id}) when is_binary(id) and id != "", do: id
  # defp find_reply_id(attrs_or_object), do: Enums.id(attrs_or_object)
  defp find_reply_id(_), do: nil

  defp find_thread_id(%{thread_id: id}), do: Enums.id(id)
  defp find_thread_id(%{reply_to: attrs}), do: find_thread_id(attrs)
  defp find_thread_id(_), do: nil

  # loads a reply, but only if you are allowed to reply to it.
  defp load_replyable(user, id) do
    exclude_pointables =
      [Bonfire.Classify.Category]
      |> Bonfire.Common.Types.table_types()

    from(p in Pointer,
      as: :main_object,
      where: p.id == ^id and p.table_id not in ^exclude_pointables
    )
    # load the reply_to's Replied and in particular its thread and that creator.
    |> proload(replied: [thread: {"thread_", [created: [creator: [:character, :peered]]]}])
    # load the reply_to fully enough for `ActivityLive.prepare_reply_to` — this struct rides
    # along on the created activity and is what the live-pushed feed item renders as the
    # parent preview (Ecto won't re-preload the already-loaded assoc at push time)
    |> proload([:post_content])
    |> proload(created: {"parent_", [creator: [:character, :peered, profile: :icon]]})
    |> boundarise(main_object.id, verbs: [:reply], current_user: user)
    # |> boundarise(thread.id, verbs: [:reply], current_user: user) # FIMXE: including this fails when parent has no thread_id
    |> repo().one()
  end

  # defp create(attrs) do
  #   repo().put(changeset(attrs))
  # end

  @doc """
  Reads a thread by its ID.

  ## Parameters

  - `object_id`: The ID of the object to read
  - `opts`: should contain `current_user` to check for read permissions

  ## Returns

  - `{:ok, object}` if the object is found and readable
  - `{:error, reason}` otherwise

  ## Examples

      iex> read("123", current_user: me)
      {:ok, %{id: "123", ...}}
  """
  def read(object_id, opts) when is_binary(object_id) do
    with {:ok, object} <-
           base_query()
           |> query_filter(id: object_id)
           |> Activities.read(opts) do
      {:ok, object}
    end
  end

  @doc "Returns the stored total number of direct and nested replies for a thread."
  def count_replies(thread_id) when is_binary(thread_id) do
    base_query()
    |> query_filter(id: thread_id)
    |> select([replied: replied], replied.total_replies_count)
    |> repo().one()
    |> case do
      count when is_integer(count) -> count
      _ -> 0
    end
  end

  def count_replies(_), do: 0

  # Try to find the thread_id for a comment
  def fetch_thread_id(comment_id, _opts \\ []) do
    base_query()
    |> query_filter(id: comment_id)
    |> select([c], c.thread_id)
    # |> debug()
    |> repo().one()
  end

  @doc "The ids of everything in the thread that a post or message belongs to, itself included. Does not check boundaries, so only use it to narrow down something the user may already access."
  def ids_in_same_thread(id) when is_binary(id) do
    thread_id = fetch_thread_id(id) || id

    ids =
      filter(:in_thread, thread_id, base_query())
      |> select([replied: replied], replied.id)
      |> repo().many()

    # the start of a thread may have no `Replied` row
    Enum.uniq([thread_id | ids])
  end

  def determine_thread_path(comment_id, _opts \\ [])
  def determine_thread_path(%{path: path}, _opts) when is_list(path), do: path

  def determine_thread_path(comment_id, _opts) when is_binary(comment_id) do
    if Types.is_uid?(comment_id) do
      base_query()
      |> query_filter(id: comment_id)
      |> select([c], c.path)
      # |> debug("fetching_thread_path")
      |> repo().one()
    end

    # |> debug()
  end

  def thread_ancestors_path(reply, opts \\ []) do
    (determine_thread_path(reply, opts) || []) ++
      [
        Enums.id(reply)
      ]
  end

  @doc "Whether `reply` is in the thread of `post`: a reply to it, in the thread it opens, or anywhere below it (its `Replied.path`). One `exists?` query, not boundarised."
  def thread_contains?(post, reply, _opts \\ []) do
    with post_id when is_binary(post_id) <- uid(post),
         reply_id when is_binary(reply_id) <- uid(reply) do
      from(r in Replied,
        where:
          r.id == ^reply_id and
            (r.reply_to_id == ^post_id or r.thread_id == ^post_id or
               fragment("? @> ?", r.path, type(^[post_id], {:array, Needle.ULID})))
      )
      |> repo().exists?()
    else
      _ -> false
    end
  end

  @doc "Runs `action` as the `current_user` in `opts` through `Bonfire.Federate.ActivityPub.Nomad`: `:thread_contains?` as `thread_contains?/3` does, for the posts we hold at the two URIs (never fetched: what we never received is in no thread of ours), or through the Mastodon API of a user from elsewhere with a token for it (`mastodon_api_token`)."
  def nomad(:thread_contains? = action, post_uri, reply_uri, opts),
    do:
      maybe_apply(
        Bonfire.Federate.ActivityPub.Nomad,
        :run,
        [
          action,
          [post_uri, reply_uri, opts],
          [
            local: fn post_uri, reply_uri, opts ->
              adapter_utils = maybe_module(Bonfire.Federate.ActivityPub.AdapterUtils)

              thread_contains?(
                adapter_utils && adapter_utils.get_pointer_id_by_ap_id(post_uri),
                adapter_utils && adapter_utils.get_pointer_id_by_ap_id(reply_uri),
                opts
              )
            end,
            mastodon_api: action
          ]
        ],
        fallback_return: {:error, :not_found}
      )

  @doc "A query of the ids of the creators of `post` and of every post up its thread (its `Replied.path`). Not boundarised: for a caller that composes it."
  def query_creator_ids_in_reply_path(post) do
    post_id = uid(post)

    # two branches, each reading `Created` by its primary key: a single `id = post OR id = ANY(path)` can't use the index, so it scanned the whole table
    ancestors =
      from(created in Bonfire.Data.Social.Created,
        join: replied in Replied,
        on:
          replied.id == type(^post_id, Needle.ULID) and
            fragment("? = ANY(?)", created.id, replied.path),
        select: created.creator_id
      )

    from(created in Bonfire.Data.Social.Created,
      where: created.id == type(^post_id, Needle.ULID),
      select: created.creator_id
    )
    |> union_all(^ancestors)
  end

  def compute_include_path_ids(reply, opts \\ []) do
    level = Types.maybe_to_integer(opts[:level], nil)

    if !level or level > (opts[:max_depth] || Settings.get(:thread_default_max_depth, 3, opts)) do
      thread_ancestors_path(reply)
    end || Enums.id(reply)
  end

  @doc """
  Batch-loads participants for multiple threads in a single query,
  returning a map of `%{thread_id => [participant_subjects]}`.
  """
  def list_participants_for_threads(edges, opts \\ []) do
    :telemetry.span(
      [:bonfire, :threads, :list_participants_for_threads],
      %{edge_count: length(edges)},
      fn -> {do_list_participants_for_threads(edges, opts), %{}} end
    )
  end

  defp do_list_participants_for_threads(edges, opts) do
    opts = to_options(opts)
    # A sane global bound on how many participants to load for the visible threads.
    # Display capping (e.g. show top 5) is done at render time — we keep the full
    # (bounded) list in memory so the UI can reveal the rest without another query.
    fetch_limit = opts[:limit] || 50
    exclude_table_ids = default_exclude_table_ids()
    participant_verb_ids = participant_verb_ids()

    all_thread_ids =
      Enum.flat_map(edges, fn %{activity: activity} ->
        thread_id = e(activity, :replied, :thread_id, nil)

        if thread_id do
          [
            thread_id,
            id(e(activity, :object_id, nil) || e(activity, :object, nil)),
            id(activity)
          ]
          |> Enum.reject(&is_nil/1)
        else
          []
        end
      end)
      |> Enum.uniq()

    exclude_subject_ids = opts[:exclude_subject_ids] || []

    # Build a map of thread_id => [activity subjects from edges].
    # Only include subjects from create/reply activities, so that boosters,
    # likers, etc. are not listed as thread participants.
    edge_subjects_by_thread =
      edges
      |> Enum.filter(&(e(&1, :activity, :verb_id, nil) in participant_verb_ids))
      |> Enum.group_by(
        &e(&1, :activity, :replied, :thread_id, nil),
        &e(&1, :activity, :subject, nil)
      )
      |> Map.new(fn {k, subjects} ->
        {k, Enum.reject(subjects, &(id(&1) in exclude_subject_ids))}
      end)

    # Build a map of thread_id => [tagged users from edges] (DM recipients).
    # Filter to user-like tags only (those with a `:character`), so quoted posts
    # and similar non-user tag targets are not listed as participants.
    edge_tags_by_thread =
      if opts[:include_tags] == false do
        %{}
      else
        edges
        |> Enum.flat_map(fn %{activity: activity} ->
          thread_id = e(activity, :replied, :thread_id, nil)

          if thread_id do
            e(activity, :object, :tags, [])
            |> Enum.filter(&user_tag?/1)
            |> Enum.reject(
              &(e(&1, :table_id, nil) in exclude_table_ids or id(&1) in exclude_subject_ids)
            )
            |> Enum.map(&{thread_id, &1})
          else
            []
          end
        end)
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      end

    fetched_by_thread =
      if all_thread_ids != [] do
        fetch_participants_for_threads(all_thread_ids,
          current_user: current_user(opts),
          limit: fetch_limit,
          exclude_table_ids: exclude_table_ids,
          exclude_subject_ids: opts[:exclude_subject_ids] || [],
          skip_boundary_check: opts[:skip_boundary_check]
        )
        |> Enum.group_by(
          &e(&1, :thread_id, nil),
          &e(&1, :activity, :subject, nil)
        )
      else
        %{}
      end

    # Merge all participant sources once, then dedup — keep the FULL (bounded) list per
    # thread; display capping happens at render time (see `participants_split/2`).
    Map.merge(fetched_by_thread, edge_subjects_by_thread, fn _, a, b -> a ++ b end)
    |> Map.merge(edge_tags_by_thread, fn _, a, b -> a ++ b end)
    |> Map.new(fn {thread_id, participants} ->
      {thread_id,
       participants
       |> filter_empty([])
       |> Enum.uniq_by(&(e(&1, :character, :id, nil) || id(&1)))}
    end)
  end

  @doc "Joins participant display names with ` & ` (used for thread titles and search)."
  def participants_names(participants, joiner \\ " & ")

  def participants_names(participants, joiner) when is_list(participants) do
    participants
    |> Enum.map(fn p ->
      e(p, :profile, :name, nil) || e(p, :character, :username, nil) || l("someone")
    end)
    |> Enum.join(joiner)
  end

  def participants_names(_, _), do: ""

  @doc """
  Lists participants of a thread or individual object.

  ## Parameters

  - `activity_or_object`: The activity or object to list participants for
  - `thread_or_object_id`: Optional thread or object ID
  - `opts`: Additional options

  ## Examples

      iex> list_participants(activity, "thread_123", limit: 10)
      [%{id: "user1", ...}, %{id: "user2", ...}]
  """
  def list_participants(activity_or_object, thread_or_object_id \\ nil, opts \\ []) do
    opts = to_options(opts)
    current_user = current_user(opts)
    limit = opts[:limit] || 500

    exclude_table_ids = default_exclude_table_ids()

    activity_or_object =
      Activities.activity_preloads(
        activity_or_object,
        [:with_subject, :with_reply_to, :tags],
        opts
      )
      |> debug("activity_or_object to find participants for")

    thread_or_object_id =
      if thread_or_object_id == :skip do
        nil
      else
        thread_or_object_id || e(activity_or_object, :replied, :thread_id, nil)
      end

    # Participants already known from preloaded data — exclude from DB query.
    user_tags =
      (e(activity_or_object, :tags, []) ++ e(activity_or_object, :activity, :tags, []))
      |> Enum.filter(&user_tag?/1)

    verb_id =
      e(activity_or_object, :verb_id, nil) ||
        e(activity_or_object, :activity, :verb_id, nil)

    subject_if_participant =
      if is_nil(verb_id) or verb_id in participant_verb_ids(),
        do: e(activity_or_object, :subject, nil)

    already_known =
      [
        subject_if_participant,
        e(activity_or_object, :created, :creator, nil),
        e(activity_or_object, :object, :created, :creator, nil),
        e(activity_or_object, :replied, :reply_to, :created, :creator, nil),
        e(activity_or_object, :reply_to, :created, :creator, nil),
        e(activity_or_object, :object, :replied, :reply_to, :created, :creator, nil),
        e(activity_or_object, :object, :reply_to, :created, :creator, nil)
      ] ++ user_tags

    known_ids =
      already_known
      |> Enum.map(&id/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    fetched =
      if(thread_or_object_id,
        do:
          fetch_participants(
            [
              id(e(activity_or_object, :object_id, nil) || e(activity_or_object, :object, nil)),
              id(activity_or_object),
              thread_or_object_id
            ],
            limit: limit,
            current_user: current_user,
            exclude_table_ids: exclude_table_ids,
            exclude_subject_ids: known_ids
          ),
        else: []
      )

    (fetched ++ already_known)
    |> filter_empty([])
    |> Enum.reject(&(e(&1, :table_id, nil) in exclude_table_ids))
    |> Enum.uniq_by(&(e(&1, :character, :id, nil) || id(&1)))
    |> Enum.take(limit)

    # |> debug("participants")
  end

  defp default_exclude_table_ids do
    [Bonfire.Tag.Hashtag, Bonfire.Classify.Category]
    |> Bonfire.Common.Types.table_types()
  end

  # A tag is treated as a user (mention/recipient) when it has a `:character`
  # association — same heuristic used by `Bonfire.Social.Tags.tags_quote/1`.
  defp user_tag?(tag), do: not is_nil(e(tag, :character, nil))

  defp participant_verb_ids,
    do: Bonfire.Social.Activities.families_verb_ids([:create, :reply])

  @doc "Counts the distinct people who posted in each permitted thread."
  def count_participants_for_threads(thread_ids, opts \\ [])

  def count_participants_for_threads(thread_ids, opts)
      when is_binary(thread_ids) or (is_list(thread_ids) and thread_ids != []) do
    opts = to_options(opts)
    exclude_table_ids = default_exclude_table_ids()

    thread_ids
    |> List.wrap()
    |> thread_activities_query()
    |> reusable_join(:inner, [activity: activity], subject in Pointer,
      as: :subject,
      on: activity.subject_id == subject.id
    )
    |> where([subject: subject], subject.table_id not in ^exclude_table_ids)
    |> Activities.as_permitted_for(opts)
    |> Ecto.Query.exclude(:select)
    |> Ecto.Query.exclude(:preload)
    |> Ecto.Query.exclude(:order_by)
    |> Ecto.Query.exclude(:distinct)
    |> group_by([replied: replied], replied.thread_id)
    |> select(
      [replied: replied, activity: activity],
      {replied.thread_id, count(activity.subject_id, :distinct)}
    )
    |> repo().many()
    |> Map.new()
  end

  def count_participants_for_threads(_, _), do: %{}

  defp thread_activities_query(thread_ids) do
    verb_ids = participant_verb_ids()

    base_query()
    |> reusable_join(:inner, [root], assoc(root, :activity), as: :activity)
    |> then(&filter(:in_thread, List.wrap(thread_ids), &1))
    |> where([activity: activity], activity.verb_id in ^verb_ids)
  end

  defp fetch_participants_for_threads(thread_ids, opts)
       when is_binary(thread_ids) or
              (is_list(thread_ids) and thread_ids != []) do
    exclude_table_ids = opts[:exclude_table_ids] || []
    exclude_subject_ids = opts[:exclude_subject_ids] || []
    limit = opts[:limit] || 50

    distinct_participants =
      thread_activities_query(thread_ids)
      |> then(fn query ->
        if exclude_subject_ids != [] do
          where(query, [activity: activity], activity.subject_id not in ^exclude_subject_ids)
        else
          query
        end
      end)
      |> reusable_join(:inner, [activity: activity], subject in Pointer,
        as: :subject,
        on: activity.subject_id == subject.id
      )
      |> then(fn query ->
        if exclude_table_ids != [] do
          where(query, [subject: subject], subject.table_id not in ^exclude_table_ids)
        else
          query
        end
      end)
      |> Activities.as_permitted_for(opts)
      |> Ecto.Query.exclude(:select)
      |> Ecto.Query.exclude(:preload)
      |> Ecto.Query.exclude(:order_by)
      |> Ecto.Query.exclude(:distinct)
      |> distinct(
        [replied: replied, activity: activity],
        asc: replied.thread_id,
        asc: activity.subject_id
      )
      |> order_by(
        [replied: replied, activity: activity],
        asc: replied.thread_id,
        asc: activity.subject_id,
        desc: activity.id
      )
      |> select([replied: replied, activity: activity], %{
        replied_id: replied.id,
        thread_id: replied.thread_id,
        activity_id: activity.id
      })

    ranked_participants =
      from participant in subquery(distinct_participants),
        select: %{
          replied_id: participant.replied_id,
          thread_id: participant.thread_id,
          participant_rank:
            over(row_number(),
              partition_by: participant.thread_id,
              order_by: [desc: participant.activity_id]
            )
        }

    limited_participants =
      from participant in subquery(ranked_participants),
        where: participant.participant_rank <= ^limit,
        select: %{
          replied_id: participant.replied_id,
          thread_id: participant.thread_id,
          participant_rank: participant.participant_rank
        }

    base_query()
    |> join(:inner, [replied], participant in subquery(limited_participants),
      as: :participant,
      on: participant.replied_id == replied.id
    )
    |> reusable_join(:inner, [replied], activity in assoc(replied, :activity), as: :activity)
    |> proload(activity: [subject: [profile: :icon, character: [:peered]]])
    |> order_by(
      [participant: participant],
      asc: participant.thread_id,
      asc: participant.participant_rank
    )
    |> repo().many()
  end

  defp fetch_participants_for_threads(_, _), do: []

  # List unique subjects who posted in a thread, with character and profile preloaded.
  # defp fetch_participants(thread_id, opts)

  defp fetch_participants(thread_ids, opts)
       when is_binary(thread_ids) or
              (is_list(thread_ids) and thread_ids != []) do
    exclude_table_ids = opts[:exclude_table_ids] || []
    exclude_subject_ids = opts[:exclude_subject_ids] || []
    limit = opts[:limit] || 500

    rows =
      thread_activities_query(thread_ids)
      |> then(fn q ->
        if exclude_subject_ids != [],
          do: where(q, [activity: activity], activity.subject_id not in ^exclude_subject_ids),
          else: q
      end)
      |> Ecto.Query.exclude(:distinct)
      |> distinct([activity: activity], desc: activity.subject_id)
      # `character.peered` for participant locality (is_local? in message thread list)
      |> proload(activity: [subject: [profile: :icon, character: [:peered]]])
      |> then(fn q ->
        if exclude_table_ids != [],
          do:
            where(
              q,
              [subject: subject],
              is_nil(subject.id) or subject.table_id not in ^exclude_table_ids
            ),
          else: q
      end)
      |> Activities.as_permitted_for(opts)
      |> limit(^limit)
      |> repo().many()

    Enum.map(rows, &e(&1, :activity, :subject, nil))
  end

  # TODO: never used, the only caller passes a non-empty list
  # defp fetch_participants(_, _), do: []

  @doc """
  Counts participants in a thread.

  ## Parameters

  - `thread_id`: The ID of the thread
  - `opts`: Additional options, should contain `current_user` to check for permission

  ## Examples

      iex> count_participants("thread_123")
      5
  """
  def count_participants(thread_id, opts \\ [])

  def count_participants(thread_id, opts)
      when is_binary(thread_id) or
             (is_list(thread_id) and thread_id != []) do
    FeedActivities.count_subjects(
      [in_thread: {thread_id, &filter/3}],
      opts ++ [query: q_subjects()]
    )
  end

  def count_participants(_, _), do: []

  @doc """
  Returns a map of `%{subject_id => reply_count}` for all participants in a thread.
  """
  def reply_counts_per_subject(thread_id, _opts \\ [])

  def reply_counts_per_subject(thread_id, _opts)
      when is_binary(thread_id) or
             (is_list(thread_id) and thread_id != []) do
    thread_activities_query(thread_id)
    |> group_by([activity: activity], activity.subject_id)
    |> select([activity: activity], {activity.subject_id, count(activity.id)})
    |> repo().many()
    |> Map.new()
  end

  def reply_counts_per_subject(_, _), do: %{}

  # @doc "Count boosts/likes/etc of all items a thread"
  # def count_edges(thread_id, type \\ Bonfire.Social.Boosts, opts \\ [])
  # def count_edges(thread_id, type_context, opts)
  #     when is_binary(thread_id) or
  #            (is_list(thread_id) and (thread_id) !=[]) do

  #   type_context.count(
  #     [in_thread: {thread_id, &filter/3}],
  #     opts
  #   )
  # end
  # def count_edges(_, _, _), do: []

  defp q_subjects(opts \\ []) do
    exclude_table_ids = opts[:exclude_table_ids] || []
    exclude_subject_ids = opts[:exclude_subject_ids] || []
    skip_preload_for_subject_ids = opts[:skip_preload_for_subject_ids] || []

    q_by_verb(opts)
    |> reusable_join(:left, [activity: activity], subject in Needle.Pointer,
      as: :subject,
      on:
        activity.subject_id not in ^skip_preload_for_subject_ids and
          activity.subject_id == subject.id
    )
    |> then(fn q ->
      if exclude_subject_ids != [],
        do: where(q, [activity: activity], activity.subject_id not in ^exclude_subject_ids),
        else: q
    end)
    |> where(
      [subject: subject],
      is_nil(subject.id) or subject.table_id not in ^exclude_table_ids
    )
    |> proload(activity: [:subject])
    |> Ecto.Query.exclude(:distinct)
    |> distinct([activity: activity],
      desc: activity.subject_id
    )
  end

  defp q_by_verb(opts) do
    do_q_by_verb(opts[:query] || base_query(), opts[:verb] || [:create, :reply])
  end

  defp do_q_by_verb(query, verbs) do
    verb_ids =
      verbs
      |> List.wrap()
      |> Enum.map(&Verbs.get_id!(&1))

    query
    |> proload(:activity)
    |> where(
      [activity: activity],
      activity.verb_id in ^verb_ids
    )
  end

  @doc """
  Filters query results for threads.


  ## Examples

      iex> filter(:in_thread, "thread_123", query)
      %Ecto.Query{}

      iex> filter(:distinct, :threads, query)
  """
  def filter(:in_thread, thread_id, query) when not is_list(thread_id),
    do: filter(:in_thread, [thread_id], query)

  def filter(:in_thread, thread_ids, query) do
    query
    |> where(
      [replied: replied],
      replied.thread_id in ^thread_ids or
        replied.id in ^thread_ids or
        replied.reply_to_id in ^thread_ids
    )
  end

  # Keeps the latest entry of each thread (DISTINCT ON thread_id, newest id first) and selects its `thread_id` onto the row: a conversation list showing each thread's newest message (`Bonfire.Messages.list/3` with `latest_in_threads: true`, which passes it as `distinct: {:threads, &Threads.filter/3}`). Feeds that keep each thread's root or earliest entry and order by latest activity use `distinct_by_thread/1` + `order_by_latest_activity/1` instead.
  # TODO: merge with `distinct_by_thread/1` as `distinct_by_thread(query, keep: :latest | :root_or_earliest)` sharing the joins and DISTINCT ON, with this clause calling it with `keep: :latest`. That means keying Messages on `COALESCE(replied.thread_id, activity.object_id, activity.id)` like feeds, so a message without a `replied` row is its own thread instead of sharing the NULL group; add a Messages test for that case first.
  def filter(:distinct, :threads, query) do
    query
    |> reusable_join(:left, [root], assoc(root, :activity), as: :activity)
    |> reusable_join(:left, [activity: activity], assoc(activity, :replied), as: :replied)
    |> Ecto.Query.exclude(:distinct)
    |> distinct([replied: replied], desc: replied.thread_id)
    |> order_by([root], desc: root.id)
    |> select([root, replied: replied], %{root | thread_id: replied.thread_id})
  end

  # Parked: no callers in any form (direct, `&Threads.re_order_using_subquery/2` capture, or opts). They re-sort the output of `filter(:distinct, :threads, query)`, which `Bonfire.Messages` instead orders through its own paginated outer query.
  # @doc "re-order distinct threads after DISTINCT ON ordered them by thread_id - Note: this results in (Ecto.QueryError) cannot preload associations in subquery in query"
  # #
  # def re_order_using_subquery(query, _opts) do
  #   from(all in subquery(query),
  #     # select: %{all | thread_id: all.thread_id},
  #     order_by: [desc: all.id]
  #   )
  # end

  # @doc "re-order distinct threads after DISTINCT ON ordered them by thread_id - Note: does not support pagination"
  # def maybe_re_order_result(%{edges: list} = result, opts) do
  #   if opts[:latest_in_threads],
  #     do: Map.put(result, :edges, Enum.sort_by(list, fn i -> i.id end, :desc)),
  #     else: result
  # end

  @doc """
  Keeps one entry per thread in an activity query (needs the `:activity` binding): the thread root's own entry when the root is in the query, otherwise the earliest entry, so a thread whose root predates the feed (e.g. a discussion older than the group it was later continued in) is represented by its first reply. Order the result with `order_by_latest_activity/1`, usually after wrapping it in a subquery.
  """
  def distinct_by_thread(query) do
    query
    |> FeedActivities.maybe_preload_replied()
    # a pre-existing order_by (e.g. on a custom query) would take precedence over the representative-picking order below, making DISTINCT ON pick an arbitrary entry per thread
    |> Ecto.Query.exclude(:order_by)
    |> distinct(
      [activity: activity, replied: replied],
      fragment("COALESCE(?, ?, ?)", replied.thread_id, activity.object_id, activity.id)
    )
    |> order_by(
      [activity: activity, replied: replied],
      # false sorts before true, so thread-root entries win over replies, then earliest entry
      asc: not (is_nil(replied.id) or replied.thread_id == activity.object_id),
      asc: activity.id
    )
  end

  @doc """
  Orders a query of one entry per thread (see `distinct_by_thread/1`) by each thread's latest activity, newest first, and selects that sort key onto Pointer rows so `latest_activity_pagination_opts/0` can build the cursor from it.
  """
  def order_by_latest_activity(query) do
    query
    |> join_latest_activity()
    |> order_by([latest_reply: lr], desc: lr.last_activity_id)
    |> maybe_select_last_activity_id()
  end

  @doc """
  Thread-aware time window: keeps entries whose thread has activity within the last `time_limit` days, counting its latest reply and the entry itself (a fresh boost of an old object counts), so an old thread with recent replies stays in. A `time_limit` of 0 or nil applies no window.
  """
  def query_maybe_time_limit_by_latest_activity(query, time_limit) do
    case Types.maybe_to_integer(time_limit, 0) do
      x_days when is_integer(x_days) and x_days > 0 ->
        limit_pointer = Bonfire.Social.Objects.ulid_for_x_days_ago(x_days)

        query
        |> join_latest_activity()
        |> where([latest_reply: lr], lr.last_activity_id > ^limit_pointer)

      _ ->
        query
    end
  end

  @doc """
  Keyset pagination opts matching `order_by_latest_activity/1`: by the thread's latest activity, then the entry's own id as tie-breaker. The cursor uses the same key as the ORDER BY so the next page continues where this one ended, including when an old thread holds the newest activity.
  """
  def latest_activity_pagination_opts do
    [
      cursor_fields: [{{:latest_reply, :last_activity_id}, :desc}, {:id, :desc}],
      fetch_cursor_value_fun: &fetch_latest_activity_cursor_value/2
    ]
  end

  defp fetch_latest_activity_cursor_value(
         %{thread_last_activity_id: id},
         {:latest_reply, :last_activity_id}
       ),
       do: id

  defp fetch_latest_activity_cursor_value(record, field),
    do: Activities.fetch_cursor_value_fun(record, field)

  defp join_latest_activity(%{aliases: %{latest_reply: _}} = query), do: query

  defp join_latest_activity(query) do
    query
    |> FeedActivities.maybe_preload_replied()
    |> join(
      :left_lateral,
      [],
      # keyed on the THREAD (not the entry's own object) so threads represented by a reply — root not in this query — still match their latest reply
      lr in subquery(latest_activity_subquery()),
      on: true,
      as: :latest_reply
    )
  end

  # Latest activity of the current row's thread only (used as a LATERAL join): one index probe per candidate on `replied.thread_id`, so the cost follows the query's size rather than the instance's, and Postgres can plan the join as one row per candidate. GREATEST also counts the entry itself (e.g. a fresh boost of an old post) as thread activity; it ignores NULLs (no replies) and activity.id is never NULL. Returned as a column so it can be both the sort key and the pagination cursor field.
  defp latest_activity_subquery do
    from(r in Replied,
      where:
        r.thread_id ==
          fragment(
            "COALESCE(?, ?)",
            parent_as(:replied).thread_id,
            parent_as(:activity).object_id
          ) and r.id != r.thread_id,
      # Ecto lets a lateral subquery's select reach only the parent's `from` binding, so the entry's id comes from `:main_object` (a Pointer or FeedPublish, both keyed by the activity id) rather than `:activity`
      select: %{
        last_activity_id:
          type(fragment("GREATEST(max(?), ?)", r.id, parent_as(:main_object).id), r.id)
      }
    )
  end

  # only Pointer-rooted queries (the ones thread-grouped feeds build) have the virtual field to receive it
  defp maybe_select_last_activity_id(%{from: %{source: {_, Pointer}}} = query) do
    select_merge(query, [latest_reply: lr], %{thread_last_activity_id: lr.last_activity_id})
  end

  defp maybe_select_last_activity_id(query), do: query

  @doc """
  Lists replies in a thread.

  ## Parameters

  - `thread`: The thread or thread ID
  - `opts`: Additional options

  ## Examples

      iex> list_replies("thread_123", limit: 10)
      %{edges: [%{id: "reply1", ...}, %{id: "reply2", ...}]}
  """
  def list_replies(thread_or_comment, opts \\ [])

  def list_replies(%{thread_id: thread_id}, opts),
    do: list_replies(thread_id, opts)

  def list_replies(%{id: thread_or_comment_id}, opts),
    do: list_replies(thread_or_comment_id, opts)

  def list_replies(thread_or_comment_id, opts) when is_binary(thread_or_comment_id) do
    opts =
      opts
      |> to_options()
      |> Keyword.put(:thread_id, thread_or_comment_id)
      |> with_thread_order_default()

    paginate_base = opts[:paginate] || opts
    paginate_base = if is_map(paginate_base), do: Enum.to_list(paginate_base), else: paginate_base

    paginate_opts =
      paginate_base ++ Activities.order_pagination_opts(opts[:sort_by], opts[:sort_order])

    # `opts[:root_limit]` asks for more than the default first page, eg. as many as a reader had loaded before reconnecting
    root_limit = max(opts[:root_limit] || 0, Config.get(:thread_default_root_reply_limit, 15))
    hard_limit = Config.get(:thread_pagination_hard_limit, 50)
    total_replies = opts[:total_replies_count]
    cache_key = "thread_small:#{thread_or_comment_id}"

    cond do
      opts[:thread_mode] == :flat ->
        list_flat_replies(
          thread_or_comment_id,
          with_flat_limit(paginate_opts, opts[:root_limit]),
          opts
        )
        |> do_list_replies_postload(opts)

      (is_integer(total_replies) and total_replies <= hard_limit) or
          (is_nil(total_replies) and Bonfire.Common.Cache.get!(cache_key) == true) ->
        # known-small — single query is safe, skip two-step overhead
        list_nested_replies(thread_or_comment_id, opts)

      true ->
        # Paginate visible branch representatives, including children of hidden roots. Permalink ancestors are loaded separately so they cannot consume the root page.
        root_paginate_opts =
          paginate_opts |> Keyword.delete(:paginate) |> Keyword.put(:limit, root_limit)

        root_page =
          query_branch_roots(thread_or_comment_id, opts)
          |> repo().many_paginated(root_paginate_opts)

        root_ids =
          root_page.edges
          |> Enum.map(fn reply -> Enum.at(reply.path || [], 1) || reply.id end)
          |> Enum.uniq()
          |> Enum.reject(&is_nil/1)

        debug(root_page.edges |> Enum.map(& &1.id), "root_page edge ids")
        debug(root_ids, "root_ids (binary)")
        debug(root_page.page_info, "root_page page_info")

        result =
          if root_ids == [] do
            root_page
          else
            deeper_nodes =
              query([thread_id: thread_or_comment_id], opts)
              |> Replied.where_root_in(root_ids)
              |> debug("deeper_nodes query")
              |> repo().many()
              |> debug("deeper_nodes results")

            # A visible descendant representing a hidden root also appears in the branch query; deduplicate to avoid repeated component IDs.
            %{
              root_page
              | edges: (root_page.edges ++ deeper_nodes) |> Enum.uniq_by(& &1.id)
            }
          end

        # A terminal continuation page says nothing about the size of the whole thread.
        if is_nil(paginate_opts[:after]) and is_nil(paginate_opts[:before]) and
             is_nil(e(result, :page_info, :end_cursor, nil)) and
             length(result.edges) <= hard_limit and
             (is_nil(total_replies) or total_replies <= hard_limit),
           do: Bonfire.Common.Cache.put(cache_key, true)

        do_list_replies_postload(result, opts)
    end
  end

  # a flat thread has no branches, so the limit counts every reply
  defp with_flat_limit(paginate_opts, limit) when is_integer(limit),
    do: Keyword.put(paginate_opts, :limit, limit)

  defp with_flat_limit(paginate_opts, _), do: paginate_opts

  # A thread with no order chosen reads oldest first, which is what "Thread order" promises in the UI.
  # A chosen order is kept, and so are metric sorts (replies, likes, boosts, trending), whose own default stays :desc in arrange_opts.
  defp with_thread_order_default(opts) do
    if is_nil(opts[:sort_by]) and opts[:sort_order] not in [:asc, :desc],
      do: Keyword.put(opts, :sort_order, :asc),
      else: opts
  end

  defp query_branch_roots(thread_id, opts) do
    branch_opts = Keyword.delete(opts, :include_path_ids)
    branch_query = query([thread_id: thread_id], branch_opts)

    representatives =
      branch_query
      |> Ecto.Query.exclude(:preload)
      |> Ecto.Query.exclude(:order_by)
      |> distinct([replied], fragment("COALESCE((?)[2], ?)", replied.path, replied.id))
      |> order_by([replied], asc: fragment("cardinality(?)", replied.path), asc: replied.id)
      |> select([replied], replied.id)

    branch_query
    |> where([replied], replied.id in subquery(representatives))
  end

  defp load_reply_ancestors(result, opts, checked_ids \\ MapSet.new()) do
    opts = with_reply_preloads(opts)

    if opts[:thread_mode] == :flat do
      result
    else
      replies = result.edges
      root_id = opts[:thread_id]
      present_ids = MapSet.new(replies, & &1.id)

      ancestor_ids =
        replies
        |> collect_missing_reply_ancestors(root_id)
        |> Map.keys()

      missing_ids =
        (ancestor_ids ++ List.wrap(opts[:include_path_ids]))
        |> Enum.reject(
          &(&1 == root_id or MapSet.member?(present_ids, &1) or MapSet.member?(checked_ids, &1))
        )
        |> Enum.uniq()

      ancestors =
        if missing_ids == [] do
          []
        else
          # only of this thread, as `include_path_ids` may come from a link naming any reply
          root_path = [Bonfire.Common.Needles.id_binary(root_id)]

          from(replied in Replied,
            where:
              replied.id in ^missing_ids and
                (fragment("? @> ?", replied.path, ^root_path) or replied.thread_id == ^root_id)
          )
          |> query_extras(opts)
          |> repo().many()
        end

      if ancestors == [] do
        result
      else
        # A permalink may supply only the target ID; its freshly loaded path reveals the remaining ancestors. Keep the original page cursors.
        load_reply_ancestors(
          %{result | edges: insert_ancestors(replies, ancestors)},
          Keyword.delete(opts, :include_path_ids),
          MapSet.union(checked_ids, MapSet.new(missing_ids))
        )
      end
    end
  end

  defp do_list_replies_postload(result, opts) do
    result
    |> load_reply_ancestors(opts)
    # preload these after so we can get more than 1
    |> repo().maybe_preload(
      # FIXME: this should happen via `Activities.activity_preloads`
      [activity: Activities.maybe_with_labelled()],
      opts |> Keyword.put_new(:follow_pointers, false)
    )
    |> then(fn result ->
      case opts[:postload] do
        postloads when is_list(postloads) and postloads != [] ->
          Activities.activity_preloads(result, postloads, opts)

        true ->
          Activities.activity_preloads(result, [], opts)

        _ ->
          result
      end
    end)
    |> Bonfire.Social.after_many(opts)
  end

  @doc """
  Paginates replies directly, rather than selecting branches first. Readable ancestors are fetched separately and may increase the returned page size; continuation cursors still refer to the original reply query.
  """
  def list_nested_replies(thread_or_comment, opts \\ [])

  def list_nested_replies(%{thread_id: thread_id}, opts),
    do: list_nested_replies(thread_id, opts)

  def list_nested_replies(%{id: thread_or_comment_id}, opts),
    do: list_nested_replies(thread_or_comment_id, opts)

  def list_nested_replies(thread_or_comment_id, opts) when is_binary(thread_or_comment_id) do
    opts = opts |> to_options() |> Keyword.put(:thread_id, thread_or_comment_id)

    query([thread_id: thread_or_comment_id], opts)
    |> debug("quuuery")
    |> repo().many_paginated(
      maybe_set_high_limit(opts[:paginate] || opts, opts[:thread_mode]) ++
        Activities.order_pagination_opts(opts[:sort_by], opts[:sort_order])
    )
    |> do_list_replies_postload(opts)
  end

  def list_flat_replies(thread_or_comment_id, paginate_opts, opts)
      when is_binary(thread_or_comment_id) do
    query([thread_id: thread_or_comment_id], opts)
    |> repo().many_paginated(paginate_opts)
  end

  defp maybe_set_high_limit(opts, :flat), do: opts

  defp maybe_set_high_limit(opts, _nested),
    do:
      opts
      |> Keyword.put_new(
        :limit,
        Config.declare_and_get(
          [
            category: :interface,
            name: l("Maximum number of items to query in lists"),
            description:
              l(
                "Please note that a high limit may be desired in order to properly display nested threads"
              ),
            scopes: [:instance],
            access: [read: :edit],
            type: :integer,
            min: 1
          ],
          [:pagination_hard_max_limit],
          500
        )
        |> debug()
      )

  @doc """
  Builds a query for thread replies.

  ## Parameters

  - `filter`: Filter criteria (e.g., `[thread_id: "123"]`)
  - `opts`: Additional query options

  ## Examples

      iex> query([thread_id: "123"], preload: [:posts])
      %Ecto.Query{}
  """
  def query([thread_id: thread_id], opts) do
    opts =
      to_options(opts)
      # |> Keyword.put_new(:thread_id, thread_id)
      |> Keyword.put_new_lazy(:max_depth, fn ->
        Settings.get(:thread_default_max_depth, 3, opts)
      end)
      |> with_reply_preloads()

    # |> debug("thread opts")

    %Replied{id: Bonfire.Common.Needles.id_binary(thread_id)}
    # TODO: change the order of the or_where to make the DB check the thread_id before the path
    #  uses EctoMaterializedPath
    |> Replied.descendants()
    |> or_where(
      #  add any comments that don't have a path for some reason
      [replied],
      replied.thread_id == ^thread_id or replied.reply_to_id == ^thread_id
    )
    |> maybe_max_depth(opts[:max_depth], opts[:include_path_ids], opts[:include_descendants_of])
    |> maybe_with_pins(thread_id, opts)
    |> where([replied], replied.id != ^thread_id)

    # |> debug("Thread nested query")
  end

  def query(filters, opts) do
    base_query()
    |> query_extras(opts ++ [verbs: [:see]])
    |> query_filter(filters)

    # |> maybe_filter(filters, opts)
    # |> debug("Thread filtered query")
  end

  # def maybe_filter(query, filters, opts) do
  #   query
  #   |> query_maybe_exclude_replies(opts[:replied_preload_fun] || (& &1), filters)
  #   |> query_maybe_only_replies(opts[:replied_preload_fun] || (& &1), filters)
  # end

  # NOTE: replaced by filtering by :reply verb
  # def query_maybe_exclude_replies(query, preload_fun \\ & &1, opts) do
  #   if e(opts, :exclude_replies, nil) do
  #     #  or e(opts, :object_types, nil) == Bonfire.Data.Social.Post do
  #     query
  #     |> preload_fun.()
  #     |> where(
  #       [replied: replied],
  #       is_nil(replied.reply_to_id)
  #     )
  #     # |> debug("exclude_replies")
  #   else
  #     query
  #   end
  # end
  # def query_maybe_only_replies(query, preload_fun \\ & &1, opts) do
  #   if e(opts, :only_replies, nil) do
  #     # or e(opts, :object_types, nil) == "discussions" do
  #     query
  #     |> preload_fun.()
  #     |> where(
  #       [replied: replied],
  #       not is_nil(replied.reply_to_id)
  #     )
  #     # |> debug("exclude_replies")
  #   else
  #     query
  #   end
  # end

  defp with_reply_preloads(opts) do
    Keyword.put_new_lazy(opts, :preload, fn ->
      if(opts[:thread_mode] == :flat, do: [:posts_with_reply_to], else: [:posts]) ++
        if opts[:showing_within] == :messages, do: [:with_seen], else: []
    end)
  end

  defp query_extras(query, opts) do
    query
    |> Activities.query_object_preload_create_activity(opts)
    |> Activities.as_permitted_for(opts, opts[:verbs] || [:see])
    |> query_order(opts[:sort_by], opts[:sort_order], opts[:with_pins])
  end

  def maybe_with_pins(query, thread_id, opts) do
    if Extend.module_enabled?(Bonfire.Social.Pins) or
         Extend.module_enabled?(Bonfire.Social.Answers) do
      pin_table_id = Bonfire.Common.Types.table_id(Pin)
      # pinned_query = from p in Edge, where: p.subject_id == ^thread_id
      # and p.table_id == ^pin_table_id

      query
      |> join(:left, [replied], pinned in Edge,
        as: :pinned,
        on:
          replied.id == pinned.object_id and pinned.subject_id == ^thread_id and
            pinned.table_id == ^pin_table_id
      )
      |> proload(:pinned)
      # |> preload(pinned: ^pinned_query)
      |> query_extras(opts ++ [with_pins: true])
    else
      query
      |> query_extras(opts)
    end
  end

  #   defp query_order(query, :latest_reply, sort_order, _with_pins?) do
  #     #  query = query
  #     #   |> select([replied], %{
  #     #  replied | path_depth: fragment("array_upper(?, 1) as path_depth", replied.path)
  #     #})
  #     if sort_order == :asc do
  #       order_by(
  #         query,
  #         [replied],
  #         fragment(
  #         "?[3] ASC NULLS FIRST, ?[2] ASC NULLS FIRST, ?[1] ASC NULLS FIRST, ? ASC",
  #           #"(array_reverse(?)) ASC, ? ASC",
  #           replied.path,
  #           replied.path,
  #           replied.path,
  #           replied.id
  #         )
  #       )
  #     else
  #       order_by(
  #         query,
  #         [replied],
  #         fragment(
  #         "? DESC, (array_reverse(?))[0] DESC NULLS LAST, (array_reverse(?))[1] DESC NULLS LAST, (array_reverse(?))[2] DESC NULLS LAST",
  #         #"?[3] DESC NULLS FIRST, ?[2] DESC NULLS FIRST, ?[1] DESC NULLS FIRST, ? DESC",
  #           replied.id,
  #           replied.path,
  #           replied.path,
  #           replied.path
  #         )
  #       )
  #     end
  #   end

  defp query_order(%{aliases: %{replied: _}} = query, sort_by, sort_order, with_pins?) do
    Activities.query_order(query, sort_by, sort_order, :id, with_pins?)
  end

  defp query_order(query, :reply_count = sort_by, sort_order, with_pins?) do
    # debug(query.aliases)
    from(query, as: :replied)
    |> Activities.query_order(sort_by, sort_order, :id, with_pins?)
  end

  defp query_order(query, sort_by, sort_order, with_pins?) do
    Activities.query_order(query, sort_by, sort_order, :id, with_pins?)
  end

  @doc """
  Builds a query for unseen replies.

  ## Parameters

  - `filters`: Filter criteria
  - `opts`: Additional query options

  ## Returns

  - `{:ok, query}` if the query can be built
  - `{:error, reason}` otherwise

  ## Examples

      iex> unseen_query([thread_id: "123"], current_user: user)
      {:ok, %Ecto.Query{}}
  """
  def unseen_query(filters, opts) do
    table_id = Bonfire.Common.Types.table_id(Seen)
    current_user_required!(opts)
    uid = id(Bonfire.Social.Seen.normalize_subject(opts))

    if uid && table_id,
      do:
        {:ok,
         query(filters, opts ++ [max_depth: 1000])
         |> Ecto.Query.exclude(:preload)
         |> join(:left, [activity: activity], seen_edge in Edge,
           as: :seen_edge,
           on:
             activity.id == seen_edge.object_id and seen_edge.table_id == ^table_id and
               seen_edge.subject_id == ^uid
         )
         |> where([seen_edge: seen_edge], is_nil(seen_edge.id))
         |> debug()}
  end

  @doc """
  Counts unseen replies.

  ## Parameters

  - `filters`: Filter criteria
  - `opts`: Additional options

  ## Examples

      iex> unseen_count([thread_id: "123"], current_user: user)
      5
  """
  def unseen_count(filters, opts) do
    unseen_query(filters, opts)
    ~> select(count())
    ~> repo().one()
  end

  @doc """
  Marks all unseen replies as seen.

  ## Parameters

  - `filters`: Filter criteria
  - `opts`: Additional options

  ## Examples

      iex> mark_all_seen([thread_id: "123"], current_user: user)
      {:ok, [%{id: "reply1"}, %{id: "reply2"}]}
  """
  def mark_all_seen(filters, opts) do
    _current_user = current_user_required!(opts)

    unseen_query(filters, opts)
    ~> select([c], %{id: c.id})
    ~> repo().all()
    ~> debug("iddds")
    ~> Bonfire.Social.Seen.mark_seen(opts, ...)
  end

  # defp maybe_max_depth(query, max_depth, include_path_ids, include_descendants_of)

  defp maybe_max_depth(query, max_depth, include_path_ids, {reply_id, depth})
       when is_integer(max_depth) and is_binary(reply_id) and is_integer(depth) do
    # one `dynamic` ANDed with the rest, so these alternatives only widen the depth filter and never the thread or boundary filters (`where_depth` ends in a bare `or_where` that widens everything before it)
    reply_path = [Bonfire.Common.Needles.id_binary(reply_id)]

    within_depth = dynamic([replied], fragment("CARDINALITY(?) <= ?", replied.path, ^max_depth))

    with_included =
      case List.wrap(include_path_ids) do
        [] -> within_depth
        ids -> dynamic([replied], ^within_depth or replied.id in ^ids)
      end

    where(
      query,
      ^dynamic(
        [replied],
        ^with_included or
          (fragment("? @> ?", replied.path, ^reply_path) and
             fragment("CARDINALITY(?) <= ?", replied.path, ^depth))
      )
    )
  end

  defp maybe_max_depth(query, max_depth, include_path_ids, _include_descendants_of)
       when is_integer(max_depth) do
    # uses EctoMaterializedPath
    Replied.where_depth(query,
      is_smaller_than_or_equal_to: max_depth,
      include_path_ids: include_path_ids
    )
  end

  defp maybe_max_depth(query, _max_depth, _include_path_ids, _include_descendants_of), do: query

  def prepare_replies_tree(replies, opts \\ []) do
    Activities.prepare_subject_and_creator(replies, opts)
    |> arrange_replies_tree(opts)
  end

  @doc """
  Arranges replies into a tree structure.

  Powered by https://github.com/bonfire-networks/ecto_materialized_path

  ## Parameters

  - `replies`: List of replies
  - `opts`: Arrangement options

  ## Examples

      iex> arrange_replies_tree([%{id: "1"}, %{id: "2", reply_to_id: "1"}])
      %{"1" => %{id: "1", direct_replies: [%{id: "2", reply_to_id: "1"}]}}
  """

  def arrange_replies_tree(replies, opts \\ []) do
    replies
    |> debug("repppl")
    |> rescue_orphaned_replies(uid(opts[:thread_id]))
    |> mark_placeholder_stubs()
    |> Replied.arrange(arrange_opts(opts))
  end

  # A stub that is a placeholder (`placeholder/1`) stands for a post we know of but haven't fetched, rather than one that is deleted or hidden: given the URL it can be fetched from, so the UI can say so and offer to fetch it
  defp mark_placeholder_stubs(replies) do
    case for(%{stub: true, id: id} <- replies, Bonfire.Common.Types.is_uid?(id), do: id) do
      [] ->
        replies

      stub_ids ->
        urls =
          from(p in Pointer,
            join: peered in assoc(p, :peered),
            where: p.id in ^stub_ids and not is_nil(p.deleted_at),
            select: {p.id, peered.canonical_uri}
          )
          |> repo().all()
          |> Map.new()

        Enum.map(replies, fn
          %{stub: true, id: id} = stub when is_map_key(urls, id) ->
            Map.put(stub, :fetch_url, urls[id])

          other ->
            other
        end)
    end
  end

  @doc """
  Adds stub parent nodes for replies whose parent is missing from `replies`. Callers must resolve readable ancestors first (as the reply listing functions do); absence from an arbitrary page does not imply deletion or denied access.

  `Replied.arrange/2` only attaches a node under a parent present in the list (matched on the last `path` element at the next depth level). Stubs preserve the ancestry instead of relying on its fallback that appends unattached replies at the top level. Pagination belongs in the query: a second cap here would count stubs and discard fetched replies without a usable continuation cursor.

  Stubs are plain maps flagged with `stub: true` (rather than `%Replied{}` structs, which could be confused with real rows) so the UI can render an "unavailable" placeholder while keeping orphans attached at their real depth.

  `root_id` is the id the replies were queried under — the thread root, or a mid-thread comment when loading a branch's deeper replies. Ancestors at or above the query root are absent *by design* (they're rendered elsewhere or already on the page), so the upward walk stops there; without it, loading a subtree would wrap every result in bogus "unavailable" stubs for its own ancestors. The thread root (the only element of a depth-1 `path`) is likewise never stubbed.

  ## Examples

      iex> rescue_orphaned_replies([%{id: "b", path: ["thread", "a"]}], "thread")
      [%{id: "a", path: ["thread"], stub: true}, %{id: "b", path: ["thread", "a"]}]

      iex> rescue_orphaned_replies([%{id: "a", path: ["thread"]}, %{id: "b", path: ["thread", "a"]}], "thread")
      [%{id: "a", path: ["thread"]}, %{id: "b", path: ["thread", "a"]}]

      # a whole chain of missing ancestors is reconstructed (down to depth 1)
      iex> rescue_orphaned_replies([%{id: "c", path: ["thread", "a", "b"]}], "thread") |> length()
      3

      # but ancestors of the queried root are not stubbed when loading a branch's subtree
      iex> rescue_orphaned_replies([%{id: "c", path: ["thread", "a", "b"]}], "b")
      [%{id: "c", path: ["thread", "a", "b"]}]
  """
  def rescue_orphaned_replies(replies, root_id \\ nil) when is_list(replies) do
    replies
    |> collect_missing_reply_ancestors(root_id)
    |> case do
      stubs when stubs == %{} ->
        replies

      stubs ->
        # steady-state for any thread with a deleted/hidden comment, so not worth a warning
        debug(
          Map.keys(stubs),
          "Thread contains replies whose parent is deleted or not visible, adding stub nodes so their subtrees can still be arranged"
        )

        insert_ancestors(replies, Map.values(stubs))
    end
  end

  defp collect_missing_reply_ancestors(replies, root_id) do
    present_ids = MapSet.new(replies, &e(&1, :id, nil))

    Enum.reduce(replies, %{}, fn reply, missing ->
      collect_missing_ancestors(e(reply, :path, nil) || [], present_ids, root_id, missing)
    end)
  end

  defp insert_ancestors(replies, ancestors) do
    # Keep each branch at its first fetched descendant's reading position, whether its missing ancestors resolve to real comments or stubs.
    Enum.reduce(ancestors, replies, fn ancestor, acc ->
      index =
        Enum.find_index(acc, fn reply -> ancestor.id in (e(reply, :path, nil) || []) end) ||
          length(acc)

      List.insert_at(acc, index, ancestor)
    end)
  end

  # a depth <= 1 node's parent is the thread root, which is never part of the replies list
  defp collect_missing_ancestors(path, _present_ids, _root_id, stubs) when length(path) <= 1,
    do: stubs

  defp collect_missing_ancestors(path, present_ids, root_id, stubs) do
    {parent_path, [parent_id]} = Enum.split(path, -1)

    cond do
      # reached the query root: anything above is intentionally not loaded
      parent_id == root_id ->
        stubs

      MapSet.member?(present_ids, parent_id) or Map.has_key?(stubs, parent_id) ->
        stubs

      true ->
        collect_missing_ancestors(
          parent_path,
          present_ids,
          root_id,
          Map.put(stubs, parent_id, %{id: parent_id, path: parent_path, stub: true})
        )
    end
  end

  @doc """
  Arranges replies.

  TODOC: how is it different than `arrange_replies_tree/2`?

  ## Parameters

  - `replies`: List of replies
  - `opts`: Arrangement options

  ## Examples

      iex> arrange_replies([%{id: "1"}, %{id: "2", path: ["1"]}])
      %{"1" => %{id: "1", children: %{"2" => %{id: "2", path: ["1"]}}}}
  """
  def arrange_replies(replies, opts \\ []),
    do: EctoMaterializedPath.arrange_nodes(replies, :path, arrange_opts(opts))

  defp arrange_opts(opts) do
    # sorting requires: `sort_order` (desc or asc), `struct_sort_key` (a virtual field on the struct that contains the path to store the data to sort by), and `sort_by_key` or `sort_by_key_fun`
    case e(opts, :sort_by, nil) || e(opts, :feed_filters, :sort_by, nil) do
      :latest_reply ->
        Keyword.merge(opts,
          # WIP: override to get correct behaviour in messages (which are sorted by :asc) # opts[:sort_order] || :desc,
          sort_order: :desc,
          struct_sort_key: :path_sorter,
          sort_by_key_fun: &custom_nodes_sorter_latest_reply/2
        )

      :reply_count ->
        Keyword.merge(opts,
          sort_order: opts[:sort_order] || :desc,
          sort_aggregator: :sqrt_sum,
          sort_by_key_fun: &custom_nodes_sorter_reply_count/2
        )

      :like_count ->
        Keyword.merge(opts,
          sort_order: opts[:sort_order] || :desc,
          sort_aggregator: :sqrt_sum,
          sort_by_key_fun: &custom_nodes_sorter_like_count/2
        )

      :boost_count ->
        Keyword.merge(opts,
          sort_order: opts[:sort_order] || :desc,
          sort_aggregator: :sqrt_sum,
          sort_by_key_fun: &custom_nodes_sorter_boost_count/2
        )

      :popularity_score ->
        Keyword.merge(opts,
          sort_order: opts[:sort_order] || :desc,
          sort_aggregator: :sqrt_sum,
          sort_by_key_fun: &custom_nodes_sorter_popularity_score/2
        )

      _ ->
        opts
        # |> Keyword.merge( # TODO
        #   sort_order: opts[:sort_order] || :desc,
        #   struct_sort_key: :path_sorter,
        #   sort_by_key_fun: &custom_nodes_sorter_pin/2
        # )
    end

    # |> debug("arrange_opts")
  end

  defp custom_nodes_sorter_latest_reply(nodes, opts) do
    order = opts[:sort_order] == :desc

    nodes
    |> Enum.map(fn
      # FIXME: pins should always be at the top
      # %{pinned: %{id: _}, id: id} -> {!order, id}
      # %{pinned: _, id: id} -> {order, id}
      # %{pinned: %{id: _}} -> {!order, !order}
      %{id: id} -> id
      _ -> !order
    end)

    # |> debug("custom_nodes_sorter_latest_reply")
  end

  # TODO: unused, its only reference is the commented-out `sort_by_key_fun: &custom_nodes_sorter_pin/2` (WIP: pins should always be at the top)
  # defp custom_nodes_sorter_pin(nodes, opts) do
  #   # WIP: pins should always be at the top
  #   order = opts[:sort_order] == :desc
  #
  #   nodes
  #   |> Enum.map(fn
  #     %{pinned: %{id: _}} -> order
  #     %{pinned: _} -> !order
  #     _ -> nil
  #   end)
  # end

  defp custom_nodes_sorter_reply_count(nodes, _opts) do
    Enum.map(nodes, fn
      %{total_replies_count: n} when is_integer(n) -> n
      _ -> 0
    end)
  end

  defp custom_nodes_sorter_like_count(nodes, _opts) do
    Enum.map(nodes, fn node -> e(node, :activity, :like_count, :object_count, 0) || 0 end)
  end

  defp custom_nodes_sorter_boost_count(nodes, _opts) do
    Enum.map(nodes, fn node -> e(node, :activity, :boost_count, :object_count, 0) || 0 end)
  end

  defp custom_nodes_sorter_popularity_score(nodes, _opts) do
    weights = Bonfire.Social.Activities.popularity_weights()

    Enum.map(nodes, fn node ->
      likes = e(node, :activity, :like_count, :object_count, 0) || 0
      boosts = e(node, :activity, :boost_count, :object_count, 0) || 0
      replies = node[:total_replies_count] || 0
      likes * weights[:likes] + boosts * weights[:boosts] + replies * weights[:replies]
    end)
  end

  # Deprecated:
  # def arrange_replies_tree(replies) do
  #   thread = replies
  #   |> Enum.reverse()
  #   |> Enum.map(&Map.from_struct/1)
  #   |> Enum.reduce(%{}, &Map.put(&2, &1.id, &1))
  #   # |> debug

  #   do_reply_tree = fn
  #     {_id, %{reply_to_id: reply_to_id, thread_id: thread_id} =_reply} = reply_with_id,
  #     acc
  #     when is_binary(reply_to_id) and reply_to_id != thread_id ->
  #       #debug(acc: acc)
  #       #debug(reply_ok: reply)
  #       #debug(reply_to_id: reply_to_id)

  #       if Map.get(acc, reply_to_id) do

  #           acc
  #           |> put_in(
  #               [reply_to_id, :direct_replies],
  #               Bonfire.Common.Enums.maybe_get(acc[reply_to_id], :direct_replies, []) ++ [reply_with_id]
  #             )
  #           # |> debug
  #           # |> Map.delete(id)

  #       else
  #         acc
  #       end

  #     reply, acc ->
  #       #debug(reply_skip: reply)

  #       acc
  #   end

  #   Enum.reduce(thread, thread, do_reply_tree)
  #   |> Enum.reduce(thread, do_reply_tree)
  #   # |> debug
  #   |> Enum.reduce(%{}, fn

  #     {id, %{reply_to_id: reply_to_id, thread_id: thread_id} =reply} = reply_with_id, acc when not is_binary(reply_to_id) or reply_to_id == thread_id ->

  #       acc |> Map.put(id, reply)

  #     reply, acc ->

  #       acc

  #   end)
  # end

  @doc """
  Prepares a thread or reply for federation with ActivityPub.

  ## Parameters

  - `object_or_thread_or_reply_to_id`: The object, thread, or reply ID
  - `key`: The key to use for preparation (`:thread_id` or `:reply_to_id`, default is `:thread_id`)

  Limitations: when the AP row of a remote object was pruned, the id is found from the object we hold (its `Peered` canonical URI), at the cost of loading it. It returns nil for an id that is not held, and for a local object that never federated.

  ## Examples

      iex> ap_prepare("thread_123")
      "https://example.com/ap/objects/thread_123"
  """
  def ap_prepare(object_or_thread_or_reply_to_id, key \\ :thread_id)

  def ap_prepare(object, key) when is_struct(object) do
    object
    |> repo().maybe_preload([
      :replied
    ])
    |> e(:replied, key, nil)
    |> ap_prepare()
  end

  def ap_prepare(thread_or_reply_to_id, _) when is_binary(thread_or_reply_to_id) do
    if thread_or_reply_to_id do
      with {:ok, ap_object} <-
             ActivityPub.Object.get_cached(thread_or_reply_to_id) do
        ap_object.data["id"]
      else
        {:error, :not_found} ->
          # a remote object whose AP row was pruned is still held here, with its AP id in `peered`
          ap_id_of_held_object(thread_or_reply_to_id)

        e ->
          error(e, "Error fetching the thread or reply AP object")
          nil
      end
    end
  end

  def ap_prepare(thread_or_reply_to_id, _key) do
    error(thread_or_reply_to_id, "Unexpected input, cannot get the thread or reply AP object")
    nil
  end

  # Loaded with its `peered`, as `get_object_ap_id/1` wants it. Limitations: needs the federation extension, and returns nil for a local object that never federated.
  defp ap_id_of_held_object(id) do
    with {:ok, object} <- Bonfire.Common.Needles.get(id, skip_boundary_check: true),
         ap_id when is_binary(ap_id) <-
           maybe_apply(
             Bonfire.Federate.ActivityPub.AdapterUtils,
             :get_object_ap_id,
             [repo().maybe_preload(object, :peered)],
             fallback_return: nil
           ) do
      ap_id
    else
      e ->
        error(e, "Did not find the thread or reply AP object")
        nil
    end
  end

  @doc """
  The AP ids of the thread (`context`) and of what an outgoing object replies to (`reply_to`), as `{context, reply_to}`.

  Works for any object type with a `replied` (preloaded, or loaded here when missing), so each type federating a reply calls this rather than working it out itself.
  """
  def ap_prepare_context_and_reply_to(object) do
    id = uid!(object)

    object = repo().maybe_preload(object, :replied)

    reply_to_id = e(object, :replied, :reply_to_id, nil)
    thread_id = e(object, :replied, :thread_id, nil)

    context = if(thread_id && thread_id != id, do: ap_prepare(thread_id))

    reply_to =
      if(reply_to_id == thread_id, do: context) ||
        if(reply_to_id && reply_to_id != id, do: ap_prepare(reply_to_id))

    {context, reply_to}
  end

  def reply_to_ap_object(activity_data, post_data) do
    # TODO: also take the `context` into account as thread_id
    if reply_to = reply_to_ap_id(activity_data, post_data),
      do:
        ActivityPub.Object.get_cached!(ap_id: reply_to)
        |> debug()
  end

  @doc """
  What an incoming AP object replies to, as `{reply_to_ap_object, thread_under_id}`, for any object type.

  `reply_to_ap_object` is what we hold of it (or nil). `thread_under_id` is the id to thread the new object under: the pointer of that, or a placeholder for it when it can't be fetched, which the real object fills when it arrives (nil when it replies to nothing). Whether the new object is a message still goes by what we actually hold, so callers deciding that use `reply_to_ap_object`.
  """
  def ap_receive_reply_to(activity_data, post_data) do
    reply_to_ap_object = reply_to_ap_object(activity_data, post_data)

    thread_under_id =
      e(reply_to_ap_object, :pointer_id, nil) ||
        held_reply_to_id(reply_to_ap_id(activity_data, post_data)) ||
        with adapter_utils when not is_nil(adapter_utils) <-
               maybe_module(Bonfire.Federate.ActivityPub.AdapterUtils),
             {:ok, placeholder_id} <-
               adapter_utils.get_or_create_placeholder(
                 reply_to_ap_id(activity_data, post_data),
                 adapter_utils.thread_opener_id(post_data)
               ) do
          placeholder_id
        else
          _ -> nil
        end

    {reply_to_ap_object, thread_under_id}
  end

  # What we hold under the AP id when its AP row was pruned (`Peered`), so the reply threads under the real parent rather than under a placeholder. Limitations: nil for a nil or unknown id.
  defp held_reply_to_id(ap_id) when is_binary(ap_id) do
    maybe_apply(
      Bonfire.Federate.ActivityPub.AdapterUtils,
      :pointer_id_from_ap_object,
      [ap_id],
      fallback_return: nil
    )
  end

  defp held_reply_to_id(_), do: nil

  @doc "The AP id of what an incoming object replies to, if anything."
  def reply_to_ap_id(activity_data, post_data) do
    reply_to =
      post_data["inReplyTo"] ||
        activity_data["inReplyTo"]
        |> debug("inReplyTo")

    if reply_to,
      do:
        (e(reply_to, "items", nil) || e(reply_to, "id", nil) || reply_to)
        |> List.wrap()
        |> List.first()
        |> debug("reply_to_single_ap_id")
  end

  @doc """
  Where an object should be published: the group the caller named, or the one its thread is already in.

  A group only shows an object once the GROUP boosts it, and `Bonfire.Tag.Acts.Tag` decides what to boost into. Arranging that used to be the composer's job alone, so anything created through the Mastodon API, through GraphQL, or arriving over ActivityPub never reached the group it belonged to. The Tag act asks this instead, which covers every object type that runs it rather than each epic separately.

  **Not only for replies.** A caller publishing straight into a group passes `publish_in` and nothing is looked up — the composer holds the group in its assigns for free, so it should say so rather than make us re-derive it. Deriving from the thread is the fallback, for callers that know only what they are replying to.

  ⚠️ **Only from a reply target the epic ACCEPTED**: `assigns[:reply_to]`, which `Bonfire.Social.Acts.Threaded` sets after resolving and boundary-checking it, or the `changes.replied` it wrote on the changeset. Deliberately NOT the caller's raw `attrs.reply_to_id`: `Threaded` leaves those assigns unset when it refuses a target (unreadable, or replying not permitted), and taking the id anyway would derive a group from a thread this author was just refused entry to.

  A happy consequence: whoever accepted the reply already holds the object, so it is passed in and nothing is fetched here. Returns `{:ok, object_or_nil, group_or_nil}`, passing the lookup's answer through, so on the rare path that does load something the object comes back rather than being dropped.
  """
  def maybe_publish_in(reply_to \\ nil, attrs, opts) do
    case opts[:publish_in] || e(attrs, :publish_in, nil) do
      nil -> group_of(reply_to)
      already_known -> {:ok, nil, already_known}
    end
  end

  defp group_of(nil), do: {:error, :not_found}

  defp group_of(object) do
    Utils.maybe_apply(Bonfire.Classify.Categories, :group_of_object, [object],
      fallback_return: {:error, :not_found}
    )
  end

  @doc """
  Applies an incoming object's `commentsEnabled`, which is how the threadiverse states a thread's reply status ON THE OBJECT, where a `Lock` activity states a change to it. Both mean the same thing locally, so both end in the same `:lock` block, and reading the field is what makes an already-closed thread arrive closed (a backfill, or a first fetch of an old thread).

  No authority check belongs here, and the asymmetry with `Lock` is the point: a `Lock` is one actor's claim about someone else's object, while this is the object's own origin describing the object, which ingest containment has already checked.

  Called from the type-agnostic ingest seam (`Bonfire.Federate.ActivityPub.Incoming`), not from each context module, because this is a property of any threaded object rather than of posts: a `Post`, an `Article`, a poll `Question`, and the `Media` that a threadiverse LINK post becomes (most of what Lemmy federates) all reach it the same way.

  Takes the created object or its id, since context modules do not all return the same struct.
  """
  def ap_receive_comments_enabled(result, creator, object_data, opts \\ [])

  def ap_receive_comments_enabled(
        {:ok, object} = result,
        creator,
        %{"commentsEnabled" => false},
        _opts
      ) do
    debug("incoming object says comments are disabled, so close its thread")
    Bonfire.Boundaries.Blocks.lock(object, current_user: creator)
    result
  end

  # On an UPDATE the same field can also say a thread was REOPENED, which a create cannot: there is nothing to reopen. Only for a thread that is locked (the shared `locked` ACL attached), so an edit of an open thread doesn't run an unlock for nothing.
  def ap_receive_comments_enabled(
        {:ok, object} = result,
        creator,
        %{"commentsEnabled" => true},
        opts
      ) do
    if opts[:updating] && Bonfire.Boundaries.Blocks.is_blocked?(object, :lock) do
      debug("updated object says comments are enabled again, so reopen its thread")
      Bonfire.Boundaries.Blocks.unlock(object, current_user: creator)
    end

    result
  end

  def ap_receive_comments_enabled(result, _creator, _object_data, _opts), do: result

  # --- Trending ("Top discussions") widget loader (cached for guests and for everyone signed in) ---

  @doc """
  The most-replied discussions of the last few days (`:trending_discussions` feed preset), for the "Top discussions" widget. Cached per limit for 1h, once for guests and once for everyone signed in, each loaded as that circle (`Bonfire.Boundaries.Circles.query_as_circle/1`) rather than as one user, so nobody's restricted discussions reach anyone else; the widget then drops what each viewer may not see, eg. from someone they blocked. The key is built once by `trending_cache_key/2` so the load and any reset always agree. Pass the standard `:cache` opt (`cache: :refresh` busts + recomputes — what the widget's refresh button calls).
  """
  def list_trending(current_user, limit, opts \\ []) do
    {circle, as_circle_opts} = Bonfire.Boundaries.Circles.query_as_circle(current_user)

    Cache.maybe_apply_cached(
      &do_list_trending/3,
      # the origin setting is read here, as for the key, since `single_flight` runs the function in another process
      [as_circle_opts, limit, Bonfire.Social.Feeds.widget_origin_filters()],
      opts
      |> Keyword.put(:cache_key, trending_circle_key(circle, limit))
      |> Keyword.put_new(:expire, :timer.minutes(60))
      # the widget renders inside the page's process: a load that raises (eg. a query timeout) gives no discussions for a few minutes, instead of taking the page down
      # TODO: once widgets can load async, make this a widget option (with `async:`) rather than set here
      |> Keyword.put(:guard, true)
      |> Keyword.put(:fallback, [])
      # when the list expires, everyone who loads the widget meanwhile waits for one query instead of each running it
      |> Keyword.put(:single_flight, true)
    )
  end

  defp do_list_trending(as_circle_opts, limit, filters) do
    case Bonfire.Social.FeedLoader.feed(
           :trending_discussions,
           filters,
           as_circle_opts ++
             [
               paginate: %{limit: limit},
               # :with_parent loads tree.parent so ActivityLive can show "published in" (the feed_postload phase that normally loads it doesn't run here, since the widget renders cached activities outside a feed component)
               preload: [:feed, :with_parent],
               # loaded as a circle, not a user, so no viewer for `Activities` to match subjects against
               skip_err: true
             ]
         ) do
      %{edges: edges} when is_list(edges) ->
        edges

      _ ->
        []
    end
  end

  @doc "Attaches up to 3 of each thread's participants (`:participants`), and how many others there are (`:participants_more_count`), to each `%{activity: …}` edge, with one batched query for each, and one for the threads' authors. The author is left out, since the post shows them."
  def attach_participants(edges, current_user) do
    shown = 3

    participants_by_thread =
      list_participants_for_threads(edges,
        current_user: current_user,
        # the ones shown, plus the author, who is left out below: each is loaded with profile, icon and character, so 30 per thread (as before) loaded ~10x what a card shows
        limit: shown + 1,
        include_tags: false
      )

    thread_ids =
      edges
      |> Enum.map(&e(&1, :activity, :replied, :thread_id, nil))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    participant_counts_by_thread =
      count_participants_for_threads(thread_ids, current_user: current_user)

    authors_by_thread = thread_authors(thread_ids)

    Enum.map(edges, fn edge ->
      thread_id = e(edge, :activity, :replied, :thread_id, nil)

      subject_id =
        e(edge, :activity, :subject_id, nil) || id(e(edge, :activity, :subject, nil))

      # a card's activity can be someone else's (eg. a group announcing the post), so the author is looked up, not taken from it
      author_id = Map.get(authors_by_thread, thread_id) || subject_id

      participants =
        participants_by_thread
        |> Map.get(thread_id, [])
        |> Enum.reject(&(id(&1) == author_id))
        |> Enum.take(shown)

      other_participant_count =
        participant_counts_by_thread
        |> Map.get(thread_id, 0)
        |> Kernel.-(1)
        |> max(0)

      edge
      |> Map.put(:participants, participants)
      |> Map.put(
        :participants_more_count,
        max(other_participant_count - length(participants), 0)
      )
    end)
  end

  defp thread_authors([]), do: %{}

  defp thread_authors(thread_ids),
    do:
      from(c in Bonfire.Data.Social.Created,
        where: c.id in ^thread_ids,
        select: {c.id, c.creator_id}
      )
      |> repo().all()
      |> Map.new()

  @doc "Cache key for `list_trending/3`, the same for everyone signed in, and another for guests. Used by both the loader and any reset, so they can't drift."
  def trending_cache_key(current_user, limit) do
    {circle, _opts} = Bonfire.Boundaries.Circles.query_as_circle(current_user)
    trending_circle_key(circle, limit)
  end

  defp trending_circle_key(circle, limit),
    do:
      "widget_trending_discussions:#{circle}:#{limit}:#{Bonfire.Social.Feeds.widget_origin_key()}"
end
