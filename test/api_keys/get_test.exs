defmodule ApiKeys.GetTest do
  use ExUnit.Case, async: true

  import Ecto.Query

  alias ApiKeys.Repo
  alias ApiKeys.Schema.Key
  alias Ecto.Adapters.SQL.Sandbox

  @actor "admin@example.com"

  setup do
    :ok = Sandbox.checkout(Repo)
  end

  defp create!(lifetime \\ nil) do
    {:ok, key, _secret} = ApiKeys.create(@actor, "sensor", "on the roof", lifetime)
    key
  end

  # Writes columns of a key directly: suspend and retire do not exist yet, and a key cannot
  # be created already expired.
  defp set!(key, fields) do
    {1, _} = Repo.update_all(from(k in Key, where: k.id == ^key.id), set: fields)
    :ok
  end

  defp an_hour_ago, do: System.os_time(:second) - 3_600

  describe "an id that matches a key" do
    test "answers the key, as create returned it" do
      key = create!()

      assert ApiKeys.get(key.id) == key
    end

    test "answers the key with a lifetime, as create returned it" do
      key = create!(3_600)

      assert ApiKeys.get(key.id) == key
    end

    test "is matched whatever its letter case" do
      key = create!()

      assert ApiKeys.get(String.upcase(key.id)).id == key.id
    end

    test "returns the key without its hash" do
      key = create!()

      assert ApiKeys.get(key.id).secret_hash == nil
    end
  end

  describe "an id that matches no key" do
    test "answers nil for an unknown UUID" do
      create!()

      assert ApiKeys.get(Ecto.UUID.generate()) == nil
    end

    test "answers nil for an id that is not a UUID, and does not raise" do
      create!()

      for id <- ["abc", "", "not-a-uuid", "123e4567-e89b-12d3-a456-42661417400", nil, 123, :id] do
        assert ApiKeys.get(id) == nil
      end
    end

    test "answers nil for 16 arbitrary bytes, which are a UUID in its raw form" do
      assert ApiKeys.get("abcdefghijklmnop") == nil
    end
  end

  describe "the state reported" do
    test "is the stored state for a key that has not expired" do
      active = create!(3_600)
      suspended = create!(3_600)
      set!(suspended, state: :suspended)

      assert ApiKeys.get(active.id).state == :active
      assert ApiKeys.get(suspended.id).state == :suspended
    end

    test "is :expired once the expiry has passed, though the stored state is active" do
      key = create!(60)
      set!(key, expires_at: an_hour_ago())

      assert ApiKeys.get(key.id).state == :expired
      assert Repo.get!(Key, key.id).state == :active
    end

    test "is :expired one second after the expiry" do
      # The other half of the boundary, a key that still works in its expiry second, is
      # tested through Key.applied_state/2, where the time is an argument.
      key = create!(60)
      set!(key, expires_at: System.os_time(:second) - 1)

      assert ApiKeys.get(key.id).state == :expired
    end

    test "is :expired for a suspended key past its expiry" do
      key = create!(60)
      set!(key, state: :suspended, expires_at: an_hour_ago())

      assert ApiKeys.get(key.id).state == :expired
    end

    test "is :retired for a retired key, past its expiry or not" do
      retired = create!()
      retired_and_expired = create!(60)
      set!(retired, state: :retired)
      set!(retired_and_expired, state: :retired, expires_at: an_hour_ago())

      assert ApiKeys.get(retired.id).state == :retired
      assert ApiKeys.get(retired_and_expired.id).state == :retired
    end
  end
end
