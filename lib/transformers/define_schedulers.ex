# SPDX-FileCopyrightText: 2023 ash_oban contributors <https://github.com/ash-project/ash_oban/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshOban.Transformers.DefineSchedulers do
  # Define scheduler and worker modules.
  @moduledoc false

  use Spark.Dsl.Transformer
  alias Spark.Dsl.Transformer

  def after?(_), do: true

  def transform(dsl) do
    module = Transformer.get_persisted(dsl, :module)

    dsl
    |> AshOban.Info.oban_triggers()
    |> Enum.reduce(dsl, fn trigger, dsl ->
      scheduler_module_name =
        if trigger.scheduler_cron do
          trigger.scheduler_module_name ||
            module_name(module, trigger, "Scheduler")
        end

      worker_module_name = trigger.worker_module_name || module_name(module, trigger, "Worker")

      define_worker(module, worker_module_name, trigger, dsl)

      dsl
      |> Transformer.replace_entity([:oban, :triggers], %{
        trigger
        | scheduler: scheduler_module_name,
          worker: worker_module_name
      })
      |> then(fn dsl ->
        if trigger.scheduler_cron do
          Transformer.async_compile(dsl, fn ->
            define_scheduler(module, scheduler_module_name, trigger, dsl)
          end)
        else
          dsl
        end
      end)
    end)
    |> then(&{:ok, &1})
  end

  # sobelow_skip ["DOS.ModuleConcat"]
  defp module_name(module, trigger, type) do
    module
    |> List.wrap()
    |> Enum.concat(["AshOban", type])
    |> Enum.concat([Macro.camelize(to_string(trigger.name))])
    |> Module.concat()
  end

  defp define_scheduler(resource, scheduler_module_name, trigger, dsl) do
    pro? = AshOban.Info.pro?()

    worker =
      if pro? do
        Oban.Pro.Worker
      else
        Oban.Worker
      end

    function_name =
      if pro? do
        :process
      else
        :perform
      end

    config = %{
      resource: resource,
      name: trigger.name,
      state: trigger.state,
      domain: AshOban.Info.oban_domain!(dsl),
      primary_key: Ash.Resource.Info.primary_key(dsl),
      pro?: pro?
    }

    quoted =
      quote location: :keep, generated: true do
        use unquote(worker),
          priority: unquote(trigger.scheduler_priority),
          queue: unquote(trigger.scheduler_queue),
          unique: [
            period: :infinity,
            states: :incomplete
          ],
          max_attempts: unquote(trigger.max_scheduler_attempts)

        @impl unquote(worker)
        def unquote(function_name)(job) do
          AshOban.Runtime.Scheduler.perform(job, __MODULE__, unquote(Macro.escape(config)))
        end
      end

    Module.create(scheduler_module_name, quoted, Macro.Env.location(__ENV__))
  end

  # sobelow_skip ["SQL.Query"]
  defp define_worker(resource, worker_module_name, trigger, dsl) do
    if trigger.chunks do
      define_chunk_worker(resource, worker_module_name, trigger, dsl)
    else
      define_standard_worker(resource, worker_module_name, trigger, dsl)
    end
  end

  # sobelow_skip ["SQL.Query"]
  defp define_chunk_worker(resource, worker_module_name, trigger, dsl) do
    domain = AshOban.Info.oban_domain!(dsl)
    worker = Oban.Pro.Workers.Chunk

    trigger_action = Ash.Resource.Info.action(dsl, trigger.action)

    read_action =
      trigger.worker_read_action || trigger.read_action ||
        Map.get(trigger_action, :atomic_upgrade_with) ||
        Ash.Resource.Info.primary_action!(resource, :read).name

    multitenant? = Ash.Resource.Info.multitenancy_strategy(dsl) != nil

    # Build the list of args keys (atoms) for chunk partitioning.
    # Oban Pro requires atom keys in by: [{:args, key_or_keys}] format.
    args_keys =
      [:actor]
      |> then(fn keys -> if multitenant?, do: [:tenant | keys], else: keys end)
      |> then(fn keys ->
        if trigger.chunks.by do
          List.wrap(trigger.chunks.by) ++ keys
        else
          keys
        end
      end)

    by_value =
      case args_keys do
        [single_key] -> [{:args, single_key}]
        keys -> [{:args, keys}]
      end

    chunk_opts = [
      size: trigger.chunks.size,
      timeout: trigger.chunks.timeout,
      by: by_value
    ]

    worker_opts =
      chunk_opts
      |> Keyword.merge(
        priority: trigger.worker_priority,
        max_attempts: trigger.max_attempts,
        queue: trigger.queue,
        unique: [
          period: :infinity,
          states: state_group(trigger)
        ]
      )
      |> Keyword.merge(trigger.worker_opts)
      |> Keyword.update(:tags, List.wrap(trigger.tags), &(List.wrap(trigger.tags) ++ &1))

    on_error = trigger.on_error && Ash.Resource.Info.action(dsl, trigger.on_error)

    config = %{
      resource: resource,
      name: trigger.name,
      state: trigger.state,
      domain: domain,
      read_action: read_action,
      bulk_op: if(trigger_action.type == :update, do: :bulk_update, else: :bulk_destroy),
      strategy: bulk_strategy(trigger_action),
      on_error_type: on_error && on_error.type,
      on_error_strategy: on_error && bulk_strategy(on_error),
      primary_key: Ash.Resource.Info.primary_key(dsl)
    }

    Module.create(
      worker_module_name,
      quote location: :keep, generated: true do
        use unquote(worker), unquote(worker_opts)

        @ash_oban_config unquote(Macro.escape(config))

        def process(jobs), do: AshOban.Runtime.ChunkWorker.process(jobs, @ash_oban_config)
        def query, do: AshOban.Runtime.ChunkWorker.query(@ash_oban_config)

        unquote(backoff(trigger))
        unquote(timeout(trigger))
      end,
      Macro.Env.location(__ENV__)
    )
  end

  # sobelow_skip ["SQL.Query"]
  defp define_standard_worker(resource, worker_module_name, trigger, dsl) do
    domain = AshOban.Info.oban_domain!(dsl)
    pro? = AshOban.Info.pro?()

    worker =
      if pro? do
        Oban.Pro.Worker
      else
        Oban.Worker
      end

    function_name =
      if pro? do
        :process
      else
        :perform
      end

    can_transact? = Ash.DataLayer.data_layer_can?(dsl, :transact)

    on_error = Ash.Resource.Info.action(dsl, trigger.on_error)

    if trigger.on_error && is_nil(on_error) do
      raise Spark.Error.DslError,
        module: Spark.Dsl.Transformer.get_persisted(dsl, :module),
        path: [:oban, :triggers, trigger.name, :on_error],
        message: """
        The `on_error` action #{inspect(trigger.on_error)} does not exist on the resource.
        """
    end

    on_error_transaction? =
      can_transact? && trigger.on_error &&
        on_error.transaction? && trigger.lock_for_update?

    trigger_action = Ash.Resource.Info.action(dsl, trigger.action)

    work_transaction? =
      can_transact? && trigger_action.transaction? && trigger.lock_for_update?

    atomic? = Map.get(trigger_action, :require_atomic?, false)
    on_error_atomic? = trigger.on_error && Map.get(on_error, :require_atomic?, false)

    read_action =
      trigger.worker_read_action || trigger.read_action ||
        Map.get(trigger_action, :atomic_upgrade_with) ||
        Ash.Resource.Info.primary_action!(resource, :read).name

    may_be_atomic? = atomic? || Map.get(trigger_action, :atomic_upgrade?, false)

    on_error_may_be_atomic? =
      on_error_atomic? || (trigger.on_error && Map.get(on_error, :atomic_upgrade?, false))

    config = %{
      resource: resource,
      name: trigger.name,
      state: trigger.state,
      domain: domain,
      read_action: read_action,
      action_type: trigger_action.type,
      atomic?: atomic?,
      get_and_lock: get_and_lock(may_be_atomic?, work_transaction?, dsl),
      on_error_get_and_lock: get_and_lock(on_error_may_be_atomic?, on_error_transaction?, dsl),
      on_error_type: on_error && on_error.type,
      on_error_strategy: on_error && bulk_strategy(on_error)
    }

    worker_opts =
      Keyword.merge(
        [
          priority: trigger.worker_priority,
          max_attempts: trigger.max_attempts,
          queue: trigger.queue,
          unique: [
            period: :infinity,
            states: state_group(trigger)
          ]
        ],
        trigger.worker_opts
      )
      |> Keyword.update(:tags, List.wrap(trigger.tags), &(List.wrap(trigger.tags) ++ &1))

    Module.create(
      worker_module_name,
      quote location: :keep, generated: true do
        use unquote(worker), unquote(worker_opts)

        @ash_oban_config unquote(Macro.escape(config))

        @impl unquote(worker)
        def unquote(function_name)(job) do
          AshOban.Runtime.TriggerWorker.perform(job, @ash_oban_config)
        end

        def handle_error(job, error, primary_key, stacktrace) do
          AshOban.Runtime.TriggerWorker.handle_error(
            job,
            error,
            primary_key,
            stacktrace,
            @ash_oban_config
          )
        end

        def query, do: AshOban.Runtime.TriggerWorker.query(@ash_oban_config)

        unquote(backoff(trigger))
        unquote(timeout(trigger))
      end,
      Macro.Env.location(__ENV__)
    )
  end

  defp state_group(%{trigger_once?: true}), do: :successful
  defp state_group(_), do: :incomplete

  defp backoff(trigger) do
    case trigger.backoff do
      :exponential ->
        nil

      fun when is_function(fun) ->
        quote location: :keep, generated: true do
          @impl Oban.Worker
          def backoff(job) do
            unquote(fun).(job)
          end
        end

      backoff ->
        quote location: :keep, generated: true do
          @impl Oban.Worker
          def backoff(_job) do
            unquote(backoff)
          end
        end
    end
  end

  defp timeout(trigger) do
    case trigger.timeout do
      :infinity ->
        nil

      fun when is_function(fun) ->
        quote location: :keep, generated: true do
          @impl Oban.Worker
          def timeout(job) do
            unquote(fun).(job)
          end
        end

      timeout ->
        quote location: :keep, generated: true do
          @impl Oban.Worker
          def timeout(_job) do
            unquote(timeout)
          end
        end
    end
  end

  # See `AshOban.Runtime.TriggerWorker` for what each mode does.
  defp get_and_lock(may_be_atomic?, transaction?, dsl) do
    cond do
      may_be_atomic? ->
        if Ash.DataLayer.data_layer_can?(dsl, :changeset_filter) do
          :filter
        else
          :none
        end

      transaction? ->
        {:read, Ash.DataLayer.data_layer_can?(dsl, {:lock, :for_update})}

      true ->
        :none
    end
  end

  defp bulk_strategy(action) do
    if Map.get(action, :require_atomic?, false) do
      [:atomic, :atomic_batches]
    else
      [:atomic, :atomic_batches, :stream]
    end
  end
end
