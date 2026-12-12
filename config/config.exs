import Config

# This file configures the package's own development and test runs. A host application does
# not inherit it: the host configures ApiKeys.Repo itself.

config :api_keys, ecto_repos: [ApiKeys.Repo]

config :api_keys, ApiKeys.Repo,
  pool: Ecto.Adapters.SQL.Sandbox,
  database: "api_keys_repo",
  username: "postgres",
  password: "postgres",
  hostname: "localhost"

config :logger,
  level: :info,
  format: "$time $metadata[$level] $message\n"
