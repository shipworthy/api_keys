defmodule ApiKeys.ExpirySecondTest do
  # A key works through its expires_at second. The rule is written more than once: in
  # Key.applied_state/2, and again in the queries that change a key. The functions are called
  # here in that very second, so that each of the copies is tested.
  use ExUnit.Case, async: true

  import Ecto.Query

  alias ApiKeys.Repo
  alias ApiKeys.Schema.Key

  @actor "admin@example.com"

  # The largest value the 64-bit time columns hold.
  @max_time 9_223_372_036_854_775_807

  setup do
    :ok = ApiKeys.TestSandbox.checkout()
  end

  defp clock, do: System.os_time(:second)

  # Calls `fun` with the current second, and answers what it returned in a run that began
  # and ended in that second. The functions under test read the clock themselves, so a run
  # in which the second turned over shows nothing, and is made again.
  defp within_one_second(fun, tries \\ 10) do
    now = clock()
    answer = fun.(now)

    cond do
      clock() == now -> answer
      tries > 1 -> within_one_second(fun, tries - 1)
      true -> flunk("the second turned over during every run")
    end
  end

  # Makes a key that expires in the current second, and calls `fun` with it and its secret.
  defp in_expiry_second(state, fun) do
    within_one_second(fn now ->
      {:ok, key, secret} = ApiKeys.create(@actor, "sensor", "", 60)
      query = from(k in Key, where: k.id == ^key.id)
      {1, _} = Repo.update_all(query, set: [state: state, expires_at: now])
      fun.(key, secret)
    end)
  end

  describe "in its expiry second a key" do
    test "verifies" do
      assert {:ok, %Key{state: :active}} =
               in_expiry_second(:active, fn _key, secret -> ApiKeys.verify(secret) end)
    end

    test "can be suspended" do
      assert {:ok, %Key{state: :suspended}} =
               in_expiry_second(:active, fn key, _secret -> ApiKeys.suspend(@actor, key.id) end)
    end

    test "can be unsuspended" do
      assert {:ok, %Key{state: :active}} =
               in_expiry_second(:suspended, fn key, _ -> ApiKeys.unsuspend(@actor, key.id) end)
    end

    test "can be updated" do
      assert {:ok, %Key{name: "roof sensor"}} =
               in_expiry_second(:active, fn key, _secret ->
                 ApiKeys.update(@actor, key.id, "roof sensor", "")
               end)
    end

    test "can be regenerated" do
      assert {:ok, %Key{state: :active}, "ak_" <> _random} =
               in_expiry_second(:active, fn key, _ -> ApiKeys.regenerate(@actor, key.id) end)
    end

    test "can be exported" do
      assert {:ok, %{"format_version" => 1}} =
               in_expiry_second(:active, fn key, _ -> ApiKeys.export_key(@actor, key.id) end)
    end
  end

  describe "the longest lifetime" do
    test "ends at the largest time that can be stored" do
      {:ok, key, _secret} =
        within_one_second(fn now -> ApiKeys.create(@actor, "sensor", "", @max_time - now) end)

      assert key.expires_at == @max_time
      assert Repo.get!(Key, key.id).expires_at == @max_time
    end

    test "one second more is refused" do
      assert within_one_second(fn now ->
               ApiKeys.create(@actor, "sensor", "", @max_time - now + 1)
             end) == {:error, :invalid_expiry}
    end
  end
end
