# SPDX-FileCopyrightText: 2023 ash_oban contributors <https://github.com/ash-project/ash_oban/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshOban do
  require Logger

  defmodule Chunks do
    @moduledoc """
    Configuration for chunk-based batch processing using Oban Pro's ChunkWorker.
    """

    @type t :: %__MODULE__{
            size: pos_integer(),
            timeout: pos_integer(),
            by: [atom()] | nil
          }

    defstruct [:size, :timeout, :by, :__spark_metadata__]
  end

  defmodule Trigger do
    @moduledoc """
    A configured trigger.
    """

    @type t :: %__MODULE__{
            name: atom,
            action: atom,
            read_action: atom,
            queue: atom,
            oban: Oban.name(),
            scheduler_cron: String.t(),
            scheduler_queue: atom,
            lock_for_update?: boolean(),
            action_input: map() | nil,
            max_attempts: pos_integer(),
            worker_module_name: module() | nil,
            scheduler_module_name: module() | nil,
            trigger_once?: boolean(),
            record_limit: pos_integer(),
            extra_args: map() | (map -> map),
            log_final_error?: boolean(),
            log_errors?: boolean(),
            debug?: boolean(),
            actor_persister: module() | :none | nil,
            default_actor: any(),
            max_scheduler_attempts: pos_integer(),
            read_metadata: (Ash.Resource.record() -> map),
            stream_batch_size: pos_integer(),
            stream_with: :keyset | :offset | :full_read,
            scheduler_priority: non_neg_integer(),
            worker_priority: non_neg_integer(),
            where: Ash.Expr.t(),
            scheduler: module | nil,
            state: :active | :paused | :deleted,
            worker: module,
            worker_opts: keyword(),
            backoff: pos_integer() | (map -> pos_integer()) | :exponential,
            timeout: pos_integer() | (map -> pos_integer()) | :infinity,
            __identifier__: atom,
            on_error: atom,
            on_error_fails_job?: boolean(),
            shared_context?: boolean(),
            shared_context: nil | :all | [:ash_oban? | :job],
            use_tenant_from_record?: boolean(),
            chunks: AshOban.Chunks.t() | nil,
            tags: [String.t()]
          }

    defstruct [
      :name,
      :action,
      :read_action,
      :action_input,
      :extra_args,
      :list_tenants,
      :worker_read_action,
      :lock_for_update?,
      :queue,
      :oban,
      :debug?,
      :worker_module_name,
      :scheduler_module_name,
      :read_metadata,
      :scheduler_cron,
      :scheduler_queue,
      :scheduler_priority,
      :worker_priority,
      :actor_persister,
      :default_actor,
      :max_attempts,
      :trigger_once?,
      :stream_batch_size,
      :stream_with,
      :max_scheduler_attempts,
      :record_limit,
      :where,
      :sort,
      :state,
      :scheduler,
      :worker,
      :worker_opts,
      :backoff,
      :timeout,
      :on_error,
      :on_error_fails_job?,
      :log_final_error?,
      :log_errors?,
      :shared_context?,
      :shared_context,
      :use_tenant_from_record?,
      :chunks,
      :tags,
      :__identifier__,
      :__spark_metadata__
    ]

    def transform(%{read_action: read_action, worker_read_action: nil} = trigger) do
      {:ok, %{trigger | worker_read_action: read_action}}
    end

    def transform(other), do: {:ok, other}
  end

  @chunks %Spark.Dsl.Entity{
    name: :chunks,
    target: Chunks,
    schema: [
      size: [
        type: :pos_integer,
        required: true,
        doc: "The number of jobs to collect before processing as a batch."
      ],
      timeout: [
        type: :pos_integer,
        default: 1000,
        doc:
          "The maximum time in milliseconds to wait for more jobs before processing the available batch. Defaults to 1000."
      ],
      by: [
        type: {:list, :atom},
        doc: """
        Additional args key(s) to partition by, in addition to the automatic `:actor`
        partitioning (and `:tenant` for multitenant resources). Must be atom keys
        corresponding to fields present in the job's `args` map.

        For example, to also partition by a `:shard_id` field that you include via
        `extra_args`:

            by [:shard_id]
        """
      ]
    ],
    describe: """
    Configures the trigger to use Oban Pro's ChunkWorker for batch processing.

    Instead of processing one record per job, the ChunkWorker collects jobs into
    batches and delivers them together to a single `Ash.bulk_update/4` or
    `Ash.bulk_destroy/4` call. This enables efficient bulk database operations
    with fewer round-trips and reduced Oban overhead.

    Jobs are automatically partitioned by `:actor` (and `:tenant` for multitenant
    resources), so each batch is guaranteed to share the same actor and tenant context.

    Requires Oban Pro (`config :ash_oban, pro?: true`).
    """,
    examples: [
      """
      chunks do
        size 100
        timeout 5_000
      end
      """,
      """
      # Partition by actor and a custom shard_id field
      chunks do
        size 50
        timeout 2_000
        by [:shard_id]
      end
      """
    ]
  }

  @trigger %Spark.Dsl.Entity{
    name: :trigger,
    target: Trigger,
    args: [:name],
    no_depend_modules: [:actor_persister, :worker_module_name, :scheduler_module_name, :oban],
    identifier: :name,
    imports: [Ash.Expr],
    transform: {Trigger, :transform, []},
    entities: [
      chunks: [@chunks]
    ],
    singleton_entity_keys: [:chunks],
    examples: [
      """
      trigger :process do
        action :process
        where expr(processed != true)
        worker_read_action(:read)
      end
      """
    ],
    schema: [
      name: [
        type: :atom,
        doc: "A unique identifier for this trigger."
      ],
      action_input: [
        type: :map,
        doc:
          "Static inputs to supply to the update/destroy action when it is called. Any metadata produced by `read_metadata` will overwrite these values."
      ],
      extra_args: [
        type: {:or, [:map, {:fun, 1}]},
        doc: """
        Additional arguments to merge into the job's arguments map. Can either be a map or a function that takes the record and returns a map.
        """
      ],
      actor_persister: [
        type: {:or, [{:literal, :none}, {:behaviour, AshOban.ActorPersister}]},
        doc:
          "An `AshOban.ActorPersister` to use to store the actor. Defaults to to the configured `config :ash_oban, :actor_persister`. Set to `:none` to override the configured default."
      ],
      default_actor: [
        type: :any,
        doc: """
        A default actor (literal value) used when no actor is supplied via job args.

        Useful for system-actor flows that don't need an `actor_persister`. Cron-fired schedulers run with this actor, and worker jobs fall back to it when nothing was stored.

        Applied when no actor was supplied to `AshOban.schedule/3` or `AshOban.run_trigger/3`, or when the configured persister resolves the stored actor to `nil`.
        """
      ],
      list_tenants: [
        type:
          {:or,
           [
             {:list, :any},
             {:spark_function_behaviour, AshOban.ListTenants, {AshOban.ListTenants.Function, 0}}
           ]},
        doc: """
        A list of tenants or a function behaviour that returns a list of tenants a trigger should be run for.
        """
      ],
      scheduler_queue: [
        type: :atom,
        doc:
          "The queue to place the scheduler job in. The same queue as job is used by default. See `scheduler_priority` for controlling the scheduler's priority."
      ],
      debug?: [
        type: :boolean,
        default: false,
        doc:
          "If set to `true`, detailed debug logging will be enabled for this trigger. You can also set `config :ash_oban, debug_all_triggers?: true` to enable debug logging for all triggers. If the action has `transaction?: false` this is automatically false."
      ],
      lock_for_update?: [
        type: :boolean,
        default: true,
        doc:
          "If `true`, the record is read again by its primary key and locked for update at the start of the action's transaction, and stays locked until the transaction ends. The action's changes run when its changeset is built, before the transaction starts, so changes that compute values from the record should do so atomically (e.g. with `atomic_update/2`) or in a `before_action` hook. This has no effect on chunk workers, or on actions that may run atomically (`require_atomic? true` or `atomic_upgrade? true`), which check the trigger's `where` and update the record in a single statement (if the data layer supports it). For other actions, the worker's read of the record before the action runs is the only check of the `where`, so the record may change between that read and the action, and the action's own hooks (e.g. `before_transaction`) may take it out of the `where` without the job being cancelled."
      ],
      worker_module_name: [
        type: :module,
        doc: """
        The module name to be used for the generated worker.
        """
      ],
      scheduler_module_name: [
        type: :module,
        doc: """
        The module name to be used for the generated scheduler.
        """
      ],
      scheduler_cron: [
        type: {:or, [:string, {:literal, false}]},
        default: "* * * * *",
        doc: """
        A crontab configuration for when the job should run. Defaults to once per minute (\"* * * * *\"). Use `false` to disable the scheduler entirely.
        """
      ],
      stream_batch_size: [
        type: :pos_integer,
        doc:
          "The batch size to pass when streaming records from using `Ash.stream!/2`. No batch size is passed if none is provided here, so the default is used."
      ],
      stream_with: [
        type: {:one_of, [:keyset, :offset, :full_read]},
        default: :keyset,
        doc: """
        How to stream records when processing the trigger. Defaults to `:keyset`, which is the most efficient and reliable option. Use `:offset` if you need to support databases that don't support keyset pagination (e.g. MySQL). Use `:full_read` if you need to support scenarios where the `where` clause may change between batches (e.g. if it depends on time).
        """
      ],
      queue: [
        type: :atom,
        doc:
          "The queue to place the job in. Defaults to the resources short name plus the name of the trigger."
      ],
      oban: [
        type: :any,
        doc:
          "The name of the Oban instance to insert jobs into. Defaults to the `oban` option in the `oban` section, or `Oban`."
      ],
      record_limit: [
        type: :pos_integer,
        doc:
          "If set, any given run of the scheduler will only ever schedule this many items maximum."
      ],
      log_errors?: [
        type: :boolean,
        default: true,
        doc: "Whether or not to log errors that occur when performing an action."
      ],
      log_final_error?: [
        type: :boolean,
        default: true,
        doc:
          "If true, logs that an error occurred on the final attempt to perform an action even if `log_errors?` is set to false."
      ],
      worker_priority: [
        type: :non_neg_integer,
        doc: "A number from 0 to 3, where 0 is the highest priority and 3 is the lowest.",
        default: 2
      ],
      scheduler_priority: [
        type: :non_neg_integer,
        doc: "A number from 0 to 3, where 0 is the highest priority and 3 is the lowest.",
        default: 3
      ],
      max_scheduler_attempts: [
        type: :pos_integer,
        default: 1,
        doc: "How many times to attempt scheduling of the triggered action."
      ],
      max_attempts: [
        type: :pos_integer,
        default: 1,
        doc: """
        How many times to attempt the job. After all attempts have been exhausted, the scheduler may just reschedule it. Use the `on_error` action to update the record to make the scheduler no longer apply.
        """
      ],
      trigger_once?: [
        type: :boolean,
        default: false,
        doc: """
        If set to `true` `completed` is added to list of states to check for uniqueness.

        If the execution time of the job is very low, it's possible that jobs are executed and
        completed while the scheduler is running. This can lead to jobs being scheduled for resources
        that are already processed by the time the job gets inserted. Adding `completed` to the list of
        states will lead to oban ignoring the job when inserted.

        Only use this if nothing else is writing to the resource attribute that marks it as processsed.
        Because it will not be processed again as long the completed job is still in the db. You also don't
        need this if the job executing puts the record into a state that makes it no longer eligible for scheduling.
        """
      ],
      read_metadata: [
        type: {:fun, 1},
        doc: """
        Takes a record, and returns metadata to be given to the update action as an argument called `metadata`.
        """
      ],
      state: [
        type: {:one_of, [:active, :paused, :deleted]},
        default: :active,
        doc: """
        Describes the state of the cron job. See the getting started guide for more information. The most important thing is that you *do not remove a trigger from a resource if you are using oban pro*.
        """
      ],
      read_action: [
        type: :atom,
        doc: """
        The read action to use when querying records. Defaults to the primary read. This action *must* support keyset pagination.
        """
      ],
      worker_read_action: [
        type: :atom,
        doc: """
        The read action to use when fetching the individual records for the trigger. Defaults to `read_action`. If you customize this, ensure your action handles scenarios where the trigger is no longer relevant.
        """
      ],
      action: [
        type: :atom,
        required: true,
        doc:
          "The action to be triggered. Defaults to the identifier of the resource plus the name of the trigger"
      ],
      where: [
        type: :any,
        doc: "The filter expression to determine if something should be triggered"
      ],
      sort: [
        type: :any,
        doc: "The sort applied to the query that determines if something should be triggered"
      ],
      on_error: [
        type: :atom,
        doc:
          "An update action to call after the last attempt has failed. See the getting started guide for more."
      ],
      on_error_fails_job?: [
        type: :boolean,
        default: false,
        doc: """
        Determines if the oban job will be failed on the last attempt when there is an on_error handler that is called. If there is no on_error, then the action is always marked as failed on the last attempt.
        """
      ],
      shared_context?: [
        type: :boolean,
        doc: """
        Deprecated: Use `shared_context` instead. `shared_context? true` is equivalent to `shared_context :all`.
        """
      ],
      shared_context: [
        type: {:or, [{:in, [:all]}, {:list, {:in, [:ash_oban?, :job]}}]},
        doc: """
        Determines which context keys are placed in shared context instead of regular context.
        Shared context propagates to related actions called via `manage_relationship` and can be passed to other
        action invocations using the context as scope, making it easier to detect AshOban execution in nested actions.

        Valid keys:
        - `:ash_oban?` - the `ash_oban?: true` private flag
        - `:job` - the `ash_oban: %{job: job}` context data

        Use `:all` to share all keys (equivalent to the old `shared_context? true`).

        We recommend `shared_context [:job]` for most use cases.

        This only affects the trigger's action. The reads AshOban does to evaluate the trigger's
        `where`, in the scheduler and in the worker, always share `ash_oban?`, so
        `AshOban.Checks.AshObanInteraction` applies to related data the filter reads.

        If not specified, inherits the global `shared_context` setting from the `oban` section,
        then falls back to `Application.get_env(:ash_oban, :shared_context)`.
        """
      ],
      use_tenant_from_record?: [
        type: :boolean,
        default: false,
        doc: """
        If set to `true`, the tenant will be extracted from each record's tenant attribute
        and used when the worker processes that record. This allows the scheduler to use a
        multitenancy `:allow_global` read action to find records across all tenants, while
        the worker action still runs with the correct tenant context for each individual record.

        If not specified, inherits the global `use_tenant_from_record?` setting from the `oban` section.
        """
      ],
      tags: [
        type: {:list, :string},
        default: [],
        doc: """
        A list of tags to add to the Oban job. Tags are merged with any tags set in `worker_opts`.
        """
      ],
      worker_opts: [
        type: :keyword_list,
        default: [],
        doc: """
        Options to set on the worker.

        ATTENTION: this may overwrite options set by ash_oban, make sure you know what you are doing.

        See [Oban.Worker](https://hexdocs.pm/oban/Oban.Worker.html#module-defining-workers) for options
        and [Oban.Pro.Worker](https://oban.pro/docs/pro/Oban.Pro.Worker.html) for oban pro
        """
      ],
      backoff: [
        type: {:or, [:pos_integer, {:fun, 1}, {:literal, :exponential}]},
        default: :exponential,
        doc: """
        Configure after how much time job should (in seconds) be retried in case of error if more retries available.
        Can be a number of seconds or a function that takes the job and returns a number of seconds.
        Will not be executed if default max_attempts value of 1 will be used.

        See [Oban.Worker](https://hexdocs.pm/oban/Oban.Worker.html#module-customizing-backoff) for more about backoff.

          backoff 10
          backoff fn _job -> 10 end
          backoff fn %Oban.Job{attempt: attempt} -> 10 * attempt end
          backoff fn %Oban.Job{attempt: attempt, unsaved_error: unsaved_error} ->
            %{kind: _, reason: reason, stacktrace: _} = unsaved_error

            case reason do
              %MyApp.ApiError{status: 429} -> 300
              _ -> trunc(:math.pow(attempt, 4))
            end
          end
        """
      ],
      timeout: [
        type: {:or, [:pos_integer, {:fun, 1}, {:literal, :infinity}]},
        default: :infinity,
        doc: """
        Configure timeout for the job in milliseconds.

        See [Oban.Worker timeout](https://hexdocs.pm/oban/Oban.Worker.html#module-customizing-timeout) for more about timeout.

          timeout 30_000
          timeout fn _job -> :timer.seconds(30) end
        """
      ]
    ]
  }

  defmodule Schedule do
    @moduledoc """
    A configured scheduled action.
    """

    @type t :: %__MODULE__{
            name: atom,
            action: atom,
            cron: String.t(),
            action_input: map() | nil,
            list_tenants: term(),
            worker: module(),
            worker_module_name: module() | nil,
            max_attempts: non_neg_integer(),
            queue: atom,
            oban: Oban.name(),
            debug?: boolean,
            actor_persister: module() | :none | nil,
            default_actor: any(),
            state: :active | :paused | :deleted,
            priority: non_neg_integer(),
            shared_context?: boolean(),
            shared_context: :all | [:ash_oban? | :job],
            tags: [String.t()],
            worker_opts: keyword()
          }

    defstruct [
      :name,
      :action,
      :cron,
      :debug,
      :priority,
      :actor_persister,
      :default_actor,
      :worker_module_name,
      :action_input,
      :list_tenants,
      :max_attempts,
      :queue,
      :oban,
      :worker,
      :debug?,
      :state,
      :shared_context?,
      :shared_context,
      :tags,
      :worker_opts,
      :__identifier__,
      :__spark_metadata__
    ]
  end

  @schedule %Spark.Dsl.Entity{
    name: :schedule,
    target: Schedule,
    args: [:name, :cron],
    no_depend_modules: [:actor_persister, :worker_module_name, :oban],
    identifier: :name,
    schema: [
      name: [
        type: :atom,
        doc: "A unique identifier for this scheduled action."
      ],
      cron: [
        type: :string,
        doc: "The schedule in crontab notation"
      ],
      action_input: [
        type: :map,
        doc: "Inputs to supply to the action when it is called."
      ],
      list_tenants: [
        type:
          {:or,
           [
             {:list, :any},
             {:spark_function_behaviour, AshOban.ListTenants, {AshOban.ListTenants.Function, 0}}
           ]},
        doc: """
        A list of tenants or a function behaviour that returns a list of tenants this scheduled action should be run for.
        The action will be called once for each tenant. Falls back to the global `list_tenants` setting in the `oban` section if not set.
        """
      ],
      action: [
        type: :atom,
        doc: "The generic or create action to call when the schedule is triggered."
      ],
      actor_persister: [
        type: {:or, [{:literal, :none}, {:behaviour, AshOban.ActorPersister}]},
        doc:
          "An `AshOban.ActorPersister` to use to store the actor. Defaults to to the configured `config :ash_oban, :actor_persister`. Set to `:none` to override the configured default."
      ],
      default_actor: [
        type: :any,
        doc: """
        A default actor (literal value) used when no actor is supplied via job args. Useful for system-actor flows that don't need an `actor_persister`.

        Applied when no actor was supplied to `AshOban.schedule/3`, or when the configured persister resolves the stored actor to `nil`.
        """
      ],
      worker_module_name: [
        type: :module,
        doc: """
        The module name to be used for the generated worker.
        """
      ],
      queue: [
        type: :atom,
        doc:
          "The queue to place the job in. Defaults to the resources short name plus the name of the scheduled action (not the action name)."
      ],
      oban: [
        type: :any,
        doc:
          "The name of the Oban instance to insert jobs into. Defaults to the `oban` option in the `oban` section, or `Oban`."
      ],
      state: [
        type: {:one_of, [:active, :paused, :deleted]},
        default: :active,
        doc: """
        Describes the state of the cron job. See the getting started guide for more information. The most important thing is that you *do not remove a scheduled action from a resource if you are using oban pro*.
        """
      ],
      max_attempts: [
        type: :pos_integer,
        default: 1,
        doc: """
        How many times to attempt the job. The action will receive a `last_oban_attempt?` argument on the last attempt, and you should handle errors accordingly.
        """
      ],
      priority: [
        type: :non_neg_integer,
        doc: "A number from 0 to 3, where 0 is the highest priority and 3 is the lowest.",
        default: 3
      ],
      tags: [
        type: {:list, :string},
        default: [],
        doc: """
        A list of tags to add to the Oban job. Tags are merged with any tags set in `worker_opts`.
        """
      ],
      worker_opts: [
        type: :keyword_list,
        default: [],
        doc: """
        Options to set on the worker.

        ATTENTION: this may overwrite options set by ash_oban, make sure you know what you are doing.

        See [Oban.Worker](https://hexdocs.pm/oban/Oban.Worker.html#module-defining-workers) for options
        and [Oban.Pro.Worker](https://oban.pro/docs/pro/Oban.Pro.Worker.html) for oban pro
        """
      ],
      debug?: [
        type: :boolean,
        default: false,
        doc:
          "If set to `true`, detailed debug logging will be enabled for this trigger. You can also set `config :ash_oban, debug_all_triggers?: true` to enable debug logging for all triggers."
      ],
      shared_context?: [
        type: :boolean,
        doc: """
        Deprecated: Use `shared_context` instead. `shared_context? true` is equivalent to `shared_context :all`.
        """
      ],
      shared_context: [
        type: {:or, [{:in, [nil, :all]}, {:list, {:in, [:ash_oban?, :job]}}]},
        doc: """
        Determines which context keys are placed in shared context instead of regular context.
        See the trigger-level `shared_context` option for details.
        If not specified, inherits the global `shared_context` setting from the `oban` section,
        then falls back to `Application.get_env(:ash_oban, :shared_context)`.
        """
      ]
    ]
  }

  @scheduled_actions %Spark.Dsl.Section{
    name: :scheduled_actions,
    entities: [@schedule],
    describe: """
    A section for configured scheduled actions. Supports generic and create actions.
    """,
    examples: [
      """
      scheduled_actions do
        schedule :import, "0 */6 * * *", action: :import
      end
      """
    ]
  }

  @triggers %Spark.Dsl.Section{
    name: :triggers,
    entities: [@trigger],
    examples: [
      """
      triggers do
        trigger :process do
          action :process
          where expr(processed != true)
          worker_read_action(:read)
        end
      end
      """
    ]
  }

  @oban %Spark.Dsl.Section{
    name: :oban,
    no_depend_modules: [:domain, :oban],
    examples: [
      """
      oban do
        triggers do
          trigger :process do
            action :process
            where expr(processed != true)
            worker_read_action(:read)
          end
        end
      end
      """
    ],
    schema: [
      domain: [
        type: {:behaviour, Ash.Domain},
        doc:
          "The Domain to use when calling actions on this resource. Defaults to the resource's domain."
      ],
      oban: [
        type: :any,
        default: Oban,
        doc:
          "The name of the Oban instance to insert jobs into for triggers and scheduled actions on this resource. Can be overridden per trigger or scheduled action."
      ],
      list_tenants: [
        type:
          {:or,
           [
             {:list, :any},
             {:spark_function_behaviour, AshOban.ListTenants, {AshOban.ListTenants.Function, 0}}
           ]},
        default: [nil],
        doc: """
        A list of tenants or a function behaviour that returns a list of tenants a trigger should be run for. Can be overwritten on the trigger level.
        """
      ],
      shared_context?: [
        type: :boolean,
        default: false,
        doc: """
        Deprecated: Use `shared_context` instead. `shared_context? true` is equivalent to `shared_context :all`.
        """
      ],
      shared_context: [
        type: {:or, [{:in, [:all]}, {:list, {:in, [:ash_oban?, :job]}}]},
        doc: """
        Determines which context keys are placed in shared context instead of regular context.
        Shared context propagates to related actions called via `manage_relationship` and can be passed to other
        action invocations using the context as scope, making it easier to detect AshOban execution in nested actions.

        Valid keys:
        - `:ash_oban?` - the `ash_oban?: true` private flag
        - `:job` - the `ash_oban: %{job: job}` context data

        Use `:all` to share all keys (equivalent to the old `shared_context? true`).

        We recommend `shared_context [:job]` for most use cases.

        This only affects triggers' actions. The reads AshOban does to evaluate a trigger's `where`
        always share `ash_oban?`, so `AshOban.Checks.AshObanInteraction` applies to related data
        the filter reads.

        Can be overridden per trigger or scheduled action.

        If not specified at any level, falls back to `Application.get_env(:ash_oban, :shared_context)`.
        """
      ],
      use_tenant_from_record?: [
        type: :boolean,
        default: false,
        doc: """
        Default value for `use_tenant_from_record?` for all triggers in this resource.
        When set to `true`, tenants will be extracted from each record's tenant attribute
        and used when workers process those records. This allows schedulers to use
        multitenancy `:allow_global` read actions to find records across all tenants,
        while worker actions still run with the correct tenant context for each record.

        Can be overridden per trigger.
        """
      ]
    ],
    sections: [@triggers, @scheduled_actions]
  }

  @sections [@oban]

  @moduledoc """
  Tools for working with AshOban triggers.

  ## Module Names

  Each trigger and scheduled action must have a defined module
  name, otherwise changing the name of the trigger will lead to
  "dangling" jobs. Because Oban uses the module name to determine
  which code should execute when a job runs, changing the module name
  associated with a trigger will cause those jobs to fail and be lost
  if their worker's module name was configured. By configuring the module
  name explicitly, renaming the resource or the trigger will not cause
  an issue.

  This was an oversight in the initial design of AshOban triggers and
  scheduled actions, and in the future the module names will be required
  to ensure that this does not happen.

  Use `mix ash_oban.set_default_module_names` to set the module names to
  their appropriate default values.
  """

  use Spark.Dsl.Extension,
    sections: @sections,
    imports: [AshOban.Changes.BuiltinChanges],
    verifiers: [
      AshOban.Verifiers.VerifyModuleNames,
      AshOban.Verifiers.VerifyUseTenantFromRecord,
      AshOban.Verifiers.VerifyChunks
    ],
    transformers: [
      AshOban.Transformers.SetDefaults,
      AshOban.Transformers.DefineSchedulers,
      AshOban.Transformers.DefineActionWorkers,
      AshOban.Transformers.DefineSignalWorkers
    ]

  @doc """
  Builds the context map for an AshOban operation based on the `shared_context` configuration.

  `shared_context` can be `:all`, a list of keys (`:ash_oban?`, `:job`), or `nil`/`false`.
  When a key is in the shared context list, it is placed under the `:shared` key in the context map,
  which propagates to related actions called via `manage_relationship`.
  """
  @spec build_context(:all | [atom()] | nil | false, Oban.Job.t() | nil) :: map()
  def build_context(shared_context, job \\ nil) do
    shared_keys = normalize_shared_context(shared_context)

    {shared, regular} =
      if :ash_oban? in shared_keys do
        {%{private: %{ash_oban?: true}}, %{}}
      else
        {%{}, %{private: %{ash_oban?: true}}}
      end

    {shared, regular} =
      if job do
        if :job in shared_keys do
          {Map.put(shared, :ash_oban, %{job: job}), regular}
        else
          {shared, Map.put(regular, :ash_oban, %{job: job})}
        end
      else
        {shared, regular}
      end

    if shared == %{} do
      regular
    else
      Map.put(regular, :shared, shared)
    end
  end

  @doc """
  Builds the context for the queries AshOban runs to evaluate a trigger: the
  scheduler's query, and the worker's read of the record before acting on it.

  The `ash_oban?` flag is always shared here.
  """
  @spec build_query_context(:all | [atom()] | nil | false, Oban.Job.t() | nil) :: map()
  def build_query_context(shared_context, job \\ nil) do
    build_context(Enum.uniq([:ash_oban? | normalize_shared_context(shared_context)]), job)
  end

  defp normalize_shared_context(:all), do: [:ash_oban?, :job]
  defp normalize_shared_context(list) when is_list(list), do: list
  defp normalize_shared_context(_), do: []

  @type triggerable :: Ash.Resource.t() | {Ash.Resource.t(), atom()} | Ash.Domain.t() | atom()
  @type result :: %{
          discard: non_neg_integer(),
          cancelled: non_neg_integer(),
          success: non_neg_integer(),
          failure: non_neg_integer(),
          snoozed: non_neg_integer(),
          queues_not_drained: list(atom)
        }

  @doc """
  Schedules all relevant jobs for the provided trigger or scheduled action

  ## Options

  - `:actor` - the actor to set on the job. Requires configuring an actor persister.
  - `:action_arguments` - additional arguments to merge into the action invocation's arguments map.
     affects the uniqueness checks for the job. This only affects scheduled actions.
  """
  def schedule(resource, trigger, opts \\ []) do
    case trigger do
      %AshOban.Trigger{} ->
        trigger

      %AshOban.Schedule{} ->
        trigger

      name when is_atom(name) ->
        AshOban.Info.oban_trigger(resource, name) ||
          AshOban.Info.oban_scheduled_action(resource, name)
    end
    |> case do
      %AshOban.Schedule{worker: worker} = schedule ->
        %{
          action_arguments: opts[:action_arguments] || %{}
        }
        |> store_actor(opts[:actor], schedule.actor_persister)
        |> worker.new()
        |> then(&Oban.insert!(schedule.oban, &1))

      %AshOban.Trigger{scheduler: scheduler} = trigger ->
        %{}
        |> store_actor(opts[:actor], trigger.actor_persister)
        |> scheduler.new()
        |> then(&Oban.insert!(trigger.oban, &1))

      _ ->
        raise ArgumentError, "Invalid trigger or scheduled action: #{inspect(trigger)}"
    end
  end

  @spec authorize? :: boolean
  def authorize? do
    Application.get_env(:ash_oban, :authorize?, true)
  end

  @spec store_actor(
          args :: map,
          actor :: any,
          actor_persister :: module() | :none | nil
        ) :: any
  def store_actor(args, actor, actor_persister \\ nil)

  def store_actor(args, nil, _actor_persister) do
    args
  end

  def store_actor(args, actor, actor_persister) do
    case actor_persister || Application.get_env(:ash_oban, :actor_persister) do
      :none ->
        args

      nil ->
        args

      persister ->
        Map.put(args, "actor", persister.store(actor))
    end
  end

  @doc """
  Looks up the actor stored in a job's arguments with an `AshOban.ActorPersister`.

  Falls back to the configured `config :ash_oban, :actor_persister` when `actor_persister` is
  `nil`, and to `default_actor` when there is no persister or it resolves the actor to `nil`.

  `context` is passed to the persister's `c:AshOban.ActorPersister.lookup/2` when it exports
  one. Pass the `:tenant` the job runs in and the `:job` itself; missing keys are `nil`.
  """
  @spec lookup_actor(
          actor_json :: any,
          actor_persister :: module() | :none | nil,
          default_actor :: any,
          context :: map()
        ) :: {:ok, any} | {:error, Ash.Error.t()}
  def lookup_actor(actor_json, actor_persister \\ nil, default_actor \\ nil, context \\ %{}) do
    persister = actor_persister || Application.get_env(:ash_oban, :actor_persister)

    with persister when persister not in [nil, :none] <- persister,
         {:ok, actor} when not is_nil(actor) <- persister_lookup(persister, actor_json, context) do
      {:ok, actor}
    else
      {:error, _} = error -> error
      _ -> {:ok, default_actor}
    end
  end

  defp persister_lookup(persister, actor_json, context) do
    # `function_exported?/3` is false for a module that isn't loaded yet, which would skip
    # `lookup/2` on the first job in interactive mode.
    if Code.ensure_loaded?(persister) and function_exported?(persister, :lookup, 2) do
      persister.lookup(actor_json, Map.merge(%{tenant: nil, job: nil}, context))
    else
      persister.lookup(actor_json)
    end
  end

  @doc """
  Runs a specific trigger for the record provided.

  ## Options

  Options are passed through to `build_trigger/3` check its documentation
  for the possible values
  """
  def run_trigger(%resource{} = record, trigger, opts \\ []) do
    trigger = resolve_trigger(resource, trigger)
    Oban.insert!(trigger.oban, build_trigger(record, trigger, opts))
  end

  @doc """
  Runs a specific trigger for the records provided.

  ## Options

  Options are passed through to `build_trigger/3` check its documentation
  for the possible values
  """
  def run_triggers(records, trigger, opts \\ []) do
    case Enum.to_list(records) do
      [] ->
        []

      [%resource{} | _] = records ->
        trigger = resolve_trigger(resource, trigger)
        jobs = Enum.map(records, &build_trigger(&1, trigger, opts))

        if AshOban.Info.pro?() do
          Oban.insert_all(trigger.oban, jobs)
        else
          Enum.map(jobs, &Oban.insert!(trigger.oban, &1))
        end
    end
  end

  defp resolve_trigger(_resource, %AshOban.Trigger{} = trigger), do: trigger

  defp resolve_trigger(resource, name) when is_atom(name),
    do: AshOban.Info.oban_trigger(resource, name)

  @doc """
  Builds a specific trigger for the record provided, but does not insert it into the database.

  ## Options

  - `:scope` - a scope to extract actor, tenant, and context from. See `Ash.Scope.to_opts/2`.
  - `:actor` - the actor to set on the job. Requires configuring an actor persister.
  - `:tenant` - the tenant to set on the job.
  - `:action_arguments` - additional arguments to merge into the action invocation's arguments map.
     affects the uniqueness checks for the job.
  - `:args` - additional arguments to merge into the job's arguments map.
     the action will not use these arguments, it can only be used to affect the job uniqueness checks.
     you likely are looking for the `:action_arguments` job.

  All other options are passed through to `c:Oban.Worker.new/2`
  """
  def build_trigger(%resource{} = record, trigger, opts \\ []) do
    {scope, opts} = Keyword.pop(opts, :scope)

    opts =
      if scope do
        Ash.Scope.to_opts(scope, opts)
      else
        opts
      end

    {opts, oban_job_opts} =
      Keyword.split(opts, [
        :actor,
        :tenant,
        :args,
        :action_arguments,
        :authorize?,
        :context,
        :tracer
      ])

    trigger = resolve_trigger(resource, trigger)

    primary_key = Ash.Resource.Info.primary_key(resource)

    tenant =
      if opts[:tenant] do
        opts[:tenant]
      else
        if trigger.use_tenant_from_record? do
          tenant_attribute = Ash.Resource.Info.multitenancy_attribute(resource)

          if tenant_attribute do
            case Map.get(record, tenant_attribute) do
              %Ash.NotLoaded{} ->
                nil

              %Ash.ForbiddenField{} ->
                nil

              tenant ->
                {m, f, a} = Ash.Resource.Info.multitenancy_tenant_from_attribute(resource)
                apply(m, f, [tenant | a])
            end
          end
        end
      end

    metadata =
      case trigger do
        %{read_metadata: read_metadata} when is_function(read_metadata) ->
          read_metadata.(record)

        _ ->
          %{}
      end

    extra_args =
      case trigger.extra_args do
        nil ->
          %{}

        fun when is_function(fun) ->
          fun.(record)

        args ->
          args
      end

    %{
      primary_key: validate_primary_key(Map.take(record, primary_key), resource),
      metadata: metadata,
      action_arguments: opts[:action_arguments] || %{},
      tenant: tenant
    }
    |> AshOban.store_actor(opts[:actor], trigger.actor_persister)
    |> then(&Map.merge(remove_reserved_args(extra_args), &1))
    |> then(&Map.merge(remove_reserved_args(opts[:args] || %{}), &1))
    |> trigger.worker.new(oban_job_opts)
  end

  @reserved_arg_keys ["primary_key", "metadata", "action_arguments", "tenant", "actor"]

  defp remove_reserved_args(args) do
    Map.reject(args, fn {key, _value} -> to_string(key) in @reserved_arg_keys end)
  end

  defp validate_primary_key(map, resource) do
    Enum.each(map, fn {key, value} ->
      case value do
        %Ash.NotLoaded{} = value ->
          raise "Invalid value provided for #{inspect(resource)} primary key #{key}: #{value}"

        %Ash.ForbiddenField{} = value ->
          raise "Invalid value provided for #{inspect(resource)} primary key #{key}: #{value}"

        _ ->
          :ok
      end
    end)

    map
  end

  @config_schema [
    require?: [
      type: :boolean,
      default: true,
      doc: """
      Whether to require queues and plugins to be defined in your oban config. This can be helpful to
      allow the ability to split queues between nodes. See https://hexdocs.pm/oban/splitting-queues.html
      """
    ]
  ]

  @oban_service_keys [:cron, :pruner, :lifeline, :reindexer]

  # Oban 2.24 / Oban Pro 1.18 moved the plugin modules
  @cron_plugins [Oban.Plugins.Cron, Oban.Cron, Oban.Pro.Plugins.DynamicCron, Oban.Pro.Cron]
  @pro_cron_plugins [Oban.Pro.Plugins.DynamicCron, Oban.Pro.Cron]
  @pro_queues_plugins [Oban.Pro.Plugins.DynamicQueues, Oban.Pro.Queues]
  @pro_engines [Oban.Pro.Engines.Smart, Oban.Pro.Engine]

  @doc """
  Alters your oban configuration to include the required AshOban configuration.

  # Options

  #{Spark.Options.docs(@config_schema)}
  """
  def config(domains, base, opts \\ []) do
    opts = Spark.Options.validate!(opts, @config_schema)

    # Test modes remove plugins after normalization, but AshOban still needs to extend Cron config.
    normalized_plugins =
      base
      |> Keyword.delete(:testing)
      |> Oban.Config.new()
      |> Map.fetch!(:plugins)

    base =
      case {Keyword.get(base, :plugins, []), normalized_plugins} do
        {false, _normalized_plugins} ->
          base
          |> Keyword.put(:peer, false)
          |> Keyword.put(:plugins, [])
          |> Keyword.drop(@oban_service_keys)

        {[_ | _] = plugins, _normalized_plugins} ->
          normalized =
            Enum.map(plugins, fn item ->
              if is_atom(item), do: {item, []}, else: item
            end)

          Keyword.put(base, :plugins, normalized)

        {_plugins, [_ | _]} ->
          # A top-level service (e.g. `cron: [...]`) is active, so don't disable peer leadership.
          Keyword.put(base, :plugins, [])

        _ ->
          base
          |> Keyword.put(:peer, false)
          |> Keyword.put(:plugins, [])
      end

    cron_plugin = cron_target(base, normalized_plugins)
    cron_pro? = match?({plugin, _opts} when plugin in @pro_cron_plugins, cron_plugin)

    dynamic_queues = find_plugin(normalized_plugins, @pro_queues_plugins)
    queues_pro? = match?({plugin, _opts} when plugin in @pro_queues_plugins, dynamic_queues)

    if (cron_pro? || queues_pro?) && base[:engine] not in @pro_engines do
      raise """
      Expected oban engine to be one of #{inspect(@pro_engines)}, but got #{inspect(base[:engine])}.
      This expectation is because you're using at least one Oban.Pro plugin`.
      """
    end

    resources =
      domains
      |> List.wrap()
      |> Enum.flat_map(&Ash.Domain.Info.resources/1)
      |> Enum.uniq()

    oban = Keyword.get(base, :name, Oban)

    if opts[:require?] do
      require_signal_queues!(resources, base, dynamic_queues)
    end

    resources_and_triggers =
      resources
      |> Enum.flat_map(fn resource ->
        resource
        |> AshOban.Info.oban_triggers_and_scheduled_actions()
        |> Enum.filter(&(&1.oban == oban))
        |> tap(fn triggers ->
          if opts[:require?] do
            Enum.each(triggers, &require_queues!(resource, base, dynamic_queues, &1))
          end
        end)
        |> Enum.filter(fn
          %{scheduler_cron: scheduler_cron} ->
            scheduler_cron

          _ ->
            true
        end)
        |> Enum.map(&{resource, &1})
      end)

    case resources_and_triggers do
      [] ->
        base

      _ ->
        if opts[:require?] do
          require_cron!(base, cron_plugin)
        end

        cron_opts =
          case cron_plugin do
            {_plugin, opts} -> opts
            _not_configured -> []
          end

        if cron_pro? && cron_opts[:sync_mode] != :automatic do
          IO.warn("""
          The crontab `sync_mode` should be set to `:automatic`. Without this set,
          removing a trigger from your resource would cause a dangling cron job to
          exist in the database. If you don't set this, you *must* ensure that you
          *do not* remove triggers from your resource that have a `scheduler_cron`
          configured (which defaults to `* * * * *`), without first setting their
          `state` to `:deleted`, and deploying that change. After that deploy, you
          can then safely remove the trigger. i.e

              trigger do
                ...
                state :deleted
              end
          """)
        end

        is_pro_version? = AshOban.Info.pro?()

        new_entries =
          Enum.map(resources_and_triggers, fn {_resource, trigger} ->
            cron_tuple(trigger, is_pro_version?, cron_pro?)
          end)

        add_jobs(base, cron_plugin, new_entries)
    end
  end

  defp find_plugin(plugins, candidates) do
    Enum.find(plugins, fn
      {plugin, _opts} -> plugin in candidates
      _ -> false
    end)
  end

  defp cron_target(base, normalized_plugins) do
    case find_plugin(normalized_plugins, @cron_plugins) do
      {plugin, opts} -> {plugin, opts}
      nil -> if base[:cron] == false, do: false, else: nil
    end
  end

  defp cron_tuple(trigger, is_pro_version?, pro_cron_plugin?) do
    job_opts = trigger_state_opts(is_pro_version?, pro_cron_plugin?, trigger)

    case trigger do
      %{scheduler_cron: scheduler_cron} ->
        {scheduler_cron, trigger.scheduler, job_opts}

      %{cron: cron} ->
        {cron, trigger.worker, job_opts}
    end
  end

  defp add_jobs(config, {_plugin, _opts}, new_entries) do
    case Keyword.get(config, :cron) do
      cron when cron in [nil, false] ->
        Keyword.update!(config, :plugins, fn plugins ->
          Enum.map(plugins, fn
            {plugin, plugin_opts} when plugin in @cron_plugins ->
              {plugin, put_crontab(plugin_opts, new_entries)}

            other ->
              other
          end)
        end)

      _cron ->
        Keyword.update!(config, :cron, &put_crontab(&1, new_entries))
    end
  end

  defp add_jobs(_config, false, _new_entries) do
    raise """
    Cannot add cron jobs because cron has been explicitly disabled (`cron: false`), but at
    least one trigger requires scheduling. Configure cron via the top-level `:cron` key, or
    a cron plugin in `:plugins`, or remove the `scheduler_cron` from the affected triggers.
    """
  end

  defp add_jobs(config, nil, _new_entries) do
    # Do nothing
    # Nothing configured and `require?: false` skipped `require_cron!/2`.
    config
  end

  defp put_crontab(opts, new_entries) when is_list(opts) do
    reversed = Enum.reverse(new_entries)
    Keyword.update(opts, :crontab, reversed, &(reversed ++ &1))
  end

  defp put_crontab(module, new_entries) when is_atom(module) do
    {module, put_crontab([], new_entries)}
  end

  defp put_crontab({module, opts}, new_entries) when is_atom(module) and is_list(opts) do
    {module, put_crontab(opts, new_entries)}
  end

  defp trigger_state_opts(true, true = _pro_cron_plugin?, %{state: :active}), do: [paused: false]
  defp trigger_state_opts(true, _pro_cron_plugin?, %{state: :paused}), do: [paused: true]
  defp trigger_state_opts(true, _pro_cron_plugin?, %{state: :deleted}), do: [delete: true]

  defp trigger_state_opts(false = _is_pro_version?, _pro_cron_plugin?, %{state: state})
       when state in [:paused, :deleted] do
    raise "The `state` option on triggers and scheduled actions is only supported when using Oban Pro. Ignoring state #{inspect(state)}"
  end

  defp trigger_state_opts(_is_pro_version?, _pro_cron_plugin?, _trigger), do: []

  defp require_queues!(resource, base, dynamic_queues, trigger) do
    queues = target_queues(base, dynamic_queues)

    assert_queue!(queues, trigger.queue, resource, trigger.name)
    assert_scheduler_queue!(queues, trigger, resource)
  end

  defp require_signal_queues!(resources, base, dynamic_queues) do
    oban = Keyword.get(base, :name, Oban)

    listeners =
      for resource <- resources,
          %{delivery: {AshOban.Signals, opts}} = listener <-
            Ash.Resource.Info.signal_listeners(resource),
          opts = AshOban.Signals.options!(opts),
          opts[:oban] == oban,
          do: {resource, listener, opts[:queue]}

    if listeners != [] do
      queues = target_queues(base, dynamic_queues)

      for {resource, listener, queue} <- listeners, !queues[queue] do
        raise """
        Must configure the queue `:#{queue}`, required for
        the signal listener `:#{listener.name}` on #{inspect(resource)}
        """
      end
    end
  end

  defp target_queues(base, {plugin, opts}) do
    if base[:queues] not in [nil, false, {plugin, opts}] do
      raise "Must configure the queue through #{inspect(plugin)} plugin when Oban Pro is used"
    end

    if is_list(opts[:queues]), do: opts[:queues], else: []
  end

  defp target_queues(base, nil), do: base[:queues] || []

  defp assert_queue!(queues, queue_name, resource, trigger_name) do
    unless queues[queue_name] do
      raise """
      Must configure the queue `:#{queue_name}`, required for
      the trigger `:#{trigger_name}` on #{inspect(resource)}
      """
    end
  end

  defp assert_scheduler_queue!(queues, trigger, resource) do
    if Map.has_key?(trigger, :scheduler_queue) do
      unless queues[trigger.scheduler_queue] do
        raise """
        Must configure the queue `:#{trigger.scheduler_queue}`, required for
        the scheduler of the trigger `:#{trigger.name}` on #{inspect(resource)}
        """
      end
    end
  end

  defp require_cron!(_config, {_plugin, _opts}), do: :ok

  defp require_cron!(config, _cron_plugin) do
    raise """
    Must configure cron, either via the top-level `:cron` key or a cron plugin in `:plugins`.

    See oban's documentation for more. AshOban will
    add cron jobs to the configuration, but will not
    add the basic configuration for you.

    Configuration received:

    #{inspect(config)}

    Example:

    #{inspect(Keyword.put(config, :cron, crontab: []))}
    """
  end

  @doc """
  Checks if an error represents a snooze or cancel instruction for the Oban job.

  Returns `{:snooze, seconds}`, `{:cancel, reason}`, or `nil`.
  """
  def check_for_oban_return(%AshOban.Errors.SnoozeJob{snooze_for: snooze_for}) do
    {:snooze, snooze_for}
  end

  def check_for_oban_return(%AshOban.Errors.CancelJob{reason: reason}) do
    {:cancel, reason}
  end

  def check_for_oban_return([error]) do
    check_for_oban_return(error)
  end

  def check_for_oban_return(%{errors: errors}) do
    check_for_oban_return(errors)
  end

  def check_for_oban_return(_), do: nil

  @doc false
  def update_or_destroy(changeset) do
    if changeset.action.type == :update do
      Ash.update(changeset)
    else
      Ash.destroy(changeset)
    end
  end

  @doc false
  def debug(message, true) do
    Logger.debug(message)
  end

  def debug(message, false) do
    if Application.get_env(:ash_oban, :debug_all_triggers?) do
      Logger.debug(message)
    else
      :ok
    end
  end

  def stacktrace(%{stacktrace: %{stacktrace: stacktrace}}) when not is_nil(stacktrace) do
    stacktrace
  end

  def stacktrace(_), do: nil

  @doc """
  Runs the schedulers for the given resource, domain, or otp_app, or list of resources, domains, or otp_apps.

  Options:

  - `drain_queues?` - Defaults to false, drains the queues after scheduling. This is primarily for testing
  - `queue`, `with_limit`, `with_recursion`, `with_safety`, `with_scheduled` - passed through to `Oban.drain_queue/2`, if it is called
  - `scheduled_actions?` - Defaults to false, unless a scheduled action name was explicitly provided. Schedules all applicable scheduled actions.
  - `triggers?` - Defaults to true, schedules all applicable scheduled actions.
  - `actor` - The actor to schedule and run the triggers with
  - `oban` - The oban module to use. Defaults to `Oban`

  If the input is:
  * a list - each item is passed into `schedule_and_run_triggers/1`, and the results are merged together.
  * an otp_app - each domain configured in the `ash_domains` of that otp_app is passed into `schedule_and_run_triggers/1`, and the results are merged together.
  * a domain - each reosurce configured in that domain is passed into `schedule_and_run_triggers/1`, and the results are merged together.
  * a tuple of {resource, :trigger_name} - that trigger is scheduled, and the results are merged together.
  * a resource - each trigger configured in that resource is scheduled, and the results are merged together.
  """
  @spec schedule_and_run_triggers(triggerable | list(triggerable), keyword()) :: result
  def schedule_and_run_triggers(resources_or_domains_or_otp_apps, opts \\ []) do
    opts =
      opts
      |> Keyword.put_new(:scheduled_actions?, false)
      |> Keyword.put_new(:triggers?, true)
      |> Keyword.put_new(:drain_queues?, false)
      |> Keyword.put_new(:oban, Oban)

    do_schedule_and_run_triggers(resources_or_domains_or_otp_apps, opts)
  end

  def do_schedule_and_run_triggers(resources_or_domains_or_otp_apps, opts)
      when is_list(resources_or_domains_or_otp_apps) do
    Enum.reduce(resources_or_domains_or_otp_apps, default_acc(), fn item, acc ->
      item
      |> do_schedule_and_run_triggers(opts)
      |> merge_results(acc)
    end)
  end

  def do_schedule_and_run_triggers({resource, trigger_name}, opts) do
    triggers =
      resource
      |> AshOban.Info.oban_triggers_and_scheduled_actions()
      |> Enum.filter(fn
        %AshOban.Schedule{name: name} ->
          name == trigger_name

        trigger ->
          trigger.scheduler && trigger.name == trigger_name
      end)

    Enum.each(triggers, fn trigger ->
      AshOban.schedule(resource, trigger, actor: opts[:actor])
    end)

    queues =
      triggers
      |> Enum.map(& &1.queue)
      |> Enum.uniq()

    # we drain each queue twice to do schedulers and then workers
    drain_queues(queues, opts)
  end

  def do_schedule_and_run_triggers(resource_or_domain_or_otp_app, opts) do
    cond do
      Spark.Dsl.is?(resource_or_domain_or_otp_app, Ash.Domain) ->
        resource_or_domain_or_otp_app
        |> Ash.Domain.Info.resources()
        |> Enum.reduce(%{}, fn resource, acc ->
          resource
          |> do_schedule_and_run_triggers(opts)
          |> merge_results(acc)
        end)

      Spark.Dsl.is?(resource_or_domain_or_otp_app, Ash.Resource) ->
        triggers =
          resource_or_domain_or_otp_app
          |> AshOban.Info.oban_triggers_and_scheduled_actions()
          |> Enum.filter(fn
            %AshOban.Schedule{} ->
              opts[:scheduled_actions?] && true

            trigger ->
              trigger.scheduler
          end)

        Enum.each(triggers, fn trigger ->
          AshOban.schedule(resource_or_domain_or_otp_app, trigger, actor: opts[:actor])
        end)

        queues =
          triggers
          |> Enum.map(& &1.queue)
          |> Enum.uniq()

        # we drain each queue twice to do schedulers and then workers
        drain_queues(queues, opts)

      true ->
        resource_or_domain_or_otp_app
        |> Application.get_env(:ash_domains, [])
        |> List.wrap()
        |> Enum.reduce(default_acc(), fn domain, acc ->
          domain
          |> do_schedule_and_run_triggers(opts)
          |> merge_results(acc)
        end)
    end
  end

  defp drain_queues(queues, opts) do
    if opts[:drain_queues?] do
      Enum.reduce(queues ++ queues, default_acc(), fn queue, acc ->
        [queue: queue]
        |> Keyword.merge(
          Keyword.take(opts, [
            :oban,
            :queue,
            :with_limit,
            :with_recursion,
            :with_safety,
            :with_scheduled
          ])
        )
        |> drain_queue()
        |> Map.put(:queues_not_drained, [])
        |> merge_results(acc)
      end)
    else
      default_acc()
      |> Map.update!(:queues_not_drained, &Enum.uniq(&1 ++ queues))
    end
  end

  defp drain_queue(opts) do
    oban = opts[:oban] || Oban

    case Oban.config(oban) do
      %{testing: :disabled} ->
        raise ArgumentError, """
        Cannot use the `drain_queues?: true` option outside of the test environment, unless you are also using oban pro.

        For more information, see this github issue: https://github.com/sorentwo/oban/issues/1037#issuecomment-1962928460
        """

      _ ->
        Oban.drain_queue(oban, opts)
    end
  end

  defp default_acc do
    %{
      discard: 0,
      cancelled: 0,
      success: 0,
      failure: 0,
      snoozed: 0,
      queues_not_drained: []
    }
  end

  defp merge_results(results, acc) do
    Map.merge(results, acc, fn
      :queues_not_drained, left, right ->
        Enum.uniq(left ++ right)

      _key, left, right ->
        left + right
    end)
  end
end
