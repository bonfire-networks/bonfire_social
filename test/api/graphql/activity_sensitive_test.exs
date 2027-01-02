if Application.compile_env(:bonfire_api_graphql, :modularity) != :disabled do
  defmodule Bonfire.Social.API.GraphQL.ActivitySensitiveTest do
    use Bonfire.Social.DataCase, async: false

    alias Bonfire.API.GraphQL.Schema
    alias Bonfire.Posts
    alias Bonfire.Social.Boosts
    alias Bonfire.Social.RestrictedContent

    @moduletag :graphql

    @fields "edges { node { object_id sensitive object_post_content { name summary html_body } } }"
    @feed "query($first: Int) { feed_activities(first: $first, filter: {feed_name: \"local\"}) { #{@fields} } }"
    @preloaded "query { feed_activities_preloaded(first: 20, filter: {feed_name: \"local\"}) { #{@fields} } }"

    setup do
      {:ok, author: fake_user!(), reader: fake_user!()}
    end

    for {name, query} <- [
          {"feed_activities", @feed},
          {"feed_activities_preloaded", @preloaded}
        ] do
      test "#{name}: only the mark says it is sensitive, not the summary", %{
        author: author,
        reader: reader
      } do
        warning = post!(author, %{summary: "a warning"}, true)
        unnamed_warning = post!(author, %{}, true)
        summary = post!(author, %{summary: "only a summary"}, false)
        plain = post!(author, %{}, false)
        article = article!(author, %{name: "A title", summary: "its summary"}, false)

        sensitive_article =
          article!(author, %{name: "Another title", summary: "its warning"}, true)

        nodes = nodes(unquote(query), reader)

        assert %{"sensitive" => true, "object_post_content" => %{"summary" => "a warning"}} =
                 nodes[warning.id]

        assert %{"sensitive" => true, "object_post_content" => %{"summary" => nil}} =
                 nodes[unnamed_warning.id]

        assert %{"sensitive" => false, "object_post_content" => %{"summary" => "only a summary"}} =
                 nodes[summary.id]

        assert %{"sensitive" => false} = nodes[plain.id]

        assert %{"sensitive" => false, "object_post_content" => %{"name" => "A title"}} =
                 nodes[article.id]

        assert %{"sensitive" => true, "object_post_content" => %{"name" => "Another title"}} =
                 nodes[sensitive_article.id]
      end
    end

    test "a boost is as sensitive as what it boosts", %{author: author, reader: reader} do
      post = post!(author, %{summary: "a warning"}, true)
      {:ok, boost} = Boosts.boost(reader, post)

      assert %{"sensitive" => true} =
               one("activityId", boost.id, reader)
    end

    test "someone who can't see a post isn't told about it, nor is someone who may only discover it",
         %{author: author, reader: reader} do
      {:ok, post} =
        Posts.publish(
          current_user: author,
          boundary: "mentions",
          post_attrs: %{
            sensitive: true,
            post_content: %{summary: "private", html_body: "private"}
          }
        )

      refute Map.has_key?(nodes(@feed, reader), post.id)
      refute one("objectId", post.id, reader)

      # as `redact_unreadable/2` leaves the activities of a feed
      activity = %{restricted: true, sensitive: %{is_sensitive: true}}
      assert RestrictedContent.restricted?(activity)
      assert {:ok, nil} = resolve_sensitive(activity)
    end

    test "a longer feed takes no more queries for it", %{author: author, reader: reader} do
      for n <- 1..6, do: post!(author, %{summary: "warning #{n}"}, rem(n, 2) == 0)

      assert queries(2, reader) == queries(6, reader)
    end

    defp queries(first, user) do
      {nodes, count} =
        Bonfire.Common.Testing.count_queries(fn -> nodes(@feed, user, %{"first" => first}) end)

      assert map_size(nodes) == first
      count
    end

    defp resolve_sensitive(activity) do
      {_, resolver} =
        Absinthe.Schema.lookup_type(Schema, :activity).fields.sensitive.middleware
        |> Enum.find(&match?({{Absinthe.Resolution, :call}, _}, &1))

      resolver.(activity, %{}, %{})
    end

    defp one(key, id, user) do
      {:ok, result} =
        Absinthe.run("{ activity(filter: {#{key}: \"#{id}\"}) { sensitive } }", Schema,
          context: Schema.context(%{current_user: user})
        )

      get_in(result, [:data, "activity"])
    end

    defp nodes(query, user, variables \\ %{"first" => 20}) do
      {:ok, %{data: data} = result} =
        Absinthe.run(query, Schema,
          variables: variables,
          context: Schema.context(%{current_user: user})
        )

      refute result[:errors]
      [%{"edges" => edges}] = Map.values(data)
      Map.new(edges, &{&1["node"]["object_id"], &1["node"]})
    end

    defp post!(author, content, sensitive?),
      do: publish!(&Posts.publish/1, author, content, sensitive?)

    defp article!(author, content, sensitive?),
      do: publish!(&Bonfire.Articles.publish/1, author, content, sensitive?)

    defp publish!(publish, author, content, sensitive?) do
      {:ok, object} =
        publish.(
          current_user: author,
          boundary: "public",
          post_attrs: %{
            sensitive: sensitive?,
            post_content: Map.put(content, :html_body, "<p>#{Faker.Lorem.sentence()}</p>")
          }
        )

      object
    end
  end
end
