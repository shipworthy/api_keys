defmodule ApiKeys.RegenerateTest do
  use ExUnit.Case, async: true

  import Ecto.Query

  alias ApiKeys.Repo
  alias ApiKeys.Schema.Event
  alias ApiKeys.Schema.Key
  alias Ecto.Adapters.SQL.Sandbox

  # Who regenerates. Keys are created by someone else, so an event's actor shows who it is
  # from.
  @actor "admin@example.com"
  @creator "creator@example.com"

  setup do
    :ok = Sandbox.checkout(Repo)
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

  # Regenerating the key answers the error. Neither the key nor any other row changes, and
  # the secret the key has is answered as it was before. The row is given an older
  # updated_at first: the call sets updated_at to itself before it refuses, and a key that
  # was created in this second would not show a time that moved.
  defp assert_refused(key, secret, reason) do
    set!(key, updated_at: an_hour_ago())
    row = stored(key)
    before = row_counts()
    answer = ApiKeys.verify(secret)

    assert ApiKeys.regenerate(@actor, key.id) == {:error, reason}
    assert stored(key) == row
    assert row_counts() == before
    assert ApiKeys.verify(secret) == answer
  end

  describe "the new secret" do
    test "is returned with the key, as the prefix followed by 64 lower-case hex characters" do
      {key, old} = create!()

      assert {:ok, regenerated, secret} = ApiKeys.regenerate(@actor, key.id)
      assert regenerated.id == key.id
      assert secret =~ ~r/\Aak_[0-9a-f]{64}\z/
      assert secret != old
    end

    test "verifies, and the old one is unknown from then on" do
      {key, old} = create!()
      assert {:ok, _key} = ApiKeys.verify(old)

      {:ok, regenerated, secret} = ApiKeys.regenerate(@actor, key.id)

      assert ApiKeys.verify(old) == {:error, :unknown}
      assert ApiKeys.verify(secret) == {:ok, regenerated}
    end

    test "is stored as the SHA-256 hash of its random part, with a 4-character hint" do
      {key, _old} = create!()

      {:ok, regenerated, "ak_" <> random} = ApiKeys.regenerate(@actor, key.id)
      row = stored(key)

      assert row.secret_hash == sha256_hex(random)
      assert row.secret_hint == binary_part(random, 0, 4)
      assert regenerated.secret_hint == row.secret_hint
    end

    test "is not stored in any column of the key or the event, and nor is the old one" do
      {key, "ak_" <> old} = create!(60)
      {:ok, _regenerated, "ak_" <> random} = ApiKeys.regenerate(@actor, key.id)

      %{rows: key_rows} = Repo.query!("SELECT * FROM api_keys")
      %{rows: event_rows} = Repo.query!("SELECT * FROM api_key_events")
      stored = inspect({key_rows, event_rows}, limit: :infinity, printable_limit: :infinity)

      # The hints are the only parts of the two secrets that are kept.
      assert stored =~ binary_part(random, 0, 4)
      assert stored =~ binary_part(old, 0, 4)

      for secret <- [random, old] do
        refute stored =~ secret
        refute stored =~ binary_part(secret, 0, 8)
      end
    end
  end

  describe "the key" do
    test "keeps everything but its hash, its hint, its last use and its updated_at" do
      {key, _old} = create!(3_600)

      set!(key,
        last_used_at: an_hour_ago(),
        inserted_at: an_hour_ago(),
        updated_at: an_hour_ago()
      )

      was = stored(key)

      assert {:ok, regenerated, _secret} = ApiKeys.regenerate(@actor, key.id)
      row = stored(key)

      assert row.secret_hash != was.secret_hash
      assert row.updated_at > was.updated_at

      assert %{
               row
               | secret_hash: was.secret_hash,
                 secret_hint: was.secret_hint,
                 last_used_at: was.last_used_at,
                 updated_at: was.updated_at
             } == was

      # Said field by field too, for the fields the design names.
      assert regenerated.id == key.id
      assert regenerated.name == "sensor"
      assert regenerated.description == "on the roof"
      assert regenerated.state == :active
      assert regenerated.expires_at == key.expires_at
      assert regenerated.inserted_at == was.inserted_at
    end

    test "has its last_used_at cleared, on the returned key and on the stored row" do
      {key, _old} = create!()
      set!(key, last_used_at: an_hour_ago())

      assert {:ok, regenerated, _secret} = ApiKeys.regenerate(@actor, key.id)
      assert regenerated.last_used_at == nil
      assert stored(key).last_used_at == nil
    end

    test "gets a new updated_at" do
      # updated_at is in whole seconds, so a key regenerated in the second it was created
      # would show no change. The row is given an older time first.
      {key, _old} = create!()
      set!(key, updated_at: an_hour_ago())
      before = System.os_time(:second)

      assert {:ok, regenerated, _secret} = ApiKeys.regenerate(@actor, key.id)
      assert regenerated.updated_at >= before
      assert stored(key).updated_at == regenerated.updated_at
    end

    test "is returned as the stored row, apart from the hash" do
      {key, _old} = create!(3_600)
      set!(key, last_used_at: an_hour_ago())

      assert {:ok, regenerated, _secret} = ApiKeys.regenerate(@actor, key.id)
      row = stored(key)

      assert is_binary(row.secret_hash)
      assert regenerated.secret_hash == nil
      assert regenerated == %{row | secret_hash: nil}
    end

    test "is regenerated when its expiry is still ahead, and keeps that expiry" do
      {key, _old} = create!(3_600)

      assert {:ok, regenerated, secret} = ApiKeys.regenerate(@actor, key.id)
      assert regenerated.expires_at == key.expires_at
      assert stored(key).expires_at == key.expires_at
      assert {:ok, _key} = ApiKeys.verify(secret)
    end

    test "is matched whatever the letter case of its id" do
      {key, _old} = create!()

      assert {:ok, regenerated, _secret} = ApiKeys.regenerate(@actor, String.upcase(key.id))
      assert regenerated.id == key.id
    end
  end

  describe "the regenerated event" do
    test "is the one event written, with the actor, both hints and the key's updated_at" do
      {key, _old} = create!()

      assert {:ok, regenerated, _secret} = ApiKeys.regenerate(@actor, key.id)

      assert [created, event] = events_of(key)
      assert created.action == :created
      assert created.actor == @creator
      assert event.action == :regenerated
      assert event.actor == @actor

      # The new hint is not asserted to differ from the old: once in 65,536 it does not.
      assert event.details == %{
               "secret_hint" => %{"from" => key.secret_hint, "to" => regenerated.secret_hint}
             }

      assert event.inserted_at == regenerated.updated_at
    end

    test "stores the actor as given, untrimmed" do
      {key, _old} = create!()

      assert {:ok, _regenerated, _secret} = ApiKeys.regenerate(" admin@example.com ", key.id)
      assert [_created, event] = events_of(key)
      assert event.actor == " admin@example.com "
    end

    test "of a second regenerate starts from the hint the first one left" do
      {key, old} = create!()

      {:ok, first, first_secret} = ApiKeys.regenerate(@actor, key.id)
      {:ok, second, second_secret} = ApiKeys.regenerate(@actor, key.id)

      assert [_created, first_event, second_event] = events_of(key)

      assert first_event.details["secret_hint"] ==
               %{"from" => key.secret_hint, "to" => first.secret_hint}

      assert second_event.details["secret_hint"] ==
               %{"from" => first.secret_hint, "to" => second.secret_hint}

      # Only the last secret verifies.
      assert ApiKeys.verify(old) == {:error, :unknown}
      assert ApiKeys.verify(first_secret) == {:error, :unknown}
      assert ApiKeys.verify(second_secret) == {:ok, second}
    end
  end

  describe "a suspended key" do
    test "is regenerated and stays suspended, and its new secret works once it is unsuspended" do
      {key, old} = create!()
      {:ok, _suspended} = ApiKeys.suspend(@actor, key.id)

      assert {:ok, regenerated, secret} = ApiKeys.regenerate(@actor, key.id)
      assert regenerated.state == :suspended
      assert stored(key).state == :suspended

      assert ApiKeys.verify(old) == {:error, :unknown}
      assert ApiKeys.verify(secret) == {:error, {:suspended, regenerated}}

      {:ok, unsuspended} = ApiKeys.unsuspend(@actor, key.id)

      assert ApiKeys.verify(secret) == {:ok, unsuspended}
    end
  end

  describe "a key that cannot be regenerated" do
    test "answers :retired when it is retired" do
      {key, secret} = create!()
      set!(key, state: :retired)

      assert_refused(key, secret, :retired)
      assert {:error, {:retired, _key}} = ApiKeys.verify(secret)
    end

    test "answers :retired when it is retired and past its expiry" do
      {key, secret} = create!(60)
      set!(key, state: :retired, expires_at: an_hour_ago())

      assert_refused(key, secret, :retired)
      assert {:error, {:retired, _key}} = ApiKeys.verify(secret)
    end

    test "answers :expired when it has expired" do
      {key, secret} = create!(60)
      set!(key, expires_at: an_hour_ago())

      assert_refused(key, secret, :expired)
      assert {:error, {:expired, _key}} = ApiKeys.verify(secret)
    end

    test "answers :expired one second after its expiry" do
      # The other half of the boundary, a key that still works in its expiry second, is
      # tested through Key.applied_state/2: against the real clock it would depend on the
      # second not turning over between the write and the call.
      {key, secret} = create!(60)
      set!(key, expires_at: System.os_time(:second) - 1)

      assert_refused(key, secret, :expired)
    end

    test "answers :expired when it is suspended and past its expiry" do
      {key, secret} = create!(60)
      set!(key, state: :suspended, expires_at: an_hour_ago())

      assert_refused(key, secret, :expired)
      assert {:error, {:expired, _key}} = ApiKeys.verify(secret)
    end
  end

  describe "an id that matches no key" do
    test "answers :not_found for an unknown UUID" do
      create!()
      before = row_counts()

      assert ApiKeys.regenerate(@actor, Ecto.UUID.generate()) == {:error, :not_found}
      assert row_counts() == before
    end

    test "answers :not_found for an id that is not a UUID, and does not raise" do
      create!()
      before = row_counts()

      for id <- ["abc", "", "not-a-uuid", "123e4567-e89b-12d3-a456-42661417400", nil, 123, :id] do
        assert ApiKeys.regenerate(@actor, id) == {:error, :not_found}
      end

      # 16 arbitrary bytes are a UUID in its raw form, and match no key.
      assert ApiKeys.regenerate(@actor, "abcdefghijklmnop") == {:error, :not_found}
      assert row_counts() == before
    end
  end

  describe "a bad actor" do
    test "raises, and nothing is written" do
      {key, secret} = create!()
      row = stored(key)
      before = row_counts()

      for actor <- [nil, 123, :admin, ~c"admin", <<0xFF, 0xFE>>, "admin\0", "", " \t\n"] do
        assert_raise ArgumentError, ~r/\Athe actor must/, fn ->
          ApiKeys.regenerate(actor, key.id)
        end
      end

      assert stored(key) == row
      assert row_counts() == before
      assert {:ok, _key} = ApiKeys.verify(secret)
    end

    test "raises even when the id is not a UUID" do
      assert_raise ArgumentError, ~r/actor must not be empty/, fn ->
        ApiKeys.regenerate("", "not-a-uuid")
      end
    end
  end

  describe "afterwards" do
    test "get answers the key as regenerate returned it" do
      {key, _old} = create!()

      {:ok, regenerated, _secret} = ApiKeys.regenerate(@actor, key.id)

      assert ApiKeys.get(key.id) == regenerated
    end
  end
end
