defmodule ApiKeys.SchemaTest do
  use ExUnit.Case, async: true

  import Ecto.Query, only: [from: 2]

  alias ApiKeys.Repo
  alias ApiKeys.Schema.Event
  alias ApiKeys.Schema.Key

  setup do
    :ok = ApiKeys.TestSandbox.checkout()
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

  describe "the state that applies to a key" do
    @now 1_800_000_000

    test "is the stored state for a key that never expires" do
      for state <- [:active, :suspended, :retired] do
        assert Key.applied_state(%Key{state: state, expires_at: nil}, @now) == state
      end
    end

    test "a key works through its expiry second and is expired after it" do
      assert Key.applied_state(%Key{state: :active, expires_at: @now + 1}, @now) == :active
      assert Key.applied_state(%Key{state: :active, expires_at: @now}, @now) == :active
      assert Key.applied_state(%Key{state: :active, expires_at: @now - 1}, @now) == :expired
    end

    test "expired wins over suspended" do
      assert Key.applied_state(%Key{state: :suspended, expires_at: @now}, @now) == :suspended
      assert Key.applied_state(%Key{state: :suspended, expires_at: @now - 1}, @now) == :expired
    end

    test "retired wins over expired" do
      assert Key.applied_state(%Key{state: :retired, expires_at: @now - 1}, @now) == :retired
    end
  end

  # The same rule as a query condition, which ApiKeys.list/1 filters with. The time is an
  # argument here, so a key can be put exactly on its expiry second, which a test through
  # list/1 could only do by waiting for the clock.
  describe "the state that applies to a key, as a query condition" do
    # A key in every stored state, with its expiry in every place around @now.
    defp keys_around_now do
      for state <- [:active, :suspended, :retired],
          expires_at <- [nil, @now - 1, @now, @now + 1] do
        insert_key!(state: state, expires_at: expires_at)
      end
    end

    # The ids of the keys among `keys` that the condition for `states` finds at @now.
    defp found(keys, states) do
      ids = Enum.map(keys, & &1.id)
      query = from k in Key, where: k.id in ^ids, where: ^Key.applied_state_in(states, @now)

      query |> Repo.all() |> Enum.map(& &1.id) |> Enum.sort()
    end

    # The ids of the keys among `keys` to which applied_state/2 gives one of `states`.
    defp applying(keys, states) do
      keys
      |> Enum.filter(&(Key.applied_state(&1, @now) in states))
      |> Enum.map(& &1.id)
      |> Enum.sort()
    end

    test "finds the keys that applied_state/2 gives the state" do
      keys = keys_around_now()

      for {state, count} <- [active: 3, suspended: 3, retired: 4, expired: 2] do
        assert found(keys, [state]) == applying(keys, [state])
        # So that the two do not agree by both finding nothing.
        assert length(found(keys, [state])) == count
      end
    end

    test "a key works through its expiry second and is expired after it" do
      for state <- [:active, :suspended] do
        ahead = insert_key!(state: state, expires_at: @now + 1)
        on_it = insert_key!(state: state, expires_at: @now)
        past = insert_key!(state: state, expires_at: @now - 1)
        keys = [ahead, on_it, past]

        assert found(keys, [state]) == Enum.sort([ahead.id, on_it.id])
        assert found(keys, [:expired]) == [past.id]
      end
    end

    test "retired wins over expired" do
      key = insert_key!(state: :retired, expires_at: @now - 1)

      assert found([key], [:retired]) == [key.id]
      assert found([key], [:expired]) == []
    end

    test "a key that never expires is found under its stored state only" do
      for state <- [:active, :suspended, :retired] do
        key = insert_key!(state: state, expires_at: nil)

        assert found([key], [state]) == [key.id]
        assert found([key], [:active, :suspended, :retired, :expired] -- [state]) == []
      end
    end

    test "several states find the keys of any of them" do
      keys = keys_around_now()

      for states <- [[:active, :suspended], [:active, :expired], [:retired, :expired, :active]] do
        assert found(keys, states) == applying(keys, states)
      end

      every_state = [:active, :suspended, :retired, :expired]
      assert found(keys, every_state) == Enum.sort(Enum.map(keys, & &1.id))
    end

    test "every key is found under exactly one state" do
      keys = keys_around_now()

      for key <- keys do
        states =
          Enum.filter([:active, :suspended, :retired, :expired], &(found([key], [&1]) != []))

        assert states == [Key.applied_state(key, @now)]
      end
    end
  end

  # When a use of a key is recorded: the rule ApiKeys.verify/1 asks of the row it has read,
  # and the same rule in the update it then runs. The time is an argument here, so a row can
  # be put exactly a minute back, which a test through verify/1 could only do by racing the
  # clock.
  describe "recording a key's last use" do
    # Runs the update for the key at @now, with the key's own hash unless another is given.
    # Answers how many rows it changed.
    defp record_use(key, hash \\ nil) do
      update = Key.last_use_update(key.id, hash || key.secret_hash, @now)
      {count, nil} = Repo.update_all(update, [])
      count
    end

    defp stored(key), do: Repo.get!(Key, key.id)

    test "a use is due when none is recorded, or the one recorded is more than a minute old" do
      for {last_used_at, due?} <- [
            {nil, true},
            {@now - 3_600, true},
            {@now - 61, true},
            {@now - 60, false},
            {@now - 59, false},
            {@now, false},
            # As after the clock was set back.
            {@now + 5, false}
          ] do
        key = insert_key!(last_used_at: last_used_at)

        assert Key.last_use_due?(key, @now) == due?
        # The update agrees with the function, row by row.
        assert record_use(key) == if(due?, do: 1, else: 0)
        assert stored(key).last_used_at == if(due?, do: @now, else: last_used_at)
      end
    end

    test "the update changes last_used_at and nothing else" do
      key =
        insert_key!(
          description: "on the roof",
          last_used_at: @now - 3_600,
          expires_at: @now + 3_600,
          inserted_at: @now - 7_200,
          updated_at: @now - 7_200
        )

      was = stored(key)

      assert record_use(key) == 1
      assert stored(key) == %{was | last_used_at: @now}
    end

    test "the update needs the hash the key has" do
      key = insert_key!()
      other = insert_key!()

      assert record_use(key, random_hash()) == 0
      assert record_use(key, other.secret_hash) == 0
      assert stored(key).last_used_at == nil
      assert stored(other).last_used_at == nil
    end

    test "the update needs the id as well as the hash" do
      key = insert_key!()
      update = Key.last_use_update(Ecto.UUID.generate(), key.secret_hash, @now)

      assert Repo.update_all(update, []) == {0, nil}
      assert stored(key).last_used_at == nil
    end

    test "the update changes no other key" do
      key = insert_key!()
      other = insert_key!()

      assert record_use(key) == 1
      assert stored(other).last_used_at == nil
    end

    # Of several calls that read the same old time, one writes. Shown here without a race:
    # the second update finds the time the first one wrote.
    test "run twice at one time, the second update changes nothing" do
      key = insert_key!(last_used_at: @now - 3_600)

      assert record_use(key) == 1
      assert record_use(key) == 0
    end

    # On purpose. verify/1 answers from the row it read. A key that is suspended or retired,
    # or passes its expiry, between that read and the write was still used, and the use is
    # recorded. A condition on the state here would lose it.
    test "the update does not look at the state or the expiry" do
      for fields <- [
            [state: :suspended],
            [state: :retired],
            [state: :active, expires_at: @now - 1],
            [state: :suspended, expires_at: @now - 1]
          ] do
        key = insert_key!(fields)

        assert Key.applied_state(key, @now) != :active
        assert record_use(key) == 1
        assert stored(key).last_used_at == @now
      end
    end
  end

  describe "the name and description changeset" do
    defp name_errors(name) do
      Keyword.get_values(Key.changeset(%Key{}, name, "").errors, :name)
    end

    defp description_errors(description) do
      Keyword.get_values(Key.changeset(%Key{}, "sensor", description).errors, :description)
    end

    test "trims the name and keeps the description as given" do
      changeset = Key.changeset(%Key{}, "  sensor \n", "  on the roof  ")

      assert changeset.valid?
      assert changeset.changes == %{name: "sensor", description: "  on the roof  "}
    end

    test "keeps a description of spaces" do
      changeset = Key.changeset(%Key{}, "sensor", "   ")

      assert changeset.valid?
      assert changeset.changes.description == "   "
    end

    test "refuses a name that is blank once trimmed" do
      for name <- ["", "   ", "\t\n"] do
        refute Key.changeset(%Key{}, name, "").valid?
      end
    end

    test "counts the name's code points, on the trimmed name" do
      assert Key.changeset(%Key{}, String.duplicate("a", 50), "").valid?
      assert Key.changeset(%Key{}, " " <> String.duplicate("a", 50) <> " ", "").valid?
      assert Key.changeset(%Key{}, String.duplicate("é", 25), "").valid?

      refute Key.changeset(%Key{}, String.duplicate("a", 51), "").valid?
      refute Key.changeset(%Key{}, String.duplicate("é", 25) <> "́", "").valid?
    end

    test "refuses a name with a control character" do
      for name <- ["sen\0sor", "sen\nsor", "sen\tsor", "\e[31msensor", "sen\x7Fsor"] do
        assert [{"must not contain control characters", _}] = name_errors(name)
      end
    end

    test "accepts a name whose only control characters are whitespace at the ends" do
      changeset = Key.changeset(%Key{}, "\tsensor\r\n", "")

      assert changeset.valid?
      assert changeset.changes.name == "sensor"
    end

    test "refuses a name that is not a string of valid UTF-8" do
      for name <- [nil, 123, :sensor, <<0xFF>>] do
        assert [{"must be a string of valid UTF-8", _}] = name_errors(name)
      end
    end

    test "has no changes when the name, once trimmed, and the description match the key's" do
      key = %Key{name: "sensor", description: "on the roof"}
      changeset = Key.changeset(key, " sensor ", "on the roof")

      assert changeset.valid?
      assert changeset.changes == %{}
    end

    test "accepts a description of 10,000 code points, whatever their size in bytes" do
      for character <- ["a", "é", "😀"] do
        description = String.duplicate(character, 10_000)
        changeset = Key.changeset(%Key{}, "sensor", description)

        assert changeset.valid?
        assert changeset.changes.description == description
      end
    end

    test "accepts an empty description, and one with newlines and tabs" do
      assert Key.changeset(%Key{}, "sensor", "").valid?
      assert Key.changeset(%Key{}, "sensor", "line one\n\tline two").valid?
    end

    test "refuses a description that is over the cap" do
      # The fourth is "e" and a combining accent 5,000 times, and one more accent: 5,000
      # graphemes and 10,001 code points.
      for description <- [
            String.duplicate("a", 10_001),
            String.duplicate("a", 10_000) <> " ",
            String.duplicate("😀", 10_001),
            String.duplicate("é", 5_000) <> "́",
            String.duplicate("a", 8_000_000)
          ] do
        assert [{_message, _}] = description_errors(description)
      end
    end

    test "refuses a description that is not a string of valid UTF-8" do
      for description <- [nil, 123, :none, ~c"on the roof", ["on the roof"], <<0xFF>>] do
        assert [{_message, _}] = description_errors(description)
      end
    end

    test "refuses a description with a NUL byte" do
      for description <- ["on the\0roof", "\0", "on the roof\0"] do
        assert [{_message, _}] = description_errors(description)
      end
    end

    test "leaves a bad description out of the changes, and out of its error" do
      changeset = Key.changeset(%Key{}, "sensor", "on the\0roof")

      refute changeset.valid?
      assert changeset.changes == %{name: "sensor"}
      assert [description: {message, count: 10_000}] = changeset.errors
      refute message =~ "roof"
    end

    test "a bad name with a bad description has both errors" do
      # A name that is refused once trimmed, and one that is not a string: the changeset
      # takes a different path for each.
      for name <- ["", nil] do
        changeset = Key.changeset(%Key{}, name, nil)

        assert [_error] = Keyword.get_values(changeset.errors, :name)
        assert [_error] = Keyword.get_values(changeset.errors, :description)
      end
    end

    test "a bad description on a stored key leaves the name's change in place" do
      key = %Key{name: "sensor", description: "on the roof"}
      changeset = Key.changeset(key, "mast", nil)

      refute changeset.valid?
      assert changeset.changes == %{name: "mast"}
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

      for action <- [
            :created,
            :suspended,
            :unsuspended,
            :retired,
            :regenerated,
            :updated,
            :exported,
            :imported
          ] do
        inserted = insert_event!(key, action: action)
        assert Repo.get!(Event, inserted.id).action == action
      end
    end

    test "an exported event is stored and read back, with the notes as its details" do
      key = insert_key!()
      details = %{"export_notes" => "eu-west to us-east"}

      inserted = insert_event!(key, action: :exported, details: details)
      event = Repo.get!(Event, inserted.id)

      assert event.action == :exported
      assert event.details == details

      # In the database the action is the plain string, as the migration's column has it.
      assert %{rows: [["exported"]]} =
               Repo.query!("SELECT action FROM api_key_events WHERE id = #{inserted.id}")
    end

    test "an imported event is stored and read back, with where the copy came from" do
      key = insert_key!()

      details = %{
        "name" => "sensor",
        "description" => "on the roof",
        "secret_hint" => "3f9a",
        "expires_at" => nil,
        "source_id" => Ecto.UUID.generate(),
        "export_notes" => "eu-west to us-east"
      }

      inserted = insert_event!(key, action: :imported, details: details)
      event = Repo.get!(Event, inserted.id)

      assert event.action == :imported
      assert event.details == details

      assert %{rows: [["imported"]]} =
               Repo.query!("SELECT action FROM api_key_events WHERE id = #{inserted.id}")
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
