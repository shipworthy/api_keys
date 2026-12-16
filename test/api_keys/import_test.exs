defmodule ApiKeys.ImportTest do
  use ExUnit.Case, async: true

  import Ecto.Query

  alias ApiKeys.Repo
  alias ApiKeys.Schema.Event
  alias ApiKeys.Schema.Key

  # Who imports. Keys are created and exported by others, so an event's actor shows who it
  # is from.
  @actor "importer@example.com"
  @exporter "exporter@example.com"
  @creator "creator@example.com"

  @notes "eu-west to us-east"

  # The fields of an export record.
  @fields ~w(format_version prefix source_id name description secret_hint secret_hash
             expires_at export_notes)

  setup do
    :ok = ApiKeys.TestSandbox.checkout()
  end

  # An export record that can be imported here, with the key it was exported from, the
  # secret it is the record of, and the secret the source has now.
  #
  # The suite has one database, and there the key a record was exported from still holds
  # the record's hash. On two instances it would be in another database. So the source is
  # regenerated after the export: that gives it another hash, and leaves the record's free,
  # as it is on an instance that has never seen the key.
  defp record!(lifetime \\ nil) do
    {:ok, source, secret} = ApiKeys.create(@creator, "sensor", "on the roof", lifetime)
    {:ok, record} = ApiKeys.export_key(@exporter, source.id, @notes)
    {:ok, source, new_secret} = ApiKeys.regenerate(@creator, source.id)

    %{record: record, source: source, secret: secret, new_secret: new_secret}
  end

  # A record whose hash a key here still has: the key it was exported from, which is not
  # regenerated.
  defp held_record! do
    {:ok, source, _secret} = ApiKeys.create(@creator, "sensor", "on the roof")
    {:ok, record} = ApiKeys.export_key(@exporter, source.id, @notes)

    {record, source}
  end

  # Writes columns of a key directly, to put it where no function can.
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

  defp clock, do: System.os_time(:second)

  # Importing the record answers the error, and no row is written.
  defp assert_refused(record, reason) do
    before = row_counts()

    assert ApiKeys.import_key(@actor, record) == {:error, reason}
    assert row_counts() == before
  end

  # A record is refused as invalid with each of the values in the field, and nothing is
  # written. The record they were put into is then imported, which shows that the one value
  # is what was refused. The answers are compared as a list, so a failure names the value.
  defp assert_invalid(field, values) do
    %{record: record} = record!()
    before = row_counts()

    answers =
      for value <- values, do: {value, ApiKeys.import_key(@actor, Map.put(record, field, value))}

    assert answers == for(value <- values, do: {value, {:error, :invalid_record}})
    assert row_counts() == before
    assert {:ok, _key} = ApiKeys.import_key(@actor, record)
  end

  # The value is taken as it is: the record imports, and the copy is answered.
  defp import_with!(field, value) do
    %{record: record} = record!()

    assert {:ok, copy} = ApiKeys.import_key(@actor, Map.put(record, field, value))
    copy
  end

  describe "the copy" do
    test "is a key of its own: a new id, active, with the time of the import" do
      %{record: record, source: source} = record!()

      t0 = clock()
      assert {:ok, %Key{} = copy} = ApiKeys.import_key(@actor, record)
      t1 = clock()

      assert copy.id != source.id
      assert copy.id != record["source_id"]
      assert Ecto.UUID.cast(copy.id) == {:ok, copy.id}
      assert copy.state == :active
      assert copy.inserted_at in t0..t1
      assert copy.updated_at == copy.inserted_at
    end

    test "takes its name, description, hint and expiry from the record" do
      %{record: record, source: source} = record!(3_600)

      assert {:ok, copy} = ApiKeys.import_key(@actor, record)

      assert copy.name == "sensor"
      assert copy.description == "on the roof"
      assert copy.secret_hint == record["secret_hint"]
      # The end time of the key it was made from, not a lifetime counted from the import.
      assert copy.expires_at == record["expires_at"]
      assert copy.expires_at == source.expires_at
    end

    test "never expires when the record has no expiry" do
      %{record: record} = record!()

      assert {:ok, copy} = ApiKeys.import_key(@actor, record)
      assert copy.expires_at == nil
      assert stored(copy).expires_at == nil
    end

    test "stores the record's hash, and is answered without it" do
      %{record: record} = record!()

      assert {:ok, copy} = ApiKeys.import_key(@actor, record)

      assert copy.secret_hash == nil
      assert stored(copy).secret_hash == record["secret_hash"]
      # The answer is the key and nothing else: there is no secret to return.
      assert ApiKeys.get(copy.id) == copy
      assert copy in ApiKeys.list()
    end

    test "has not been used, though the key it was made from had been" do
      {:ok, source, secret} = ApiKeys.create(@creator, "sensor")
      assert {:ok, _key} = ApiKeys.verify(secret)
      assert is_integer(stored(source).last_used_at)

      {:ok, record} = ApiKeys.export_key(@exporter, source.id)
      {:ok, _source, _new_secret} = ApiKeys.regenerate(@creator, source.id)

      assert {:ok, copy} = ApiKeys.import_key(@actor, record)
      assert copy.last_used_at == nil
      assert stored(copy).last_used_at == nil
    end

    test "is one key and one event more" do
      %{record: record} = record!()
      {keys, events} = row_counts()

      assert {:ok, _copy} = ApiKeys.import_key(@actor, record)
      assert row_counts() == {keys + 1, events + 1}
    end
  end

  describe "from one instance to another:" do
    test "a record taken through JSON is imported, and the secret verifies against the copy" do
      description = "line one\nline two\n\ttabbed, “quoted” – ünïcödé 東京 😀"
      {:ok, source, secret} = ApiKeys.create(@creator, "Fühler 東京", description, 3_600)
      {:ok, record} = ApiKeys.export_key(@exporter, source.id, "von A nach B\n東京")
      json = Jason.encode!(record)
      {:ok, _source, new_secret} = ApiKeys.regenerate(@creator, source.id)

      assert {:ok, copy} = ApiKeys.import_key(@actor, Jason.decode!(json))

      assert copy.name == "Fühler 東京"
      assert copy.description == description
      assert copy.expires_at == source.expires_at

      # The sender's secret is the copy's now, and the source has the one it was given since.
      assert {:ok, verified} = ApiKeys.verify(secret)
      assert verified.id == copy.id
      assert {:ok, verified} = ApiKeys.verify(new_secret)
      assert verified.id == source.id
    end

    test "a use of the secret is recorded on the copy" do
      %{record: record, source: source, secret: secret} = record!()
      {:ok, copy} = ApiKeys.import_key(@actor, record)

      assert {:ok, _key} = ApiKeys.verify(secret)

      assert is_integer(stored(copy).last_used_at)
      assert stored(source).last_used_at == nil
    end

    test "the record of a key that never expires, with no notes, is imported" do
      {:ok, source, secret} = ApiKeys.create(@creator, "sensor")
      {:ok, record} = ApiKeys.export_key(@exporter, source.id)
      json = Jason.encode!(record)
      {:ok, _source, _new_secret} = ApiKeys.regenerate(@creator, source.id)

      assert {:ok, copy} = ApiKeys.import_key(@actor, Jason.decode!(json))

      assert copy.description == ""
      assert copy.expires_at == nil
      assert {:ok, verified} = ApiKeys.verify(secret)
      assert verified.id == copy.id
    end
  end

  describe "nothing follows the copy:" do
    test "suspending it leaves the key it was made from as it was" do
      %{record: record, source: source, secret: secret, new_secret: new_secret} = record!()
      {:ok, copy} = ApiKeys.import_key(@actor, record)
      row = stored(source)

      assert {:ok, _copy} = ApiKeys.suspend(@actor, copy.id)

      assert stored(source) == row
      assert {:error, {:suspended, _copy}} = ApiKeys.verify(secret)
      assert {:ok, _source} = ApiKeys.verify(new_secret)
    end

    test "retiring the key it was made from leaves it working" do
      %{record: record, source: source, secret: secret} = record!()
      {:ok, copy} = ApiKeys.import_key(@actor, record)
      row = stored(copy)

      assert {:ok, _source} = ApiKeys.retire(@creator, source.id)

      assert stored(copy) == row
      assert {:ok, verified} = ApiKeys.verify(secret)
      assert verified.id == copy.id
    end

    test "it can be exported in its turn: the record has its id and the same hash" do
      %{record: record} = record!()
      {:ok, copy} = ApiKeys.import_key(@actor, record)

      assert {:ok, again} = ApiKeys.export_key(@exporter, copy.id, "us-east to ap-south")

      assert again["source_id"] == copy.id
      assert again["secret_hash"] == record["secret_hash"]
      assert again["export_notes"] == "us-east to ap-south"
      # Here the copy holds the hash, so its own record cannot be imported.
      assert_refused(again, :already_exists)
    end
  end

  describe "the imported event" do
    test "is the copy's only event, with the actor, the time and where the copy came from" do
      %{record: record, source: source} = record!(3_600)

      assert {:ok, copy} = ApiKeys.import_key(@actor, record)

      assert [event] = events_of(copy)
      assert event.action == :imported
      assert event.actor == @actor
      assert event.inserted_at == copy.updated_at

      # What a created event holds, with the id of the source key and the notes.
      assert event.details == %{
               "name" => "sensor",
               "description" => "on the roof",
               "secret_hint" => record["secret_hint"],
               "expires_at" => record["expires_at"],
               "source_id" => source.id,
               "export_notes" => @notes
             }

      assert ApiKeys.list_events(copy.id) == [event]
    end

    test "holds nil for the expiry of a copy that never expires, and empty notes as given" do
      {:ok, source, _secret} = ApiKeys.create(@creator, "sensor")
      {:ok, record} = ApiKeys.export_key(@exporter, source.id)
      {:ok, _source, _new_secret} = ApiKeys.regenerate(@creator, source.id)

      assert {:ok, copy} = ApiKeys.import_key(@actor, record)

      assert [%Event{action: :imported, details: details}] = events_of(copy)
      assert details["expires_at"] == nil
      assert details["export_notes"] == ""
      assert details["description"] == ""
    end

    test "stores the actor as given, untrimmed" do
      %{record: record} = record!()

      assert {:ok, copy} = ApiKeys.import_key("  importer@example.com ", record)
      assert [%Event{actor: "  importer@example.com "}] = events_of(copy)
    end

    test "does not copy the events of the key the copy was made from, nor add to them" do
      %{record: record, source: source} = record!()
      events = events_of(source)
      assert Enum.map(events, & &1.action) == [:created, :exported, :regenerated]

      assert {:ok, copy} = ApiKeys.import_key(@actor, record)

      assert events_of(source) == events
      assert Enum.map(events_of(copy), & &1.action) == [:imported]
    end

    test "holds the hint and not the hash: the hash is in no column of any event" do
      %{record: record} = record!()

      assert {:ok, _copy} = ApiKeys.import_key(@actor, record)

      %{rows: rows} = Repo.query!("SELECT * FROM api_key_events")
      events = inspect(rows, limit: :infinity, printable_limit: :infinity)

      # The rows were read: the imported event's own fields are in them.
      assert events =~ "imported"
      assert events =~ record["source_id"]
      assert events =~ record["secret_hint"]
      refute events =~ record["secret_hash"]
      refute String.downcase(events) =~ record["secret_hash"]
    end
  end

  describe "what is not a record at all answers :invalid_record:" do
    test "a value that is not a map" do
      %{record: record} = record!()

      for value <- [nil, [], [record], Map.to_list(record), "", 1, :record, {:ok, record}] do
        assert_refused(value, :invalid_record)
      end
    end

    test "the JSON text of a record, not decoded" do
      %{record: record} = record!()

      assert_refused(Jason.encode!(record), :invalid_record)
      assert {:ok, _copy} = ApiKeys.import_key(@actor, record)
    end

    test "an empty map" do
      assert_refused(%{}, :invalid_record)
    end

    test "a struct, and nothing is raised" do
      %{record: record, source: source} = record!()

      assert_refused(source, :invalid_record)
      assert_refused(stored(source), :invalid_record)
      assert_refused(%Key{}, :invalid_record)
      assert_refused(URI.parse("https://example.com"), :invalid_record)
      assert {:ok, _copy} = ApiKeys.import_key(@actor, record)
    end

    test "a record with atom keys" do
      %{record: record} = record!()

      atoms = %{
        format_version: record["format_version"],
        prefix: record["prefix"],
        source_id: record["source_id"],
        name: record["name"],
        description: record["description"],
        secret_hint: record["secret_hint"],
        secret_hash: record["secret_hash"],
        expires_at: record["expires_at"],
        export_notes: record["export_notes"]
      }

      assert_refused(atoms, :invalid_record)
      assert {:ok, _copy} = ApiKeys.import_key(@actor, record)
    end
  end

  describe "an unknown format version" do
    test "answers :unknown_format_version for any value but the integer 1" do
      %{record: record} = record!()
      assert record["format_version"] === 1
      before = row_counts()

      versions = [2, 0, -1, "1", 1.0, nil, true, [1], %{}]

      answers =
        for version <- versions do
          {version, ApiKeys.import_key(@actor, Map.put(record, "format_version", version))}
        end

      assert answers == for(version <- versions, do: {version, {:error, :unknown_format_version}})
      assert row_counts() == before
      assert {:ok, _copy} = ApiKeys.import_key(@actor, record)
    end
  end

  describe "a record without exactly the nine fields answers :invalid_record:" do
    test "with any one field missing" do
      %{record: record} = record!()
      assert record |> Map.keys() |> Enum.sort() == Enum.sort(@fields)
      before = row_counts()

      answers =
        for field <- @fields, do: {field, ApiKeys.import_key(@actor, Map.delete(record, field))}

      assert answers == for(field <- @fields, do: {field, {:error, :invalid_record}})
      assert row_counts() == before
      assert {:ok, _copy} = ApiKeys.import_key(@actor, record)
    end

    test "with one field more" do
      %{record: record} = record!()

      assert_refused(Map.put(record, "last_used_at", nil), :invalid_record)
      assert_refused(Map.put(record, "state", "active"), :invalid_record)
      assert_refused(Map.put(record, "", ""), :invalid_record)
      assert_refused(Map.put(record, :format_version, 1), :invalid_record)
      assert {:ok, _copy} = ApiKeys.import_key(@actor, record)
    end

    test "with a field missing and another in its place" do
      %{record: record} = record!()

      # Nine keys, so the count alone would not show it.
      swapped = record |> Map.delete("export_notes") |> Map.put("notes", @notes)
      assert map_size(swapped) == 9

      assert_refused(swapped, :invalid_record)
    end
  end

  describe "a field with a value export_key would not have written answers :invalid_record:" do
    test "the prefix" do
      assert_invalid("prefix", ["", nil, 1, :ak_, ~c"ak_"])
    end

    test "the source id, which must be a UUID in lower case with hyphens" do
      id = Ecto.UUID.generate()

      assert_invalid("source_id", [
        String.upcase(id),
        "A" <> binary_part(id, 1, 35),
        # 16 bytes are a UUID to Ecto, in its raw form.
        Ecto.UUID.dump!(id),
        "abcdefghijklmnop",
        String.replace(id, "-", ""),
        "{" <> id <> "}",
        id <> "\n",
        " " <> id,
        "not a uuid",
        "",
        nil,
        1
      ])
    end

    test "the name, which must be one create would store as it stands" do
      assert_invalid("name", [
        "",
        "   ",
        # Valid once trimmed, and so not the name as a key holds it.
        " sensor",
        "sensor ",
        "sensor\n",
        String.duplicate("a", 51),
        "roof\nsensor",
        "roof\0sensor",
        <<0xFF, 0xFE>>,
        nil,
        1,
        :sensor
      ])
    end

    test "the description" do
      assert_invalid("description", [
        String.duplicate("a", 10_001),
        "on the\0roof",
        <<0xFF, 0xFE>>,
        nil,
        1,
        :none
      ])
    end

    test "the hint, which must be 4 lower-case hex characters" do
      assert_invalid("secret_hint", [
        "abc",
        "abcde",
        "ABCD",
        "abcD",
        "wxyz",
        "ab d",
        # 4 bytes, and 4 characters with a newline after them.
        "abc\n",
        "abcd\n",
        "\nabcd",
        "",
        <<0xFF, 0xFE, 0xFD, 0xFC>>,
        nil,
        1234,
        :abcd
      ])
    end

    test "the hash, which must be 64 lower-case hex characters" do
      hash = Base.encode16(:crypto.hash(:sha256, "any"), case: :lower)

      assert_invalid("secret_hash", [
        String.upcase(hash),
        String.duplicate("A", 64),
        "A" <> binary_part(hash, 1, 63),
        binary_part(hash, 0, 63),
        hash <> "a",
        # The hash with a newline after it, and 64 bytes that end in one.
        hash <> "\n",
        binary_part(hash, 0, 63) <> "\n",
        "\n" <> hash,
        " " <> binary_part(hash, 1, 63),
        "g" <> binary_part(hash, 1, 63),
        hash <> hash,
        # The 32 bytes the hex stands for.
        :crypto.hash(:sha256, "any"),
        "",
        nil,
        1,
        :hash
      ])
    end

    test "the expiry, which must be nil or a positive integer that fits the column" do
      assert_invalid("expires_at", [
        0,
        -1,
        2 ** 63,
        # A time that came through JSON as a float, or as text.
        (clock() + 3_600) * 1.0,
        Integer.to_string(clock() + 3_600),
        "",
        false,
        :never
      ])
    end

    test "the notes" do
      assert_invalid("export_notes", [
        String.duplicate("a", 5_001),
        "eu-west\0us-east",
        <<0xFF, 0xFE>>,
        nil,
        1,
        :none
      ])
    end
  end

  describe "a value at the edge of what a field allows is taken:" do
    test "an expiry in the record is the copy's end time, as given" do
      ends = clock() + 3_600

      copy = import_with!("expires_at", ends)

      assert copy.expires_at == ends
      assert stored(copy).expires_at == ends
      assert copy.state == :active
    end

    test "the largest expiry the column holds" do
      copy = import_with!("expires_at", 2 ** 63 - 1)

      assert stored(copy).expires_at == 9_223_372_036_854_775_807
    end

    test "notes of 5,000 characters, counted in code points and not in bytes" do
      for character <- ["a", "é", "😀"] do
        notes = String.duplicate(character, 5_000)

        copy = import_with!("export_notes", notes)

        assert [%Event{details: %{"export_notes" => ^notes}}] = events_of(copy)
      end
    end

    test "notes kept as given, not trimmed" do
      copy = import_with!("export_notes", "  to us-east \n")

      assert [%Event{details: %{"export_notes" => "  to us-east \n"}}] = events_of(copy)
    end

    test "a description of 10,000 characters, and one of spaces, stored as given" do
      long = String.duplicate("é", 10_000)

      assert stored(import_with!("description", long)).description == long
      assert stored(import_with!("description", "   ")).description == "   "
      assert stored(import_with!("description", "")).description == ""
    end

    test "a name of 50 characters, counted in code points" do
      name = String.duplicate("é", 50)

      assert stored(import_with!("name", name)).name == name
    end
  end

  describe "a record made under another prefix" do
    test "answers :prefix_mismatch, and nothing is written" do
      %{record: record} = record!()
      assert record["prefix"] == "ak_"

      for prefix <- ["tk_", "ak", "ak__", "AK_", " ak_", "ak_\n"] do
        assert_refused(Map.put(record, "prefix", prefix), :prefix_mismatch)
      end

      assert {:ok, _copy} = ApiKeys.import_key(@actor, record)
    end
  end

  describe "a record whose expiry has passed" do
    test "answers :expired, and nothing is written" do
      %{record: record} = record!()

      assert_refused(Map.put(record, "expires_at", clock() - 3_600), :expired)
      assert_refused(Map.put(record, "expires_at", 1), :expired)
      assert {:ok, _copy} = ApiKeys.import_key(@actor, record)
    end

    test "answers :expired one second after its expiry" do
      %{record: record} = record!()

      assert_refused(Map.put(record, "expires_at", clock() - 1), :expired)
    end
  end

  describe "a hash that a key here already has answers :already_exists:" do
    test "the record is imported twice" do
      %{record: record, secret: secret} = record!()
      assert {:ok, copy} = ApiKeys.import_key(@actor, record)
      row = stored(copy)

      assert_refused(record, :already_exists)
      assert_refused(record, :already_exists)

      # The first copy is as it was, and is still the key the secret opens.
      assert stored(copy) == row
      assert Enum.map(events_of(copy), & &1.action) == [:imported]
      assert {:ok, verified} = ApiKeys.verify(secret)
      assert verified.id == copy.id
    end

    test "the record is imported into the instance it came from" do
      {record, source} = held_record!()
      row = stored(source)

      assert_refused(record, :already_exists)

      assert stored(source) == row
    end

    test "whatever the state of the key that has it" do
      for hold <- [
            fn key -> ApiKeys.suspend(@creator, key.id) end,
            fn key -> ApiKeys.retire(@creator, key.id) end,
            # Expired: its end time is put in the past, where no function can put it.
            fn key -> set!(key, expires_at: clock() - 3_600) end
          ] do
        {record, source} = held_record!()
        hold.(source)

        assert_refused(record, :already_exists)
      end
    end

    test "the same hash under another name is the same key" do
      %{record: record} = record!()
      assert {:ok, _copy} = ApiKeys.import_key(@actor, record)

      renamed = %{record | "name" => "another sensor", "source_id" => Ecto.UUID.generate()}

      assert_refused(renamed, :already_exists)
    end
  end

  describe "the checks come in a fixed order:" do
    test "the version before the fields" do
      assert_refused(%{"format_version" => 2}, :unknown_format_version)

      {record, _source} = held_record!()
      bad = %{record | "format_version" => 2, "secret_hash" => "not a hash", "prefix" => "tk_"}

      assert_refused(bad, :unknown_format_version)
    end

    test "the fields before the prefix" do
      %{record: record} = record!()

      assert_refused(%{record | "prefix" => "tk_", "secret_hint" => "ABCD"}, :invalid_record)
      # A bad expiry is a bad field, and is not looked at as a time that has passed.
      assert_refused(%{record | "prefix" => "tk_", "expires_at" => 0}, :invalid_record)
    end

    test "the prefix before the expiry" do
      %{record: record} = record!()

      past = %{record | "prefix" => "tk_", "expires_at" => clock() - 3_600}

      assert_refused(past, :prefix_mismatch)
    end

    test "the expiry before the hash" do
      {record, _source} = held_record!()

      assert_refused(%{record | "expires_at" => clock() - 3_600}, :expired)
    end

    test "the prefix before the hash" do
      {record, _source} = held_record!()

      assert_refused(%{record | "prefix" => "tk_"}, :prefix_mismatch)
    end
  end

  describe "a bad actor" do
    test "raises, and nothing is written" do
      %{record: record} = record!()
      before = row_counts()

      for actor <- [nil, 123, :admin, ~c"admin", <<0xFF, 0xFE>>, "admin\0", "", " \t\n"] do
        assert_raise ArgumentError, ~r/\Athe actor must/, fn ->
          ApiKeys.import_key(actor, record)
        end
      end

      assert row_counts() == before
      assert {:ok, _copy} = ApiKeys.import_key(@actor, record)
    end

    test "raises before the record is looked at" do
      {held, _source} = held_record!()

      for record <- [nil, %{}, %{"format_version" => 2}, held] do
        assert_raise ArgumentError, ~r/actor must not be empty/, fn ->
          ApiKeys.import_key("", record)
        end
      end
    end
  end
end
