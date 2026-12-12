defmodule ApiKeys.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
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
