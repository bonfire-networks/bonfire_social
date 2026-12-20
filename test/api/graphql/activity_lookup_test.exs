if Application.compile_env(:bonfire_api_graphql, :modularity) != :disabled do
  defmodule Bonfire.Social.API.GraphQL.ActivityLookupTest do
    use Bonfire.Social.DataCase, async: false

    alias Bonfire.API.GraphQL.Schema

    @moduletag :graphql

    setup do
      author = fake_user!(fake_account!())
      viewer = fake_user!(fake_account!())
      {:ok, author: author, viewer: viewer}
    end

    describe "a valid id" do
      test "activity(filter: {objectId}) returns the activity the viewer may see", %{
        author: author,
        viewer: viewer
      } do
        {:ok, post} = publish(author, "Hello", "public")

        assert %{"data" => %{"activity" => %{"id" => id}}} =
                 run(viewer, ~s|{ activity(filter: {objectId: "#{post.id}"}) { id } }|)

        assert is_binary(id)
      end

      test "activity(filter: {activityId}) returns the activity the viewer may see", %{
        author: author,
        viewer: viewer
      } do
        {:ok, post} = publish(author, "Hello", "public")
        activity_id = post.activity.id

        assert %{"data" => %{"activity" => %{"id" => ^activity_id}}} =
                 run(viewer, ~s|{ activity(filter: {activityId: "#{activity_id}"}) { id } }|)
      end
    end

    describe "a bad id gives a not found error and no crash" do
      test "no filter", %{viewer: viewer} do
        assert_not_found(run(viewer, "{ activity { id } }"))
      end

      test "empty filter", %{viewer: viewer} do
        assert_not_found(run(viewer, "{ activity(filter: {}) { id } }"))
      end

      test "null ids", %{viewer: viewer} do
        assert_not_found(run(viewer, "{ activity(filter: {objectId: null}) { id } }"))
        assert_not_found(run(viewer, "{ activity(filter: {activityId: null}) { id } }"))
      end

      test "object with no filter or null id", %{viewer: viewer} do
        assert_not_found(run(viewer, "{ object { __typename } }"))
        assert_not_found(run(viewer, "{ object(filter: {objectId: null}) { __typename } }"))
      end

      test "an id that is not a ULID", %{viewer: viewer} do
        for bad <- ["not-an-id", "https://example.com/notice/123", "123"] do
          assert_not_found(run(viewer, ~s|{ activity(filter: {objectId: "#{bad}"}) { id } }|))
          assert_not_found(run(viewer, ~s|{ activity(filter: {activityId: "#{bad}"}) { id } }|))

          assert_not_found(
            run(viewer, ~s|{ object(filter: {objectId: "#{bad}"}) { __typename } }|)
          )
        end
      end

      test "a valid id that matches nothing", %{viewer: viewer} do
        id = Needle.UID.generate()
        assert_not_found(run(viewer, ~s|{ activity(filter: {objectId: "#{id}"}) { id } }|))
        assert_not_found(run(viewer, ~s|{ activity(filter: {activityId: "#{id}"}) { id } }|))
      end
    end

    defp publish(user, body, boundary) do
      Bonfire.Posts.publish(
        current_user: user,
        post_attrs: %{post_content: %{html_body: body}},
        boundary: boundary
      )
    end

    defp run(viewer, query) do
      {:ok, result} =
        Absinthe.run(query, Schema, context: Schema.context(%{current_user: viewer}))

      Jason.encode!(result) |> Jason.decode!()
    end

    defp assert_not_found(result) do
      assert [%{"message" => _} | _] = result["errors"]
      assert is_nil(result["data"]) or Enum.all?(Map.values(result["data"]), &is_nil/1)
    end
  end
end
