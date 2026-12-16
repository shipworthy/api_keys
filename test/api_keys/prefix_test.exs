defmodule ApiKeys.PrefixTest do
  # Not async: these tests change the :prefix setting, which every test process shares.
  use ExUnit.Case, async: false

  alias ApiKeys.Repo
  alias ApiKeys.Schema.Event
  alias ApiKeys.Schema.Key

  @actor "admin@example.com"

  setup do
    :ok = ApiKeys.TestSandbox.checkout()
    original = Application.fetch_env(:api_keys, :prefix)

    on_exit(fn ->
      case original do
        {:ok, prefix} -> Application.put_env(:api_keys, :prefix, prefix)
        :error -> Application.delete_env(:api_keys, :prefix)
      end
    end)
  end

  defp put_prefix(prefix), do: Application.put_env(:api_keys, :prefix, prefix)

  describe "the default" do
    test "is ak_ when nothing is configured" do
      Application.delete_env(:api_keys, :prefix)

      assert ApiKeys.Prefix.fetch!() == "ak_"
      assert {:ok, _key, "ak_" <> _random} = ApiKeys.create(@actor, "sensor")
    end
  end

  describe "a configured prefix" do
    test "starts every new secret, and those secrets verify" do
      put_prefix("tk_")

      {:ok, key, secret} = ApiKeys.create(@actor, "sensor")

      assert secret =~ ~r/\Atk_[0-9a-f]{64}\z/
      assert {:ok, verified} = ApiKeys.verify(secret)
      assert verified.id == key.id
    end

    test "is not part of the hint" do
      put_prefix("tk_")

      {:ok, key, "tk_" <> random} = ApiKeys.create(@actor, "sensor")

      assert key.secret_hint == binary_part(random, 0, 4)
    end

    test "may be longer than the default" do
      put_prefix("shipworthy_live_")

      {:ok, key, secret} = ApiKeys.create(@actor, "sensor")

      assert String.starts_with?(secret, "shipworthy_live_")
      assert {:ok, verified} = ApiKeys.verify(secret)
      assert verified.id == key.id
    end

    test "changing it stops issued secrets verifying, and leaves the stored hash valid" do
      {:ok, key, "ak_" <> random = secret} = ApiKeys.create(@actor, "sensor")
      assert {:ok, _key} = ApiKeys.verify(secret)

      put_prefix("tk_")

      # The sender still holds the string with the old prefix.
      assert ApiKeys.verify(secret) == {:error, :unknown}

      # The hash covers the random part only, so the same random part under the new prefix
      # is the same key.
      assert {:ok, verified} = ApiKeys.verify("tk_" <> random)
      assert verified.id == key.id
    end

    test "starts the secret regenerate returns, and that secret verifies" do
      {:ok, key, _secret} = ApiKeys.create(@actor, "sensor")
      put_prefix("tk_")

      assert {:ok, regenerated, secret} = ApiKeys.regenerate(@actor, key.id)

      assert secret =~ ~r/\Atk_[0-9a-f]{64}\z/
      assert ApiKeys.verify(secret) == {:ok, regenerated}
    end

    test "is the prefix in an export record: the one configured when the key is exported" do
      {:ok, key, _secret} = ApiKeys.create(@actor, "sensor")
      assert {:ok, %{"prefix" => "ak_"}} = ApiKeys.export_key(@actor, key.id)

      put_prefix("shipworthy_live_")

      assert {:ok, record} = ApiKeys.export_key(@actor, key.id)
      assert record["prefix"] == "shipworthy_live_"
      # The prefix is not part of the hint or of what the hash covers.
      assert record["secret_hint"] == key.secret_hint
      assert record["secret_hash"] == Repo.get!(Key, key.id).secret_hash
    end

    test "must be the prefix of a record that is imported" do
      # Exported under ak_. The key is regenerated so that the record's hash is free, as it
      # is on another instance.
      {:ok, key, secret} = ApiKeys.create(@actor, "sensor")
      {:ok, record} = ApiKeys.export_key(@actor, key.id)
      {:ok, _key, _new_secret} = ApiKeys.regenerate(@actor, key.id)
      counts = {Repo.aggregate(Key, :count), Repo.aggregate(Event, :count)}

      put_prefix("tk_")

      # A copy made here would be stored and never verify: the sender's secret starts with
      # ak_, and verify answers :unknown for it before it reads the database.
      assert ApiKeys.import_key(@actor, record) == {:error, :prefix_mismatch}
      assert {Repo.aggregate(Key, :count), Repo.aggregate(Event, :count)} == counts
      assert ApiKeys.verify(secret) == {:error, :unknown}

      put_prefix("ak_")

      assert {:ok, copy} = ApiKeys.import_key(@actor, record)
      assert {:ok, verified} = ApiKeys.verify(secret)
      assert verified.id == copy.id
    end

    test "configured on both sides, lets the secret verify against the copy" do
      put_prefix("shipworthy_live_")

      {:ok, key, secret} = ApiKeys.create(@actor, "sensor")
      {:ok, record} = ApiKeys.export_key(@actor, key.id)
      {:ok, _key, _new_secret} = ApiKeys.regenerate(@actor, key.id)

      assert record["prefix"] == "shipworthy_live_"
      assert {:ok, copy} = ApiKeys.import_key(@actor, record)

      assert String.starts_with?(secret, "shipworthy_live_")
      assert {:ok, verified} = ApiKeys.verify(secret)
      assert verified.id == copy.id
    end
  end

  describe "a bad prefix" do
    test "raises from create and verify when it is empty" do
      put_prefix("")

      assert_raise ArgumentError, ~r/non-empty string/, fn -> ApiKeys.create(@actor, "sensor") end
      assert_raise ArgumentError, ~r/non-empty string/, fn -> ApiKeys.verify("ak_abc") end
    end

    test "raises from create and verify when it is not a string" do
      for prefix <- [nil, :ak_, 123, ~c"ak_"] do
        put_prefix(prefix)

        assert_raise ArgumentError, fn -> ApiKeys.create(@actor, "sensor") end
        assert_raise ArgumentError, fn -> ApiKeys.verify("ak_abc") end
        assert_raise ArgumentError, fn -> ApiKeys.verify(nil) end
      end
    end

    test "is refused before an invalid name is answered" do
      put_prefix("")

      assert_raise ArgumentError, fn -> ApiKeys.create(@actor, "") end
    end

    test "raises from regenerate, and the key keeps its secret" do
      {:ok, key, _secret} = ApiKeys.create(@actor, "sensor")
      row = Repo.get!(Key, key.id)

      for prefix <- ["", nil, :ak_, 123, ~c"ak_"] do
        put_prefix(prefix)

        assert_raise ArgumentError, ~r/non-empty string/, fn ->
          ApiKeys.regenerate(@actor, key.id)
        end
      end

      assert Repo.get!(Key, key.id) == row
    end

    test "is refused by regenerate before a bad actor or an unknown id is" do
      put_prefix("")

      # A bad actor raises an ArgumentError too, so the message shows which check came first.
      assert_raise ArgumentError, ~r/non-empty string/, fn -> ApiKeys.regenerate("", "abc") end
    end

    test "raises from export_key, and no event is written" do
      {:ok, key, _secret} = ApiKeys.create(@actor, "sensor")
      row = Repo.get!(Key, key.id)
      events = Repo.aggregate(Event, :count)

      for prefix <- ["", nil, :ak_, 123, ~c"ak_"] do
        put_prefix(prefix)

        assert_raise ArgumentError, ~r/non-empty string/, fn ->
          ApiKeys.export_key(@actor, key.id)
        end
      end

      assert Repo.get!(Key, key.id) == row
      assert Repo.aggregate(Event, :count) == events
    end

    test "is refused by export_key before a bad actor, an unknown id or bad notes are" do
      put_prefix("")

      # A bad actor raises an ArgumentError too, so the message shows which check came first.
      assert_raise ArgumentError, ~r/non-empty string/, fn ->
        ApiKeys.export_key("", "abc", nil)
      end
    end

    test "raises from import_key, and nothing is written" do
      {:ok, key, _secret} = ApiKeys.create(@actor, "sensor")
      {:ok, record} = ApiKeys.export_key(@actor, key.id)
      {:ok, _key, _new_secret} = ApiKeys.regenerate(@actor, key.id)
      counts = {Repo.aggregate(Key, :count), Repo.aggregate(Event, :count)}

      for prefix <- ["", nil, :ak_, 123, ~c"ak_"] do
        put_prefix(prefix)

        assert_raise ArgumentError, ~r/non-empty string/, fn ->
          ApiKeys.import_key(@actor, record)
        end
      end

      assert {Repo.aggregate(Key, :count), Repo.aggregate(Event, :count)} == counts
    end

    test "is refused by import_key before a bad actor or a bad record is" do
      put_prefix("")

      # A bad actor raises an ArgumentError too, so the message shows which check came first.
      assert_raise ArgumentError, ~r/non-empty string/, fn -> ApiKeys.import_key("", nil) end
    end

    test "stops the application starting" do
      put_prefix("")

      # The check comes before any child is started, so calling start/2 in the running test
      # application starts nothing.
      assert_raise ArgumentError, ~r/non-empty string/, fn ->
        ApiKeys.Application.start(:normal, [])
      end

      assert is_pid(Process.whereis(ApiKeys.Repo))
    end
  end
end
