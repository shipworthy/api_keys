defmodule ApiKeys.ListTest do
  use ExUnit.Case, async: true

  import Ecto.Query

  alias ApiKeys.Repo
  alias ApiKeys.Schema.Event
  alias ApiKeys.Schema.Key

  # Who changes a key. Keys are created by someone else.
  @actor "admin@example.com"
  @creator "creator@example.com"

  # The smallest and the largest value a signed 64-bit integer holds.
  @min_int64 -9_223_372_036_854_775_808
  @max_int64 9_223_372_036_854_775_807

  @every_state [:active, :suspended, :retired, :expired]

  # list/1 reads the whole table, so these tests assert on every key in it. In the sandbox a
  # test sees its own rows and committed ones, and nothing should be committed. That is
  # checked here and not assumed, so that a leftover row fails with its cause and not as a
  # wrong list in every test.
  setup do
    :ok = ApiKeys.TestSandbox.checkout()

    assert Repo.aggregate(Key, :count) == 0, """
    The api_keys table holds rows that this test did not make, and list/1 would return them.
    They are committed rows, left by one of two things:

      - a test in concurrency_test.exs that did not clean up after itself
      - keys made in a dev session, such as iex -S mix: dev and test use one database,
        because config/config.exs has no per-environment settings

    Delete the rows of api_key_events, then those of api_keys, and run the tests again.
    """

    :ok
  end

  defp create!(lifetime \\ nil) do
    {:ok, key, _secret} = ApiKeys.create(@creator, "sensor", "on the roof", lifetime)
    key
  end

  # Writes columns of a key directly: the time it was last changed, a state with no event,
  # or an expiry that has passed.
  defp set!(key, fields) do
    {1, _} = Repo.update_all(from(k in Key, where: k.id == ^key.id), set: fields)
    :ok
  end

  defp ids(keys), do: Enum.map(keys, & &1.id)

  # The ids list/1 answers for the options, sorted, for tests that are not about the order.
  defp listed(opts), do: opts |> ApiKeys.list() |> ids() |> Enum.sort()

  defp an_hour_ago, do: System.os_time(:second) - 3_600

  # The number of rows in each table, as {keys, events}.
  defp row_counts, do: {Repo.aggregate(Key, :count), Repo.aggregate(Event, :count)}

  # A distinct 64-character hex string per call, shaped like a SHA-256 hash.
  defp random_hash, do: Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

  # Writes keys directly, each last changed a second before the one before it. Answers their
  # ids, most recently changed first: the order list/1 gives them.
  defp insert_keys!(count) do
    now = System.os_time(:second)

    rows =
      for age <- 1..count do
        %{
          id: Ecto.UUID.generate(),
          name: "key #{age}",
          description: "",
          state: :active,
          secret_hint: "3f9a",
          secret_hash: random_hash(),
          inserted_at: now - age,
          updated_at: now - age
        }
      end

    {^count, _} = Repo.insert_all(Key, rows)
    ids(rows)
  end

  # A key in every stored state, with no expiry, one that is ahead and one that has passed.
  # Answers a map from {stored state, expiry} to the key's id.
  defp grid do
    for state <- [:active, :suspended, :retired], expiry <- [:none, :ahead, :passed], into: %{} do
      key = create!(if expiry == :none, do: nil, else: 3_600)
      set!(key, state: state)
      if expiry == :passed, do: set!(key, expires_at: an_hour_ago())

      {{state, expiry}, key.id}
    end
  end

  # The ids of the grid for the given places in it, sorted.
  defp at(grid, places), do: places |> Enum.map(&Map.fetch!(grid, &1)) |> Enum.sort()

  describe "with no options" do
    test "answers an empty list when there are no keys" do
      assert ApiKeys.list() == []
      assert ApiKeys.list([]) == []
    end

    test "returns keys in every state" do
      grid = grid()

      assert listed([]) == Enum.sort(Map.values(grid))
      assert Enum.sort(Enum.uniq(Enum.map(ApiKeys.list(), & &1.state))) == Enum.sort(@every_state)
    end

    test "returns each key as get/1 does, with the state that applies and no hash" do
      grid()

      keys = ApiKeys.list()

      assert length(keys) == 9

      for key <- keys do
        assert key == ApiKeys.get(key.id)
        assert key.secret_hash == nil
      end
    end

    test "answers the same with an empty list of options" do
      grid()

      assert ApiKeys.list([]) == ApiKeys.list()
    end

    test "writes nothing" do
      grid()
      before = row_counts()

      ApiKeys.list()
      ApiKeys.list(states: [:active], updated_since: 0, limit: 2)
      ApiKeys.list(states: [])

      assert row_counts() == before
    end
  end

  describe "the order" do
    test "is most recently updated first" do
      now = System.os_time(:second)
      [a, b, c] = for _ <- 1..3, do: create!()
      set!(a, updated_at: now - 30)
      set!(b, updated_at: now - 10)
      set!(c, updated_at: now - 20)

      assert ids(ApiKeys.list()) == [b.id, c.id, a.id]
    end

    test "is by id, descending, for keys updated in the same second" do
      then = an_hour_ago()
      created = for _ <- 1..6, do: create!()
      for key <- created, do: set!(key, updated_at: then)

      # An id is lower-case hex with hyphens in fixed places, so its text sorts as its bytes
      # do, and both databases must agree with this.
      assert ids(ApiKeys.list()) == Enum.sort(ids(created), :desc)
    end

    test "puts the time before the id" do
      now = System.os_time(:second)
      created = for _ <- 1..4, do: create!()
      [lowest | others] = Enum.sort_by(created, & &1.id)
      for key <- others, do: set!(key, updated_at: now - 60)
      set!(lowest, updated_at: now)

      assert hd(ApiKeys.list()).id == lowest.id
    end
  end

  # updated_at is in whole seconds, so two keys changed in one test tie on it and fall to
  # the id, which is random. Each of these tests therefore makes one change, to keys that
  # were all last changed an hour ago.
  #
  # The key that is changed is the one list/1 returns last. Among keys of one age the key
  # with the highest id is first already, and a test that happened to change that one would
  # pass whether or not the change moved it.
  describe "a change moves a key to the top:" do
    # Three keys, all last changed an hour ago. Answers the one list/1 returns last.
    defp last_of_three do
      then = an_hour_ago()
      for _ <- 1..3, do: set!(create!(), updated_at: then)

      List.last(ApiKeys.list())
    end

    defp assert_moves_to_top(key, change) do
      assert List.last(ApiKeys.list()).id == key.id

      change.(key.id)

      assert [first, _, _] = ApiKeys.list()
      assert first.id == key.id
    end

    test "suspend" do
      assert_moves_to_top(last_of_three(), fn id ->
        {:ok, _} = ApiKeys.suspend(@actor, id)
      end)
    end

    test "unsuspend" do
      key = last_of_three()
      # Suspended here and not through suspend/2, which would move the key by itself. This
      # leaves its updated_at, and so its place, as it was.
      set!(key, state: :suspended)

      assert_moves_to_top(key, fn id ->
        {:ok, _} = ApiKeys.unsuspend(@actor, id)
      end)
    end

    test "update" do
      assert_moves_to_top(last_of_three(), fn id ->
        {:ok, _} = ApiKeys.update(@actor, id, "mast", "on the mast")
      end)
    end

    test "regenerate" do
      assert_moves_to_top(last_of_three(), fn id ->
        {:ok, _, _secret} = ApiKeys.regenerate(@actor, id)
      end)
    end

    test "retire" do
      assert_moves_to_top(last_of_three(), fn id ->
        {:ok, _} = ApiKeys.retire(@actor, id, "taken down")
      end)
    end
  end

  describe "what does not move a key" do
    test "using it" do
      # verify/1 records the key's last use, and that write must not set updated_at.
      then = an_hour_ago()
      {:ok, used, secret} = ApiKeys.create(@creator, "sensor")
      set!(used, updated_at: then - 60)
      for _ <- 1..2, do: set!(create!(), updated_at: then)
      before = ids(ApiKeys.list())

      assert List.last(before) == used.id
      assert {:ok, _key} = ApiKeys.verify(secret)
      # The use was recorded, so the order below is that of a key that was written to.
      assert is_integer(ApiKeys.get(used.id).last_used_at)
      assert ids(ApiKeys.list()) == before
    end

    test "exporting it" do
      # export_key/3 takes the key with an update that changes nothing, and then writes an
      # event. Neither may set updated_at.
      then = an_hour_ago()
      exported = create!()
      set!(exported, updated_at: then - 60)
      for _ <- 1..2, do: set!(create!(), updated_at: then)
      before = ids(ApiKeys.list())
      {keys, events} = row_counts()

      assert List.last(before) == exported.id
      assert {:ok, _record} = ApiKeys.export_key(@actor, exported.id)
      # The export was made, so the order below is that of a key that was exported.
      assert row_counts() == {keys, events + 1}
      assert ids(ApiKeys.list()) == before
      assert ApiKeys.get(exported.id).updated_at == then - 60
      # A time bound does not find it either: nothing about the key is newer.
      assert ApiKeys.list(updated_since: then + 1) == []
    end

    test "a change that finds nothing to do" do
      then = an_hour_ago()
      key = create!()
      set!(key, updated_at: then - 60)
      for _ <- 1..2, do: set!(create!(), updated_at: then)
      before = ids(ApiKeys.list())

      assert List.last(before) == key.id
      assert {:ok, _key} = ApiKeys.unsuspend(@actor, key.id)
      assert {:ok, _key} = ApiKeys.update(@actor, key.id, "sensor", "on the roof")
      assert ids(ApiKeys.list()) == before
    end
  end

  describe "states" do
    test "returns the keys to which each state applies" do
      grid = grid()

      assert listed(states: [:active]) == at(grid, [{:active, :none}, {:active, :ahead}])

      assert listed(states: [:suspended]) ==
               at(grid, [{:suspended, :none}, {:suspended, :ahead}])

      assert listed(states: [:retired]) ==
               at(grid, [{:retired, :none}, {:retired, :ahead}, {:retired, :passed}])

      assert listed(states: [:expired]) == at(grid, [{:active, :passed}, {:suspended, :passed}])
    end

    test "finds under each state the keys that get/1 reports in it" do
      # The filter is the state rule in SQL, and get/1 applies it in Elixir. This holds the
      # one to the other.
      grid = grid()

      for state <- @every_state do
        reported = Enum.filter(Map.values(grid), &(ApiKeys.get(&1).state == state))

        assert reported != []
        assert listed(states: [state]) == Enum.sort(reported)
      end
    end

    test "returns every key with a state that was asked for" do
      grid()

      for states <- [[:active], [:expired], [:suspended, :retired], [:active, :expired]] do
        keys = ApiKeys.list(states: states)

        assert keys != []
        assert Enum.all?(keys, &(&1.state in states))
      end
    end

    test "returns the keys of any of several states" do
      grid = grid()

      assert listed(states: [:active, :suspended]) ==
               Enum.sort(listed(states: [:active]) ++ listed(states: [:suspended]))

      assert listed(states: [:expired, :retired]) ==
               Enum.sort(listed(states: [:expired]) ++ listed(states: [:retired]))

      assert listed(states: @every_state) == Enum.sort(Map.values(grid))
      assert ApiKeys.list(states: @every_state) == ApiKeys.list()
    end

    test "returns no keys for an empty list of states" do
      grid()

      assert ApiKeys.list(states: []) == []
      assert ApiKeys.list(states: [], updated_since: 0, limit: 5) == []
    end

    test "takes a state named twice as named once" do
      grid()

      assert ApiKeys.list(states: [:active, :active]) == ApiKeys.list(states: [:active])

      assert ApiKeys.list(states: [:retired, :active, :retired, :active]) ==
               ApiKeys.list(states: [:active, :retired])
    end

    test "keeps the order" do
      now = System.os_time(:second)
      [a, b, c] = for _ <- 1..3, do: create!()
      set!(a, updated_at: now - 30, state: :suspended)
      set!(b, updated_at: now - 10)
      set!(c, updated_at: now - 20, state: :suspended)

      assert ids(ApiKeys.list(states: [:suspended])) == [c.id, a.id]
      assert ids(ApiKeys.list(states: [:suspended, :active])) == [b.id, c.id, a.id]
    end

    test "filters before the limit cuts" do
      # Three expired keys changed most recently, and two active ones changed before them.
      # A filter applied to the first two keys of the list would find no active key.
      now = System.os_time(:second)
      expired = for _ <- 1..3, do: create!(3_600)
      active = for _ <- 1..2, do: create!()
      for key <- expired, do: set!(key, expires_at: now - 3_600, updated_at: now)
      for key <- active, do: set!(key, updated_at: now - 60)

      assert Enum.all?(ApiKeys.list(limit: 2), &(&1.state == :expired))
      assert listed(states: [:active], limit: 2) == Enum.sort(ids(active))
    end
  end

  describe "updated_since" do
    test "keeps the keys updated at that time or after it" do
      time = an_hour_ago()
      [before, at_it, after_it] = for _ <- 1..3, do: create!()
      set!(before, updated_at: time - 1)
      set!(at_it, updated_at: time)
      set!(after_it, updated_at: time + 1)

      assert ids(ApiKeys.list(updated_since: time)) == [after_it.id, at_it.id]
      assert ids(ApiKeys.list(updated_since: time + 1)) == [after_it.id]
      assert ids(ApiKeys.list(updated_since: time - 1)) == [after_it.id, at_it.id, before.id]
    end

    test "returns no keys for a time that is still ahead" do
      create!()

      assert ApiKeys.list(updated_since: System.os_time(:second) + 3_600) == []
    end

    test "returns every key for a time before any of them" do
      keys = for _ <- 1..3, do: create!()

      assert listed(updated_since: 0) == Enum.sort(ids(keys))
      assert listed(updated_since: -1) == Enum.sort(ids(keys))
    end

    test "with the retired state, returns the keys retired since then" do
      time = an_hour_ago()
      retired_since = create!()
      retired_before = create!()
      active = create!()
      {:ok, _} = ApiKeys.retire(@actor, retired_since.id)
      {:ok, _} = ApiKeys.retire(@actor, retired_before.id)
      # A retired key's updated_at is the time it was retired. This one was retired earlier.
      set!(retired_before, updated_at: time - 60)

      assert ids(ApiKeys.list(states: [:retired], updated_since: time)) == [retired_since.id]
      # The active key was changed since then too, and is not retired.
      assert active.id in listed(updated_since: time)
    end

    test "is applied before the limit cuts" do
      time = an_hour_ago()
      [old, new, newer] = for _ <- 1..3, do: create!()
      set!(old, updated_at: time - 60)
      set!(new, updated_at: time + 10)
      set!(newer, updated_at: time + 20)

      assert ids(ApiKeys.list(updated_since: time, limit: 5)) == [newer.id, new.id]
      assert ids(ApiKeys.list(updated_since: time, limit: 1)) == [newer.id]
    end
  end

  describe "the limit" do
    test "is 100 when it is left out, and the most recently updated are kept" do
      inserted = insert_keys!(101)
      keys = ApiKeys.list()

      assert length(keys) == 100
      assert ids(keys) == Enum.take(inserted, 100)
    end

    test "cuts at the most recently updated keys" do
      inserted = insert_keys!(5)

      assert ids(ApiKeys.list(limit: 1)) == Enum.take(inserted, 1)
      assert ids(ApiKeys.list(limit: 2)) == Enum.take(inserted, 2)
    end

    test "above the number of keys returns them all" do
      inserted = insert_keys!(3)

      assert ids(ApiKeys.list(limit: 4)) == inserted
      assert ids(ApiKeys.list(limit: 150)) == inserted
    end

    test "above 100 returns more than 100" do
      inserted = insert_keys!(101)

      assert ids(ApiKeys.list(limit: 101)) == inserted
    end
  end

  describe "the widest values" do
    test "are accepted: the largest limit and both ends of the time range" do
      key = create!()

      assert ids(ApiKeys.list(limit: @max_int64)) == [key.id]
      assert ids(ApiKeys.list(updated_since: @min_int64)) == [key.id]
      assert ApiKeys.list(updated_since: @max_int64) == []
    end
  end

  describe "a bad option" do
    test "raises for an option the function does not take, and names it" do
      for {option, opts} <- [
            state: [state: [:active]],
            since: [updated_since: 0, since: 0],
            foo: [foo: 1]
          ] do
        error = assert_raise ArgumentError, fn -> ApiKeys.list(opts) end

        assert Exception.message(error) ==
                 "ApiKeys.list/1: unknown option #{inspect(option)}. " <>
                   "The options are :states, :updated_since and :limit."
      end
    end

    test "raises for states that are not a list of the four states" do
      for states <- [
            :active,
            "active",
            ["active"],
            [:active, :deleted],
            [:active, nil],
            [[:active]],
            [:active | :retired],
            %{active: true},
            nil
          ] do
        assert_raise ArgumentError, ~r/:states must be a list of :active, :suspended/, fn ->
          ApiKeys.list(states: states)
        end
      end
    end

    test "raises for a limit that is not a positive integer" do
      for limit <- [0, -1, 1.5, "10", nil, :infinity, [10]] do
        assert_raise ArgumentError, ~r/:limit must be a positive integer/, fn ->
          ApiKeys.list(limit: limit)
        end
      end
    end

    test "raises for an updated_since that is not an integer" do
      for time <- ["x", 1.5, nil, :now, [0], DateTime.from_unix!(0)] do
        assert_raise ArgumentError, ~r/:updated_since must be an integer of epoch seconds/, fn ->
          ApiKeys.list(updated_since: time)
        end
      end
    end

    test "raises for a number that does not fit in 64 bits" do
      assert_raise ArgumentError, ~r/:limit must be .* that fits in 64 bits/, fn ->
        ApiKeys.list(limit: @max_int64 + 1)
      end

      for time <- [@max_int64 + 1, @min_int64 - 1] do
        assert_raise ArgumentError, ~r/:updated_since must be .* that fits in 64 bits/, fn ->
          ApiKeys.list(updated_since: time)
        end
      end
    end

    test "raises for an option given twice" do
      for {option, opts} <- [
            limit: [limit: 5, limit: 10],
            limit: [limit: 5, states: [:active], limit: 5],
            states: [states: [:active], states: [:retired]],
            updated_since: [updated_since: 0, updated_since: 0]
          ] do
        message = "ApiKeys.list/1: #{inspect(option)} is given more than once"

        assert_raise ArgumentError, message, fn -> ApiKeys.list(opts) end
      end
    end

    test "raises for options that are not a keyword list" do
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
        assert_raise ArgumentError, "ApiKeys.list/1: the options must be a keyword list", fn ->
          ApiKeys.list(opts)
        end
      end
    end

    test "raises for one bad option among good ones" do
      assert_raise ArgumentError, ~r/:limit must be a positive integer/, fn ->
        ApiKeys.list(states: [:active], updated_since: 0, limit: 0)
      end

      # Also when the states are empty, which would otherwise answer without a query.
      assert_raise ArgumentError, ~r/:limit must be a positive integer/, fn ->
        ApiKeys.list(states: [], limit: 0)
      end
    end

    test "does not repeat the value in the message" do
      error = assert_raise ArgumentError, fn -> ApiKeys.list(limit: "ninety-nine") end

      assert Exception.message(error) ==
               "ApiKeys.list/1: :limit must be a positive integer that fits in 64 bits"
    end
  end
end
