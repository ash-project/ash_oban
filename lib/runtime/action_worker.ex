# SPDX-FileCopyrightText: 2023 ash_oban contributors <https://github.com/ash-project/ash_oban/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshOban.Runtime.ActionWorker do
  # The body of the worker modules generated for scheduled actions by
  # `AshOban.Transformers.DefineActionWorkers`.
  @moduledoc false

  def perform(%Oban.Job{args: args} = job, worker, config) do
    scheduled_action = AshOban.Info.oban_scheduled_action(config.resource, config.name)

    tenants =
      (scheduled_action.list_tenants ||
         AshOban.Info.oban_list_tenants!(config.resource))
      |> then(fn
        {module, o} ->
          module.list_tenants(o)

        list_tenants ->
          list_tenants
      end)

    if !Map.has_key?(args, "tenant") && Enum.count_until(tenants, 2) == 2 do
      Enum.each(tenants, fn tenant ->
        args
        |> Map.put("tenant", tenant)
        |> worker.new()
        |> then(&Oban.insert!(scheduled_action.oban, &1))
      end)
    else
      tenant =
        if Map.has_key?(args, "tenant"), do: args["tenant"], else: List.first(tenants)

      case AshOban.lookup_actor(
             args["actor"],
             scheduled_action.actor_persister,
             scheduled_action.default_actor,
             %{tenant: tenant, job: job}
           ) do
        {:ok, actor} ->
          authorize? = AshOban.authorize?()

          AshOban.debug(
            "Scheduled action #{inspect(config.resource)}.#{scheduled_action.name} triggered.",
            scheduled_action.debug?
          )

          input =
            (args["action_arguments"] || %{})
            |> Map.merge(scheduled_action.action_input || %{})

          input =
            if job.max_attempts == job.attempt do
              Map.put(input, :last_oban_attempt?, true)
            else
              Map.put(input, :last_oban_attempt?, false)
            end

          config.resource
          |> Ash.ActionInput.for_action(
            scheduled_action.action,
            input,
            authorize?: authorize?,
            actor: actor,
            tenant: tenant,
            context: AshOban.build_context(scheduled_action.shared_context, job),
            domain: config.domain,
            skip_unknown_inputs: Map.keys(input)
          )
          |> Ash.run_action!()

        {:error, error} ->
          raise Ash.Error.to_ash_error(error)
      end
    end

    :ok
  rescue
    error ->
      ash_error = Ash.Error.to_ash_error(error, __STACKTRACE__)

      case AshOban.check_for_oban_return(ash_error) do
        nil -> reraise error, __STACKTRACE__
        result -> result
      end
  end
end
