defmodule ApiKeys.ListEventsTest do
  use ExUnit.Case, async: true

  import Ecto.Query

  alias ApiKeys.Repo
  alias ApiKeys.Schema.Event
  alias ApiKeys.Schema.Key
  alias Ecto.Adapters.SQL.Sandbox

  # Who changes a key. Keys are created by someone else, so an event's actor shows who it is
  # from.
  @actor "admin@example.com"
  @creator "creator@example.com"

  # The largest value a signed 64-bit integer holds.
  @max_int64 9_223_372_036_854_775_807

  setup do
    :ok = Sandbox.checkout(Repo)
  end

  defp create!(name \\ "sensor") do
    {:ok, key, _secret} = ApiKeys.create(@creator, name, "on the roof")
    key
  end

  # A key's events as stored, newest first, read with a query of the test's own.
  defp stored_events(key) do
    Repo.all(from e in Event, where: e.key_id == ^key.id, order_by: [desc: e.id])
  end

  # Writes events of a key directly, to give it more than the changes of a test would.
  defp insert_events!(key, count) do
    now = System.os_time(:second)

    rows =
      for _ <- 1..count do
        %{key_id: key.id, action: :suspended, actor: @actor, details: %{}, inserted_at: now}
      end

    {^count, _} = Repo.insert_all(Event, rows)
    :ok
  end

  # The number of rows in each table, as {keys, events}. Tests compare it before and after a
  # call, so they do not depend on the tables being empty to begin with.
  defp row_counts, do: {Repo.aggregate(Key, :count), Repo.aggregate(Event, :count)}

  # Every change the package can make to one key, in this order.
  defp change_in_every_way!(key) do
    {:ok, _} = ApiKeys.suspend(@actor, key.id)
    {:ok, _} = ApiKeys.unsuspend(@actor, key.id)
    {:ok, _} = ApiKeys.update(@actor, key.id, "mast", "on the mast")
    {:ok, _, _secret} = ApiKeys.regenerate(@actor, key.id)
    {:ok, _} = ApiKeys.retire(@actor, key.id, "taken down")
    :ok
  end

  describe "the events of a key" do
    test "are one created event for a new key" do
      key = create!()

      assert [event] = ApiKeys.list_events(key.id)
      assert event.key_id == key.id
      assert event.action == :created
      assert event.actor == @creator
      assert event.inserted_at == key.inserted_at

      assert event.details == %{
               "name" => "sensor",
               "description" => "on the roof",
               "secret_hint" => key.secret_hint,
               "expires_at" => nil
             }
    end

    test "come back newest first" do
      key = create!()
      change_in_every_way!(key)

      events = ApiKeys.list_events(key.id)
      ids = Enum.map(events, & &1.id)

      assert Enum.map(events, & &1.action) ==
               [:retired, :regenerated, :updated, :unsuspended, :suspended, :created]

      assert ids == Enum.sort(ids, :desc)
      assert ids == Enum.uniq(ids)
    end

    test "are the stored rows" do
      key = create!()
      change_in_every_way!(key)

      assert ApiKeys.list_events(key.id) == stored_events(key)
    end

    test "say who made each change" do
      key = create!()
      {:ok, _} = ApiKeys.suspend(@actor, key.id)

      assert [@actor, @creator] = Enum.map(ApiKeys.list_events(key.id), & &1.actor)
    end

    test "keep an old name readable after a rename" do
      key = create!("sensor")
      {:ok, _} = ApiKeys.update(@actor, key.id, "mast", "on the roof")

      assert [updated, created] = ApiKeys.list_events(key.id)
      assert updated.details == %{"name" => %{"from" => "sensor", "to" => "mast"}}
      assert created.details["name"] == "sensor"
    end

    test "are that key's only" do
      first = create!("first")
      second = create!("second")
      {:ok, _} = ApiKeys.suspend(@actor, first.id)

      assert [:suspended, :created] = Enum.map(ApiKeys.list_events(first.id), & &1.action)
      assert [:created] = Enum.map(ApiKeys.list_events(second.id), & &1.action)

      assert Enum.all?(ApiKeys.list_events(first.id), &(&1.key_id == first.id))
      assert Enum.all?(ApiKeys.list_events(second.id), &(&1.key_id == second.id))
    end

    test "are found by an id in upper case" do
      key = create!()

      assert ApiKeys.list_events(String.upcase(key.id)) == stored_events(key)
    end

    test "are read without anything being written" do
      key = create!()
      before = row_counts()

      ApiKeys.list_events(key.id)
      ApiKeys.list_events(key.id, limit: 1)
      ApiKeys.list_events(Ecto.UUID.generate())

      assert row_counts() == before
    end
  end

  describe "the limit" do
    test "is 100 when it is left out, and the newest are kept" do
      key = create!()
      insert_events!(key, 100)
      stored = stored_events(key)

      assert length(stored) == 101

      events = ApiKeys.list_events(key.id)

      assert length(events) == 100
      assert events == Enum.take(stored, 100)
      # The key's first event is the oldest, and the one left out.
      refute Enum.any?(events, &(&1.action == :created))
    end

    test "cuts at the newest events" do
      key = create!()
      change_in_every_way!(key)

      assert [:retired] = Enum.map(ApiKeys.list_events(key.id, limit: 1), & &1.action)

      assert [:retired, :regenerated] =
               Enum.map(ApiKeys.list_events(key.id, limit: 2), & &1.action)
    end

    test "above the number of events returns them all" do
      key = create!()
      {:ok, _} = ApiKeys.suspend(@actor, key.id)

      assert ApiKeys.list_events(key.id, limit: 3) == stored_events(key)
      assert ApiKeys.list_events(key.id, limit: @max_int64) == stored_events(key)
    end

    test "of one more than is shown tells whether there are more" do
      key = create!()
      {:ok, _} = ApiKeys.suspend(@actor, key.id)
      {:ok, _} = ApiKeys.unsuspend(@actor, key.id)

      # Three events. Asking for three to show two finds the extra one, and asking for four
      # to show three does not.
      assert length(ApiKeys.list_events(key.id, limit: 3)) == 3
      assert length(ApiKeys.list_events(key.id, limit: 4)) == 3
    end
  end

  describe "an id that matches no key" do
    test "answers an empty list for an unknown UUID" do
      create!()

      assert ApiKeys.list_events(Ecto.UUID.generate()) == []
    end

    test "answers an empty list for an id that is not a UUID, and does not raise" do
      create!()

      for id <- ["abc", "", "not-a-uuid", "123e4567-e89b-12d3-a456-42661417400", nil, 123, :id] do
        assert ApiKeys.list_events(id) == []
        assert ApiKeys.list_events(id, limit: 5) == []
      end
    end

    test "answers an empty list for 16 arbitrary bytes, which are a UUID in its raw form" do
      create!()

      assert ApiKeys.list_events("abcdefghijklmnop") == []
    end
  end

  describe "a bad option" do
    test "raises for an option the function does not take, and names it" do
      key = create!()

      # The first two are options of list/1.
      for {option, opts} <- [
            states: [states: [:active]],
            updated_since: [updated_since: 0],
            limits: [limits: 5],
            foo: [limit: 5, foo: 1]
          ] do
        error = assert_raise ArgumentError, fn -> ApiKeys.list_events(key.id, opts) end

        assert Exception.message(error) ==
                 "ApiKeys.list_events/2: unknown option #{inspect(option)}. " <>
                   "The only option is :limit."
      end
    end

    test "raises for a limit that is not a positive integer" do
      key = create!()

      for limit <- [0, -1, 1.5, "10", nil, :infinity, [10]] do
        assert_raise ArgumentError, ~r/:limit must be a positive integer/, fn ->
          ApiKeys.list_events(key.id, limit: limit)
        end
      end
    end

    test "raises for a limit that does not fit in 64 bits" do
      key = create!()

      assert_raise ArgumentError,
                   ~r/:limit must be a positive integer that fits in 64 bits/,
                   fn ->
                     ApiKeys.list_events(key.id, limit: @max_int64 + 1)
                   end
    end

    test "raises for the limit given twice" do
      key = create!()

      assert_raise ArgumentError, ~r/:limit is given more than once/, fn ->
        ApiKeys.list_events(key.id, limit: 5, limit: 10)
      end

      # Also when both values are the same: it is still a mistake in the calling code.
      assert_raise ArgumentError, ~r/:limit is given more than once/, fn ->
        ApiKeys.list_events(key.id, limit: 5, limit: 5)
      end
    end

    test "raises for options that are not a keyword list" do
      key = create!()

      for opts <- [
            %{limit: 5},
            nil,
            :limit,
            "limit",
            5,
            [:limit],
            [{"limit", 1}],
            [{:limit, 1} | :x]
          ] do
        assert_raise ArgumentError, ~r/the options must be a keyword list/, fn ->
          ApiKeys.list_events(key.id, opts)
        end
      end
    end

    test "raises whatever the id is, because the options are checked first" do
      for id <- [Ecto.UUID.generate(), "not-a-uuid", nil] do
        assert_raise ArgumentError, ~r/:limit must be a positive integer/, fn ->
          ApiKeys.list_events(id, limit: 0)
        end

        assert_raise ArgumentError, ~r/unknown option :states/, fn ->
          ApiKeys.list_events(id, states: [:active])
        end
      end
    end

    test "does not repeat the value in the message" do
      key = create!()

      error =
        assert_raise ArgumentError, fn -> ApiKeys.list_events(key.id, limit: "ninety-nine") end

      refute Exception.message(error) =~ "ninety"
    end
  end
end
