defmodule ApiKeysTest do
  use ExUnit.Case, async: true

  alias Ecto.Adapters.SQL
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    :ok = Sandbox.checkout(ApiKeys.Repo)
  end

  # Read from configuration, not from ApiKeys.Repo.__adapter__/0: the compiler knows that
  # function's one possible answer and warns about comparing it with anything else.
  defp sqlite?, do: Application.get_env(:api_keys, :adapter) == Ecto.Adapters.SQLite3

  describe "repo configuration" do
    test "the migrations table name cannot be configured away" do
      {:ok, config} = ApiKeys.Repo.init(:runtime, migration_source: "schema_migrations")

      assert config[:migration_source] == "api_keys_schema_migrations"
    end

    test "SQLite gets immediate transactions and a 5-second busy timeout by default" do
      {:ok, config} = ApiKeys.Repo.init(:runtime, database: "some.db")

      if sqlite?() do
        assert config[:default_transaction_mode] == :immediate
        assert config[:busy_timeout] == 5_000
      else
        refute Keyword.has_key?(config, :default_transaction_mode)
        refute Keyword.has_key?(config, :busy_timeout)
      end
    end

    test "a host's own SQLite settings win over the defaults" do
      {:ok, config} =
        ApiKeys.Repo.init(:runtime, default_transaction_mode: :deferred, busy_timeout: 100)

      assert config[:default_transaction_mode] == :deferred
      assert config[:busy_timeout] == 100
    end

    test "the running repo uses the configuration from init" do
      config = ApiKeys.Repo.config()

      assert config[:migration_source] == "api_keys_schema_migrations"

      if sqlite?() do
        assert config[:default_transaction_mode] == :immediate
        assert config[:busy_timeout] == 5_000
      end
    end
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
