defmodule Bonfire.Social.ThreadsParticipantsTest do
  use Bonfire.Social.DataCase, async: true

  alias Bonfire.Posts
  alias Bonfire.Social.Threads
  alias Bonfire.Boundaries.Verbs
  alias Bonfire.Me.Fake

  test "list_participants returns author of a post" do
    user = Fake.fake_user!("author")

    attrs = %{
      post_content: %{
        html_body: "<p>Hello world post</p>"
      }
    }

    assert {:ok, post} =
             Posts.publish(
               current_user: user,
               post_attrs: attrs,
               boundary: "public"
             )

    participants =
      Threads.list_participants(post)
      |> debug("the part")

    assert length(participants) == 1
    first_participant = List.first(participants)
    assert first_participant.id == user.id
  end

  describe "attach_last_replies/2" do
    setup do
      author = Fake.fake_user!("author")
      %{author: author, viewer: Fake.fake_user!("viewer"), post: publish!(author, "public")}
    end

    defp publish!(user, boundary, attrs \\ %{}) do
      {:ok, post} =
        Posts.publish(
          current_user: user,
          post_attrs: Map.merge(%{post_content: %{html_body: "<p>some text</p>"}}, attrs),
          boundary: boundary
        )

      post
    end

    defp last_reply(post, viewer, object_id \\ nil) do
      edge = %{
        activity: %{object_id: object_id || post.id, replied: %{thread_id: post.id}}
      }

      assert [%{last_reply: last_reply}] = Threads.attach_last_replies([edge], viewer)
      last_reply
    end

    test "gives the latest reply and who wrote it", ctx do
      publish!(Fake.fake_user!("first"), "public", %{reply_to_id: ctx.post.id})
      latest = Fake.fake_user!("latest")
      reply = publish!(latest, "public", %{reply_to_id: ctx.post.id})

      assert %{id: id, subject: subject} = last_reply(ctx.post, ctx.viewer)
      assert id == reply.id
      assert subject.id == latest.id
      assert subject.profile.name
    end

    test "counts the author's own reply", ctx do
      publish!(Fake.fake_user!("replier"), "public", %{reply_to_id: ctx.post.id})
      reply = publish!(ctx.author, "public", %{reply_to_id: ctx.post.id})

      assert %{id: id, subject: subject} = last_reply(ctx.post, ctx.viewer)
      assert id == reply.id
      assert subject.id == ctx.author.id
    end

    test "is nil without replies", ctx do
      assert last_reply(ctx.post, ctx.viewer) == nil
    end

    test "passes over a reply the viewer can't see", ctx do
      visible = publish!(Fake.fake_user!("visible"), "public", %{reply_to_id: ctx.post.id})
      hidden_replier = Fake.fake_user!("hidden")
      hidden = publish!(hidden_replier, "private", %{reply_to_id: ctx.post.id})

      assert last_reply(ctx.post, ctx.viewer).id == visible.id
      assert last_reply(ctx.post, nil).id == visible.id
      assert last_reply(ctx.post, hidden_replier).id == hidden.id
    end

    test "is nil when the latest reply is the card's own post", ctx do
      reply = publish!(Fake.fake_user!("replier"), "public", %{reply_to_id: ctx.post.id})

      assert last_reply(ctx.post, ctx.viewer, reply.id) == nil
    end

    test "counts the whole thread's replies, also for a card whose post is one of them", ctx do
      reply = publish!(Fake.fake_user!("one"), "public", %{reply_to_id: ctx.post.id})
      # beside the card's post, then under it
      publish!(Fake.fake_user!("two"), "public", %{reply_to_id: ctx.post.id})
      publish!(Fake.fake_user!("three"), "public", %{reply_to_id: reply.id})

      for object_id <- [ctx.post.id, reply.id] do
        edge = %{activity: %{object_id: object_id, replied: %{thread_id: ctx.post.id}}}

        assert [%{thread_reply_count: 3}] = Threads.attach_last_replies([edge], ctx.viewer)
      end
    end

    test "gives each thread its own", ctx do
      other_post = publish!(ctx.author, "public")
      reply = publish!(Fake.fake_user!("one"), "public", %{reply_to_id: ctx.post.id})
      other_reply = publish!(Fake.fake_user!("two"), "public", %{reply_to_id: other_post.id})

      edges =
        for post <- [ctx.post, other_post],
            do: %{activity: %{object_id: post.id, replied: %{thread_id: post.id}}}

      assert [reply.id, other_reply.id] ==
               edges
               |> Threads.attach_last_replies(ctx.viewer)
               |> Enum.map(& &1.last_reply.id)
    end
  end

  test "list_participants returns all participants in a thread" do
    first_user = Fake.fake_user!("first")
    second_user = Fake.fake_user!("second")
    third_user = Fake.fake_user!("third")

    # Create the original post
    attrs = %{
      post_content: %{
        html_body: "<p>Original post</p>"
      }
    }

    assert {:ok, post} =
             Posts.publish(
               current_user: first_user,
               post_attrs: attrs,
               boundary: "public"
             )

    # Create a reply from second user
    reply_attrs = %{
      post_content: %{
        html_body: "<p>This is a reply</p>"
      },
      reply_to_id: post.id
    }

    assert {:ok, reply} =
             Posts.publish(
               current_user: second_user,
               post_attrs: reply_attrs,
               boundary: "public"
             )

    # Create a seperate post
    attrs2 = %{
      post_content: %{
        html_body: "<p>Another post</p>"
      }
    }

    assert {:ok, post2} =
             Posts.publish(
               current_user: first_user,
               post_attrs: attrs2,
               boundary: "public"
             )

    # Create a reply from third user, in a seperate thread
    reply2_attrs = %{
      post_content: %{
        html_body: "<p>This is a seperate reply</p>"
      },
      reply_to_id: post2.id
    }

    assert {:ok, reply2} =
             Posts.publish(
               current_user: third_user,
               post_attrs: reply2_attrs,
               boundary: "public"
             )

    participants =
      Threads.list_participants(reply, post.id)
      |> debug("the part")

    participant_ids = Enum.map(participants, & &1.id)
    assert first_user.id in participant_ids
    assert second_user.id in participant_ids
    refute third_user.id in participant_ids

    assert length(participants) == 2
  end

  test "list_participants includes tagged users" do
    author = Fake.fake_user!("author")
    tagged_user = Fake.fake_user!("mentionned")
    non_tagged_user = Fake.fake_user!("non_tagged")

    # Create post with a mention
    attrs = %{
      post_content: %{
        html_body: "<p>Tagging @#{tagged_user.character.username}</p>"
      }
    }

    assert {:ok, post} =
             Posts.publish(
               current_user: author,
               post_attrs: attrs,
               boundary: "public"
             )

    # Create post with a mention, as a seperate thread
    attrs2 = %{
      post_content: %{
        html_body: "<p>Tagging @#{non_tagged_user.character.username}</p>"
      }
    }

    assert {:ok, post2} =
             Posts.publish(
               current_user: author,
               post_attrs: attrs2,
               boundary: "public"
             )

    participants =
      Threads.list_participants(post)
      |> debug("the part")

    # Should include both the author and the tagged user
    assert length(participants) == 2

    participant_ids = Enum.map(participants, & &1.id)
    assert author.id in participant_ids
    assert tagged_user.id in participant_ids
    refute non_tagged_user.id in participant_ids
  end

  test "list_participants handles nested replies" do
    first_user = Fake.fake_user!("first")
    second_user = Fake.fake_user!("second")
    third_user = Fake.fake_user!("third")

    # Create the original post
    attrs = %{
      post_content: %{
        html_body: "<p>Original post</p>"
      }
    }

    assert {:ok, post} =
             Posts.publish(
               current_user: first_user,
               post_attrs: attrs,
               boundary: "public"
             )

    # Create a reply from second user
    reply_attrs = %{
      post_content: %{
        html_body: "<p>First reply</p>"
      },
      reply_to_id: post.id
    }

    assert {:ok, reply} =
             Posts.publish(
               current_user: second_user,
               post_attrs: reply_attrs,
               boundary: "public"
             )

    # Create a nested reply from third user
    nested_reply_attrs = %{
      post_content: %{
        html_body: "<p>Nested reply</p>"
      },
      reply_to_id: reply.id
    }

    assert {:ok, nested_reply} =
             Posts.publish(
               current_user: third_user,
               post_attrs: nested_reply_attrs,
               boundary: "public"
             )

    participants =
      Threads.list_participants(nested_reply, post.id)
      |> debug("the part")

    assert length(participants) == 3

    participant_ids = Enum.map(participants, & &1.id)
    assert first_user.id in participant_ids
    assert second_user.id in participant_ids
    assert third_user.id in participant_ids
  end

  test "list_participants respects the limit option" do
    author = Fake.fake_user!("author")

    # Create several users to tag
    tagged_users = for i <- 1..5, do: Fake.fake_user!("user_#{i}")

    # Create a post mentioning all users
    mentions = Enum.map(tagged_users, fn user -> "@#{user.character.username}" end)
    mentions_text = Enum.join(mentions, " ")

    attrs = %{
      post_content: %{
        html_body: "<p>Tagging #{mentions_text}</p>"
      }
    }

    assert {:ok, post} =
             Posts.publish(
               current_user: author,
               post_attrs: attrs,
               boundary: "public"
             )

    # Get participants with a limit of 3
    participants = Threads.list_participants(post, nil, limit: 3)

    # Should respect the limit (but we can't be sure which 3 participants will be included)
    assert length(participants) == 3
  end

  test "list_participants excludes hashtags and categories" do
    user = Fake.fake_user!()

    # Create a post with hashtags
    attrs = %{
      post_content: %{
        html_body: "<p>Post with #hashtag and @#{user.character.username}</p>"
      }
    }

    assert {:ok, post} =
             Posts.publish(
               current_user: user,
               post_attrs: attrs,
               boundary: "public"
             )

    participants = Threads.list_participants(post)

    # Should only include the user, not the hashtag
    assert length(participants) == 1

    # Verify that all participants are users
    participant_types = Enum.map(participants, & &1.__struct__)

    assert Enum.all?(participant_types, fn type ->
             type != Bonfire.Tag.Hashtag && type != Bonfire.Classify.Category
           end)
  end

  test "list_participants returns an empty list for non-existent thread" do
    # Testing with nil thread ID
    participants = Threads.list_participants(nil)
    assert participants == []

    # Testing with non-existent ID
    participants = Threads.list_participants("non_existent_id")
    assert participants == []
  end

  test "list_participants for an activity" do
    user = Fake.fake_user!("author")

    attrs = %{
      post_content: %{
        html_body: "<p>Test post</p>"
      }
    }

    assert {:ok, post} =
             Posts.publish(
               current_user: user,
               post_attrs: attrs,
               boundary: "public"
             )

    participants = Threads.list_participants(post.activity)

    assert length(participants) == 1
    assert List.first(participants).id == user.id
  end

  test "list_participants does not include quoted posts attached as tags" do
    author = Fake.fake_user!("quoter")
    other = Fake.fake_user!("quoted_author")

    # Original post that will be quoted
    {:ok, original} =
      Posts.publish(
        current_user: other,
        post_attrs: %{post_content: %{html_body: "<p>original</p>"}},
        boundary: "public"
      )

    # Quote post
    {:ok, quote_post} =
      Posts.publish(
        current_user: author,
        post_attrs: %{post_content: %{html_body: "<p>quoting</p>"}},
        boundary: "public"
      )

    # Simulate the quote relationship the same way `Bonfire.Social.Quotes.update_quote_add/4` does
    {:ok, _} = Bonfire.Tag.tag_something(author, quote_post, [original], :skip_boundary_check)

    quote_post = Bonfire.Common.Repo.maybe_preload(quote_post, tags: [:character])

    participants = Threads.list_participants(quote_post)
    participant_ids = Enum.map(participants, & &1.id)

    # The quote author should be a participant
    assert author.id in participant_ids
    # The quoted post must NOT be listed as a participant (the bug)
    refute original.id in participant_ids
    # And no participant entry should be missing user data
    assert Enum.all?(participants, &(not is_nil(e(&1, :character, nil))))
  end

  test "list_participants of a boost activity excludes the booster, keeps the author" do
    author = Fake.fake_user!("author")
    booster = Fake.fake_user!("booster")

    {:ok, post} =
      Posts.publish(
        current_user: author,
        post_attrs: %{post_content: %{html_body: "<p>boost me</p>"}},
        boundary: "public"
      )

    assert {:ok, boost} = Bonfire.Social.Boosts.boost(booster, post)

    # the preview/thread UI passes the boost activity here
    boost_activity =
      e(boost, :activity, nil) || boost

    participants = Threads.list_participants(boost_activity, post.id)
    participant_ids = Enum.map(participants, &id/1)

    assert author.id in participant_ids
    refute booster.id in participant_ids
  end

  test "list_participants of a like activity excludes the liker, keeps the author" do
    author = Fake.fake_user!("author")
    liker = Fake.fake_user!("liker")

    {:ok, post} =
      Posts.publish(
        current_user: author,
        post_attrs: %{post_content: %{html_body: "<p>like me</p>"}},
        boundary: "public"
      )

    assert {:ok, like} = Bonfire.Social.Likes.like(liker, post)

    like_activity =
      e(like, :activity, nil) || like

    participants = Threads.list_participants(like_activity, post.id)
    participant_ids = Enum.map(participants, &id/1)

    assert author.id in participant_ids
    refute liker.id in participant_ids
  end

  test "list_participants_for_threads excludes boost-activity subjects from edges" do
    author = Fake.fake_user!("author")
    booster = Fake.fake_user!("booster")

    {:ok, post} =
      Posts.publish(
        current_user: author,
        post_attrs: %{post_content: %{html_body: "<p>boost me</p>"}},
        boundary: "public"
      )

    thread_id = e(post, :replied, :thread_id, nil) || post.id
    create_verb_id = Verbs.get_id!(:create)
    boost_verb_id = Verbs.get_id!(:boost)

    edges = [
      %{
        activity: %{
          replied: %{thread_id: thread_id},
          subject: author,
          subject_id: author.id,
          verb_id: create_verb_id,
          object_id: post.id,
          object: %{tags: []}
        }
      },
      %{
        activity: %{
          replied: %{thread_id: thread_id},
          subject: booster,
          subject_id: booster.id,
          verb_id: boost_verb_id,
          object_id: post.id,
          object: %{tags: []}
        }
      }
    ]

    result = Threads.list_participants_for_threads(edges, skip_boundary_check: true)
    participant_ids = Map.get(result, thread_id, []) |> Enum.map(&id/1)

    assert author.id in participant_ids
    refute booster.id in participant_ids
  end

  test "list_participants_for_threads excludes non-user tags (e.g. quoted posts) from edges" do
    author = Fake.fake_user!("author")
    mentioned = Fake.fake_user!("mentioned")

    {:ok, post} =
      Posts.publish(
        current_user: author,
        post_attrs: %{post_content: %{html_body: "<p>hi</p>"}},
        boundary: "public"
      )

    {:ok, quoted_post} =
      Posts.publish(
        current_user: author,
        post_attrs: %{post_content: %{html_body: "<p>target</p>"}},
        boundary: "public"
      )

    thread_id = e(post, :replied, :thread_id, nil) || post.id
    create_verb_id = Verbs.get_id!(:create)

    edges = [
      %{
        activity: %{
          replied: %{thread_id: thread_id},
          subject: author,
          subject_id: author.id,
          verb_id: create_verb_id,
          object_id: post.id,
          # Mix a real user tag (a mention) and a non-user tag (the quoted post)
          object: %{tags: [mentioned, quoted_post]}
        }
      }
    ]

    result = Threads.list_participants_for_threads(edges, skip_boundary_check: true)
    participant_ids = Map.get(result, thread_id, []) |> Enum.map(&id/1)

    assert author.id in participant_ids
    assert mentioned.id in participant_ids
    refute quoted_post.id in participant_ids
  end

  test "list_participants_for_threads can omit mentioned users from discussion facepiles" do
    author = Fake.fake_user!("author")
    mentioned = Fake.fake_user!("mentioned")

    {:ok, post} =
      Posts.publish(
        current_user: author,
        post_attrs: %{post_content: %{html_body: "<p>hi</p>"}},
        boundary: "public"
      )

    thread_id = e(post, :replied, :thread_id, nil) || post.id

    edges = [
      %{
        activity: %{
          replied: %{thread_id: thread_id},
          subject: author,
          subject_id: author.id,
          verb_id: Verbs.get_id!(:create),
          object_id: post.id,
          object: %{tags: [mentioned]}
        }
      }
    ]

    result =
      Threads.list_participants_for_threads(edges,
        include_tags: false,
        skip_boundary_check: true
      )

    participant_ids = Map.get(result, thread_id, []) |> Enum.map(&id/1)

    assert author.id in participant_ids
    refute mentioned.id in participant_ids
  end

  test "list_participants_for_threads applies the preview limit independently to each thread" do
    first_author = Fake.fake_user!("first author")
    second_author = Fake.fake_user!("second author")
    first_replier = Fake.fake_user!("first replier")
    another_first_replier = Fake.fake_user!("another first replier")
    second_replier = Fake.fake_user!("second replier")

    {:ok, first_post} =
      Posts.publish(
        current_user: first_author,
        post_attrs: %{post_content: %{html_body: "<p>first thread</p>"}},
        boundary: "public"
      )

    {:ok, second_post} =
      Posts.publish(
        current_user: second_author,
        post_attrs: %{post_content: %{html_body: "<p>second thread</p>"}},
        boundary: "public"
      )

    for {post, replier} <- [
          {first_post, first_replier},
          {first_post, another_first_replier},
          {second_post, second_replier}
        ] do
      assert {:ok, _reply} =
               Posts.publish(
                 current_user: replier,
                 post_attrs: %{
                   post_content: %{html_body: "<p>reply</p>"},
                   reply_to_id: post.id
                 },
                 boundary: "public"
               )
    end

    edges = [
      %{
        activity: %{
          replied: %{thread_id: first_post.id},
          subject: first_author,
          subject_id: first_author.id,
          verb_id: Verbs.get_id!(:create),
          object_id: first_post.id,
          object: %{tags: []}
        }
      },
      %{
        activity: %{
          replied: %{thread_id: second_post.id},
          subject: second_author,
          subject_id: second_author.id,
          verb_id: Verbs.get_id!(:create),
          object_id: second_post.id,
          object: %{tags: []}
        }
      }
    ]

    participants_by_thread =
      Threads.list_participants_for_threads(edges,
        current_user: first_author,
        include_tags: false,
        limit: 1
      )

    first_participant_ids =
      participants_by_thread
      |> Map.fetch!(first_post.id)
      |> Enum.map(&id/1)

    second_participant_ids =
      participants_by_thread
      |> Map.fetch!(second_post.id)
      |> Enum.map(&id/1)

    assert first_author.id in first_participant_ids
    assert length(first_participant_ids) == 2
    assert second_author.id in second_participant_ids
    assert second_replier.id in second_participant_ids
    assert length(second_participant_ids) == 2
  end

  test "list_participants_for_threads fetches reply authors from stored thread activities" do
    author = Fake.fake_user!("author")
    replier = Fake.fake_user!("replier")

    {:ok, post} =
      Posts.publish(
        current_user: author,
        post_attrs: %{post_content: %{html_body: "<p>thread</p>"}},
        boundary: "public"
      )

    assert {:ok, _reply} =
             Posts.publish(
               current_user: replier,
               post_attrs: %{
                 post_content: %{html_body: "<p>reply</p>"},
                 reply_to_id: post.id
               },
               boundary: "public"
             )

    edges = [
      %{
        activity: %{
          replied: %{thread_id: post.id},
          subject: author,
          subject_id: author.id,
          verb_id: Verbs.get_id!(:create),
          object_id: post.id,
          object: %{tags: []}
        }
      }
    ]

    result =
      Threads.list_participants_for_threads(edges,
        current_user: author,
        include_tags: false
      )

    participant_ids = Map.get(result, post.id, []) |> Enum.map(&id/1)

    assert author.id in participant_ids
    assert replier.id in participant_ids
  end
end
