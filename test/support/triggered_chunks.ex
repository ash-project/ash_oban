# SPDX-FileCopyrightText: 2023 ash_oban contributors <https://github.com/ash-project/ash_oban/graphs/contributors>
#
# SPDX-License-Identifier: MIT

if Code.ensure_loaded?(Oban.Pro.Workers.Chunk) do
  defmodule AshOban.Test.DomainChunks do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      resource AshOban.Test.TriggeredChunks
    end
  end

  # A custom change that demonstrates batch-aware processing:
  # on atomic/bulk paths it inserts all IDs at once rather than one at a time.
  defmodule AshOban.Test.BatchTracker do
    @moduledoc false
    use Ash.Resource.Change

    def change(changeset, _opts, _context) do
      Ash.Changeset.before_action(changeset, fn changeset ->
        record = changeset.data
        agent = Process.get(:batch_tracker_agent)
        if agent, do: Agent.update(agent, &[record.id | &1])
        changeset
      end)
    end

    def atomic(_changeset, _opts, _context), do: {:not_atomic, "tracking in test"}

    def batch_change(changesets, _opts, _context) do
      agent = Process.get(:batch_tracker_agent)

      if agent do
        ids = Enum.map(changesets, fn cs -> cs.data.id end)
        Agent.update(agent, &(ids ++ &1))
      end

      changesets
    end
  end

  # Snoozes flagged records so tests can drive per-record snoozes through the
  # chunk worker's bulk error mapping.
  defmodule AshOban.Test.MaybeSnooze do
    @moduledoc false
    use Ash.Resource.Change

    def change(changeset, _opts, _context) do
      if changeset.data.snooze_me do
        Ash.Changeset.add_error(
          changeset,
          AshOban.Errors.SnoozeJob.exception(snooze_for: 60)
        )
      else
        Ash.Changeset.change_attribute(changeset, :processed, true)
      end
    end

    def atomic(_changeset, _opts, _context), do: {:not_atomic, "snooze decision needs the record"}
  end

  # Runs the function a test puts in the process dictionary while the trigger's action
  # runs, after the chunk worker has read the records.
  defmodule AshOban.Test.DuringChunk do
    @moduledoc false
    use Ash.Resource.Change

    def change(changeset, _opts, _context) do
      case Process.delete(:during_chunk) do
        nil -> :ok
        fun -> fun.()
      end

      changeset
    end

    def atomic(_changeset, _opts, _context), do: {:not_atomic, "runs a test hook"}
  end

  defmodule AshOban.Test.TriggeredChunks do
    @moduledoc """
    A resource for testing chunk-based trigger processing with Oban Pro.
    """
    use Ash.Resource,
      domain: AshOban.Test.DomainChunks,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshOban]

    oban do
      triggers do
        trigger :process do
          action :process
          where expr(processed != true)
          max_attempts 2
          worker_read_action :read
          worker_module_name AshOban.Test.TriggeredChunks.AshOban.Worker.Process
          scheduler_module_name AshOban.Test.TriggeredChunks.AshOban.Scheduler.Process

          chunks do
            size(10)
            timeout 100
          end
        end

        trigger :process_snoozing do
          action :process_maybe_snooze
          where expr(processed != true)
          max_attempts 2
          worker_read_action :read
          worker_module_name AshOban.Test.TriggeredChunks.AshOban.Worker.ProcessSnoozing
          scheduler_module_name AshOban.Test.TriggeredChunks.AshOban.Scheduler.ProcessSnoozing

          chunks do
            size(10)
            timeout 100
          end
        end

        trigger :process_with_on_error do
          action :process_failure
          on_error :mark_errored
          where expr(processed != true and errored != true)
          max_attempts 1
          worker_read_action :read
          worker_module_name AshOban.Test.TriggeredChunks.AshOban.Worker.ProcessWithOnError
          scheduler_module_name AshOban.Test.TriggeredChunks.AshOban.Scheduler.ProcessWithOnError

          chunks do
            size(10)
            timeout 100
          end
        end

        trigger :process_with_destroy_on_error do
          action :process_failure
          on_error :destroy_errored
          where expr(processed != true and errored != true)
          max_attempts 1
          worker_read_action :read
          worker_module_name AshOban.Test.TriggeredChunks.AshOban.Worker.ProcessWithDestroyOnError

          scheduler_module_name AshOban.Test.TriggeredChunks.AshOban.Scheduler.ProcessWithDestroyOnError

          chunks do
            size(10)
            timeout 100
          end
        end

        trigger :process_rechecking_where do
          action :process_with_hook
          where expr(processed != true and errored != true)
          queue :triggered_chunks_process
          max_attempts 1
          worker_read_action :read
          worker_module_name AshOban.Test.TriggeredChunks.AshOban.Worker.ProcessRecheckingWhere

          scheduler_module_name AshOban.Test.TriggeredChunks.AshOban.Scheduler.ProcessRecheckingWhere

          chunks do
            size(10)
            timeout 100
          end
        end
      end
    end

    actions do
      defaults create: [:snooze_me]

      read :read do
        primary? true
        pagination keyset?: true
      end

      update :process do
        require_atomic? false
        change set_attribute(:processed, true)
        change AshOban.Test.BatchTracker
      end

      update :process_maybe_snooze do
        require_atomic? false
        change AshOban.Test.MaybeSnooze
      end

      update :process_failure do
        require_atomic? false

        change after_action(fn _changeset, _record, _context ->
                 {:error, "intentional failure for testing"}
               end)
      end

      update :process_with_hook do
        require_atomic? false
        change AshOban.Test.DuringChunk
        change set_attribute(:processed, true)
      end

      update :mark_errored do
        require_atomic? false
        change set_attribute(:errored, true)
      end

      destroy :destroy_errored do
        require_atomic? false
      end
    end

    ets do
      private? true
    end

    attributes do
      uuid_primary_key :id
      attribute :processed, :boolean, default: false, allow_nil?: false, public?: true
      attribute :errored, :boolean, default: false, allow_nil?: false, public?: true
      attribute :snooze_me, :boolean, default: false, allow_nil?: false, public?: true
      timestamps()
    end
  end
end
