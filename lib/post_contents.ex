defmodule Bonfire.Social.PostContents do
  @moduledoc """
  Query, manipulate, and federate post contents. See also `Bonfire.Social.Posts` for directly handling posts.

  Context for `Bonfire.Data.Social.PostContent` which has the following fields:
  - name (eg. title)
  - summary (eg. description)
  - html_body (NOTE: can also contain markdown or plaintext)
  """
  use Arrows

  alias Bonfire.Data.Social.PostContent
  alias Bonfire.Social
  import Bonfire.Common.Extend
  use Bonfire.Common.Utils
  use Bonfire.Common.Repo

  # @behaviour Bonfire.Federate.ActivityPub.FederationModules
  # def federation_module,
  #   do: [
  #     {"Update", "Note"},
  #     {"Update", "Article"},
  #     {"Update", "ChatMessage"}
  #   ]

  @doc """
  Given a set of filters, returns an Ecto.Query for matching post contents.

  ## Examples

      iex> Bonfire.Social.PostContents.query(%{name: "Test Post"})
      #Ecto.Query<from p0 in Bonfire.Data.Social.PostContent, where: p0.name == ^"Test Post">
  """
  def query(filters, _opts \\ []) do
    PostContent
    |> query_filter(filters)
  end

  @doc """
  Given a set of filters, returns a single post content matching those filters.

  ## Examples

      iex> Bonfire.Social.PostContents.one(%{name: "Test Post"})
      %Bonfire.Data.Social.PostContent{name: "Test Post", ...}
  """
  def one(filters, opts \\ []) do
    query(filters, opts)
    |> repo().single()
  end

  @doc """
  Given a post content ID, returns the corresponding post content.

  ## Examples

      iex> Bonfire.Social.PostContents.get("01FXYZ123ABC")
      %Bonfire.Data.Social.PostContent{id: "01FXYZ123ABC", ...}
  """
  def get(id, opts \\ []) do
    if is_uid?(id), do: one([id: id], opts)
  end

  @doc """
  Returns the base query for post contents.

  ## Examples

      iex> Bonfire.Social.PostContents.base_query()
      #Ecto.Query<from p0 in Bonfire.Data.Social.PostContent>
  """
  def base_query do
    Bonfire.Common.Needles.query_base()
  end

  @doc """
  Performs a search query on post contents based on the given text.

  ## Examples

      iex> Bonfire.Social.PostContents.search_query("test", %{})
      #Ecto.Query<from p0 in Bonfire.Data.Social.PostContent, ...>
  """
  def search_query(text, opts) do
    (opts[:query] || base_query())
    |> proload([:post_content, :named])
    |> or_where(
      [post_content: c, named: n],
      ilike(n.name, ^"#{text}%") or
        ilike(n.name, ^"% #{text}%") or
        ilike(c.name, ^"#{text}%") or
        ilike(c.name, ^"% #{text}%") or
        ilike(c.summary, ^"#{text}%") or
        ilike(c.summary, ^"% #{text}%")
      # or
      # ilike(c.html_body, ^"#{text}%") or
      # ilike(c.html_body, ^"% #{text}%")
    )
    |> prepend_order_by([post_content: pc, named: n], [
      {:desc,
       fragment(
         "(? <% ?)::int + (? <% ?)::int + (? <% ?)::int",
         ^text,
         n.name,
         ^text,
         pc.name,
         ^text,
         pc.summary
       )}
    ])
  end

  @doc """
  Given a changeset, post content attributes, creator, boundary and options, returns a changeset prepared with relevant attributes and associations.

  ## Examples

      iex> attrs = %{name: "Test Post", html_body: "Content"}
      iex> creator = %Bonfire.Data.Identity.User{id: "01FXYZ123ABC"}
      iex> boundary = "public"
      iex> opts = []
      iex> changeset = %Ecto.Changeset{}
      iex> Bonfire.Social.PostContents.cast(changeset, attrs, creator, boundary, opts)
      #Ecto.Changeset<...>
  """
  def cast(changeset, attrs, creator, boundary, opts) do
    # content is optional when the post carries other primary content: media/links (attachments), or when the caller marks it optional via `content_optional: true` (e.g. polls, whose options are the content, as Mastodon allows for a Question with no body)
    content_optional =
      e(opts, :content_optional, false) ||
        not is_nil(e(attrs, :uploaded_media, nil) || e(attrs, :links, nil))

    changeset
    |> repo().maybe_preload(:post_content)
    |> Changeset.cast(%{post_content: maybe_prepare_contents(attrs, creator, boundary, opts)}, [])
    |> Changeset.cast_assoc(:post_content,
      required: !content_optional,
      with: &changeset/2
      # with: (if changeset.action==:upsert, do: &changeset_update/2, else: &changeset/2)
    )
    |> debug("casted post content")
  end

  @doc """
  Creates a changeset for a PostContent struct.

  ## Examples

      iex> attrs = %{name: "Test Post", html_body: "Content"}
      iex> Bonfire.Social.PostContents.changeset(%Bonfire.Data.Social.PostContent{}, attrs)
      #Ecto.Changeset<...>
  """
  def changeset(%PostContent{} = cs \\ %PostContent{}, attrs) do
    PostContent.changeset(cs, attrs)
    |> Changeset.cast(attrs, [:hashtags, :mentions, :urls])
  end

  #   defp changeset_update(%PostContent{} = cs \\ %PostContent{}, attrs) do
  #     changeset(cs, attrs)
  #     |> Map.put(:action, :update)
  #   end

  @doc "Given post content attributes, creator, boundary, and options, prepares the post contents for processing by detecting languages, mentions, hashtags, and urls."
  def maybe_prepare_contents(%{local: false} = attrs, creator, _boundary, opts) do
    debug("remote contents")

    prepare_remote_content(attrs, creator, opts)
  end

  # post or message from local user (callers that need to skip tagging, eg. `Bonfire.Messages`, pass `mention: false`/`hashtag: false`)
  def maybe_prepare_contents(attrs, creator, _boundary, opts) do
    if module_enabled?(Bonfire.Social.Tags, creator) do
      # set input format to eg. markdown for parsing
      opts = Keyword.put_new(opts, :output_format, editor_output_content_type(creator))

      parse_and_prepare_contents(attrs, creator, opts)
    else
      only_prepare_content(attrs, creator, opts)
    end
    |> debug()
  end

  def parse_and_prepare_contents(attrs, creator, opts) do
    debug("process post contents for tags/mentions")

    do_not_strip_html? = e(opts, :do_not_strip_html, nil)
    output_format = opts[:output_format]

    # TODO: refactor this?
    with {:ok,
          %{
            text: html_body,
            mentions: mentions1,
            hashtags: hashtags1,
            urls: urls1,
            unmask_code: unmask_html_body
          }} <-
           process_local_input(
             :html_body,
             creator,
             attrs,
             do_not_strip_html?,
             output_format,
             opts
           ),
         {:ok,
          %{
            text: name,
            mentions: mentions2,
            hashtags: hashtags2,
            urls: urls2,
            unmask_code: unmask_name
          }} <-
           process_local_input(:name, creator, attrs, do_not_strip_html?, output_format, opts),
         {:ok,
          %{
            text: summary,
            mentions: mentions3,
            hashtags: hashtags3,
            urls: urls3,
            unmask_code: unmask_summary
          }} <-
           process_local_input(:summary, creator, attrs, do_not_strip_html?, output_format, opts) do
      # little easter egg to test error handling
      if is_binary(html_body) and String.contains?(html_body, "/crash!"),
        do: raise("User-triggered crash")

      merge_with_body_or_nil(
        attrs,
        %{
          name: prepare_text(name, creator, opts ++ [do_not_strip_html: true]) |> unmask_name.(),
          summary:
            prepare_text(summary, creator, opts ++ [do_not_strip_html: true])
            |> unmask_summary.(),
          html_body:
            prepare_text(html_body, creator, opts ++ [do_not_strip_html: true])
            |> unmask_html_body.()
            |> maybe_own_paragraph_urls(output_format, creator),
          mentions: e(attrs, :mentions, []) ++ mentions1 ++ mentions2 ++ mentions3,
          hashtags: e(attrs, :hashtags, []) ++ hashtags1 ++ hashtags2 ++ hashtags3,
          urls: urls1 ++ urls2 ++ urls3,
          # TODO: show languages to user, then save the one they confirm
          translations:
            e(attrs, :post_content, :translations, %{})
            |> Enums.input_to_atoms(also_discard_unknown_nested_keys: false)
          # languages: maybe_detect_languages(attrs)
        }
      )
      |> debug("parsed and prepared contents")
    end
  end

  defp process_local_input(field, creator, attrs, do_not_strip_html?, output_format, opts) do
    markdown? = (output_format || editor_output_content_type(creator)) == :markdown

    # code in markdown is swapped for tokens until `prepare_text/3` is done, so no processing meant for prose can alter it
    {text, unmask_code} =
      if markdown?,
        do: Text.mask_markdown_code(get_attr(attrs, field)),
        else: {get_attr(attrs, field), & &1}

    # images too: their URL has to reach the stored body as written, to still match its media (see `Bonfire.Files.InlineMedia`), rather than be linkified or made a local path
    {text, unmask_images} =
      if markdown?, do: Text.mask_markdown_images(text), else: {text, & &1}

    # quote markers too: the HTML sanitizer and `Text.as_html/1` would escape them to `&gt;`, so quotes never rendered
    {text, unmask_quotes} = if markdown?, do: mask_quote_markers(text), else: {text, & &1}

    text
    |> normalise_input(do_not_strip_html?, output_format, body_sanitise(field, opts))
    |> then(&Bonfire.Social.Tags.maybe_process(creator, &1, opts))
    |> case do
      {:ok, processed} ->
        {:ok,
         Map.put(
           processed,
           :unmask_code,
           &(&1 |> unmask_quotes.() |> unmask_images.() |> unmask_code.())
         )}

      other ->
        other
    end
    |> debug("processed local input")
  end

  # a markdown body gives each URL ending a line its own paragraph, so it federates alone on its line, where another instance places its media (see `Bonfire.Common.Text.own_paragraph_urls/1`)
  defp maybe_own_paragraph_urls(body, output_format, creator) do
    if is_binary(body) and not String.starts_with?(body, "<") and
         (output_format || editor_output_content_type(creator)) == :markdown,
       do: Text.own_paragraph_urls(body),
       else: body
  end

  # Swaps each `>` that opens a line (nested ones too) for a token that prose processing leaves alone
  defp mask_quote_markers(markdown) when is_binary(markdown) do
    if String.contains?(markdown, ">") do
      token = "bfquote#{System.unique_integer([:positive])}x"

      masked =
        Regex.replace(~r/^( {0,3})((?:> ?)+)/m, markdown, fn _, indent, markers ->
          indent <> String.replace(markers, ">", token)
        end)

      {masked,
       fn
         text when is_binary(text) -> String.replace(text, token, ">")
         other -> other
       end}
    else
      {markdown, & &1}
    end
  end

  defp mask_quote_markers(other), do: {other, & &1}

  @doc "Given attributes of a remote post (with resolved `:mentions`/`:hashtags` maps), prepares it for processing by detecting languages, and rewriting mentions, hashtags, and urls"
  def prepare_remote_content(attrs, creator, opts) do
    # debug(creator)

    parse_remote_links? = opts[:parse_remote_links]
    link_base = opts[:link_base]

    mentions = e(attrs, :mentions, %{})
    hashtags = e(attrs, :hashtags, %{})

    mentions_and_hashtags = Map.merge(mentions, hashtags)

    # build both URL sets in one pass over the resolved mentions/hashtags (no fetch, in-hand only). Per entry we match the tag href and its `/users/`->`/@` web form (via `Characters.alt_actor_url_form/1`), all `normalise_for_comparison`'d so the two sets share one case-fold:
    #   - `replacement_urls` maps each of those forms to the local link, for `replace_links` to rewrite the content anchor
    #   - `exclude_urls` holds those plus the resolved character's AP-id `canonical_uri`, to drop from unfurling
    {replacement_urls, exclude_urls} =
      for {url, object} <- mentions_and_hashtags, reduce: {%{}, MapSet.new()} do
        {replacements, excludes} ->
          to = path(object) || path(ActivityPub.Actor.format_username(object))
          canonical = e(object, :character, :peered, :canonical_uri, nil)

          match_forms =
            [url, Bonfire.Me.Characters.alt_actor_url_form(url)]
            |> Enum.filter(&is_binary/1)
            |> Enum.map(&URIs.normalise_for_comparison/1)

          exclude_forms =
            if is_binary(canonical),
              do: [URIs.normalise_for_comparison(canonical) | match_forms],
              else: match_forms

          {
            Enum.reduce(match_forms, replacements, &Map.put(&2, &1, to)),
            Enum.reduce(exclude_forms, excludes, &MapSet.put(&2, &1))
          }
      end

    with {:ok,
          %{
            html: html_body,
            urls: urls1
          }} <-
           get_attr(attrs, :html_body)
           |> process_remote_input(parse_remote_links?, replacement_urls, link_base),
         {:ok, %{html: name, urls: urls2}} <-
           get_attr(attrs, :name)
           |> process_remote_input(parse_remote_links?, replacement_urls, link_base),
         {:ok,
          %{
            html: summary,
            urls: urls3
          }} <-
           get_attr(attrs, :summary)
           |> process_remote_input(parse_remote_links?, replacement_urls, link_base) do
      urls =
        (urls1 ++ urls2 ++ urls3)
        |> debug("extracted urls")
        |> Enum.reject(fn url ->
          URIs.normalise_for_comparison(url) in exclude_urls
        end)
        |> Enum.uniq()
        |> debug("filtered urls")

      merge_with_body_or_nil(attrs, %{
        html_body: prepare_text(html_body, creator, opts),
        name: prepare_text(name, creator, opts),
        summary: prepare_text(summary, creator, opts),
        # languages: maybe_detect_languages(attrs),
        mentions: Map.values(mentions),
        hashtags: Map.values(hashtags) || [],
        urls: urls || []
      })
      |> debug("prepared remote content")
    end
  end

  defp process_remote_input(input, true = _parse_remote_links?, replacement_urls, link_base) do
    # extract urls from the ORIGINAL html, while anchors still carry their class/rel, so the markup filter in `extract_urls_from_html` can drop mention/hashtag anchors, as the sanitiser in `do_process_remote_input` strips those attrs. `exclude_urls` (the reject upstream) still covers the AP-id/key forms, and `replace_links` still rewrites the anchors in the stored html.
    urls =
      case Text.extract_urls_from_html(input) do
        {:ok, %{urls: urls}} -> urls
        _ -> []
      end

    {:ok, %{html: do_process_remote_input(input, replacement_urls, link_base), urls: urls}}
  end

  defp process_remote_input(input, _false, replacement_urls, link_base) do
    {:ok,
     %{
       html:
         input
         |> do_process_remote_input(replacement_urls, link_base),
       urls: []
     }}
  end

  defp do_process_remote_input(input, replacement_urls, link_base) do
    input
    # players (`iframe`, `video`, `audio`) become links where they were, rather than be dropped by the sanitiser
    |> then(
      &(maybe_apply(Bonfire.Files.InlineMedia, :embeds_as_links, [&1], fallback_return: {&1, []})
        |> elem(0))
    )
    |> normalise_input(false, :html)
    |> Text.replace_links(
      replacement_urls,
      fn map, href ->
        # workaround for Pixelfed appending ?src=hash to hashtag URLs in content
        Map.get(map, String.replace(href, "?src=hash", ""))
      end,
      base: link_base
    )
    |> Text.mark_trailing_hashtags()
    |> debug("replaced links #{inspect(replacement_urls)}")

    # |> nomalise_local_links(:html)
  end

  # Given post content attributes, prepares it for processing by just cleaning up the text and detecting languages.
  defp only_prepare_content(attrs, creator, opts) do
    merge_with_body_or_nil(attrs, %{
      html_body: get_attr(attrs, :html_body) |> normalise_for_prepare(creator, opts, :html_body),
      name: get_attr(attrs, :name) |> normalise_for_prepare(creator, opts, :name),
      summary: get_attr(attrs, :summary) |> normalise_for_prepare(creator, opts, :summary),
      languages: maybe_detect_languages(attrs),
      mentions: e(attrs, :mentions, [])
    })
  end

  # without tag processing there is no other sanitising step, so the same `normalise_input/4` runs here
  defp normalise_for_prepare(text, creator, opts, field) do
    text
    |> normalise_input(e(opts, :do_not_strip_html, nil), false, body_sanitise(field, opts))
    |> prepare_text(creator, opts)
  end

  # only a body takes an import source's choice (opt `sanitise`, see `Bonfire.Posts.publish_imported/3`): a title and summary stay as strict as any other
  defp body_sanitise(field, opts) when field in [:html_body, "html_body"], do: opts[:sanitise]
  defp body_sanitise(_field, _opts), do: nil

  def all_text_content(attrs) do
    "#{get_attr(attrs, :name)}\n#{get_attr(attrs, :summary)}\n#{get_attr(attrs, :html_body)}\n#{get_attr(attrs, :note)}"
  end

  def merge_with_body_or_nil(_, %{html_body: html_body, name: nil, summary: nil})
      when is_nil(html_body) or html_body == "" do
    nil
  end

  def merge_with_body_or_nil(attrs, map) do
    Map.merge(attrs, map)
  end

  def maybe_detect_languages(_attrs, _fields \\ [:name, :summary, :html_body]) do
    # TODO
    # if module_enabled?(Elixir.Text.Language) do
    #   fields
    #   |> Enum.map(&get_attr(attrs, &1))
    #   |> Enum.join("\n\n")
    #   |> Text.text_only()
    #   |> String.trim()
    #   |> do_maybe_detect_languages()
    #   |> debug()
    # end
  end

  # TODO: text 0.3 removed `Text.Language.classify/1` (and the n-gram classifiers that used the text_corpus_udhr corpus). Detect with `Text.Language.Classifier.Fasttext.classify/2` instead, which needs the lid.176.bin model (~126 MB, `mix text.download_lid176`) loaded once at boot. Gate the download and loading behind a WITH_ML_LANGUAGES env var.
  # defp do_maybe_detect_languages(text)
  #      when is_binary(text) and text != "" and byte_size(text) > 5 do
  #   # FIXME: seems to crash when text contains emoji, eg. 🔥
  #   Elixir.Text.Language.classify(text)
  # end

  # defp do_maybe_detect_languages(_) do
  #   nil
  # end

  defp get_attr(attrs, key) do
    ed(attrs, key, nil) || ed(attrs, :post, :post_content, key, nil) ||
      e(attrs, :post_content, key, nil) || e(attrs, :post, key, nil)
  end

  # `sanitise`: the kind `Text.maybe_sane_html/2` takes, chosen by an import source's admin for its articles' bodies (`:imported`, `:strict`, `:unsafe`); nil for anything else
  defp normalise_input(
         text,
         do_not_strip_html?,
         fix_wysiwyg_input,
         sanitise \\ nil
       )

  defp normalise_input(nil, _, _, _), do: nil

  defp normalise_input(text, do_not_strip_html?, :markdown, sanitise) when is_binary(text) do
    text
    # undo the escaping milkdown's CommonMark serializer applies to bare URLs and `@mentions`
    |> Text.unwrap_markdown_autolinks()
    |> Text.normalise_markdown_urls()
    # Keep older editor clients compatible without rewriting literal Markdown code.
    |> Text.normalise_markdown_hard_breaks()
    |> normalise_input(do_not_strip_html?, nil, sanitise)
  end

  defp normalise_input(text, true, _format, _sanitise) do
    text
  end

  # the admin chose to keep the source's HTML as it came: neither decoded nor sanitised
  defp normalise_input(text, _, _format, :unsafe) do
    text
  end

  defp normalise_input(text, _, _format, sanitise) do
    text
    # decode first, so markup typed or received as entities (`&lt;script&gt;`) is sanitised like any other, instead of being decoded into markup by a later step
    |> HtmlEntities.decode()
    # maybe remove potentially dangerous or dirty markup
    |> Text.maybe_sane_html(sanitise)
  end

  def prepare_text(nil, _, _opts), do: nil
  def prepare_text("", _, _opts), do: nil
  # def prepare_text(text, creator, opts) when is_binary(text) do
  #   text
  #   # if not using an HTML-based WYSIWYG editor, we store the raw markdown
  #   # |> maybe_process_markdown(creator)
  #   # |> Text.nomalise_local_links(:markdown)
  #   # |> normalise_input(e(opts, :do_not_strip_html, nil))
  #   # transform emoticons to emojis
  #   |> Text.maybe_emote(creator, opts)
  #   # make sure we end up with valid HTML
  #   |> debug("prepared html")
  # end
  def prepare_text(other, creator, opts) do
    case other
         # normalise local AP links to in-app paths (moved to `Bonfire.Common.URIs`)
         |> URIs.normalise_local_links(opts[:output_format] || :markdown)
         |> Text.as_html() do
      html when is_binary(html) ->
        html
        |> Text.maybe_emote(creator, opts)

      nil ->
        nil
    end
    |> debug("prepared html")
  end

  def editor_output_content_type(user) do
    if Bonfire.Common.Settings.get(
         [:ui, :rich_text_editor_disabled],
         nil,
         user
       ) do
      :markdown
    else
      Bonfire.Common.Utils.maybe_apply(
        Bonfire.Common.Settings.get([:ui, :rich_text_editor], nil, user),
        :output_format,
        [],
        fallback_fun: &no_known_output/2,
        current_user: user
      )
    end
  end

  def versioning_enabled?(opts) do
    case opts[:versioning_enabled] do
      nil -> module_enabled?(PaperTrail, opts)
      versioning_enabled? -> versioning_enabled? && module_enabled?(PaperTrail, opts)
    end
  end

  def get_versions(post_content, opts) when is_map(post_content) do
    if versioning_enabled?(opts) do
      PaperTrail.get_versions(post_content)
      |> repo().maybe_preload(user: [:profile, :character])
      |> Enum.map_reduce(nil, fn
        current, nil ->
          current = %{
            editor: current.user,
            edited_at: current.inserted_at,
            current_version: current.item_changes,
            previous_version: %{}
          }

          {current, current}

        current, %{current_version: previous_version} ->
          current = %{
            editor: current.user,
            edited_at: current.inserted_at,
            current_version: Map.merge(previous_version, current.item_changes),
            previous_version: previous_version
          }

          {current, current}
      end)
      |> elem(0)
      |> debug("vvv")
    else
      []
    end
  end

  def get_versions(_not_a_post_content, _opts), do: []

  def get_versions_diffed(post_content, opts) do
    for %{} = version <- get_versions(post_content, opts) do
      # TODO: make more flexble so the fields aren't hardcoded and put somewhere reusable by other objects/mixins

      prev_length =
        version.previous_version
        |> Map.take(["name", "summary", "html_body"])
        |> Map.values()
        |> Enum.join()
        |> String.length()
        |> debug("Sss")

      field_pairs =
        Map.new([:name, :summary, :html_body], fn field ->
          {field,
           {ed(version.previous_version, field, ""), ed(version.current_version, field, "")}}
        end)

      diffed =
        Map.new(field_pairs, fn {field, {previous, current}} ->
          {field, diff(previous, current)}
        end)

      # NOT using Exdiff's `:length` (a signed net difference, so a same-length replacement or a shortening would count as no change)
      diff_count =
        field_pairs
        |> Enum.map(fn {_field, {previous, current}} -> Text.diff_size(previous, current) end)
        |> Enum.sum()

      Map.merge(
        %{
          diffed: diffed,
          diff_count: diff_count,
          diff_percent: if(prev_length != 0, do: diff_count / prev_length)
        },
        version
      )
      |> debug("after_diff")
    end
  end

  def diff(previous_version, current_version) do
    # KinoDiff.new(previous_version, current_version, layout: :inline)
    Exdiff.diff(previous_version, current_version, wrapper_tag: "span")
  end

  # `opts`: `sanitise`, an import source's choice for its articles' bodies, for an edit the import brings in from its site (see `normalise_input/4`)
  def edit(current_user, post_content_or_id, attrs, opts \\ [])

  def edit(current_user, id, attrs, opts) when is_binary(id) do
    # post_content = repo().get!(PostContent, id)
    # if Bonfire.Boundaries.can?(current_user, :edit, post_content) do
    with %PostContent{} = post_content <-
           Bonfire.Boundaries.load_pointer(id,
             verbs: [:edit],
             from: query_base(),
             current_user: current_user
           ) do
      edit(current_user, post_content, attrs, opts)
    end
  end

  def edit(current_user, %{post_content: %PostContent{} = post_content}, attrs, opts),
    do: edit(current_user, post_content, attrs, opts)

  def edit(current_user, post_content, %{post_content: post_content_attrs}, opts),
    do: edit(current_user, post_content, post_content_attrs, opts)

  def edit(current_user, %PostContent{} = post_content, attrs, opts) do
    # post_content = repo().get!(PostContent, id)
    # if Bonfire.Boundaries.can?(current_user, :edit, post_content) do
    with post_content <-
           post_content
           |> repo().maybe_preload(:created),
         changeset =
           attrs
           |> sanitise_edit(opts[:sanitise])
           |> debug()
           |> PostContent.changeset(post_content, ...),
         # the instance's keyword lists, checked once against the edited text
         instance_verdict =
           Bonfire.Boundaries.BlockKeywords.instance_verdict([
             Ecto.Changeset.get_field(changeset, :html_body),
             Ecto.Changeset.get_field(changeset, :summary),
             Ecto.Changeset.get_field(changeset, :name)
           ]),
         # to warn about: the warning is saved with the edit, unless the post has its own
         changeset =
           if(
             instance_verdict == :warn and
               Ecto.Changeset.get_field(changeset, :summary) in [nil, ""],
             do:
               Ecto.Changeset.put_change(
                 changeset,
                 :summary,
                 Bonfire.Boundaries.BlockKeywords.warn_summary()
               ),
             else: changeset
           ),
         #  create the v1 entry if this is the first edit
         {:ok, updated_post_content} <-
           save_edit(current_user, post_content, changeset)
           |> debug() do
      post =
        Bonfire.Common.Needles.get(id(post_content),
          current_user: current_user,
          verbs: [:edit]
        )
        ~> Map.put(:post_content, updated_post_content)

      # WIP: hook to edit special types based on verb
      post = repo().maybe_preload(post, [:activity])

      if verb = e(post, :activity, :verb_id, nil) |> debug() do
        if verb_slug = Bonfire.Boundaries.Verbs.get_slug(verb) |> debug() do
          with {:ok, verb_context} <-
                 Bonfire.Common.ContextModule.context_module(verb_slug) |> debug() do
            maybe_apply(
              verb_context,
              :edit_post_content,
              [post, current_user: current_user]
            )
          end
        end
      end

      # edited to include one of the keywords the instance hides completely: it stays with its author from now on, silently, and the edit doesn't federate (editing the keyword out later doesn't widen it back). One it warns about: marked sensitive, and the edit federates with its warning
      kept_to_author? = is_struct(post) and instance_verdict == :reject

      post =
        cond do
          kept_to_author? ->
            Bonfire.Boundaries.BlockKeywords.keep_to_author(current_user, post)
            post

          is_struct(post) and instance_verdict == :warn ->
            case Bonfire.Social.Objects.set_sensitivity(post, true) do
              {:ok, post} -> post
              _ -> post
            end

          true ->
            post
        end

      if post && not kept_to_author? && Social.federate_outgoing?(current_user),
        do:
          Social.maybe_federate(
            current_user,
            :edit,
            post,
            nil
          )

      # Update search index after editing
      # Determine if content is public or not based on boundaries

      # Use the appropriate index based on content privacy
      maybe_apply(Bonfire.Search, :maybe_index, [post, nil, current_user: current_user],
        current_user: current_user
      )

      {:ok, updated_post_content || post}
      # {:ok, updated_post_content}
    end
  end

  # an edit's title, content warning and body are shown as stored (titles, and remote bodies, without sanitising again), so markup that would run is removed here, with the sanitiser publishing uses. Unlike on publishing, entities aren't decoded first: an edit starts from the stored HTML, where an encoded `&lt;tag&gt;` is text meant to show (eg. in code), and nothing after an edit decodes it into markup
  # `sanitise`: an import source's choice for its articles' bodies (see `Text.maybe_sane_html/2`); a title and summary stay as strict as any other
  @doc "The `name`, `summary` and `html_body` of post content `attrs` with markup that would run removed, as an edit stores them; other keys are left as they are. `sanitise` is an import source's choice for the body (see `Text.maybe_sane_html/2`), nil for the usual one. Limitation: it sanitises what it is given, so it is for content that has not been through publishing's preparation."
  def sanitise_edit(attrs, sanitise \\ nil)

  def sanitise_edit(attrs, sanitise) when is_map(attrs) do
    Map.new(attrs, fn
      # a markdown body (not a remote post's HTML): each URL ending a line gets its own paragraph, as on publishing
      {key, "<" <> _ = value} when key in [:html_body, "html_body"] ->
        {key, Text.maybe_sane_html(value, sanitise)}

      {key, value} when key in [:html_body, "html_body"] and is_binary(value) ->
        {key, value |> Text.maybe_sane_html(sanitise) |> Text.own_paragraph_urls()}

      {key, value}
      when key in [:name, :summary, :html_body, "name", "summary", "html_body"] and
             is_binary(value) ->
        {key, Text.maybe_sane_html(value)}

      other ->
        other
    end)
  end

  def sanitise_edit(attrs, _sanitise), do: attrs

  defp save_edit(current_user, %PostContent{} = post_content, changeset) do
    if versioning_enabled?(current_user) do
      #  create the v1 entry if this is the first edit
      with :ok <-
             PaperTrail.initialise(post_content,
               user: %{id: e(post_content, :created, :creator_id, nil) || uid(current_user)}
             ),
           # update the PostContent
           {:ok, %{model: updated}} <-
             PaperTrail.update(changeset, user: current_user)
             |> debug() do
        {:ok, updated}
      end
    else
      with {:ok, updated} <-
             repo().update(changeset, user: current_user)
             |> debug() do
        {:ok, updated}
      end
    end
  end

  # mention links in the body point at the actor's id, or for one of our actors at its page here (`normalise_local_links` stores `/pub/person/x` as `/user/x`); other servers recognise a mention by its `url` (eg. `/@name` on Mastodon, where the id is `/users/name`), which for our actors is their id
  defp ap_mention_links(mentions) do
    base_url = URIs.base_url()

    for %{ap_id: ap_id} = actor <- List.wrap(mentions), is_binary(ap_id) do
      url =
        case e(actor, :data, "url", nil) do
          url when is_binary(url) -> url
          _ -> ap_id
        end

      local_page =
        case String.replace_prefix(ap_id, base_url, "") do
          "/" <> _ = path when path != ap_id -> URIs.based_url(URIs.localise_ap_path(path))
          _ -> nil
        end

      %{hrefs: Enum.reject([ap_id, url, local_page], &is_nil/1), url: url}
    end
  end

  @doc """
  Prepare an outgoing ActivityPub Note object for publishing.

  Carries the post's own content only; callers add the object's media with `Bonfire.Files.ap_merge_media/2`.
  """
  def ap_prepare_object_note(subject, _verb, post, actor, mentions, context, reply_to) do
    content_format = editor_output_content_type(subject)
    stored_body = e(post, :post_content, :html_body, nil)
    # relative links resolve against the post's page, the same target they have on our own pages
    link_base = URIs.url_path(post)

    html_body =
      stored_body
      |> Text.prepare_links_for_remote_render(content_format, link_base)

    hashtags =
      Bonfire.Social.Tags.list_tags_hashtags(post)
      |> debug("tags")
      # TODO: check why we're doing this?
      |> Bonfire.Common.Needles.list!(skip_boundary_check: true)
      |> repo().maybe_preload(:named)
      |> debug("include_as_hashtags")

    # Quote-related fields (quote, quoteAuthorization, and Link tags)
    {quote_fields, quote_tags} = Bonfire.Social.Quotes.ap_quote_fields(actor, post)

    %{
      "type" => "Note",
      #  "actor" => actor.ap_id,
      "attributedTo" => actor.ap_id,
      #  "to" => to,
      #  "cc" => cc,
      # TODO: put somewhere reusable by other types:
      "indexable" => Bonfire.Common.Extend.module_enabled?(Bonfire.Search.Indexer, subject),
      # TODO: put somewhere reusable by other types:
      "sensitive" => e(post, :sensitive, :is_sensitive, false),
      "name" => e(post, :post_content, :name, nil),
      "summary" => Text.text_only(e(post, :post_content, :summary, nil)),
      "content" =>
        Text.maybe_markdown_to_html(
          html_body,
          # link_rel: nil so ammonia doesn't force-override rel="tag ugc" on hashtag/mention links
          # (Mastodon checks rel="tag" to skip link-preview generation — GH #1754)
          sanitize: true,
          link_rel: nil,
          # so other servers hide the trailing line of hashtags, as we do on our own pages
          hide_trailing_hashtags: true,
          # a markdown body can start with a hashtag link already made HTML above
          content_format: content_format
        )
        |> Text.mark_mention_links(ap_mention_links(mentions)),
      "source" =>
        if content_format != :html do
          %{
            # servers that read `source` (eg. Mbin) render it as markdown, which escapes any HTML, so this keeps the links markdown (only made absolute) rather than the `rel="tag"` HTML meant for `content`
            "content" =>
              stored_body
              # no special handling for posts stored with their trailing hashtags in a `<span class="invisible">`: their `source` keeps it as stored
              # |> unwrap_invisible_span()
              |> Text.prepare_links_for_remote_render(content_format, link_base,
                hashtag_html: false
              ),
            "mediaType" => "text/#{content_format}"
          }
        end,
      "inReplyTo" => reply_to,
      "context" => context,
      "tag" =>
        (Enum.map(mentions, fn actor ->
           %{
             "href" => actor.ap_id,
             "name" => "@#{actor.username}",
             "type" => "Mention"
           }
         end) ++
           Enum.map(hashtags, fn tag ->
             if tag = e(tag, :named, :name, nil) || e(tag, :name, nil) do
               %{
                 "href" => "/hashtag/#{tag}" |> URIs.based_url(),
                 "name" => "##{tag}",
                 "type" => "Hashtag"
               }
             end
           end) ++
           quote_tags)
        |> Enum.reject(&is_nil/1)
    }
    |> Map.merge(quote_fields)
    |> Enum.filter(fn {_, v} -> not is_nil(v) end)
    |> Enum.into(%{})
    |> debug("prepared outgoing AP Note object")
  end

  # not used: posts stored before trailing hashtags were hidden at render get no special handling, so their `source` keeps the `<span class="invisible">` as stored. This turned it into a paragraph of its own, as newer posts store them
  # defp unwrap_invisible_span(body) when is_binary(body) do
  #   if String.contains?(body, ~s(<span class="invisible">)) do
  #     Regex.replace(~r{\s*<span class="invisible">\s*(.*?)\s*</span>}s, body, "\n\n\\1")
  #   else
  #     body
  #   end
  # end
  #
  # defp unwrap_invisible_span(body), do: body

  # edit an existing post
  def ap_receive_activity(creator, %{data: activity_data}, object) do
    ap_receive_activity(creator, activity_data, object)
  end

  def ap_receive_activity(creator, activity_data, %{data: post_data}) do
    ap_receive_activity(creator, activity_data, post_data)
  end

  def ap_receive_attrs_prepare(
        creator,
        activity_data,
        post_data,
        direct_recipients \\ [],
        reply_to_title \\ nil,
        # `delivered_to:` whom the activity was delivered for, when its delivery said (it knows whose inbox the activity came to)
        # `quote_post_id:` the post being edited, see `Bonfire.Social.Quotes.ap_extract_quote_tags/3`
        opts \\ []
      ) do
    tags =
      (List.wrap(activity_data["tag"]) ++
         List.wrap(post_data["tag"]))
      |> Enum.uniq()
      |> debug("all incoming tags")

    #  TODO: put somewhere reusable by other types
    hashtags =
      Bonfire.Tag.ap_receive_hashtags(tags)
      |> debug("incoming hashtags")

    adapter_utils = maybe_module(Bonfire.Federate.ActivityPub.AdapterUtils)

    #  TODO: put somewhere reusable by other types
    mentions =
      for %{"type" => "Mention"} = mention <- tags do
        # key mentions by the raw tag href; the content anchor's web form (/@user vs the href's /users/user) is reconciled as a fallback at match time (see do_process_remote_input), so we never store a guessed url that could mis-match an unrelated anchor
        tag_url = mention["href"]
        url = tag_url || ""

        with %{} = character <-
               ed(direct_recipients, tag_url, nil) ||
                 from_ok(
                   adapter_utils &&
                     adapter_utils.get_or_fetch_character_by_ap_id(tag_url || mention["name"])
                 ),
             # with {:ok, %{} = character} <-
             #        e(direct_recipients, tag_url, nil) ||
             #          Bonfire.Federate.ActivityPub.AdapterUtils.get_or_fetch_character_by_ap_id(
             #            tag_url || mention["name"]
             #          ),
             true <- Bonfire.Social.federating?(character) |> debug("federating? check") do
          {
            url,
            character
          }
        else
          false ->
            warner(
              mention["name"],
              "mentioned character has federation disabled, so we include them by name but don't link their character"
            )

            {
              url,
              mention["name"]
            }

          e ->
            warner(
              e,
              "could not find known character for incoming mention"
            )

            {
              url,
              mention["name"]
            }
        end
      end
      |> filter_empty([])
      |> Map.new()
      |> debug("incoming mentions")

    # Handle quote posts and regular links separately
    # a quoted post is fetched signed as a local actor the quoting post is for (the owner of the inbox it came to, one it is addressed to, or a follower of its sender)
    {quote_tags, refused_quote_urls, regular_links} =
      Bonfire.Social.Quotes.ap_extract_quote_tags(creator, tags,
        quote_post_id: opts[:quote_post_id],
        authorized?: is_binary(post_data["quoteAuthorization"]),
        addressed_to:
          Enum.uniq(
            (opts[:delivered_to] ||
               maybe_apply(ActivityPub.Utils, :delivered_to, [activity_data], fallback_return: [])) ++
              maybe_apply(ActivityPub.Utils, :local_addressees, [post_data], fallback_return: [])
          )
      )

    %{
      local: false,
      canonical_url: nil,
      mentions: mentions,
      hashtags: hashtags,
      # Add quote tags here
      tags: quote_tags,
      # so that a link in its text doesn't become a second quote (see `Bonfire.Files.Acts.URLPreviews`)
      declares_quotes: quote_tags != [] or refused_quote_urls != [],
      post_content: %{
        name: unless_repeating_title(post_data["name"], reply_to_title),
        summary: unless_repeating(post_data["summary"], post_data["name"], post_data["content"]),
        html_body:
          Bonfire.Social.Quotes.link_refused_quotes(post_data["content"], refused_quote_urls)
      },
      created: %{
        date: post_data["published"]
      },
      sensitive:
        case post_data["sensitive"] do
          val when is_boolean(val) ->
            val

          "true" ->
            true

          "false" ->
            false

          _ ->
            # if remote object doesn't have a sensitive field but has a summary, assume it needs a CW (only applies to Note objects)
            post_data["type"] == "Note" and is_binary(post_data["summary"]) and
              post_data["summary"] != ""
        end,
      primary_image: e(post_data, "image", nil) || e(post_data, "icon", nil),
      attachments: List.wrap(e(post_data, "attachment", [])) ++ regular_links,
      opts: [
        emoji: e(post_data, "emoji", nil),
        do_not_strip_html: e(post_data, "source", "mediaType", nil) == "text/x.misskeymarkdown",
        parse_remote_links: regular_links == [],
        # relative links in the content point to the remote instance, so resolve them against the object's web URL, or else its id
        link_base:
          if(adapter_utils = maybe_module(Bonfire.Federate.ActivityPub.AdapterUtils),
            do: adapter_utils.ap_object_web_url(post_data)
          ) ||
            post_data["id"]
      ]
    }
    |> debug("remote post attrs")
  end

  def ap_receive_update(
        creator,
        activity_data,
        post_data,
        pointer_id
      ) do
    debug(activity_data, "ap_receive_update activity_data")
    debug(post_data, "ap_receive_update post_data")

    # settings: `edit/4` reads the author's settings (eg. whether versioning is enabled for them)
    creator = repo().maybe_preload(creator, :settings)

    attrs =
      ap_receive_attrs_prepare(creator, activity_data, post_data, [], nil,
        quote_post_id: pointer_id
      )
      |> debug("attrs from ap_receive_attrs_prepare")

    with {:ok, edited} <-
           edit(creator, pointer_id, attrs)
           |> debug("result from edit") do
      {:ok, attrs, edited}
      |> debug("final result from ap_receive_update")
    end
  end

  @doc """
  An incoming reply's `name`, unless it only repeats the title of what it replies to. NodeBB puts the topic's title as `name` on every reply, so shown under the reply it says the thread's title again. A leading "Re: " and surrounding whitespace are ignored when comparing.

      iex> Bonfire.Social.PostContents.unless_repeating_title("Cant edit posts", "Cant edit posts")
      nil
      iex> Bonfire.Social.PostContents.unless_repeating_title("Re: Cant edit posts ", "Cant edit posts")
      nil
      iex> Bonfire.Social.PostContents.unless_repeating_title("Another title", "Cant edit posts")
      "Another title"
      iex> Bonfire.Social.PostContents.unless_repeating_title("Cant edit posts", nil)
      "Cant edit posts"
  """
  def unless_repeating_title(name, reply_to_title)
      when is_binary(name) and is_binary(reply_to_title) do
    if comparable_title(name) != "" and comparable_title(name) == comparable_title(reply_to_title),
      do: nil,
      else: name
  end

  def unless_repeating_title(name, _reply_to_title), do: name

  defp comparable_title(title) do
    title
    |> String.trim()
    |> String.replace(~r/^re:\s*/i, "")
    |> String.trim()
  end

  @doc """
  An incoming `summary`, unless it only repeats the start of the post's title or body. Mbin gives each thread a `summary` of its title cut short and its #tags, for software that shows `summary` but not `name`; shown here under the title, it says the title twice.

  Compared as plain text: the summary, without its trailing hashtags and its last few characters (where it was cut, and whatever marks the cut, eg. `...`), is the start of the title or of the body.

      iex> Bonfire.Social.PostContents.unless_repeating("A long title for... #tag", "A long title for a thread", nil)
      nil
      iex> Bonfire.Social.PostContents.unless_repeating("<p>Its body starts like this… #a #b</p>", nil, "<p>Its body starts like this, then goes on</p>")
      nil
      iex> Bonfire.Social.PostContents.unless_repeating("Content warning: spoilers", "A long title for a thread", "<p>Its body</p>")
      "Content warning: spoilers"
  """
  def unless_repeating(summary, name, content) when is_binary(summary) do
    cut =
      Bonfire.Common.Config.get([__MODULE__, :repeated_summary_cut], 3,
        name: l("Characters cut off a repeated summary"),
        description:
          l(
            "How many characters to take off the end of an incoming summary (where it was cut short, eg. `...`) before checking whether it only repeats the start of the post's title or body."
          )
      )

    start =
      summary
      |> Text.text_only()
      |> String.replace(~r/(\s+#[\p{L}\p{N}_]+)+\s*$/u, "")
      |> String.trim()
      |> String.slice(0..-(cut + 1)//1)
      |> String.trim()

    repeats? =
      start != "" and
        Enum.any?([name, content], fn whole ->
          is_binary(whole) and String.starts_with?(String.trim(Text.text_only(whole)), start)
        end)

    if repeats?, do: nil, else: summary
  end

  def unless_repeating(summary, _name, _content), do: summary

  def query_base(), do: from(p in PostContent, as: :main_object)

  def no_known_output(error, _args) do
    warn(
      "#{error} - don't know what editor is being used or what output format it uses (expect a module configured under [:bonfire, :ui, :rich_text_editor] which should have an output_format/0 function returning an atom (eg. :markdown, :html)"
    )

    :markdown
  end

  # def maybe_process_markdown(text, creator) do
  #   if editor_output_content_type(creator) == :markdown do
  #     debug("use md")
  #     Text.maybe_markdown_to_html(text)
  #   else
  #     debug("use txt or html")
  #     text
  #   end
  # end

  def indexing_object_format(%{post_content: obj}),
    do: indexing_object_format(obj)

  def indexing_object_format(%{name: _} = obj) do
    # obj = repo().maybe_preload(obj, [:icon, :image])

    # icon = Bonfire.Files.IconUploader.remote_url(obj.icon)
    # image = Bonfire.Files.ImageUploader.remote_url(obj.image)

    %{
      # "index_type" => Types.module_to_str(Bonfire.Data.Social.PostContent), # no need as can be inferred later by `Enums.maybe_to_structs/1`
      "name" => e(obj, :name, nil),
      "summary" => e(obj, :summary, nil),
      "html_body" => e(obj, :html_body, nil)

      # "icon" => %{"url"=> icon},
      # "image" => %{"url"=> image},
    }
  end

  def indexing_object_format(_), do: nil

  @doc """
  Translates the translatable fields of a post content to the target language.

  Extracts non-empty `:name`, `:summary`, and `:html_body` fields and translates them
  using batch translation for efficiency. Uses `format: :html` for `html_body`.

  ## Options
    * `:source_lang` - Optional source language code (auto-detected if not provided)
    * Other options are passed through to the translation adapter

  ## Examples

      iex> translate(%{post_content: %{name: "Hello", html_body: "<p>World</p>"}}, "es")
      {:ok, %{name: "Hola", html_body: "<p>Mundo</p>"}}

  """
  def translate(object, target_lang, opts \\ [])

  def translate(%{post_content: %PostContent{} = post_content}, target_lang, opts) do
    translate(post_content, target_lang, opts)
  end

  def translate(%{post_content: _} = object, target_lang, opts) do
    object
    |> repo().maybe_preload(:post_content)
    |> translate(target_lang, opts)
  end

  def translate(%PostContent{} = post_content, target_lang, opts) do
    # Build list of {field_name, text, format} for non-empty fields
    fields_to_translate =
      [
        {:name, e(post_content, :name, nil), :text},
        {:summary, e(post_content, :summary, nil), :text},
        {:html_body, e(post_content, :html_body, nil), :html}
      ]
      |> Enum.filter(fn {_field, text, _format} ->
        is_binary(text) and String.trim(text) != ""
      end)

    if Enum.empty?(fields_to_translate) do
      {:ok, %{}}
    else
      source_lang = opts[:source_lang]

      # Group by format to batch translate with same options
      {text_fields, html_fields} =
        Enum.split_with(fields_to_translate, fn {_field, _text, format} -> format == :text end)

      with {:ok, text_results} <-
             translate_field_group(text_fields, source_lang, target_lang, format: :text),
           {:ok, html_results} <-
             translate_field_group(html_fields, source_lang, target_lang, format: :html) do
        result =
          Map.merge(text_results, html_results)
          |> Enum.reject(fn {_k, v} -> is_nil(v) end)
          |> Map.new()

        {:ok, result}
      end
    end
  end

  def translate(_, _, _), do: {:error, :no_content}

  defp translate_field_group([], _source_lang, _target_lang, _opts), do: {:ok, %{}}

  defp translate_field_group(fields, source_lang, target_lang, opts) do
    field_names = Enum.map(fields, fn {name, _text, _format} -> name end)
    texts = Enum.map(fields, fn {_name, text, _format} -> text end)

    with translation when not is_nil(translation) <- maybe_module(Bonfire.Translation),
         {:ok, translations} <-
           translation.translate_batch(texts, source_lang, target_lang, opts) do
      result =
        Enum.zip(field_names, translations)
        |> Map.new(fn {name, translated} ->
          # what the translation service answers is not trusted, and an HTML translation is put into the page as HTML
          {name,
           if(opts[:format] == :html and is_binary(translated),
             do: Text.maybe_sane_html(translated),
             else: translated
           )}
        end)

      {:ok, result}
    else
      nil -> {:error, :not_found}
      {:error, _} = error -> error
    end
  end
end
