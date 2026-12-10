# SPDX-FileCopyrightText: 2023 ash_oban contributors <https://github.com/ash-project/ash_oban/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshOban.Test.FailingActorPersister do
  @moduledoc false
  use AshOban.ActorPersister

  def store(%AshOban.Test.ActorPersister.FakeActor{id: id}), do: %{"id" => id}

  def lookup(_actor_json), do: {:error, "the actor can no longer be looked up"}
end
