defmodule ApiKeys.ConcurrencyTest do
  # Calls made at the same moment, on connections of their own.
  #
  # The sandbox gives a test one connection, so tasks sharing it would run one after the
  # other. Everything here goes through real connections instead: this module never checks
  # out a sandbox connection. What it writes is therefore committed, and it deletes its rows
  # when a test ends.
  #
  # Not async: other tests count rows before and after a call, and would see these.
  #
  # These are tests of odds, not proofs. Each assertion holds for every order the calls can
  # run in, so a test passes if the tasks happen not to overlap.
  use ExUnit.Case, async: false

  import Ecto.Query

  alias ApiKeys.Repo
  alias ApiKeys.Schema.Event
  alias ApiKeys.Schema.Key
  alias Ecto.Adapters.SQL.Sandbox

  @actor "admin@example.com"

  # The key is created on a real connection, so it is committed. Created through the sandbox
  # it would sit in an open transaction: on PostgreSQL the tasks would not see it, and on
  # SQLite that transaction would hold the write lock until the tasks gave up waiting.
  setup do
    before = unboxed(&row_counts/0)
    {:ok, key, _secret} = unboxed(fn -> ApiKeys.create(@actor, "sensor") end)

    # on_exit runs in a process of its own, so it takes a real connection too. The events go
    # first: a key with events cannot be deleted. The counts show nothing is left behind.
    on_exit(fn ->
      unboxed(fn ->
        {events, _} = Repo.delete_all(from e in Event, where: e.key_id == ^key.id)
        {keys, _} = Repo.delete_all(from k in Key, where: k.id == ^key.id)

        assert keys == 1
        assert events >= 1
        assert row_counts() == before
      end)
    end)

    %{key: key}
  end

  # Runs the function on a real connection, outside the sandbox.
  defp unboxed(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp row_counts, do: {Repo.aggregate(Key, :count), Repo.aggregate(Event, :count)}

  # Runs each function in a task of its own, on a connection of its own, and answers what
  # they returned. The tasks are released together. A task takes its connection only once it
  # is released: there are more tasks than the pool has connections, so tasks that held one
  # while waiting for the others would stall.
  defp race(funs) do
    tasks =
      for fun <- funs do
        Task.async(fn ->
          receive do
            :go -> unboxed(fun)
          end
        end)
      end

    Enum.each(tasks, &send(&1.pid, :go))
    Task.await_many(tasks, 30_000)
  end

  defp events_of(key) do
    unboxed(fn -> Repo.all(from e in Event, where: e.key_id == ^key.id, order_by: e.id) end)
  end

  defp stored(key), do: unboxed(fn -> Repo.get!(Key, key.id) end)

  test "twenty suspends of one key at once write one event", %{key: key} do
    answers = race(List.duplicate(fn -> ApiKeys.suspend(@actor, key.id) end, 20))

    assert length(answers) == 20

    for answer <- answers do
      assert {:ok, %Key{state: :suspended}} = answer
    end

    assert Enum.map(events_of(key), & &1.action) == [:created, :suspended]
    assert stored(key).state == :suspended
  end

  test "twenty retires of one key at once: one succeeds, and one event is written", %{key: key} do
    answers = race(for n <- 1..20, do: fn -> ApiKeys.retire(@actor, key.id, "reason #{n}") end)

    assert [{:ok, retired}] = Enum.filter(answers, &match?({:ok, _key}, &1))
    assert Enum.count(answers, &(&1 == {:error, :retired})) == 19
    assert retired.state == :retired

    assert [created, event] = events_of(key)
    assert created.action == :created
    assert event.action == :retired
    assert event.inserted_at == retired.updated_at
    assert event.details["reason"] =~ ~r/\Areason \d+\z/
    assert stored(key).state == :retired
  end

  test "suspends and unsuspends of one key at once leave a history that alternates", %{key: key} do
    suspends = List.duplicate(fn -> ApiKeys.suspend(@actor, key.id) end, 10)
    unsuspends = List.duplicate(fn -> ApiKeys.unsuspend(@actor, key.id) end, 10)

    answers = race(Enum.shuffle(suspends ++ unsuspends))

    # The state on a returned key is not asserted. A call that finds nothing to do answers
    # the key as it read it, and a call going the other way can show in that.
    assert length(answers) == 20

    for answer <- answers do
      assert {:ok, %Key{}} = answer
    end

    # Every change starts from the state the one before it left, so the events alternate,
    # beginning with the suspend of the active key. Two events of a kind in a row would mean
    # a change was made twice.
    assert [:created | changes] = Enum.map(events_of(key), & &1.action)
    assert changes != []
    assert changes == [:suspended, :unsuspended] |> Stream.cycle() |> Enum.take(length(changes))

    last_state = if List.last(changes) == :suspended, do: :suspended, else: :active
    assert stored(key).state == last_state
  end
end
