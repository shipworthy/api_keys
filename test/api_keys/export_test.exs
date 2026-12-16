defmodule ApiKeys.ExportTest do
  use ExUnit.Case, async: true

  import Ecto.Query

  alias ApiKeys.Repo
  alias ApiKeys.Schema.Event
  alias ApiKeys.Schema.Key

  # Who exports. Keys are created by someone else, so an event's actor shows who it is from.
  @actor "admin@example.com"
  @creator "creator@example.com"

  # The fields of an export record, sorted.
  @fields ~w(description expires_at export_notes format_version name prefix secret_hash
             secret_hint source_id)

  setup do
    :ok = ApiKeys.TestSandbox.checkout()
  end

  # The key and the secret it was created with.
  defp create!(lifetime \\ nil) do
    {:ok, key, secret} = ApiKeys.create(@creator, "sensor", "on the roof", lifetime)
    {key, secret}
  end

  # Writes columns of a key directly, to put it where no function can: retired with no
  # event, already expired, or last changed an hour ago.
  defp set!(key, fields) do
    {1, _} = Repo.update_all(from(k in Key, where: k.id == ^key.id), set: fields)
    :ok
  end

  defp stored(key), do: Repo.get!(Key, key.id)

  defp events_of(key) do
    Repo.all(from e in Event, where: e.key_id == ^key.id, order_by: e.id)
  end

  # The number of rows in each table, as {keys, events}. Tests compare it before and after a
  # call, so they do not depend on the tables being empty to begin with.
  defp row_counts, do: {Repo.aggregate(Key, :count), Repo.aggregate(Event, :count)}

  defp an_hour_ago, do: System.os_time(:second) - 3_600

  defp sha256_hex(text), do: Base.encode16(:crypto.hash(:sha256, text), case: :lower)

  # Exporting the key answers the error, and neither the key nor any other row changes. The
  # row is given an older updated_at first: the call sets updated_at to itself before it
  # refuses, and a key that was created in this second would not show a time that moved.
  defp assert_refused(key, reason, notes \\ "") do
    set!(key, updated_at: an_hour_ago())
    row = stored(key)
    before = row_counts()

    assert ApiKeys.export_key(@actor, key.id, notes) == {:error, reason}
    assert stored(key) == row
    assert row_counts() == before
  end

  describe "the record" do
    test "is a map of exactly the nine fields, with string keys" do
      {key, _secret} = create!()

      assert {:ok, record} = ApiKeys.export_key(@actor, key.id)
      assert is_map(record)
      refute is_struct(record)
      assert record |> Map.keys() |> Enum.sort() == @fields
    end

    test "holds the key as it is stored, with the format version, the prefix and the key's id" do
      {key, "ak_" <> random} = create!(3_600)
      row = stored(key)

      assert {:ok, record} = ApiKeys.export_key(@actor, key.id)

      assert record == %{
               "format_version" => 1,
               "prefix" => "ak_",
               "source_id" => key.id,
               "name" => "sensor",
               "description" => "on the roof",
               "secret_hint" => row.secret_hint,
               "secret_hash" => row.secret_hash,
               "expires_at" => row.expires_at,
               "export_notes" => ""
             }

      # The version is the integer 1, and not 1.0, which == would let through.
      assert record["format_version"] === 1

      # The hash and the hint are those of the secret the sender holds.
      assert record["secret_hash"] == sha256_hex(random)
      assert record["secret_hash"] =~ ~r/\A[0-9a-f]{64}\z/
      assert record["secret_hint"] == binary_part(random, 0, 4)
    end

    test "has the end time of a key with a lifetime, and not the lifetime" do
      {key, _secret} = create!(3_600)

      assert {:ok, record} = ApiKeys.export_key(@actor, key.id)
      assert record["expires_at"] == key.expires_at
      assert record["expires_at"] == key.inserted_at + 3_600
    end

    test "has nil for the expiry of a key that never expires" do
      {key, _secret} = create!()

      assert {:ok, record} = ApiKeys.export_key(@actor, key.id)
      assert Map.fetch!(record, "expires_at") == nil
    end

    test "has the key's id in lower case with hyphens, whatever the case of the id given" do
      {key, _secret} = create!()

      assert {:ok, record} = ApiKeys.export_key(@actor, String.upcase(key.id))
      assert record["source_id"] == key.id
      assert Ecto.UUID.cast(record["source_id"]) == {:ok, record["source_id"]}
    end

    test "carries the notes as given, and an empty string when none are" do
      {key, _secret} = create!()

      assert {:ok, with_notes} = ApiKeys.export_key(@actor, key.id, "eu-west to us-east")
      assert {:ok, without} = ApiKeys.export_key(@actor, key.id)

      assert with_notes["export_notes"] == "eu-west to us-east"
      assert without["export_notes"] == ""
      # Nothing else differs: the key did not change between the two.
      assert %{with_notes | "export_notes" => ""} == without
    end

    test "has the name and the description the key has now, after an update" do
      {key, _secret} = create!()
      {:ok, _updated} = ApiKeys.update(@actor, key.id, "mast", "on the mast")

      assert {:ok, record} = ApiKeys.export_key(@actor, key.id)
      assert record["name"] == "mast"
      assert record["description"] == "on the mast"
    end

    test "has the hash and the hint the key has now, after a regenerate" do
      {key, _old} = create!()
      {:ok, _regenerated, "ak_" <> random} = ApiKeys.regenerate(@actor, key.id)

      assert {:ok, record} = ApiKeys.export_key(@actor, key.id)
      assert record["secret_hash"] == sha256_hex(random)
      assert record["secret_hint"] == binary_part(random, 0, 4)
    end
  end

  describe "through JSON" do
    test "the record comes back as it went in" do
      description = "line one\nline two\n\ttabbed, “quoted” – ünïcödé 東京 😀"
      {:ok, key, _secret} = ApiKeys.create(@creator, "Fühler 東京", description, 3_600)

      assert {:ok, record} = ApiKeys.export_key(@actor, key.id, "eu-west → us-east\nby hand")

      assert record |> Jason.encode!() |> Jason.decode!() == record
      assert record["name"] == "Fühler 東京"
      assert record["description"] == description
    end

    test "so does the record of a key that never expires, with no notes" do
      {key, _secret} = create!()

      assert {:ok, record} = ApiKeys.export_key(@actor, key.id)

      decoded = record |> Jason.encode!() |> Jason.decode!()
      assert decoded == record
      assert Map.fetch!(decoded, "expires_at") == nil
      assert decoded["format_version"] === 1
    end
  end

  describe "the secret" do
    test "is not in the record: its hint is the only part of it there" do
      {key, "ak_" <> random = secret} = create!(60)

      assert {:ok, record} = ApiKeys.export_key(@actor, key.id, "eu-west to us-east")
      text = inspect(record, limit: :infinity, printable_limit: :infinity)

      # Nothing is hidden from inspect: the hash is there to be read.
      assert text =~ record["secret_hash"]
      assert text =~ binary_part(random, 0, 4)

      refute text =~ secret
      refute text =~ random
      refute text =~ binary_part(random, 0, 8)
    end
  end

  describe "the exported event" do
    test "is the one event written, with the actor, the notes and the time of the export" do
      {key, _secret} = create!()
      # An older time, so that the event's time is seen not to be the key's updated_at.
      set!(key, updated_at: an_hour_ago())
      from = System.os_time(:second)

      assert {:ok, _record} = ApiKeys.export_key(@actor, key.id, "eu-west to us-east")

      assert [created, event] = events_of(key)
      assert created.action == :created
      assert created.actor == @creator
      assert event.action == :exported
      assert event.actor == @actor
      assert event.details == %{"export_notes" => "eu-west to us-east"}
      assert event.inserted_at in from..System.os_time(:second)
      assert event.inserted_at > stored(key).updated_at
    end

    test "holds an empty string for the notes when none are given" do
      {key, _secret} = create!()

      assert {:ok, _record} = ApiKeys.export_key(@actor, key.id)
      assert [_created, event] = events_of(key)
      assert event.details == %{"export_notes" => ""}
    end

    test "stores the actor as given, untrimmed" do
      {key, _secret} = create!()

      assert {:ok, _record} = ApiKeys.export_key(" admin@example.com ", key.id)
      assert [_created, event] = events_of(key)
      assert event.actor == " admin@example.com "
    end

    test "is written for each export of a key" do
      {key, _secret} = create!()

      assert {:ok, first} = ApiKeys.export_key(@actor, key.id, "to us-east")
      assert {:ok, second} = ApiKeys.export_key(@actor, key.id, "to ap-south")

      assert [_created, first_event, second_event] = events_of(key)
      assert first_event.action == :exported
      assert second_event.action == :exported
      assert first_event.details == %{"export_notes" => "to us-east"}
      assert second_event.details == %{"export_notes" => "to ap-south"}

      # Both records are of the same key, with the same hash.
      assert first["secret_hash"] == second["secret_hash"]
      assert first["source_id"] == second["source_id"]
    end

    test "does not hold the hash: it is in no column of any event" do
      {key, _secret} = create!()

      assert {:ok, record} = ApiKeys.export_key(@actor, key.id, "eu-west to us-east")

      %{rows: rows} = Repo.query!("SELECT * FROM api_key_events")
      events = inspect(rows, limit: :infinity, printable_limit: :infinity)

      # The rows were read: the notes are in them.
      assert events =~ "eu-west to us-east"
      refute events =~ record["secret_hash"]
      refute String.downcase(events) =~ record["secret_hash"]
    end

    test "is read back by list_events, newest first" do
      {key, _secret} = create!()

      assert {:ok, _record} = ApiKeys.export_key(@actor, key.id, "eu-west to us-east")

      assert [exported, created] = ApiKeys.list_events(key.id)
      assert exported.action == :exported
      assert exported.details == %{"export_notes" => "eu-west to us-east"}
      assert created.action == :created
    end
  end

  describe "exporting is not a change to the key:" do
    test "the row is as it was, and one event is the only row added" do
      {key, _secret} = create!(3_600)
      set!(key, last_used_at: an_hour_ago(), updated_at: an_hour_ago())
      row = stored(key)
      {keys, events} = row_counts()

      assert {:ok, _record} = ApiKeys.export_key(@actor, key.id)

      assert stored(key) == row
      assert stored(key).updated_at == row.updated_at
      assert row_counts() == {keys, events + 1}
    end

    test "get answers the key as it did before" do
      {key, _secret} = create!()
      set!(key, updated_at: an_hour_ago())
      before = ApiKeys.get(key.id)

      assert {:ok, _record} = ApiKeys.export_key(@actor, key.id)
      assert ApiKeys.get(key.id) == before
    end

    test "the secret still verifies" do
      {key, secret} = create!()

      assert {:ok, _record} = ApiKeys.export_key(@actor, key.id)
      assert {:ok, verified} = ApiKeys.verify(secret)
      assert verified.id == key.id
    end
  end

  describe "a key that cannot be exported" do
    test "answers :retired when it is retired" do
      {key, _secret} = create!()
      {:ok, _retired} = ApiKeys.retire(@actor, key.id)

      assert_refused(key, :retired)
    end

    test "answers :retired when it is retired and past its expiry" do
      {key, _secret} = create!(60)
      set!(key, state: :retired, expires_at: an_hour_ago())

      assert_refused(key, :retired)
    end

    test "answers :expired when it has expired" do
      {key, _secret} = create!(60)
      set!(key, expires_at: an_hour_ago())

      assert_refused(key, :expired)
    end

    test "answers :expired one second after its expiry" do
      # The other half of the boundary, a key that still works in its expiry second, is
      # tested through Key.applied_state/2: against the real clock it would depend on the
      # second not turning over between the write and the call.
      {key, _secret} = create!(60)
      set!(key, expires_at: System.os_time(:second) - 1)

      assert_refused(key, :expired)
    end

    test "answers :suspended when it is suspended" do
      {key, _secret} = create!()
      {:ok, _suspended} = ApiKeys.suspend(@actor, key.id)

      assert_refused(key, :suspended)
    end

    test "answers :suspended when it is suspended and its expiry is still ahead" do
      {key, _secret} = create!(3_600)
      set!(key, state: :suspended)

      assert_refused(key, :suspended)
    end

    test "answers :expired, by the state that applies, when it is suspended and past its expiry" do
      {key, _secret} = create!(60)
      set!(key, state: :suspended, expires_at: an_hour_ago())

      assert_refused(key, :expired)
    end

    test "is exported once it is unsuspended" do
      {key, _secret} = create!()
      {:ok, _suspended} = ApiKeys.suspend(@actor, key.id)
      assert ApiKeys.export_key(@actor, key.id) == {:error, :suspended}

      {:ok, _unsuspended} = ApiKeys.unsuspend(@actor, key.id)

      assert {:ok, record} = ApiKeys.export_key(@actor, key.id)
      assert record["source_id"] == key.id
    end

    test "is exported when its expiry is still ahead" do
      {key, _secret} = create!(3_600)

      assert {:ok, record} = ApiKeys.export_key(@actor, key.id)
      assert record["expires_at"] == key.expires_at
    end
  end

  describe "an id that matches no key" do
    test "answers :not_found for an unknown UUID" do
      create!()
      before = row_counts()

      assert ApiKeys.export_key(@actor, Ecto.UUID.generate()) == {:error, :not_found}
      assert row_counts() == before
    end

    test "answers :not_found for an id that is not a UUID, and does not raise" do
      create!()
      before = row_counts()

      for id <- ["abc", "", "not-a-uuid", "123e4567-e89b-12d3-a456-42661417400", nil, 123, :id] do
        assert ApiKeys.export_key(@actor, id) == {:error, :not_found}
      end

      # 16 arbitrary bytes are a UUID in its raw form, and match no key.
      assert ApiKeys.export_key(@actor, "abcdefghijklmnop") == {:error, :not_found}
      assert row_counts() == before
    end
  end

  describe "the key is answered before the notes:" do
    # Notes that would be answered with :invalid_notes for a key that can be exported, one
    # for each way of being bad.
    @bad_notes [String.duplicate("a", 5_001), nil, <<0xFF, 0xFE>>, "going\0east"]

    test "bad notes for an active key answer :invalid_notes" do
      {key, _secret} = create!()

      for notes <- @bad_notes do
        assert_refused(key, :invalid_notes, notes)
      end
    end

    test "with an unknown id, :not_found" do
      create!()
      before = row_counts()

      for notes <- @bad_notes do
        assert ApiKeys.export_key(@actor, Ecto.UUID.generate(), notes) == {:error, :not_found}
        assert ApiKeys.export_key(@actor, "not-a-uuid", notes) == {:error, :not_found}
      end

      assert row_counts() == before
    end

    test "with a retired key, :retired" do
      {key, _secret} = create!()
      set!(key, state: :retired)

      for notes <- @bad_notes do
        assert_refused(key, :retired, notes)
      end
    end

    test "with an expired key, :expired" do
      {key, _secret} = create!(60)
      set!(key, expires_at: an_hour_ago())

      for notes <- @bad_notes do
        assert_refused(key, :expired, notes)
      end
    end

    test "with a suspended key, :suspended" do
      {key, _secret} = create!()
      set!(key, state: :suspended)

      for notes <- @bad_notes do
        assert_refused(key, :suspended, notes)
      end
    end
  end

  describe "the notes" do
    test "may have 5,000 characters, counted in code points and not in bytes" do
      {key, _secret} = create!()

      # One, two and four bytes to the code point.
      for character <- ["a", "é", "😀"] do
        notes = String.duplicate(character, 5_000)

        assert {:ok, record} = ApiKeys.export_key(@actor, key.id, notes)
        assert record["export_notes"] == notes
        assert List.last(events_of(key)).details == %{"export_notes" => notes}
      end
    end

    test "of 5,001 characters are refused, and nothing is written" do
      {key, _secret} = create!()

      for character <- ["a", "é", "😀"] do
        assert_refused(key, :invalid_notes, String.duplicate(character, 5_001))
      end
    end

    test "that are not a string are refused, and nothing is raised" do
      {key, _secret} = create!()

      for notes <- [nil, 123, :notes, ~c"notes", ["notes"], %{"notes" => "x"}] do
        assert_refused(key, :invalid_notes, notes)
      end
    end

    test "that are not valid UTF-8, or hold a NUL byte, are refused" do
      {key, _secret} = create!()

      for notes <- [<<0xFF, 0xFE>>, "going " <> <<0xC3>>, "going\0east", <<0>>] do
        assert_refused(key, :invalid_notes, notes)
      end
    end

    test "are kept as given, not trimmed, in the record and in the event" do
      {key, _secret} = create!()
      notes = "  eu-west to us-east \n"

      assert {:ok, record} = ApiKeys.export_key(@actor, key.id, notes)
      assert record["export_notes"] == notes
      assert [_created, event] = events_of(key)
      assert event.details == %{"export_notes" => notes}
    end

    test "may be several lines, and only whitespace" do
      {key, _secret} = create!()

      for notes <- ["first line\nsecond line\n\tthird", " ", "\n"] do
        assert {:ok, record} = ApiKeys.export_key(@actor, key.id, notes)
        assert record["export_notes"] == notes
      end
    end
  end

  describe "a bad actor" do
    test "raises, and nothing is written" do
      {key, secret} = create!()
      row = stored(key)
      before = row_counts()

      for actor <- [nil, 123, :admin, ~c"admin", <<0xFF, 0xFE>>, "admin\0", "", " \t\n"] do
        assert_raise ArgumentError, ~r/\Athe actor must/, fn ->
          ApiKeys.export_key(actor, key.id)
        end
      end

      assert stored(key) == row
      assert row_counts() == before
      assert {:ok, _key} = ApiKeys.verify(secret)
    end

    test "raises before the id and the notes are looked at" do
      assert_raise ArgumentError, ~r/actor must not be empty/, fn ->
        ApiKeys.export_key("", "not-a-uuid", nil)
      end

      {key, _secret} = create!()
      set!(key, state: :suspended)

      assert_raise ArgumentError, ~r/actor must not be empty/, fn ->
        ApiKeys.export_key("", key.id, nil)
      end
    end
  end
end
