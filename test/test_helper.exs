ExUnit.start()

# Each test checks out its own connection and runs in a transaction that is rolled back.
Ecto.Adapters.SQL.Sandbox.mode(ApiKeys.Repo, :manual)
