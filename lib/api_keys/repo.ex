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
    # The package reads a key and then writes it inside one transaction, which is that case.
    defp adapter_defaults, do: [default_transaction_mode: :immediate, busy_timeout: 5_000]
  else
    defp adapter_defaults, do: []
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
