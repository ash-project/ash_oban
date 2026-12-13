# SPDX-FileCopyrightText: 2023 ash_oban contributors <https://github.com/ash-project/ash_oban/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshOban.ObanInstanceTest do
  use ExUnit.Case, async: false
  use AshOban.Test, repo: AshOban.Test.Repo, prefix: "private"

  alias AshOban.Test.{ObanDomain, OtherOban, Repo, Routed}

  setup do
    # The default Oban instance is not started, so a job inserted into it raises.
    Ash.DataLayer.Ets.stop(Routed)
    start_supervised!({Oban, name: OtherOban, repo: Repo, prefix: "private", testing: :manual})
    Oban.delete_all_jobs(OtherOban, Oban.Job)
    :ok
  end

  test "AshOban.config/3 isolates queues and cron per oban instance" do
    assert cron(queues: [routed_default: 1, routed_default_notify: 1]) == [
             Routed.AshOban.ActionWorker.DefaultNotify,
             Routed.AshOban.Scheduler.Default
           ]

    assert cron(name: OtherOban, queues: [routed_process: 1, routed_notify: 1]) == [
             Routed.AshOban.ActionWorker.Notify,
             Routed.AshOban.Scheduler.Process
           ]

    assert_raise RuntimeError, ~r/:routed_process/, fn -> cron(name: OtherOban) end
  end

  test "schedule/3 and Runtime.Scheduler insert into the configured oban instance" do
    Ash.create!(Routed)
    assert %{success: 2} = schedule_and_run_triggers({Routed, :process}, oban: OtherOban)
    assert_receive {:notified_tenant, nil}
    stop_supervised!(OtherOban)
    start_supervised!({Oban, name: Oban, repo: Repo, prefix: "private", testing: :manual})
    assert %{queue: "routed_default"} = AshOban.schedule(Routed, :default)
    assert %{queue: "routed_default_notify"} = AshOban.schedule(Routed, :default_notify)
  end

  test "run_trigger/3 and run_triggers/3 insert into the configured oban instance" do
    [r1, r2, r3] = for _ <- 1..3, do: Ash.create!(Routed)
    AshOban.run_trigger(r1, :process)
    AshOban.run_triggers([r2, r3], :process)
    assert AshOban.run_triggers([], :process) == []
    assert %{success: 3} = Oban.drain_queue(OtherOban, queue: :routed_process)
    for _ <- 1..3, do: assert_receive({:notified_tenant, nil})
  end

  test "Runtime.ActionWorker fan-out inserts into the configured oban instance" do
    assert %{success: 3} = schedule_and_run_triggers({Routed, :notify}, oban: OtherOban)
    for t <- ["t1", "t2"], do: assert_receive({:notified_tenant, ^t})
  end

  defp cron(opts) do
    [{_, cron}] = AshOban.config([ObanDomain], opts ++ [plugins: [Oban.Plugins.Cron]])[:plugins]
    cron[:crontab] |> Enum.map(&elem(&1, 1)) |> Enum.sort()
  end
end
