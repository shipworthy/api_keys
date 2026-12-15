defmodule ApiKeys.MixProject do
  use Mix.Project

  def project do
    [
      app: :api_keys,
      version: "0.1.0",
      description:
        "Issues, stores and verifies API keys, with an audit trail, persistence on PostgreSQL or SQLite.",
      package: [
        licenses: ["Apache-2.0"],
        links: %{"GitHub" => "https://github.com/shipworthy/api_keys"}
      ],
      docs: [
        main: "readme",
        extras: ["README.md", "LICENSE.md"],
        skip_code_autolink_to: ["ApiKeys.Repo"]
      ],
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      test_coverage: [
        summary: [threshold: 100],
        ignore_modules: [ApiKeys.Repo]
      ],
      deps: deps()
    ]
  end

  # Run "mix help compile.app" to learn about applications.
  def application do
    [
      extra_applications: [:logger],
      mod: {ApiKeys.Application, []}
    ]
  end

  # Run "mix help deps" to learn about dependencies.
  defp deps do
    [
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:ecto_sql, "~> 3.10"},
      # SQLite is optional: a host that wants it adds ecto_sqlite3 to its own dependencies.
      {:ecto_sqlite3, ">= 0.17.4 and < 1.0.0", optional: true},
      # exqlite comes in with ecto_sqlite3. This entry only sets a floor for it, the one
      # nopass uses, which its README gives as the first version to read
      # default_transaction_mode. That has not been checked here.
      {:exqlite, ">= 0.27.0", optional: true},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false},
      {:jason, "~> 1.4"},
      {:postgrex, "~> 0.17"}
    ]
  end
end
