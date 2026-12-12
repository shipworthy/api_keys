defmodule ApiKeys.Repo do
  @moduledoc false

  use Ecto.Repo,
    otp_app: :api_keys,
    adapter: Ecto.Adapters.Postgres

  @migration_source "api_keys_schema_migrations"

  # The package records its migrations in a table of its own, not in Ecto's default
  # `schema_migrations`. If a host points this repo at a database it also uses itself, the
  # two migration histories stay apart. It is set here, not left to configuration, because
  # changing the name on a database that is already migrated would run every migration again.
  @impl true
  def init(_type, config) do
    {:ok, Keyword.put(config, :migration_source, @migration_source)}
  end
end
