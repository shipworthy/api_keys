defmodule ApiKeys.Repo do
  @moduledoc false

  # Ecto needs the adapter at compile time. A host that configures nothing gets PostgreSQL.
  # To use SQLite, a host sets `config :api_keys, adapter: Ecto.Adapters.SQLite3` in
  # configuration that is read at compile time: config/config.exs or a file it imports.
  # Set only in config/runtime.exs it has no effect on the adapter compiled in here.
  @adapter Application.compile_env(:api_keys, :adapter, Ecto.Adapters.Postgres)

  use Ecto.Repo, otp_app: :api_keys, adapter: @adapter

  @migration_source "api_keys_schema_migrations"

  # Settings used unless the host configures the same keys itself. The branch is taken when
  # the module is compiled, because the adapter is fixed by then.
  if @adapter == Ecto.Adapters.SQLite3 do
    # :immediate takes the write lock when a transaction starts. SQLite's own default,
    # :deferred, starts a transaction as a reader and fails at once if it has to become a
    # writer while another writer is active, and the busy timeout does not cover that case.
    # Each of the package's transactions begins with a write, which waits for the lock in
    # either mode, so none of them is that case today. The default is kept so that the
    # package does not depend on that: a transaction takes the write lock when it starts,
    # whatever its first statement is.
    #
    # :wal is already the adapter's default, but only for the connections of the pool. It is
    # repeated here so that prepare_storage/1, which runs before the pool, uses it too.
    defp adapter_defaults,
      do: [default_transaction_mode: :immediate, busy_timeout: 5_000, journal_mode: :wal]

    @doc """
    Creates the database file, if there is none, before the pool starts.

    A new SQLite file has to be switched to its journal mode once, and the switch needs the
    file to itself. Left to the pool, every connection tries it at the same moment on a
    brand-new file, and the ones that lose log "failed to connect: database is locked" before
    they try again. The adapter's `storage_up/1` opens one connection, which makes the
    switch alone, and does nothing to a file that already exists.

    Best effort: a file that cannot be created is left for the repo to report when it
    starts, as it would have been without this call.
    """
    @spec prepare_storage(Keyword.t()) :: :ok
    def prepare_storage(config \\ config()) do
      # @adapter is Ecto.Adapters.SQLite3 in this branch.
      _ = @adapter.storage_up(config)
      :ok
    rescue
      _error -> :ok
    end
  else
    defp adapter_defaults, do: []

    @doc """
    Does nothing on PostgreSQL: the host creates the database, and nothing has to be done to
    it before the pool starts.
    """
    @spec prepare_storage(Keyword.t()) :: :ok
    def prepare_storage(_config \\ []), do: :ok
  end

  @impl true
  def init(_type, config) do
    config = Keyword.merge(adapter_defaults(), config)

    # The package records its migrations in a table of its own, not in Ecto's default
    # `schema_migrations`. If a host points this repo at a database it also uses itself, the
    # two migration histories stay apart. The name is forced here, over any configuration,
    # because changing it on a database that is already migrated would run every migration
    # again.
    {:ok, Keyword.put(config, :migration_source, @migration_source)}
  end
end
