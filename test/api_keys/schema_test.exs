defmodule ApiKeys.SchemaTest do
  use ExUnit.Case, async: true

  alias ApiKeys.Repo
  alias ApiKeys.Schema.Event
  alias ApiKeys.Schema.Key
  alias Ecto.Adapters.SQL.Sandbox

  setup do
    :ok = Sandbox.checkout(Repo)
  end

  # A distinct 64-character hex string per call, shaped like a SHA-256 hash.
  defp random_hash, do: Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

  defp insert_key!(fields \\ []) do
    defaults = [name: "sensor", secret_hint: "3f9a", secret_hash: random_hash()]
    Repo.insert!(struct!(Key, Keyword.merge(defaults, fields)))
  end

  defp insert_event!(key, fields \\ []) do
    defaults = [key_id: key.id, action: :created, actor: "admin@example.com", details: %{}]
    Repo.insert!(struct!(Event, Keyword.merge(defaults, fields)))
  end

  describe "api_keys" do
    test "a key gets a UUID id, defaults and epoch-second timestamps" do
      before = System.os_time(:second)
      inserted = insert_key!()
      key = Repo.get!(Key, inserted.id)

      assert {:ok, _} = Ecto.UUID.cast(key.id)
      assert key.name == "sensor"
      assert key.description == ""
      assert key.state == :active
      assert key.secret_hint == "3f9a"
      assert key.last_used_at == nil
      assert key.expires_at == nil
      assert is_integer(key.inserted_at) and key.inserted_at >= before
      assert key.updated_at == key.inserted_at
    end

    test "every field is read back as written" do
      hash = random_hash()

      inserted =
        insert_key!(
          name: "billing importer",
          description: "nightly import from the billing system",
          state: :suspended,
          secret_hint: "b20e",
          secret_hash: hash,
          last_used_at: 1_800_000_000,
          # Past 2038, so it only fits in a big integer.
          expires_at: 4_102_444_800
        )

      key = Repo.get!(Key, inserted.id)

      assert key.name == "billing importer"
      assert key.description == "nightly import from the billing system"
      assert key.state == :suspended
      assert key.secret_hint == "b20e"
      assert key.secret_hash == hash
      assert key.last_used_at == 1_800_000_000
      assert key.expires_at == 4_102_444_800
    end

    test "each stored state is read back as an atom" do
      for state <- [:active, :suspended, :retired] do
        inserted = insert_key!(state: state)
        assert Repo.get!(Key, inserted.id).state == state
      end
    end

    test "expired is not a state that can be stored" do
      assert_raise Ecto.ChangeError, fn -> insert_key!(state: :expired) end
    end

    test "two keys may share a name and a secret hint" do
      first = insert_key!(name: "sensor", secret_hint: "3f9a")
      second = insert_key!(name: "sensor", secret_hint: "3f9a")

      assert first.id != second.id
    end

    test "two keys may not share a secret hash" do
      hash = random_hash()
      insert_key!(secret_hash: hash)

      assert_raise Ecto.ConstraintError, fn -> insert_key!(secret_hash: hash) end
    end

    test "a key can be found by its secret hash" do
      hash = random_hash()
      inserted = insert_key!(secret_hash: hash)

      assert Repo.get_by!(Key, secret_hash: hash).id == inserted.id
    end

    test "a name is required" do
      # The database refuses it, and each adapter raises its own error for that:
      # "not_null_violation" on PostgreSQL, "NOT NULL constraint failed" on SQLite.
      # Both name the column: `column "name"` and `api_keys.name`.
      message = Exception.message(catch_error(insert_key!(name: nil)))

      assert message =~ ~r/not[_ ]null/i
      assert message =~ ~r/column "name"|api_keys\.name/
    end

    test "the secret hash stays out of an inspected key" do
      key = insert_key!(secret_hash: random_hash())

      refute inspect(key) =~ key.secret_hash
    end
  end

  describe "api_key_events" do
    test "an event gets an integer id and an epoch-second time, and no updated time" do
      before = System.os_time(:second)
      key = insert_key!()
      inserted = insert_event!(key)
      event = Repo.get!(Event, inserted.id)

      assert is_integer(event.id)
      assert event.key_id == key.id
      assert event.action == :created
      assert event.actor == "admin@example.com"
      assert is_integer(event.inserted_at) and event.inserted_at >= before
      refute Map.has_key?(event, :updated_at)
    end

    test "an actor longer than 255 characters is stored whole" do
      key = insert_key!()
      actor = "https://idp.example.com/identities/" <> String.duplicate("a", 1_000)
      inserted = insert_event!(key, actor: actor)

      assert Repo.get!(Event, inserted.id).actor == actor
    end

    test "details are read back as a map with string keys" do
      key = insert_key!()

      details = %{
        "name" => %{"from" => "sensor", "to" => "sensor 2"},
        "expires_at" => nil
      }

      inserted = insert_event!(key, action: :updated, details: details)

      assert Repo.get!(Event, inserted.id).details == details
    end

    test "each action is read back as an atom" do
      key = insert_key!()

      for action <- [:created, :suspended, :unsuspended, :retired, :regenerated, :updated] do
        inserted = insert_event!(key, action: action)
        assert Repo.get!(Event, inserted.id).action == action
      end
    end

    test "an unknown action cannot be stored" do
      key = insert_key!()

      assert_raise Ecto.ChangeError, fn -> insert_event!(key, action: :deleted) end
    end

    test "events of a key get increasing ids" do
      key = insert_key!()
      first = insert_event!(key, action: :created)
      second = insert_event!(key, action: :suspended)

      assert second.id > first.id
    end

    test "an event must refer to an existing key" do
      missing = %Key{id: Ecto.UUID.generate()}

      assert_raise Ecto.ConstraintError, fn -> insert_event!(missing) end
    end

    test "a key with events cannot be deleted" do
      key = insert_key!()
      insert_event!(key)

      assert_raise Ecto.ConstraintError, fn -> Repo.delete!(key) end
      assert Repo.get!(Key, key.id)
    end
  end
end
