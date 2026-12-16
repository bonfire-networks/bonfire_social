defmodule Bonfire.Social.ServiceActorQuotesTest do
  @moduledoc "The instance's service actor has no one to answer quote requests, so a quote of what it made is approved at once. A quote of a person's public post still waits for them."
  use Bonfire.Social.DataCase, async: false

  alias Bonfire.Social.Quotes

  setup do
    {:ok,
     bot: Bonfire.Federate.ActivityPub.AdapterUtils.get_or_create_service_character(),
     poster: fake_user!()}
  end

  # a quote is a tag of the quote post that points at what it quotes
  defp tagged?(post, quoted),
    do:
      repo().exists?(
        from(t in Bonfire.Tag.Tagged, where: t.id == ^post.id and t.tag_id == ^quoted.id)
      )

  test "a post quoting what the service actor made quotes it, approved, with no request", %{
    bot: bot,
    poster: poster
  } do
    quoted = publish(bot)
    post = publish(poster, quotes: [quoted])

    assert tagged?(post, quoted)
    assert {:error, _} = Quotes.requested(post, quoted)
  end

  test "any other object of the service actor is approved too, whoever quotes it", %{
    bot: bot,
    poster: poster
  } do
    quoted = publish(bot, boundary: "local")
    assert {:auto_approve, _} = Quotes.check_quote_permission(poster, quoted)

    other = publish(bot)
    assert {:auto_approve, _} = Quotes.check_quote_permission(fake_user!(), other)
  end

  test "control: a quote of a person's public post stays a request", %{poster: poster} do
    quoted = publish(fake_user!())
    post = publish(poster, quotes: [quoted])

    assert {:request_needed, _} = Quotes.check_quote_permission(poster, quoted)
    refute tagged?(post, quoted)
    assert {:ok, _} = Quotes.requested(post, quoted)
  end

  defp publish(user, opts \\ []) do
    opts =
      Keyword.merge(
        [
          current_user: user,
          boundary: "public",
          post_attrs: %{post_content: %{html_body: Faker.Lorem.sentence()}}
        ],
        opts
      )

    {:ok, post} = Bonfire.Posts.publish(opts)
    post
  end
end
