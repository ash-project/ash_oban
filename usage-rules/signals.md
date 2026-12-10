<!--
SPDX-FileCopyrightText: 2020 Zach Daniel

SPDX-License-Identifier: MIT
-->

# Queued signal listeners

`AshOban.Signals` runs a signal listener in an Oban job. Rules for using it:

- **Inline is the default.** Work that must succeed or fail together with the emitting action stays
  an inline listener. Queue only slow, external or retryable work.
- **Queue only from the Oban repo.** The emitter must use the same repo as the Oban instance, and emit
  `:after_action`. Otherwise the job is not part of the action's transaction, so it survives a
  rollback and can run before the changes are committed.
- **Declare the actor.** A queued listener has no actor unless the actor persister stored one. For a
  system identity, use `default_actor`, with `actor_persister: :none` when the initiator should
  not be stored in the job:

  ```elixir
  on :order_placed, :send_receipt,
    delivery: {AshOban.Signals, queue: :mailers, actor_persister: :none, default_actor: %MyApp.SystemActor{id: "oban"}}
  ```

- **A discarded job is not re-driven.** Work that must eventually run, such as state that has to
  converge, keeps an AshOban trigger. The signal only makes it prompt.
- **Deduplicate per change.** Jobs are unique by `signal_id`, which only stops the same signal being
  emitted twice. To allow one job per change, use `unique: [keys: [:some_signal_field]]`.
- **Never run a listener across tenants.** For a multitenant resource with `global? true`, a job
  with no tenant would read every tenant. Cancel it in the listener, for example with
  `AshOban.Errors.CancelJob`, instead of running it.
