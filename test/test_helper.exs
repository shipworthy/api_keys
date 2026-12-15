# The SQLite adapter does not support concurrent sandboxed tests, so on SQLite the test
# modules run one at a time, however the suite is started.
if Application.get_env(:api_keys, :adapter) == Ecto.Adapters.SQLite3 do
  ExUnit.configure(max_cases: 1)
end

ExUnit.start()

# Each test checks out its own connection and runs in a transaction that is rolled back.
Ecto.Adapters.SQL.Sandbox.mode(ApiKeys.Repo, :manual)

defmodule ApiKeys.TestSandbox do
  @moduledoc false

  alias Ecto.Adapters.SQL.Sandbox

  # What a test's setup calls in place of Sandbox.checkout/1.
  def checkout(repo \\ ApiKeys.Repo) do
    :ok = Sandbox.checkout(repo)

    if repo.__adapter__() == Ecto.Adapters.SQLite3 do
      # Changes no row. It takes the write lock now, waiting if the test before still holds
      # it. Without it, a write that follows a read fails at once with "Database busy".
      repo.query!("UPDATE api_keys SET updated_at = updated_at WHERE 0")
    end

    :ok
  end
end
