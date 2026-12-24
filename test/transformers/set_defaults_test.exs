# SPDX-FileCopyrightText: 2023 ash_oban contributors <https://github.com/ash-project/ash_oban/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshOban.Transformers.SetDefaultsTest do
  use ExUnit.Case, async: true

  test "raises DslError when a trigger read_action does not exist" do
    module_name = "AshOban.SetDefaultsTest.MissingReadAction#{System.unique_integer([:positive])}"

    error =
      assert_raise Spark.Error.DslError, fn ->
        Code.compile_string("""
        defmodule #{module_name}.Domain do
          use Ash.Domain, validate_config_inclusion?: false

          resources do
            allow_unregistered? true
          end
        end

        defmodule #{module_name} do
          use Ash.Resource,
            domain: #{module_name}.Domain,
            data_layer: Ash.DataLayer.Ets,
            extensions: [AshOban]

          attributes do
            uuid_primary_key :id
            attribute :done, :boolean, default: false, public?: true
          end

          oban do
            triggers do
              trigger :process do
                action :process
                read_action :pending
                where expr(done == false)
                scheduler_cron false
                worker_module_name #{module_name}.ProcessWorker
              end
            end
          end

          actions do
            read :read do
              primary? true
              pagination keyset?: true
            end

            update :process do
              change set_attribute(:done, true)
            end
          end
        end
        """)
      end

    assert error.path == [:oban, :triggers, :process, :read_action]
    assert error.module == Module.concat([module_name])
    assert Exception.message(error) =~ "No such read action :pending"
    assert Exception.message(error) =~ module_name
  end
end
