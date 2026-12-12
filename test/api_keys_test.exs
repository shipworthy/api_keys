defmodule ApiKeysTest do
  use ExUnit.Case, async: true

  alias Ecto.Adapters.SQL
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    :ok = Sandbox.checkout(ApiKeys.Repo)
  end

  describe "application start" do
    test "starts the package's own repo" do
      assert is_pid(Process.whereis(ApiKeys.Repo))
    end

    test "has run every migration" do
      migrations = Ecto.Migrator.migrations(ApiKeys.Repo)

      assert migrations != []
      assert Enum.all?(migrations, fn {status, _version, _name} -> status == :up end)
    end

    test "records its migrations in its own table, not in Ecto's default one" do
      assert ApiKeys.Repo.config()[:migration_source] == "api_keys_schema_migrations"
      assert SQL.table_exists?(ApiKeys.Repo, "api_keys_schema_migrations")
      refute SQL.table_exists?(ApiKeys.Repo, "schema_migrations")

      %{rows: rows} = ApiKeys.Repo.query!("SELECT version FROM api_keys_schema_migrations")
      assert rows != []
    end
  end
end
