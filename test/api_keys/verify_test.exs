defmodule ApiKeys.VerifyTest do
  use ExUnit.Case, async: true

  import Ecto.Query

  alias ApiKeys.Repo
  alias ApiKeys.Schema.Key
  alias Ecto.Adapters.SQL.Sandbox

  @actor "admin@example.com"

  # A test tagged :no_database checks out no connection, so any query it makes raises.
  setup tags do
    if tags[:no_database], do: :ok, else: Sandbox.checkout(Repo)
  end

  defp create!(lifetime \\ nil) do
    {:ok, key, secret} = ApiKeys.create(@actor, "sensor", "", lifetime)
    {key, secret}
  end

  # Writes columns of a key directly: suspend and retire do not exist yet, and a key cannot
  # be created already expired.
  defp set!(key, fields) do
    {1, _} = Repo.update_all(from(k in Key, where: k.id == ^key.id), set: fields)
    :ok
  end

  defp an_hour_ago, do: System.os_time(:second) - 3_600

  defp random_part, do: Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

  describe "a secret that works" do
    test "answers the key it belongs to" do
      {key, secret} = create!()

      assert {:ok, verified} = ApiKeys.verify(secret)
      assert verified == key
    end

    test "answers the right key among several" do
      {_first, _secret} = create!()
      {second, secret} = create!()
      {_third, _secret} = create!()

      assert {:ok, verified} = ApiKeys.verify(secret)
      assert verified.id == second.id
    end

    test "works for a key whose expiry is still ahead" do
      {key, secret} = create!(3_600)

      assert {:ok, verified} = ApiKeys.verify(secret)
      assert verified.id == key.id
      assert verified.state == :active
    end

    test "returns a key without its hash" do
      {_key, secret} = create!()

      assert {:ok, verified} = ApiKeys.verify(secret)
      assert verified.secret_hash == nil
    end
  end

  describe "a secret that matches no key" do
    test "answers :unknown" do
      {_key, _secret} = create!()

      assert ApiKeys.verify("ak_" <> random_part()) == {:error, :unknown}
    end

    test "answers :unknown for a real secret that has been altered" do
      {_key, "ak_" <> random = secret} = create!()

      assert ApiKeys.verify("ak_" <> String.upcase(random)) == {:error, :unknown}
      assert ApiKeys.verify(secret <> "\n") == {:error, :unknown}
      assert ApiKeys.verify(" " <> secret) == {:error, :unknown}
      assert ApiKeys.verify(String.slice(secret, 0..-2//1)) == {:error, :unknown}
      assert ApiKeys.verify("ak_") == {:error, :unknown}
    end

    test "answers :unknown for a value without the prefix" do
      {_key, "ak_" <> random = secret} = create!()

      assert ApiKeys.verify(random) == {:error, :unknown}
      assert ApiKeys.verify("AK_" <> random) == {:error, :unknown}
      assert ApiKeys.verify("Bearer " <> secret) == {:error, :unknown}
      assert ApiKeys.verify("") == {:error, :unknown}
    end

    test "answers :unknown for a value that is not a string" do
      for value <- [nil, 123, :secret, ~c"ak_abc", ["ak_abc"]] do
        assert ApiKeys.verify(value) == {:error, :unknown}
      end
    end

    @tag :no_database
    test "reads nothing from the database for a value without the prefix" do
      # No connection is checked out here, so a query raises. That is what makes the
      # assertions below mean something, and the last one shows a prefixed value does query.
      assert_raise DBConnection.OwnershipError, fn -> Repo.aggregate(Key, :count) end

      for value <- [random_part(), "", "Bearer ak_" <> random_part(), nil, 123] do
        assert ApiKeys.verify(value) == {:error, :unknown}
      end

      assert_raise DBConnection.OwnershipError, fn ->
        ApiKeys.verify("ak_" <> random_part())
      end
    end
  end

  describe "a secret of a key that may not be used" do
    test "answers :suspended with the key" do
      {key, secret} = create!()
      set!(key, state: :suspended)

      assert {:error, {:suspended, refused}} = ApiKeys.verify(secret)
      assert refused.id == key.id
      assert refused.state == :suspended
    end

    test "answers :retired with the key" do
      {key, secret} = create!()
      set!(key, state: :retired)

      assert {:error, {:retired, refused}} = ApiKeys.verify(secret)
      assert refused.id == key.id
      assert refused.state == :retired
    end

    test "answers :expired with the key, though the stored state is active" do
      {key, secret} = create!(60)
      set!(key, expires_at: an_hour_ago())

      assert {:error, {:expired, refused}} = ApiKeys.verify(secret)
      assert refused.id == key.id
      assert refused.state == :expired
      assert Repo.get!(Key, key.id).state == :active
    end

    test "answers :expired one second after the expiry" do
      # The other half of the boundary, a key that still works in its expiry second, is
      # tested through Key.applied_state/2: against the real clock it would depend on the
      # second not turning over between the write and the read.
      {key, secret} = create!(60)
      set!(key, expires_at: System.os_time(:second) - 1)

      assert {:error, {:expired, refused}} = ApiKeys.verify(secret)
      assert refused.id == key.id
    end

    test "is a two-element error, so a host matching only {:error, _} refuses the key" do
      {suspended, suspended_secret} = create!()
      {retired, retired_secret} = create!()
      {expired, expired_secret} = create!(60)
      set!(suspended, state: :suspended)
      set!(retired, state: :retired)
      set!(expired, expires_at: an_hour_ago())

      for secret <- [suspended_secret, retired_secret, expired_secret, "ak_" <> random_part()] do
        answer =
          case ApiKeys.verify(secret) do
            {:ok, _key} -> :allow
            {:error, _} -> :deny
          end

        assert answer == :deny
      end
    end

    test "retired wins over expired" do
      {key, secret} = create!(60)
      set!(key, state: :retired, expires_at: an_hour_ago())

      assert {:error, {:retired, refused}} = ApiKeys.verify(secret)
      assert refused.state == :retired
    end

    test "expired wins over suspended" do
      {key, secret} = create!(60)
      set!(key, state: :suspended, expires_at: an_hour_ago())

      assert {:error, {:expired, refused}} = ApiKeys.verify(secret)
      assert refused.state == :expired
    end

    test "returns the key without its hash" do
      {key, secret} = create!()
      set!(key, state: :suspended)

      assert {:error, {:suspended, refused}} = ApiKeys.verify(secret)
      assert refused.secret_hash == nil
    end
  end
end
