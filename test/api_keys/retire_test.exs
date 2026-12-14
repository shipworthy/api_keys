defmodule ApiKeys.RetireTest do
  use ExUnit.Case, async: true

  import Ecto.Query

  alias ApiKeys.Repo
  alias ApiKeys.Schema.Event
  alias ApiKeys.Schema.Key
  alias Ecto.Adapters.SQL.Sandbox

  # Who retires. Keys are created by someone else, so an event's actor shows who it is from.
  @actor "admin@example.com"
  @creator "creator@example.com"

  # The most code points a reason may have.
  @reason_max 5_000

  setup do
    :ok = Sandbox.checkout(Repo)
  end

  defp create!(lifetime \\ nil) do
    {:ok, key, _secret} = ApiKeys.create(@creator, "sensor", "on the roof", lifetime)
    key
  end

  # Writes columns of a key directly, to put it where no function can: suspended with no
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

  # Retiring the key ends it, on the returned key and on the stored row, and writes one
  # retired event that carries the key's updated_at.
  defp assert_retires(key) do
    assert {:ok, retired} = ApiKeys.retire(@actor, key.id, "contract ended")
    assert retired.id == key.id
    assert retired.state == :retired
    assert stored(key).state == :retired

    assert [created, event] = events_of(key)
    assert created.action == :created
    assert event.action == :retired
    assert event.actor == @actor
    assert event.details == %{"reason" => "contract ended"}
    assert event.inserted_at == retired.updated_at

    retired
  end

  # Retiring the key answers the error, and neither the key nor any other row changes.
  defp assert_refused(key, reason, answer) do
    row = stored(key)
    before = row_counts()

    assert ApiKeys.retire(@actor, key.id, reason) == {:error, answer}
    assert stored(key) == row
    assert row_counts() == before
  end

  describe "a key that can be retired" do
    test "is retired from active" do
      assert_retires(create!())
    end

    test "is retired from active, with its expiry still ahead" do
      key = create!(3_600)

      retired = assert_retires(key)
      assert retired.expires_at == key.expires_at
    end

    test "is retired from suspended" do
      key = create!()
      set!(key, state: :suspended)

      assert_retires(key)
    end

    test "is retired from expired" do
      key = create!(60)
      set!(key, expires_at: an_hour_ago())
      assert ApiKeys.get(key.id).state == :expired

      assert_retires(key)
    end

    test "is retired from suspended and past its expiry" do
      key = create!(60)
      set!(key, state: :suspended, expires_at: an_hour_ago())

      assert_retires(key)
    end

    test "gets a new updated_at, the time it was retired" do
      # updated_at is in whole seconds, so the row is given an older time first.
      key = create!()
      set!(key, updated_at: an_hour_ago())
      before = System.os_time(:second)

      assert {:ok, retired} = ApiKeys.retire(@actor, key.id)
      assert retired.updated_at >= before
      assert stored(key).updated_at == retired.updated_at
    end

    test "is returned as the stored row, apart from the hash" do
      key = create!(3_600)
      set!(key, last_used_at: an_hour_ago())

      assert {:ok, retired} = ApiKeys.retire(@actor, key.id)
      row = stored(key)

      assert is_binary(row.secret_hash)
      assert retired.secret_hash == nil
      assert retired == %{row | secret_hash: nil}
    end

    test "keeps everything else on the row" do
      key = create!(3_600)

      set!(key,
        last_used_at: an_hour_ago(),
        inserted_at: an_hour_ago(),
        updated_at: an_hour_ago()
      )

      was = stored(key)

      assert {:ok, _retired} = ApiKeys.retire(@actor, key.id, "contract ended")
      row = stored(key)

      assert row.state == :retired
      assert row.updated_at > was.updated_at
      assert %{row | state: was.state, updated_at: was.updated_at} == was
    end

    test "is matched whatever the letter case of its id" do
      key = create!()

      assert {:ok, retired} = ApiKeys.retire(@actor, String.upcase(key.id))
      assert retired.id == key.id
    end
  end

  describe "the reason" do
    test "is recorded in the event as given, untrimmed" do
      reason = "  contract ended\n\tsee ticket 4821  "
      key = create!()

      assert {:ok, _retired} = ApiKeys.retire(@actor, key.id, reason)
      assert [_created, event] = events_of(key)
      assert event.details == %{"reason" => reason}
    end

    test "is an empty string when none is given" do
      key = create!()

      assert {:ok, _retired} = ApiKeys.retire(@actor, key.id)
      assert [_created, event] = events_of(key)
      assert event.details == %{"reason" => ""}
    end

    test "may be only whitespace, which is stored as given" do
      key = create!()

      assert {:ok, _retired} = ApiKeys.retire(@actor, key.id, "   ")
      assert [_created, event] = events_of(key)
      assert event.details == %{"reason" => "   "}
    end

    test "may be 5,000 characters, and is stored whole" do
      reason = String.duplicate("a", @reason_max)
      key = create!()

      assert {:ok, _retired} = ApiKeys.retire(@actor, key.id, reason)
      assert [_created, event] = events_of(key)
      assert event.details == %{"reason" => reason}
    end

    test "may not be 5,001 characters" do
      assert_refused(create!(), String.duplicate("a", @reason_max + 1), :invalid_reason)
    end

    test "is not trimmed before it is measured" do
      # 5,000 letters and a space: within the cap once trimmed, over it as given.
      assert_refused(create!(), String.duplicate("a", @reason_max) <> " ", :invalid_reason)
    end

    test "is capped in code points, not bytes" do
      reason = String.duplicate("é", @reason_max)
      key = create!()

      assert byte_size(reason) == 2 * @reason_max
      assert {:ok, _retired} = ApiKeys.retire(@actor, key.id, reason)
      assert [_created, event] = events_of(key)
      assert event.details == %{"reason" => reason}
    end

    test "may be 5,000 characters of 4 bytes each, and not 5,001" do
      # The largest a valid reason can be in bytes. retire refuses a reason on its byte size
      # before counting it, and this one sits exactly on that limit.
      reason = String.duplicate("😀", @reason_max)
      key = create!()

      assert byte_size(reason) == 4 * @reason_max
      assert {:ok, _retired} = ApiKeys.retire(@actor, key.id, reason)
      assert [_created, event] = events_of(key)
      assert event.details == %{"reason" => reason}

      assert_refused(create!(), reason <> "😀", :invalid_reason)
    end

    test "that is several megabytes is refused" do
      assert_refused(create!(), String.duplicate("a", 8_000_000), :invalid_reason)
      assert_refused(create!(), String.duplicate(<<0xFF>>, 8_000_000), :invalid_reason)
    end

    test "is capped in code points, not graphemes" do
      # "e" followed by a combining acute accent: two code points, one grapheme.
      at_the_cap = String.duplicate("é", div(@reason_max, 2))
      over_the_cap = at_the_cap <> "́"

      assert length(String.codepoints(at_the_cap)) == @reason_max
      assert length(String.codepoints(over_the_cap)) == @reason_max + 1
      assert String.length(over_the_cap) == div(@reason_max, 2)

      # Counted in graphemes, the second would pass.
      assert_refused(create!(), over_the_cap, :invalid_reason)

      key = create!()
      assert {:ok, _retired} = ApiKeys.retire(@actor, key.id, at_the_cap)
      assert [_created, event] = events_of(key)
      assert event.details == %{"reason" => at_the_cap}
    end

    test "that is not a string of valid UTF-8 answers :invalid_reason, and does not raise" do
      key = create!()

      for reason <- [nil, 123, :none, ~c"contract ended", ["contract ended"], <<0xFF, 0xFE>>] do
        assert_refused(key, reason, :invalid_reason)
      end
    end

    test "with a NUL byte answers :invalid_reason, and does not raise" do
      key = create!()

      for reason <- ["contract\0ended", "\0", "contract ended\0"] do
        assert_refused(key, reason, :invalid_reason)
      end
    end

    test "that is invalid is refused on a suspended key and on an expired one too" do
      suspended = create!()
      expired = create!(60)
      set!(suspended, state: :suspended)
      set!(expired, expires_at: an_hour_ago())

      assert_refused(suspended, nil, :invalid_reason)
      assert_refused(expired, nil, :invalid_reason)
    end

    test "that is invalid is reported after an id that matches no key" do
      create!()
      before = row_counts()
      too_long = String.duplicate("a", @reason_max + 1)

      assert ApiKeys.retire(@actor, Ecto.UUID.generate(), too_long) == {:error, :not_found}
      assert ApiKeys.retire(@actor, "not-a-uuid", too_long) == {:error, :not_found}
      assert ApiKeys.retire(@actor, Ecto.UUID.generate(), nil) == {:error, :not_found}
      assert row_counts() == before
    end

    test "that is invalid is reported after a key that is already retired" do
      key = create!()
      {:ok, _retired} = ApiKeys.retire(@actor, key.id, "contract ended")

      assert_refused(key, String.duplicate("a", @reason_max + 1), :retired)
      assert_refused(key, nil, :retired)
    end
  end

  describe "a retired key" do
    test "answers :retired, writes no event, and the first reason stands" do
      key = create!()
      {:ok, _retired} = ApiKeys.retire(@actor, key.id, "contract ended")

      assert_refused(key, "a second reason", :retired)

      assert [_created, event] = events_of(key)
      assert event.details == %{"reason" => "contract ended"}
    end

    test "answers :retired when it is past its expiry too" do
      key = create!(60)
      set!(key, state: :retired, expires_at: an_hour_ago())

      assert_refused(key, "", :retired)
    end

    test "is frozen: it cannot be suspended or unsuspended, and updated_at stays" do
      key = create!()
      {:ok, retired} = ApiKeys.retire(@actor, key.id)
      # An older time, so a change made in the same second as the retirement would show.
      earlier = an_hour_ago()
      set!(key, updated_at: earlier)
      row = stored(key)
      before = row_counts()

      assert ApiKeys.suspend(@actor, key.id) == {:error, :retired}
      assert ApiKeys.unsuspend(@actor, key.id) == {:error, :retired}
      assert ApiKeys.retire(@actor, key.id) == {:error, :retired}

      assert stored(key) == row
      assert stored(key).updated_at == earlier
      assert row_counts() == before
      assert retired.state == :retired
    end
  end

  describe "an id that matches no key" do
    test "answers :not_found for an unknown UUID" do
      create!()
      before = row_counts()

      assert ApiKeys.retire(@actor, Ecto.UUID.generate()) == {:error, :not_found}

      assert ApiKeys.retire(@actor, Ecto.UUID.generate(), "contract ended") ==
               {:error, :not_found}

      assert row_counts() == before
    end

    test "answers :not_found for an id that is not a UUID, and does not raise" do
      create!()
      before = row_counts()

      for id <- ["abc", "", "not-a-uuid", "123e4567-e89b-12d3-a456-42661417400", nil, 123, :id] do
        assert ApiKeys.retire(@actor, id, "contract ended") == {:error, :not_found}
      end

      # 16 arbitrary bytes are a UUID in its raw form, and match no key.
      assert ApiKeys.retire(@actor, "abcdefghijklmnop") == {:error, :not_found}
      assert row_counts() == before
    end
  end

  describe "a bad actor" do
    test "raises, and nothing is written" do
      key = create!()
      row = stored(key)
      before = row_counts()

      for actor <- [nil, 123, :admin, ~c"admin", <<0xFF, 0xFE>>, "admin\0", "", " \t\n"] do
        assert_raise ArgumentError, ~r/\Athe actor must/, fn ->
          ApiKeys.retire(actor, key.id, "contract ended")
        end
      end

      assert stored(key) == row
      assert row_counts() == before
    end

    test "raises even when the id is not a UUID and the reason is invalid" do
      assert_raise ArgumentError, ~r/actor must not be empty/, fn ->
        ApiKeys.retire("", "not-a-uuid", nil)
      end
    end
  end

  describe "afterwards" do
    test "verify refuses the secret, and names the key" do
      {:ok, key, secret} = ApiKeys.create(@creator, "sensor")
      assert {:ok, _key} = ApiKeys.verify(secret)

      {:ok, retired} = ApiKeys.retire(@actor, key.id, "contract ended")

      assert ApiKeys.verify(secret) == {:error, {:retired, retired}}
    end

    test "get answers the key as retire returned it" do
      key = create!()

      {:ok, retired} = ApiKeys.retire(@actor, key.id)

      assert ApiKeys.get(key.id) == retired
    end

    test "get answers :retired for a key retired after it expired" do
      key = create!(60)
      set!(key, expires_at: an_hour_ago())

      {:ok, retired} = ApiKeys.retire(@actor, key.id)

      assert retired.state == :retired
      assert ApiKeys.get(key.id).state == :retired
    end
  end
end
