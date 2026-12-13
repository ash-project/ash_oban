# SPDX-FileCopyrightText: 2023 ash_oban contributors <https://github.com/ash-project/ash_oban/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshOban.Runtime.Scheduler do
  # The body of the scheduler modules generated for triggers by
  # `AshOban.Transformers.DefineSchedulers`.
  @moduledoc false

  require Logger

  def perform(%Oban.Job{}, _module, %{state: state}) when state != :active do
    {:cancel, state}
  end

  def perform(%Oban.Job{args: args} = job, module, config) do
    trigger = AshOban.Info.oban_trigger(config.resource, config.name)

    (trigger.list_tenants || AshOban.Info.oban_list_tenants!(config.resource))
    |> then(fn
      {module, o} ->
        module.list_tenants(o)

      list_tenants ->
        list_tenants
    end)
    |> Enum.each(fn tenant ->
      case AshOban.lookup_actor(
             args["actor"],
             trigger.actor_persister,
             trigger.default_actor,
             %{tenant: tenant, job: job}
           ) do
        {:ok, actor} ->
          trigger
          |> stream(config, actor, tenant)
          |> Stream.map(&AshOban.build_trigger(&1, trigger, actor: actor, tenant: tenant))
          |> insert(trigger, config)

        {:error, e} ->
          raise Ash.Error.to_ash_error(e)
      end
    end)

    :ok
  rescue
    e ->
      Logger.error(
        "Error running AshOban scheduler #{module}.\n#{Exception.format(:error, e, __STACKTRACE__)}"
      )

      reraise e, __STACKTRACE__
  end

  defp stream(trigger, config, actor, tenant) do
    resource = config.resource

    query =
      resource
      |> Ash.Query.select(config.primary_key)
      |> then(fn query ->
        tenant_attribute = Ash.Resource.Info.multitenancy_attribute(resource)

        if tenant_attribute do
          Ash.Query.ensure_selected(query, tenant_attribute)
        else
          query
        end
      end)
      |> then(fn query ->
        if trigger.record_limit do
          Ash.Query.limit(query, trigger.record_limit)
        else
          query
        end
      end)
      |> Ash.Query.set_context(AshOban.build_query_context(trigger.shared_context))

    query =
      if is_nil(trigger.where) do
        query
      else
        Ash.Query.do_filter(query, trigger.where)
      end

    query =
      if is_nil(trigger.sort) do
        query
      else
        Ash.Query.sort(query, trigger.sort)
      end

    batch_opts =
      if trigger.stream_batch_size do
        [
          batch_size: trigger.stream_batch_size,
          stream_with: Map.get(trigger, :stream_with, :keyset)
        ]
      else
        []
      end

    query
    |> Ash.Query.for_read(trigger.read_action, %{},
      authorize?: AshOban.authorize?(),
      actor: actor,
      domain: config.domain
    )
    |> Ash.Query.set_tenant(tenant)
    |> Ash.stream!(batch_opts)
  end

  defp insert(stream, trigger, config) do
    count =
      if config.pro? do
        Oban.insert_all(trigger.oban, stream)
        |> Enum.count()
      else
        stream
        |> Stream.each(&Oban.insert!(trigger.oban, &1))
        |> Enum.count()
      end

    AshOban.debug(
      "Scheduled #{count} jobs for trigger #{inspect(config.resource)}.#{trigger.name}",
      trigger.debug?
    )

    :ok
  end
end
