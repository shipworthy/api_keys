defmodule ApiKeys.QueryLogTest do
  # Ecto logs each query with its parameters at the debug level. No secret and no hash may
  # show there.
  #
  # Not async: the tests change the logger's level, which is one setting for the whole run.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ApiKeys.Repo
  alias ApiKeys.Schema.Key

  @actor "admin@example.com"

  setup do
    :ok = ApiKeys.TestSandbox.checkout()

    level = Logger.level()
    Logger.configure(level: :debug)
    on_exit(fn -> Logger.configure(level: level) end)
  end

  defp sha256_hex(text), do: Base.encode16(:crypto.hash(:sha256, text), case: :lower)

  # Runs the function, and asserts that its log holds neither the secrets nor their hashes.
  # `fun` answers the secrets. The query made at the end shows that queries are logged.
  defp assert_unlogged(fun) do
    {secrets, log} =
      with_log(fn ->
        secrets = fun.()
        Repo.get(Key, Ecto.UUID.generate())
        secrets
      end)

    assert log =~ "QUERY OK"

    for "ak_" <> random <- secrets do
      refute log =~ random
      refute log =~ sha256_hex(random)
    end
  end

  test "create, and a verify that records a use" do
    assert_unlogged(fn ->
      {:ok, key, secret} = ApiKeys.create(@actor, "sensor")
      assert {:ok, _key} = ApiKeys.verify(secret)
      assert is_integer(ApiKeys.get(key.id).last_used_at)
      [secret]
    end)
  end

  test "a verify of an unknown secret" do
    assert_unlogged(fn ->
      secret = "ak_" <> String.duplicate("0", 64)
      assert ApiKeys.verify(secret) == {:error, :unknown}
      [secret]
    end)
  end

  test "regenerate, export and import" do
    assert_unlogged(fn ->
      {:ok, key, old} = ApiKeys.create(@actor, "sensor")
      {:ok, record} = ApiKeys.export_key(@actor, key.id)
      assert ApiKeys.import_key(@actor, record) == {:error, :already_exists}
      {:ok, _key, new} = ApiKeys.regenerate(@actor, key.id)
      assert {:ok, _copy} = ApiKeys.import_key(@actor, record)
      [old, new]
    end)
  end

  test "every other change" do
    assert_unlogged(fn ->
      {:ok, key, secret} = ApiKeys.create(@actor, "sensor")
      {:ok, _key} = ApiKeys.update(@actor, key.id, "roof sensor", "")
      {:ok, _key} = ApiKeys.suspend(@actor, key.id)
      {:ok, _key} = ApiKeys.unsuspend(@actor, key.id)
      {:ok, _key} = ApiKeys.retire(@actor, key.id)
      assert [_key | _] = ApiKeys.list()
      [secret]
    end)
  end
end
