defmodule ApiKeys.VerifyFailureTest do
  # A last-used write that fails. verify/1 logs a warning and answers as it would have.
  #
  # The write is made to fail, and the read before it left working, by making the test's
  # connection read only. One kind of failure stands for all of them: verify/1 treats
  # whatever the update raises alike.
  #
  # Not async: the tests read the whole log, and would see what tests beside them logged.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ApiKeys.Repo
  alias ApiKeys.Schema.Key
  alias Ecto.Adapters.SQL.Sandbox

  @actor "admin@example.com"

  # How the log is captured: one line for each message, and no colour codes. Left to the
  # logger's own settings, a warning is coloured when the tests run in a terminal and not
  # when their output is piped, and the format decides how many lines a message takes.
  @plain_log [colors: [enabled: false], format: "[$level] $message\n"]

  setup do
    :ok = Sandbox.checkout(Repo)
  end

  # Read from configuration, not from ApiKeys.Repo.__adapter__/0, which the compiler knows
  # the one answer of.
  defp sqlite?, do: Application.get_env(:api_keys, :adapter) == Ecto.Adapters.SQLite3

  # Runs the function on a connection that reads and cannot write.
  #
  # On SQLite the setting belongs to the connection, and would outlast the test: the next
  # test to be given this connection would fail on its first write. It is turned off again
  # however the function ends.
  #
  # On PostgreSQL the setting belongs to the transaction, and goes when the sandbox rolls
  # the test back. The sandbox runs each statement in a savepoint, and a setting made inside
  # a savepoint is undone when the savepoint is released, so this one statement is sent
  # without. The savepoint is also why the connection can still be read after the update
  # has failed.
  defp read_only(fun) do
    if sqlite?() do
      Repo.query!("PRAGMA query_only = ON")

      try do
        fun.()
      after
        Repo.query!("PRAGMA query_only = OFF")
      end
    else
      Repo.query!("SET TRANSACTION READ ONLY", [], sandbox_subtransaction: false)
      fun.()
    end
  end

  # The error each database raises for a write on a read-only connection.
  defp write_error, do: if(sqlite?(), do: Exqlite.Error, else: Postgrex.Error)

  defp stored(key), do: Repo.get!(Key, key.id)

  defp sha256_hex(text), do: Base.encode16(:crypto.hash(:sha256, text), case: :lower)

  # Creates a key and verifies its secret on a read-only connection. Answers the key, its
  # secret, what verify/1 answered and what was logged meanwhile.
  defp verify_unrecorded do
    {:ok, key, secret} = ApiKeys.create(@actor, "sensor")

    {answer, log} =
      read_only(fn -> with_log(@plain_log, fn -> ApiKeys.verify(secret) end) end)

    %{key: key, secret: secret, answer: answer, log: log}
  end

  test "the connection reads and does not write" do
    {:ok, key, _secret} = ApiKeys.create(@actor, "sensor")

    read_only(fn ->
      assert stored(key).id == key.id

      assert_raise write_error(), fn ->
        Repo.update_all(Key, set: [last_used_at: 1_800_000_000])
      end
    end)

    assert stored(key).last_used_at == nil
  end

  test "the key is still answered, as it was read" do
    %{key: key, answer: answer} = verify_unrecorded()

    assert answer == {:ok, key}
    assert stored(key).last_used_at == nil
  end

  test "a warning is logged that names the key by its id" do
    %{key: key, log: log} = verify_unrecorded()

    assert log =~ "[warning]"
    assert log =~ "ApiKeys.verify/1: the last use of key #{key.id} was not recorded"
    # The kind of failure, which also shows the write failed for the reason this test gave
    # it and not for another.
    assert log =~ "(#{inspect(write_error())})"
  end

  test "the warning holds neither the secret nor its hash" do
    %{key: key, secret: "ak_" <> random = secret, log: log} = verify_unrecorded()
    hash = sha256_hex(random)

    # So that the hash looked for below is the one the update was given.
    assert stored(key).secret_hash == hash

    assert log =~ key.id
    refute log =~ secret
    refute log =~ random
    refute log =~ hash
  end

  test "one failed write is one line of log" do
    %{key: key, log: log} = verify_unrecorded()

    assert log ==
             "[warning] ApiKeys.verify/1: the last use of key #{key.id} was not recorded " <>
               "(#{inspect(write_error())})\n"
  end

  # What shows the warning above comes from the failure: without one, nothing is logged.
  test "a write that succeeds logs nothing" do
    {:ok, key, secret} = ApiKeys.create(@actor, "sensor")

    {answer, log} = with_log(@plain_log, fn -> ApiKeys.verify(secret) end)

    assert answer == {:ok, key}
    assert log == ""
    assert is_integer(stored(key).last_used_at)
  end
end
