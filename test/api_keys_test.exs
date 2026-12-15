defmodule ApiKeysTest do
  use ExUnit.Case, async: true

  alias Ecto.Adapters.SQL
  alias Ecto.Adapters.SQL.Sandbox
  alias Exqlite.Sqlite3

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

    test "SQLite gets immediate transactions, a 5-second busy timeout and WAL by default" do
      {:ok, config} = ApiKeys.Repo.init(:runtime, database: "some.db")

      if sqlite?() do
        assert config[:default_transaction_mode] == :immediate
        assert config[:busy_timeout] == 5_000
        assert config[:journal_mode] == :wal
      else
        refute Keyword.has_key?(config, :default_transaction_mode)
        refute Keyword.has_key?(config, :busy_timeout)
        refute Keyword.has_key?(config, :journal_mode)
      end
    end

    test "a host's own SQLite settings win over the defaults" do
      {:ok, config} =
        ApiKeys.Repo.init(:runtime,
          default_transaction_mode: :deferred,
          busy_timeout: 100,
          journal_mode: :delete
        )

      assert config[:default_transaction_mode] == :deferred
      assert config[:busy_timeout] == 100
      assert config[:journal_mode] == :delete
    end

    test "the running repo uses the configuration from init" do
      config = ApiKeys.Repo.config()

      assert config[:migration_source] == "api_keys_schema_migrations"

      if sqlite?() do
        assert config[:default_transaction_mode] == :immediate
        assert config[:busy_timeout] == 5_000
        assert config[:journal_mode] == :wal
      end
    end
  end

  describe "preparing the storage before the pool starts" do
    setup do
      dir = Path.join(System.tmp_dir!(), "api_keys_test_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(dir) end)

      # The database is in a directory that does not exist yet.
      %{dir: dir, path: Path.join([dir, "nested", "keys.db"])}
    end

    # The repo's own configuration, as a host gives it, pointed at another file.
    defp config_for(path, extra \\ []) do
      ApiKeys.Repo.config()
      |> Keyword.put(:database, path)
      |> Keyword.merge(extra)
    end

    # The journal mode stored in a database file, read by a connection of its own.
    defp journal_mode(path) do
      {:ok, db} = Sqlite3.open(path)
      {:ok, statement} = Sqlite3.prepare(db, "PRAGMA journal_mode")
      {:ok, [[mode]]} = Sqlite3.fetch_all(db, statement)
      :ok = Sqlite3.release(db, statement)
      :ok = Sqlite3.close(db)
      mode
    end

    test "on SQLite a new file is created in WAL mode, with its directories", %{path: path} do
      assert ApiKeys.Repo.prepare_storage(config_for(path)) == :ok

      if sqlite?() do
        assert journal_mode(path) == "wal"
      else
        refute File.exists?(path)
      end
    end

    test "a file that is already there is left as it is", %{path: path} do
      # A host that chose another journal mode: the file is made in that mode.
      assert ApiKeys.Repo.prepare_storage(config_for(path, journal_mode: :delete)) == :ok

      # A second call, now with the default, changes nothing.
      assert ApiKeys.Repo.prepare_storage(config_for(path)) == :ok

      if sqlite?() do
        assert journal_mode(path) == "delete"
      else
        refute File.exists?(path)
      end
    end

    test "a file that cannot be created is left for the repo to report", %{dir: dir} do
      # A file stands where the database's directory would have to be.
      File.mkdir_p!(dir)
      in_the_way = Path.join(dir, "a_file")
      File.write!(in_the_way, "")
      path = Path.join(in_the_way, "keys.db")

      assert ApiKeys.Repo.prepare_storage(config_for(path)) == :ok
      refute File.exists?(path)
    end

    test "a configuration with no database is left for the repo to report" do
      assert ApiKeys.Repo.prepare_storage(migration_source: "api_keys_schema_migrations") == :ok
    end

    test "with no argument it takes the repo's own configuration" do
      # The application made this call when it started, so the configured database exists.
      assert ApiKeys.Repo.prepare_storage() == :ok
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
