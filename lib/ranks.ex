defmodule Bonfire.Social.Ranks do
  @moduledoc """
  Hand-set positions of items within a scope (eg. the cards of a board column), stored as `Bonfire.Data.Assort.Ranked` rows. Ranks are sparse integers from `ecto_ranked`: a moved item takes the midpoint between its new neighbours, and the scope is only renumbered when there's no gap left.

  The write is `Bonfire.Social.Pins.rank_pin/3`'s, without the pin-specific broadcast. Rows are keyed by `item_id` and `scope_id`, with `rank_type_id` left nil (the convention pins and polls use), so distinct scopes never share an ordering.
  """
  import Ecto.Query
  import Bonfire.Common.Config, only: [repo: 0]

  alias Bonfire.Common.Types
  alias Bonfire.Data.Assort.Ranked

  @doc """
  Puts `item` at `position` in `scope`: a 0-based slot among the scope's other items, or `:first` / `:last`. Updates the item's rank there if it has one, else inserts one.

  Ranking only the moved item is enough: `ecto_ranked` leaves it out when it looks for the neighbours at that slot.
  """
  def put(item, scope, position) do
    item_id = Types.uid(item)
    scope_id = Types.uid(scope)

    # an explicit `is_nil`: a keyword `get_by(rank_type_id: nil)` would emit `= NULL`, which matches nothing (see `Pins.rank_pin/3`)
    case repo().one(
           from(r in Ranked,
             where: r.item_id == ^item_id and r.scope_id == ^scope_id and is_nil(r.rank_type_id)
           )
         ) do
      nil ->
        Ranked.changeset(%{item_id: item_id, scope_id: scope_id, rank_set: position})
        |> repo().insert()

      existing ->
        Ranked.changeset(existing, %{rank_set: position})
        |> repo().update()
    end
  end

  @doc "The ids of the items ranked in each of `scopes`, in order: `%{scope_id => [item_id]}`. A scope with nothing ranked isn't in the map."
  def ids_by_scope([]), do: %{}

  def ids_by_scope(scopes) when is_list(scopes) do
    scope_ids = Types.uids(scopes)

    from(r in Ranked,
      where: r.scope_id in ^scope_ids and is_nil(r.rank_type_id),
      order_by: [asc: r.rank],
      select: {r.scope_id, r.item_id}
    )
    |> repo().all()
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc "The ids of the items ranked in `scope`, in order."
  def ids(scope), do: Map.get(ids_by_scope([scope]), Types.uid(scope), [])

  @doc "Takes `item`'s rank out of each of `scopes` (an item leaving a column)."
  def remove(_item, []), do: {:ok, 0}

  def remove(item, scopes) when is_list(scopes) do
    item_id = Types.uid(item)
    scope_ids = Types.uids(scopes)

    {count, _} =
      from(r in Ranked,
        where: r.item_id == ^item_id and r.scope_id in ^scope_ids and is_nil(r.rank_type_id)
      )
      |> repo().delete_all()

    {:ok, count}
  end
end
