if Application.compile_env(:bonfire_api_graphql, :modularity) != :disabled and
     Code.ensure_loaded?(Absinthe.Schema.Notation) do
  defmodule Bonfire.Social.API.GraphQL do
    @moduledoc "Social API fields/endpoints for GraphQL"

    use Absinthe.Schema.Notation
    use Absinthe.Relay.Schema.Notation, :modern
    use Bonfire.Common.Utils
    import Untangle

    alias Absinthe.Resolution.Helpers
    alias Bonfire.API.GraphQL.Pagination

    alias Bonfire.API.GraphQL
    alias Bonfire.Common.Types
    alias Bonfire.Social.Activities

    # no longer needed: this API filters by Bonfire's notification categories, and only the Mastodon adapter reads Mastodon's type names
    # alias Bonfire.Social.API.GraphQLMasto.Notifications, as: NotificationFilters

    # import_types(Absinthe.Type.Custom)

    # for pagination
    connection(node_type: :any_context)

    @desc "Whether the viewer liked, boosted, bookmarked or pinned this object, keyed by the object's own id (`resolve_object_interaction/3`); imported by posts and polls"
    object :object_interactions do
      field :liked_by_me, :boolean do
        resolve(fn object, _, info ->
          Bonfire.Social.API.GraphQL.resolve_object_interaction(:liked, object, info)
        end)
      end

      field :boosted_by_me, :boolean do
        resolve(fn object, _, info ->
          Bonfire.Social.API.GraphQL.resolve_object_interaction(:boosted, object, info)
        end)
      end

      field :bookmarked_by_me, :boolean do
        resolve(fn object, _, info ->
          Bonfire.Social.API.GraphQL.resolve_object_interaction(:bookmarked, object, info)
        end)
      end

      field :pinned_by_me, :boolean do
        resolve(fn object, _, info ->
          Bonfire.Social.API.GraphQL.resolve_object_interaction(:pinned, object, info)
        end)
      end
    end

    object :post do
      field(:id, :id)

      # what the viewer did to this object (`:object_interactions`)
      import_fields(:object_interactions)

      # Use Dataloader to batch-load post content (prevents N+1 queries)
      field :post_content, :post_content do
        resolve(&Bonfire.Social.API.GraphQL.resolve_post_content/3)
      end

      # Use Dataloader to batch load activity association (prevents N+1)
      field :activity, :activity do
        description("An activity associated with this post (usually the post creation)")

        resolve(&Bonfire.Social.API.GraphQL.resolve_loaded_activity/3)
      end

      field :media, list_of(:media) do
        description("Media attached to this post")
        resolve(&Bonfire.Social.API.GraphQL.resolve_loaded_media/3)
      end

      @desc "The post's author. Resolves synchronously from a `:with_creator`-preloaded `created.creator`; falls back to loading the `created` mixin."
      field :creator, :any_character do
        resolve(&Bonfire.Social.API.GraphQL.resolve_creator/3)
      end

      field(:activities, list_of(:activity),
        description: "All activities associated with this post (TODO)"
      )

      field :context, :any_context do
        resolve(fn post, _, _ ->
          subject_if_category =
            if e(post, :subject, :table_id, nil) == "2AGSCANBECATEG0RY0RHASHTAG",
              do: e(post, :subject, nil)

          context =
            e(post, :context, nil) || subject_if_category ||
              e(post, :tree, :parent, nil) ||
              e(post, :object, :tree, :parent, nil)

          context_id =
            Bonfire.Common.Enums.id(context) ||
              e(post, :context_id, nil) ||
              e(post, :tree, :parent_id, nil) ||
              e(post, :object, :tree, :parent_id, nil)

          cond do
            is_struct(context) -> {:ok, context}
            is_binary(context_id) -> {:ok, %{id: context_id}}
            true -> {:ok, nil}
          end
        end)
      end

      field :permission_grants, list_of(:boundary_permission) do
        resolve(fn post, _, _ ->
          acl_grants = e(post, :controlled, :acl, :grants, nil) || %{}

          if acl_grants == %{} do
            {:ok, []}
          else
            {verb_permissions, _} =
              Bonfire.Boundaries.VerbGrants.transform_acl_to_verb_format(acl_grants)

            grants =
              for {verb, circle_map} <- verb_permissions do
                can_ids = for {id, :can} <- circle_map, do: %{id: id, label: nil}
                cannot_ids = for {id, :cannot} <- circle_map, do: %{id: id, label: nil}
                %{permission: verb, can: can_ids, cannot: cannot_ids}
              end

            {:ok, grants}
          end
        end)
      end
    end

    object :other do
      field(:id, :id)
      field(:json, :json)
    end

    # for pagination
    connection(node_type: :post)

    object :verb do
      field(:verb, :string)

      field :verb_display, :string do
        resolve(fn
          %{verb: verb}, _, _ ->
            {:ok,
             verb
             |> Activities.verb_maybe_modify()
             |> Activities.verb_display()}
        end)
      end
    end

    object :activity do
      field(:id, :id)

      @desc "Whether its viewer may only discover its object, not read it: then its content is only what may be shown of it (name, summary, why the rest isn't shown, and its cover), as the web's closed card shows it"
      field(:restricted, :boolean) do
        resolve(fn activity, _, _ ->
          {:ok, Bonfire.Social.RestrictedContent.restricted?(activity)}
        end)
      end

      field(:date, :datetime) do
        resolve(fn %{id: id}, _, _ ->
          {:ok, Bonfire.Common.DatesTimes.date_from_pointer(id)}
        end)
      end

      field(:subject_id, :string)

      @desc "The actors (users, groups) its object mentions, from the `:tags` postload; none when its viewer may only discover it, null when the tags were not loaded"
      field(:mentions, list_of(:any_character)) do
        resolve(fn activity, _args, _info ->
          loaded_tags(activity, &match?(%{character: %{id: _}}, &1))
        end)
      end

      @desc "Who may see its object, in Mastodon's words (public, unlisted, private, direct), batched per request (`Bonfire.Boundaries.API.VisibilityDataloader`)"
      field :visibility, :string do
        resolve(fn activity, _args, %{context: %{loader: loader}} ->
          id = Map.get(activity, :object_id) || activity.id

          loader
          |> Dataloader.load(:visibility, :visibility, id)
          |> Helpers.on_load(&{:ok, Dataloader.get(&1, :visibility, :visibility, id)})
        end)
      end

      @desc "The hashtags its object is tagged with, from the `:tags` postload; none when its viewer may only discover it, null when the tags were not loaded"
      field(:hashtags, list_of(:hashtag)) do
        resolve(fn activity, _args, _info ->
          loaded_tags(activity, &(Types.object_type_schema(&1) == Bonfire.Tag.Hashtag))
        end)
      end

      @desc "Additional actors retained by the feed's existing page-local like/boost grouping."
      field(:subjects_more, list_of(:any_character)) do
        # FeedLoader falls back to the bare subject_id when an actor isn't loaded; a string
        # would fail the :any_character union, so follow pointers and drop anything else.
        resolve(fn activity, _args, _info ->
          actors =
            activity
            |> Map.get(:subjects_more, [])
            |> List.wrap()
            |> Enum.flat_map(fn subject ->
              case follow_pointer(subject) do
                {:ok, %{__struct__: _} = actor} -> [actor]
                _ -> []
              end
            end)

          {:ok, actors}
        end)
      end

      field(:subject, :any_character) do
        resolve(fn
          # boost activities carry the subject as a bare Needle.Pointer (preloaded but not
          # followed); follow it to the concrete actor so the :any_character union resolves it.
          # MUST come before the is_struct/0 clause (a Pointer is itself a struct). Mirrors :object.
          %{subject: %Needle.Pointer{} = pointer}, _args, _info ->
            follow_pointer(pointer)

          # use-parent fast path: a real, already-followed actor struct.
          %{subject: subject}, _args, _info
          when is_struct(subject) and not is_struct(subject, Ecto.Association.NotLoaded) ->
            {:ok, subject}

          # A replied-to parent resolves to an OBJECT (e.g. a Post) — it has a
          # creator but no :subject assoc, so return the author instead of
          # crashing the Dataloader on a schema without :subject. Activities have
          # a :subject key so they never match this clause.
          %{__struct__: _} = obj, _args, _info when not is_map_key(obj, :subject) ->
            {:ok, e(obj, :created, :creator, nil)}

          parent, _args, %{context: %{loader: loader}} ->
            loader
            |> Dataloader.load(Needle.Pointer, :subject, parent)
            |> Helpers.on_load(fn loader ->
              Dataloader.get(loader, Needle.Pointer, :subject, parent) |> follow_pointer()
            end)
        end)
      end

      field(:object_id, :string)

      field(:canonical_uri, :string) do
        resolve(fn activity, _, _ ->
          # Use preload_if_needed: false to rely on Dataloader batching
          # instead of lazy loading peered/created associations
          {:ok, Bonfire.Common.URIs.canonical_url(activity, preload_if_needed: false)}
        end)
      end

      field(:url, :string) do
        resolve(fn
          %{object: %{id: _} = object}, _, _ ->
            {:ok, Bonfire.Common.URIs.path(object) |> URIs.based_url()}

          activity, _, _ ->
            {:ok, Bonfire.Common.URIs.path(activity) |> URIs.based_url()}
        end)
      end

      field(:verb, :verb) do
        resolve(fn
          %{verb: %{id: _} = verb}, _, _ ->
            {:ok, verb}

          %{activity: %{verb: %{id: _} = verb}}, _, _ ->
            {:ok, verb}

          %{verb_id: verb_id}, _, _ ->
            {:ok, Bonfire.Boundaries.Verbs.get(verb_id) || %{verb: verb_id}}

          %{verb: %{verb: verb}}, _, _ ->
            {:ok, %{verb: verb}}

          other, _, _ ->
            warn(other, "not verb detected")
            {:ok, nil}
        end)
      end

      # field(:object_id, :string)
      # Use Dataloader to batch-load object pointers, then follow them to get actual objects
      field :object, :any_context do
        resolve(fn
          # use-parent fast path: resolve a feed-preloaded object synchronously (variant-D).
          %{object: %Needle.Pointer{} = pointer}, _args, _info ->
            follow_pointer(pointer)

          %{object: object}, _args, _info
          when is_struct(object) and not is_struct(object, Ecto.Association.NotLoaded) ->
            {:ok, object}

          activity, _args, %{context: %{loader: loader}} ->
            loader
            |> Dataloader.load(Needle.Pointer, :object, activity)
            |> Helpers.on_load(fn loader ->
              Dataloader.get(loader, Needle.Pointer, :object, activity) |> follow_pointer()
            end)
        end)
      end

      field :quoted, list_of(:any_context) do
        resolve(fn
          %{object: %Needle.Pointer{} = pointer}, _args, info ->
            quoted_from_pointer(pointer, info)

          %{object: object}, _args, info
          when is_struct(object) and not is_struct(object, Ecto.Association.NotLoaded) ->
            quoted_from_pointer(object, info)

          activity, _args, %{context: %{loader: loader}} = info ->
            loader
            |> Dataloader.load(Needle.Pointer, :object, activity)
            |> Helpers.on_load(fn loader ->
              loader
              |> Dataloader.get(Needle.Pointer, :object, activity)
              |> quoted_from_pointer(info)
            end)
        end)
      end

      # The group/topic a post was published in (`activity.tree.parent`), rendered
      # as "in <group>" in feeds. Needs the feed to preload :with_parent (else nil).
      field :context, :any_context do
        resolve(fn activity, _args, _info ->
          {:ok, e(activity, :tree, :parent, nil)}
        end)
      end

      field :media, list_of(:media) do
        description("Media attached to this activity")
        resolve(&Bonfire.Social.API.GraphQL.resolve_loaded_media/3)
      end

      # Use Dataloader for association loading to prevent N+1 queries
      # Dataloader batches all post_content loads across activities in a single query
      field(:object_post_content, :post_content) do
        resolve(Helpers.dataloader(Needle.Pointer, :object_post_content))
      end

      @desc "Whether its object is marked sensitive: then its body belongs behind a content warning, and its `summary`, if it has one, is the text of that warning. Otherwise a `summary` is only a summary. Null when its viewer may only discover it"
      field(:sensitive, :boolean) do
        resolve(fn
          %{restricted: true}, _args, _info ->
            {:ok, nil}

          %{sensitive: %Ecto.Association.NotLoaded{}} = activity,
          _args,
          %{context: %{loader: loader}} ->
            loader
            |> Dataloader.load(Needle.Pointer, :sensitive, activity)
            |> Helpers.on_load(fn loader ->
              {:ok,
               Dataloader.get(loader, Needle.Pointer, :sensitive, activity)
               |> e(:is_sensitive, nil) == true}
            end)

          # use-parent fast path: preloaded with the feed (eg. by `:with_object_more`)
          activity, _args, _info ->
            {:ok, e(activity, :sensitive, :is_sensitive, nil) == true}
        end)
      end

      # Dataloader fields for peered and created associations (prevents N+1 queries)
      field :peered, :peered do
        resolve(Helpers.dataloader(Needle.Pointer, :peered))
      end

      field :created, :created do
        resolve(Helpers.dataloader(Needle.Pointer, :created))
      end

      @desc "The edge (Like/Boost/Follow/Request) backing this activity — lets the notifications layer distinguish follow_request vs quote."
      field :edge, :edge do
        resolve(fn
          %{edge: edge}, _args, _info
          when is_struct(edge) and not is_struct(edge, Ecto.Association.NotLoaded) ->
            {:ok, edge}

          parent, _args, %{context: %{loader: loader}} ->
            loader
            |> Dataloader.load(Needle.Pointer, :edge, parent)
            |> Helpers.on_load(fn loader ->
              {:ok, Dataloader.get(loader, Needle.Pointer, :edge, parent)}
            end)
        end)
      end

      field :replied, :replied do
        description("Information about the thread, and replies to this activity (if any)")

        resolve(fn
          # use-parent fast path: when the feed query preloaded `replied`
          # (:with_replied / :with_object_more), resolve it synchronously.
          %{replied: replied}, _args, _info
          when is_struct(replied) and not is_struct(replied, Ecto.Association.NotLoaded) ->
            {:ok, replied}

          parent, _args, %{context: %{loader: loader}} ->
            loader
            |> Dataloader.load(Needle.Pointer, :replied, parent)
            |> Helpers.on_load(fn loader ->
              {:ok, Dataloader.get(loader, Needle.Pointer, :replied, parent)}
            end)
        end)
      end

      # field(:direct_replies, list_of(:replied)) do
      #   arg(:paginate, :paginate)

      #   # , args: %{my: :followed})
      #   resolve(Absinthe.Resolution.Helpers.dataloader(Needle.Pointer))
      # end

      # User interaction flags (batch-loaded via Dataloader.KV to prevent N+1 queries)
      field :liked_by_me, :boolean do
        resolve(fn
          activity, _args, %{context: %{loader: loader, current_user: user}} = _info ->
            if user && user.id do
              loader
              |> Dataloader.load(:user_interactions, :liked, %{
                user_id: user.id,
                activity_id: activity.id
              })
              |> Helpers.on_load(fn loader ->
                result =
                  Dataloader.get(loader, :user_interactions, :liked, %{
                    user_id: user.id,
                    activity_id: activity.id
                  })

                {:ok, result || false}
              end)
            else
              {:ok, false}
            end

          _activity, _args, _info ->
            {:ok, false}
        end)
      end

      field :boosted_by_me, :boolean do
        resolve(fn
          activity, _args, %{context: %{loader: loader, current_user: user}} = _info ->
            if user && user.id do
              loader
              |> Dataloader.load(:user_interactions, :boosted, %{
                user_id: user.id,
                activity_id: activity.id
              })
              |> Helpers.on_load(fn loader ->
                result =
                  Dataloader.get(loader, :user_interactions, :boosted, %{
                    user_id: user.id,
                    activity_id: activity.id
                  })

                {:ok, result || false}
              end)
            else
              {:ok, false}
            end

          _activity, _args, _info ->
            {:ok, false}
        end)
      end

      @desc "The viewer's own boost of this activity's object, or null. One lookup per activity: not for lists."
      field :my_boost, :activity do
        resolve(&my_boost/3)
      end

      field :bookmarked_by_me, :boolean do
        resolve(fn
          activity, _args, %{context: %{loader: loader, current_user: user}} = _info ->
            if user && user.id do
              loader
              |> Dataloader.load(:user_interactions, :bookmarked, %{
                user_id: user.id,
                activity_id: activity.id
              })
              |> Helpers.on_load(fn loader ->
                result =
                  Dataloader.get(loader, :user_interactions, :bookmarked, %{
                    user_id: user.id,
                    activity_id: activity.id
                  })

                {:ok, result || false}
              end)
            else
              {:ok, false}
            end

          _activity, _args, _info ->
            {:ok, false}
        end)
      end

      field :pinned_by_me, :boolean do
        resolve(fn
          activity, _args, %{context: %{loader: loader, current_user: user}} = _info ->
            if user && user.id do
              loader
              |> Dataloader.load(:user_interactions, :pinned, %{
                user_id: user.id,
                activity_id: activity.id
              })
              |> Helpers.on_load(fn loader ->
                result =
                  Dataloader.get(loader, :user_interactions, :pinned, %{
                    user_id: user.id,
                    activity_id: activity.id
                  })

                {:ok, result || false}
              end)
            else
              {:ok, false}
            end

          _activity, _args, _info ->
            {:ok, false}
        end)
      end

      # Engagement counts (from EdgeTotal system)
      # Use Dataloader to batch-load count associations, then extract the count value
      field :like_count, :integer do
        resolve(fn
          activity, _args, %{context: %{loader: loader}} = _info ->
            loader
            |> Dataloader.load(Needle.Pointer, :like_count, activity)
            |> Helpers.on_load(fn loader ->
              case Dataloader.get(loader, Needle.Pointer, :like_count, activity) do
                %{object_count: count} when is_integer(count) -> {:ok, count}
                _ -> {:ok, 0}
              end
            end)

          _activity, _args, _info ->
            {:ok, 0}
        end)
      end

      field :boost_count, :integer do
        resolve(fn
          activity, _args, %{context: %{loader: loader}} = _info ->
            loader
            |> Dataloader.load(Needle.Pointer, :boost_count, activity)
            |> Helpers.on_load(fn loader ->
              case Dataloader.get(loader, Needle.Pointer, :boost_count, activity) do
                %{object_count: count} when is_integer(count) -> {:ok, count}
                _ -> {:ok, 0}
              end
            end)

          _activity, _args, _info ->
            {:ok, 0}
        end)
      end

      field :replies_count, :integer do
        resolve(fn
          # use-parent fast path: :with_replied preloads the `replied` record,
          # which carries `direct_replies_count` — no Dataloader round needed.
          %{replied: %{direct_replies_count: count}}, _args, _info ->
            {:ok, (is_integer(count) && count) || 0}

          activity, _args, %{context: %{loader: loader}} = _info ->
            loader
            |> Dataloader.load(Needle.Pointer, :replied, activity)
            |> Helpers.on_load(fn loader ->
              case Dataloader.get(loader, Needle.Pointer, :replied, activity) do
                %{direct_replies_count: count} when is_integer(count) -> {:ok, count}
                _ -> {:ok, 0}
              end
            end)

          _activity, _args, _info ->
            {:ok, 0}
        end)
      end
    end

    connection(node_type: :activity)

    object :post_content do
      field(:name, :string)
      field(:summary, :string)

      @desc "The raw content as stored (may be markdown or HTML depending on editor)"
      field :raw_body, :string do
        resolve(fn post_content, _, _ ->
          {:ok, Map.get(post_content, :html_body)}
        end)
      end

      @desc "The content converted to HTML (for display)"
      field :html_body, :string do
        resolve(fn post_content, _, _ ->
          raw = Map.get(post_content, :html_body)

          html =
            if is_binary(raw) and raw != "" do
              Bonfire.Common.Text.maybe_markdown_to_html(raw, sanitize: true)
            else
              raw
            end

          {:ok, html}
        end)
      end
    end

    input_object :post_content_input do
      field(:name, :string)
      field(:summary, :string)
      field(:html_body, :string)
    end

    object :boost do
      field(:id, :id)

      field :edge, :edge do
        resolve(Helpers.dataloader(Needle.Pointer, :edge))
      end
    end

    object :like do
      field(:id, :id)

      field :edge, :edge do
        resolve(Helpers.dataloader(Needle.Pointer, :edge))
      end
    end

    object :follow do
      field(:id, :id)

      field :edge, :edge do
        resolve(Helpers.dataloader(Needle.Pointer, :edge))
      end
    end

    object :edge do
      field(:id, :id)
      field(:subject_id, :id)
      field(:object_id, :id)
      field(:table_id, :id)

      field :subject, :any_character do
        resolve(Helpers.dataloader(Needle.Pointer, :subject))
      end

      @desc "The edge's subject as an object, such as the quoting post on a quote request, read as the viewer (`subject` is for characters)"
      field :subject_object, :any_context do
        resolve(fn edge, _args, %{context: %{loader: loader}} ->
          loader
          |> Dataloader.load(Needle.Pointer, :subject, edge)
          |> Helpers.on_load(fn loader ->
            Dataloader.get(loader, Needle.Pointer, :subject, edge)
            |> follow_pointer()
            |> with_activity_tags()
          end)
        end)
      end

      field :object, :any_context do
        resolve(fn edge, _args, %{context: %{loader: loader}} ->
          loader
          |> Dataloader.load(Needle.Pointer, :object, edge)
          |> Helpers.on_load(fn loader ->
            Dataloader.get(loader, Needle.Pointer, :object, edge) |> follow_pointer()
          end)
        end)
      end
    end

    object :replied do
      field(:activity, :activity)
      field(:post, :post)
      field(:post_content, :post_content)

      field :thread_id, :id do
        description(
          "The id of the thread root, when it is loaded and readable; a thread the viewer can't read is not named"
        )

        resolve(fn parent, _args, _info ->
          case Map.get(parent, :thread) do
            thread when is_nil(thread) or is_struct(thread, Ecto.Association.NotLoaded) ->
              {:ok, nil}

            _loaded ->
              {:ok, Map.get(parent, :thread_id)}
          end
        end)
      end

      field :reply_to_id, :id do
        description(
          "The id of the post being replied to, when it is loaded and readable; request `replyTo { id }` to get it"
        )

        resolve(fn parent, _args, _info ->
          case Map.get(parent, :reply_to) do
            reply_to when is_nil(reply_to) or is_struct(reply_to, Ecto.Association.NotLoaded) ->
              {:ok, nil}

            _loaded ->
              {:ok, Map.get(parent, :reply_to_id)}
          end
        end)
      end

      field :reply_to, :activity do
        description("The post being replied to")

        resolve(fn parent, _args, %{context: %{loader: loader}} ->
          loader
          |> Dataloader.load(Needle.Pointer, :reply_to, parent)
          |> Helpers.on_load(fn loader ->
            case Dataloader.get(loader, Needle.Pointer, :reply_to, parent)
                 |> follow_pointer() do
              {:ok, %{} = obj} ->
                {:ok,
                 Bonfire.Common.Repo.maybe_preload(obj,
                   created: [creator: [:profile, :character]]
                 )}

              other ->
                other
            end
          end)
        end)
      end

      field(:direct_replies_count, :integer)
      field(:nested_replies_count, :integer)

      field(:total_replies_count, :integer)

      # FIXME
      # field(:direct_replies, list_of(:replied)) do
      #   arg(:paginate, :paginate)

      #   # , args: %{my: :followed})
      #   resolve(Absinthe.Resolution.Helpers.dataloader(Needle.Pointer))
      # end
    end

    object :thread_context do
      @desc "Activities that are ancestors of the specified activity (from newest to oldest, towards the root)"
      field(:ancestors, list_of(:activity))

      @desc "Activities that are descendants/replies to the specified activity"
      field(:descendants, list_of(:activity))
    end

    # NOTE: :media object and connection moved to Bonfire.Files.API.GraphQL

    # object :media do
    #   field :id, non_null(:id)

    #   field :path, :string

    #   field :size, :integer

    #   field :media_type, :string

    #   field :metadata, :json

    #   field :creator, :any_character do
    #     resolve(Absinthe.Resolution.Helpers.dataloader(Needle.Pointer))
    #   end

    #   field(:activity, :activity, description: "An activity associated with this media")

    #   field(:activities, list_of(:activity),
    #     description: "All activities associated with this media (TODO)"
    #   )

    #   field(:objects, list_of(:any_context),
    #     description: "All objects associated with this media (TODO)"
    #   )
    # end

    # connection(node_type: :media)

    # object :posts_page do
    #   field(:page_info, non_null(:page_info))
    #   field(:edges, non_null(list_of(non_null(:post))))
    #   field(:total_count, non_null(:integer))
    # end

    input_object :object_filter do
      field(:object_id, :id, description: "The ID of the object")
    end

    input_object :activity_filter do
      field(:activity_id, :id, description: "The ID of the activity")
      field(:object_id, :id, description: "The ID of the object")
    end

    enum :sort_order do
      value(:asc, description: "Ascending order")
      value(:desc, description: "Descending order")
    end

    enum :sort_by do
      value(:date_created, description: "Sort by date created")
      value(:like_count, description: "Sort by number of likes")
      value(:boost_count, description: "Sort by number of boosts")
      value(:reply_count, description: "Sort by number of replies")
      value(:num_flags, description: "Sort by flags (for moderators) (TODO)")
      value(:latest_reply, description: "Sort by latest reply")

      value(:num_activities,
        description:
          "Sort by number of associated activities, only when querying by object or media (TODO)"
      )
    end

    @doc "List of valid filter keys that can be passed to feed queries"
    def feed_filter_keys do
      [
        :feed_name,
        :feed_ids,
        :subjects,
        :subject_circles,
        :creators,
        :objects,
        :tags,
        :activity_types,
        :object_types,
        :media_types,
        :time_limit,
        :sort_by,
        :sort_order,
        :preload,
        :skip_current_user_preload,
        :show_objects_only_once,
        :dedup_by_like_or_boost
      ]
    end

    input_object :feed_filters do
      field(:show_objects_only_once, :boolean)
      field(:dedup_by_like_or_boost, :boolean)

      field(:feed_name, :string,
        description: "Specify which feed to query. For example: explore, my, local, remote"
      )

      field(:feed_ids, list_of(:id),
        description: "Optionally specify feed IDs (overrides feedName) (TODO)"
      )

      field :subjects, list_of(:string), description: "Optionally filter by activity subject IDs"

      field :subject_circles, list_of(:id),
        description:
          "Optionally filter by circle IDs (show posts from users in the specified circles)"

      field :creators, list_of(:string), description: "Optionally filter by object creator IDs"

      field :objects, list_of(:string),
        description: "Optionally filter by the username of the object (TODO)"

      field :tags, list_of(:string),
        description: "Optionally filter by hashtags or @ mentions (TODO)"

      field(:activity_types, list_of(:string),
        description: "Filter by activity type (eg. create, boost, follow) (TODO)"
      )

      # replaced by the two fields below: it took Mastodon's type names, which are the Mastodon adapter's vocabulary rather than this API's, and turned them into verbs, which is not what a category selects
      # field(:notification_types, list_of(:string),
      #   description:
      #     "Filter notifications by API notification type (eg. mention, favourite, reblog, follow)"
      # )

      field(:notification_categories, list_of(:string),
        description:
          "Notifications feeds only: keep what any of these notification categories selects (eg. mention, extra_replies, react, request), exactly as their tabs show it"
      )

      field(:exclude_notification_categories, list_of(:string),
        description:
          "Notifications feeds only: leave out what any of these notification categories selects"
      )

      field(:include_hidden_types, :boolean,
        description:
          "Notifications feed only: include the categories this user switched off in their preferences. Defaults to false, i.e. their own saved view. A read option rather than a filter, like `preload`."
      )

      field(:object_types, list_of(:string),
        description: "Filter by object type (eg. post, poll) (TODO)"
      )

      field :media_types, list_of(:string),
        description: "Filter by media type (eg. image, video, link) (TODO)"

      field(:time_limit, :integer,
        default_value: nil,
        description: "Include only recent activities (time limit in days) (TODO)"
      )

      field(:sort_by, :sort_by,
        default_value: :date_created,
        description: "Sort by date, likes, boosts, replies, etc..."
      )

      field(:sort_order, :sort_order,
        default_value: :desc,
        description: "Sort in ascending or descending order"
      )

      field(:preload, list_of(:string),
        description:
          "Preload options to avoid N+1 queries (eg. with_subject, with_creator, with_media)"
      )

      field(:skip_current_user_preload, :boolean,
        default_value: nil,
        description:
          "Set to false to load current user's subject data in feeds (needed for notifications)"
      )
    end

    input_object :post_filters do
      field(:id, :id)
    end

    object :social_queries do
      @desc "Get all posts"
      # field :posts, list_of(:post) do
      #   arg(:paginate, :paginate)
      #   resolve(&list_posts/3)
      # end
      connection field :posts, node_type: :post do
        meta(public: true)
        complexity(&page_complexity/2)
        resolve(&list_posts/3)
      end

      @desc "Get a post"
      field :post, :post do
        meta(public: true)
        arg(:filter, :post_filters)
        resolve(&get_post/3)
      end

      @desc "Get an activity"
      field :activity, :activity do
        meta(public: true)
        arg(:filter, :activity_filter)
        resolve(&get_activity/3)
      end

      @desc "Get a single status (an object's create-activity) by object id, with the activity subtree preloaded so sub-fields resolve synchronously (variant-D)"
      field :status, :activity do
        meta(public: true)
        arg(:id, non_null(:id))
        resolve(&get_status/3)
      end

      @desc "Several statuses by object id, in the order given; those the viewer may not read are left out"
      field :statuses, list_of(:activity) do
        meta(public: true)
        arg(:ids, non_null(list_of(non_null(:id))))
        resolve(&get_statuses/3)
      end

      @desc "One of the current user's notifications by activity id; not found unless published to their notifications or inbox"
      field :notification, :activity do
        arg(:id, non_null(:id))
        resolve(&get_notification/3)
      end

      @desc "How many of the current user's notifications they have not seen yet (Mastodon's `unread_count`)"
      field :unseen_notifications_count, :integer do
        @desc "Count no further than this, as Mastodon caps `unread_count`"
        arg(:limit, :integer)

        resolve(&unseen_notifications_count/3)
      end

      @desc "Get an object"
      field :object, :any_object do
        meta(public: true)
        arg(:filter, :object_filter)
        resolve(&get_activity/3)
      end

      @desc "Get thread context (ancestors and descendants) for an activity"
      field :thread_context, :thread_context do
        meta(public: true)
        arg(:id, non_null(:id))
        resolve(&get_thread_context/3)
      end

      @desc "Get activities in a feed"
      # field :feed, list_of(:activity) do
      #   arg(:filter, :feed_filters)
      #   arg(:paginate, :paginate)
      #   resolve(&feed/2)
      # end
      connection field :feed_activities, node_type: :activity do
        meta(public: true)
        arg(:filter, :feed_filters)

        complexity(&page_complexity/2)
        resolve(&feed/2)
      end

      @desc "Feed with the activity subtree preloaded so sub-fields resolve synchronously (no Needle.Pointer Dataloader rounds)"
      connection field :feed_activities_preloaded, node_type: :activity do
        meta(public: true)
        arg(:filter, :feed_filters)

        complexity(&page_complexity/2)
        resolve(&feed_preloaded/2)
      end

      @desc "Activities posted in a group (the group's outbox feed)"
      connection field :group_activities, node_type: :activity do
        meta(public: true)
        arg(:group_id, non_null(:id))
        arg(:filter, :feed_filters)
        complexity(&page_complexity/2)
        resolve(&group_activities/2)
      end

      @desc "Get objects in a feed (TODO)"
      connection field :feed_objects, node_type: :any_context do
        meta(public: true)
        arg(:filter, :feed_filters)
        complexity(&page_complexity/2)
        resolve(&feed_objects/2)
      end

      # @desc "Get media in a feed (TODO)"
      # connection field :feed_media, node_type: :media do
      #   arg(:filter, :feed_filters)
      #   resolve(&feed_media/2)
      # end

      @desc "List posts liked by the current user (favourites)"
      connection field :my_likes, node_type: :post do
        complexity(&page_complexity/2)
        resolve(&my_likes/2)
      end

      @desc "The current user's bookmarked statuses, most recently bookmarked first"
      connection field :my_bookmarks, node_type: :activity do
        complexity(&page_complexity/2)
        resolve(&my_bookmarks/2)
      end

      @desc "List users who liked a specific post/activity"
      field :likers_of, list_of(:user) do
        arg(:id, non_null(:id))
        resolve(&likers_of/3)
      end

      @desc "List users who boosted a specific post/activity"
      field :boosters_of, list_of(:user) do
        arg(:id, non_null(:id))
        resolve(&boosters_of/3)
      end
    end

    object :social_mutations do
      field :create_post, :post do
        arg(:post_content, non_null(:post_content_input))

        arg(:reply_to, :id)
        arg(:to_circles, list_of(:id))
        arg(:boundary, :string)
        arg(:permissions, list_of(:boundary_permission_input))
        arg(:context_id, :id)
        arg(:uploaded_media, list_of(:id))
        # quote a post (FEP-044f)
        arg(:quote_id, :id)

        resolve(&create_post/2)
      end

      field :edit_post, :post do
        arg(:post_id, non_null(:id))
        arg(:post_content, :post_content_input)
        arg(:boundary, :string)

        resolve(&update_post/2)
      end

      field :follow, :activity do
        arg(:username, :string)
        arg(:id, non_null(:string))

        resolve(fn args, info ->
          maybe_apply(Bonfire.Social.Graph.API.GraphQL, :follow, [args, info])
        end)
      end

      field :unfollow, :boolean do
        arg(:username, :string)
        arg(:id, non_null(:string))

        resolve(fn args, info ->
          maybe_apply(Bonfire.Social.Graph.API.GraphQL, :unfollow, [args, info])
        end)
      end

      field :accept_follow_request, :boolean do
        arg(:id, non_null(:id))

        resolve(fn args, info ->
          maybe_apply(Bonfire.Social.Graph.API.GraphQL, :accept_follow_request, [args, info])
        end)
      end

      field :reject_follow_request, :boolean do
        arg(:id, non_null(:id))

        resolve(fn args, info ->
          maybe_apply(Bonfire.Social.Graph.API.GraphQL, :reject_follow_request, [args, info])
        end)
      end

      field :boost, :activity do
        arg(:id, non_null(:string))

        resolve(&boost/2)
      end

      field :unboost, :boolean do
        arg(:id, non_null(:string))

        resolve(&unboost/2)
      end

      field :delete_post, :boolean do
        arg(:id, non_null(:string))

        resolve(&delete_post/2)
      end

      field :pin, :activity do
        arg(:id, non_null(:string))

        resolve(&pin/2)
      end

      field :unpin, :boolean do
        arg(:id, non_null(:string))

        resolve(&unpin/2)
      end

      field :like, :activity do
        arg(:id, non_null(:string))

        resolve(&like/2)
      end

      field :unlike, :boolean do
        arg(:id, non_null(:string))

        resolve(&unlike/2)
      end

      field :bookmark, :activity do
        arg(:id, non_null(:string))

        resolve(&bookmark/2)
      end

      field :unbookmark, :boolean do
        arg(:id, non_null(:string))

        resolve(&unbookmark/2)
      end

      field :flag, :activity do
        arg(:id, non_null(:string))

        resolve(&flag/2)
      end
    end

    object :social_subscriptions do
      # `Feeds.subscription_topics/2` resolves the boundary-gated topics LivePush
      # broadcasts to (a feed id for `feedName`, or a thread id for `threadId`).
      field :feed_activity, :activity do
        arg(:feed_name, :string)
        arg(:thread_id, :id)

        config(fn args, %{context: context} ->
          case Bonfire.Social.Feeds.subscription_topics(args, Map.get(context, :current_user)) do
            [] -> {:error, "Not authorized, or no such feed/thread"}
            topics -> {:ok, topic: topics}
          end
        end)

        # the published activity is the resolution root; return it as-is
        resolve(fn activity, _args, _res -> {:ok, activity} end)
      end
    end

    def list_posts(_parent, args, info) do
      {pagination_args, filters} =
        Pagination.pagination_args_filter(args)

      if posts = maybe_module(Bonfire.Posts) do
        posts.list_paginated(filters,
          current_user: GraphQL.current_user(info),
          pagination: pagination_args
        )
        |> Pagination.connection_paginate(pagination_args)
      else
        {:error, :not_found}
      end
    end

    def get_post(_parent, %{filter: %{id: id}} = _args, info) do
      maybe_apply(Bonfire.Posts, :read, [id, GraphQL.current_user(info)],
        fallback_return: {:error, :not_found}
      )
    end

    # Serves `activity` and `object`: a missing filter, a null id or an id that is not a valid ULID is "not found", not a crash or a query.
    def get_activity(_parent, %{filter: %{activity_id: id}}, info) do
      if Bonfire.Common.Types.is_uid?(id),
        do: Bonfire.Social.Activities.get(id, GraphQL.current_user(info)),
        else: {:error, :not_found}
    end

    def get_activity(_parent, %{filter: %{object_id: id}}, info) do
      if Bonfire.Common.Types.is_uid?(id),
        do: Bonfire.Social.Activities.read(id, GraphQL.current_user(info)),
        else: {:error, :not_found}
    end

    def get_activity(_parent, _args, _info), do: {:error, :not_found}

    # Read the OBJECT's create-activity (subject = author, so liking can't mis-attribute),
    # richly preloaded so the :activity sub-fields resolve synchronously (no Dataloader storm).
    # Single source of truth shared with `statuses(ids:)` (`FeedPipeline.single_status_preloads/0`).
    @single_status_preloads Bonfire.API.MastoCompat.FeedPipeline.single_status_preloads()
    @doc "Whether the viewer liked, boosted or bookmarked an object (`batch`: `:liked`, `:boosted`, `:bookmarked`), keyed by the object's own id, so a boost or like row says what the reader did to the post. Shared by posts and polls."
    def resolve_object_interaction(batch, object, %{context: %{loader: loader} = context}) do
      case context[:current_user] do
        %{id: user_id} ->
          # the source's key is named `activity_id`; it is matched against the edge's object
          key = %{user_id: user_id, activity_id: object.id}

          loader
          |> Dataloader.load(:user_interactions, batch, key)
          |> Helpers.on_load(&{:ok, Dataloader.get(&1, :user_interactions, batch, key) || false})

        _ ->
          {:ok, false}
      end
    end

    @doc "An object's `post_content`: the preloaded one when there is one, else batched by Dataloader. Shared by posts and messages."
    def resolve_post_content(%{post_content: pc}, _args, _info)
        when is_struct(pc) and not is_struct(pc, Ecto.Association.NotLoaded),
        do: {:ok, pc}

    def resolve_post_content(object, _args, %{context: %{loader: loader}}) do
      loader
      |> Dataloader.load(Needle.Pointer, :post_content, object)
      |> Helpers.on_load(fn loader ->
        {:ok, Dataloader.get(loader, Needle.Pointer, :post_content, object)}
      end)
    end

    @doc "An object's `activity`: one already loaded, with its preloads (favourites' tags), since Dataloader would reload it bare; else batched by Dataloader. Shared by posts and messages."
    def resolve_loaded_activity(%{activity: activity}, _args, _info)
        when is_struct(activity) and not is_struct(activity, Ecto.Association.NotLoaded),
        do: {:ok, activity}

    def resolve_loaded_activity(parent, args, info),
      do: Helpers.dataloader(Needle.Pointer, :activity).(parent, args, info)

    @doc "A post's or activity's `media`: the preloaded list (the feed's `:with_media`), else batched by Dataloader. An unloaded association would reach Absinthe, which wraps it into one item whose fields are all nil (live run L3)."
    def resolve_loaded_media(%{media: media}, _args, _info) when is_list(media), do: {:ok, media}

    def resolve_loaded_media(parent, args, info),
      do: Helpers.dataloader(Needle.Pointer, :media).(parent, args, info)

    @doc "Resolves an object's author: synchronously from a `:with_creator`-preloaded `created.creator`, else by loading the `created` mixin. Shared by every object type that has one (posts, polls)."
    def resolve_creator(object, _args, %{context: %{loader: loader}}) do
      case e(object, :created, :creator, nil) || e(object, :creator, nil) do
        creator
        when is_struct(creator) and not is_struct(creator, Ecto.Association.NotLoaded) ->
          {:ok, creator}

        _ ->
          loader
          |> Dataloader.load(Needle.Pointer, :created, object)
          |> Helpers.on_load(fn loader ->
            created = Dataloader.get(loader, Needle.Pointer, :created, object)
            creator = e(created, :creator, nil)

            if is_struct(creator) and
                 not is_struct(creator, Ecto.Association.NotLoaded) do
              {:ok, creator}
            else
              # The :created mixin loads without its nested :creator (stays
              # NotLoaded → null, e.g. a boosted post's author). Preload it.
              {:ok,
               e(
                 Bonfire.Common.Repo.maybe_preload(created,
                   creator: [:profile, :character]
                 ),
                 :creator,
                 nil
               )}
            end
          end)
      end
    end

    def get_status(_parent, %{id: id}, info) do
      current_user = GraphQL.current_user(info)

      case thread_context_status_activity(id, current_user) do
        %{id: _} = activity -> {:ok, activity}
        _ -> {:error, :not_found}
      end
    end

    def get_statuses(_parent, %{ids: ids}, info) do
      current_user = GraphQL.current_user(info)

      {:ok,
       ids
       |> Bonfire.Social.Objects.read_many(
         current_user: current_user,
         preload: @single_status_preloads
       )
       |> status_activities(current_user)}
    end

    def unseen_notifications_count(_parent, args, info) do
      case GraphQL.current_user(info) do
        %{} = current_user ->
          # the account as the context holds it, struct or id: Seen reads either (`Utils.current_account_or_id/1`), so no lookup here
          account =
            info.context |> Map.take([:current_account, :current_account_id]) |> Enum.to_list()

          {:ok,
           Bonfire.Social.Notifications.unseen_count(
             current_user,
             Keyword.put(account, :limit, args[:limit])
           )}

        _ ->
          {:error, "Not authenticated"}
      end
    end

    def get_notification(_parent, %{id: id}, info) do
      with %{} = current_user <- GraphQL.current_user(info),
           true <- Bonfire.Social.Notifications.published_to?(current_user, id),
           {:ok, activity} <- Activities.get(id, current_user: current_user) do
        {:ok,
         activity
         |> Activities.activity_preloads(
           # the feed's preloads and postloads (`get_feed/3`): `:tags` for `mentions`, `:with_parent` for `context`
           Bonfire.API.MastoCompat.FeedPipeline.feed_preloads() ++
             [:with_media, :tags, :with_parent],
           current_user: current_user,
           skip_boundary_check: true
         )
         |> List.wrap()
         |> Bonfire.Social.RestrictedContent.redact_unreadable(current_user)
         |> List.first()}
      else
        _ -> {:error, :not_found}
      end
    end

    defp thread_context_status_activity(id, current_user) when is_binary(id) do
      case Bonfire.Social.Objects.read(id,
             current_user: current_user,
             preload: @single_status_preloads
           ) do
        {:ok, object} ->
          object |> List.wrap() |> status_activities(current_user) |> List.first()

        _ ->
          nil
      end
    end

    defp thread_context_status_activity(_, _), do: nil

    # loaded as `status(id:)` loads a boost, so its `object` is the boosted post
    defp my_boost(%{object_id: object_id}, _args, info) when is_binary(object_id) do
      with %{id: _} = user <- GraphQL.current_user(info),
           {:ok, boost} <- Bonfire.Social.Boosts.get(user, object_id) do
        {:ok, thread_context_status_activity(boost.id, user)}
      else
        _ -> {:ok, nil}
      end
    end

    defp my_boost(_activity, _args, _info), do: {:ok, nil}

    # the tags `mentions` and `hashtags` read, postloaded once per list: `Objects.read` cannot load `:tags` in its query
    defp with_tags(activities, current_user) do
      tagged =
        activities
        |> Enum.filter(&is_struct/1)
        |> Activities.activity_preloads([:tags],
          current_user: current_user,
          skip_boundary_check: true
        )
        |> Map.new(&{&1.id, &1})

      Enum.map(activities, &Map.get(tagged, &1.id, &1))
    end

    # read objects as status activities, with tags; a boost's target is read too, so the reblog wraps the boosted post
    defp status_activities(objects, current_user) do
      activities = Enum.map(objects, &status_activity/1)

      boosted_by_id =
        activities
        |> Enum.filter(&match?(%{object: nil}, &1))
        |> Enum.map(& &1.object_id)
        |> Bonfire.Social.Objects.read_many(
          current_user: current_user,
          preload: @single_status_preloads
        )
        |> Map.new(&{&1.id, &1})

      activities
      |> Enum.map(fn
        %{object: nil, object_id: id} = activity -> Map.put(activity, :object, boosted_by_id[id])
        activity -> activity
      end)
      |> with_tags(current_user)
    end

    # a boost's activity is about another object, left nil for `status_activities/2` to read
    defp status_activity(%{id: id, activity: %{object_id: object_id} = activity})
         when is_binary(object_id) and object_id != id,
         do: Map.put(activity, :object, nil)

    defp status_activity(%{activity: activity} = object) when is_map(activity),
      do: Map.put(activity, :object, object)

    defp status_activity(%{id: id} = object), do: %{id: id, object_id: id, object: object}

    def get_thread_context(_parent, %{id: id} = _args, info) do
      current_user = GraphQL.current_user(info)

      with {:ok, _root} <- get_status(nil, %{id: id}, info) do
        get_thread_context_for_status(id, current_user)
      end
    end

    defp get_thread_context_for_status(id, current_user) do
      # Get ancestors (walking up the reply chain to root)
      ancestor_activities =
        case Bonfire.Social.Threads.determine_thread_path(id, current_user: current_user) do
          path when is_list(path) and length(path) > 0 ->
            # Fetch each ancestor activity with preloads for N+1 prevention
            path
            |> Enum.map(&thread_context_status_activity(&1, current_user))
            |> Enum.reject(&is_nil/1)

          _ ->
            []
        end

      thread_id = Bonfire.Social.Threads.fetch_thread_id(id) || id

      descendant_activities =
        case Bonfire.Social.Threads.list_replies(thread_id,
               current_user: current_user,
               preload: [:with_subject, :with_media, :with_reply_to]
             ) do
          %{edges: edges} when is_list(edges) ->
            edges
            |> Enum.filter(&thread_context_descendant?(&1, id))
            |> Enum.map(&thread_context_activity(&1, current_user))
            |> Enum.reject(&is_nil/1)

          _ ->
            []
        end

      {:ok,
       %{
         ancestors: ancestor_activities,
         descendants: descendant_activities
       }}
    end

    defp thread_context_descendant?(%{reply_to_id: reply_to_id}, id) when reply_to_id == id,
      do: true

    defp thread_context_descendant?(%{path: path}, id) when is_list(path),
      do: id in path

    defp thread_context_descendant?(%{activity: activity}, id),
      do: thread_context_descendant?(activity, id)

    defp thread_context_descendant?(%{node: node}, id),
      do: thread_context_descendant?(node, id)

    defp thread_context_descendant?(activity, id) do
      e(activity, :replied, :reply_to_id, nil) == id or id in e(activity, :replied, :path, [])
    end

    defp thread_context_activity(edge, current_user) do
      case thread_context_loaded_activity(edge) do
        %{id: _, object_id: _} = activity ->
          activity

        _ ->
          with id when is_binary(id) <- thread_context_edge_id(edge),
               activity when is_map(activity) <- thread_context_status_activity(id, current_user) do
            activity
          else
            _ -> nil
          end
      end
    end

    defp thread_context_loaded_activity(%{id: _, object_id: _} = activity), do: activity
    defp thread_context_loaded_activity(%{activity: activity}) when is_map(activity), do: activity

    defp thread_context_loaded_activity(%{node: %{activity: activity}}) when is_map(activity),
      do: activity

    defp thread_context_loaded_activity(%{node: %{id: _, object_id: _} = activity}), do: activity
    defp thread_context_loaded_activity(_), do: nil

    defp thread_context_edge_id(%{node: %{id: id}}), do: id
    defp thread_context_edge_id(%{id: id}), do: id
    defp thread_context_edge_id(_), do: nil

    # only the quoted posts the reader may read
    defp quoted_from_pointer(pointer_or_object, info) do
      case follow_pointer(pointer_or_object) do
        {:ok, %{id: _} = object} ->
          {:ok,
           Bonfire.Social.Tags.list_tags_quote(object)
           |> Bonfire.Social.Tags.readable_quotes(current_user: GraphQL.current_user(info))}

        _ ->
          {:ok, []}
      end
    end

    def feed_preloaded(args, info), do: feed(:activities_preloaded, nil, args, info)

    @doc false
    # Complexity for paginated fields (Phase 3 security): cost = page size × per-node child
    # complexity, so abusive `first:`/`last:` or deep selections are bounded past `max_complexity`
    # on the PUBLIC endpoint. Inert for internal `Absinthe.run` reads (no complexity analysis).
    # Defaults to page size 20 when no pagination arg is given.
    def page_complexity(args, child_complexity) do
      limit = Map.get(args, :first) || Map.get(args, :last) || 20
      max(limit, 1) * child_complexity + 1
    end

    @doc "Resolver for the group_activities connection using the group's outbox feed ids."
    def group_activities(args, info) do
      current_user = GraphQL.current_user(info)
      group_id = args[:group_id]

      group =
        case maybe_apply(Bonfire.Classify.Categories, :get, [
               group_id,
               [preload: :character, current_user: current_user]
             ]) do
          {:ok, g} -> g
          %{} = g -> g
          _ -> nil
        end

      if group do
        # Include child topics' feeds for parity with the web group page.
        feed_ids =
          maybe_apply(Bonfire.Classify.Categories, :group_feed_ids_with_subtopics, [
            group,
            [current_user: current_user]
          ]) || [group_id]

        feed(:activities, feed_ids, args, info)
      else
        {:error, "Group not found"}
      end
    end

    def feed(feed_type \\ :activities, feed_name \\ nil, args, info) do
      current_user = GraphQL.current_user(info)

      # A list feed_name is an explicit feed-id scope, used by group/topic feeds.
      {explicit_feed_ids, feed_name} =
        case feed_name do
          ids when is_list(ids) -> {ids, :custom}
          other -> {nil, other}
        end

      {pagination_args, filters} =
        Pagination.pagination_args_filter(args)

      filters = e(filters, :filter, %{})
      filters = if is_map(filters), do: filters, else: Map.new(filters)

      # A present feed_name key, even nil, intentionally overrides the default.
      feed_name_explicitly_set? = is_map(filters) and Map.has_key?(filters, :feed_name)
      feed_name_from_filter = e(filters, :feed_name, nil)

      feed_name_resolved =
        feed_name ||
          if feed_name_explicitly_set? do
            Types.maybe_to_atom(feed_name_from_filter)
          else
            Types.maybe_to_atom(
              Bonfire.Social.FeedLoader.feed_name_or_default(:default, current_user)
            )
          end

      feed_opts = [
        current_user: current_user,
        paginate: feed_paginate_opts(pagination_args),
        # a notifications read applies this user's hidden categories unless the caller asks for everything, which the Mastodon adapter always does (it has no stored per-kind preference of its own to honour). Lifted out of `filter` into an option, as `preload` is, since it says how to read the feed rather than what to select
        include_hidden:
          e(filters, :include_hidden_types, nil) || e(filters, "include_hidden_types", false),
        # API feeds rely on field resolvers unless a caller asks for explicit preloads.
        preload:
          case e(filters, :preload, nil) || e(filters, "preload", nil) do
            preload_list when is_list(preload_list) and preload_list != [] ->
              # Convert string preload options to atoms (for Mastodon API N+1 optimization)
              Enum.map(preload_list, &Types.maybe_to_atom/1)

            _ ->
              # Fall back to existing logic based on feed_type
              case feed_type do
                :objects ->
                  :per_object

                :media ->
                  :per_media

                # Preload the activity subtree for synchronous API reads.
                :activities_preloaded ->
                  # :with_verb so the verb name resolves (e.g. "Boost") for reblog detection
                  [
                    :with_verb,
                    :with_subject,
                    :with_creator,
                    :with_object_more,
                    :with_post_content,
                    :with_replied,
                    # tree.parent, the group or topic it was published in, which `context` reads (as the web feeds' defaults load it)
                    :with_parent
                  ]

                _activities ->
                  # Keep API feeds light; callers can opt into tree preloads when needed.
                  false
              end
          end
      ]

      feed_result =
        with {:ok, filters} <- only_readable_circles(filters, current_user),
             {:ok, filters} <- normalize_notification_filters(feed_name_resolved, filters) do
          if is_list(explicit_feed_ids) and explicit_feed_ids != [] do
            # Bypass preset resolution for explicit group/topic feed ids.
            Bonfire.Social.FeedLoader.feed_filtered(explicit_feed_ids, filters, feed_opts)
          else
            Bonfire.Social.FeedActivities.feed(feed_name_resolved, filters, feed_opts)
          end
        end

      case feed_result do
        {:error, _} = error ->
          error

        %{edges: edges} when is_list(edges) and length(edges) > 0 ->
          # Media requires postloading because it uses complex join logic; tags (mentions) need `Repo.preload` to list more than one (`Activities`, `:tags`).
          postloads = [:with_media, :tags]

          edges =
            edges
            |> Activities.activity_preloads(postloads,
              current_user: current_user,
              skip_boundary_check: true,
              preload_nested: {[:activity], []}
            )
            # a feed lists what its viewer may see, so it can hold a post they may only discover: shown as the web's closed card shows it, for this API and the Mastodon one built on it, since an API client shows whatever it is given
            |> Bonfire.Social.RestrictedContent.redact_unreadable(current_user)

          feed_paginate(feed_type, %{feed_result | edges: edges}, pagination_args)

        _ ->
          feed_paginate(feed_type, feed_result, pagination_args)
      end
    end

    # A circle filter reads only circles the reader may read (`Circles.readable_ids/2`, as the web feed and the circle page): anyone else's list or block circle would show who is in it through whose posts come back
    defp only_readable_circles(%{subject_circles: [_ | _] = ids} = filters, user) do
      case Bonfire.Boundaries.Circles.readable_ids(ids, user) do
        [] -> {:error, :not_found}
        readable -> {:ok, Map.put(filters, :subject_circles, readable)}
      end
    end

    defp only_readable_circles(filters, _user), do: {:ok, filters}

    # Relay uses :first/:last; the Bonfire paginator reads :limit.
    defp feed_paginate_opts(pagination_args) when is_list(pagination_args) do
      case pagination_args[:first] || pagination_args[:last] do
        limit when is_integer(limit) -> Keyword.put_new(pagination_args, :limit, limit)
        _ -> pagination_args
      end
    end

    defp feed_paginate_opts(pagination_args), do: pagination_args || true

    # notification categories are Bonfire's own (`Bonfire.Social.Notifications.categories/0`), and pass straight through to the feed filters of the same names, which select exactly what each category's chip shows. Mastodon's type names are the Mastodon adapter's to translate, not this API's. A key naming no category is refused, since it would otherwise filter nothing and look like an empty result
    defp normalize_notification_filters(feed_name, filters) do
      asked =
        Enum.flat_map(
          ["notification_categories", "exclude_notification_categories"],
          # both key forms, since `e/3` reads atom keys only and a filter can arrive with either
          &List.wrap(Map.get(filters, String.to_existing_atom(&1)) || Map.get(filters, &1))
        )

      known =
        Enum.map(Bonfire.Social.Notifications.categories(), fn {key, _} -> to_string(key) end)

      cond do
        asked == [] ->
          {:ok, filters}

        Types.maybe_to_atom(feed_name) not in [:notifications, :notifications_class] ->
          {:error, "notificationCategories can only be used with a notifications feed"}

        Enum.any?(asked, &(to_string(&1) not in known)) ->
          {:error, "Unsupported notification category"}

        true ->
          {:ok, filters}
      end
    end

    # Follow a bare Needle.Pointer to its concrete object: boost subjects and object pointers
    # are loaded as unfollowed pointers that the :any_character/:any_context unions can't type,
    # so dereference them; pass a real (already-loaded) struct through; nil otherwise. Shared by
    # the :subject/:object resolvers and the :edge.object resolver.
    defp follow_pointer(%Needle.Pointer{} = pointer) do
      case Bonfire.Common.Needles.follow!(pointer, skip_boundary_check: true) do
        %{__struct__: _} = object -> {:ok, object}
        _ -> {:ok, nil}
      end
    end

    defp follow_pointer(object) when is_struct(object), do: {:ok, object}
    defp follow_pointer(_), do: {:ok, nil}

    # the activity's preloaded tags that `keep?` selects: none when its viewer may only discover it, nil when the tags were not loaded
    defp loaded_tags(%{restricted: true}, _keep?), do: {:ok, []}

    defp loaded_tags(activity, keep?) do
      case Map.get(activity, :tags) do
        tags when is_list(tags) -> {:ok, Enum.filter(tags, keep?)}
        _ -> {:ok, nil}
      end
    end

    # the quoting post's activity with its tags, for its `mentions` and `hashtags`: one query per quote
    defp with_activity_tags({:ok, %Bonfire.Data.Social.Post{} = post}),
      do: {:ok, Bonfire.Common.Repo.maybe_preload(post, activity: Activities.tags_preload())}

    defp with_activity_tags(other), do: other

    defp feed_paginate(feed_type, feed, pagination_args) do
      Pagination.connection_paginate(feed, pagination_args,
        item_prepare_fun:
          case feed_type do
            :objects ->
              fn fp -> Activities.activity_under_object(e(fp, :activity, nil) || fp) end

            :media ->
              fn fp -> Activities.activity_under_media(e(fp, :activity, nil) || fp) end

            _activities ->
              fn fp -> e(fp, :activity, nil) || fp end
          end
      )
    end

    def feed_objects(feed_name \\ nil, args, info) do
      feed(:objects, feed_name, args, info)
    end

    def feed_media(feed_name \\ nil, args, info) do
      feed(:media, feed_name, args, info)
    end

    # defp my_feed(%{} = parent, _args, _info) do
    #   Bonfire.Social.FeedActivities.my_feed(parent)
    #   |> feed()
    # end

    # defp my_notifications(%User{} = user, _args, _info) do
    #   Bonfire.Social.FeedActivities.feed(:notifications, user)
    #   |> feed()
    # end

    # defp all_flags(%{} = user_or_account, _args, _info) do
    #   Bonfire.Social.Flags.list(user_or_account)
    #   |> feed()
    # end

    # defp feed(%{edges: feed}) when is_list(feed) do
    #   {:ok, Enum.map(feed, &Map.get(&1, :activity))}
    # end
    # defp feed(_), do: {:ok, nil}

    defp create_post(args, info) do
      with {:ok, user} <- GraphQL.current_user_or_not_logged_in(info) do
        verb_grants =
          case args[:permissions] do
            perms when is_list(perms) and perms != [] ->
              perms
              |> Map.new(fn %{permission: verb, can: can_ids, cannot: cannot_ids} ->
                circle_map =
                  Enum.map(can_ids || [], &{&1, :can}) ++
                    Enum.map(cannot_ids || [], &{&1, :cannot})

                {verb, Map.new(circle_map)}
              end)
              |> Bonfire.Boundaries.VerbGrants.transform_to_verb_grants_format()

            _ ->
              nil
          end

        with {:ok, post_attrs} <- post_attrs_with_uploaded_media(args, user),
             opts =
               [
                 post_attrs: post_attrs,
                 current_user: user,
                 context: info
               ]
               |> maybe_put(:boundary, args[:boundary])
               |> maybe_put(:verb_grants, verb_grants)
               |> maybe_put(:context_id, args[:context_id])
               |> maybe_put(:quotes, if(args[:quote_id], do: [args[:quote_id]])),
             # through `Nomad`, so a client signed in with an account from elsewhere acts through their server (a local user's post is `publish/1`, as before)
             {:ok, post} <-
               maybe_apply(Bonfire.Posts, :nomad, [:publish, opts],
                 fallback_return: {:error, :not_found}
               ) do
          # the published post has no Dataloader batch behind it, and `canonical_uri` classifies its locality from `created.peered`
          post = Bonfire.Common.Repo.maybe_preload(post, activity: [created: :peered])

          {:ok, maybe_put(post, :context_id, args[:context_id])}
        end
      end
    end

    defp post_attrs_with_uploaded_media(%{uploaded_media: ids} = args, user)
         when is_list(ids) and ids != [] do
      with {:ok, media} <- fetch_owned_media(ids, user) do
        {:ok, Map.put(args, :uploaded_media, media)}
      end
    end

    defp post_attrs_with_uploaded_media(args, _user), do: {:ok, args}

    # Every requested upload must exist and belong to the posting user.
    defp fetch_owned_media(ids, user) do
      user_id = Bonfire.Common.Enums.id(user)
      media_module = Bonfire.Common.Extend.maybe_module(Bonfire.Files.Media)

      ids
      |> List.wrap()
      |> Enum.reduce_while({:ok, []}, fn id, {:ok, acc} ->
        with true <- Bonfire.Common.Types.is_uid?(id),
             true <- !is_nil(media_module),
             {:ok, loaded_media} <- media_module.one(id: id),
             true <- Bonfire.Common.Enums.id(Map.get(loaded_media, :creator_id)) == user_id do
          {:cont, {:ok, [loaded_media | acc]}}
        else
          _ -> {:halt, {:error, "Media not found or not owned"}}
        end
      end)
      |> case do
        {:ok, media} -> {:ok, Enum.reverse(media)}
        error -> error
      end
    end

    defp update_post(%{post_id: post_id} = args, info) do
      with {:ok, user} <- GraphQL.current_user_or_not_logged_in(info),
           {:ok, post} <- Bonfire.Common.Needles.get(post_id, current_user: user) do
        post =
          if content = args[:post_content] do
            case maybe_apply(Bonfire.Posts, :update, [post, %{post_content: content}],
                   fallback_return: {:error, :not_found}
                 ) do
              {:ok, updated} ->
                updated

              {:error, e} ->
                error(e, "Failed to update post content")

              e ->
                warn(e, "Unexpected error while updating post content")
                post
            end
          else
            post
          end

        if boundary = args[:boundary] do
          previous_preset = Bonfire.Boundaries.Controlleds.get_preset_on_object(post)

          if boundary != previous_preset,
            do:
              Bonfire.Social.Objects.reset_preset_boundary(user, post, previous_preset,
                to_boundaries: boundary
              )
        end

        {:ok, post}
      end
    end

    # Re-read the acted-on object so `*ByMe`/`*Count` reflect persisted reactions.
    defp reaction_status(_reaction, id, info) do
      get_status(nil, %{id: id}, info)
    end

    defp boost(%{id: id}, info) do
      user = GraphQL.current_user(info)

      if user do
        with {:ok, f} <- Bonfire.Social.Boosts.boost(user, id) do
          reaction_status(f, id, info)
        else
          {:error, :already_boosted} -> {:error, l("You already boosted this.")}
          other -> other
        end
      else
        {:error, "Not authenticated"}
      end
    end

    defp like(%{id: id}, info) do
      user = GraphQL.current_user(info)

      if user do
        with {:ok, f} <- Bonfire.Social.Likes.like(user, id),
             do: reaction_status(f, id, info)
      else
        {:error, "Not authenticated"}
      end
    end

    defp unlike(%{id: id}, info) do
      with {:ok, user} <- GraphQL.current_user_or_not_logged_in(info),
           {:ok, _} <- Bonfire.Social.Likes.unlike(user, id) do
        {:ok, true}
      end
    end

    defp unboost(%{id: id}, info) do
      with {:ok, user} <- GraphQL.current_user_or_not_logged_in(info),
           {:ok, _} <- Bonfire.Social.Boosts.unboost(user, id) do
        {:ok, true}
      end
    end

    # who may pin is `Pins.pin`'s call (others' posts too); a repeat pin answers the existing one
    defp pin(%{id: id}, info) do
      with {:ok, user} <- GraphQL.current_user_or_not_logged_in(info),
           {:ok, pin} <- Bonfire.Social.Pins.pin(user, id) do
        reaction_status(pin, id, info)
      end
    end

    defp unpin(%{id: id}, info) do
      with {:ok, user} <- GraphQL.current_user_or_not_logged_in(info),
           {:ok, _} <- Bonfire.Social.Pins.unpin(user, id) do
        {:ok, true}
      end
    end

    # who may delete is the `:delete` boundary's call, in `Objects.delete/2`
    defp delete_post(%{id: id}, info) do
      with {:ok, user} <- GraphQL.current_user_or_not_logged_in(info),
           {:ok, _} <- Bonfire.Social.Objects.delete(id, current_user: user) do
        {:ok, true}
      end
    end

    defp bookmark(%{id: id}, info) do
      user = GraphQL.current_user(info)

      if user do
        # Bookmarks.bookmark expects an object, while Likes.like accepts an id.
        with {:ok, object} <-
               Bonfire.Common.Needles.get(id, current_user: user, verbs: [:read]),
             {:ok, f} <- Bonfire.Social.Bookmarks.bookmark(user, object) do
          reaction_status(f, id, info)
        end
      else
        {:error, "Not authenticated"}
      end
    end

    defp unbookmark(%{id: id}, info) do
      with {:ok, user} <- GraphQL.current_user_or_not_logged_in(info),
           {:ok, _} <- Bonfire.Social.Bookmarks.unbookmark(user, id) do
        {:ok, true}
      end
    end

    def my_likes(args, info) do
      with {:ok, user} <- GraphQL.current_user_or_not_logged_in(info) do
        {pagination_args, _filters} = Pagination.pagination_args_filter(args)

        result =
          Bonfire.Social.Likes.list_my(
            current_user: user,
            # the paginator reads `:limit`, Relay sends `:first` (it answered 20 whatever the limit)
            paginate: feed_paginate_opts(pagination_args)
          )

        # Batch-preload media on the liked posts so the `:post.media` sub-field resolves
        # without an N+1, and their activity's tags, which `mentions` and `hashtags` read (`:post.activity` uses an activity already loaded)
        media_by_id =
          result
          |> e(:edges, [])
          |> Enum.map(&liked_post/1)
          |> Enum.reject(&is_nil/1)
          |> Bonfire.Common.Repo.maybe_preload([
            :media,
            activity:
              Activities.tags_preload() ++
                if(Bonfire.Common.Extend.module_enabled?(Bonfire.Classify.Tree),
                  # the group or topic it was published in, which `:activity.context` reads (as `:with_parent` loads it)
                  do: [tree: [parent: [character: [:peered], profile: :icon]]],
                  else: []
                )
          ])
          |> Map.new(&{e(&1, :id, nil), &1})

        result
        |> Pagination.connection_paginate(pagination_args,
          item_prepare_fun: fn like ->
            # Return the liked post directly (node_type is :post), media-preloaded.
            post = liked_post(like)
            Map.get(media_by_id, e(post, :id, nil), post)
          end
        )
      end
    end

    defp liked_post(like), do: e(like, :edge, :object, nil) || e(like, :object, nil)

    # bookmarkable, but not statuses
    @bookmarks_not_statuses [Bonfire.Classify.Category, Bonfire.Data.Identity.User]

    # not the `bookmarks` feed: its deferred join drops bookmarks with no feed entry
    def my_bookmarks(args, info) do
      with {:ok, user} <- GraphQL.current_user_or_not_logged_in(info) do
        {pagination_args, _filters} = Pagination.pagination_args_filter(args)

        result =
          Bonfire.Social.Bookmarks.list_my(
            current_user: user,
            paginate: feed_paginate_opts(pagination_args),
            # in SQL, so pages stay full
            exclude_object_types: @bookmarks_not_statuses
          )

        # as `get_statuses/3` reads them: readable objects only
        objects =
          result
          |> e(:edges, [])
          |> Enum.map(&bookmarked_object_id/1)
          |> Enum.reject(&is_nil/1)
          |> Bonfire.Social.Objects.read_many(
            current_user: user,
            preload: @single_status_preloads
          )

        # keyed by the bookmarked object: a boost's activity names the boosted post
        activities_by_object_id =
          objects
          |> status_activities(user)
          |> then(&Enum.zip(objects, &1))
          |> Map.new(fn {object, activity} -> {object.id, activity} end)

        result
        |> Map.update(
          :edges,
          [],
          &Enum.filter(&1, fn bookmark ->
            Map.has_key?(activities_by_object_id, bookmarked_object_id(bookmark))
          end)
        )
        |> Pagination.connection_paginate(pagination_args,
          item_prepare_fun: &Map.get(activities_by_object_id, bookmarked_object_id(&1))
        )
      end
    end

    defp bookmarked_object_id(bookmark),
      do: e(bookmark, :edge, :object_id, nil) || e(bookmark, :object_id, nil)

    defp likers_of(_parent, %{id: id}, info) do
      list_interaction_subjects(Bonfire.Social.Likes, id, info)
    end

    defp boosters_of(_parent, %{id: id}, info) do
      list_interaction_subjects(Bonfire.Social.Boosts, id, info)
    end

    # Shared helper for listing users who performed an interaction (like/boost) on an object
    defp list_interaction_subjects(module, id, info) do
      case module.list_of(id, current_user: GraphQL.current_user(info), preload: :subject) do
        %{edges: edges} ->
          users =
            edges
            |> Enum.map(fn edge -> e(edge, :edge, :subject, nil) || e(edge, :subject, nil) end)
            |> Enum.reject(&is_nil/1)

          {:ok, users}

        _ ->
          {:ok, []}
      end
    end

    defp flag(%{id: id}, info) do
      user = GraphQL.current_user(info)

      if user do
        with {:ok, f} <- Bonfire.Social.Flags.flag(user, id),
             {:ok, activity} <- flag_activity(f) do
          {:ok, activity}
        end
      else
        {:error, "Not authenticated"}
      end
    end

    defp flag_activity(flag) do
      flag
      |> Bonfire.Common.Repo.maybe_preload(:activity)
      |> e(:activity, nil)
      |> case do
        %{id: _} = activity -> {:ok, activity}
        _ -> {:error, "Could not resolve flag activity"}
      end
    end
  end
end
