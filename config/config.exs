import Config

# This file configures the package's own development and test runs. A host application does
# not inherit it: the host configures ApiKeys.Repo itself.
#
# API_KEYS_ADAPTER picks the database for a run: "postgres" (the default) or "sqlite".
# The adapter is compiled into ApiKeys.Repo, and Mix does not see an environment variable
# change, so after switching it a bare mix command stops with a compile-time mismatch error.
# The Makefile avoids this by building each adapter in its own directory, _build/postgres
# and _build/sqlite. By hand, set MIX_BUILD_ROOT the same way, or run `mix compile --force`
# after switching.

adapter =
  case System.get_env("API_KEYS_ADAPTER", "postgres") do
    "postgres" ->
      Ecto.Adapters.Postgres

    "sqlite" ->
      Ecto.Adapters.SQLite3

    other ->
      raise "unknown API_KEYS_ADAPTER #{inspect(other)}; expected \"postgres\" or \"sqlite\""
  end

config :api_keys, ecto_repos: [ApiKeys.Repo]

case adapter do
  Ecto.Adapters.Postgres ->
    # :adapter is left unset, so these runs use ApiKeys.Repo's compile-time default, which
    # is what a host that configures no adapter gets.
    config :api_keys, ApiKeys.Repo,
      pool: Ecto.Adapters.SQL.Sandbox,
      database: "api_keys_repo",
      username: "postgres",
      password: "postgres",
      hostname: "localhost"

  Ecto.Adapters.SQLite3 ->
    config :api_keys, adapter: Ecto.Adapters.SQLite3

    # The transaction mode and busy timeout are left unset, so these runs use the defaults
    # ApiKeys.Repo sets for SQLite, which is what a host gets.
    config :api_keys, ApiKeys.Repo,
      pool: Ecto.Adapters.SQL.Sandbox,
      database: "api_keys_repo.db"
end

config :logger,
  level: :info,
  format: "$time $metadata[$level] $message\n"
