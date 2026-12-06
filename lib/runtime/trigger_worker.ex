# SPDX-FileCopyrightText: 2023 ash_oban contributors <https://github.com/ash-project/ash_oban/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshOban.Runtime.TriggerWorker do
  # The body of the worker modules generated for (non-chunk) triggers by
  # `AshOban.Transformers.DefineSchedulers`. Generated workers call into this with a literal
  # config map of facts derived at compile time; values from the trigger itself are read from
  # the resource at runtime.
  @moduledoc false

  require Logger

  def perform(_job, %{state: state}) when state != :active do
    {:cancel, state}
  end

  def perform(
        %Oban.Job{args: %{"primary_key" => primary_key} = args} = job,
        %{action_type: :action} = config
      ) do
    trigger = trigger(config)

    case AshOban.lookup_actor(
           args["actor"],
           trigger.actor_persister,
           trigger.default_actor,
           %{tenant: args["tenant"], job: job}
         ) do
      {:ok, actor} ->
        authorize? = AshOban.authorize?()

        tenant = args["tenant"]

        AshOban.debug(
          "Trigger #{inspect(config.resource)}.#{trigger.name} triggered for primary key #{inspect(primary_key)}",
          trigger.debug?
        )

        input = build_input(args, trigger.action_input || %{}, trigger.read_metadata)

        config.resource
        |> Ash.ActionInput.for_action(
          trigger.action,
          input,
          authorize?: authorize?,
          actor: actor,
          tenant: tenant,
          context: AshOban.build_context(trigger.shared_context, job),
          domain: config.domain,
          skip_unknown_inputs: Map.keys(input)
        )
        |> Ash.run_action!()

        :ok

      {:error, error} ->
        raise Ash.Error.to_ash_error(error)
    end
  rescue
    error ->
      ash_error = Ash.Error.to_ash_error(error, __STACKTRACE__)

      case AshOban.check_for_oban_return(ash_error) do
        nil -> handle_error(job, ash_error, primary_key, __STACKTRACE__, config)
        result -> result
      end
  end

  def perform(
        %Oban.Job{args: %{"primary_key" => primary_key} = args} = job,
        %{atomic?: true} = config
      ) do
    trigger = trigger(config)

    AshOban.debug(
      "Trigger #{inspect(config.resource)}.#{trigger.name} triggered for primary key #{inspect(primary_key)}",
      trigger.debug?
    )

    case AshOban.lookup_actor(
           args["actor"],
           trigger.actor_persister,
           trigger.default_actor,
           %{tenant: args["tenant"], job: job}
         ) do
      {:ok, actor} ->
        authorize? = AshOban.authorize?()

        tenant = args["tenant"]

        args = action_args(args, trigger)

        query =
          trigger
          |> query(config)
          |> Ash.Query.do_filter(primary_key)
          |> Ash.Query.set_context(AshOban.build_query_context(trigger.shared_context, job))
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
          context: AshOban.build_context(trigger.shared_context, job),
          skip_unknown_inputs: [:metadata],
          strategy: [:atomic, :atomic_batches],
          allow_stream_with: :full_read,
          filter: query(trigger, config).filter,
          return_errors?: true,
          notify?: true
        ]

        input = Map.merge(trigger.action_input || %{}, args)

        if config.action_type == :update do
          Ash.bulk_update!(query, trigger.action, input, opts ++ [return_records?: true])
        else
          Ash.bulk_destroy!(query, trigger.action, input, opts)
        end

        :ok

      {:error, error} ->
        AshOban.debug(
          """
          Record with primary key #{inspect(primary_key)} encountered an error in #{inspect(config.resource)}#{trigger.name}

          Could not lookup actor with #{inspect(args["actor"])}

          #{Exception.format(:error, error, AshOban.stacktrace(error))}
          """,
          trigger.debug?
        )

        raise Ash.Error.to_error_class(error)
    end
  rescue
    error ->
      ash_error = Ash.Error.to_ash_error(error, __STACKTRACE__)

      case AshOban.check_for_oban_return(ash_error) do
        nil -> handle_error(job, ash_error, primary_key, __STACKTRACE__, config)
        result -> result
      end
  end

  def perform(%Oban.Job{args: %{"primary_key" => primary_key} = args} = job, config) do
    trigger = trigger(config)

    AshOban.debug(
      "Trigger #{inspect(config.resource)}.#{trigger.name} triggered for primary key #{inspect(primary_key)}",
      trigger.debug?
    )

    case AshOban.lookup_actor(
           args["actor"],
           trigger.actor_persister,
           trigger.default_actor,
           %{tenant: args["tenant"], job: job}
         ) do
      {:ok, actor} ->
        authorize? = AshOban.authorize?()

        tenant = args["tenant"]

        trigger
        |> query(config)
        |> Ash.Query.do_filter(primary_key)
        |> Ash.Query.set_tenant(tenant)
        |> Ash.Query.set_context(AshOban.build_query_context(trigger.shared_context, job))
        |> Ash.Query.for_read(config.read_action, %{},
          authorize?: authorize?,
          actor: actor,
          domain: config.domain
        )
        |> Ash.read_one()
        |> case do
          {:ok, nil} ->
            no_longer_applies(primary_key, trigger, config)

          {:ok, record} ->
            args = action_args(args, trigger)

            record
            |> Ash.Changeset.new()
            |> Ash.Changeset.set_tenant(tenant)
            |> Ash.Changeset.set_context(AshOban.build_context(trigger.shared_context, job))
            |> Ash.Changeset.for_action(
              trigger.action,
              Map.merge(trigger.action_input || %{}, args),
              authorize?: authorize?,
              actor: actor,
              domain: config.domain,
              skip_unknown_inputs: [:metadata]
            )
            |> get_and_lock(
              config.get_and_lock,
              trigger,
              config,
              %{
                primary_key: primary_key,
                authorize?: authorize?,
                actor: actor,
                tenant: tenant,
                job: job
              }
            )
            |> AshOban.update_or_destroy()
            |> case do
              :ok ->
                :ok

              {:ok, result} ->
                {:ok, result}

              {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} ->
                no_longer_applies(primary_key, trigger, config)

              {:error, %Ash.Error.Invalid{errors: [%AshOban.Errors.TriggerNoLongerApplies{}]}} ->
                no_longer_applies(primary_key, trigger, config)

              {:error, error} ->
                raise Ash.Error.to_error_class(error)
            end
        end

      {:error, error} ->
        AshOban.debug(
          """
          Record with primary key #{inspect(primary_key)} encountered an error in #{inspect(config.resource)}#{trigger.name}

          Could not lookup actor with #{inspect(args["actor"])}

          #{Exception.format(:error, error, AshOban.stacktrace(error))}
          """,
          trigger.debug?
        )

        raise Ash.Error.to_error_class(error)
    end
  rescue
    error ->
      ash_error = Ash.Error.to_ash_error(error, __STACKTRACE__)

      case AshOban.check_for_oban_return(ash_error) do
        nil -> handle_error(job, ash_error, primary_key, __STACKTRACE__, config)
        result -> result
      end
  end

  def handle_error(job, error, primary_key, stacktrace, config) do
    trigger = trigger(config)
    do_handle_error(job, error, primary_key, stacktrace, trigger, config)
  end

  defp do_handle_error(_job, error, primary_key, stacktrace, %{on_error: nil} = trigger, config) do
    case AshOban.check_for_oban_return(error) do
      nil ->
        log_final_error(error, primary_key, trigger, config)
        reraise error, stacktrace

      result ->
        result
    end
  end

  defp do_handle_error(
         %{max_attempts: max_attempts, attempt: attempt},
         error,
         primary_key,
         stacktrace,
         trigger,
         config
       )
       when max_attempts != attempt do
    log_error(error, primary_key, trigger, config)
    reraise error, stacktrace
  end

  defp do_handle_error(
         %{args: args} = job,
         error,
         primary_key,
         _stacktrace,
         trigger,
         %{atomic?: true} = config
       ) do
    AshOban.debug(
      "Trigger #{inspect(config.resource)}.#{trigger.name} triggered for primary key #{inspect(primary_key)}",
      trigger.debug?
    )

    case AshOban.lookup_actor(
           args["actor"],
           trigger.actor_persister,
           trigger.default_actor,
           %{tenant: args["tenant"], job: job}
         ) do
      {:ok, actor} ->
        authorize? = AshOban.authorize?()

        tenant = args["tenant"]

        query =
          trigger
          |> query(config)
          |> Ash.Query.do_filter(primary_key)
          |> Ash.Query.set_context(AshOban.build_query_context(trigger.shared_context, job))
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
          context: AshOban.build_context(trigger.shared_context, job),
          strategy: config.on_error_strategy,
          allow_stream_with: :full_read,
          filter: query(trigger, config).filter,
          return_errors?: true,
          skip_unknown_inputs: [:error],
          notify?: true
        ]

        if config.on_error_type == :update do
          Ash.bulk_update!(
            query,
            trigger.on_error,
            %{error: error},
            opts ++ [return_records?: true]
          )
        else
          Ash.bulk_destroy!(query, trigger.on_error, %{error: error}, opts)
        end

        :ok

      {:error, error} ->
        AshOban.debug(
          """
          Record with primary key #{inspect(primary_key)} encountered an error in error handler #{inspect(config.resource)}#{trigger.name}

          Could not lookup actor with #{inspect(args["actor"])}

          #{Exception.format(:error, error, AshOban.stacktrace(error))}
          """,
          trigger.debug?
        )

        raise Ash.Error.to_error_class(error)
    end
  rescue
    error ->
      ash_error = Ash.Error.to_ash_error(error, __STACKTRACE__)

      case AshOban.check_for_oban_return(ash_error) do
        nil -> reraise ash_error, __STACKTRACE__
        result -> result
      end
  end

  # We look up the record again since we have exited any potential transaction we were in before
  defp do_handle_error(%{args: args} = job, error, primary_key, stacktrace, trigger, config) do
    authorize? = AshOban.authorize?()

    case AshOban.lookup_actor(
           args["actor"],
           trigger.actor_persister,
           trigger.default_actor,
           %{tenant: args["tenant"], job: job}
         ) do
      {:ok, actor} ->
        tenant = args["tenant"]

        trigger
        |> query(config)
        |> Ash.Query.do_filter(primary_key)
        |> Ash.Query.set_context(AshOban.build_query_context(trigger.shared_context, job))
        |> Ash.Query.set_tenant(tenant)
        |> Ash.Query.for_read(config.read_action, %{},
          authorize?: authorize?,
          actor: actor,
          domain: config.domain
        )
        |> Ash.read_one()
        |> case do
          {:error, error} ->
            AshOban.debug(
              """
              Record with primary key #{inspect(primary_key)} encountered an error in #{inspect(config.resource)}#{trigger.name}

              #{Exception.format(:error, error, AshOban.stacktrace(error))}
              """,
              trigger.debug?
            )

            {:error, error}

          {:ok, nil} ->
            no_longer_applies(primary_key, trigger, config)

          {:ok, record} ->
            log_final_error(error, primary_key, trigger, config)

            record
            |> Ash.Changeset.new()
            |> Ash.Changeset.set_tenant(tenant)
            |> Ash.Changeset.set_context(AshOban.build_context(trigger.shared_context, job))
            |> Ash.Changeset.for_action(trigger.on_error, %{error: error},
              authorize?: authorize?,
              actor: actor,
              domain: config.domain,
              skip_unknown_inputs: [:error]
            )
            |> get_and_lock(
              config.on_error_get_and_lock,
              trigger,
              config,
              %{
                primary_key: primary_key,
                authorize?: authorize?,
                actor: actor,
                tenant: tenant,
                job: job
              }
            )
            |> AshOban.update_or_destroy()
            |> case do
              :ok ->
                on_error_fails_job(trigger, error, stacktrace)

              {:ok, _} ->
                on_error_fails_job(trigger, error, stacktrace)

              {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} ->
                no_longer_applies(primary_key, trigger, config)

              {:error, %Ash.Error.Invalid{errors: [%AshOban.Errors.TriggerNoLongerApplies{}]}} ->
                no_longer_applies(primary_key, trigger, config)

              {:error, error} ->
                error = Ash.Error.to_ash_error(error, stacktrace)

                case AshOban.check_for_oban_return(error) do
                  nil ->
                    Logger.error("""
                    Error handler failed for #{inspect(config.resource)}: #{inspect(primary_key)}!!

                    #{Exception.format(:error, error, AshOban.stacktrace(error))}
                    """)

                    reraise error, stacktrace

                  result ->
                    result
                end
            end
        end

      {:error, error} ->
        AshOban.debug(
          """
          Record with primary key #{inspect(primary_key)} encountered an error in #{inspect(config.resource)}#{trigger.name}

          Could not lookup actor with #{inspect(args["actor"])}

          #{Exception.format(:error, error, AshOban.stacktrace(error))}
          """,
          trigger.debug?
        )

        {:error, error}
    end
  end

  def query(config) do
    config
    |> trigger()
    |> query(config)
  end

  defp query(%{where: nil}, config), do: Ash.Query.new(config.resource)
  defp query(%{where: where}, config), do: Ash.Query.do_filter(config.resource, where)

  defp trigger(config) do
    AshOban.Info.oban_trigger(config.resource, config.name)
  end

  defp on_error_fails_job(%{on_error_fails_job?: true}, error, stacktrace) do
    reraise error, stacktrace
  end

  defp on_error_fails_job(_trigger, _error, _stacktrace), do: :ok

  defp no_longer_applies(primary_key, trigger, config) do
    AshOban.debug(
      "Record with primary key #{inspect(primary_key)} no longer applies to trigger #{inspect(config.resource)}#{trigger.name}",
      trigger.debug?
    )

    {:cancel, :trigger_no_longer_applies}
  end

  defp log_error(error, primary_key, %{log_errors?: true} = trigger, config) do
    do_log_error(error, primary_key, trigger, config)
  end

  defp log_error(_error, _primary_key, _trigger, _config), do: :ok

  defp log_final_error(error, primary_key, trigger, config) do
    if trigger.log_errors? || trigger.log_final_error? do
      do_log_error(error, primary_key, trigger, config)
    else
      :ok
    end
  end

  defp do_log_error(error, primary_key, trigger, config) do
    Logger.error("""
    Error occurred for #{inspect(config.resource)}: #{inspect(primary_key)}!

    Error occurred on action: #{trigger.action}.

    #{Exception.format(:error, error, AshOban.stacktrace(error))}
    """)
  end

  defp action_args(args, trigger) do
    if is_nil(trigger.read_metadata) do
      %{}
    else
      %{metadata: args["metadata"]}
    end
    |> Map.merge(args["action_arguments"] || %{})
  end

  defp build_input(args, action_input, read_metadata) do
    primary_key = Map.take(args, ["primary_key"])

    metadata = if is_nil(read_metadata), do: %{}, else: %{metadata: args["metadata"]}

    metadata
    |> Map.merge(args["action_arguments"] || %{})
    |> Map.merge(action_input)
    |> Map.merge(primary_key)
  end

  # Called on the changeset after `for_action`, so the actor and tenant are set.
  #
  # An action that may run atomically checks the trigger's `where` in the update/destroy
  # itself, which fails with `StaleRecord` if the record no longer matches. It has no hooks
  # that run before that statement, so that is the start of the action. Filters added here
  # are carried into an atomic upgrade of the action.
  #
  # For any other action, our initial read of the record is the only check of the `where`.
  # The action's own hooks (e.g. `before_transaction`) may take the record out of it, so it
  # isn't checked again. That read happens outside of any transaction, so when the action
  # runs in one we read the record again by its primary key in a `before_action` hook,
  # locking it (if the data layer can) until the action's transaction ends.
  #
  # The mode is chosen at compile time by `AshOban.Transformers.DefineSchedulers`.
  defp get_and_lock(changeset, :none, _trigger, _config, _job_info) do
    changeset
  end

  defp get_and_lock(changeset, :filter, trigger, config, _job_info) do
    Ash.Changeset.filter(changeset, query(trigger, config).filter)
  end

  defp get_and_lock(
         changeset,
         {:read, lock?},
         trigger,
         config,
         %{
           primary_key: primary_key,
           authorize?: authorize?,
           actor: actor,
           tenant: tenant,
           job: job
         }
       ) do
    Ash.Changeset.before_action(
      changeset,
      fn changeset ->
        read =
          config.resource
          |> Ash.Query.do_filter(primary_key)
          |> Ash.Query.set_tenant(tenant)
          |> Ash.Query.set_context(AshOban.build_query_context(trigger.shared_context, job))
          |> Ash.Query.for_read(config.read_action, %{},
            authorize?: authorize?,
            actor: actor,
            domain: config.domain
          )

        if(lock?, do: Ash.Query.lock(read, :for_update), else: read)
        |> Ash.read_one()
        |> case do
          {:ok, nil} ->
            Ash.Changeset.add_error(
              changeset,
              AshOban.Errors.TriggerNoLongerApplies.exception([])
            )

          {:ok, record} ->
            %{changeset | data: record}

          {:error, error} ->
            Ash.Changeset.add_error(changeset, error)
        end
      end,
      prepend?: true
    )
  end
end
