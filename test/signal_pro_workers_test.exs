# SPDX-FileCopyrightText: 2023 ash_oban contributors <https://github.com/ash-project/ash_oban/graphs/contributors>
#
# SPDX-License-Identifier: MIT

if AshOban.Info.pro?() and Code.ensure_loaded?(Oban.Pro.Worker) do
  defmodule AshOban.SignalProWorkersTest do
    use ExUnit.Case, async: false
    use AshOban.Test, repo: AshOban.Test.Repo, prefix: "private"
    @moduletag :oban_pro

    alias AshOban.Test.{Order, ProSignalReceipt, Signals}

    defmodule ReportNew do
      @moduledoc false
      def before_new(args, opts) do
        send(self(), {:before_new, args["listener"]})
        {:ok, args, opts}
      end
    end

    setup_all do
      Oban.start_link(AshOban.config([], Application.get_env(:ash_oban, :oban_pro)))

      :ok
    end

    setup do
      Oban.delete_all_jobs(Oban.Job)
      :ok = Oban.Pro.Worker.attach_hook(ReportNew)
      on_exit(fn -> Oban.Pro.Worker.detach_hook(ReportNew) end)
      :ok
    end

    test "a listener on an AshOban resource gets a Pro worker, so global Pro hooks run for its jobs" do
      Ash.bulk_create!([%{}], Order, :place_chunked)

      assert_received {:before_new, "notify_each"}

      worker = AshOban.Signals.pro_worker(ProSignalReceipt, :notify_each)
      assert [_] = all_enqueued(worker: worker, queue: :pro_signals)

      assert %{success: 1} = Oban.drain_queue(queue: :pro_signals)
      assert_received {:notified_each, %Signals.OrdersChunked{}}
    end
  end
end
