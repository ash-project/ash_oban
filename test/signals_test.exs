# SPDX-FileCopyrightText: 2023 ash_oban contributors <https://github.com/ash-project/ash_oban/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshOban.SignalsTest do
  use ExUnit.Case, async: false
  use AshOban.Test, repo: AshOban.Test.Repo, prefix: "private"

  alias AshOban.Test.ActorPersister.FakeActor
  alias AshOban.Test.{Domain, Order, SignalReceipt, Signals}

  setup_all do
    Oban.start_link(AshOban.config([Domain], Application.get_env(:ash_oban, :oban)))
    :ok
  end

  setup do
    Oban.delete_all_jobs(Oban.Job)
    :ok
  end

  defp receipts(order_id) do
    SignalReceipt
    |> Ash.read!()
    |> Enum.filter(&(&1.order_id == order_id))
  end

  defp jobs, do: all_enqueued(worker: AshOban.Signals.Worker, queue: :signals)

  defp insert_job(listener, signal, payload) do
    %{
      "signal_module" => "Elixir.AshOban.Test.Signals",
      "signal" => signal,
      "resource" => "Elixir.AshOban.Test.SignalReceipt",
      "listener" => listener,
      "payload" => payload
    }
    |> AshOban.Signals.Worker.new(queue: :signals)
    |> Oban.insert!()
  end

  test "emitting inserts a job for each listener that uses it, which runs the listener" do
    order = Ash.create!(Order, %{note: "hello"}, action: :place)
    order_id = order.id

    # the inline listener already ran
    assert_received {:notified_inline, %Signals.OrderPlaced{order_id: ^order_id}}

    assert [_, _] = jobs()
    assert receipts(order_id) == []

    assert %{success: 2} = Oban.drain_queue(queue: :signals)

    assert [%{note: "hello"}] = receipts(order_id)
    assert_received {:notified, %Signals.OrderPlaced{order_id: ^order_id}, nil, nil}
  end

  test "listeners run with the emitting action's actor and tenant" do
    order =
      Ash.create!(Order, %{}, action: :place, actor: %FakeActor{id: "zach"}, tenant: "acme")

    order_id = order.id

    assert %{success: 2} = Oban.drain_queue(queue: :signals)

    assert [%{actor_id: "zach"}] = receipts(order_id)
    assert_received {:notified, %{order_id: ^order_id}, %FakeActor{id: "zach"}, "acme"}
  end

  describe "with a persister that has lookup/2" do
    setup do
      previous = Application.get_env(:ash_oban, :actor_persister)
      Application.put_env(:ash_oban, :actor_persister, AshOban.Test.TenantActorPersister)
      on_exit(fn -> Application.put_env(:ash_oban, :actor_persister, previous) end)
    end

    test "the persister receives the signal's tenant and the job" do
      order =
        Ash.create!(Order, %{}, action: :place, actor: %FakeActor{id: "zach"}, tenant: "acme")

      order_id = order.id

      assert %{success: 2} = Oban.drain_queue(queue: :signals)

      assert_received {:lookup, %{"id" => "zach"},
                       %{tenant: "acme", job: %Oban.Job{worker: "AshOban.Signals.Worker"}}}

      assert_received {:notified, %{order_id: ^order_id}, %FakeActor{id: "zach"}, "acme"}
    end

    test "the persister can stop listeners from acting for an actor outside the tenant" do
      order =
        Ash.create!(Order, %{}, action: :place, actor: %FakeActor{id: "zach"}, tenant: "other")

      assert %{cancelled: 2} = Oban.drain_queue(queue: :signals)
      assert receipts(order.id) == []
    end
  end

  describe "default_actor" do
    defp run_listener(order_id, listener) do
      job = Enum.find(jobs(), &(&1.args["listener"] == listener and order_id_of(&1) == order_id))
      AshOban.Signals.Worker.perform(job)
    end

    defp order_id_of(job), do: job.args["payload"]["order_id"]

    defp actor_ids(order_id), do: order_id |> receipts() |> Enum.map(& &1.actor_id)

    test "runs as the default actor when no actor is stored" do
      # the emitting actor is not stored, because the listener's persister is `:none`
      order =
        Ash.create!(Order, %{}, action: :place_audited, actor: %FakeActor{id: "zach"})

      assert :ok = run_listener(order.id, "record_as_default")
      assert actor_ids(order.id) == ["system"]
    end

    test "runs without an actor when there is no default and no stored actor" do
      order =
        Ash.create!(Order, %{}, action: :place_audited, actor: %FakeActor{id: "zach"})

      assert :ok = run_listener(order.id, "record_without_default")
      assert actor_ids(order.id) == [nil]
    end

    test "a stored actor wins over default_actor" do
      order =
        Ash.create!(Order, %{}, action: :place_audited, actor: %FakeActor{id: "zach"})

      assert :ok = run_listener(order.id, "record_stored_or_default")
      assert actor_ids(order.id) == ["zach"]
    end

    test "default_actor is used when the persister stored no actor" do
      order = Ash.create!(Order, %{}, action: :place_audited)

      assert :ok = run_listener(order.id, "record_stored_or_default")
      assert actor_ids(order.id) == ["system"]
    end

    test "a persister lookup that errors fails the job and is not replaced by default_actor" do
      order =
        Ash.create!(Order, %{}, action: :place_audit_failed, actor: %FakeActor{id: "zach"})

      assert {:error, _} = run_listener(order.id, "record_failing_lookup")
      assert receipts(order.id) == []

      assert %{failure: 1, success: 0} = Oban.drain_queue(queue: :signals)
      assert receipts(order.id) == []
    end

    test "a chunk of jobs runs as the default actor" do
      orders =
        Enum.map(1..2, fn _ -> Ash.create!(Order, %{}, action: :place_audited) end)

      chunk =
        Enum.map(orders, fn order ->
          Enum.find(
            jobs(),
            &(&1.args["listener"] == "record_as_default" and order_id_of(&1) == order.id)
          )
        end)

      assert :ok = AshOban.Signals.Worker.process_chunk(chunk)

      for order <- orders, do: assert(actor_ids(order.id) == ["system"])
    end

    test "is accepted as a delivery option" do
      actor = %FakeActor{id: "system"}

      assert AshOban.Signals.options!(actor_persister: :none, default_actor: actor)[
               :default_actor
             ] ==
               actor

      assert AshOban.Signals.options!([])[:default_actor] == nil
    end
  end

  test "listeners run with the signal path of the signal" do
    Ash.create!(Order, %{}, action: :place)

    assert [%{args: %{"signal_path" => [%{"signal" => "order_placed"}]}} | _] = jobs()
    assert %{success: 2} = Oban.drain_queue(queue: :signals)

    assert_received {:notified_signal_path,
                     [
                       %{
                         signal_module: Signals,
                         signal: :order_placed,
                         resource: Order,
                         action: :place
                       }
                     ]}
  end

  test "jobs inserted without a signal path run with an empty one" do
    insert_job("notify", "order_placed", %{
      "signal_id" => Ash.UUIDv7.generate(),
      "order_id" => Ash.UUID.generate()
    })

    assert %{success: 1} = Oban.drain_queue(queue: :signals)
    assert_received {:notified_signal_path, []}
  end

  test "jobs are unique by signal_id, so emitting a signal again doesn't insert a second job" do
    signal_id = Ash.UUIDv7.generate()

    Ash.create!(Order, %{signal_id: signal_id}, action: :place_again)
    Ash.create!(Order, %{signal_id: signal_id}, action: :place_again)

    assert [_, _] = jobs()
  end

  test "jobs can be unique by signal fields" do
    order_id = Ash.UUID.generate()

    Ash.create!(Order, %{order_id: order_id}, action: :place_unique)
    Ash.create!(Order, %{order_id: order_id}, action: :place_unique)

    assert [%{args: %{"unique" => %{"order_id" => ^order_id}}}] = jobs()
  end

  test "a batch listener gets a job for each signal, and runs with one signal without chunks" do
    Ash.bulk_create!([%{}, %{}], Order, :place_batched)

    assert [%{args: %{"payload" => %{}}}, %{args: %{"payload" => %{}}}] = jobs()
    assert %{success: 2} = Oban.drain_queue(queue: :signals)
    assert_received {:notified_all, [%Signals.OrdersBatched{}]}
    assert_received {:notified_all, [%Signals.OrdersBatched{}]}
  end

  test "AshOban.config requires the queues of signal listeners" do
    config = Application.get_env(:ash_oban, :oban)

    assert AshOban.config([AshOban.Test.SignalsDomain], config)

    assert_raise RuntimeError,
                 ~r/Must configure the queue `:signals`, required for\nthe signal listener `:notify` on AshOban.Test.QueuedSignalListener/,
                 fn ->
                   AshOban.config(
                     [AshOban.Test.SignalsDomain],
                     Keyword.update!(config, :queues, &Keyword.delete(&1, :signals))
                   )
                 end
  end

  test "the `oban` option inserts jobs into that instance" do
    start_supervised!(
      {Oban,
       name: AshOban.Test.OtherOban, repo: AshOban.Test.Repo, prefix: "private", testing: :inline}
    )

    order = Ash.create!(Order, %{}, action: :place_routed)
    order_id = order.id

    assert_received {:notified_routed, %Signals.OrderRouted{order_id: ^order_id}}
    assert jobs() == []
  end

  test "jobs inserted inside a transaction are not retried" do
    ref = make_ref()
    :telemetry.attach(ref, [:oban, :engine, :insert_job, :start], &__MODULE__.send_opts/4, self())
    on_exit(fn -> :telemetry.detach(ref) end)

    AshOban.Test.Repo.transaction(fn -> Ash.create!(Order, %{}, action: :place) end)
    assert_received {:insert_opts, [retry: false]}

    Ash.create!(Order, %{}, action: :place)
    assert_received {:insert_opts, []}
  end

  def send_opts(_event, _measurements, meta, pid), do: send(pid, {:insert_opts, meta.opts})

  describe "stored signals" do
    test "fields the signal no longer has are ignored" do
      order_id = Ash.UUID.generate()

      insert_job("record", "order_placed", %{
        "signal_id" => Ash.UUIDv7.generate(),
        "order_id" => order_id,
        "removed" => "value"
      })

      assert %{success: 1} = Oban.drain_queue(queue: :signals)
      assert [_] = receipts(order_id)
    end

    test "a missing required field fails the job" do
      insert_job("record", "order_placed", %{
        "signal_id" => Ash.UUIDv7.generate(),
        "renamed_order_id" => Ash.UUID.generate()
      })

      assert %{failure: 1} = Oban.drain_queue(queue: :signals)
    end

    test "are upgraded by the listener's upgrader before they are loaded" do
      order_id = Ash.UUID.generate()

      insert_job("record_renamed", "order_renamed", %{
        "signal_id" => Ash.UUIDv7.generate(),
        "old_order_id" => order_id
      })

      assert %{success: 1} = Oban.drain_queue(queue: :signals)
      assert [_] = receipts(order_id)
    end

    test "a job for a listener that no longer exists fails" do
      insert_job("removed", "order_placed", %{
        "signal_id" => Ash.UUIDv7.generate(),
        "order_id" => Ash.UUID.generate()
      })

      assert %{failure: 1} = Oban.drain_queue(queue: :signals)
    end

    test "a job for a listener that now listens to a different signal fails" do
      insert_job("record", "orders_batched", %{
        "signal_id" => Ash.UUIDv7.generate(),
        "order_id" => Ash.UUID.generate()
      })

      assert %{failure: 1} = Oban.drain_queue(queue: :signals)
    end
  end

  describe "verification" do
    # Verification happens outside the test process, so verifier errors are emitted as warnings.
    defp compile_listener(on, use_opts \\ "") do
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        Code.compile_string("""
        defmodule AshOban.SignalsTest.Listener#{System.unique_integer([:positive])} do
          use Ash.Resource, domain: AshOban.Test.Domain#{use_opts}

          signals_in do
            from AshOban.Test.Signals do
              #{on}
            end
          end

          actions do
            action :notify do
              argument :signal, AshOban.Test.Signals.Verified, allow_nil?: false
              run fn _, _ -> :ok end
            end
          end
        end
        """)
      end)
    end

    test "options are validated" do
      assert compile_listener(
               ~s|on :verified, :notify, delivery: {AshOban.Signals, queue: "orders"}|
             ) =~
               "invalid value for :queue option"
    end

    test "unique keys must be fields of the signal" do
      assert compile_listener(
               "on :verified, :notify, delivery: {AshOban.Signals, unique: [keys: [:order_id, :signal_id]]}"
             ) == ""

      assert compile_listener(
               "on :verified, :notify, delivery: {AshOban.Signals, unique: [keys: [:customer_id]]}"
             ) =~ "`unique` refers to `:customer_id`, which is not a field of the signal."
    end

    if AshOban.Info.pro?() do
      test "chunks require the AshOban extension on the resource" do
        assert compile_listener("on :verified, :notify, delivery: {AshOban.Signals, chunks: []}") =~
                 "`chunks` requires the `AshOban` extension on the resource"

        assert compile_listener(
                 "on :verified, :notify, delivery: {AshOban.Signals, chunks: []}",
                 ", extensions: [AshOban]"
               ) == ""
      end
    end
  end
end
