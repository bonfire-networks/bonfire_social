defmodule Bonfire.Social.Quotes do
  @moduledoc """
  Handles quote post requests and approvals following FEP-044f.

  Provides functionality for requesting permission to quote posts,
  accepting/rejecting requests, and verifying quote authorizations.
  """

  alias Bonfire.Social.Requests
  alias Bonfire.Social

  import Untangle
  use Arrows
  use Bonfire.Common.Utils
  use Bonfire.Common.Repo
  import Bonfire.Boundaries.Queries

  @doc "Counts visible quote posts linking to a thread, excluding pending requests."
  def count([in_thread: thread_id], opts) do
    query_thread_quotes(thread_id, opts)
    |> select([post], count(post.id))
    |> repo().one()
  end

  @doc "Lists visible quote posts in pages, with their authors preloaded."
  def list_paginated([in_thread: thread_id], opts) do
    query_thread_quotes(thread_id, opts)
    |> proload(created: [creator: [:profile, :character]])
    |> repo().many_maybe_paginated(true, opts)
  end

  @doc "A query of the ids of who quoted `quoted`: the creators of the posts `Tagged` with it, which is how a quote links to the post it quotes. Not boundarised: for a caller that composes it (eg. to keep the local ones)."
  def query_quoter_ids(quoted) do
    from(tagged in Bonfire.Tag.Tagged,
      join: created in Bonfire.Data.Social.Created,
      on: created.id == tagged.id,
      where: tagged.tag_id == ^uid(quoted),
      select: created.creator_id
    )
  end

  defp query_thread_quotes(thread_id, opts) do
    quoted_posts =
      from(tagged in Bonfire.Tag.Tagged,
        as: :tagged,
        join: replied in Bonfire.Data.Social.Replied,
        as: :replied,
        on: replied.id == tagged.tag_id,
        select: tagged.id
      )
      |> Bonfire.Social.Threads.filter(:in_thread, thread_id, ...)
      |> boundarise(tagged.tag_id, opts)

    from(post in Bonfire.Data.Social.Post,
      as: :main,
      where: post.id in subquery(quoted_posts)
    )
    |> boundarise(main.id, opts)
  end

  @behaviour Bonfire.Federate.ActivityPub.FederationModules
  def federation_module,
    do: [
      "QuoteRequest",
      {"Accept", "QuoteRequest"},
      {"Reject", "QuoteRequest"},
      {"Delete", "QuoteAuthorization"}
    ]

  def quote_verb, do: :quote
  def quote_verb_id, do: Bonfire.Boundaries.Verbs.get_id(quote_verb())

  @doc """
  Checks if a quote request has been made.

  ## Parameters

  - `subject`: The subject (requester)
  - `quote_post`: The quote post (instrument)
  - `quoted_object`: The quoted object

  ## Returns

  Boolean indicating if a quote request exists.

  ## Examples

      iex> Bonfire.Social.Quotes.requested?(quote_post, quoted_object)
      true
  """
  def requested?(quote_post, quoted_object),
    do: Requests.requested?(quote_post, quote_verb(), quoted_object)

  @doc """
  Requests permission to quote a post, checking boundaries and creating requests as needed.

  Returns a tuple with {approved_quotes, pending_quotes} where:
  - approved_quotes can be tagged immediately
  - pending_quotes need quote requests after post creation
  """
  def process_quotes(user, quoted_objects, opts \\ [])

  def process_quotes(user, quoted_objects, opts) when is_list(quoted_objects) do
    results = Enum.map(quoted_objects, &process_quote(user, &1, opts))

    approved = for {:auto_approve, _} = result <- results, do: elem(result, 1)
    pending = for {:request_needed, _} = result <- results, do: elem(result, 1)

    {approved, pending}
  end

  def process_quote(user, quoted_object, opts) do
    check_quote_permission(user, quoted_object, opts)
  end

  def check_quote_permission(user, quoted_object, _opts \\ []) do
    user_id = id(user)
    # quoted objects vary in type (not all have :created) — pruned per schema
    quoted_object = repo().maybe_preload(quoted_object, [:created], prune: true)

    cond do
      e(quoted_object, :created, :creator_id, nil) == user_id ||
          id(quoted_object) == user_id ->
        info(user_id, "User is quoting their own post")
        {:auto_approve, quoted_object}

      # nobody answers for the instance's service actor, so it approves every request at once, whoever asks
      made_by_service_actor?(quoted_object) ->
        info(user_id, "Quoting an object made by the service actor")
        {:auto_approve, quoted_object}

      # quoting shows the post, so both branches need `:read` too: `cannot_read` keeps the `:request` floor (to ask to follow or join), which must not let an excluded person ask to quote what they can't read
      Bonfire.Boundaries.can?(user, [:read, quote_verb()], quoted_object) ->
        info(user_id, "User has permission to annotate")
        {:auto_approve, quoted_object}

      # Check if user can make a request about the post (manual approval)
      Bonfire.Boundaries.can?(user, [:read, :request], quoted_object) ->
        info(user_id, "User needs to request")
        {:request_needed, quoted_object}

      true ->
        {:not_permitted, quoted_object}
    end
  end

  @doc """
  Whether the (loaded) `quoted_object` was created by the instance's service actor, which approves every quote request to what it made (eg. an event made from a link to a web page, which has no person to ask).

  Limitation: reads `created` as loaded (`check_quote_permission/3` loads it), and is false when the service actor module isn't there.
  """
  def made_by_service_actor?(quoted_object) do
    with creator_id when is_binary(creator_id) <- e(quoted_object, :created, :creator_id, nil),
         service_id when is_binary(service_id) <-
           maybe_apply(Bonfire.Federate.ActivityPub.AdapterUtils, :service_character_id, [],
             fallback_return: nil
           ) do
      creator_id == service_id
    else
      _ -> false
    end
  end

  @doc """
  Creates quote requests for pending quotes after the post has been created.
  """
  def create_quote_requests(user, pending_quotes, quote_post, opts \\ []) do
    pending_quotes
    |> info("pending quote requests")
    |> Enum.map(fn quoted_object ->
      create_quote_request(user, quoted_object, quote_post, opts)
    end)
    |> info("Created quote requests for pending quotes")
    |> Enum.reject(&match?({:error, _}, &1))
  end

  defp create_quote_request(user, quoted_object, quote_post, opts) do
    quoted_object =
      quoted_object
      |> repo().maybe_preload(created: [creator: [:character]])

    # Get the creator of the quoted object for notifications
    quoted_object_creator =
      e(quoted_object, :created, :creator, nil) ||
        e(quoted_object, :created, :creator_id, nil)

    # Store as a Request in our database and federate as QuoteRequest
    # subject: quote_post (can lookup creator from here)
    # table_id: :quote verb
    # object: quoted_object (the post being quoted)
    Requests.request(
      quote_post,
      quote_verb_id(),
      quoted_object,
      opts
      |> Keyword.put(:current_user, user)
      |> Keyword.put(:federation_module, __MODULE__)
      |> Keyword.put(:to_circles, [id(quoted_object_creator)])
      |> Keyword.put(:to_feeds, notifications: quoted_object_creator)
    )
    |> info("Created quote request on #{repo()}")
  end

  def requested(quote_object, quoted_object, opts \\ []) do
    Requests.get(
      quote_object,
      quote_verb_id(),
      quoted_object,
      opts |> Keyword.put(:skip_boundary_check, true)
    )
  end

  def accept_quote(quote_object, quoted_object, opts \\ []) do
    requested(quote_object, quoted_object, opts)
    |> info("got quote request to accept on #{repo()}")
    ~> accept_quote_request(quote_object, quoted_object, opts)
  end

  def accept_quote_request(request, quote_object, quoted_object, opts \\ []) do
    quote_object =
      quote_object
      |> repo().maybe_preload(created: [creator: [:character]])

    quoted_object =
      quoted_object
      |> repo().maybe_preload(created: [creator: [:character]])

    quote_post_author =
      e(quote_object, :created, :creator, nil) ||
        e(quote_object, :created, :creator_id, nil)

    quoted_object_creator =
      e(quoted_object, :created, :creator, nil) ||
        e(quoted_object, :created, :creator_id, nil)

    accept(request, quote_post_author, quoted_object_creator, opts)
  end

  def accept(request, quote_post_author \\ nil, quoted_object_creator \\ nil, opts) do
    # info(opts, "opts")

    with {:ok, %{edge: %{object: quoted_object, subject: quote_post}} = request} <-
           Requests.mark_accepted(request, opts) |> info("accepted_quote on #{repo()}"),
         # preload locality so `canonical_url(quoted_object)` below classifies without an
         # on-demand raise (quoted objects can be posts etc — pruned to what the schema has)
         quoted_object =
           repo().maybe_preload(quoted_object, [character: [:peered], created: [:peered]],
             prune: true
           ),
         # the request's subject comes with no creator, which is how this is called with just a request (eg. approving from the UI): without it a remote quote post has no author to send the Accept to, and it is skipped as if local
         quote_post =
           repo().maybe_preload(quote_post, [created: [creator: [:character]]], prune: true),
         quoted_object_creator =
           (quoted_object_creator ||
              e(request, :edge, :object, :created, :creator, nil) ||
              e(quoted_object, :created, :creator, nil) ||
              e(request, :edge, :object, :created, :creator_id, nil) ||
              e(quoted_object, :created, :creator_id, nil))
           # preload `character.peered` so the downstream `is_local?` checks (in
           # `Requests.ap_publish_activity`/federation) classify locality without an on-demand raise
           |> repo().maybe_preload(character: [:peered])
           |> info("determined_quoted_object_creator"),
         quote_post_author =
           (quote_post_author ||
              e(request, :edge, :subject, :created, :creator, nil) ||
              e(quote_post, :created, :creator, nil) ||
              e(request, :edge, :subject, :created, :creator_id, nil) ||
              e(quote_post, :created, :creator_id, nil))
           # settings: `Bonfire.Tag.tag_something` reads them to check which modules are enabled for the author
           |> repo().maybe_preload([:settings, character: [:peered]])
           |> info("determined_quote_post_author"),
         # asked before it is approved: only someone here has notifications to tell, and only an author who had to ask is told it was granted (one boundary query)
         author_to_tell? =
           Bonfire.Social.is_local?(quote_post_author) and
             not Bonfire.Boundaries.can?(quote_post_author, [:read, quote_verb()], quoted_object),
         {:ok, quote_post} <-
           update_quote_add(quote_post_author, quote_post, quoted_object, opts)
           |> repo().maybe_preload([:post_content, :activity])
           |> info("updated_quote"),
         _ <- if(author_to_tell?, do: tell_author_quote_approved(request, quote_post_author)),
         accept_result <-
           if(opts[:incoming] != true,
             do:
               Requests.ap_publish_activity(
                 quoted_object_creator,
                 {:accept_to, quote_post_author},
                 opts[:request_activity] || request
               )
               |> info("published_accept"),
             else: :ok
           ) do
      # FEP-044f: determine the QuoteAuthorization URL
      quoted_object_ap_id =
        opts[:quoted_object_ap_id] ||
          maybe_apply(
            Bonfire.Federate.ActivityPub.AdapterUtils,
            :federated_object_id,
            [quoted_object],
            fallback_return: nil
          )

      quote_authorization_url =
        case accept_result do
          # From local Accept publish (we're the quoted author)
          {:ok, url} when is_binary(url) ->
            url

          # From incoming Accept's result (we're the quote author)
          _ ->
            # For local-to-local: create QuoteAuthorization on-demand
            opts[:quote_authorization] ||
              create_quote_authorization(quoted_object_creator, quote_post, quoted_object_ap_id)
        end

      # Always store quoteAuthorization on local AP object when we have one
      if is_binary(quote_authorization_url) do
        store_quote_authorization_on_ap_object(
          quote_post,
          quote_authorization_url,
          quoted_object_ap_id
        )
      end

      if opts[:incoming] == true do
        # We're the quote post author receiving an Accept — send Update per FEP-044f
        # Include the quoted author in cc so their server receives the Update
        quoted_author_ap_id =
          case ActivityPub.Actor.get_cached(pointer: quoted_object_creator) do
            {:ok, actor} -> actor.ap_id
            _ -> nil
          end

        Social.maybe_federate_and_gift_wrap_activity(
          quote_post_author,
          quote_post,
          opts ++ [verb: :update, cc: List.wrap(quoted_author_ap_id)]
        )
        |> info("published_update_for_quote_post after acceptance")
      else
        # We're the quoted author — the quote author's server handles the Update
        {:ok, quote_post}
      end
    end
  end

  # the ask the author made, which only the author of what they quoted was told of, now reaches the author's own notifications too
  defp tell_author_quote_approved(request, quote_post_author) do
    with %{id: _} = activity <-
           request |> repo().maybe_preload(:activity) |> e(:activity, nil) do
      Bonfire.Social.FeedActivities.put_in_feeds_and_notify(
        Bonfire.Social.FeedActivities.get_publish_feed_ids(notifications: [quote_post_author]),
        activity,
        [quote_post_author]
      )
    end
  end

  defp create_quote_authorization(quoted_object_creator, quote_post, quoted_object_ap_id) do
    # preload `:peered` at source so `canonical_url(quote_post)` can classify locality without tripping the guard
    quote_post = repo().maybe_preload(quote_post, [created: [:peered]], prune: true)

    quote_post_ap_id =
      maybe_apply(
        Bonfire.Federate.ActivityPub.AdapterUtils,
        :federated_object_id,
        [quote_post],
        fallback_return: nil
      )

    with {:ok, actor} <- ActivityPub.Actor.get_cached(pointer: quoted_object_creator),
         {:ok, %{data: %{"id" => id}}} <-
           ActivityPub.quote_authorization(actor, quoted_object_ap_id, quote_post_ap_id) do
      id
    else
      _ -> nil
    end
  end

  defp quote_link_tag(quoted_object_ap_id) do
    %{
      "href" => quoted_object_ap_id,
      "type" => "Link",
      "rel" => "https://misskey-hub.net/ns#_misskey_quote",
      "mediaType" => "application/ld+json; profile=\"https://www.w3.org/ns/activitystreams\""
    }
  end

  defp store_quote_authorization_on_ap_object(quote_post, auth_url, quoted_object_ap_id)
       when is_binary(auth_url) do
    with {:ok, %{data: data} = ap_object} <-
           ActivityPub.Object.get_cached(pointer: quote_post) do
      existing_tags = data["tag"] || []

      has_quote_link? =
        Enum.any?(existing_tags, fn tag ->
          is_map(tag) and tag["rel"] == "https://misskey-hub.net/ns#_misskey_quote"
        end)

      updated_data =
        data
        |> Map.put("quoteAuthorization", auth_url)
        |> then(fn d ->
          if is_binary(quoted_object_ap_id),
            do: Map.put(d, "quote", quoted_object_ap_id),
            else: d
        end)
        |> then(fn d ->
          if is_binary(quoted_object_ap_id) and not has_quote_link?,
            do: Map.put(d, "tag", existing_tags ++ [quote_link_tag(quoted_object_ap_id)]),
            else: d
        end)

      ActivityPub.Object.do_update_existing(ap_object, %{data: updated_data})
      |> info("Stored quoteAuthorization, quote URL, and Link tag on AP object")
    else
      e -> warn(e, "Could not store quoteAuthorization on AP object")
    end
  end

  defp store_quote_authorization_on_ap_object(_, _, _), do: nil

  defp remove_quote_authorization_from_ap_object(quote_post) do
    with {:ok, %{data: data} = ap_object} <-
           ActivityPub.Object.get_cached(pointer: quote_post) do
      existing_tags = data["tag"] || []

      updated_data =
        data
        |> Map.delete("quoteAuthorization")
        |> Map.delete("quote")
        |> Map.put(
          "tag",
          Enum.reject(existing_tags, fn tag ->
            is_map(tag) and tag["rel"] == "https://misskey-hub.net/ns#_misskey_quote"
          end)
        )

      ActivityPub.Object.do_update_existing(ap_object, %{data: updated_data})
      |> info("Removed quoteAuthorization, quote, and Link tag from AP object after rejection")
    else
      e -> warn(e, "Could not remove quoteAuthorization from AP object")
    end
  end

  @doc """
  Returns quote-related AP fields (`quote`, `quoteAuthorization`, and Link tags) for an outgoing Note.
  Per FEP-044f, only the quoted author's server creates the QuoteAuthorization;
  the quote author's server uses the URL received from the Accept's `result`.
  """
  def ap_quote_fields(actor, post) do
    adapter_utils = maybe_module(Bonfire.Federate.ActivityPub.AdapterUtils)

    quoted_objects =
      Bonfire.Social.Tags.list_tags_quote(post)
      # preload each quoted object's locality assocs at SOURCE so the `canonical_url`/`is_local?` calls
      # below (on `first_quote` and in the `quote_tags` map) don't trip the preload-at-source guard —
      # a bare `Needle.Pointer` here resolves to its concrete object, which needs `:peered` to classify locality / build the object URL
      |> repo().maybe_preload([:peered], prune: true)
      |> debug("include_as_quotes")

    # Check if we have stored quote fields on the AP object (from Accept's result or previous federation)
    stored =
      case ActivityPub.Object.get_cached(pointer: post) do
        {:ok, %{data: %{"quote" => quote_url} = data}} when is_binary(quote_url) ->
          {quote_url, data["quoteAuthorization"]}

        _ ->
          nil
      end

    case quoted_objects do
      [first_quote | _] ->
        quoted_object_ap_id = adapter_utils && adapter_utils.federated_object_id(first_quote)

        auth =
          case stored do
            {_, url} when is_binary(url) ->
              # Use stored quoteAuthorization (from Accept's result)
              url

            _ ->
              # Fall back to creating/finding QuoteAuthorization locally
              # only when we're the quoted author's server
              if Bonfire.Social.is_local?(first_quote) do
                quote_post_ap_id = adapter_utils && adapter_utils.federated_object_id(post)

                case ActivityPub.quote_authorization(
                       actor,
                       quoted_object_ap_id,
                       quote_post_ap_id
                     ) do
                  {:ok, %{data: %{"type" => "QuoteAuthorization", "id" => id}}} -> id
                  _ -> nil
                end
              end
          end

        quote_tags =
          Enum.map(quoted_objects, fn quoted_object ->
            quote_link_tag(adapter_utils && adapter_utils.federated_object_id(quoted_object))
          end)

        {%{"quote" => quoted_object_ap_id, "quoteAuthorization" => auth}, quote_tags}

      _ ->
        # No quote tags found locally — check stored AP object data
        # (handles cross-instance scenarios where tags aren't in the local repo)
        case stored do
          {quote_url, auth_url} ->
            {%{"quote" => quote_url, "quoteAuthorization" => auth_url}, []}

          _ ->
            {%{}, []}
        end
    end
    |> debug("ap_quote_fields")
  end

  @doc """
  Separates quote Link tags from regular links in incoming AP tags.
  Fetches the quoted objects and returns them alongside remaining non-quote links.
  """
  def ap_extract_quote_tags(tags, opts \\ [])

  # `opts` go to the fetch of each quoted object: `addressed_to:` (the local actors the quoting post is addressed to) has it signed as one of them, so its origin serves what it shows that actor
  def ap_extract_quote_tags(tags, opts) when is_list(tags) do
    for %{"type" => "Link", "href" => url} = tag <- tags, reduce: {[], []} do
      {quotes, links} ->
        case tag["rel"] do
          "https://misskey-hub.net/ns#_misskey_quote" ->
            case maybe_apply(
                   Bonfire.Federate.ActivityPub.AdapterUtils,
                   :get_or_fetch_and_create_by_uri,
                   [url, opts],
                   fallback_return: {:error, :not_found}
                 ) do
              {:ok, quoted_object} ->
                debug(quoted_object, "fetched quoted object for link tag")
                {[quoted_object | quotes], links}

              e ->
                error(e, "could not fetch quoted object from #{url}")
                {quotes, links}
            end

          _ ->
            {quotes, [tag | links]}
        end
    end
    |> debug("separated quote tags and regular links")
  end

  def ap_extract_quote_tags(_, _opts), do: {[], []}

  def reject_quote(quote_object, quoted_object, opts \\ []) do
    # `verb:` here picks how the rejection federates, so it stays out of the request lookup, which would read it as the boundary verb to check
    with {:ok, request} <-
           requested(quote_object, quoted_object, Keyword.delete(opts, :verb))
           |> info("got quote request to reject"),
         {:ok, request} <- reject(request, quote_object, quoted_object, opts) do
      {:ok, request}
    end
  end

  @doc """
  Rejects a quote request.

  ## Parameters

  - `request`: The request to ignore
  - `opts`: Additional options

  ## Returns

  Result of the ignore operation.

  ## Examples

      iex> reject(request, current_user: user)
      {:ok, ignored_request}
  """
  def reject(request, opts) do
    # with the opts, so the lookup runs as the quoted post's author rather than as a guest
    Requests.requested(request, opts)
    |> info("request to reject")
    ~> reject(..., e(..., :edge, :subject, nil), e(..., :edge, :object, nil), opts)
  end

  def reject(request, quote_object, quoted_object, opts) do
    quote_object =
      (e(request, :edge, :subject, nil) ||
         quote_object)
      # preload `created.creator.character.peered` so the `is_local?(quote_object)` check below
      # classifies the quote post's locality without an on-demand (raising) preload
      |> repo().maybe_preload(created: [creator: [character: [:peered]]])

    quoted_object =
      (e(request, :edge, :object, nil) ||
         quoted_object)
      |> repo().maybe_preload(created: [creator: [:character]])

    quoted_object_creator =
      (e(request, :edge, :object, :created, :creator, nil) ||
         e(quoted_object, :created, :creator, nil) ||
         e(request, :edge, :object, :created, :creator_id, nil) ||
         e(quoted_object, :created, :creator_id, nil))
      |> info("determined_quoted_object_creator")

    # `verb:` picks how the rejection federates (`:delete` deletes the QuoteAuthorization instead of sending a Reject), and is not passed on, where it would mean a boundary verb or override the `:update` below
    {reject_verb, opts} = Keyword.pop(opts, :verb)

    with {:ok, request} <- Requests.mark_ignored(request, opts) |> info("ignored_quote_request"),
         {:ok, quote_object} <-
           update_quote_remove(quote_object, quoted_object) |> info("removed_quote_tag"),
         {:ok, _} <-
           federate_reject(reject_verb, request, quote_object, quoted_object)
           |> info("ap_rejected_quote_request"),
         _ <- remove_quote_authorization_from_ap_object(quote_object) do
      # Then send Update for the now-unauthorized quote post (only if this is a local quote_post) 
      if Bonfire.Social.is_local?(quote_object) do
        Social.maybe_federate_and_gift_wrap_activity(
          quoted_object_creator,
          quote_object,
          opts ++ [verb: :update]
        )
        |> info("published_update_for_quote_post after rejection")
      else
        {:ok, quote_object}
      end
    end
  end

  defp federate_reject(:delete, _request, quote_object, _quoted_object) do
    with {:ok, ap_quote_object} <-
           ActivityPub.Object.get_cached(pointer: quote_object)
           |> info("ap_quote_object"),
         {:ok, quote_auth} <-
           ActivityPub.Object.get_cached(ap_id: ap_quote_object.data["quoteAuthorization"])
           |> info("ap_quoteAuthorization"),
         {:ok, result} <-
           ActivityPub.delete(quote_auth,
             bcc: e(ap_quote_object, :data, "to", []) ++ e(ap_quote_object, :data, "cc", [])
           ) do
      {:ok, result}
    else
      {:error, :not_found} ->
        info("No quoteAuthorization found, nothing to delete")
        {:ok, :ignore}

      e ->
        error(e, "Error while attempting to federate the rejection")
    end
  end

  defp federate_reject(_reject, _request, quote_object, quoted_object) do
    quoted_object_creator =
      e(quoted_object, :created, :creator, nil) ||
        e(quoted_object, :created, :creator_id, nil)

    quote_post_author =
      e(quote_object, :created, :creator, nil) ||
        e(quote_object, :created, :creator_id, nil)

    with {:ok, ap_quoted_object} <-
           ActivityPub.Object.get_cached(pointer: quoted_object)
           |> info("ap_quoted_object"),
         {:ok, quoted_actor} <-
           if(quoted_object_creator,
             do:
               ActivityPub.Actor.get_cached(pointer: quoted_object_creator)
               |> info("quoted_object_creator"),
             else: err(quoted_object, "quoted_object_creator not found")
           ),
         {:ok, quote_actor} <-
           if(quote_post_author,
             do:
               ActivityPub.Actor.get_cached(pointer: quote_post_author)
               |> info("quote_post_author"),
             else: err(quote_object, "quote_post_author not found")
           ),
         %ActivityPub.Object{} = quote_request_activity <-
           ActivityPub.Object.fetch_latest_activity(quote_actor, ap_quoted_object, "QuoteRequest")
           |> info("latest") || {:error, :not_found},
         {:ok, result} <-
           ActivityPub.reject(%{
             actor: quoted_actor,
             # the requester's id, as the Reject is addressed to it (a whole actor map there is stored and sent as the `to`, which Mastodon doesn't read as the quoting account)
             # to: [quote_actor],
             to: [quote_actor.ap_id],
             object: quote_request_activity.data,
             local: true
           }) do
      {:ok, result}
    else
      {:error, :not_found} ->
        warn("No AP object found for the quote post, quoted post, or actor, so skip federation")
        {:ok, :ignore}

      e ->
        error(e, "Error while attempting to federate the rejection")
    end
  end

  def update_quote_add(subject, quote_post, quoted_object, _opts) do
    # info(subject, "update_quote_add subject (requester)")
    # info(quote_post, "update_quote_add quote_post (post with attached quote)")
    # info(quoted_object, "update_quote_add object (quoted post)")

    Bonfire.Tag.tag_something(
      subject,
      quote_post,
      [quoted_object],
      :skip_boundary_check
    )
  end

  def update_quote_remove(quote_post, quoted_object) do
    info(quote_post, "thing to remove tags from")
    info(quoted_object, "tags to remove from thing")

    Bonfire.Tag.Tagged.thing_tags_remove(quote_post, quoted_object)

    {:ok,
     quote_post
     |> repo().maybe_preload([:tags], force: true)}
  end

  @doc """
  Fetches the QuoteAuthorization for a quote post using fresh data.

  ## Parameters

  - `quote_post`: The quote post to get authorization for
  - `quoted_object`: The quoted object (optional - if not provided, gets first quoted object)

  ## Returns

  `{:ok, authorization}` if found, `{:error, :not_found}` otherwise.

  ## Examples

      iex> fetch_fresh_quote_authorization(quote_post)
      {:ok, %ActivityPub.Object{}}

      iex> fetch_fresh_quote_authorization(quote_post, quoted_object)
      {:ok, %ActivityPub.Object{}}
  """
  def fetch_fresh_quote_authorization(quote_post, quoted_object \\ nil) do
    # quoted_object = quoted_object || get_first_quoted_object(quote_post)
    # FIXME? do we need to do anything with quoted_object here?

    with {:ok, authorization} <- do_fetch_fresh_quote_authorization(quote_post, quoted_object) do
      {:ok, authorization}
    else
      nil ->
        # TODO? do we need something like this?
        #     with {:ok, fresh_object} <-
        #        ActivityPub.Federator.Fetcher.fetch_fresh_object_from_id(URIS.canonical_url(quote_post),
        #          return_tombstones: true
        #        )
        #        |> debug("fetched fresh object"),
        #        {:ok, authorization} <- do_fetch_fresh_quote_authorization(quote_post, quoted_object) do
        #         {:ok, authorization}
        #        end
        # else
        debug("No quoteAuthorization field in quote post")
        {:error, :not_found}

      # end
      other ->
        other
    end
  end

  defp do_fetch_fresh_quote_authorization(quote_post, _quoted_object) do
    with {:ok, %{data: ap_json}} <-
           ActivityPub.Object.get_cached(pointer: quote_post) |> debug("quote_ap_json"),
         quote_auth_url when is_binary(quote_auth_url) <- ap_json["quoteAuthorization"],
         {:ok, authorization} <-
           ActivityPub.Federator.Fetcher.fetch_fresh_object_from_id(quote_auth_url,
             return_tombstones: true
           )
           |> debug("fetched fresh authorization") do
      {:ok, authorization}
    end
  end

  @doc """
  Verifies that a quote authorization is valid.

  ## Parameters

  - `quote_post`: The quote post to verify authorization for
  - `quoted_object`: The quoted object (optional - will call get_quote_authorization to get it)

  ## Returns

  - `{:ok, :valid}` if authorization exists and is valid
  - `{:error, :invalid}` if authorization exists but is invalid (wrong signatures, etc)
  - `{:error, :revoked}` if authorization was deleted/revoked or network errors

  ## Examples

      iex> Bonfire.Social.Quotes.verify_quote_authorization(quote_post)
      {:ok, :valid}

      iex> Bonfire.Social.Quotes.verify_quote_authorization(quote_post, quoted_object)
      {:error, :invalid}
  """
  def verify_quote_authorization(quote_post, quoted_object \\ nil, authorization \\ nil) do
    quoted_object =
      (quoted_object || get_first_quoted_object(quote_post))
      |> info("quoted_object for verification")

    case authorization || fetch_fresh_quote_authorization(quote_post, quoted_object) do
      {:ok, authorization} ->
        case ActivityPub.Object.is_deleted?(authorization) do
          true ->
            {:not_authorized, "Quote authorization was revoked"}

          false ->
            case verify_authorization_data(authorization, quote_post, quoted_object) do
              {:ok, :valid} -> {:ok, :authorization_verified}
              {:error, reason} -> {:not_authorized, reason}
            end
        end

      {:error, :network_error} ->
        {:error, "Network error fetching quote authorization"}

      {:error, :forbidden} ->
        {:error, "The quoted post's instance refused to give us the quote authorization"}

      {:error, :not_found} ->
        {:not_authorized, "Quote authorization not found"}

      {:error, other} ->
        err(other, "Unexpected error fetching quote authorization")
    end
    |> case do
      {:not_authorized, reason} ->
        info(reason, "Quote authorization invalid or revoked, removing quote tag if present")
        reject_quote(quote_post, quoted_object)

        {:not_authorized, reason}

      other ->
        other
    end
  end

  defp get_first_quoted_object(quote_post) do
    quote_tags = Bonfire.Social.Tags.list_tags_quote(quote_post)

    case quote_tags do
      [first_tag | _] -> first_tag
      [] -> nil
    end
  end

  defp verify_authorization_data(%{data: auth_data}, quote_post, quoted_object) do
    quote_post = repo().maybe_preload(quote_post, [:created])
    quoted_object = repo().maybe_preload(quoted_object, [:created])

    quoted_object_creator_id =
      e(quoted_object, :created, :creator_id, nil) || id(quoted_object)

    quote_post = repo().maybe_preload(quote_post, :peered)
    quoted_object = repo().maybe_preload(quoted_object, :peered)

    with quote_ap_id when is_binary(quote_ap_id) <-
           maybe_apply(Bonfire.Federate.ActivityPub.AdapterUtils, :get_object_ap_id, [quote_post],
             fallback_return: nil
           ),
         quoted_ap_id when is_binary(quoted_ap_id) <-
           maybe_apply(
             Bonfire.Federate.ActivityPub.AdapterUtils,
             :get_object_ap_id,
             [quoted_object],
             fallback_return: nil
           ),
         {:ok, quoted_actor} <- ActivityPub.Actor.get_cached(pointer: quoted_object_creator_id) do
      cond do
        # Check that authorization references correct objects
        auth_data["interactingObject"] != quote_ap_id ->
          error(
            auth_data["interactingObject"],
            "authorization object does not match quote post ID"
          )

          error(quote_ap_id, "Quote post ID does not match authorization object")

        auth_data["interactionTarget"] != quoted_ap_id ->
          error(
            auth_data["interactionTarget"],
            "authorization target does not match quote post ID"
          )

          error(
            quoted_ap_id,
            "Quoted object ID does not match authorization target"
          )

        # Check that authorization is signed by quoted object's creator
        auth_data["attributedTo"] != quoted_actor.ap_id ->
          error(
            auth_data["attributedTo"],
            "Authorization actor does not match quoted object's creator"
          )

        true ->
          {:ok, :valid}
      end
    else
      e ->
        error(e, "Error loading objects for authorization verification")
    end
  end

  #### ActivityPub integration

  def ap_publish_activity(
        subject,
        _verb,
        request
      ) do
    info(request, "Publishing QuoteRequest activity")

    request =
      repo().maybe_preload(request,
        # :pointer,
        edge: [:object, subject: [created: [:creator]]]
      )

    error_msg = l("Could not federate the quote request")

    # Get the creator of the quote post (which is the subject in our new structure)
    quote_post =
      e(request, :edge, :subject, nil)

    quoted_object = e(request, :edge, :object, nil) || e(request, :edge, :object_id, nil)

    with {:ok, actor} <-
           ActivityPub.Actor.get_cached(
             pointer:
               subject || e(quote_post, :created, :creator, nil) ||
                 e(quote_post, :created, :creator_id, nil)
           )
           |> info("quote_actor"),
         # refetched when its AP row was pruned (`ActivityPub.Pruner`) but we still hold the post
         {:ok, ap_quoted_object} <-
           maybe_apply(
             Bonfire.Federate.ActivityPub.AdapterUtils,
             :ap_object_for_federation,
             [quoted_object],
             fallback_return: {:error, :not_found}
           )
           |> info("quoted_object for #{inspect(quoted_object)}"),
         {:ok, instrument} <-
           ActivityPub.Object.get_cached(pointer: id(quote_post))
           |> info("quote post for #{inspect(quote_post)}"),
         {:ok, activity} <-
           ActivityPub.quote_request(%{
             actor: actor,
             object: ap_quoted_object,
             instrument: instrument,
             local: true
           })
           |> info("created AP quote request") do
      {:ok, activity}
    else
      {:error, :not_found} ->
        info("Actor, Object, or Quote Post not found", error_msg)
        {:ok, :ignore}

      {:reject, reason} ->
        {:reject, reason}

      e ->
        err(e, error_msg)
        raise error_msg
    end
  end

  def ap_receive_activity(
        _subject,
        %{data: %{"type" => "QuoteRequest", "actor" => actor} = data} = quote_request_activity,
        quoted_object
      ) do
    info(data, "Received QuoteRequest activity")
    # info(quoted_object, "quoted_object")

    # Extract request details and create local request
    with {:ok, requester} <-
           maybe_apply(
             Bonfire.Federate.ActivityPub.AdapterUtils,
             :get_or_fetch_character_by_ap_id,
             [actor],
             fallback_return: {:error, :not_found}
           ),
         %{} = quoted_object <-
           quoted_object
           |> repo().maybe_preload(pointer: [:created])
           |> info("loaded quoted object"),
         quoted_object_creator =
           e(quoted_object, :pointer, :created, :creator, nil) ||
             e(quoted_object, :pointer, :created, :creator_id, nil),
         {:ok, quoted_actor} <-
           if(quoted_object_creator,
             do:
               ActivityPub.Actor.get_cached(pointer: quoted_object_creator)
               |> info("quoted_object_creator"),
             else: err(quoted_object, "quoted_object_creator not found")
           ) do
      case check_quote_permission(requester, quoted_object)
           |> info("checked_quote_permission") do
        {:auto_approve, quoted_object} ->
          with {:ok, quote_post} <-
                 maybe_apply(
                   Bonfire.Federate.ActivityPub.AdapterUtils,
                   :return_pointable,
                   [data["instrument"]],
                   fallback_return: {:error, :not_found}
                 )
                 |> info("prepared quote post"),
               %{} = quoted_post <- e(quoted_object, :pointer, nil),
               {:ok, request} <-
                 create_quote_request(requester, quoted_post, quote_post, incoming: true)
                 |> info("prepared quote request to auto-accept"),
               # Auto-approve and tag the quote post
               {:ok, _updated} <-
                 accept_quote_request(request, quote_post, quoted_post,
                   incoming: false,
                   request_activity: quote_request_activity
                 )
                 |> info("Auto-accepted quote request and updated quote post") do
            {:ok, request}
          else
            e ->
              err(e, "Error processing incoming quote post")
          end

        {:request_needed, quoted_object} ->
          with {:ok, quote_post} <-
                 maybe_apply(
                   Bonfire.Federate.ActivityPub.AdapterUtils,
                   :return_pointable,
                   [data["instrument"]],
                   fallback_return: {:error, :not_found}
                 )
                 |> info("prepared quote post") do
            # Save request in our system for manual approval
            info("WIP: send notification of request to user")

            create_quote_request(requester, e(quoted_object, :pointer, nil), quote_post,
              incoming: true
            )
          else
            e ->
              err(e, "Error processing incoming quote post")
          end

        {:not_permitted, _quoted_object} ->
          # Send Reject
          ActivityPub.reject(%{
            actor: quoted_actor,
            to: [data["actor"]],
            object: data,
            local: true
          })
          |> info("Rejected quote request")
      end
    else
      {:error, e} ->
        info(e, "QuoteRequest error")
        err(e, "Error processing incoming QuoteRequest")

      e ->
        info(e, "unexpected")
        err(e, "Unexpected error processing incoming QuoteRequest")
    end
  end

  @doc """
  The Bonfire object (with `peered` loaded) that the AP id of a quoted object stands for, found from its AP row or, once `ActivityPub.Pruner` deleted that, from its `Peered` canonical URI. Returns `{:ok, object}` or `{:error, :not_found}`.

  Limitations: only finds objects Bonfire holds (a remote one it never ingested is not fetched), and loads without a boundary check, so it is for activities already addressed to us.
  """
  def quoted_object_by_ap_id(ap_id) do
    with pointer_id when is_binary(pointer_id) <-
           maybe_apply(
             Bonfire.Federate.ActivityPub.AdapterUtils,
             :pointer_id_from_ap_object,
             [ap_id],
             fallback_return: nil
           ),
         {:ok, object} <- Bonfire.Common.Needles.get(pointer_id, skip_boundary_check: true) do
      {:ok, repo().maybe_preload(object, :peered)}
    else
      _ -> {:error, :not_found}
    end
  end

  def ap_receive_activity(
        _subject,
        %{data: %{"type" => "Accept"}} = accept_activity,
        %{
          data: %{
            "type" => "QuoteRequest",
            "instrument" => quote_post,
            "object" => quoted_object_id
          }
        } = request_activity
      ) do
    info(accept_activity, "Received Accept for QuoteRequest")
    info(request_activity, "QuoteRequest object being accepted")

    # FEP-044f: extract QuoteAuthorization URL from Accept's result
    quote_authorization =
      accept_activity.data["result"]
      |> info("Extracted quoteAuthorization URL from Accept result")

    with {:ok, local_quote_post} <-
           ActivityPub.Object.get_cached(ap_id: quote_post)
           |> repo().maybe_preload(pointer: [:created])
           |> info("Found local quote post"),
         {:ok, quoted_object} <-
           quoted_object_by_ap_id(quoted_object_id)
           |> info("loaded quoted object"),
         {:ok, local_quote_post} <-
           accept_quote(local_quote_post.pointer, quoted_object,
             incoming: true,
             request_activity: request_activity,
             quote_authorization: quote_authorization,
             quoted_object_ap_id: quoted_object_id
           )
           |> info("Updated local quote post with authorization") do
      {:ok, local_quote_post}
    else
      {:error, :not_found} ->
        err("Could not find local quote post or quoted object for Accept")
        {:error, "Quote post or quoted object not found locally"}

      e ->
        err(e, "Error processing Accept for QuoteRequest")
    end
  end

  def ap_receive_activity(
        _subject,
        %{data: %{"type" => "Reject"}} = _activity,
        %{
          data: %{
            "type" => "QuoteRequest",
            "instrument" => quote_post,
            "object" => quoted_object_id
          }
        } = quote_request_object
      ) do
    info(quote_request_object, "Received Reject for QuoteRequest")

    with {:ok, local_quote_post} <-
           ActivityPub.Object.get_cached(ap_id: quote_post)
           |> repo().maybe_preload(pointer: [:created])
           |> info("Found local quote post"),
         {:ok, quoted_object} <-
           quoted_object_by_ap_id(quoted_object_id)
           |> info("loaded quoted object"),
         # quoted_object_creator = e(quoted_object, :pointer, :created, :creator, nil) || e(quoted_object, :pointer, :created, :creator_id, nil),
         #  quote_post_creator =
         #    e(local_quote_post, :pointer, :created, :creator, nil) ||
         #      e(local_quote_post, :pointer, :created, :creator_id, nil),
         {:ok, updated_quote_post} <-
           reject_quote(local_quote_post.pointer, quoted_object)
           |> info("Updated local quote post with rejection") do
      {:ok, updated_quote_post}
    else
      {:error, :not_found} ->
        err("Could not find local quote post or quoted object for Reject")
        {:error, "Quote post or quoted object not found locally"}

      e ->
        err(e, "Error processing Reject for QuoteRequest")
    end
  end

  def ap_receive_activity(
        _subject,
        %{data: %{"type" => "Delete"}} = _activity,
        %{data: %{"type" => "QuoteRequest"}} = object
      ) do
    info(object, "Received Delete for QuoteRequest")

    ap_receive_activity(
      _subject,
      %{data: %{"type" => "Reject"}} = _activity,
      object
    )
  end

  def ap_receive_activity(_subject, activity, _object) do
    info(activity, "Unhandled quote activity")
    {:ignore, "Not a quote-related activity"}
  end
end
