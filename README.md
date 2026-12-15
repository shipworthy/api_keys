# ApiKeys

API keys for machine callers: generation, hashing, state changes and an audit trail, stored
in PostgreSQL or SQLite. It has no HTTP or UI code; your application calls it from its own
plug and admin screens.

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

ApiKeys is an OTP application. It starts its own repo and runs its own migrations at boot,
so you do not add `ApiKeys.Repo` to your supervision tree or run its migrations. You must
configure the repo, or your application will not start:

```elixir
# config/config.exs
config :api_keys, ApiKeys.Repo,
  database: "my_app",
  username: "postgres",
  password: "postgres",
  hostname: "localhost"
```

On PostgreSQL the database must already exist: the package creates its tables, not the
database. It can be your application's own: the package creates the tables `api_keys` and
`api_key_events`, and records its migrations in `api_keys_schema_migrations`.

Secrets start with `ak_`. To change that, set `config :api_keys, prefix: "myapp_"` before
issuing any keys: changing the prefix later stops the secrets already handed out verifying.

## Usage

```elixir
{:ok, key, secret} = ApiKeys.create("admin@example.com", "billing service")
# Hand `secret` to the caller now. It is not stored and cannot be shown again.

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

The first argument is the actor: a string naming who made the change, such as an admin's
email. It is recorded in the key's events. It must not be blank: an actor that is empty,
only whitespace, not valid UTF-8 or holding a NUL byte raises an `ArgumentError`.

Full documentation: <https://hexdocs.pm/api_keys>.

## SQLite

- Add `{:ecto_sqlite3, ">= 0.17.4 and < 1.0.0"}` to your own dependencies.
- Set `config :api_keys, adapter: Ecto.Adapters.SQLite3` in `config/config.exs`, not
  `config/runtime.exs`: the adapter is compiled in.
- Give `ApiKeys.Repo` a `database:` path. The file need not exist: it is created at first
  start, with any missing directories in its path.
- The package defaults to immediate transactions and a 5-second busy timeout; you can
  override both.
- Run a single instance of your application against the database file. SQLite has no lock
  around migrations, so several instances starting at once on a database with pending
  migrations collide, and all but one fail to start.
- A brand-new database file can log "database is locked" once at first start. It is
  harmless.

## PostgreSQL

The package needs read committed, PostgreSQL's default isolation level. Leave
`default_transaction_isolation` alone for the role and database the repo connects with.
