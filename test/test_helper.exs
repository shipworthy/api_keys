# The SQLite adapter does not support concurrent sandboxed tests, so on SQLite the test
# modules run one at a time, however the suite is started.
if Application.get_env(:api_keys, :adapter) == Ecto.Adapters.SQLite3 do
  ExUnit.configure(max_cases: 1)
end

ExUnit.start()

# Each test checks out its own connection and runs in a transaction that is rolled back.
Ecto.Adapters.SQL.Sandbox.mode(ApiKeys.Repo, :manual)
