defmodule ApiKeys.CreateTest do
  use ExUnit.Case, async: true

  import Ecto.Query

  alias ApiKeys.Repo
  alias ApiKeys.Schema.Event
  alias ApiKeys.Schema.Key
  alias Ecto.Adapters.SQL.Sandbox

  @actor "admin@example.com"

  # The largest value the 64-bit time columns hold.
  @max_time 9_223_372_036_854_775_807

  # The most code points a description may have.
  @description_max 10_000

  setup do
    :ok = Sandbox.checkout(Repo)
  end

  defp sha256_hex(text), do: Base.encode16(:crypto.hash(:sha256, text), case: :lower)

  defp events_of(key) do
    Repo.all(from e in Event, where: e.key_id == ^key.id, order_by: e.id)
  end

  # The number of rows in each table, as {keys, events}. Tests compare it before and after a
  # call, so they do not depend on the tables being empty to begin with.
  defp row_counts, do: {Repo.aggregate(Key, :count), Repo.aggregate(Event, :count)}

  # Asserts that create stores the description whole, on the key and in its created event.
  defp assert_description_stored(description) do
    assert {:ok, key, _secret} = ApiKeys.create(@actor, "sensor", description)

    assert key.description == description
    assert Repo.get!(Key, key.id).description == description
    assert [event] = events_of(key)
    assert event.details["description"] == description
  end

  # Asserts that create answers :invalid_description, and that nothing was written.
  defp assert_description_refused(description) do
    before = row_counts()

    assert ApiKeys.create(@actor, "sensor", description) == {:error, :invalid_description}
    assert row_counts() == before
  end

  describe "the secret" do
    test "is the prefix followed by 64 lower-case hex characters" do
      {:ok, _key, secret} = ApiKeys.create(@actor, "sensor")

      assert secret =~ ~r/\Aak_[0-9a-f]{64}\z/
    end

    test "is different for every key" do
      {:ok, _key, first} = ApiKeys.create(@actor, "sensor")
      {:ok, _key, second} = ApiKeys.create(@actor, "sensor")

      assert first != second
    end

    test "is stored as the SHA-256 hash of its random part, with a 4-character hint" do
      {:ok, key, "ak_" <> random = secret} = ApiKeys.create(@actor, "sensor")
      stored = Repo.get!(Key, key.id)

      assert stored.secret_hash == sha256_hex(random)
      assert stored.secret_hint == binary_part(random, 0, 4)
      assert key.secret_hint == stored.secret_hint

      # Not the hash of the whole secret, and not the hash of the 32 bytes the hex encodes.
      refute stored.secret_hash == sha256_hex(secret)
      refute stored.secret_hash == sha256_hex(Base.decode16!(random, case: :lower))
    end

    test "is not stored in any column of the key or the event" do
      {:ok, _key, "ak_" <> random} = ApiKeys.create(@actor, "sensor", "on the roof", 60)

      %{rows: key_rows} = Repo.query!("SELECT * FROM api_keys")
      %{rows: event_rows} = Repo.query!("SELECT * FROM api_key_events")
      stored = inspect({key_rows, event_rows}, limit: :infinity, printable_limit: :infinity)

      # The hint is the only part of the secret that is kept.
      assert stored =~ binary_part(random, 0, 4)
      refute stored =~ random
      refute stored =~ binary_part(random, 0, 8)
    end
  end

  describe "the returned key" do
    test "has a UUID id, the fields given and no hash" do
      before = System.os_time(:second)
      {:ok, key, _secret} = ApiKeys.create(@actor, "billing importer", "nightly import")

      assert {:ok, _} = Ecto.UUID.cast(key.id)
      assert key.name == "billing importer"
      assert key.description == "nightly import"
      assert key.state == :active
      assert key.last_used_at == nil
      assert key.expires_at == nil
      assert key.secret_hash == nil
      assert is_integer(key.inserted_at) and key.inserted_at >= before
      assert key.updated_at == key.inserted_at
    end

    test "defaults to an empty description and no expiry" do
      {:ok, key, _secret} = ApiKeys.create(@actor, "sensor")
      stored = Repo.get!(Key, key.id)

      assert key.description == ""
      assert key.expires_at == nil
      assert stored.description == ""
      assert stored.expires_at == nil
    end

    test "matches the stored row, apart from the hash" do
      {:ok, key, _secret} = ApiKeys.create(@actor, "sensor", "on the roof", 60)
      stored = Repo.get!(Key, key.id)

      assert is_binary(stored.secret_hash)
      assert key == %{stored | secret_hash: nil}
    end
  end

  describe "the created event" do
    test "records the actor and the key's first name, description, hint and expiry" do
      {:ok, key, _secret} = ApiKeys.create(@actor, "sensor", "on the roof")

      assert [event] = events_of(key)
      assert event.action == :created
      assert event.actor == @actor
      assert is_integer(event.inserted_at)

      assert event.details == %{
               "name" => "sensor",
               "description" => "on the roof",
               "secret_hint" => key.secret_hint,
               "expires_at" => nil
             }
    end

    test "carries the same time as the key's inserted_at and updated_at" do
      # One clock read serves all three, so they are equal, not merely close.
      {:ok, key, _secret} = ApiKeys.create(@actor, "sensor")
      stored = Repo.get!(Key, key.id)

      assert [event] = events_of(key)
      assert event.inserted_at == stored.inserted_at
      assert stored.updated_at == stored.inserted_at
    end

    test "records the time a key with a lifetime ends" do
      {:ok, key, _secret} = ApiKeys.create(@actor, "trial", "", 3_600)

      assert [event] = events_of(key)
      assert event.details["expires_at"] == key.expires_at
    end

    test "records the name as stored, trimmed" do
      {:ok, key, _secret} = ApiKeys.create(@actor, "  sensor  ")

      assert [event] = events_of(key)
      assert event.details["name"] == "sensor"
    end

    test "stores an actor longer than 255 characters whole" do
      actor = "https://idp.example.com/identities/" <> String.duplicate("a", 1_000)
      {:ok, key, _secret} = ApiKeys.create(actor, "sensor")

      assert [event] = events_of(key)
      assert event.actor == actor
    end
  end

  describe "the expiry" do
    test "is exactly the lifetime after the key was inserted" do
      # create reads the clock once, for inserted_at and for the start of the lifetime.
      for lifetime <- [1, 60, 3_600, 2 ** 40] do
        {:ok, key, _secret} = ApiKeys.create(@actor, "trial", "", lifetime)

        assert key.expires_at - key.inserted_at == lifetime
      end
    end

    test "is the time of the call plus the lifetime" do
      before = System.os_time(:second)
      {:ok, key, _secret} = ApiKeys.create(@actor, "trial", "", 3_600)
      later = System.os_time(:second)

      assert key.expires_at >= before + 3_600
      assert key.expires_at <= later + 3_600
      assert Repo.get!(Key, key.id).expires_at == key.expires_at
    end

    test "a lifetime that is not a positive integer is refused, and nothing is written" do
      before = row_counts()

      for lifetime <- [0, -1, 1.5, "60", :never] do
        assert ApiKeys.create(@actor, "sensor", "", lifetime) == {:error, :invalid_expiry}
      end

      assert row_counts() == before
    end

    test "a lifetime too long for the end time to be stored is refused" do
      before = row_counts()

      assert ApiKeys.create(@actor, "sensor", "", 2 ** 63) == {:error, :invalid_expiry}
      assert ApiKeys.create(@actor, "sensor", "", @max_time) == {:error, :invalid_expiry}
      assert row_counts() == before
    end

    test "a very long lifetime that still fits is stored whole" do
      {:ok, key, _secret} = ApiKeys.create(@actor, "sensor", "", 2 ** 62)

      assert key.expires_at > 2 ** 62
      assert key.expires_at <= @max_time
      assert Repo.get!(Key, key.id).expires_at == key.expires_at

      assert [event] = events_of(key)
      assert event.details["expires_at"] == key.expires_at
    end
  end

  describe "the name" do
    test "is trimmed before it is stored" do
      {:ok, key, _secret} = ApiKeys.create(@actor, " \t sensor on the roof \n")

      assert key.name == "sensor on the roof"
      assert Repo.get!(Key, key.id).name == "sensor on the roof"
    end

    test "may be 50 characters, and not 51" do
      fifty = String.duplicate("a", 50)

      assert {:ok, key, _secret} = ApiKeys.create(@actor, fifty)
      assert Repo.get!(Key, key.id).name == fifty

      assert ApiKeys.create(@actor, fifty <> "a") == {:error, :invalid_name}
    end

    test "is measured after trimming" do
      fifty = String.duplicate("a", 50)

      assert {:ok, key, _secret} = ApiKeys.create(@actor, "  " <> fifty <> "  ")
      assert key.name == fifty
    end

    test "is capped in code points, not bytes" do
      fifty = String.duplicate("é", 50)

      assert byte_size(fifty) == 100
      assert {:ok, key, _secret} = ApiKeys.create(@actor, fifty)
      assert Repo.get!(Key, key.id).name == fifty
    end

    test "is capped in code points, not graphemes" do
      # "e" followed by a combining acute accent: two code points, one grapheme.
      fifty = String.duplicate("é", 25)
      fifty_one = fifty <> "́"

      assert length(String.codepoints(fifty)) == 50
      assert length(String.codepoints(fifty_one)) == 51
      assert String.length(fifty_one) == 25

      assert {:ok, key, _secret} = ApiKeys.create(@actor, fifty)
      assert Repo.get!(Key, key.id).name == fifty

      # Counted in graphemes this would pass the check, then fail in PostgreSQL only.
      assert ApiKeys.create(@actor, fifty_one) == {:error, :invalid_name}
    end

    test "must not be blank" do
      for name <- ["", " ", " \t\n "] do
        assert ApiKeys.create(@actor, name) == {:error, :invalid_name}
      end
    end

    test "must be a string of valid UTF-8" do
      for name <- [nil, 123, :sensor, ~c"sensor", <<0xFF, 0xFE>>] do
        assert ApiKeys.create(@actor, name) == {:error, :invalid_name}
      end
    end

    test "must not contain a NUL byte" do
      # Valid UTF-8, but PostgreSQL refuses it in text and SQLite stores it.
      for name <- ["sen\0sor", "\0", "sensor\0"] do
        assert ApiKeys.create(@actor, name) == {:error, :invalid_name}
      end
    end

    test "must not contain any other control character" do
      # A newline could forge a line in a host's log, and an escape sequence could change a
      # terminal the name is printed to.
      names = [
        "sensor\nadmin logged in",
        "roof\tsensor",
        "sensor\r\nx",
        "\e[31msensor",
        "sen\x7Fsor",
        "sen\u0085sor",
        "sen\u009Bsor"
      ]

      for name <- names do
        assert ApiKeys.create(@actor, name) == {:error, :invalid_name}
      end
    end

    test "may end in a newline or a tab, which is trimmed, not refused" do
      assert {:ok, key, _secret} = ApiKeys.create(@actor, "\tsensor\r\n")
      assert key.name == "sensor"
    end

    test "may contain invisible characters that are not control characters" do
      # A zero-width space is neither whitespace nor a control character.
      assert {:ok, key, _secret} = ApiKeys.create(@actor, "sen​sor")
      assert key.name == "sen​sor"
    end

    test "need not be unique" do
      {:ok, first, _secret} = ApiKeys.create(@actor, "sensor")
      {:ok, second, _secret} = ApiKeys.create(@actor, "sensor")

      assert first.id != second.id
    end

    test "is checked before the expiry" do
      assert ApiKeys.create(@actor, "", "", -1) == {:error, :invalid_name}
    end

    test "nothing is written for an invalid name" do
      before = row_counts()

      for name <- ["", String.duplicate("a", 51), "sen\0sor", "sen\nsor", nil] do
        assert ApiKeys.create(@actor, name, "on the roof", 60) == {:error, :invalid_name}
      end

      assert row_counts() == before
    end
  end

  describe "the description and the actor" do
    test "a description is stored as given, untrimmed" do
      for description <- ["   ", "  two lines\n  of text  "] do
        {:ok, key, _secret} = ApiKeys.create(@actor, "sensor", description)

        assert key.description == description
        assert Repo.get!(Key, key.id).description == description
      end
    end

    test "a description may contain newlines and tabs" do
      description = "line one\n\tline two"
      {:ok, key, _secret} = ApiKeys.create(@actor, "sensor", description)

      assert Repo.get!(Key, key.id).description == description
    end

    test "an actor is stored as given, untrimmed" do
      {:ok, key, _secret} = ApiKeys.create(" admin@example.com ", "sensor")

      assert [event] = events_of(key)
      assert event.actor == " admin@example.com "
    end

    # The checks below are the package's own, so they are the same on both databases. Left
    # to the databases, PostgreSQL raised on these values and SQLite stored most of them.

    test "an actor that is not a string of valid UTF-8 raises, and nothing is written" do
      before = row_counts()

      for actor <- [nil, 123, :admin, ~c"admin", <<0xFF, 0xFE>>] do
        assert_raise ArgumentError, ~r/actor must be a string of valid UTF-8/, fn ->
          ApiKeys.create(actor, "sensor")
        end
      end

      assert row_counts() == before
    end

    test "an actor with a NUL byte raises, and nothing is written" do
      before = row_counts()

      assert_raise ArgumentError, ~r/actor must not contain a NUL byte/, fn ->
        ApiKeys.create("admin\0", "sensor")
      end

      assert row_counts() == before
    end

    test "an actor that is empty or only whitespace raises, and nothing is written" do
      before = row_counts()

      for actor <- ["", " ", " \t\n"] do
        assert_raise ArgumentError, ~r/actor must not be empty/, fn ->
          ApiKeys.create(actor, "sensor")
        end
      end

      assert row_counts() == before
    end

    test "a bad actor raises even when the name is invalid too" do
      assert_raise ArgumentError, fn -> ApiKeys.create("", "") end
    end

    test "a bad actor raises even when the description is invalid too, and nothing is written" do
      before = row_counts()

      for description <- [nil, "on the\0roof", String.duplicate("a", @description_max + 1)] do
        assert_raise ArgumentError, ~r/actor must not be empty/, fn ->
          ApiKeys.create("", "sensor", description)
        end
      end

      assert row_counts() == before
    end

    test "the message does not repeat the value" do
      error = assert_raise ArgumentError, fn -> ApiKeys.create(<<0xFF>>, "sensor") end

      assert Exception.message(error) == "the actor must be a string of valid UTF-8"
    end

    # A description is typed by an admin and has a rule a person can break, the cap, so a bad
    # one is answered and never raised, unlike a bad actor.

    test "a description may be 10,000 characters, and is stored whole" do
      assert_description_stored(String.duplicate("a", @description_max))
    end

    test "a description may not be 10,001 characters" do
      assert_description_refused(String.duplicate("a", @description_max + 1))
    end

    test "a description is not trimmed before it is measured" do
      # 10,000 letters and a space: within the cap once trimmed, over it as given.
      assert_description_refused(String.duplicate("a", @description_max) <> " ")
    end

    test "a description is capped in code points, not bytes" do
      # U+00E9, e with an acute accent as one code point of two bytes.
      description = String.duplicate("é", @description_max)

      assert byte_size(description) == 2 * @description_max
      assert_description_stored(description)
    end

    test "a description may be 10,000 characters of 4 bytes each, and not 10,001" do
      # The largest a valid description can be in bytes. create refuses a description on its
      # byte size before counting it, and this one sits exactly on that limit.
      description = String.duplicate("😀", @description_max)

      assert byte_size(description) == 4 * @description_max
      assert_description_stored(description)

      assert_description_refused(description <> "😀")
    end

    test "a description of several megabytes is refused" do
      assert_description_refused(String.duplicate("a", 8_000_000))
      assert_description_refused(String.duplicate(<<0xFF>>, 8_000_000))
    end

    test "a description is capped in code points, not graphemes" do
      # "e" followed by U+0301, a combining acute accent: two code points, one grapheme.
      at_the_cap = String.duplicate("é", div(@description_max, 2))
      over_the_cap = at_the_cap <> "́"

      assert length(String.codepoints(at_the_cap)) == @description_max
      assert length(String.codepoints(over_the_cap)) == @description_max + 1
      assert String.length(over_the_cap) == div(@description_max, 2)

      # Counted in graphemes, the second would pass.
      assert_description_refused(over_the_cap)
      assert_description_stored(at_the_cap)
    end

    test "a description that is not a string of valid UTF-8 is answered, and does not raise" do
      for description <- [nil, 123, :none, ~c"on the roof", ["on the roof"], <<0xFF, 0xFE>>] do
        assert_description_refused(description)
      end
    end

    test "a description with a NUL byte is answered, and does not raise" do
      for description <- ["on the\0roof", "\0", "on the roof\0"] do
        assert_description_refused(description)
      end
    end

    test "a description is checked after the name and before the expiry" do
      too_long = String.duplicate("a", @description_max + 1)
      before = row_counts()

      # A name that is refused once trimmed, and one that is not a string: the changeset
      # takes a different path for each.
      for name <- ["", nil], description <- [too_long, nil, "on the\0roof"] do
        assert ApiKeys.create(@actor, name, description, 60) == {:error, :invalid_name}
        assert ApiKeys.create(@actor, name, description, -1) == {:error, :invalid_name}
      end

      for description <- [too_long, nil, "on the\0roof"] do
        assert ApiKeys.create(@actor, "sensor", description, -1) ==
                 {:error, :invalid_description}
      end

      assert row_counts() == before
    end
  end
end
