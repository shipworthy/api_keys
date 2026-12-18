defmodule ApiKeys.MixProject do
  use Mix.Project

  # The tag of each release is the version with a "v" prefix: see source_ref below.
  @version "0.2.0"

  def project do
    [
      app: :api_keys,
      version: @version,
      description:
        "Issues, stores and verifies API keys, with an audit trail, persistence on PostgreSQL or SQLite.",
      package: [
        licenses: ["Apache-2.0"],
        links: %{
          "GitHub" => "https://github.com/shipworthy/api_keys",
          "Changelog" => "https://github.com/shipworthy/api_keys/blob/main/CHANGELOG.md"
        },
        source_url: "https://github.com/shipworthy/api_keys",
        maintainers: ["Mark Markaryan"]
      ],
      docs: [
        main: "readme",
        extras: ["README.md", "LICENSE.md"],
        skip_code_autolink_to: ["ApiKeys.Repo"],
        source_ref: "v#{@version}"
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
      # ecto comes in with ecto_sql, which accepts older versions. This entry only sets a
      # higher floor.
      {:ecto, ">= 3.14.3 and < 4.0.0"},
      {:ecto_sql, "~> 3.14"},
      # SQLite is optional: a host that wants it adds ecto_sqlite3 to its own dependencies.
      # 0.24.0 is the first version that works with ecto 3.14.
      {:ecto_sqlite3, ">= 0.24.0 and < 1.0.0", optional: true},
      # exqlite comes in with ecto_sqlite3, which accepts older versions. This entry only
      # sets a higher floor. Before 0.42.0, calls made at the same moment can fail at once
      # with "database is locked", and not wait for the busy timeout.
      {:exqlite, ">= 0.42.0 and < 1.0.0", optional: true},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false},
      {:jason, "~> 1.4"},
      {:postgrex, ">= 0.23.1 and < 1.0.0"}
    ]
  end
end
