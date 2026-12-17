defmodule Bonfire.Social.Import.InstanceWideImportTest do
  @moduledoc "An import job an instance admin queued for the whole instance (its `user_id` is `instance_wide`) applies there: nobody acts when it runs, so it is a system path."
  use Bonfire.Social.DataCase, async: true

  alias Bonfire.Boundaries.Blocks
  alias Bonfire.Common.Import

  @moduletag :backend

  defp run_job(op, user) do
    Import.perform(%{
      args: %{
        "op" => op,
        "user_id" => "instance_wide",
        "identifier" => Bonfire.Me.Characters.character_url(user)
      }
    })
  end

  test "an instance-wide silences import silences the account for everyone" do
    user = fake_user!()

    refute Blocks.is_blocked?(user, :silence, :instance_wide),
           "control: not silenced to begin with"

    assert :ok = run_job("silences_import", user)

    assert Blocks.is_blocked?(user, :silence, :instance_wide)
  end

  test "an instance-wide ghosts import ghosts the account for everyone" do
    user = fake_user!()

    assert :ok = run_job("ghosts_import", user)

    assert Blocks.is_blocked?(user, :ghost, :instance_wide)
  end

  describe "a staged list imported for the whole instance" do
    @describetag :tmp_dir

    defp stage!(dir, type, content) do
      path = Path.join(dir, "#{type}.csv")
      File.write!(path, content)
      {:ok, staged} = Import.stage_archive(type, path)
      on_exit(fn -> File.rm_rf(staged.dir) end)
      staged
    end

    defp queued_import_jobs,
      do:
        Oban.Testing.all_enqueued(repo: Bonfire.Common.Repo, prefix: false, worker: Import)
        |> Enum.reject(&(&1.args["op"] == "archive_cleanup"))

    setup do
      # nothing is fetched from the listed instances
      Tesla.Mock.mock(fn _ -> %Tesla.Env{status: 404, body: ""} end)
      :ok
    end

    test "an admin's blocklist import blocks the domains for everyone", %{tmp_dir: dir} do
      admin = fake_admin!()
      staged = stage!(dir, :blocks, "domain.example.local\n")

      assert {:ok, %{blocks: %{ok: 1}}} =
               Import.import_staged(admin, staged, only: [:blocks], scope: :instance_wide)

      assert [%{args: %{"op" => "blocks_import", "user_id" => "instance_wide"}}] =
               queued_import_jobs()

      Oban.drain_queue(queue: :import)

      assert Bonfire.Federate.ActivityPub.Instances.instance_blocked?(
               "https://domain.example.local",
               :ghost,
               :instance_wide
             )
    end

    test "someone who may not block for the instance can't import for it", %{tmp_dir: dir} do
      staged = stage!(dir, :blocks, "domain.example.local\n")

      assert {:error, _} =
               Import.import_staged(fake_user!(), staged, only: [:blocks], scope: :instance_wide)

      assert queued_import_jobs() == []
    end

    test "a queued instance-wide import is prepared for the whole instance", %{tmp_dir: dir} do
      admin = fake_admin!()
      staged = stage!(dir, :blocks, "domain.example.local\n")

      assert {:ok, %Oban.Job{} = job} =
               Import.queue_import(admin, staged, [:blocks], [], %{}, scope: :instance_wide)

      assert :ok = Import.perform(job)

      assert [%{args: %{"op" => "blocks_import", "user_id" => "instance_wide"}}] =
               Enum.filter(queued_import_jobs(), &(&1.args["op"] == "blocks_import"))
    end

    test "a queued instance-wide import does nothing once its admin may no longer block for the instance",
         %{tmp_dir: dir} do
      admin = fake_admin!()
      staged = stage!(dir, :blocks, "domain.example.local\n")

      assert {:ok, %Oban.Job{} = job} =
               Import.queue_import(admin, staged, [:blocks], [], %{}, scope: :instance_wide)

      # the instance keeps an admin, so this one's rights can be revoked
      _other_admin = fake_admin!()
      {:ok, _} = Bonfire.Me.Users.revoke_admin(admin, skip_boundary_check: true)

      assert {:error, _} = Import.perform(job)
      refute Enum.any?(queued_import_jobs(), &(&1.args["op"] == "blocks_import"))
    end

    test "only block lists can be imported for the instance", %{tmp_dir: dir} do
      staged = stage!(dir, :following, "someone@a.example.local\n")

      assert {:error, _} =
               Import.import_staged(fake_admin!(), staged,
                 only: [:following],
                 scope: :instance_wide
               )

      assert queued_import_jobs() == []
    end
  end
end
