defmodule Bonfire.Social.FeedMismatchedCursorTest do
  use Bonfire.Social.DataCase, async: true

  import Bonfire.Posts.Fake

  alias Bonfire.Social.FeedLoader

  @moduletag :backend

  setup do
    user = fake_user!("mismatched cursor viewer")

    for n <- 1..3 do
      {:ok, _} =
        Bonfire.Posts.publish(
          current_user: user,
          post_attrs: %{post_content: %{html_body: "mismatched cursor post #{n}"}},
          boundary: "public"
        )
    end

    {:ok, user: user}
  end

  # a cursor encoded for fields other than the ones the feed pages by
  defp foreign_cursor,
    do: Paginator.Cursor.encode(%{unrelated_field: 1, other_field: "x"})

  for deferred? <- [true, false],
      {label, garbage} <- [other_fields: nil, undecodable: "not-a-cursor!"] do
    test "a cursor with #{label} is a bad request (deferred join: #{deferred?})", %{
      user: user
    } do
      error =
        assert_raise Bonfire.Fail, fn ->
          FeedLoader.feed(:explore, %{},
            current_user: user,
            after: unquote(garbage) || foreign_cursor(),
            query_with_deferred_join: unquote(deferred?),
            show_objects_only_once: false,
            preload: false
          )
        end

      assert Plug.Exception.status(error) == 400
    end
  end

  test "a valid cursor still pages", %{user: user} do
    opts = [
      current_user: user,
      limit: 1,
      query_with_deferred_join: true,
      show_objects_only_once: false,
      preload: false
    ]

    %{edges: [_], page_info: %{end_cursor: cursor}} = FeedLoader.feed(:explore, %{}, opts)

    assert %{edges: [_ | _]} = FeedLoader.feed(:explore, %{}, opts ++ [after: cursor])
  end
end
