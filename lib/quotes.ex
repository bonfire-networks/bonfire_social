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

  # what `ActivityPub.Federator.Transformer.fix_quote/2` marks a quote with: the first when it came as FEP-044f's `quote`, the second for all the older conventions
  @fep_044f_quote_rel "https://w3id.org/fep/044f#quote"
  @misskey_quote_rel "https://misskey-hub.net/ns#_misskey_quote"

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

  Takes loaded objects or their ids. An id costs a query to load it, as the author has to be known to ask and notify them.

  Returns a tuple with {approved_quotes, pending_quotes} where:
  - approved_quotes can be tagged immediately
  - pending_quotes need quote requests after post creation
  """
  def process_quotes(user, quoted_objects, opts \\ [])

  def process_quotes(user, quoted_objects, opts) when is_list(quoted_objects) do
    results =
      quoted_objects
      |> Enum.flat_map(&loaded_quoted_object/1)
      # the same object can be given as an id and also found from its URL in the text
      |> Enum.uniq_by(&id/1)
      |> Enum.map(&process_quote(user, &1, opts))

    approved = for {:auto_approve, _} = result <- results, do: elem(result, 1)
    pending = for {:request_needed, _} = result <- results, do: elem(result, 1)

    {approved, pending}
  end

  # loads without a boundary check, as `check_quote_permission/3` then checks that the user may read and quote it
  defp loaded_quoted_object(id) when is_binary(id) do
    case Bonfire.Common.Needles.get(id, skip_boundary_check: true) do
      {:ok, object} ->
        [object]

      other ->
        warn(other, "Could not find the object to quote: #{id}")
        []
    end
  end

  defp loaded_quoted_object(object), do: [object]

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
        if by_remote_author?(quoted_object) do
          # their server still has to be asked: it approves at once, and its Accept has the authorization that other instances check before they show the quote
          info(user_id, "User has permission to quote a remote object, so request it")
          {:request_needed, quoted_object}
        else
          info(user_id, "User has permission to annotate")
          {:auto_approve, quoted_object}
        end

      # Check if user can make a request about the post (manual approval)
      Bonfire.Boundaries.can?(user, [:read, :request], quoted_object) ->
        info(user_id, "User needs to request")
        {:request_needed, quoted_object}

      true ->
        {:not_permitted, quoted_object}
    end
  end

  # asks the creator rather than the object, as a local post imported from elsewhere keeps a `Peered` row with its original URL, which makes the object itself read as remote
  defp by_remote_author?(quoted_object) do
    quoted_object =
      repo().maybe_preload(
        quoted_object,
        [:peered, created: [creator: [character: [:peered]]]],
        prune: true
      )

    not Bonfire.Social.is_local?(e(quoted_object, :created, :creator, nil) || quoted_object)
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

  @doc """
  Creates requests that are accepted already, for the `approved_quotes` that `quote_post` was published with, because the `user` may quote those posts without asking. They tell each quoted author of the quote, and are what `reject_quote/3` looks up to take it back.

  None is made for one's own posts, nor for what the instance's service actor made, which has nobody to tell. They aren't federated, as nobody has to be asked.
  """
  def create_accepted_quote_requests(user, approved_quotes, quote_post, opts \\ []) do
    for quoted_object <- approved_quotes, not needs_no_approval?(user, quoted_object) do
      with {:ok, request} <-
             create_quote_request(
               user,
               quoted_object,
               quote_post,
               Keyword.put(opts, :skip_federation, true)
             ) do
        Requests.mark_accepted(request, opts)
      end
    end
    |> info("Created accepted quote requests")
  end

  @doc """
  Does the same for a post that `quoter` made on another instance, for those of the quotes it was received with that are of posts by people here. A server that doesn't know about approvals never sends a `QuoteRequest`, so without this the quoted author would not be told. When one does come, it finds this request.

  Costs reading the received object's tags, and for one with tags, who made them.
  """
  def ap_receive_quotes(quoter, quote_post) do
    quote_post = repo().maybe_preload(quote_post, [:tags], prune: true)

    if e(quote_post, :tags, []) != [] do
      quoted_here =
        quote_post
        |> Bonfire.Social.Tags.list_tags_quote()
        |> Enum.reject(&by_remote_author?/1)

      create_accepted_quote_requests(quoter, quoted_here, quote_post, incoming: true)
    end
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

  @doc """
  The AP ids of the people on other instances that `post` is tied to by a quote, whatever was answered to the request: the authors it asked to quote, and those who asked to quote it. Their server has the post, from our `QuoteRequest` or because it fetched it to quote it, so it needs its edits and deletion too, even when nobody there follows the post's author.

  Costs two queries on every edit and deletion of a post, plus who made the other posts when there are any. Limitation: finds nobody for the other post once that was deleted here.
  """
  def quote_participants_ap_ids(post) do
    opts = [skip_boundary_check: true]

    (Requests.all_objects_by_subject(post, quote_verb_id(), opts) ++
       Requests.all_subjects_by_object(post, quote_verb_id(), opts))
    |> Enum.reject(&is_nil/1)
    |> repo().maybe_preload([:created], prune: true)
    |> Enum.map(&e(&1, :created, :creator_id, nil))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> ActivityPub.Actor.list_cached()
    |> Enum.reject(& &1.local)
    |> Enum.map(& &1.ap_id)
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
      "rel" => @misskey_quote_rel,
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
          is_map(tag) and tag["rel"] in [@fep_044f_quote_rel, @misskey_quote_rel]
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
            is_map(tag) and tag["rel"] in [@fep_044f_quote_rel, @misskey_quote_rel]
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
                       quoted_author_actor(first_quote) || actor,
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
  Adds `quote` to an outgoing AP `object` that is published with `pending_quotes` (objects that still need their author's approval), unless it has an approved one. Their server needs it to approve the quote: Mastodon can't when it already received the post without it (eg. for a follower).

  Only that field, with no `quoteAuthorization` nor Link tag: servers that check approvals show the quote as pending, and others don't show it. Limitation: `quote` holds one object, so only the first pending quote is named.
  """
  def ap_put_pending_quote(object, [pending_quote | _]) do
    # a quoted object that was never federated has no AP id yet, and its URL depends on its locality
    pending_quote = repo().maybe_preload(pending_quote, [:peered], prune: true)

    case maybe_apply(
           Bonfire.Federate.ActivityPub.AdapterUtils,
           :federated_object_id,
           [pending_quote],
           fallback_return: nil
         ) do
      ap_id when is_binary(ap_id) -> Map.put_new(object, "quote", ap_id)
      _ -> object
    end
  end

  def ap_put_pending_quote(object, _), do: object

  # an authorization is its author's: other instances refuse one by anybody but the author of the quoted post
  defp quoted_author_actor(quoted_object) do
    quoted_object = repo().maybe_preload(quoted_object, [:created], prune: true)

    with creator_id when is_binary(creator_id) <- e(quoted_object, :created, :creator_id, nil),
         {:ok, actor} <- ActivityPub.Actor.get_cached(pointer: creator_id) do
      actor
    else
      _ -> nil
    end
  end

  @doc """
  Separates the quotes declared in an incoming post's AP `tags` from its regular links, fetching each quoted object.

  Returns `{quotes, refused_urls, links}`:
  - `quotes`: the quoted objects to embed now: the `quoter`'s own, and those whose policy lets them quote or that have no quote policy (see `quotable_by/2`), whichever field or tag the quote came in. In a post that declares no quote, a tag linking to an AP object (FEP-e232, with no quote `rel`) counts as one
  - `refused_urls`: the URLs of the other quotes, to show as links. The ones with an authorization become quotes once that was checked, see `queue_authorization_check/2`
  - `links`: the tags that are regular links

  Options:
  - `quote_post_id:` the post, when this is an edit of it. An edit only keeps quotes the post still has, so that it can't bring back one that was rejected or revoked: only a valid authorization adds a quote
  - `authorized?:` whether the post says it has an authorization, so an edit keeps its quote while that is checked again
  - the others go to the fetch of each quoted object: `addressed_to:` (the local actors the quoting post is addressed to) has it signed as one of them, so its origin serves what it shows that actor

  Limitations: FEP-044f wants an authorization for every quote but one's own, so going by the policy, or by there being none, is more lenient than it allows. A server that doesn't know about authorizations can't ask for one, so its quotes of posts that need approval are only links, and its edits can't add a quote.
  """
  def ap_extract_quote_tags(quoter, tags, opts \\ [])

  def ap_extract_quote_tags(quoter, tags, opts) when is_list(tags) do
    {own_opts, fetch_opts} = Keyword.split(opts, [:quote_post_id, :authorized?])
    quote_post_id = own_opts[:quote_post_id]

    {quote_links, links} =
      for(%{"type" => "Link", "href" => _} = tag <- tags, do: tag)
      |> Enum.split_with(&(&1["rel"] in [@fep_044f_quote_rel, @misskey_quote_rel]))

    # with no declared quote, a tag that links to an AP object is treated as one, as a link in the text is
    {quote_links, links} =
      if quote_links == [],
        do: Enum.split_with(links, &links_to_ap_object?/1),
        else: {quote_links, links}

    {quotes, refused_urls} =
      for %{"href" => url} <- Enum.uniq_by(quote_links, & &1["href"]), reduce: {[], []} do
        {quotes, refused_urls} ->
          case get_or_fetch_quoted(url, fetch_opts) do
            {:ok, quoted_object} ->
              embed? =
                needs_no_approval?(quoter, quoted_object) or
                  if(quote_post_id,
                    do:
                      already_quoted?(quote_post_id, quoted_object) and
                        (own_opts[:authorized?] == true or
                           quotable_unasked?(quoter, quoted_object)),
                    else: quotable_unasked?(quoter, quoted_object)
                  )

              if embed?,
                do: {[quoted_object | quotes], refused_urls},
                else: {quotes, [url | refused_urls]}

            e ->
              error(e, "could not fetch quoted object from #{url}")
              {quotes, [url | refused_urls]}
          end
      end

    {quotes, refused_urls, links}
    |> debug("separated quotes, refused quotes and regular links")
  end

  def ap_extract_quote_tags(_quoter, _, _opts), do: {[], [], []}

  # a FEP-e232 object link
  defp links_to_ap_object?(%{"mediaType" => media_type}) when is_binary(media_type),
    do: String.contains?(media_type, "ld+json")

  defp links_to_ap_object?(_), do: false

  defp get_or_fetch_quoted(url, opts \\ []) do
    maybe_apply(
      Bonfire.Federate.ActivityPub.AdapterUtils,
      :get_or_fetch_and_create_by_uri,
      # the quoted post as an incoming post names it, so an id rather than a link from a person
      [url, Keyword.put(opts, :exact_id, true)],
      fallback_return: {:error, :not_found}
    )
  end

  @doc """
  Of the objects a remote post by `quoter` links to in its text, those to embed as quotes: their own, those whose policy lets them quote, and remote ones with no quote policy (eg. from PeerTube), whose software gave the author no way to say. Unlike `check_quote_permission/3`, it doesn't say that the author's server must still be asked, as that is up to the quoter's server.
  """
  def quotable_by(quoter, objects) do
    Enum.filter(objects, &(needs_no_approval?(quoter, &1) or quotable_unasked?(quoter, &1)))
  end

  defp quotable_unasked?(quoter, quoted_object) do
    policy_allows?(quoter, quoted_object) or no_policy?(quoter, quoted_object)
  end

  # whether a remote post that the `quoter` or anyone here may read says nothing about who may quote it. An approval list that is empty is the same as none (FEP-044f). A local object always has a policy, its boundary. Neither has an actor, which is no post to quote.
  defp no_policy?(nil, _quoted_object), do: false

  defp no_policy?(quoter, quoted_object) do
    with true <- by_remote_author?(quoted_object),
         {:ok, %{data: %{"type" => type} = data}} <-
           ActivityPub.Object.get_cached(pointer: id(quoted_object)),
         false <- type in ActivityPub.Config.supported_actor_types() do
      policy = e(data, "interactionPolicy", "canQuote", nil)

      List.wrap(e(policy, "automaticApproval", [])) == [] and
        List.wrap(e(policy, "manualApproval", [])) == [] and
        (Bonfire.Boundaries.can?(:local, :read, quoted_object) == true or
           Bonfire.Boundaries.can?(quoter, :read, quoted_object) == true)
    else
      _ -> false
    end
  end

  # one's own post, or something the instance's service actor made, which has nobody to ask
  defp needs_no_approval?(nil, _quoted_object), do: false

  defp needs_no_approval?(user, quoted_object) do
    quoted_object = repo().maybe_preload(quoted_object, [:created], prune: true)

    id(user) in [e(quoted_object, :created, :creator_id, nil), id(quoted_object)] or
      made_by_service_actor?(quoted_object)
  end

  defp policy_allows?(nil, _quoted_object), do: false

  defp policy_allows?(user, quoted_object) do
    verbs = [:read, quote_verb()]

    # a remote post that anyone may quote grants that to the people here only (see `AdapterUtils.ap_incoming_interaction_policy_to_verb_grants/2`), as other instances go by the policy itself, so when it says so for all of them it says so for this remote person too
    Bonfire.Boundaries.can?(user, verbs, quoted_object) == true or
      (by_remote_author?(quoted_object) and
         Bonfire.Boundaries.can?(:local, verbs, quoted_object) == true)
  end

  defp already_quoted?(quote_post_id, quoted_object) do
    from(tagged in Bonfire.Tag.Tagged,
      where: tagged.id == ^quote_post_id and tagged.tag_id == ^id(quoted_object)
    )
    |> repo().exists?()
  end

  @doc """
  Adds a link to each quoted URL that isn't embedded to the `html` of an incoming post, unless the text already links to it (by its AP id, or its web page as Mastodon does) or has a fallback link of its own (`quote-inline`).
  """
  def link_refused_quotes(html, []), do: html

  def link_refused_quotes(html, refused_urls) do
    with {:ok, document} <- Floki.parse_fragment(html || ""),
         [] <- Floki.find(document, ".quote-inline") do
      linked =
        document
        |> Floki.attribute("a", "href")
        |> MapSet.new(&URIs.normalise_for_comparison/1)

      refused_urls
      |> Enum.reject(fn url ->
        Enum.any?([url, web_url(url)], &(URIs.normalise_for_comparison(&1) in linked))
      end)
      |> Enum.filter(&String.starts_with?(&1, ["https://", "http://"]))
      |> Enum.map_join(fn url ->
        escaped = url |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
        ~s(<p class="quote-inline">RE: <a href="#{escaped}">#{escaped}</a></p>)
      end)
      |> then(&"#{html}#{&1}")
    else
      _ -> html
    end
  end

  defp web_url(ap_id) do
    with {:ok, %{data: data}} <- ActivityPub.Object.get_cached(ap_id: ap_id) do
      maybe_apply(Bonfire.Federate.ActivityPub.AdapterUtils, :ap_object_web_url, [data],
        fallback_return: nil
      )
    else
      _ -> nil
    end
  end

  @doc """
  Queues a check of the quote authorization that an incoming post (`post_data`, its AP JSON) says it has, for each quote it declares. The post was made as `quote_post_id`. Does nothing when there is no authorization.
  """
  def queue_authorization_check(%{"quoteAuthorization" => auth_url} = post_data, quote_post_id)
      when is_binary(auth_url) do
    for %{"type" => "Link", "rel" => @fep_044f_quote_rel, "href" => quoted_url} <-
          List.wrap(post_data["tag"]) do
      %{"quote_post_id" => id(quote_post_id), "quoted_url" => quoted_url}
      |> Bonfire.Social.QuoteAuthorizationWorker.new()
      |> Oban.insert()
    end
  end

  def queue_authorization_check(_post_data, _quote_post_id), do: []

  @doc """
  Checks the authorization of an incoming post's quote, then embeds the quote if it is valid, or removes it if it isn't (eg. it was revoked before an edit).

  An authorization that isn't valid wins over a policy that allows the quote, as that is how a revoked one shows.

  Sends nothing and leaves any request to quote as it is, since a failed check of what someone else sent is not the quoted author's answer. Returns `{:error, reason}` when it couldn't be checked, so it can be tried again.
  """
  def apply_authorization_check(quote_post_id, quoted_url) do
    with {:ok, quote_post} <-
           Bonfire.Common.Needles.get(quote_post_id, skip_boundary_check: true),
         # with `peered`, as checking what the quoter may do needs to know if they are local, and `settings`, as tagging checks what they have enabled
         quote_post =
           repo().maybe_preload(quote_post,
             created: [creator: [:settings, character: [:peered]]]
           ),
         {:ok, quoted_object} <- get_or_fetch_quoted(quoted_url) do
      quoter = e(quote_post, :created, :creator, nil)

      if needs_no_approval?(quoter, quoted_object) do
        {:ok, :not_needed}
      else
        case check_quote_authorization(quote_post, quoted_object) do
          {:ok, _} = valid ->
            with {:ok, _} <- update_quote_add(quoter, quote_post, quoted_object, []), do: valid

          {:not_authorized, _reason} = refused ->
            update_quote_remove(quote_post, quoted_object)
            refused

          other ->
            other
        end
      end
    end
  end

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

    # FEP-044f: what was accepted is revoked by deleting its authorization, as a Reject doesn't make that invalid for whoever checks it again. Only for a post by someone here, as the authorization is its author's
    reject_verb =
      reject_verb ||
        if(e(request, :accepted_at, nil) && not by_remote_author?(quoted_object), do: :delete)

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
          # the post is its author's to update, and nothing is sent in the name of a quoted author on another instance
          e(quote_object, :created, :creator, nil) || quoted_object_creator,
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
         authorization_url when is_binary(authorization_url) <-
           ap_quote_object.data["quoteAuthorization"] || {:error, :not_found},
         {:ok, quote_auth} <-
           ActivityPub.Object.get_cached(ap_id: authorization_url)
           |> info("ap_quoteAuthorization"),
         {:ok, result} <-
           ActivityPub.delete(quote_auth,
             # who quoted, and whom they addressed the quote to
             bcc:
               Enum.uniq(
                 List.wrap(ActivityPub.Object.actor_id_from_data(ap_quote_object.data)) ++
                   List.wrap(e(ap_quote_object, :data, "to", [])) ++
                   List.wrap(e(ap_quote_object, :data, "cc", []))
               )
           ) do
      {:ok, result}
    else
      {:error, :already_deleted} ->
        {:ok, :ignore}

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
           fetch_authorization(quote_auth_url)
           |> debug("fetched fresh authorization") do
      {:ok, authorization}
    end
  end

  # the document as its origin serves it now, not stored: fetching it as an object would take it for a post, refused for having no recipients, which FEP-044f's authorizations don't have
  defp fetch_authorization(url) do
    if String.starts_with?(url, ActivityPub.Web.base_url()) do
      ActivityPub.Object.get_cached(ap_id: url)
    else
      with {:ok, %{} = data} <-
             ActivityPub.Federator.Fetcher.fetch_remote_object_from_id(url,
               return_tombstones: true
             ) do
        {:ok, %{data: data}}
      end
    end
  end

  # keeps a remote authorization, so that a `Delete` of it can be traced to the quote it was for
  defp store_authorization(%{"id" => url} = data) when is_binary(url) do
    with {:error, :not_found} <- ActivityPub.Object.get_cached(ap_id: url) do
      ActivityPub.Object.insert(
        data
        |> Map.take(["id", "attributedTo"])
        |> Map.merge(%{
          "type" => "QuoteAuthorization",
          "interactingObject" => ActivityPub.Object.get_ap_id(data["interactingObject"]),
          "interactionTarget" => ActivityPub.Object.get_ap_id(data["interactionTarget"])
        }),
        false
      )
    end
    |> debug("stored quote authorization")
  end

  defp store_authorization(_), do: nil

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

    case check_quote_authorization(quote_post, quoted_object, authorization) do
      {:not_authorized, reason} ->
        info(reason, "Quote authorization invalid or revoked, removing quote tag if present")
        reject_quote(quote_post, quoted_object)

        {:not_authorized, reason}

      {:error, :network_error} ->
        {:error, "Network error fetching quote authorization"}

      {:error, :forbidden} ->
        {:error, "The quoted post's instance refused to give us the quote authorization"}

      {:error, other} ->
        err(other, "Unexpected error fetching quote authorization")

      other ->
        other
    end
  end

  # the check alone: unlike `verify_quote_authorization/3`, an authorization that isn't valid changes and sends nothing, and an error keeps its reason, by which `ActivityPub.Federator.Worker.run_job/2` decides whether to try again
  defp check_quote_authorization(quote_post, quoted_object, authorization \\ nil) do
    case authorization || fetch_fresh_quote_authorization(quote_post, quoted_object) do
      {:ok, authorization} ->
        case ActivityPub.Object.is_deleted?(authorization) do
          true ->
            {:not_authorized, "Quote authorization was revoked"}

          false ->
            case verify_authorization_data(authorization, quote_post, quoted_object) do
              {:ok, :valid} ->
                store_authorization(authorization.data)
                {:ok, :authorization_verified}

              {:error, reason} ->
                {:not_authorized, reason}
            end
        end

      {:error, :not_found} ->
        {:not_authorized, "Quote authorization not found"}

      {:error, _reason} = not_checked ->
        not_checked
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
        "QuoteAuthorization" not in List.wrap(auth_data["type"]) ->
          error(auth_data["type"], "Not a quote authorization")

        # Check that authorization references correct objects
        auth_data["interactingObject"] != quote_ap_id ->
          error(
            auth_data["interactingObject"],
            "authorization object does not match quote post ID"
          )

          error(quote_ap_id, "Quote post ID does not match authorization object")

        # its server may embed the quoted post for who can see it
        ActivityPub.Object.get_ap_id(auth_data["interactionTarget"]) != quoted_ap_id ->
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
             # the post only says what it quotes once that is approved, but who approves it needs to know (FEP-044f: a quote post is an object with a `quote`)
             instrument: %{
               instrument
               | data:
                   Map.put(
                     instrument.data,
                     "quote",
                     ActivityPub.Object.get_ap_id(ap_quoted_object)
                   )
             },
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
           ) || pointer_id_from_ap_row(ap_id),
         {:ok, object} <- Bonfire.Common.Needles.get(pointer_id, skip_boundary_check: true) do
      {:ok, repo().maybe_preload(object, :peered)}
    else
      _ -> {:error, :not_found}
    end
  end

  # what our own users made has no `Peered`
  defp pointer_id_from_ap_row(ap_id) do
    with {:ok, %{pointer_id: pointer_id}} <- ActivityPub.Object.get_cached(ap_id: ap_id) do
      pointer_id
    else
      _ -> nil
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
      # vouched for by the Accept, so not fetched
      store_authorization(%{
        "id" => quote_authorization,
        "attributedTo" => ActivityPub.Object.get_ap_id(accept_activity.data["actor"]),
        "interactingObject" => quote_post,
        "interactionTarget" => quoted_object_id
      })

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

  # The quoted author revoked their authorization, which the AP layer checked with their server: the quote is no longer approved. When our user made the quote, the authorization is also dropped from their post and an Update tells the instances that have it.
  # The `Delete` itself is forwarded to their followers by `ActivityPub.Federator.Forwarder`, when it is signed.
  def ap_receive_activity(
        _subject,
        %{data: %{"type" => "Delete"}},
        %{
          data: %{
            "type" => "Tombstone",
            "formerType" => "QuoteAuthorization",
            "interactingObject" => quote_ap_id,
            "interactionTarget" => quoted_ap_id
          }
        }
      )
      when is_binary(quote_ap_id) and is_binary(quoted_ap_id) do
    with {:ok, quote_post} <- quoted_object_by_ap_id(quote_ap_id),
         {:ok, quoted_object} <- quoted_object_by_ap_id(quoted_ap_id),
         {:ok, quote_post} <- update_quote_remove(quote_post, quoted_object) do
      quote_post =
        repo().maybe_preload(quote_post, created: [creator: [character: [:peered]]])

      quoter = e(quote_post, :created, :creator, nil)

      if quoter && Bonfire.Social.is_local?(quoter) do
        remove_quote_authorization_from_ap_object(quote_post)
        Social.maybe_federate_and_gift_wrap_activity(quoter, quote_post, verb: :update)
      end

      {:ok, quote_post}
    else
      e ->
        info(e, "Do not have the quote whose authorization was revoked")
        {:ok, :skip}
    end
  end

  def ap_receive_activity(_subject, activity, _object) do
    info(activity, "Unhandled quote activity")
    {:ignore, "Not a quote-related activity"}
  end
end
