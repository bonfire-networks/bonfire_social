defmodule Bonfire.Social.Requests do
  @moduledoc """
  Handles social requests (e.g. follows requests), including creating, accepting, ignoring, and managing requests.
  """

  alias Bonfire.Data.Social.Request
  # alias Bonfire.Me.Boundaries
  # alias Bonfire.Me.Characters
  # alias Bonfire.Me.Users

  alias Bonfire.Common.Config
  alias Bonfire.Common.Types
  alias Bonfire.Social.Activities
  alias Bonfire.Social.Edges
  # alias Bonfire.Social.FeedActivities
  # alias Bonfire.Social.Feeds
  alias Bonfire.Social

  # alias Bonfire.Data.Identity.User
  # alias Ecto.Changeset
  # import Bonfire.Boundaries.Queries
  import Untangle
  use Arrows
  use Bonfire.Common.Utils
  use Bonfire.Common.Repo

  @behaviour Bonfire.Common.QueryModule
  @behaviour Bonfire.Common.ContextModule
  def schema_module, do: Request
  def query_module, do: Request

  # @behaviour Bonfire.Federate.ActivityPub.FederationModules
  # def federation_module, do: ["Accept", "Reject"]

  @doc """
  Checks if a request has been made.

  ## Examples

      iex> requested?(subject, type, object)
      true
  """
  def requested?(subject, type, object),
    do: exists?(subject, type, object, skip_boundary_check: true)

  @doc """
  The topic on which the requester's open pages hear that their request to `object` (eg. to follow a person or join a group) was answered. A page showing a control in its pending state listens on it.
  """
  def answered_topic(requester, object), do: "request_answered:#{id(requester)}:#{id(object)}"

  @doc """
  Tells the requester's open pages that their request to `object` was answered: each `component` there showing `object` gets `assigns` (eg. `%{my_follow: true}`), through `Bonfire.UI.Common.ComponentID`, plus any further `messages` for the page itself.
  """
  def broadcast_answered(requester, object, component, assigns, messages \\ []) do
    topic = answered_topic(requester, object)

    Bonfire.Common.PubSub.broadcast(
      topic,
      {{Bonfire.UI.Common.ComponentID, :send_updates}, {component, id(object), assigns}}
    )

    Enum.each(messages, &Bonfire.Common.PubSub.broadcast(topic, &1))
  end

  @doc """
  Requests to do something, and federates it.

  ## Examples

      iex> request(subject, Follow, object)
      {:ok, request}
  """
  def request(user, type, object, opts \\ [])

  def request(%{} = requester, type, object, opts) do
    opts = Keyword.put_new(opts, :current_user, requester)

    object
    # |> check_request(requester, ..., opts) # TODO: check if allowed to request?
    ~> do_request(requester, type, ..., opts)
  end

  def accept_and_delete(request, _type_module, opts) do
    debug(opts, "opts")

    repo().transact_with(fn ->
      with {:ok, %{edge: %{object: _, subject: _}} = request} <-
             mark_accepted(request, opts)
             # preload the subject's `character.peered` so the outgoing `is_local?` check in
             # `ap_publish_activity` classifies the actor without an on-demand preload
             |> repo().maybe_preload(edge: [:object, subject: [character: [:peered]]])
             |> debug("accepted"),
           # remove the Edge (helps so we can recreate one linked to the Follow, because of the unique key on subject/object/table_id), and the Request Activity from notifications
           # skipped: it is the tail of an accept that has been checked, and the acting user is not the requester whose activity this is
           _ <- do_delete_requests([id(request)], skip_boundary_check: true) do
        {:ok, request}
      else
        e ->
          error(e, l("An error occurred while accepting the request"))
      end
    end)
  end

  @doc """
  Accepts a request, as the extension that decides what it asked for does. A kind of request no enabled extension decides is refused, and stays pending.

  What a request asked for is its edge's `table_id`, matched against the deciders that extensions declare under `Bonfire.Social.Requests` `deciders` in their runtime config, each a keyword list named after the extension:
  - `types`: what the edge's `table_id` is when it asks for what the extension decides, as a schema (a follow request's edge is the `Follow` table) or a verb slug (a join or quote request's edge is that verb)
  - `module`, `accept`, `decline`: the functions that decide, called `fun(request, opts)`, or `fun(decider, request, opts)` with `decider_first: true`. Without `decline` the request is only marked ignored
  - `hands_on`: what the functions answer when the request is not one they decide, so the next one is asked (a join request is for an event or for a group)
  - `priority`: the order of deciders of the same type, lowest first, 0 by default

  Costs one config read, and a verb lookup per declared type, for each decision, which a person makes by hand.

  ## Examples

      iex> accept(request_or_id, current_user: me)
      {:ok, accepted}
  """
  def accept(request, opts), do: decide(:accept, request, opts)

  @doc """
  Declines a request, as the extension that decides what it asked for does (declared as in `accept/2`). A kind of request no extension declares is only marked ignored (`mark_ignored/2`), which tells the requester nothing.

  ## Examples

      iex> ignore(request_or_id, current_user: me)
      {:ok, request}
  """
  def ignore(request, opts), do: decide(:decline, request, opts)

  # the request is loaded once, through the permission-checked fetch, then passed on as a struct so nothing downstream loads it again
  defp decide(action, request, opts) do
    with {:ok, request} <- requested(request, opts) do
      table_id = e(edge(request), :table_id, nil)

      case table_id && deciders_for(table_id, action) do
        [_ | _] = deciders ->
          decide_with(deciders, action, request, opts) ||
            error(
              request,
              l("The extension that decides this kind of request is not enabled")
            )

        _ when action == :accept ->
          error(
            table_id,
            l("Sorry, this is not a kind of request that enabled extensions know how to accept")
          )

        _ ->
          mark_ignored(request, opts)
      end
    end
  end

  defp deciders_for(table_id, action) do
    Config.get([__MODULE__, :deciders], [])
    |> Enum.map(fn {_extension, decider} -> decider end)
    |> Enum.filter(fn decider ->
      Keyword.has_key?(decider, action) and
        table_id in Enum.map(List.wrap(decider[:types]), &request_table_id/1)
    end)
    |> Enum.sort_by(&Keyword.get(&1, :priority, 0))
  end

  defp request_table_id(type) do
    if String.starts_with?(Atom.to_string(type), "Elixir."),
      do: Types.table_id(type),
      else: Bonfire.Boundaries.Verbs.get_id!(type)
  end

  # `nil` when no decider answered: its extension is not enabled, or each handed on
  defp decide_with(deciders, action, request, opts) do
    Enum.find_value(deciders, fn decider ->
      args =
        if decider[:decider_first],
          do: [current_user_required!(opts), request, opts],
          else: [request, opts]

      with answer when not is_nil(answer) <-
             maybe_apply(decider[:module], decider[action], args, fallback_return: nil),
           true <- answer != decider[:hands_on] do
        answer
      else
        _ -> nil
      end
    end)
  end

  @doc """
  Marks a request accepted, which is all it does: what accepting it means (a follow, a membership) is for the extension that decides it, through `accept/2`.

  ## Examples

      iex> mark_accepted(request, opts)
      {:ok, request}
  """
  def mark_accepted(request, opts) do
    with {:ok, request} <- requested(request, opts) do
      Request.changeset(request, %{ignored_at: nil, accepted_at: DateTime.now!("Etc/UTC")})
      |> repo().update()
    end
  end

  @doc """
  Marks a request ignored, which is all it does: see `mark_accepted/2`.

  ## Examples

      iex> mark_ignored(request, opts)
      {:ok, request}
  """
  def mark_ignored(request, opts) do
    # TODO: should we just delete it instead?
    with {:ok, request} <- requested(request, opts) do
      Request.changeset(request, %{accepted_at: nil, ignored_at: DateTime.now!("Etc/UTC")})
      |> repo().update()
    end
  end

  @doc """
  Retrieves a request.

  ## Examples

      iex> get(subject, Follow, object, opts)
      {:ok, request}
  """
  def get(subject, type, object, opts \\ []),
    do: Edges.get({__MODULE__, type}, subject, object, opts)

  def get!(subject, type, object, opts \\ []),
    do: Edges.get!({__MODULE__, type}, subject, object, opts)

  @doc """
  Like `get!/4` with a list of objects, but excluding ignored requests (as `requested?/3` does).

  ## Examples

      iex> get_pending!(user, join_verb_id, [group_id], skip_boundary_check: true)
      [%Request{}]
  """
  def get_pending!(subject, type, objects, opts \\ []) do
    Edges.edge_query({__MODULE__, type}, subject, objects, opts)
    |> where([r], is_nil(r.ignored_at))
    |> repo().all()
  end

  @doc """
  Retrieves a request by filters.

  ## Examples

      iex> get(filters, opts)
      {:ok, request}
  """
  def get(filters, opts \\ []), do: Edges.get(__MODULE__, filters, opts)

  @doc "Returns visible requests by ID in one query, including ignored requests so reviewers can see their previous decision."
  def list_by_ids(ids, opts \\ [])
  def list_by_ids([], _opts), do: []

  def list_by_ids(ids, opts) do
    query([], Keyword.put(opts, :preload, false))
    |> where([request], request.id in ^ids)
    |> repo().all()
  end

  @doc "The decision recorded on a request (as loaded by `list_by_ids/2`): `:approved`, `:declined`, `:pending`, or `nil` when it no longer exists or isn't visible."
  def review_status(%{accepted_at: accepted_at}) when not is_nil(accepted_at), do: :approved
  def review_status(%{ignored_at: ignored_at}) when not is_nil(ignored_at), do: :declined
  def review_status(%{id: _}), do: :pending
  def review_status(_), do: nil

  @doc """
  Checks if a request exists.

  ## Examples

      iex> exists?(subject, Follow, object, opts)
      true
  """
  def exists?(subject, type, object, opts \\ []) do
    # Edges.exists?({__MODULE__, type}, subject, object, opts)

    Edges.edge_query({__MODULE__, type}, subject, object, Keyword.put(opts, :preload, :skip))
    |> where([r], is_nil(r.ignored_at))
    |> debug()
    |> repo().exists?()
  end

  @doc """
  Retrieves a request.

  ## Examples

      iex> requested(request, current_user: me)
      {:ok, request}
  """
  def requested(request, opts \\ [])
  def requested(%Request{id: _} = request, _opts), do: {:ok, request}

  def requested(request, opts),
    do:
      get(
        [
          id: uid(request)
          # objects: current_user(opts)
        ],
        # ++ [skip_boundary_check: true]
        opts
      )

  @doc """
  The edge of a request, whose `table_id` is the only record of what was asked for: the `Follow` table for a follow request, the `:join` verb for a join request, the `:quote` verb for a quote request. Read without a boundary check, so callers decide who may act on it.

  ## Examples

      iex> edge(request_id)
      %Bonfire.Data.Edges.Edge{table_id: "70110WTHE1EADER1EADER1EADE"}
  """
  def edge(%{edge: %{table_id: _} = edge}), do: edge

  def edge(request_or_id) do
    request =
      if is_binary(request_or_id),
        do: repo().get(Request, request_or_id),
        else: request_or_id

    request && e(repo().maybe_preload(request, :edge), :edge, nil)
  end

  # TODO: abstract the next few functions into Edges

  @doc """
  Retrieves all requests by subject.

  ## Examples

      iex> all_by_subject(user, type, opts)
      [{:ok, request}]
  """
  def all_by_subject(user, type, opts \\ []) do
    opts
    # |> Keyword.put_new(:current_user, user)
    |> Keyword.put_new(:preload, :object)
    |> query([subjects: user], type, ...)
    |> repo().many()
  end

  @doc """
  Retrieves all request objects by subject.

  ## Examples

      iex> all_objects_by_subject(user, type, opts)
      [object]
  """
  def all_objects_by_subject(user, type, opts \\ []) do
    all_by_subject(user, type, opts)
    |> Enum.map(&e(&1, :edge, :object, nil))
  end

  @doc """
  Retrieves all requests by object.

  ## Examples

      iex> all_by_object(user, type, opts)
      [{:ok, request}]
  """
  def all_by_object(user, type, opts \\ []) do
    opts
    # |> Keyword.put_new(:current_user, user)
    |> Keyword.put_new(:preload, :subject)
    |> query([objects: user], type, ...)
    |> repo().many()
  end

  @doc """
  Retrieves all subjects by object.

  ## Examples

      iex> all_subjects_by_object(user, type, opts)
      [subject]
  """
  def all_subjects_by_object(user, type, opts \\ []) do
    all_by_object(user, type, opts)
    |> Enum.map(&e(&1, :edge, :subject, nil))
  end

  @doc """
  Retrieves all requested outboxes by user and type.

  ## Examples

      iex> all_requested_outboxes(user, type, opts)
      [outbox_id]
  """
  def all_requested_outboxes(user, type, opts \\ []) do
    all_objects_by_subject(user, type, opts)
    |> Enum.map(&e(&1, :character, :outbox_id, nil))
  end

  # defp query_base(filters, opts) do
  #   vis = filter_invisible(current_user(opts))
  #   from(f in Request, join: v in subquery(vis), on: f.id == v.object_id)
  #   |> proload(:edge)
  #   |> query_filter(filters)
  # end

  defp query_base(filters, type \\ nil, opts)

  defp query_base(filters, type, opts)
       when is_atom(type) and not is_nil(type) do
    (filters ++ [activity_types: type])
    |> query_base(opts)
  end

  # a table id given directly, which is what a request typed by a VERB rather than by a schema carries (a join request's edge is the `:join` verb). Compared as-is rather than through `activity_types`, which resolves ids as pointers and so finds no table for a verb, silently dropping the filter and returning every kind of request on the object
  defp query_base(filters, type, opts) when is_binary(type) do
    query_base(filters, nil, opts)
    |> where([edge: edge], edge.table_id == ^type)
  end

  defp query_base(filters, _, opts) do
    Edges.query_parent(Request, filters, opts)
    |> query_filter(Keyword.drop(filters, [:objects, :subjects, :activity_types]))

    # |> proload(:request)
  end

  @doc """
  Prepares a DB query based on filters and type.

  ## Examples

      iex> query(filters, type, opts)
      {:ok, query}
  """
  def query(filters, type \\ nil, opts)

  def query([my: :objects], type, opts),
    do: query([subjects: current_user_required!(opts)], type, opts)

  def query([my: :requesters], type, opts),
    do: query([objects: current_user_required!(opts)], type, opts)

  def query(filters, type, opts) do
    query_base(filters, type, opts)

    # |> info("requests query")
  end

  @doc """
  Lists all requests made by the current user.

  ## Examples

      iex> list_my_requested(opts)
      [{:ok, request}]
  """
  def list_my_requested(opts),
    do: list_requested(current_user_required!(opts), opts)

  @doc """
  Lists all requests made by the given user.

  ## Examples

      iex> list_requested(user, opts)
      [{:ok, request}]
  """
  def list_requested(
        %{id: user_id} = _user,
        opts \\ []
      )
      when is_binary(user_id) do
    opts = to_options(opts)

    query([subjects: user_id], opts[:type], opts)
    # Exclude ignored requests
    |> where([r], is_nil(r.ignored_at))
    |> many(opts)
  end

  @doc """
  Lists all requesters for the current user.

  ## Examples

      iex> list_my_requesters(opts)
      [{:ok, requester}]
  """
  def list_my_requesters(opts),
    do: list_requesters(current_user_required!(opts), opts)

  @doc """
  Lists all requesters for the given user.

  ## Examples

      iex> list_requesters(user, opts)
      [{:ok, requester}]
  """
  def list_requesters(
        %{id: user_id} = _user,
        opts \\ []
      )
      when is_binary(user_id) do
    opts = to_options(opts)

    query([objects: user_id], opts[:type], opts)
    # Exclude ignored requests
    |> where([r], is_nil(r.ignored_at))
    |> many(opts)
  end

  def many(query, opts), do: repo().many_maybe_paginated(query, opts[:paginate] || false, opts)

  # defp maybe_with_requester_profile_only(q, true),
  #   do: where(q, [requester_profile: p], not is_nil(p.id))

  # defp maybe_with_requester_profile_only(q, _), do: q

  # defp check_request(requester, object, opts) do
  #   skip? = skip_boundary_check?(opts, object)
  #   skip? = (:admins == skip? && Bonfire.Me.Accounts.is_admin?(requester)) || (skip? == true)
  #   opts = Keyword.put_new(opts, :verbs, [:request])

  #   if skip? do
  #     info("skip boundary check")
  #     {:ok, object}
  #   else
  #     case uid(object) do
  #       id when is_binary(id) ->
  #         Common.Needles.one(id, opts ++ [log_query: true])
  #         |> info("allowed to request ?")
  #       _ ->
  #         error(object, "no object ID, try with username")
  #         maybe_apply(Characters, :by_username, [object, opts])
  #     end
  #   end
  # end

  defp do_request(requester, type, object, opts) do
    opts =
      opts
      |> Keyword.put(:boundary, "mentions")
      |> Keyword.put_new(:to_circles, [id(object)])
      |> Keyword.put_new(:to_feeds, notifications: object)

    # asking again after being ignored is a new request (new id and notification), rather than `maybe_already/4` returning the ignored one
    # TODO: so a declined requester, remote ones included, can notify the moderators again without limit: don't notify again for a request that was already ignored (or only after a while)
    with [_ | _] = ignored_ids <- request_ids(requester, type, object, true),
         do: do_delete_requests(ignored_ids, current_user: requester)

    case create(requester, type, object, opts) do
      {:ok, request} ->
        # not one that came from elsewhere, nor one kept as our own bookkeeping (`skip_federation`, eg. a moderator's action on a group hosted elsewhere waiting for the group to apply it, whose real activity goes out separately)
        if opts[:incoming] != true and opts[:skip_federation] != true,
          do:
            Social.maybe_federate_and_gift_wrap_activity(
              current_user(opts) || requester,
              request,
              opts
            ),
          else: {:ok, request}

      e ->
        warn(e, "Could not create the request, checking if it was made already")
        maybe_already(requester, type, object, opts)
    end
  rescue
    e in Ecto.ConstraintError ->
      warn(e, "Could not create the request, checking if it was made already")
      maybe_already(requester, type, object, opts)
  end

  defp maybe_already(requester, type, object, opts) do
    case get(requester, type, object, skip_boundary_check: true) do
      {:ok, request} ->
        if Social.is_local?(requester) and !Social.is_local?(object) do
          info(type, "was already requested, but will attempt re-federating the request")

          case ActivityPub.Object.get_cached(pointer: id(request)) do
            # re-deliver the activity sent the first time: a new one would collide with it on `pointer_id` (one AP object per local record), and that insert raises
            {:ok, %{local: true} = activity} ->
              ActivityPub.Federator.publish(activity)
              {:ok, request}

            # never stored, eg. the first federation failed, so this is the first one
            _ ->
              Social.maybe_federate_and_gift_wrap_activity(
                current_user(opts) || requester,
                request
              )
          end
        else
          debug(type, "was already requested")
          {:ok, request}
        end

      _e ->
        case Edges.get(type, requester, object, skip_boundary_check: true) do
          {:ok, object} ->
            debug("request was already approved")
            {:ok, object}

          e ->
            error(e, "Could not make the request")
        end
    end
  end

  @doc "Deletes the subject's requests of this type on the object, with their notifications. Only ever the subject's own rows, so the object can be an id without a boundary-checked fetch."
  def unrequest(requester, type, object) do
    case request_ids(requester, type, object) do
      [] ->
        error(object, "Could not cancel the request, as no matching one was found")
        {:error, :not_found}

      ids ->
        do_delete_requests(ids, current_user: requester)
    end
  end

  # by id, since every kind of request shares the `:request` verb: deleting notifications by subject/verb/object would also remove a sibling request's (eg. the follow request made alongside a join request). A request's notification shares its id
  defp do_delete_requests(ids, opts) do
    Edges.delete_by_ids(ids)
    {:ok, Activities.delete([id: ids], opts)}
  end

  defp request_ids(subject, type, object, ignored? \\ false) do
    Edges.edge_query({__MODULE__, type}, subject, object,
      skip_boundary_check: true,
      preload: :skip
    )
    |> then(&if ignored?, do: where(&1, [r], not is_nil(r.ignored_at)), else: &1)
    |> select([r], r.id)
    |> repo().all()
  end

  defp create(requester, type, object, opts) do
    Edges.insert({Request, type}, requester, :request, object, opts)
  end

  ###

  def ap_publish_activity(subject, {:accept_to, accept_to}, %ActivityPub.Object{data: object}) do
    with false <- Social.is_local?(accept_to),
         {:ok, subject_actor} <-
           ActivityPub.Actor.get_cached(pointer: subject),
         {:ok, accept_to_actor} <-
           ActivityPub.Actor.get_cached(pointer: accept_to),
         {:ok, accept_activity} <-
           ActivityPub.accept(%{
             actor: subject_actor,
             # an id, as the other side matches addressees by id: a whole actor map there is not one
             # to: [accept_to_actor.data],
             to: [accept_to_actor.ap_id],
             object: object,
             local: true
           })
           |> debug("accept_done") do
      # FEP-044f: return QuoteAuthorization URL from Accept's result if present
      case accept_activity do
        %{data: %{"result" => result}} when is_binary(result) -> {:ok, result}
        _ -> :ok
      end
    else
      true ->
        debug("accept_to is local, so we don't need to federate the accept")
        :ok

      e ->
        err(e, "Could not push the acceptation of request")
    end
  end

  def ap_publish_activity(subject, {:accept_to, accept_to}, request) do
    debug(request, "accept_to with request")
    request_id = uid(request)

    with {:ok, ap_object} <-
           ActivityPub.Object.get_cached(pointer: request_id) |> debug("ap_object to accept") do
      ap_publish_activity(subject, {:accept_to, accept_to}, ap_object)
    else
      _e ->
        warn(
          request,
          "Could not find AP object for this request to accept, assuming it's local-only"
        )

        :ok
    end
  end

  # publish a follow request
  def ap_publish_activity(
        subject,
        verb,
        %{edge: %{table_id: "70110WTHE1EADER1EADER1EADE"}} = request
      ) do
    # info(request)
    maybe_apply(
      Bonfire.Social.Graph.Follows,
      :ap_publish_activity,
      [subject, verb, request],
      fallback_return: {:ignore, "Follows are not available, so nothing to federate"}
    )
  end

  # publish a quote request, and nothing for a join request, which a group hosted elsewhere is told of by the join itself
  def ap_publish_activity(
        subject,
        verb,
        %{edge: %{table_id: table_id}} = request
      ) do
    cond do
      table_id == Bonfire.Boundaries.Verbs.get_id!(:join) ->
        {:ignore, "A join request is federated as a Join, not as a request"}

      true ->
        # TODO: better way to know what's a quote request vs other kinds
        Bonfire.Social.Quotes.ap_publish_activity(subject, verb, request)
    end
  end

  def ap_publish_activity(_, _verb, request) do
    # TODO
    error(request, "unhandled request type")
  end
end
