# ApiKeys

If your service needs to issue, store, maintain and verify API keys, this package will take care of a lot of the nitty gritty for you.

Here are the functions implemented by the `ApiKeys` module:

- `create()` an API key to give to your API client. Only its hash is stored, in PostgreSQL or SQLite.
- `verify()` an API key that a client presents when it calls your API.
- `list()` or `get()` API key records in your tooling, for your own system admin or your customer to manage.
- `retire()`, `regenerate()`, `suspend()` and `unsuspend()` an API key, or `update()` its name or description.
- `list_events()` to see the audit trail associated with an API key record.
- `export_key()` from one instance of your service and `import_key()` into another, when each instance has its own database.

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

ApiKeys starts its own repo and runs its own migrations at boot; you only configure the repo. PostgreSQL is the default:

```elixir
# your app's config/config.exs, or config/dev.exs or config/runtime.exs, etc.
config :api_keys, ApiKeys.Repo,
  database: "my_app",
  username: "postgres",
  password: "postgres",
  hostname: "localhost"
```

On PostgreSQL the database must already exist.

We recommend a database separate from your application's data stores. Reusing your application's own database also works, as long as it has no tables named `api_keys` or `api_key_events`: the package keeps its own migration table, `api_keys_schema_migrations`, and its own connection pool.

Secrets returned by `ApiKeys.create/4` and `ApiKeys.regenerate/2` start with the prefix `ak_`. To change it, set `config :api_keys, prefix: "myapp_"` before issuing keys: keys issued under an old prefix stop verifying.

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

The first argument of every call that creates or changes a key is the actor: a string naming who made the change, such as an admin's or logged-in user's email. It is recorded in the key's audit trail.

Full documentation: <https://hexdocs.pm/api_keys/ApiKeys.html>.

## SQLite

Add the SQLite adapter to your dependencies in `mix.exs`:

```elixir
{:ecto_sqlite3, ">= 0.24.0 and < 1.0.0"}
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

On SQLite the package defaults to `default_transaction_mode: :immediate` and `busy_timeout: 5_000`. To change either, set it in the same repo configuration. It also sets `journal_mode: :wal`, the adapter's own default.

Note that starting several instances of your application at once against the same SQLite file can make their migrations collide, so some fail to start. Restarting them fixes it.

## License

ApiKeys is licensed under the [Apache License 2.0](LICENSE.md).
