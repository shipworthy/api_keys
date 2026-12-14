defmodule ApiKeys.UpdateTest do
  use ExUnit.Case, async: true

  import Ecto.Query

  alias ApiKeys.Repo
  alias ApiKeys.Schema.Event
  alias ApiKeys.Schema.Key
  alias Ecto.Adapters.SQL.Sandbox

  # Who updates. Keys are created by someone else, so an event's actor shows who it is from.
  @actor "admin@example.com"
  @creator "creator@example.com"

  # The most code points a description may have.
  @description_max 10_000

  # A description one code point over the cap.
  @too_long String.duplicate("a", @description_max + 1)

  setup do
    :ok = Sandbox.checkout(Repo)
  end

  # A key named "sensor", described as "on the roof".
  defp create!(lifetime \\ nil) do
    {:ok, key, _secret} = ApiKeys.create(@creator, "sensor", "on the roof", lifetime)
    key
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

  # The update answers the error, and neither the key nor any other row changes. The row is
  # given an older updated_at first: the call sets updated_at to itself before it refuses,
  # and a key that was created in this second would not show a time that moved.
  defp assert_refused(key, name, description, reason) do
    set!(key, updated_at: an_hour_ago())
    row = stored(key)
    before = row_counts()

    assert ApiKeys.update(@actor, key.id, name, description) == {:error, reason}
    assert stored(key) == row
    assert row_counts() == before
  end

  # The update stores the description whole, on the key and in its updated event.
  defp assert_description_stored(key, description) do
    assert {:ok, updated} = ApiKeys.update(@actor, key.id, "sensor", description)

    assert updated.description == description
    assert stored(key).description == description
    assert List.last(events_of(key)).details["description"]["to"] == description
  end

  describe "a new name" do
    test "is on the returned key and on the stored row" do
      key = create!()

      assert {:ok, updated} = ApiKeys.update(@actor, key.id, "roof sensor", "on the roof")
      assert updated.id == key.id
      assert updated.name == "roof sensor"
      assert updated.description == "on the roof"
      assert stored(key).name == "roof sensor"
    end

    test "is trimmed before it is stored" do
      key = create!()

      assert {:ok, updated} = ApiKeys.update(@actor, key.id, " \t roof sensor \n", "on the roof")
      assert updated.name == "roof sensor"
      assert stored(key).name == "roof sensor"
      assert [_created, event] = events_of(key)
      assert event.details == %{"name" => %{"from" => "sensor", "to" => "roof sensor"}}
    end

    test "may be one another key has" do
      key = create!()
      {:ok, other, _secret} = ApiKeys.create(@creator, "mast sensor")

      assert {:ok, updated} = ApiKeys.update(@actor, key.id, "mast sensor", "on the roof")
      assert updated.name == other.name
      assert updated.id != other.id
    end

    test "may be 50 characters" do
      key = create!()
      fifty = String.duplicate("a", 50)

      assert {:ok, updated} = ApiKeys.update(@actor, key.id, "  " <> fifty <> "  ", "on the roof")
      assert updated.name == fifty
      assert stored(key).name == fifty
    end
  end

  describe "a new description" do
    test "is on the returned key and on the stored row" do
      key = create!()

      assert {:ok, updated} = ApiKeys.update(@actor, key.id, "sensor", "on the mast")
      assert updated.name == "sensor"
      assert updated.description == "on the mast"
      assert stored(key).description == "on the mast"
    end

    test "is compared and stored as given: a trailing space is a change" do
      key = create!()

      assert {:ok, updated} = ApiKeys.update(@actor, key.id, "sensor", "on the roof ")
      assert updated.description == "on the roof "
      assert stored(key).description == "on the roof "
      assert [_created, event] = events_of(key)

      assert event.details == %{
               "description" => %{"from" => "on the roof", "to" => "on the roof "}
             }
    end

    test "may be empty, and replaces the one the key had" do
      key = create!()

      assert {:ok, updated} = ApiKeys.update(@actor, key.id, "sensor", "")
      assert updated.description == ""
      assert stored(key).description == ""
      assert [_created, event] = events_of(key)
      assert event.details == %{"description" => %{"from" => "on the roof", "to" => ""}}
    end

    test "may contain newlines and tabs" do
      key = create!()

      assert_description_stored(key, "line one\n\tline two\r\n")
    end

    test "may be 10,000 characters, and is stored whole" do
      key = create!()

      assert_description_stored(key, String.duplicate("a", @description_max))
    end

    test "may be 10,000 characters of 4 bytes each, and not 10,001" do
      key = create!()
      # U+1F600, one code point of four bytes: the largest a valid description can be.
      description = String.duplicate("\u{1F600}", @description_max)

      assert byte_size(description) == 4 * @description_max
      assert_description_stored(key, description)

      assert_refused(key, "sensor", description <> "\u{1F600}", :invalid_description)
    end
  end

  describe "the key" do
    test "gets a new updated_at" do
      # updated_at is in whole seconds, so a key updated in the second it was created would
      # show no change. The row is given an older time first.
      key = create!()
      set!(key, updated_at: an_hour_ago())
      before = System.os_time(:second)

      assert {:ok, updated} = ApiKeys.update(@actor, key.id, "roof sensor", "on the roof")
      assert updated.updated_at >= before
      assert stored(key).updated_at == updated.updated_at
    end

    test "is returned as the stored row, apart from the hash" do
      key = create!(3_600)
      set!(key, last_used_at: an_hour_ago())

      assert {:ok, updated} = ApiKeys.update(@actor, key.id, "roof sensor", "on the mast")
      row = stored(key)

      assert is_binary(row.secret_hash)
      assert updated.secret_hash == nil
      assert updated == %{row | secret_hash: nil}
    end

    test "keeps everything but its name, its description and its updated_at" do
      key = create!(3_600)

      set!(key,
        last_used_at: an_hour_ago(),
        inserted_at: an_hour_ago(),
        updated_at: an_hour_ago()
      )

      was = stored(key)

      assert {:ok, _updated} = ApiKeys.update(@actor, key.id, "roof sensor", "on the mast")
      row = stored(key)

      assert row.name == "roof sensor"
      assert row.description == "on the mast"
      assert row.updated_at > was.updated_at

      # The state, hint, hash, last use, expiry and inserted_at are all as they were.
      assert %{row | name: was.name, description: was.description, updated_at: was.updated_at} ==
               was
    end

    test "is matched whatever the letter case of its id" do
      key = create!()

      assert {:ok, updated} =
               ApiKeys.update(@actor, String.upcase(key.id), "roof sensor", "on the roof")

      assert updated.id == key.id
    end

    test "is updated when it is suspended, and stays suspended" do
      key = create!()
      {:ok, _suspended} = ApiKeys.suspend(@actor, key.id)

      assert {:ok, updated} = ApiKeys.update(@actor, key.id, "roof sensor", "on the mast")
      assert updated.state == :suspended
      assert updated.name == "roof sensor"
      assert stored(key).state == :suspended
    end

    test "is updated when its expiry is still ahead, and keeps that expiry" do
      key = create!(3_600)

      assert {:ok, updated} = ApiKeys.update(@actor, key.id, "roof sensor", "on the roof")
      assert updated.expires_at == key.expires_at
      assert stored(key).expires_at == key.expires_at
    end
  end

  describe "the updated event" do
    test "holds the name only when only the name changed" do
      key = create!()

      assert {:ok, updated} = ApiKeys.update(@actor, key.id, "roof sensor", "on the roof")

      assert [created, event] = events_of(key)
      assert created.action == :created
      assert created.actor == @creator
      assert event.action == :updated
      assert event.actor == @actor
      assert event.details == %{"name" => %{"from" => "sensor", "to" => "roof sensor"}}
      assert event.inserted_at == updated.updated_at
    end

    test "holds the description only when only the description changed" do
      key = create!()

      assert {:ok, updated} = ApiKeys.update(@actor, key.id, "sensor", "on the mast")

      assert [_created, event] = events_of(key)
      assert event.action == :updated
      assert event.actor == @actor

      assert event.details == %{
               "description" => %{"from" => "on the roof", "to" => "on the mast"}
             }

      assert event.inserted_at == updated.updated_at
    end

    test "holds both when both changed" do
      key = create!()

      assert {:ok, updated} = ApiKeys.update(@actor, key.id, "roof sensor", "on the mast")

      assert [_created, event] = events_of(key)

      assert event.details == %{
               "name" => %{"from" => "sensor", "to" => "roof sensor"},
               "description" => %{"from" => "on the roof", "to" => "on the mast"}
             }

      assert event.inserted_at == updated.updated_at
    end

    test "stores the actor as given, untrimmed" do
      key = create!()

      assert {:ok, _updated} =
               ApiKeys.update(" admin@example.com ", key.id, "roof sensor", "on the roof")

      assert [_created, event] = events_of(key)
      assert event.actor == " admin@example.com "
    end

    test "of each rename starts from the name the one before it left" do
      key = create!()

      for name <- ["roof", "mast", "sensor", "gate"] do
        assert {:ok, _updated} = ApiKeys.update(@actor, key.id, name, "on the roof")
      end

      assert [_created | events] = events_of(key)

      # Every old name is still readable, and each "from" is the "to" of the event before.
      assert Enum.map(events, & &1.details) == [
               %{"name" => %{"from" => "sensor", "to" => "roof"}},
               %{"name" => %{"from" => "roof", "to" => "mast"}},
               %{"name" => %{"from" => "mast", "to" => "sensor"}},
               %{"name" => %{"from" => "sensor", "to" => "gate"}}
             ]

      assert stored(key).name == "gate"
    end
  end

  describe "an update with nothing to change" do
    test "answers the key, writes nothing and leaves updated_at alone" do
      key = create!()
      earlier = an_hour_ago()
      # The older time shows that the no-op update the call begins with moves nothing.
      set!(key, updated_at: earlier)
      row = stored(key)
      before = row_counts()

      assert {:ok, same} =
               ApiKeys.update("second-admin@example.com", key.id, "sensor", "on the roof")

      assert same == %{row | secret_hash: nil}
      assert same == ApiKeys.get(key.id)
      assert same.updated_at == earlier

      assert stored(key) == row
      assert row_counts() == before
      assert Enum.map(events_of(key), & &1.action) == [:created]
    end

    test "is what a name that differs only by the whitespace around it is" do
      key = create!()
      set!(key, updated_at: an_hour_ago())
      row = stored(key)
      before = row_counts()

      assert {:ok, same} = ApiKeys.update(@actor, key.id, " sensor ", "on the roof")
      assert same == %{row | secret_hash: nil}

      assert stored(key) == row
      assert row_counts() == before
    end

    test "is what a repeat of the update before it is" do
      key = create!()
      {:ok, updated} = ApiKeys.update(@actor, key.id, "roof sensor", "on the mast")
      before = row_counts()

      assert ApiKeys.update(@actor, key.id, "roof sensor", "on the mast") == {:ok, updated}
      assert row_counts() == before
      assert Enum.map(events_of(key), & &1.action) == [:created, :updated]
    end
  end

  describe "an invalid name" do
    test "is refused, and nothing is written" do
      key = create!()

      names = [
        "",
        " ",
        " \t\n ",
        String.duplicate("a", 51),
        "sen\0sor",
        "sensor\nadmin logged in",
        "roof\tsensor",
        "\e[31msensor",
        "sen\u0085sor",
        nil,
        123,
        :sensor,
        ~c"sensor",
        <<0xFF, 0xFE>>
      ]

      for name <- names do
        assert_refused(key, name, "on the mast", :invalid_name)
      end
    end

    test "is one of 51 code points, counted in code points and not graphemes" do
      key = create!()
      # "e" followed by U+0301, a combining acute accent: two code points, one grapheme.
      fifty = String.duplicate("é", 25)
      fifty_one = fifty <> "́"

      assert length(String.codepoints(fifty)) == 50
      assert length(String.codepoints(fifty_one)) == 51
      assert String.length(fifty_one) == 25

      # Counted in graphemes this would pass the check, then fail in PostgreSQL only.
      assert_refused(key, fifty_one, "on the roof", :invalid_name)

      assert {:ok, updated} = ApiKeys.update(@actor, key.id, fifty, "on the roof")
      assert updated.name == fifty
    end
  end

  describe "an invalid description" do
    # The same check as in create/4, through the same changeset.

    test "is one of 10,001 characters" do
      key = create!()

      assert_refused(key, "sensor", @too_long, :invalid_description)
    end

    test "is measured as given, not trimmed" do
      key = create!()
      # 10,000 letters and a space: within the cap once trimmed, over it as given.
      description = String.duplicate("a", @description_max) <> " "

      assert_refused(key, "sensor", description, :invalid_description)
    end

    test "is counted in code points, not graphemes" do
      key = create!()
      # "e" followed by U+0301, a combining acute accent: two code points, one grapheme.
      at_the_cap = String.duplicate("é", div(@description_max, 2))
      over_the_cap = at_the_cap <> "́"

      assert length(String.codepoints(at_the_cap)) == @description_max
      assert length(String.codepoints(over_the_cap)) == @description_max + 1
      assert String.length(over_the_cap) == div(@description_max, 2)

      # Counted in graphemes, the second would pass.
      assert_refused(key, "sensor", over_the_cap, :invalid_description)
      assert_description_stored(key, at_the_cap)
    end

    test "is one of several megabytes" do
      key = create!()

      assert_refused(key, "sensor", String.duplicate("a", 8_000_000), :invalid_description)
      assert_refused(key, "sensor", String.duplicate(<<0xFF>>, 8_000_000), :invalid_description)
    end

    test "is one that is not a string of valid UTF-8, and it is answered, not raised" do
      key = create!()

      for description <- [nil, 123, :none, ~c"on the mast", ["on the mast"], <<0xFF, 0xFE>>] do
        assert_refused(key, "sensor", description, :invalid_description)
      end
    end

    test "is one with a NUL byte" do
      key = create!()

      for description <- ["on the\0mast", "\0", "on the mast\0"] do
        assert_refused(key, "sensor", description, :invalid_description)
      end
    end

    test "is refused even when the name would change" do
      # A bad description is left out of the changeset's changes, so on its own it would look
      # like a description that did not differ, and the new name would be written.
      key = create!()

      assert_refused(key, "roof sensor", "on the\0mast", :invalid_description)
    end
  end

  describe "a key that cannot be updated" do
    test "answers :retired when it is retired" do
      key = create!()
      set!(key, state: :retired)

      assert_refused(key, "roof sensor", "on the mast", :retired)
    end

    test "answers :retired when it is retired and past its expiry" do
      key = create!(60)
      set!(key, state: :retired, expires_at: an_hour_ago())

      assert_refused(key, "roof sensor", "on the mast", :retired)
    end

    test "answers :expired when it has expired" do
      key = create!(60)
      set!(key, expires_at: an_hour_ago())

      assert_refused(key, "roof sensor", "on the mast", :expired)
    end

    test "answers :expired one second after its expiry" do
      # The other half of the boundary, a key that still works in its expiry second, is
      # tested through Key.applied_state/2: against the real clock it would depend on the
      # second not turning over between the write and the call.
      key = create!(60)
      set!(key, expires_at: System.os_time(:second) - 1)

      assert_refused(key, "roof sensor", "on the mast", :expired)
    end

    test "answers :expired when it is suspended and past its expiry" do
      key = create!(60)
      set!(key, state: :suspended, expires_at: an_hour_ago())

      assert_refused(key, "roof sensor", "on the mast", :expired)
    end
  end

  describe "an id that matches no key" do
    test "answers :not_found for an unknown UUID" do
      create!()
      before = row_counts()

      assert ApiKeys.update(@actor, Ecto.UUID.generate(), "roof sensor", "on the mast") ==
               {:error, :not_found}

      assert row_counts() == before
    end

    test "answers :not_found for an id that is not a UUID, and does not raise" do
      create!()
      before = row_counts()

      for id <- ["abc", "", "not-a-uuid", "123e4567-e89b-12d3-a456-42661417400", nil, 123, :id] do
        assert ApiKeys.update(@actor, id, "roof sensor", "on the mast") == {:error, :not_found}
      end

      # 16 arbitrary bytes are a UUID in its raw form, and match no key.
      assert ApiKeys.update(@actor, "abcdefghijklmnop", "roof sensor", "on the mast") ==
               {:error, :not_found}

      assert row_counts() == before
    end
  end

  describe "the order of answers" do
    test "an id that matches no key comes before a bad name" do
      create!()
      before = row_counts()

      for id <- [Ecto.UUID.generate(), "not-a-uuid"] do
        assert ApiKeys.update(@actor, id, "", "on the roof") == {:error, :not_found}
        assert ApiKeys.update(@actor, id, nil, @too_long) == {:error, :not_found}
      end

      assert row_counts() == before
    end

    test "a retired key comes before a bad name, a bad description and nothing to change" do
      key = create!()
      set!(key, state: :retired)

      assert_refused(key, "", "on the roof", :retired)
      assert_refused(key, "sensor", @too_long, :retired)
      assert_refused(key, "sensor", "on the roof", :retired)
    end

    test "an expired key comes before a bad name, a bad description and nothing to change" do
      key = create!(60)
      set!(key, expires_at: an_hour_ago())

      assert_refused(key, "", "on the roof", :expired)
      assert_refused(key, "sensor", @too_long, :expired)
      assert_refused(key, "sensor", "on the roof", :expired)
    end

    test "a bad name comes before a bad description" do
      key = create!()

      # A name that is refused once trimmed, and one that is not a string: the changeset
      # takes a different path for each.
      for name <- ["", nil], description <- [@too_long, nil, "on the\0mast"] do
        assert_refused(key, name, description, :invalid_name)
      end
    end
  end

  describe "a bad actor" do
    test "raises, and nothing is written" do
      key = create!()
      row = stored(key)
      before = row_counts()

      for actor <- [nil, 123, :admin, ~c"admin", <<0xFF, 0xFE>>, "admin\0", "", " \t\n"] do
        assert_raise ArgumentError, ~r/\Athe actor must/, fn ->
          ApiKeys.update(actor, key.id, "roof sensor", "on the mast")
        end
      end

      assert stored(key) == row
      assert row_counts() == before
    end

    test "raises even when the id is not a UUID and the name is invalid" do
      assert_raise ArgumentError, ~r/actor must not be empty/, fn ->
        ApiKeys.update("", "not-a-uuid", "", nil)
      end
    end
  end

  describe "afterwards" do
    test "the secret still verifies, and verify answers the key with its new name" do
      {:ok, key, secret} = ApiKeys.create(@creator, "sensor", "on the roof")

      {:ok, updated} = ApiKeys.update(@actor, key.id, "roof sensor", "on the mast")

      assert ApiKeys.verify(secret) == {:ok, updated}
      assert updated.name == "roof sensor"
    end

    test "get answers the key as update returned it" do
      key = create!()

      {:ok, updated} = ApiKeys.update(@actor, key.id, "roof sensor", "on the mast")

      assert ApiKeys.get(key.id) == updated
    end
  end
end
