defmodule Bonfire.Social do
  @moduledoc "./README.md" |> File.stream!() |> Enum.drop(1) |> Enum.join()

  use Arrows
  use Bonfire.Common.Config
  use Bonfire.Common.Utils
  require Ecto.Query
  # alias Bonfire.Data.Social.Follow
  import Untangle

  declare_extension(l("Social"),
    icon: "ph:rss-simple-duotone",
    # emoji: "📰",
    description: l("Basic social networking functionality, such as feeds and discussions.")
  )

  @automod_id "1FR1END1YAVT0M0DERAT0RB0TS"
  def automod_id, do: @automod_id

  def get_or_create_automod,
    do:
      maybe_apply(Bonfire.Me.Users, :get_or_create_service_character, [
        automod_id(),
        "Mod Helper Bot",
        "\"Here I am, brain the size of a planet, and they ask me to read spam.\""
      ])

  @doc """
  Returns the configured repository module.

  ## Examples

      iex> Bonfire.Social.repo()
      Bonfire.Common.Repo

  """
  def repo, do: Config.repo()

  @doc """
  Returns the configured mailer module.
  """
  def mailer, do: Config.get!(:mailer_module)

  @doc """
  Federates an activity (if enabled) and wraps it with additional metadata.

  This function attempts to federate an activity and, if successful, merges the
  federated activity information with the original object.

  ## Parameters

    - subject: The subject initiating the federation.
    - object: The object to be federated.
    - opts: Optional parameters for federation.

  ## Examples

      iex> subject = %User{id: 1}
      iex> object = %Post{id: 2, content: "Hello, world!"}
      iex> {:ok, wrapped_object} = Bonfire.Social.maybe_federate_and_gift_wrap_activity(subject, object)
      iex> Map.has_key?(wrapped_object, :activity)
      true

  """
  def maybe_federate_and_gift_wrap_activity(
        subject,
        object,
        opts \\ []
      )
      when is_map(object) do
    with {:ok, ap_activity} <-
           maybe_federate_activity(subject, object, opts[:verb], opts[:object], opts)
           |> debug("result of maybe_federate_activity") do
      {:ok,
       Enums.deep_merge(object, %{
         activity: %{
           federate_activity_pub: ap_activity
         }
       })}
    else
      :ignore ->
        {:ok, object}

      other ->
        warn(other, "Unexpected result")
        other
    end
  end

  defp maybe_federate_activity(
         subject,
         activity_or_object,
         verb_override,
         object_override,
         opts
       )

  defp maybe_federate_activity(
         subject,
         %{activity: %{object: %{id: _} = inner_object} = activity} = outer_object,
         verb,
         object_override,
         opts
       ),
       # NOTE: we need the outer object for Edges like Follow or Like
       do:
         maybe_federate_activity_with_object(
           subject,
           activity,
           verb,
           object_override || outer_object,
           inner_object,
           opts
         )

  defp maybe_federate_activity(
         subject,
         %{activity: %{id: _} = activity} = activity_object,
         verb,
         object_override,
         opts
       ),
       do:
         maybe_federate_activity_with_object(
           subject,
           activity,
           verb,
           object_override,
           activity_object,
           opts
         )

  defp maybe_federate_activity(
         subject,
         %Bonfire.Data.Social.Activity{object: %{id: _} = activity_object} = activity,
         verb,
         object_override,
         opts
       ) do
    maybe_federate_activity_with_object(
      subject,
      activity,
      verb,
      object_override,
      activity_object,
      opts
    )
  end

  defp maybe_federate_activity(
         subject,
         %Bonfire.Data.Social.Activity{object: activity_object} = activity,
         verb,
         object_override,
         opts
       )
       when not is_nil(activity_object),
       do:
         repo().maybe_preload(activity, [:object, :verb])
         |> maybe_federate_activity(subject, ..., verb, object_override, opts)

  defp maybe_federate_activity(
         subject,
         %{activity: activity} = activity_object,
         verb,
         object_override,
         opts
       )
       when not is_nil(activity),
       do:
         repo().maybe_preload(activity_object, activity: [:verb])
         |> maybe_federate_activity(subject, ..., verb, object_override, opts)

  defp maybe_federate_activity(subject, activity, :delete, object, opts) do
    debug(
      object || activity,
      "Federate deletion of an object"
    )

    # FIXME: skip federate deletion for local-only objects

    maybe_federate(subject, :delete, object || activity, nil, opts)
  end

  defp maybe_federate_activity(
         subject,
         %{edge: %Bonfire.Data.Edges.Edge{subject: edge_subject, object: _edge_object}} =
           parent_object,
         verb,
         object_override,
         opts
       ) do
    debug(parent_object, "Federate an Edge (instead of Activity)")

    # Use the edge subject and object as fallbacks for federation

    maybe_federate(subject || edge_subject, verb, object_override || parent_object, nil, opts)
  end

  defp maybe_federate_activity(_subject, activity, _verb, object, _opts) do
    debug(
      object,
      "Cannot federate: got no activity for object"
    )

    err(
      activity,
      "Cannot federate: Expected an Activity, or an object containing one"
    )

    # activity
  end

  defp maybe_federate_activity_with_object(
         subject,
         %Bonfire.Data.Social.Activity{} = activity,
         verb,
         object_override,
         activity_object,
         opts
       ) do
    # activity = repo().maybe_preload(activity, [:verb, :object])
    object = object_override || activity_object

    verb =
      verb ||
        e(activity, :verb, :verb, "Create")
        |> String.downcase()
        |> Types.maybe_to_atom()

    maybe_federate(subject, verb, object, activity, opts)

    # object
  end

  @doc """
  Attempts to federate an activity based on the given parameters.

  This function handles various patterns of activities and objects, attempting to
  federate them according to the specified verb and options.

  ## Parameters

    - subject: The subject initiating the federation.
    - verb: The verb describing the activity (e.g., :create, :delete).
    - object: The object to be federated.
    - activity: The associated activity data (optional).
    - opts: Additional options for federation.

  ## Examples

      iex> subject = %User{id: 1}
      iex> object = %Post{id: 2, content: "Hello, world!"}
      iex> Bonfire.Social.maybe_federate(subject, :create, object)
      {:ok, %ActivityPub.Object{}}

  """
  # TODO: clean up the following patterns
  def maybe_federate(subject, verb, object, activity \\ nil, opts \\ []) do
    debug(subject, "subject")

    # `federating?` reads a local subject's own settings; `prune`, since the subject can be an object with no settings (eg. a group or a thread)
    subject = repo().maybe_preload(subject, :settings, prune: true)

    # cheap settings-level early exit only, because `Outgoing.maybe_federate` re-runs the full `federate_outgoing?` gate (incl. the actor-boundary check, which needs `:peered` preloaded) after preloading the subject, so checking it here too would both raise on unpreloaded subjects and duplicate the grants query
    outgoing =
      if federating?(subject) |> debug("federating?"),
        do: maybe_module(Bonfire.Federate.ActivityPub.Outgoing)

    if outgoing do
      debug(verb, "maybe prepare outgoing federation with verb...")

      outgoing.maybe_federate(
        subject,
        verb,
        object || e(activity, :object, nil) || e(activity, :object_id, nil),
        opts
      )
    else
      # TODO: do not enqueue if federation is disabled in Settings
      debug("Federation is disabled or an adapter is not available")
      :ignore
    end
  end

  @doc """
  Checks if outgoing federation is enabled for the given subject.

  ## Parameters

    - subject: The subject to check for federation capability (optional).

  ## Examples

      iex> Bonfire.Social.federate_outgoing?()
      true

      iex> Bonfire.Social.federate_outgoing?(user)
      false

  """
  def federate_outgoing?(subject \\ nil, opts \\ []) do
    if outgoing = maybe_module(Bonfire.Federate.ActivityPub.Outgoing, subject),
      do: outgoing.federate_outgoing?(subject, opts),
      else: false
  end

  @doc """
  Checks if federation is generally enabled for the given subject.

  ## Parameters

    - subject: The subject to check for federation capability (optional).

  ## Examples

      iex> Bonfire.Social.federating?()
      true

      iex> Bonfire.Social.federating?(user)
      true

  """
  def federating?(subject \\ nil) do
    # a remote subject has no settings of its own: answer from the instance setting only
    subject = if remote_subject?(subject), do: nil, else: subject

    if federate_activitypub = maybe_module(Bonfire.Federate.ActivityPub, subject),
      do: federate_activitypub.federating?(subject),
      else: false
  end

  defp remote_subject?(%{character: %{peered: %{__struct__: Bonfire.Data.ActivityPub.Peered}}}),
    do: true

  defp remote_subject?(_), do: false

  @doc """
  Determines if the given thing is local to the current instance.

  ## Parameters

    - thing: The object to check for locality.
    - opts: Additional options for the check (optional).

  ## Examples

      iex> Bonfire.Social.is_local?(local_user)
      true

      iex> Bonfire.Social.is_local?(remote_user)
      false

  """
  def is_local?(thing, opts \\ []) do
    maybe_apply(Bonfire.Federate.ActivityPub.AdapterUtils, :is_local?, [thing, opts], opts)
  end

  def maybe_only_id(query, opts) do
    case opts[:select_only] do
      :id ->
        query
        |> Ecto.Query.exclude(:select)
        |> Ecto.Query.select([:id])

      :object_id ->
        query
        |> Ecto.Query.exclude(:select)
        |> Ecto.Query.select([activity: activity], activity.object_id)

      :activity_id ->
        query
        |> Ecto.Query.exclude(:select)
        |> Ecto.Query.select([activity: activity], activity.id)

      _ ->
        query
    end
  end

  @doc "If `select_only: :activity_id` (or similar) is set in opts, promotes it to a `pre_execute_fn` so the data layer handles the select rather than the caller."
  def maybe_set_pre_execute_fn(opts) do
    if opts[:pre_execute_fn] || !opts[:select_only] do
      opts
    else
      Keyword.put(opts, :pre_execute_fn, &maybe_only_id(&1, opts))
    end
  end

  @doc """
  Whether the viewer may `verb` the `object`: its creator, or anyone its boundary (`object_boundary`) permits, or anyone who may `verb` on the instance.

  WARNING: The instance fallback lets through anyone holding `verb` on the instance, whatever the object's own boundary says. `instance_care` gives local users the `:contribute` role there (`:create`, `:reply`, `:tag`, `:pin`, `:describe`…), instance moderators `:moderate` (adding `:edit`, `:delete`, `:mediate`, `:block`…) and admins everything. So only use it for a verb meant to be an instance-wide power, such as `:delete` or `:edit` for moderators, never one local users hold.
  """
  def maybe_can?(context, verb, object, object_boundary \\ nil) do
    current_user_id(context) ==
      (e(object, :created, :creator_id, nil) ||
         e(object, :created, :creator, :id, nil) ||
         e(object, :creator, :id, nil) ||
         e(object, :creator_id, nil)) or
      (Bonfire.Boundaries.can?(context, verb, object_boundary) ||
         Bonfire.Boundaries.can?(context, verb, :instance))
  end

  @doc """
  Post-processes results from `many/3`, applying filters like keyword filtering.

  ## Parameters

    - results: The results from a query (paginated map with :edges, or a list)
    - opts: Options including current_user for loading user-specific settings

  ## Examples

      iex> results = %{edges: [%{activity: %{object_post_content: %{name: "hello"}}}]}
      iex> Bonfire.Social.after_many(results, true, [])
      %{edges: [%{activity: %{object_post_content: %{name: "hello"}}}]}

  """
  def after_many(results, opts \\ [])

  # def after_many(%{edges: edges} = results, opts) when is_list(edges) and results != [] do
  #   %{results | edges: filter_by_keywords(edges, opts)}
  # end

  # def after_many(results, opts) when is_list(results) and results != [] do
  #   filter_by_keywords(results, opts)
  # end

  def after_many(results, _opts) do
    results
  end

  def filter_by_keywords(edges_or_edge, replace_with \\ false, opts)

  def filter_by_keywords(%{edges: edges} = page, replace_with, opts) when is_list(edges) do
    Map.put(page, :edges, filter_by_keywords(edges, replace_with, opts))
  end

  # Both of the viewer's lists, hidden completely or behind a warning: what reads this (APIs, email, search, the messages list) can't show a warning, so a match on either is replaced (or, without `replace_with`, dropped)
  def filter_by_keywords(edges_or_edge, replace_with, opts) do
    case Bonfire.Boundaries.BlockKeywords.block_keywords_lists(opts) do
      nil ->
        debug(opts, "no block_keywords_settings")
        edges_or_edge

      # TODO: `block_keywords_lists/1` only returns `nil` or a map, never a list
      # [] ->
      #   debug(opts, "empty block_keywords_settings")
      #   edges_or_edge

      patterns ->
        if is_list(edges_or_edge) do
          if replace_with do
            debug(patterns, "replace with block_keywords_settings")
            Enum.map(edges_or_edge, &replace_matching_content(&1, patterns, replace_with))
          else
            debug(patterns, "filter with block_keywords_settings")
            Enum.reject(edges_or_edge, &matches_keyword_filter(&1, patterns))
          end
        else
          replace_matching_content(
            edges_or_edge,
            patterns,
            replace_with || l("[Content blocked by filters]")
          )
        end

        # _ ->
        #   edges_or_edge
    end
  end

  # Replaces the content of the edge's own post, and of the post it replies to when that one is loaded too: a reply shows its parent inline (the reply-to preview), and the parent's keywords must not leak through there.
  defp replace_matching_content(edge, patterns, replace_with) do
    (matches_keyword_filter(edge, patterns, replace_with) || edge)
    |> replace_matching_reply_to_content(patterns, replace_with)
  end

  defp replace_matching_reply_to_content(edge, patterns, replace_with) do
    cond do
      content_matches_keywords?(
        e(edge, :activity, :replied, :reply_to, :post_content, nil),
        patterns
      ) ->
        put_in(
          edge,
          [:activity, :replied, :reply_to, :post_content],
          %Bonfire.Data.Social.PostContent{summary: replace_with}
        )

      content_matches_keywords?(e(edge, :replied, :reply_to, :post_content, nil), patterns) ->
        put_in(
          edge,
          [:replied, :reply_to, :post_content],
          %Bonfire.Data.Social.PostContent{summary: replace_with}
        )

      true ->
        edge
    end
  end

  defp content_matches_keywords?(%{html_body: _} = content, lists) do
    Bonfire.Boundaries.BlockKeywords.verdict(
      [content.html_body, content.summary, content.name],
      lists
    ) != nil
  end

  defp content_matches_keywords?(_, _patterns), do: false

  defp matches_keyword_filter(edge, patterns, replace_with \\ false) do
    {content, content_path} =
      case edge do
        %{activity: %{object_post_content: %{html_body: _} = c}} ->
          {c, [:activity, :object_post_content]}

        %{activity: %{object: %{post_content: %{html_body: _} = c}}} ->
          {c, [:activity, :object, :post_content]}

        %{object_post_content: %{html_body: _} = c} ->
          {c, [:object_post_content]}

        %{post_content: %{html_body: _} = c} ->
          {c, [:post_content]}

        %{object: %{post_content: %{html_body: _} = c}} ->
          {c, [:object, :post_content]}

        _ ->
          warn(edge, "object did not match known patterns for keyword filter")
          {nil, nil}
      end

    if content && content_matches_keywords?(content, patterns) do
      if replace_with != false,
        do: put_in(edge, content_path, %Bonfire.Data.Social.PostContent{summary: replace_with}),
        else: true
    else
      false
    end
  end
end
