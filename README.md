# ApiKeys

If your service needs to issue, store, maintain and verify API keys, this package will take care of a lot of the nitty gritty for you.

Here are the functions implemented by the `ApiKeys` module:

- `create()` an API key, that you can then give out to your API client. ApiKeys will store the API key's hash in its PostgreSQL or SQLite db.
- `verify()` an API key presented by a client when the client calls your API. This will check the API key against the hashes stored in ApiKeys db records.
- `list()` or `get()` API key records in your tooling, for your own system admin or your customer to manage.
- `retire()`, `regenerate()`, `suspend()` and `unsuspend()` an API key, or `update()` its name or description.
- `list_events()` to see the audit trail associated with an API key record.

This package has no UI or HTTP code, just functions that your code can call, from your application's plugs and admin UI.

## Installation

```elixir
def deps do
  [
    {:api_keys, "~> 0.1.0"}
  ]
end
```

Requires Elixir 1.20 or later.

## Configuration

ApiKeys is an OTP application. It starts its own repo and runs its own migrations at boot, so you do not add `ApiKeys.Repo` to your supervision tree or run its migrations. You need to provide repo configuration in your app's configs, and here is an example of configuring a PostgreSQL database:

```elixir
# your app's config/config.exs, or config/dev.exs or config/runtime.exs, etc.
config :api_keys, ApiKeys.Repo,
  database: "my_app",
  username: "postgres",
  password: "postgres",
  hostname: "localhost"
```

On PostgreSQL the database must already exist.

We recommend using a database separate from your application's data stores, but reusing your application's own DB works as well (the package maintains its own migration table, in `api_keys_schema_migrations`, and it comes with its own connection pool).

Secrets returned by `ApiKeys.create/4` (and `ApiKeys.regenerate/2`) start with human-readable prefix `ak_` (customizable by setting `config :api_keys, prefix: "myapp_"` – if you want a customization, set it before issuing keys, or expect pre-issued keys to become invalid).

## Usage

```elixir
{:ok, key, secret} = ApiKeys.create("admin@example.com", "billing service")
# Hand `secret` to the caller now. It is not stored (only its hash is) and so it cannot be shown again.

case ApiKeys.verify(secret) do
  {:ok, key} -> key                      # accept the request
  {:error, :unknown} -> nil              # no such key
  {:error, {_reason, _key}} -> nil       # :suspended, :retired or :expired
end

{:ok, _key} = ApiKeys.suspend("admin@example.com", key.id)
{:ok, _key} = ApiKeys.unsuspend("admin@example.com", key.id)
{:ok, _key, _new_secret} = ApiKeys.regenerate("admin@example.com", key.id)
{:ok, _key} = ApiKeys.retire("admin@example.com", key.id, "service shut down")

ApiKeys.list()
ApiKeys.list_events(key.id)
```

The first argument in the calls to `ApiKeys.create/2`, `ApiKeys.suspend/2`, `ApiKeys.unsuspend/2`, `ApiKeys.regenerate/2` and `ApiKeys.retire/3` above is the actor: a string naming who made the change, such as an admin's or logged in user's email. It is recorded in the key's audit trail.

Full documentation: <https://hexdocs.pm/api_keys>.

## PostgreSQL

PostgreSQL is the default. The repo configuration shown above is all you need.

## SQLite

Add the SQLite adapter to your dependencies in `mix.exs`:

```elixir
{:ecto_sqlite3, ">= 0.17.4 and < 1.0.0"}
```

Select the adapter. This setting is compiled in, so it must go in `config/config.exs` or a file it imports, not in `config/runtime.exs`:

```elixir
config :api_keys, adapter: Ecto.Adapters.SQLite3
```

Point the repo at a database file, in place of the PostgreSQL settings above. The file is created at first start:

```elixir
config :api_keys, ApiKeys.Repo,
  database: "/path/to/api_keys.db"
```

On SQLite the package defaults to `default_transaction_mode: :immediate` and `busy_timeout: 5_000`. To change either, set it in the same repo configuration. It also sets `journal_mode: :wal` (expected, and the adapter's own default).

Run a single instance of your application against the database file. SQLite has no lock around migrations, so several instances starting at once can collide, and all but one fail to start.

## License

ApiKeys is licensed under the [Apache License 2.0](LICENSE.md).
