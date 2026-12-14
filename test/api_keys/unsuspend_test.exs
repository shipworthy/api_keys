defmodule ApiKeys.UnsuspendTest do
  use ExUnit.Case, async: true

  import Ecto.Query

  alias ApiKeys.Repo
  alias ApiKeys.Schema.Event
  alias ApiKeys.Schema.Key
  alias Ecto.Adapters.SQL.Sandbox

  # Who unsuspends. Keys are created by someone else, so an event's actor shows who it is
  # from.
  @actor "admin@example.com"
  @creator "creator@example.com"

  setup do
    :ok = Sandbox.checkout(Repo)
  end

  defp create!(lifetime \\ nil) do
    {:ok, key, _secret} = ApiKeys.create(@creator, "sensor", "on the roof", lifetime)
    key
  end

  # A suspended key, with the state written directly, so these tests do not lean on suspend.
  defp suspended!(lifetime \\ nil) do
    key = create!(lifetime)
    set!(key, state: :suspended)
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

  # Unsuspending the key answers the error, and neither the key nor any other row changes.
  defp assert_refused(key, reason) do
    row = stored(key)
    before = row_counts()

    assert ApiKeys.unsuspend(@actor, key.id) == {:error, reason}
    assert stored(key) == row
    assert row_counts() == before
  end

  describe "a suspended key" do
    test "becomes active, on the returned key and on the stored row" do
      key = suspended!()

      assert {:ok, active} = ApiKeys.unsuspend(@actor, key.id)
      assert active.id == key.id
      assert active.state == :active
      assert stored(key).state == :active
    end

    test "becomes active when its expiry is still ahead" do
      key = suspended!(3_600)

      assert {:ok, active} = ApiKeys.unsuspend(@actor, key.id)
      assert active.state == :active
      assert active.expires_at == key.expires_at
    end

    test "gets a new updated_at" do
      # updated_at is in whole seconds, so the row is given an older time first.
      key = suspended!()
      set!(key, updated_at: an_hour_ago())
      before = System.os_time(:second)

      assert {:ok, active} = ApiKeys.unsuspend(@actor, key.id)
      assert active.updated_at >= before
      assert stored(key).updated_at == active.updated_at
    end

    test "is returned as the stored row, apart from the hash" do
      key = suspended!(3_600)
      set!(key, last_used_at: an_hour_ago())

      assert {:ok, active} = ApiKeys.unsuspend(@actor, key.id)
      row = stored(key)

      assert is_binary(row.secret_hash)
      assert active.secret_hash == nil
      assert active == %{row | secret_hash: nil}
    end

    test "keeps everything else on the row" do
      key = suspended!(3_600)

      set!(key,
        last_used_at: an_hour_ago(),
        inserted_at: an_hour_ago(),
        updated_at: an_hour_ago()
      )

      was = stored(key)

      assert {:ok, _active} = ApiKeys.unsuspend(@actor, key.id)
      row = stored(key)

      assert row.state == :active
      assert row.updated_at > was.updated_at
      assert %{row | state: was.state, updated_at: was.updated_at} == was
    end

    test "is matched whatever the letter case of its id" do
      key = suspended!()

      assert {:ok, active} = ApiKeys.unsuspend(@actor, String.upcase(key.id))
      assert active.id == key.id
    end
  end

  describe "the unsuspended event" do
    test "is the one event written, with the actor, no details and the key's updated_at" do
      key = suspended!()

      assert {:ok, active} = ApiKeys.unsuspend(@actor, key.id)

      assert [created, event] = events_of(key)
      assert created.action == :created
      assert event.action == :unsuspended
      assert event.actor == @actor
      assert event.details == %{}
      assert event.inserted_at == active.updated_at
    end

    test "follows the suspended event of a key that was suspended and unsuspended" do
      key = create!()

      {:ok, _suspended} = ApiKeys.suspend("first-admin@example.com", key.id)
      {:ok, _active} = ApiKeys.unsuspend("second-admin@example.com", key.id)

      assert [created, suspended, unsuspended] = events_of(key)
      assert {created.action, created.actor} == {:created, @creator}
      assert {suspended.action, suspended.actor} == {:suspended, "first-admin@example.com"}
      assert {unsuspended.action, unsuspended.actor} == {:unsuspended, "second-admin@example.com"}
    end
  end

  describe "a key that is already active" do
    test "answers the key, writes nothing and leaves updated_at alone" do
      key = create!()
      earlier = an_hour_ago()
      set!(key, updated_at: earlier)
      row = stored(key)
      before = row_counts()

      assert {:ok, again} = ApiKeys.unsuspend(@actor, key.id)
      assert again == %{row | secret_hash: nil}
      assert again.state == :active
      assert again.updated_at == earlier

      assert stored(key) == row
      assert row_counts() == before
      assert Enum.map(events_of(key), & &1.action) == [:created]
    end
  end

  describe "a key that cannot be unsuspended" do
    test "answers :retired when it is retired" do
      key = create!()
      set!(key, state: :retired)

      assert_refused(key, :retired)
    end

    test "answers :retired when it is retired and past its expiry" do
      key = create!(60)
      set!(key, state: :retired, expires_at: an_hour_ago())

      assert_refused(key, :retired)
    end

    test "answers :expired when it is suspended and past its expiry" do
      key = suspended!(60)
      set!(key, expires_at: an_hour_ago())

      assert_refused(key, :expired)
    end

    test "answers :expired one second after its expiry" do
      # The other half of the boundary is tested through Key.applied_state/2, where the
      # time is an argument.
      key = suspended!(60)
      set!(key, expires_at: System.os_time(:second) - 1)

      assert_refused(key, :expired)
    end

    test "answers :expired when it is active and past its expiry" do
      key = create!(60)
      set!(key, expires_at: an_hour_ago())

      assert_refused(key, :expired)
    end
  end

  describe "an id that matches no key" do
    test "answers :not_found for an unknown UUID" do
      suspended!()
      before = row_counts()

      assert ApiKeys.unsuspend(@actor, Ecto.UUID.generate()) == {:error, :not_found}
      assert row_counts() == before
    end

    test "answers :not_found for an id that is not a UUID, and does not raise" do
      suspended!()
      before = row_counts()

      for id <- ["abc", "", "not-a-uuid", "123e4567-e89b-12d3-a456-42661417400", nil, 123, :id] do
        assert ApiKeys.unsuspend(@actor, id) == {:error, :not_found}
      end

      # 16 arbitrary bytes are a UUID in its raw form, and match no key.
      assert ApiKeys.unsuspend(@actor, "abcdefghijklmnop") == {:error, :not_found}
      assert row_counts() == before
    end
  end

  describe "a bad actor" do
    test "raises, and nothing is written" do
      key = suspended!()
      row = stored(key)
      before = row_counts()

      for actor <- [nil, 123, :admin, ~c"admin", <<0xFF, 0xFE>>, "admin\0", "", " \t\n"] do
        assert_raise ArgumentError, ~r/\Athe actor must/, fn ->
          ApiKeys.unsuspend(actor, key.id)
        end
      end

      assert stored(key) == row
      assert row_counts() == before
    end

    test "raises even when the id is not a UUID" do
      assert_raise ArgumentError, ~r/actor must not be empty/, fn ->
        ApiKeys.unsuspend("", "not-a-uuid")
      end
    end
  end

  describe "afterwards" do
    test "verify accepts the secret again" do
      {:ok, key, secret} = ApiKeys.create(@creator, "sensor")
      {:ok, suspended} = ApiKeys.suspend(@actor, key.id)
      assert ApiKeys.verify(secret) == {:error, {:suspended, suspended}}

      {:ok, active} = ApiKeys.unsuspend(@actor, key.id)

      assert ApiKeys.verify(secret) == {:ok, active}
    end

    test "get answers the key as unsuspend returned it" do
      key = suspended!()

      {:ok, active} = ApiKeys.unsuspend(@actor, key.id)

      assert ApiKeys.get(key.id) == active
    end
  end
end
