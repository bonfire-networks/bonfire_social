defmodule Bonfire.Social.Import.CSVBlocklistImportTest do
  @moduledoc "A staged blocklist, once imported, blocks what its rows say for the person who imported it: a suspended domain is ghosted and silenced, a silenced one only silenced, a noop one left alone."
  use Bonfire.Social.DataCase, async: true

  @moduletag :backend
  @moduletag :tmp_dir

  alias Bonfire.Common.Import
  alias Bonfire.Federate.ActivityPub.Instances

  @blocklist """
  #domain,#severity,#reject_media,#reject_reports,#public_comment,#obfuscate
  suspended.example.local,suspend,true,true,,false
  silenced.example.local,silence,false,false,,false
  noop.example.local,noop,false,false,,false
  """

  setup %{tmp_dir: dir} do
    # nothing is fetched from the listed instances
    Tesla.Mock.mock(fn _ -> %Tesla.Env{status: 404, body: ""} end)

    path = Path.join(dir, "blocklist.csv")
    File.write!(path, @blocklist)
    {:ok, staged} = Import.stage_archive(:blocks, path)
    on_exit(fn -> File.rm_rf(staged.dir) end)

    {:ok, user: fake_user!(), staged: staged}
  end

  defp blocked?(domain, type, opts),
    do: Instances.instance_blocked?("https://#{domain}", type, opts)

  test "a suspended domain is ghosted and silenced, a silenced one only silenced",
       %{user: user, staged: staged} do
    refute blocked?("suspended.example.local", :silence, current_user: user),
           "control: not blocked to begin with"

    assert {:ok, %{blocks: %{ok: 1}, silences: %{ok: 1}}} =
             Import.import_staged(user, staged, only: [:blocks, :silences])

    Oban.drain_queue(queue: :import)

    assert blocked?("suspended.example.local", :ghost, current_user: user)
    assert blocked?("suspended.example.local", :silence, current_user: user)

    assert blocked?("silenced.example.local", :silence, current_user: user)
    refute blocked?("silenced.example.local", :ghost, current_user: user)

    refute blocked?("noop.example.local", :silence, current_user: user)
  end

  test "only the picked items are imported", %{user: user, staged: staged} do
    Import.import_staged(user, staged, only: [:silences])
    Oban.drain_queue(queue: :import)

    assert blocked?("silenced.example.local", :silence, current_user: user)
    refute blocked?("suspended.example.local", :silence, current_user: user)
  end

  test "the import is for that person only", %{user: user, staged: staged} do
    other = fake_user!()

    Import.import_staged(user, staged, only: [:blocks])
    Oban.drain_queue(queue: :import)

    assert blocked?("suspended.example.local", :silence, current_user: user),
           "control: blocked for the importer"

    refute blocked?("suspended.example.local", :silence, current_user: other)
    refute blocked?("suspended.example.local", :silence, :instance_wide)
  end
end
