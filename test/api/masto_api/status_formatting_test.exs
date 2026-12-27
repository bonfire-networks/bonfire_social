# SPDX-License-Identifier: AGPL-3.0-only
defmodule Bonfire.Social.MastoApi.StatusFormattingTest do
  @moduledoc """
  A post keeps the same paragraphs and line breaks for Mastodon-API apps and other fediverse servers as on the web.

  Mastodon (and others) show the text of a paragraph with `white-space: pre-wrap`, so a newline character left after a `<br />` is shown as a second line break.

  See `Bonfire.UI.Social.PostFormattingTest` for the web page.
  """
  use Bonfire.Social.MastoApiCase, async: false

  alias Bonfire.Me.Fake
  alias Bonfire.Posts
  alias Bonfire.Federate.ActivityPub.Outgoing

  @moduletag :masto_api

  # two paragraphs, with a single line break (as the composer writes Shift+Enter) in the first
  @body "I wonder what it would take to\\\nimplement this as an extension?\n\nI feel like this would be really cool for community instances."

  setup do
    Process.put(:federating, true)

    account = Fake.fake_account!()
    user = Fake.fake_user!(account)

    {:ok, post} =
      Posts.publish(
        current_user: user,
        post_attrs: %{post_content: %{html_body: @body}},
        boundary: "public"
      )

    {:ok, account: account, user: user, post: post}
  end

  # the text of each paragraph as a `pre-wrap` client lays it out, with `⏎` for each line break it shows
  defp pre_wrap_paragraphs(html) do
    ~r{<p[^>]*>(.*?)</p>}s
    |> Regex.scan(html, capture: :all_but_first)
    |> Enum.map(fn [inner] ->
      inner |> String.replace(~r{<br\s*/?>}, "⏎") |> String.replace("\n", "⏎")
    end)
  end

  defp assert_same_formatting(html) do
    assert pre_wrap_paragraphs(html) == [
             "I wonder what it would take to⏎implement this as an extension?",
             "I feel like this would be really cool for community instances."
           ],
           "content was: #{inspect(html)}"
  end

  test "the federated object's content keeps the paragraphs and the single line break", %{
    post: post
  } do
    assert {:ok, activity} = Outgoing.push_now!(post)
    content = ActivityPub.Object.normalize(activity.data["object"]).data["content"]

    assert_same_formatting(content)
  end

  test "the Mastodon API status content keeps the paragraphs and the single line break", %{
    conn: conn,
    account: account,
    user: user,
    post: post
  } do
    response =
      masto_api_conn(conn, user: user, account: account)
      |> get("/api/v1/statuses/#{post.id}")
      |> json_response(200)

    assert_same_formatting(response["content"])
  end

  test "an empty line between paragraphs stays one empty line in both", %{
    conn: conn,
    account: account,
    user: user
  } do
    {:ok, post} =
      Posts.publish(
        current_user: user,
        # as the composer writes an empty paragraph
        post_attrs: %{post_content: %{html_body: "First.\n\n<br />\n\nSecond."}},
        boundary: "public"
      )

    assert {:ok, activity} = Outgoing.push_now!(post)
    federated = ActivityPub.Object.normalize(activity.data["object"]).data["content"]

    api =
      masto_api_conn(conn, user: user, account: account)
      |> get("/api/v1/statuses/#{post.id}")
      |> json_response(200)

    for content <- [federated, api["content"]] do
      assert content =~ ~r{<p>First\.</p>\s*<br\s*/?>\s*<p>Second\.</p>}
    end
  end
end
