defmodule Bonfire.Social.Acts.Objects.Delete do
  @moduledoc """
  Delete something + specified associations with a changeset
  """

  # alias Bonfire.Ecto.Acts.Work
  # alias Bonfire.Epics.Act
  alias Bonfire.Epics.Epic

  alias Bonfire.Social
  # alias Ecto.Changeset
  use Arrows
  use Bonfire.Common.E
  import Bonfire.Epics
  # import Untangle

  # see module documentation
  @doc false
  def run(epic, act) do
    # current_account = epic.assigns[:options][:current_account]
    # current_user = Bonfire.Common.Utils.current_user(epic.assigns[:options])
    ap_on = Keyword.get(act.options, :ap_on, :ap_object)

    cond do
      epic.errors != [] ->
        maybe_debug(epic, act, length(epic.errors), "Skipping due to epic errors")
        epic

      # not (is_struct(current_user) or is_binary(current_user) or is_struct(current_account) or
      #          is_binary(current_account)) ->
      #   maybe_debug(
      #     epic,
      #     act,
      #     [current_account: current_account, current_user: current_user],
      #     "Skipping due to missing current account or user"
      #   )

      #   epic

      true ->
        as = Keyword.get(act.options, :as, :object)
        maybe_debug(epic, act, as, "Assigning changeset using object from")

        object =
          Keyword.get(epic.assigns[:options], as, %{})
          #  preloads needed to be able to federate deletions, and for is_local?
          # superset: deletable objects range from actors (character/peered) to content
          # (created.creator) — `prune: true` fits the list to the actual schema
          |> Social.repo().maybe_preload([:character, :peered, created: [creator: :peered]],
            prune: true
          )

        maybe_debug(epic, act, object, "Delete object")

        id = Map.get(object, :id)

        # only fall back to an Actor lookup when the deleted thing itself acts as an actor (i.e. has a character), for a plain object (e.g. a Post) whose AP object was pruned, resolving it as an actor would mis-treat the object and hit `is_local?` on a non-actor
        ap_object =
          ActivityPub.Object.get_cached!(pointer: id) ||
            if(Map.get(object, :character),
              do: ActivityPub.Actor.get_cached!(pointer: id)
            )

        # worked out here, before anything is deleted: a post's access rules go with it, and who may be told is decided by them
        group_followers =
          Bonfire.Common.Utils.maybe_apply(
            Bonfire.Federate.ActivityPub.AdapterUtils,
            :maybe_object_group_followers_ap_ids,
            [object],
            fallback_return: []
          )

        epic
        |> Epic.assign(as, object)
        |> Epic.assign(ap_on, ap_object)
        |> Epic.assign(
          :ap_bcc,
          # the group's followers as well as the author's: a server that follows the group and not the author knows the post only through the group's announce, and would keep it
          Bonfire.Common.Utils.maybe_apply(
            Bonfire.Federate.ActivityPub.AdapterUtils,
            :ids_or_object_ids,
            [ActivityPub.Actor.get_external_followers(ap_object, :deletion)],
            fallback_return: []
          )
          |> Kernel.++(group_followers)
          |> Kernel.++(
            Bonfire.Common.Utils.maybe_apply(
              Bonfire.Federate.ActivityPub.AdapterUtils,
              :ids_or_object_ids,
              [remote_followed(ap_object, id)],
              fallback_return: []
            )
          )
          |> Kernel.++(allowed_followers(object, ap_object))
          |> Kernel.++(quote_participants(object))
          |> Enum.uniq()
        )

        # |> IO.inspect(label: "deletion epic setup")
        # |> Work.add(:object)
    end
  end

  # A person's `Delete` also goes to the remote actors they follow, who would otherwise keep them among their followers. Read before deleting, as the follows go with the person.
  defp remote_followed(%{data: %{"type" => "Person"}}, id) do
    with {:ok, %{local: true} = actor} <- ActivityPub.Actor.get_cached(pointer: id),
         {:ok, followed} <- ActivityPub.Actor.get_followings(actor, :deletion) do
      Enum.reject(followed, & &1.local)
    else
      _ -> []
    end
  end

  defp remote_followed(_ap_object, _id), do: []

  # A post that was not public reached only who it was addressed to and the author's followers allowed to see it, so its `Delete` is not sent to all the author's followers, only to those. Read before deleting, as the post's access rules go with it. A public post's `Delete` goes to all the author's followers anyway, and an actor is not a post.
  defp allowed_followers(object, %{data: %{} = ap_data}) do
    creator = e(object, :created, :creator, nil)

    if creator && !Map.get(object, :character) && !ActivityPub.Utils.public?(ap_data) do
      case Bonfire.Common.Utils.maybe_apply(
             Bonfire.Federate.ActivityPub.AdapterUtils,
             :external_recipients_for_object,
             [creator, object],
             fallback_return: {:error, :not_found}
           ) do
        {:ok, actors} -> Enum.map(actors, & &1.ap_id)
        _ -> []
      end
    else
      []
    end
  end

  defp allowed_followers(_object, _ap_object), do: []

  # Who a post quotes and who quotes it, or asked to: their server has the post because of that. Read before deleting, as the requests go with the post.
  defp quote_participants(object) do
    if Map.get(object, :character),
      do: [],
      else:
        Bonfire.Common.Utils.maybe_apply(
          Bonfire.Social.Quotes,
          :quote_participants_ap_ids,
          [object],
          fallback_return: []
        )
  end
end
