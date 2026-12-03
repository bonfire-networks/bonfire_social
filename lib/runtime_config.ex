defmodule Bonfire.Social.RuntimeConfig do
  @behaviour Bonfire.Common.ConfigModule
  use Bonfire.Common.Localise

  alias Bonfire.Social.FeedFilters

  @yes ~w(1 true yes on)

  def config_module, do: true

  def config do
    import Config

    # Write-time local/remote feed addressing (read by `Feeds.global_feed_ids/1`). Normally each instance enables this ITSELF, once, via the `Bonfire.Social.Feeds.Addressing.Rollout` startup task below: while the flag is off it backfills the legacy feeds into buckets and then persists `feed_addressing: true` to instance Settings, so the code default stays off and no env var is needed for the rollout. `FEED_ADDRESSING=1` is a manual override that starts write-addressing WITHOUT the auto-backfill: the gate then reads on, so the rollout treats it as already-done and skips, use it only once the buckets are backfilled by hand (as on a canary). Note `=0` does NOT opt out: the rollout still runs and flips it back on. Only applied when present, so it doesn't clobber per-env config (e.g. test.exs).
    if System.get_env("FEED_ADDRESSING") do
      config :bonfire_social, Bonfire.Social.Feeds,
        feed_addressing: System.get_env("FEED_ADDRESSING") in @yes
    end

    # Register the one-shot feed-addressing rollout (backfill legacy feeds → buckets, then enable write-addressing), run once per boot by `Bonfire.Common.StartupTasks` and gated on the flag above. Target `:bonfire_common` (the StartupTasks module's app) so it deep-merges with tasks declared by other extensions rather than clobbering them.
    config :bonfire_common, Bonfire.Common.StartupTasks,
      run: [feeds_addressing: Bonfire.Social.Feeds.Addressing.Rollout]

    # Read-side switch for the origin filter (:local/:remote): 
    # `:addressed` = `fp.feed_id IN [buckets]`,
    # `:or_filter` = the legacy query-time OR.
    case System.get_env("FEED_ORIGIN_STRATEGY") do
      "or_filter" ->
        config(:bonfire_social, Bonfire.Social.Feeds, feed_origin_strategy: :or_filter)

      _addressed ->
        config(:bonfire_social, Bonfire.Social.Feeds, feed_origin_strategy: :addressed)
    end

    # The kinds of notification this instance distinguishes, in display order, read by `Bonfire.Social.Notifications`. ONE declaration per category, shared by the notification centre's chips and its "Notify me about" switches, so a switch can never hide something different from what its chip shows. The key is the verb the category covers, `activity_types` overrides that where a category isn't one verb, `name_pluralized`/`icon` override what the verb registry declares, `chip_name` is a shorter label for the chip where `name_pluralized` would not fit one, and `chip`/`row` say where it appears (`false` nowhere, `:unimplemented` only while the instance shows unbuilt UI). Labels and icons are UI-facing but live here because the Mastodon API, the unseen badge and the digest read the same taxonomy, as feed presets already do below
    # `experiences` is the other half: which of `Bonfire.Social.Activities.experienced_as/2`'s answers this category covers, defaulting to its own key. That is what a preference, an icon and a phrase turn on, while `activity_types` is what a query can select, and the two cannot be derived from each other: the same stored `:create` row is a mention to one person and nothing in particular to another. Declaring both keeps a category wrong in one place rather than in four, and an experience no category claims falls to `other`
    # `group` places a row under one of the preferences page's headings (`Notifications.row_groups/0` names them, in display order): who is talking to you, who is reacting to what you posted, and the rest. Rows keep config order within their group
    # Each category is read two ways that cannot share code, so keep them in step: queries select by its `filters:` (else its `activity_types`) through `Notifications.query_filters_for/2`, and push, email, wording and the Mastodon type go by its `experiences:` through `Activities.experienced_as/2`. `Bonfire.Social.NotificationCategoriesEquivalenceTest` fails when the two disagree about a kind of notification
    config :bonfire_social, Bonfire.Social.Notifications,
      row_groups: [
        talking_to_you: %{name: l("Talking to you")},
        reacting: %{name: l("Reacting to your posts")},
        everything_else: %{name: l("Everything else")}
      ],
      categories: [
        # not "All": categories switched off in preferences are excluded from this view, and there is nothing to switch off for it
        latest: %{name_pluralized: l("Latest"), activity_types: [], experiences: [], row: false},
        mention: %{
          group: :talking_to_you,
          name_pluralized: l("Mentions"),
          description: l("Posts that mention or address you"),
          # what the preference switch selects by, which can only ask for a verb: every non-reply post reaching your notifications. TODO: exact once there is a filter for leaving out what names you, which is the exclusion side of the chip's `tags` below
          activity_types: [:create],
          # what the chip shows: posts and replies carrying a tag that points at the viewer, since a mention is that tag and not a verb. A reply that names you is in Replies as well, which is right, as it is both
          filters: %{activity_types: [:create, :reply]},
          parameterized: %{tags: [:me]},
          phrases: %{mention: l("mentioned you")},
          # what a Mastodon client calls this, which is a coarser vocabulary: it has one type for anything somebody posted at you
          masto: :mention,
          path_aliases: ["mentions"]
        },
        # replies that do not name you. One that does is a mention (`experienced_as/2` asks that first), which is how Mastodon notifies anyone and so how every reply from there arrives; what is left here is the kind Mastodon would not notify at all. Answering a post and answering something that is not a post are one thing to be told about and two things to render
        extra_replies: %{
          group: :talking_to_you,
          name_pluralized: l("Replies (without mention)"),
          chip_name: l("Replies"),
          description:
            l(
              "Replies to your posts and comments that don't mention you, however far down. Replies between people on other servers only arrive if they reach this one"
            ),
          experiences: [:reply, :respond, :annotate],
          # the key names no verb, so what it selects and its icon are declared rather than inherited
          activity_types: [:reply],
          icon: "ph:chat-circle-duotone",
          icon_class: "text-info",
          # a pair of wordings by what the reader is to the activity: `for_object` when it was done to them (here, it answered a post of yours), `for_subject` when they did it, and `other` otherwise (here, it reached you through a bell on its thread). A wording with no key of its own for the reader is `other`
          phrases: %{
            reply: %{for_object: l("replied to you"), other: l("replied to a discussion")},
            respond: %{for_object: l("responded to you"), other: l("responded to something")},
            annotate: %{for_object: l("annotated your post"), other: l("annotated")}
          },
          # Mastodon has no reply type, and would not notify a reply that doesn't name you at all. It's a post you're told about, so a client gets it as one, whether it answers your post or reached you through a bell. A reply that names you is a mention, above
          masto: :status,
          # what the chip shows: replies below a post of the viewer's that do not name them. A reply that reached them through a bell on someone else's thread is not a reply to them, and is left to Other until bells have a category of their own
          filters: %{activity_types: [:reply]},
          parameterized: %{exclude_tags: [:me], reply_to_creators: [:me]},
          # the first is the chip's own URL, kept from when this category was called `reply`
          path_aliases: ["replies", "extra_replies"]
        },
        # every kind of ask, as one switch and one chip. A query cannot tell the kinds apart, since all are one `:request` verb and only the edge says what was asked for, so a category per kind would select every ask. TODO: split into `follow_request` and `quote` below once a filter can read what the edge asked for
        request: %{
          group: :talking_to_you,
          name_pluralized: l("Requests"),
          description:
            l(
              "People asking to follow you, to join a group you moderate, or to quote a post of yours"
            ),
          # an ask of a kind nobody is told about separately stays `:request`, and belongs here too
          # `:quote_accepted` is never what `experienced_as/2` answers: it is only the wording of the header on an ask to quote that the reader already approved, which stays a `:quote_request` row everywhere else
          experiences: [:request, :follow_request, :join_request, :quote_request, :quote_accepted],
          # a pair where the wording turns on who was asked: `for_object` when that is the reader (`for_subject` is when they asked, `other` anyone else). A bare `:request` has none, and is named after its edge instead ("Request to boost")
          phrases: %{
            follow_request: %{
              for_object: l("requested to follow you"),
              other: l("requested to follow")
            },
            # always asked of a group, which the row's preview names
            join_request: l("requested to join"),
            quote_request: l("wants to quote your post"),
            quote_accepted: l("quoted your post")
          },
          # per experience, since Mastodon has a type for each of these kinds of ask and none for the rest (so none for asking to join)
          masto: %{follow_request: :follow_request, quote_request: :quote},
          # what the chip shows: every ask, whatever its status
          filters: %{
            activity_types: [:request]
            # request_status: [:pending]
            # ^ we want to include accepted requests in the chip, so that the user can see them and take action on them (e.g. retroactively reject a quote request).
          },
          path_aliases: ["requests", "follow_requests", "quote_requests"]
        },
        # parked with `quote` below until a query can tell a follow ask from a quote ask; the catch-all `request` above covers both meanwhile
        # # was `request`, from when one chip covered both kinds of ask and was named for the verb they share. Its key now names its one experience, and the verb is declared since the key no longer names one
        # follow_request: %{
        #   name_pluralized: l("Follow requests"),
        #   description: l("People asking to follow you"),
        #   activity_types: [:request],
        #   # a pair where the wording turns on who was asked: `for_object` when that is the reader
        #   phrases: %{
        #     follow_request: %{
        #       for_object: l("requested to follow you"),
        #       other: l("requested to follow")
        #     }
        #   },
        #   masto: :follow_request,
        #   # what the chip shows: asks still waiting for an answer. One set aside stays in the list, since ignoring keeps the row, so without the status this chip would keep offering buttons for a question already answered. TODO: only asks to follow, which needs a filter on what the edge asked for, since both kinds of ask are one `:request` verb
        #   filters: %{activity_types: [:request], request_status: [:pending]},
        #   # the first is the chip's own URL, kept from when this category was called `request`
        #   path_aliases: ["requests", "follow_requests"]
        # },
        # merged into `quote` below, which covers asking to quote as well as having quoted
        # quote_request: %{
        #   name_pluralized: l("Quote requests"),
        #   description: l("People asking to quote your posts"),
        #   activity_types: [:request],
        #   phrases: %{quote_request: l("wants to quote your post")},
        #   masto: :quote,
        #   chip: :unimplemented,
        #   path_aliases: ["quote_requests"]
        # },
        boost: %{
          group: :reacting,
          name_pluralized: l("Boosts"),
          phrases: %{boost: l("boosted your activity")},
          filters: %{activity_types: [:boost]},
          # Parked until needed: the chip as boosts of the viewer's own posts. Nothing needs it yet: a boost only notifies the boosted post's creator, and a group's automatic boost of a member's post, brought by a bell on the group, is not under Boosts without it (`bells_test.exs`, "… not under Boosts tab")
          # parameterized: %{creators: [:me]},
          masto: :reblog,
          icon_class: "stroke-1 fill-info",
          aggregate: true,
          path_aliases: ["boosts"]
        },
        # named for the general thing rather than the one kind of it: an emoji reaction is a like carrying an emoji, and somebody who stopped wanting likes did not mean "except the ones with a picture on". The query still selects the `like` verb, which is what both are stored as, and the key names no verb so the icon is declared here rather than inherited
        react: %{
          group: :reacting,
          name_pluralized: l("Reactions"),
          activity_types: [:like],
          experiences: [:like, :react],
          icon: "ph:fire-duotone",
          # one switch, two sentences: an emoji says something a plain like does not
          phrases: %{
            like: l("liked your activity"),
            react: l("reacted to your activity")
          },
          # a Mastodon client knows only favourites, so an emoji reaction arrives as one
          masto: :favourite,
          icon_class: "text-warning",
          # a hundred of these are one thing that happened to you, so a row says "A, B and 1 other" rather than repeating
          aggregate: true,
          # the first is the chip's own URL; the rest keep the links that existed when this category was called `like` working
          path_aliases: ["reactions", "likes", "like"]
        },
        follow: %{
          group: :reacting,
          name_pluralized: l("New followers"),
          chip_name: l("Follows"),
          # overrides the verb's own icon, which the other categories inherit (the `follow` verb declares none)
          icon: "ph:user-plus",
          icon_class: "text-info",
          # `for_subject` is the reader's own request, granted
          phrases: %{
            follow: %{
              for_object: l("followed you"),
              for_subject: l("You are now following"),
              other: l("followed")
            }
          },
          masto: :follow,
          path_aliases: ["follows", "followers"]
        },
        # parked with `follow_request` above until a query can tell a follow ask from a quote ask; the catch-all `request` covers both meanwhile
        # # everything about quoting your posts, whatever its status: asks still waiting, asks set aside, and accepted ones, which are what "X quoted your post" is (an accepted quote ask stays as a row, unlike an accepted follow ask, whose activity `Requests.accept_and_delete/3` removes)
        # quote: %{
        #   name_pluralized: l("Quotes"),
        #   description: l("People quoting your posts, or asking to"),
        #   activity_types: [:request],
        #   experiences: [:quote_request],
        #   phrases: %{quote_request: l("wants to quote your post")},
        #   masto: :quote,
        #   # TODO: only asks to quote, which needs a filter on what the edge asked for, since both kinds of ask are one `:request` verb
        #   filters: %{activity_types: [:request]},
        #   # the second keeps the URL of the separate Quote requests category this replaced
        #   path_aliases: ["quotes", "quote_requests"]
        # },
        # TODO: an accepted quote ("X quoted your post") needs a chip once a filter can read `accepted_at`; the switch already works, as it excludes the verb
        quote: %{
          group: :reacting,
          name_pluralized: l("Quotes"),
          chip: :unimplemented,
          # `:quote` is the ask to quote once approved, read by the one who made it. Its row is a header naming who approved it (the author of the quoted post), then the quoted post
          # experiences: [:quote, :quote_approved],
          # phrases: %{quote_approved: l("Your quote of the post is approved")},
          experiences: [:quote],
          phrases: %{quote: l("approved your quote")},
          path_aliases: ["quotes"]
        },
        # direct messages, so they have switches of their own rather than falling to Other's, where quieting votes and pins would also silence them. A row but no chip, and no "Show in Latest" switch (`centre: false`), since messages arrive in the inbox and never in the notifications feed
        message: %{
          group: :talking_to_you,
          name_pluralized: l("Messages"),
          description: l("Direct messages sent to you"),
          chip: false,
          centre: false,
          # Mastodon has no message type: a direct message reaches a client as a mention
          masto: :mention
        },
        # nowhere in the UI yet, and here to say what a vote row reads as and that votes collapse into one the way likes and boosts do. Give it a chip and a row when poll notifications are worth switching separately
        vote: %{
          name_pluralized: l("Poll votes"),
          phrases: %{vote: l("voted on your poll")},
          aggregate: true,
          chip: false,
          row: false
        },
        # likewise: no UI of its own, and here so that pinning reads as pinning
        pin: %{name_pluralized: l("Pins"), phrases: %{pin: l("pinned")}, chip: false, row: false},
        # Claims no experience of its own: `Notifications.category_for/1` answers nil for anything undeclared and the caller reads this switch, so an experience nothing names (a write, a vote, an ask for something unusual) lands here without being listed
        # `catch_all`: its chip shows what no other chip does, which `Notifications` computes from the chips, so a new chip narrows it by itself. Its switch hides the same, and its chip still shows it while the switch is off
        other: %{
          group: :everything_else,
          name_pluralized: l("Other activity"),
          chip_name: l("Other"),
          # its name can't say what it holds, since that is whatever no other row does, so the preferences row shows this beside it. Only what its switches govern
          description:
            l(
              "Includes new posts from people, groups, and discussions you asked to be notified about, and anything else the other categories don't cover"
            ),
          # a reply with nothing the reader wrote above it, which reached them because they follow that discussion (`experienced_as/3` knows it where the fan-out says so): the same line the Replies chip's `reply_to_creators` draws
          # and a join, which is "You are now a member of" to the one who joined (their request, granted) and "joined" to anyone else
          # and an answer to an event, which is a join too (its verb) that its edge tells apart (`edge_experiences`)
          experiences: [
            :thread_reply,
            :join,
            :rsvp_going,
            :rsvp_interested,
            :rsvp_not_going,
            :rsvp_invited
          ],
          phrases: %{
            thread_reply: l("replied in a discussion you follow"),
            join: %{for_subject: l("You are now a member of"), other: l("joined")},
            rsvp_going: l("is going to"),
            rsvp_interested: l("is interested in"),
            rsvp_not_going: l("can't go to"),
            rsvp_invited: l("invited you to")
          },
          catch_all: true,
          # what a Mastodon client's list selects this by: a new post from someone the reader asked to hear from is Mastodon's `status`. Without it the Mastodon list never queries this category, so a bell post never reaches a client
          masto: :status,
          chip: true,
          # row: :unimplemented,
          path_aliases: ["other"]
        },
        # what the reader's "Who you hear from" switches keep out of every other view: a view of audiences, not a kind of notification (`audience_view`), so the Mastodon list's exclusions, Other and the preference rows leave it out. Selects nothing when nothing is hidden
        hidden: %{
          name_pluralized: l("Hidden"),
          icon: "ph:eye-slash-duotone",
          description: l("Notifications from people you chose not to hear from"),
          audience_view: true,
          filters: %{},
          parameterized: %{notification_categories: [:my_hidden_audiences]},
          experiences: [],
          row: false,
          path_aliases: ["hidden"]
        },
        # shows the existing mod queue, whose preset supplies the label, icon, filters, opts and the `instance_permission_required: :mediate` gate that hides this chip from everyone else. Not a row: it is a shared queue, not a kind of notification you get
        flag: %{
          preset: :flagged_content,
          chip_name: l("Flags"),
          masto: :admin_report,
          icon_class: "text-error",
          row: false,
          path_aliases: ["flags"]
        }
      ],
      # Who a person can hide notifications and messages from, in display order. Each is a set of feed filters on who is behind a row, with its reader-relative parts under `parameterized:` (`:my_followed` is their followed circle); hiding one drops the rows it matches, through the same engine as a hidden category, so hiding two keeps what's in neither. Each covers direct messages too (`Notifications.audience_condition/2`)
      audiences: [
        not_followed_making_contact: %{
          name:
            l("Mentions or messages from people you don't follow, unless they're replying to you"),
          # a stranger answering something you wrote still reaches you: for messages, their reply in a conversation you started
          filters: %{},
          parameterized: %{
            tags: [:me],
            exclude_subject_circles: [:my_followed],
            exclude_reply_to_creators: [:me]
          }
        },
        not_followed: %{
          name: l("Anything from anyone you don't follow"),
          filters: %{},
          parameterized: %{exclude_subject_circles: [:my_followed]}
        },
        not_following: %{
          name: l("Anything from anyone who doesn't follow you"),
          filters: %{},
          parameterized: %{exclude_subject_circles: [:my_followers]}
        },
        # a private mention is a message, which goes to the inbox rather than here, so one row covers mentions
        # an account known here for at most this many days: registered, or first seen from another server
        new_accounts: %{
          # not "new users": a remote account first seen here last week may be years old on its own server
          name: l("Anything from people new to this instance"),
          description:
            l(
              "Less than 30 days since they signed up here or were first seen if they're from another instance"
            ),
          filters: %{subject_known_since_days: 30}
        }

        # replaced by "People you don't follow, unless they're replying to you", which also means something for messages, where every message is a mention
        # a mention that isn't a reply below something you wrote (a new thread naming you, or someone else's thread), whoever it's from
        # mentions_not_replying: %{
        #   name: l("Mentions, unless they're replying to you"),
        #   filters: %{},
        #   parameterized: %{tags: [:me], exclude_reply_to_creators: [:me]}
        # }
      ],
      # What a Mastodon client calls the experiences no category claims, read by `Notifications.masto_type_for/1` after the categories' `masto:`, so the list, push and streaming name them alike
      masto_unclaimed: %{
        # something created that reached you without naming you (one naming you is already a `:mention`) and with no written content: a `status`, like a post that doesn't name you, since Mastodon's `mention` means you were named
        create: :status,
        # a post that reached you without naming you, which is what a bell on a person or group brings: Mastodon's `status`, what it sends for an account you turned notifications on for
        write: :status,
        # an admin broadcast is a post, and `status` means "a new post you asked to hear about"
        broadcast: :status,
        edit: :update
      }

    # `l/1` here marks these for extraction, but `config/0` runs once at boot under the default
    # locale, so the stored value is effectively the untranslated msgid. The actual per-request
    # translation happens at the point of display, via `Bonfire.Social.Feeds.localise_tree/3` — which
    # covers `name`/`description` plus the `assigns` display keys (`page_title`/`feed_title`/`feedback_*`).
    # what a media feed's rows (one per `Media`) show: each file as a post shows it, one per row, as `/media` does (only the composer's media picker lays them out in a grid). A preset without it shows its rows as link cards
    media_feed_assigns = [custom_preview: Bonfire.UI.Social.Activity.MediaTileLive]

    config :bonfire_social, Bonfire.Social.Feeds,
      query_with_deferred_join: true,
      # boundary class → the guest/local/federated instance feeds an activity fans out to (read by `Feeds.global_feed_ids/1`). Promoted from a module attribute so instances can override:
      global_feeds: %{
        "public" => [:guest, :local],
        "public_remote" => [:guest, :activity_pub],
        "local" => [:local]
      },
      # TODO: should we declare every preset's `filters:` as a plain map rather than `%FeedFilters{}`, with a test that each key is in `FeedFilters.supported_filters()` and each preset validates. A struct literal cannot name a field another extension declares, and `FeedFilters.validate/1` passes a struct through uncast, so its values (and the caller's filters merged into it) are never checked
      feed_presets: [
        my: %{
          name: l("Following"),
          built_in: true,
          description: l("Posts and conversations from people you follow."),
          filters: %FeedFilters{
            feed_name: :my,
            exclude_activity_types: [:follow]
          },
          current_user_required: true,
          exclude_from_nav: false,
          icon: "ph:rss-duotone",
          # New structured UI-specific settings
          assigns: [
            page: "following",
            feed_title: l("Following"),
            enable_marker: true
          ]
        },
        explore: %{
          name: l("Explore"),
          built_in: true,
          description: l("All activities"),
          filters: %FeedFilters{
            feed_name: :explore,
            exclude_activity_types: [:like, :vote, :follow, :request]
          },
          exclude_from_nav: false,
          icon: "ph:compass-duotone",
          assigns: [
            page: "explore",
            page_title: l("Explore activities"),
            feedback_title: l("There are no activities to explore"),
            feedback_message:
              l(
                "It seems like the paint is still fresh and there are no activities to explore..."
              ),
            enable_marker: true
          ]
        },
        all: %{
          name: l("All"),
          built_in: true,
          description: l("Every activity I can see"),
          filters: %FeedFilters{
            feed_name: :all,
            exclude_activity_types: [:vote]
          },
          # kept as an explicit escape hatch (e.g. for admins/debugging); :explore is the bucketed default
          exclude_from_nav: true,
          icon: "ph:list-duotone",
          assigns: [
            page: "all",
            page_title: l("All activities"),
            feedback_title: l("There are no activities"),
            feedback_message:
              l("It seems like the paint is still fresh and there are no activities..."),
            enable_marker: true
          ]
        },
        local: %{
          name: l("Local"),
          built_in: true,
          description: l("Posts and conversations from people on this server."),
          filters: %FeedFilters{
            feed_name: :local,
            origin: :local,
            exclude_activity_types: [:like, :vote, :follow, :request]
          },
          exclude_from_nav: false,
          icon: "ph:campfire-duotone",
          assigns: [
            page: "local",
            page_title: l("Explore local activities"),
            feedback_title: l("Your local feed is empty"),
            feedback_message: l("It seems like the paint is still fresh on this instance..."),
            enable_marker: true
          ]
        },
        remote: %{
          name: l("Remote"),
          built_in: true,
          description: l("Remote activities from other federated instances"),
          filters: %FeedFilters{
            feed_name: :remote,
            origin: :remote,
            exclude_activity_types: [:like, :vote, :follow, :request]
          },
          icon: "ph:planet-duotone",
          assigns: [
            page: "remote",
            page_title: l("Activities from the fediverse"),
            feedback_title: l("Your fediverse feed is empty"),
            feedback_message:
              l(
                "It seems you and other local users do not follow anyone on a different federated instance"
              ),
            enable_marker: true
          ]
        },
        # #1586 origin×boundary bucket presets — each resolves (at query time, via
        # `Feeds.named_feed_ids/1`) to `fp.feed_id IN [its buckets]`, so it reads back exactly its slice.
        public: %{
          name: l("Public"),
          built_in: true,
          description:
            l("Show only public activities (from this instance and the wider fediverse)"),
          filters: %FeedFilters{
            feed_name: :public,
            exclude_activity_types: [:like, :vote, :follow, :request]
          },
          exclude_from_nav: true,
          icon: "ph:globe-duotone",
          assigns: [
            page: "public",
            page_title: l("Public activities"),
            feedback_title: l("There are no public activities"),
            feedback_message: l("It seems there are no public activities yet..."),
            enable_marker: true
          ]
        },
        local_instance_only: %{
          name: l("Local-only"),
          built_in: true,
          description:
            l("Activities shared only with users of this instance (not federated out)"),
          filters: %FeedFilters{
            feed_name: :local_instance_only,
            exclude_activity_types: [:like, :vote, :follow, :request]
          },
          current_user_required: true,
          exclude_from_nav: true,
          icon: "ph:house-duotone",
          assigns: [
            page: "local_instance_only",
            page_title: l("Local-only activities"),
            feedback_title: l("Your local-only feed is empty"),
            feedback_message: l("It seems there are no local-only activities yet..."),
            enable_marker: true
          ]
        },
        custom_boundaries: %{
          name: l("Non-public"),
          built_in: true,
          description: l("Activities shared with custom boundaries (e.g. specific circles)"),
          filters: %FeedFilters{
            feed_name: :custom_boundaries,
            exclude_activity_types: [:like, :vote, :follow, :request]
          },
          current_user_required: true,
          exclude_from_nav: true,
          icon: "ph:users-three-duotone",
          assigns: [
            page: "custom_boundaries",
            page_title: l("Custom-boundary activities"),
            feedback_title: l("Your feed is empty"),
            feedback_message: l("It seems there are no activities yet..."),
            enable_marker: true
          ]
        },
        notifications: %{
          name: l("Notifications"),
          built_in: true,
          description: l("Notifications for me"),
          filters: %FeedFilters{
            feed_name: :notifications,
            show_objects_only_once: false,
            exclude_activity_types: false
          },
          current_user_required: true,
          opts: [include_flags: :mediate, include_requests: true],
          icon: "ph:bell-duotone",
          assigns: [
            # notifications should always start at the top, never resume a reading position
            enable_marker: false,
            hide_filters: true,
            page: "notifications",
            showing_within: :notifications,
            back: true,
            page_header_icon: "carbon:notification",
            page_title: l("Notifications"),
            feedback_title: l("You have no notifications"),
            feedback_message:
              l(
                "Did you know you can customise which activities you want to be notified for in your settings ?"
              )
            # page_header_aside: [
            #   {Bonfire.UI.Social.HeaderAsideNotificationsSeenLive,
            #    [
            #      feed_id: :notifications,
            #      feed_name: "notifications"
            #    ]}
            # ]
          ]
        },
        # Everything somebody was notified about, wherever it was delivered: the notifications feed plus the inbox, since a direct message arrives in the latter and is still a notification. `hidden`, so it never appears in a feed picker: it exists for the Mastodon API, which models a DM as a mention and so has to read both, and reading only the notifications feed made a fetch by id answer "not found" for a message the list had just shown.
        notifications_class: %{
          name: l("Notifications and messages"),
          built_in: true,
          hidden: true,
          filters: %FeedFilters{
            feed_name: :notifications_class,
            show_objects_only_once: false,
            exclude_activity_types: false
          },
          current_user_required: true,
          opts: [include_flags: :mediate, include_requests: true]
        },
        likes: %{
          name: l("Liked"),
          built_in: true,
          description: l("Things I've liked"),
          filters: %FeedFilters{activity_types: [:like]},
          parameterized: %{subjects: [:me]},
          current_user_required: true,
          # exclude_from_nav: false,
          icon: "ph:fire-duotone",
          assigns: [
            # hide_filters: true,
            # replaced: the feed controls show, so a reader can narrow their likes and save the result, less the controls that would empty the feed or make it another one: the activity type, Replies and Boosts (activity types too), and the people controls, which act on who liked, always the reader
            hidden_filter_controls: [
              :activity_types,
              :replies,
              :boosts,
              :hide_own,
              :from_people,
              :not_people
            ],
            showing_within: :feed_by_subject,
            page: "likes",
            page_title: l("Likes"),
            no_header: false,
            feedback_title: l("Have you not liked anything yet?")
          ]
        },
        bookmarks: %{
          name: l("Bookmarked"),
          built_in: true,
          description: l("Content I've bookmarked"),
          filters: %FeedFilters{activity_types: :bookmark},
          current_user_required: true,
          parameterized: %{subjects: [:me]},
          exclude_from_nav: false,
          base_query_fun: &Bonfire.Social.Bookmarks.base_query/0,
          icon: "ph:bookmark-duotone",
          assigns: [
            hide_filters: true,
            showing_within: :feed_by_subject,
            page: "bookmarks",
            page_title: l("Bookmarks"),
            no_header: false,
            feedback_title: l("Have you not bookmarked anything yet?")
          ]
        },
        # saved: %{ # TODO: seems we can't query by multiple activity types here?
        #   name: l("Saved"),
        #   built_in: true,
        #   description: l("Activities I've found interesting and bookmarked, liked, or boosted"),
        #   filters: %FeedFilters{activity_types: [ :bookmark, :like, :boost ]},
        #   current_user_required: true,
        #   parameterized: %{subjects: [:me]},
        #   exclude_from_nav: false,
        #   base_query_fun: &Bonfire.Social.Bookmarks.base_query/0,
        #   icon: "ph:bookmark-duotone",
        #   assigns: [
        #     # hide_filters: true,
        #     showing_within: :feed_by_subject,
        #     page: "saved",
        #     page_title: l("Saved"),
        #     no_header: false,
        #     feedback_title: l("Have you not saved anything yet?")
        #   ]
        # },
        my_requests: %{
          name: l("Requests"),
          built_in: true,
          description: l("Pending requests for me"),
          filters: %FeedFilters{feed_name: :notifications, activity_types: [:request]},
          current_user_required: true,
          icon: "ph:user-plus-duotone"
        },
        my_boosts: %{
          name: l("Boosted"),
          built_in: true,
          description: l("Activities I've shared"),
          filters: %FeedFilters{activity_types: [:boost]},
          parameterized: %{subjects: [:me]},
          current_user_required: true,
          # exclude_from_nav: false,
          icon: "ph:rocket-launch-duotone",
          assigns: [
            # hide_filters: true,
            # replaced: the feed controls show, as on Likes, less the ones that would empty the feed or make it another one, and the people controls, which act on who boosted, always the reader
            hidden_filter_controls: [
              :activity_types,
              :replies,
              :boosts,
              :hide_own,
              :from_people,
              :not_people
            ],
            showing_within: :feed_by_subject,
            page: "boosts",
            page_title: l("Boosted"),
            no_header: false,
            feedback_title: l("Have you not boosted anything yet?")
          ]
        },

        # User-specific feeds
        user_activities: %{
          name: l("User activities"),
          built_in: true,
          description: l("A specific user's activities"),
          icon: "ph:user-duotone",
          # $username is replaced at runtime
          # NOTE: :vote is excluded so poll votes stay notify-only (not shown on a user's profile)
          # NOTE: time_limit: 0 because a profile is an archive, not a timeline — the default
          # 7-day window made infrequent posters look empty and dead-ended on "Show older activities"
          filters: %FeedFilters{exclude_activity_types: [:like, :vote, :follow], time_limit: 0},
          parameterized: %{subjects: [:by]},
          # profile feeds should always start at the top, never resume a reading position
          assigns: [enable_marker: false]
        },
        user_followers: %{
          name: l("Followers"),
          built_in: true,
          description: l("Followers of a specific user"),
          icon: "ph:users-duotone",
          filters: %FeedFilters{activity_types: [:follow], time_limit: 0},
          parameterized: %{objects: [:by]}
        },
        user_following: %{
          name: l("Following"),
          built_in: true,
          description: l("Users followed by a specific user"),
          icon: "ph:user-plus-duotone",
          filters: %FeedFilters{activity_types: [:follow], time_limit: 0},
          parameterized: %{subjects: [:by]}
        },
        user_by_object_type: %{
          name: l("User posts"),
          built_in: true,
          description: l("Posts by a specific user"),
          icon: "ph:note-duotone",
          # `creators` also matches a reply they wrote (a `:reply`, whose object is theirs), so replies are left out explicitly
          filters: %FeedFilters{
            creators: [:by],
            exclude_activity_types: [:reply],
            object_types: [:post],
            time_limit: 0
          },
          parameterized: %{creators: :by}
        },
        # user_research: %{
        #   built_in: true, description: "Publications by a specific user",
        #   filters: %{media_types: [:research]},
        #   parameterized: %{creators: :by},
        #   assigns: media_feed_assigns
        # },

        # Content type feeds
        posts: %{
          built_in: true,
          name: l("Posts"),
          description: l("Posts (not including replies)"),
          #  TODO: exclude articles?
          filters: %FeedFilters{object_types: [:post], exclude_activity_types: [:reply]},
          icon: "ph:note-duotone",
          assigns: [
            enable_marker: true
          ]
        },
        articles: %{
          name: l("Articles"),
          built_in: true,
          description: l("All known articles"),
          filters: %FeedFilters{
            # ActivityPub Event type
            object_types: ["article"],
            exclude_activity_types: [:like, :boost, :flag]
          },
          icon: "ph:article-ny-times-duotone",
          assigns: [
            page: "articles",
            page_title: l("Articles"),
            feedback_title: l("No articles found"),
            feedback_message:
              l(
                "There are no known articles to show. Articles from other federated platforms like WriteFreely or Ghost will appear here."
              ),
            enable_marker: true
          ]
        },
        # TODO?
        # discussions: %{
        #   built_in: true,
        #   name: l("Discussions"),
        #   description: l("Posts and replies"),
        #   filters: %FeedFilters{object_types: [:post]},
        #   icon: "mingcute:comment-fill"
        # },
        research: %{
          name: l("Research"),
          built_in: true,
          description: l("All known research publications"),
          # TODO: move this preset to `bonfire_files`' config, beside the `media_types` field it filters by
          # a map rather than `%FeedFilters{}`, since `media_types` is declared by `bonfire_files` and a struct literal would need it at compile time
          filters: %{
            media_types: [:research]
          },
          icon: "ph:microscope-duotone",
          assigns: [enable_marker: true] ++ media_feed_assigns
        },
        # the media feeds list files and embeds together: a link's kind is decided when it is saved (`Bonfire.Files.link_type/2`), so each filter only matches a stored type
        # TODO: move these presets to `bonfire_files`' config, beside the `media_types` field they filter by; maps for the same reason as `research` above
        images: %{
          name: l("Images"),
          built_in: true,
          description: l("All known images"),
          filters: %{
            media_types: ["image"]
          },
          icon: "ph:image-duotone",
          assigns: media_feed_assigns
        },
        videos: %{
          name: l("Videos"),
          built_in: true,
          description: l("All known videos"),
          filters: %{
            media_types: ["video"]
          },
          icon: "ph:video-duotone",
          assigns: media_feed_assigns
        },
        audio: %{
          name: l("Audio"),
          built_in: true,
          description: l("All known audio"),
          filters: %{
            media_types: ["audio"]
          },
          icon: "ph:waveform-duotone",
          assigns: media_feed_assigns
        },
        documents: %{
          name: l("Documents"),
          built_in: true,
          description: l("All known documents"),
          filters: %{
            media_types: ["document"]
          },
          icon: "ph:file-text-duotone",
          assigns: media_feed_assigns
        },

        # Hashtag feeds
        # TODO: move this preset and `mentions` below to `bonfire_tag`'s config, beside the `tags` field they filter by
        hashtag: %{
          name: l("Hashtag"),
          built_in: true,
          description: l("Activities with a specific hashtag"),
          icon: "ph:hash-duotone",
          filters: %FeedFilters{},
          parameterized: %{tags: [:tags]}
        },
        mentions: %{
          name: l("Mentions"),
          built_in: true,
          description: l("Activities with a specific @ mention"),
          icon: "ph:at-duotone",
          filters: %FeedFilters{},
          parameterized: %{tags: [:tags]}
        },
        curated: %{
          name: l("Curated"),
          built_in: true,
          description: l("Curated activities"),
          icon: "ph:push-pin-duotone",
          filters: %FeedFilters{feed_name: :curated},
          assigns: [
            showing_within: :feed_by_subject,
            page: "curated",
            page_title: l("(Curated activities)"),
            no_header: :current_user_id,
            feedback_title: l("Nothing curated yet?")
          ]
        },
        # TODO: kind feeds (books, events, and a recipes one for `Preparation`) could also match posts linking to a page of that kind (a link preview typed `book`, `event` or `recipe`), which needs a filter that ORs `object_types` with those link kinds, since filters combine with AND
        books: %{
          name: l("Books"),
          built_in: true,
          description: l("All known books"),
          filters: %FeedFilters{
            # ActivityPub Event type
            object_types: ["Edition", "Book"],
            exclude_activity_types: [:like, :boost, :flag]
          },
          icon: "ph:book-duotone",
          assigns: [
            page: "books",
            page_title: l("Books"),
            feedback_title: l("No books found"),
            feedback_message:
              l(
                "There are no known books to show. Books from other federated platforms like BookWyrm will appear here."
              ),
            enable_marker: true
          ]
        },
        events: %{
          name: l("Events"),
          built_in: true,
          description: l("Events and gatherings"),
          filters: %FeedFilters{
            # ActivityPub Event type
            object_types: ["Event"],
            exclude_activity_types: [:like, :boost, :flag]
          },
          icon: "ph:calendar-blank-duotone",
          assigns: [
            page: "events",
            page_title: l("Events"),
            feedback_title: l("No events found"),
            feedback_message:
              l(
                "There are no upcoming events to show. Events from other federated platforms like Mobilizon will appear here."
              ),
            enable_marker: true
          ]
        },
        polls: %{
          name: l("Polls"),
          built_in: true,
          description: l("Polls and group decisions"),
          filters: %FeedFilters{
            # Bonfire.Poll.Question pointable; federated AP `Question` objects
            # land here too via Bonfire.Poll.Questions.federation_module/0.
            object_types: [Bonfire.Poll.Question],
            exclude_activity_types: [:like, :vote, :boost, :flag, :reply]
          },
          icon: "ph:list-checks-duotone",
          assigns: [
            page: "polls",
            page_title: l("Polls"),
            feedback_title: l("No polls yet"),
            feedback_message: l("There are no polls to show. Create one to start a vote!"),
            enable_marker: true
          ]
        },
        my_flags: %{
          name: l("Flagged"),
          built_in: true,
          description: l("Content I've flagged"),
          filters: %FeedFilters{
            activity_types: [:flag],
            show_objects_only_once: false
          },
          parameterized: %{subjects: [:me]},
          current_user_required: true,
          opts: [include_flags: true],
          icon: "ph:flag-duotone",
          assigns: [
            selected_tab: :flags,
            scope: :instance,
            hide_filters: true,
            page: "flags",
            feedback_title: l("You have not flagged any activities...")
          ]
        },
        # a moderation inbox and log (a group's moderation page): the caller names the feed (eg. the group's notifications), this names what it is, so its records get their reasons (`preload_rules`)
        moderation: %{
          name: l("Moderation"),
          built_in: true,
          # `hidden` until it also serves the instance or personal moderation log: without a caller's feeds it has no feed of its own and lists every activity, so it's loaded by name (the group moderation page passes its feeds) and never offered in the feed pickers
          hidden: true,
          description: l("Reports, requests and moderation actions"),
          filters: %FeedFilters{
            feed_name: :moderation,
            show_objects_only_once: false
          },
          current_user_required: true,
          assigns: [
            selected_tab: "moderation",
            hide_filters: true
          ]
        },
        flagged_content: %{
          name: l("Flagged (all)"),
          built_in: true,
          description: l("Content flagged by anyone (for mods only)"),
          filters: %FeedFilters{
            activity_types: [:flag],
            show_objects_only_once: false
          },
          current_user_required: true,
          instance_permission_required: :mediate,
          opts: [include_flags: :mediate],
          icon: "ph:flag-duotone",
          assigns: [
            selected_tab: "flagged_content",
            scope: :instance,
            hide_filters: true,
            page: "flags",
            feedback_title: l("You have no flagged activities to review...")
          ]
        },

        # messages: %{
        #   name: l("Messages"),
        #   built_in: true, description: ("Messages for me"),
        #   filters: %FeedFilters{feed_name: :messages},
        #   current_user_required: true
        # },

        # Combined filters examples
        trending_discussions: %{
          name: l("Top discussions"),
          built_in: true,
          description: l("Popular discussions from the last few days"),
          filters: %FeedFilters{
            time_limit: 3,
            sort_by: :reply_count,
            sort_order: :desc,
            exclude_activity_types: [:boost, :like, :vote, :follow, :reply]
          },
          icon: "ph:chats-circle-duotone",
          assigns: [
            hide_filters: true
          ]
        },
        # a group's discussions tab uses this preset. Its name (not its filters) makes `Bonfire.UI.Social.FeedLive` show the "Discussions" / "Latest updates" tabs with their sort menu (`DiscussionsViewOptionsLive`), since that hides its feed filters; keying on `dedup_by_thread` instead would hide the tabs once "Latest updates" turns it off
        recent_discussions: %{
          name: l("Recent discussions"),
          built_in: true,
          description: l("Threads sorted by most recent activity"),
          filters: %FeedFilters{
            sort_order: :desc,
            # NOTE: should not include :boost to work in groups (maybe can later dynamic exlude it from the exclusions when constructing a group query)
            exclude_activity_types: [:like, :vote, :follow],
            # one entry per thread (the "Discussions" tab; false is "Latest updates"): ordered by latest activity while `sort_by` is unset, else each thread by its own entry (`Bonfire.Social.FeedLoader`), and while true the page's `custom_actions` (eg. a group's discussion footer) replace each entry's normal actions (`feed_live.sface`)
            dedup_by_thread: true
          },
          icon: "ph:chats-circle-duotone",
          assigns: [
            hide_filters: true
          ]
        },
        # the popularity score can't be indexed, so ranking scores every post in the window: this preset is served from a cached list of its ranked entries (`cache: true`, see `Bonfire.Social.FeedLoader`), and its filters are fixed (`hide_filters`) so there's one list to cache
        trending: %{
          name: l("Trending"),
          built_in: true,
          description: l("Most boosted activities from the last week"),
          filters: %FeedFilters{
            feed_name: :trending,
            # a like or boost is an activity scored as its post: kept in, they fill the ranking with copies of a few popular posts
            exclude_activity_types: [:boost, :like, :vote, :follow, :reply],
            sort_by: :popularity_score,
            sort_order: :desc,
            time_limit: 7
          },
          cache: true,
          exclude_from_nav: false,
          icon: "ph:trend-up-duotone",
          assigns: [
            page: "trending",
            page_title: l("Trending"),
            feedback_title: l("No trending posts yet"),
            feedback_message: l("Posts need to be boosted to appear in trending"),
            hide_filters: true,
            # the cached list is shared by everyone signed in, so each card checks the viewer (eg. drops an author they silenced), as the cached widgets do; not guests, whose list holds only what guests may see
            check_object_boundary: {:signed_in, [:see, :read]},
            # the window is part of the cached ranking, and the list may end at its page cap: no "Show older"
            time_limit_fixed: true
          ]
        },
        # `Bonfire.Social.Media.trending_links/1` (the trending links widget and the Mastodon trends API) loads this preset by name, so it must exist. Kept out of the nav until its media query is fast enough for live requests
        trending_links: %{
          name: l("Trending links"),
          built_in: true,
          description: l("Most boosted posts with links"),
          filters: %FeedFilters{
            feed_name: :trending_links,
            exclude_activity_types: [:reply, :boost],
            media_types: [:link],
            sort_by: :popularity_score,
            sort_order: :desc,
            time_limit: 7,
            show_objects_only_once: false
          },
          # served from a cached list for the viewer's circle, as `trending` is: the widget, the Mastodon trends API and this page read it
          cache: true,
          exclude_from_nav: true,
          icon: "ph:newspaper-duotone",
          assigns:
            [
              page: "trending_links",
              page_title: l("Trending links"),
              feedback_title: l("No trending links yet"),
              feedback_message: l("Share interesting links to see them here"),
              # the cached list is shared by everyone signed in, so what a viewer may not see (eg. an author they silenced) is checked when it is shown
              check_object_boundary: {:signed_in, [:see, :read]}
              # hide_filters: true
            ] ++ media_feed_assigns
        },
        local_media: %{
          name: l("Local Media"),
          built_in: true,
          description: l("All media shared on the local instance"),
          # TODO: move this preset to `bonfire_files`' config, beside the `media_types` field it filters by
          # a map for the same reason as `research` above
          filters: %{
            origin: :local,
            media_types: ["*"]
          },
          icon: "ph:file-duotone",
          assigns: media_feed_assigns
        }
      ]

    feed_default_include = [
      :with_subject,
      :with_creator,
      :with_object_more,
      :with_media,
      :with_replied,
      :with_reply_to,
      :with_thread_post,
      :with_object_peered,
      # tree.parent, so activities published in a group/topic show "published in"
      :with_parent,
      #  TODO: only if quote posts are enabled?
      :quote_tags
    ]

    config :bonfire_social, Bonfire.Social.FeedLoader,
      preload_defaults: [
        feed: [
          include: feed_default_include
        ]
      ]

    config :bonfire_social, Bonfire.Social.FeedLoader,
      preload_rules: %{
        "All Activities (default preloads, should be excluded in other rules as needed)" => %{
          match: %{},
          include: feed_default_include
        },

        # Thread-deduped feeds: skip thread joins since entries are one-per-thread (but keep :with_reply_to — a thread whose root isn't in the feed is represented by a reply, which needs its parent for context)
        "Thread-deduped feed" => %{
          match: %{dedup_by_thread: true},
          include: [],
          exclude: [:with_thread_name, :with_thread_post]
        },

        # Specific Feeds
        "My Feed (Activities of people I follow)" => %{
          match: %{feed_name: :my},
          include: []
        },
        "Explore Feed (All activities)" => %{
          match: %{feed_name: :explore},
          include: []
        },
        "Local Feed (From the local instance)" => %{
          match: %{origin: :local},
          include: [],
          # `:with_object_peered` stays loaded (one join for the page): a local person's boost of a remote post is here too, and what the post shows and links to (its Copy link, where it came from) is read from it
          # exclude: [:with_object_peered]
          exclude: []
        },
        "Remote Feed (From the Fediverse)" => %{
          match: %{origin: :remote},
          include: [:with_object_peered],
          exclude: []
        },
        "Notifications Feed (Only for me)" => %{
          match: %{feed_name: :notifications},
          include: [
            :with_seen,
            :with_replied,
            :with_reply_to,
            :emoji,
            :sensitivity,
            :activity_name
          ]
        },
        # what each ask was for (to follow, to join, to quote) is only on its edge, loaded where asks can show: Latest, which has every category and so no filter of its own, and the Requests chip. Every other chip leaves asks out
        "Notifications with asks (Latest)" => %{
          match: %{feed_name: :notifications, activity_types: nil, notification_categories: nil},
          include: [:with_request_edge]
        },
        "Notifications with asks (Requests)" => %{
          match: %{feed_name: :notifications, activity_types: [:request]},
          include: [:with_request_edge]
        },
        # "Messages Feed (Only for me)" => %{
        #   match: %{feed_name: :messages},
        #   include: [:with_seen, :tags],
        #   exclude: [:with_object, :with_object_more]
        # },

        # Custom Feeds
        "A Specific User's Activities" => %{
          match: %{subjects: "*"},
          # NOTE: include parent to show "published in" for posts in group
          include: [:with_creator, :with_parent],
          exclude: [:with_subject]
        },
        # a moderation record's reason is its activity's own name, and an ask's edge says what it was for, so a join request gets its Approve and Decline here as in notifications
        "Moderation feeds" => %{
          match: %{feed_name: :moderation},
          include: [:activity_name, :with_request_edge]
        },
        "Requests for Me" => %{
          match: %{activity_types: [:request]},
          include: [],
          exclude: [:with_object, :with_object_more, :with_media, :with_reply_to]
        },
        "Followed by a Specific User" => %{
          match: %{activity_types: :follow, subjects: "*"},
          include: [:with_object, :with_object_peered],
          exclude: [:with_subject, :with_creator, :with_object_more, :with_media, :with_reply_to]
        },
        "Followers of a Specific User" => %{
          match: %{activity_types: :follow, objects: "*"},
          include: [:with_subject],
          exclude: [
            :with_object,
            :with_creator,
            :with_object_more,
            :with_object_peered,
            :with_media,
            :with_reply_to
          ]
        },
        # TODO: move this rule to `bonfire_tag`'s config, beside the `tags` field it matches on
        "Activities with a Specific Hashtag or @ mention" => %{
          match: %{tags: "*"},
          include: [],
          exclude: []
        },
        "Created by a Specific User" => %{
          match: %{creators: "*"},
          include: [:with_parent],
          exclude: [:with_creator, :with_subject]
        },
        "Flags" => %{
          match: %{activity_types: [:flag]},
          include: [:sensitivity, :activity_name],
          exclude: []
        },
        "Events Feed" => %{
          match: %{feed_name: :events},
          include: [:with_object_more, :tags, :maybe_sensitive_for_me],
          exclude: [:with_parent, :notifications_object_creator]
        },
        # Different Types of Feeds
        "By object type" => %{
          match: %{object_types: "*"},
          include: [:with_object_more],
          exclude: []
        },
        "Posts" => %{
          match: %{object_types: :post},
          include: [:with_creator, :with_post_content, :with_media, :with_object_peered],
          exclude: [:with_object, :with_object_more]
        },
        # "Links" => %{
        #   match: %{media_types: [:link]},
        #   include: [
        #     :per_media,
        #     # :with_media,
        #     :with_creator,
        #     :with_post_content
        #     # :with_object_peered (since not loading the object)
        #   ],
        #   exclude: [
        #     :with_media,
        #     # :with_subject,
        #     :with_object,
        #     :with_object_more,
        #     :with_reply_to
        #   ]
        # },
        # TODO: move this rule to `bonfire_files`' config, beside the `media_types` field it matches on
        # Only trending_links uses per_media aggregation (returns Media structs)
        # Other media feeds (images, videos, audio) use standard activity format
        "Media" => %{
          match: %{media_types: "*"},
          # "Trending Links" => %{
          # match: %{feed_name: :trending_links},
          include: [
            :per_media,
            :with_creator,
            :with_post_content
          ],
          exclude: [
            :with_media,
            :with_object,
            :with_object_more,
            :with_reply_to
          ]
        }
      }

    config :bonfire_social, Bonfire.Social.FeedLoader,
      preload_by_context: [
        query: [
          :with_subject,
          #  so we're able to load conditionally (eg not when same as subject)
          :with_creator,
          # we join in first query to filter out deleted objects and/or filter by type
          :with_object,
          :with_replied,
          :per_media
          # :with_object_peered
        ]
      ]

    config :bonfire_social, Bonfire.Social.FeedLoader,
      preload_presets: [
        # Default groupings,
        # thread_postload: [
        #   :with_replied,
        #   :with_object_more
        # ],
        feed: [
          :with_subject,
          :feed_by_subject,
          :with_replied
        ],
        feed_postload: [
          :with_reply_to,
          :with_media,
          :with_parent,
          :maybe_with_labelled
        ],
        feed_metadata: [
          :with_subject,
          :with_creator
        ],
        feed_by_subject: [
          :with_creator,
          :feed_by_creator
        ],
        feed_by_creator: [
          :with_object_more,
          :with_media
        ],
        # notifications: [
        #   :feed_by_subject,
        #   :with_reply_to,
        #   :with_seen
        # ],
        object_with_creator: [
          :with_post_content,
          :with_creator
        ],
        posts_with_reply_to: [
          :with_subject,
          :with_post_content,
          :with_replied
        ],
        # posts_with_thread: [
        #   :with_subject,
        #   :with_post_content,
        #   :with_replied,
        #   :with_thread_name
        # ],
        posts: [
          :with_subject,
          :with_post_content
        ],
        extras: [:with_verb, :tags, :with_seen],
        default: [
          :with_subject,
          :with_post_content,
          :with_replied,
          :quote_tags
        ]
      ]

    # AS2 types kept whole as an `APActivity` (read by `APActivities.federation_module/0`), so a card can render fields no Bonfire schema models. A type listed here also wins over a module handling one of the same document's other types: a cuisine.social recipe arrives as `["Note", "Preparation"]` and would otherwise become a plain Post with the ingredients, steps and serving discarded. Set `AP_HANDLE_OBJECT_TYPES` to a comma-separated list to override, or to an empty string to claim nothing.
    config :bonfire_social, Bonfire.Social.APActivities,
      handle_object_types:
        System.get_env("AP_HANDLE_OBJECT_TYPES", "Preparation")
        |> String.split(",", trim: true)
        |> Enum.map(&String.trim/1)

    config :bonfire_social, Bonfire.Social.Media,
      default_time_limit:
        System.get_env("TRENDING_LINKS_TIME_LIMIT_DAYS", "30") |> String.to_integer(),
      default_cache_ttl:
        to_timeout(
          hour: System.get_env("TRENDING_LINKS_CACHE_TTL_HOURS", "1") |> String.to_integer()
        )
  end
end
