# SPDX-FileCopyrightText: 2023 ash_oban contributors <https://github.com/ash-project/ash_oban/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshOban.Transformers.DefineActionWorkers do
  # Define scheduler and worker modules.
  @moduledoc false

  use Spark.Dsl.Transformer
  alias Spark.Dsl.Transformer

  def after?(_), do: true

  def transform(dsl) do
    module = Transformer.get_persisted(dsl, :module)

    dsl
    |> AshOban.Info.oban_scheduled_actions()
    |> Enum.reduce(dsl, fn scheduled_action, dsl ->
      worker_module_name =
        scheduled_action.worker_module_name || module_name(module, scheduled_action)

      define_worker(module, worker_module_name, scheduled_action, dsl)

      dsl
      |> Transformer.replace_entity([:oban, :scheduled_actions], %{
        scheduled_action
        | worker: worker_module_name
      })
    end)
    |> then(&{:ok, &1})
  end

  # sobelow_skip ["DOS.ModuleConcat"]
  defp module_name(module, trigger) do
    module
    |> List.wrap()
    |> Enum.concat(["AshOban", "ActionWorker"])
    |> Enum.concat([Macro.camelize(to_string(trigger.name))])
    |> Module.concat()
  end

  # sobelow_skip ["SQL.Query"]
  defp define_worker(resource, worker_module_name, scheduled_action, dsl) do
    domain = AshOban.Info.oban_domain!(dsl)
    pro? = AshOban.Info.pro?()

    function_name =
      if pro? do
        :process
      else
        :perform
      end

    worker =
      if pro? do
        Oban.Pro.Worker
      else
        Oban.Worker
      end

    worker_opts =
      [
        priority: scheduled_action.priority,
        max_attempts: scheduled_action.max_attempts,
        queue: scheduled_action.queue,
        unique: [
          keys: [:primary_key, :action_arguments, :tenant],
          period: :infinity,
          states: :incomplete
        ]
      ]
      |> Keyword.merge(scheduled_action.worker_opts)
      |> Keyword.update(
        :tags,
        List.wrap(scheduled_action.tags),
        &(List.wrap(scheduled_action.tags) ++ &1)
      )

    config = %{resource: resource, name: scheduled_action.name, domain: domain}

    Module.create(
      worker_module_name,
      quote location: :keep, generated: true do
        use unquote(worker), unquote(worker_opts)

        @impl unquote(worker)
        def unquote(function_name)(job) do
          AshOban.Runtime.ActionWorker.perform(job, __MODULE__, unquote(Macro.escape(config)))
        end
      end,
      Macro.Env.location(__ENV__)
    )
  end
end
