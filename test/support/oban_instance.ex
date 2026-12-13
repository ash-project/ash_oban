# SPDX-FileCopyrightText: 2023 ash_oban contributors <https://github.com/ash-project/ash_oban/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshOban.Test.ObanDomain do
  @moduledoc false
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource AshOban.Test.Routed
  end
end

defmodule AshOban.Test.Routed do
  @moduledoc false
  use Ash.Resource,
    domain: AshOban.Test.ObanDomain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshOban]

  oban do
    oban AshOban.Test.OtherOban

    triggers do
      trigger :process do
        action :notify
        worker_module_name __MODULE__.AshOban.Worker.Process
        scheduler_module_name __MODULE__.AshOban.Scheduler.Process
      end

      trigger :default do
        action :notify
        oban Oban
        worker_module_name __MODULE__.AshOban.Worker.Default
        scheduler_module_name __MODULE__.AshOban.Scheduler.Default
      end
    end

    scheduled_actions do
      schedule :notify, "0 0 1 1 *" do
        list_tenants ["t1", "t2"]
        worker_module_name __MODULE__.AshOban.ActionWorker.Notify
      end

      schedule :default_notify, "0 0 1 1 *" do
        action :notify
        oban Oban
        worker_module_name __MODULE__.AshOban.ActionWorker.DefaultNotify
      end
    end
  end

  actions do
    defaults [:create]

    read :read do
      primary? true
      pagination keyset?: true
    end

    action :notify do
      run fn input, _ -> send(self(), {:notified_tenant, input.tenant}) && :ok end
    end
  end

  attributes do
    uuid_primary_key :id
  end
end
