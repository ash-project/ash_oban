# SPDX-FileCopyrightText: 2023 ash_oban contributors <https://github.com/ash-project/ash_oban/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshOban.Runtime.ChunkWorker do
  # The body of the Oban Pro chunk worker modules generated for triggers with `chunks` by
  # `AshOban.Transformers.DefineSchedulers`.
  @moduledoc false

  require Logger

  def process(_jobs, %{state: state}) when state != :active do
    {:cancel, state}
  end

  def process(jobs, config) do
    trigger = AshOban.Info.oban_trigger(config.resource, config.name)

    AshOban.debug(
      "Chunk trigger #{inspect(config.resource)}.#{trigger.name} processing #{length(jobs)} jobs",
      trigger.debug?
    )

    authorize? = AshOban.authorize?()

    # All jobs share the same actor and tenant (enforced by ChunkWorker partitioning)
    first = hd(jobs)
    tenant = first.args["tenant"]

    case AshOban.lookup_actor(
           first.args["actor"],
           trigger.actor_persister,
           trigger.default_actor,
           %{tenant: tenant, job: nil}
         ) do
      {:ok, actor} ->
        process_chunk(jobs, actor, authorize?, tenant, trigger, config)

      {:error, error} ->
        Logger.error("""
        Could not lookup actor for chunk trigger \
        #{inspect(config.resource)}.#{trigger.name}: \
        #{Exception.format(:error, error, AshOban.stacktrace(error))}
        """)

        {:error, :actor_lookup_failed, jobs}
    end
  end

  def query(config) do
    config.resource
    |> AshOban.Info.oban_trigger(config.name)
    |> query(config)
  end

  defp query(%{where: nil}, config), do: Ash.Query.new(config.resource)
  defp query(%{where: where}, config), do: Ash.Query.do_filter(config.resource, where)

  defp pkey_filter(jobs, [field]) do
    values = Enum.map(jobs, fn job -> job.args["primary_key"][to_string(field)] end)
    [{field, [in: values]}]
  end

  defp pkey_filter(jobs, _primary_key) do
    pkey_maps = Enum.map(jobs, fn job -> Map.new(job.args["primary_key"]) end)
    [or: pkey_maps]
  end

  defp process_chunk(jobs, actor, authorize?, tenant, trigger, config) do
    query =
      trigger
      |> query(config)
      |> Ash.Query.do_filter(pkey_filter(jobs, config.primary_key))
      |> Ash.Query.set_context(AshOban.build_query_context(trigger.shared_context))
      |> Ash.Query.set_tenant(tenant)
      |> Ash.Query.for_read(config.read_action, %{},
        authorize?: authorize?,
        actor: actor,
        domain: config.domain
      )

    input = trigger.action_input || %{}

    bulk_result =
      apply(Ash, config.bulk_op, [
        query,
        trigger.action,
        input,
        [
          authorize?: authorize?,
          actor: actor,
          tenant: tenant,
          domain: config.domain,
          context: AshOban.build_context(trigger.shared_context),
          skip_unknown_inputs: [:metadata],
          strategy: config.strategy,
          allow_stream_with: :full_read,
          # rechecks the `where` when each record is updated/destroyed
          filter: query(trigger, config).filter,
          stop_on_error?: false,
          return_errors?: true,
          notify?: true,
          return_records?: true,
          select: config.primary_key
        ]
      ])

    map_chunk_results(jobs, bulk_result, actor, authorize?, tenant, trigger, config)
  end

  defp map_chunk_results(jobs, bulk_result, actor, authorize?, tenant, trigger, config) do
    primary_key_fields = config.primary_key

    success_pkeys =
      bulk_result
      |> Map.get(:records, [])
      |> List.wrap()
      |> Enum.map(fn record ->
        record |> Map.take(primary_key_fields) |> stringify_keys()
      end)
      |> MapSet.new()

    # Best-effort extraction of error PKs (plus snooze/cancel instructions)
    # from changeset data; atomic failures may not have per-record data.
    error_returns =
      bulk_result
      |> Map.get(:errors, [])
      |> List.wrap()
      |> Enum.flat_map(&chunk_error_returns(&1, primary_key_fields))

    error_pkeys = MapSet.new(error_returns, &elem(&1, 0))

    snooze_by_pkey =
      for {pkey, {:snooze, seconds}} <- error_returns, reduce: %{} do
        acc -> Map.update(acc, pkey, seconds, &max(&1, seconds))
      end

    cancel_by_pkey =
      Map.new(for {pkey, {:cancel, reason}} <- error_returns, do: {pkey, reason})

    # If we have errors but couldn't extract any PKs from them (e.g. atomic failure),
    # treat all non-success jobs as errors (retry) rather than discards.
    has_unmapped_errors? =
      (bulk_result.error_count || 0) > 0 and MapSet.size(error_pkeys) == 0

    result =
      Enum.reduce(jobs, %{error: [], discard: [], snooze: [], cancel: []}, fn job, acc ->
        job_pkey = Map.new(job.args["primary_key"])

        cond do
          MapSet.member?(success_pkeys, job_pkey) ->
            acc

          is_map_key(snooze_by_pkey, job_pkey) ->
            %{acc | snooze: [{job, Map.fetch!(snooze_by_pkey, job_pkey)} | acc.snooze]}

          is_map_key(cancel_by_pkey, job_pkey) ->
            %{acc | cancel: [{job, Map.fetch!(cancel_by_pkey, job_pkey)} | acc.cancel]}

          MapSet.member?(error_pkeys, job_pkey) ->
            %{acc | error: [job | acc.error]}

          has_unmapped_errors? ->
            # Can't tell if this job failed or wasn't found; safer to retry
            %{acc | error: [job | acc.error]}

          true ->
            # No errors unaccounted for — record wasn't found by query
            %{acc | discard: [job | acc.discard]}
        end
      end)

    handle_chunk_results(result, actor, authorize?, tenant, trigger, config)
  end

  defp chunk_error_returns(%{changeset: %Ash.Changeset{data: data}} = error, primary_key_fields)
       when not is_nil(data) do
    pkey = data |> Map.take(primary_key_fields) |> stringify_keys()
    [{pkey, AshOban.check_for_oban_return(error)}]
  end

  defp chunk_error_returns(%{errors: errors}, primary_key_fields) when is_list(errors) do
    Enum.flat_map(errors, &chunk_error_returns(&1, primary_key_fields))
  end

  defp chunk_error_returns(_error, _primary_key_fields), do: []

  defp handle_chunk_results(
         %{error: [], discard: [], snooze: [], cancel: []},
         _actor,
         _authorize?,
         _tenant,
         _trigger,
         _config
       ) do
    :ok
  end

  defp handle_chunk_results(result, actor, authorize?, tenant, trigger, config) do
    error_jobs = result.error
    discard_jobs = result.discard

    {final_attempt_jobs, retriable_jobs} =
      Enum.split_with(error_jobs, fn job ->
        job.attempt >= job.max_attempts
      end)

    if final_attempt_jobs != [] do
      handle_chunk_on_error(final_attempt_jobs, actor, authorize?, tenant, trigger, config)
    end

    response = []

    response =
      result.snooze
      |> Enum.group_by(fn {_job, seconds} -> seconds end, fn {job, _seconds} -> job end)
      |> Enum.reduce(response, fn {seconds, jobs}, response ->
        [{:snooze, {seconds, jobs}} | response]
      end)

    response =
      result.cancel
      |> Enum.group_by(fn {_job, reason} -> reason end, fn {job, _reason} -> job end)
      |> Enum.reduce(response, fn {reason, jobs}, response ->
        [{:cancel, {reason, jobs}} | response]
      end)

    response =
      if retriable_jobs != [] do
        [{:error, {:chunk_processing_failed, retriable_jobs}} | response]
      else
        response
      end

    response =
      if discard_jobs != [] do
        [{:discard, {:trigger_no_longer_applies, discard_jobs}} | response]
      else
        response
      end

    response =
      if final_attempt_jobs != [] do
        [{:discard, {:max_attempts_reached, final_attempt_jobs}} | response]
      else
        response
      end

    case response do
      [] -> :ok
      results -> results
    end
  end

  defp handle_chunk_on_error(
         jobs,
         _actor,
         _authorize?,
         _tenant,
         %{on_error: nil} = trigger,
         config
       ) do
    if trigger.log_final_error? || trigger.log_errors? do
      Enum.each(jobs, fn job ->
        Logger.error("""
        Final attempt failed for #{inspect(config.resource)}: \
        #{inspect(job.args["primary_key"])} in chunk trigger #{trigger.name}
        """)
      end)
    end

    :ok
  end

  defp handle_chunk_on_error(jobs, actor, authorize?, tenant, trigger, config) do
    query =
      trigger
      |> query(config)
      |> Ash.Query.do_filter(pkey_filter(jobs, config.primary_key))
      |> Ash.Query.set_context(AshOban.build_query_context(trigger.shared_context))
      |> Ash.Query.set_tenant(tenant)
      |> Ash.Query.for_read(config.read_action, %{},
        authorize?: authorize?,
        actor: actor,
        domain: config.domain
      )

    opts = [
      authorize?: authorize?,
      actor: actor,
      tenant: tenant,
      domain: config.domain,
      context: AshOban.build_context(trigger.shared_context),
      strategy: config.on_error_strategy,
      allow_stream_with: :full_read,
      filter: query(trigger, config).filter,
      stop_on_error?: false,
      return_errors?: true,
      skip_unknown_inputs: [:error],
      notify?: true
    ]

    if config.on_error_type == :update do
      Ash.bulk_update!(query, trigger.on_error, %{error: "chunk processing failed"}, opts)
    else
      Ash.bulk_destroy!(query, trigger.on_error, %{error: "chunk processing failed"}, opts)
    end

    :ok
  rescue
    error ->
      Logger.error("""
      Error handler failed for chunk trigger \
      #{inspect(config.resource)}.#{trigger.name}: \
      #{Exception.format(:error, error, __STACKTRACE__)}
      """)

      :ok
  end

  defp stringify_keys(map) do
    Map.new(map, fn {k, v} -> {to_string(k), v} end)
  end
end
