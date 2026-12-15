defmodule ApiKeys.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # A prefix that is empty or not a string raises here, before anything is started, so a
    # host with a mistyped prefix does not boot. It is read again on every call that uses it.
    ApiKeys.Prefix.fetch!()

    # On SQLite, a database file that does not exist yet is created here, by one connection,
    # before the repo's pool opens several at once. On PostgreSQL this does nothing.
    ApiKeys.Repo.prepare_storage()

    # The package owns its database: it starts its own repo and brings the schema up to
    # date at boot, so a host adds nothing to its supervision tree or its migrations.
    children = [
      ApiKeys.Repo,
      {Ecto.Migrator, repos: [ApiKeys.Repo]}
    ]

    opts = [strategy: :one_for_one, name: ApiKeys.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
