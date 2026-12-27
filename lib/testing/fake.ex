defmodule Bonfire.Social.Fake do
  # import Bonfire.Files.Simulation
  import Untangle
  import Ecto.Query, only: [from: 2]
  use Bonfire.Common.E
  # alias Bonfire.Posts
  # alias Bonfire.Social.Graph.Follows
  alias Bonfire.Common
  # alias Common.Types

  def fake_remote_user!() do
    {:ok, user} =
      Common.Utils.maybe_apply(Bonfire.Federate.ActivityPub.Simulate, :fake_remote_user, [])

    user
  end

  def feed_preset_test_params do
    # Get feed presets from config and transform them into test parameters
    feed_presets = Application.fetch_env!(:bonfire_social, Bonfire.Social.Feeds)[:feed_presets]

    preload_rules =
      Application.fetch_env!(:bonfire_social, Bonfire.Social.FeedLoader)[
        :preload_rules
      ]

    # preload_default_include = Application.compile_env(:bonfire_social, Bonfire.Social.FeedLoader)[
    #                            :preload_defaults
    #                          ][:feed][:include]
    preload_by_context =
      Application.fetch_env!(:bonfire_social, Bonfire.Social.FeedLoader)[
        :preload_by_context
      ]

    # Generate test parameters from config
    for {preset, %{filters: filters} = preset_details} <- feed_presets do
      # filters =
      #   Map.merge(filters, preset_details[:parameterized] || %{})
      #   |> debug("filters for #{preset}")

      # |> Enums.struct_to_map()
      # |> Map.drop([:__typename])

      # Get preloads from preload rules based on feed config
      postloads =
        Bonfire.Social.FeedLoader.preloads_from_filters(filters, preload_rules)

      context_preloads = preload_by_context[:query] || []

      preloads =
        postloads
        |> Enum.filter(&Enum.member?(context_preloads, &1))

      # preloads =
      #   if preset in [:local, :remote] do
      #     preloads ++ [:with_object_peered]
      #   else
      #     preloads
      #   end

      %{
        preset: preset,
        filters: filters,
        preloads: preloads,
        postloads: postloads,
        parameterized: preset_details[:parameterized]
      }
    end ++
      [
        # no filters
        %{preset: nil, filters: %{}, preloads: [], postloads: [], parameterized: %{}}
      ]
  end

  # Helper to create appropriate test content based on feed type
  def create_test_content(preset, user, other_user, i \\ 1) do
    posts_fake = Common.Extend.maybe_module(Bonfire.Posts.Fake)
    follows = Common.Extend.maybe_module(Bonfire.Social.Graph.Follows)
    instances = Common.Extend.maybe_module(Bonfire.Federate.ActivityPub.Instances)
    peered = Common.Extend.maybe_module(Bonfire.Federate.ActivityPub.Peered)

    case preset do
      :my ->
        {:ok, %Bonfire.Data.Social.Follow{}} =
          follows.follow(user, other_user)

        #  {:ok, %Bonfire.Data.Social.Follow{} = follow} =
        #          Bonfire.Social.Graph.Follows.follow(other_user, user)

        post =
          posts_fake.fake_post!(other_user, "public", %{
            post_content: %{
              name: "followed user post #{i}",
              html_body: "content from someone I follow #{i}"
            }
          })

        {post, nil}

      :remote ->
        remote_user = Bonfire.Me.Fake.fake_user!("test_remote_user")

        instance_domain = "example.local"
        instance_url = "https://#{instance_domain}"
        actor_url = "#{instance_url}/actors/other_user"
        boundary = "public"

        {:ok, _instance} =
          instances.get_or_create(instance_url)
          |> debug("instance created")

        {:ok, _peered} =
          peered.save_canonical_uri(remote_user, actor_url)
          |> debug("user attached to instance")

        remote_post =
          posts_fake.fake_post!(remote_user, boundary, %{
            post_content: %{
              name: "remote post #{i}",
              html_body: "content from fediverse #{i}"
            }
          })

        post_url = "#{instance_url}/post/1"

        {:ok, _peered_post} =
          peered.save_canonical_uri(remote_post, post_url)
          |> debug("post attached to instance")

        # `fake_post!` publishes the post to this instance's *local* feed (public posts
        # land there). A genuinely federated post would instead arrive in the federated
        # feed, so repoint it there: this keeps it visible in the remote/federated feed
        # while excluding it from local timelines (which treat every local-feed entry as
        # local-authored — see Bonfire.Social.Activities.maybe_filter/3 `:origin`).
        move_to_federated_feed(remote_post, boundary)

        {remote_post, nil}

      :notifications ->
        create_test_content(:likes, other_user, user, i)

        create_test_content(:mentions, user, other_user, i)
        create_test_content(:my_boosts, other_user, user, i)

      # the same content as the notifications feed, which is what this preset's query must still return when it unions the inbox in. The inbox half wants a direct message, and `:messages` above is still a stub, so that case arrives with it
      :notifications_class ->
        create_test_content(:notifications, user, other_user, i)

      :likes ->
        post =
          posts_fake.fake_post!(other_user, "public", %{
            post_content: %{name: "likeable post #{i}", html_body: "likeable content #{i}"}
          })

        {:ok, like} = Bonfire.Social.Likes.like(user, post)
        {post, like}

      :my_boosts ->
        post =
          posts_fake.fake_post!(other_user, "public", %{
            post_content: %{name: "boostable post #{i}", html_body: "boostable content #{i}"}
          })

        {:ok, boost} = Bonfire.Social.Boosts.boost(user, post)
        {post, boost}

      :user_followers ->
        {:ok, follow} = follows.follow(user, other_user)

        {other_user, follow}

      :user_following ->
        {:ok, follow} = follows.follow(other_user, user)

        {user, follow}

      :my_requests ->
        # TODO
        {nil, nil}

      :bookmarks ->
        post =
          posts_fake.fake_post!(other_user, "public", %{
            post_content: %{
              name: "bookmarkable post #{i}",
              html_body: "bookmarkable content #{i}"
            }
          })

        {:ok, _bookmark} = Bonfire.Social.Bookmarks.bookmark(user, post)

        {post, nil}

      :hashtag ->
        post =
          posts_fake.fake_post!(user, "public", %{
            post_content: %{name: "tagged post #{i}", html_body: "post with #test #{i}"}
          })

        {post, nil}

      :mentions ->
        post =
          posts_fake.fake_post!(other_user, "public", %{
            post_content: %{
              name: "mention me #{i}",
              html_body: "@#{user.character.username} hey #{i}"
            }
          })

        {post, nil}

      :trending_links ->
        post =
          posts_fake.fake_post!(user, "public", %{
            post_content: %{
              name: "link post #{i}",
              html_body: "post with link https://doi.org/10.1080/1047840X.2012.720832 #{i}"
            }
          })
          |> debug("created post with link")

        media = e(post, :media, nil) || e(post, :activity, :media, nil) || []

        {List.first(media), post}

      :my_flags ->
        post =
          posts_fake.fake_post!(other_user, "public", %{
            post_content: %{name: "flagged post #{i}", html_body: "content #{i}"}
          })

        # {:ok, post} = Bonfire.Posts.read(post.id, current_user: user)

        {:ok, flag} = Bonfire.Social.Flags.flag(user, post)
        {post, flag}

      :flagged_content ->
        post =
          posts_fake.fake_post!(
            Bonfire.Me.Fake.fake_user!("author of flagged content #{i}"),
            "mentions",
            %{
              post_content: %{name: "flagged post #{i}", html_body: "content #{i}"}
            }
          )

        {:ok, flag} = Bonfire.Social.Flags.flag(other_user, post, skip_boundary_check: true)
        {post, flag}

      :image_standalone ->
        media = upload_media(:images, user, "Image Media #{i}")
        activity = publish_media(user, media)

        {media, activity}

      :image_post ->
        media = upload_media(:images, user, "Post Media #{i}")
        post = post_with_media(user, media, "Post with image #{i}")

        {media, post}

      :images ->
        create_media_content(user, other_user, i, :image_standalone, :image_post)

      :video_standalone ->
        media = upload_media(:videos, user, "Video Media #{i}")
        activity = publish_media(user, media)

        {media, activity}

      :video_post ->
        media = upload_media(:videos, user, "Video Media #{i}")
        post = post_with_media(user, media, "Post with video #{i}")

        {media, post}

      :videos ->
        create_media_content(user, other_user, i, :video_standalone, :video_post)

      :audio_standalone ->
        media = upload_media(:audio, user, "Audio Media #{i}")
        activity = publish_media(user, media)

        {media, activity}

      :audio_post ->
        media = upload_media(:audio, user, "Audio Media #{i}")
        post = post_with_media(user, media, "Post with audio #{i}")

        {media, post}

      :audio ->
        create_media_content(user, other_user, i, :audio_standalone, :audio_post)

      :research ->
        url = "https://doi.org/10.1080/1047840X.2012.720832"

        # via maybe_apply, as `bonfire_open_science` depends on `bonfire_social`. What it returns depends on whether the media was just created (the publish result) or already existed (the media), so the media is looked up by its url rather than taken from the result
        Bonfire.Common.Utils.maybe_apply(Bonfire.OpenScience, :maybe_fetch_and_save_work, [
          user,
          url
        ])

        {:ok, media} = Bonfire.Common.Utils.maybe_apply(Bonfire.Files.Media, :get_by_url, [url])

        {media, nil}

      #  FIXME? feed ends up empty
      # {nil, nil}

      :local_media ->
        # create_media_content(user, other_user, i, :audio_standalone, :audio_post) # TODO: more content?
        create_media_content(user, other_user, i, :image_standalone, :image_post)

      :trending_discussions ->
        # TODO
        {nil, nil}

      # only meaningful with the caller's feeds (a group's notifications and inbox), which these preset-generic tests don't pass; covered by the group moderation page tests (`group_moderation_inbox_test.exs`). TODO: a real fixture once the preset also serves the instance or personal moderation logs, which won't need a caller's feeds
      :moderation ->
        {nil, nil}

      :events ->
        # TODO
        {nil, nil}

      # the feed that `bonfire_gatherings` declares: an event the user organises. Via maybe_apply, as `bonfire_gatherings` depends on `bonfire_social`
      :my_events ->
        starts = DateTime.add(DateTime.utc_now(), 1, :day)

        {:ok, event} =
          Common.Utils.maybe_apply(Bonfire.Gatherings.Events, :create, [
            [
              current_user: user,
              boundary: "public",
              event_attrs: %{
                post_content: %{name: "my event #{i}", html_body: "event I organise #{i}"},
                time_span: %{has_beginning: starts, has_end: DateTime.add(starts, 1, :hour)}
              }
            ]
          ])

        {event, nil}

      :books ->
        # TODO
        {nil, nil}

      :messages ->
        #   receiver = Fake.Bonfire.Me.Fake.fake_user!()
        #   attrs = %{
        #     to_circles: [receiver.id],
        #     post_content: %{name: "test DM", html_body: "content"}
        #   }
        #    {:ok, message} = Messages.send(user, attrs)
        #   {receiver, message}

        # TODO?
        {nil, nil}

      :discussions ->
        original_post =
          posts_fake.fake_post!(other_user, "public", %{
            post_content: %{name: "original post #{i}", html_body: "original post content #{i}"}
          })

        post =
          posts_fake.fake_post!(other_user, "public", %{
            reply_to_id: original_post.id,
            post_content: %{html_body: "default post content (as reply of #{i})"}
          })

        {post, nil}

      :local ->
        create_test_content(:discussions, user, other_user, i)

      :recent_discussions ->
        original_post =
          posts_fake.fake_post!(other_user, "public", %{
            post_content: %{name: "original post #{i}", html_body: "original post content #{i}"}
          })

        _reply =
          posts_fake.fake_post!(other_user, "public", %{
            reply_to_id: original_post.id,
            post_content: %{html_body: "reply to post #{i}"}
          })

        # feed shows thread roots ordered by latest reply; verify presence of the root
        {original_post, nil}

      preset when preset in [:explore, :all] ->
        {local_post, _} = create_test_content(:local, user, other_user, i)
        {remote_post, _} = create_test_content(:remote, user, other_user, i)

        {local_post, remote_post}

      :articles ->
        attrs = %{
          post_content: %{
            name: "article with title #{i}",
            html_body: String.duplicate("very long content ", 100)
          }
        }

        # Articles are now a distinct type — create a real Article (via maybe_apply to
        # avoid a compile-time dep, since bonfire_articles depends on bonfire_social).
        article =
          Bonfire.Common.Utils.maybe_apply(
            Bonfire.Articles.Fake,
            :fake_article!,
            [other_user, "public", attrs]
          )

        {article, nil}

      # the group feeds that `bonfire_classify` declares: a post in an open, public group the user joined, so it is in both. Via maybe_apply, as `bonfire_classify` depends on `bonfire_social`. Open dimensions because a group made with none reviews joins, which would leave the join a request
      preset when preset in [:my_groups, :known_groups] ->
        group =
          Bonfire.Common.Utils.maybe_apply(
            Bonfire.Classify.Simulate,
            :fake_group!,
            [
              other_user,
              %{
                membership: "open",
                visibility: "global",
                participation: "anyone",
                default_content_visibility: "public"
              }
            ]
          )

        {:ok, _} =
          Bonfire.Common.Utils.maybe_apply(Bonfire.Classify.Categories, :join_group, [
            user,
            group
          ])

        post =
          Bonfire.Common.Utils.maybe_apply(
            Bonfire.Classify.Simulate,
            :fake_post_in_group!,
            [other_user, group, "<p>post in a group #{i}</p>"]
          )

        {post, nil}

      :polls ->
        {:ok, question} =
          Common.Extend.maybe_module(Bonfire.Poll.Fake).fake_question_with_choices(
            %{post_content: %{name: "test poll #{i}", html_body: "vote on this poll"}},
            nil,
            current_user: other_user,
            boundary: "public"
          )

        {question, nil}

      other
      when is_nil(other) or other in [:posts, :user_by_object_type, :user_activities] ->
        post =
          posts_fake.fake_post!(other_user, "public", %{
            post_content: %{html_body: "default post content #{i}"}
          })

        {post, nil}

      other ->
        raise "Missing create_test_content case for #{inspect(other)}"
    end
  end

  # Move a (locally-published) post out of the instance's local feed(s) and into the federated feed for its boundary, to simulate a post that arrived via federation rather than being authored locally. Must be addressed-mode safe: `fake_post!(remote_user, boundary)` files the post into a LOCAL bucket (the boundary is origin-blind, e.g. `"public"` → `local_public` under addressing, or the legacy `local` feed). So delete EVERY local bucket row and re-file into the remote bucket that matches the boundary, mirroring how ingest addresses a genuinely remote post, leaving no local row (else `:local` timelines still show it).
  def move_to_federated_feed(post, boundary \\ "public") do
    local_feed_ids = Bonfire.Social.Feeds.named_feed_ids(:local)

    remote_feed_id =
      case boundary do
        b when b in ["public", "public_remote"] ->
          Bonfire.Social.Feeds.named_feed_id(:remote_public)

        _custom ->
          Bonfire.Social.Feeds.named_feed_id(:remote_custom)
      end

    from(fp in Bonfire.Data.Social.FeedPublish,
      where: fp.id == ^post.id and fp.feed_id in ^local_feed_ids
    )
    |> Common.Repo.delete_all()

    Common.Repo.insert(
      %Bonfire.Data.Social.FeedPublish{id: post.id, feed_id: remote_feed_id},
      on_conflict: :nothing
    )
  end

  defp create_media_content(
         user,
         other_user,
         i,
         standalone_type,
         post_type
       ) do
    # first create a Media as object
    create_test_content(standalone_type, user, other_user, i)

    # also create a media to attach to a post
    create_test_content(post_type, user, other_user, i)

    # {media_standalone, post} # FIXME: standalone media should also appear in feed
  end

  def post_with_media(user, media_or_type \\ :images, label) do
    posts_fake = Common.Extend.maybe_module(Bonfire.Posts.Fake)

    media =
      case media_or_type do
        %{} -> media_or_type
        _type -> upload_media(media_or_type, user, "Post Media #{label}")
      end

    posts_fake.fake_post!(user, "public", %{
      post_content: %{name: "Post with Media #{label}", html_body: "media content post"},
      uploaded_media: [media]
    })
  end

  # counts per process (so per test): each test starts at the first file
  defp next_media_index do
    index = Process.get({__MODULE__, :media_index}, 0)
    Process.put({__MODULE__, :media_index}, index + 1)
    index
  end

  def publish_media(user, media) do
    media_module = Common.Extend.maybe_module(Bonfire.Files.Media)

    {:ok, activity} =
      media_module.publish(
        user,
        media,
        boundary: "public"
      )

    activity
  end

  @doc """
  Uploads a fixture file for `user` and returns the Media.

  Uploads of the same bytes by one user are deduplicated into one Media row. So for `:images`, successive calls in one process (one test) upload different files in turn, taken from `Bonfire.Files.Simulation.image_files/0`. The first call in a test uploads `Bonfire.Files.Simulation.icon_file/0`.

  Limits:
  - The list is short (5 files). Past that, files repeat and a user gets the same Media again. To be sure of distinct rows, pass your own file to `Bonfire.Files.upload/4`, or upload the files yourself.
  - The count is per process. Calls from `setup_all`, spawned tasks or LiveView processes start again at the first file, so they can duplicate the test's own uploads. Upload your own file in those cases.
  - Later calls get files of other sizes and types than the first, so do not rely on a given image's dimensions, type or file name. Upload `Bonfire.Files.Simulation.icon_file/0` yourself for that.
  - A test that wants deduplication should upload the same file itself.

  Other types (`:videos`, `:audio`) always upload the same file.
  """
  def upload_media(type, user, label \\ nil)

  def upload_media(:images, user, label) do
    files = Common.Extend.maybe_module(Bonfire.Files)
    simulation = Common.Extend.maybe_module(Bonfire.Files.Simulation)
    images = simulation.image_files()

    {:ok, media} =
      files.upload(
        Bonfire.Files.ImageUploader,
        user,
        Enum.at(images, rem(next_media_index(), length(images))),
        %{
          metadata: %{label: label || "Image Media"}
        }
      )

    media
  end

  def upload_media(:videos, user, label) do
    files = Common.Extend.maybe_module(Bonfire.Files)
    simulation = Common.Extend.maybe_module(Bonfire.Files.Simulation)

    {:ok, media} =
      files.upload(
        Bonfire.Files.VideoUploader,
        user,
        simulation.video_file(),
        %{
          metadata: %{label: label || "Video Media"}
        }
      )

    media
  end

  def upload_media(:audio, user, label) do
    files = Common.Extend.maybe_module(Bonfire.Files)
    simulation = Common.Extend.maybe_module(Bonfire.Files.Simulation)

    {:ok, media} =
      files.upload(
        Bonfire.Files.DocumentUploader,
        user,
        simulation.audio_file(),
        %{
          metadata: %{label: label || "Audio Media"}
        }
      )

    media
  end
end
