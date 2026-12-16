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
  # There are two kinds of test here. Those under "one call held open" keep the first call's
  # transaction open while a second call is made. On PostgreSQL the first is released only
  # once the second has been seen waiting behind it, so the two overlap on every run. On
  # SQLite that is not shown: the second cannot begin until the first commits, and the two
  # may simply run one after the other. The others release twenty tasks together, and are
  # tests of odds, not proofs: each assertion holds for every order the calls can run in, so
  # a test passes if the tasks happen not to overlap.
  use ExUnit.Case, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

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
    {:ok, key, secret} = unboxed(fn -> ApiKeys.create(@actor, "sensor") end)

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

    %{key: key, secret: secret}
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

  defp events_of(key, action), do: Enum.filter(events_of(key), &(&1.action == action))

  defp verify(secret), do: unboxed(fn -> ApiKeys.verify(secret) end)

  defp sha256_hex(text), do: Base.encode16(:crypto.hash(:sha256, text), case: :lower)

  defp clock, do: System.os_time(:second)

  # An export record of the setup key that can be imported here. The setup key is committed
  # and holds the record's hash, so an import would find it taken. The key is therefore
  # regenerated after the export, which gives it another hash and leaves the record's
  # free, as it is on an instance that has never seen the key. Both calls are on real
  # connections, like the key itself.
  #
  # What imports of the record leave is deleted when the test ends: the copies, and their
  # events first. They are committed, the module's cleanup deletes the setup key only and
  # then counts the rows, and list_test.exs refuses to run on a table that holds rows it
  # did not make. This is an on_exit and not an `after` in the test: a task that raises
  # takes the test's process with it, and an `after` does not run then. It is registered
  # after the module's cleanup, and ExUnit runs the last one registered first.
  defp free_record!(key) do
    {:ok, record} = unboxed(fn -> ApiKeys.export_key(@actor, key.id) end)
    on_exit(fn -> delete_copies!(record, key) end)
    {:ok, _key, _secret} = unboxed(fn -> ApiKeys.regenerate(@actor, key.id) end)
    record
  end

  # The keys that have the record's hash, the setup key left out.
  defp copies(record, key) do
    from k in Key, where: k.secret_hash == ^record["secret_hash"] and k.id != ^key.id
  end

  # Deletes the copies made from a record, and their events first.
  #
  # The setup key is left out by its id. If it was not regenerated, the record's hash is
  # still its own, and a cleanup by the hash alone would delete it: the module's cleanup
  # would then fail on its count of one key, on top of the failure that mattered.
  defp delete_copies!(record, key) do
    unboxed(fn ->
      ids = select(copies(record, key), [k], k.id)

      Repo.delete_all(from e in Event, where: e.key_id in subquery(ids))
      Repo.delete_all(copies(record, key))
    end)
  end

  # Read from configuration, not from ApiKeys.Repo.__adapter__/0, which the compiler knows
  # the one answer of.
  defp postgres?, do: Application.get_env(:api_keys, :adapter) != Ecto.Adapters.SQLite3

  # Asserts that the events are a chain: the first starts from `original`, and each of the
  # others from the value the one before it left. Answers the value the last one left, which
  # is `original` when there are no events.
  defp assert_chain(events, field, original) do
    froms = Enum.map(events, & &1.details[field]["from"])
    tos = Enum.map(events, & &1.details[field]["to"])

    assert froms == Enum.drop([original | tos], -1)
    List.last([original | tos])
  end

  # Makes the call `first` and keeps its transaction open, makes the call `second` behind
  # it, then lets the first commit. Answers what the two calls returned, as {first, second}.
  #
  # On PostgreSQL the first is released only once the second has been seen waiting for it,
  # so the two overlap on every run. On SQLite there is nothing to see and no need: the
  # first holds the database's write lock, so the second cannot begin its transaction until
  # the first commits.
  defp held(first, second) do
    test = self()
    holder = Task.async(fn -> unboxed(fn -> hold(test, first) end) end)

    # A first call that never returns fails the test here.
    assert_receive {:holding, _answer}, 5_000

    # The release is sent from the `after`, and only from there, so the first transaction
    # is told to end however the `try` ends. Left open, it would keep its lock, and the
    # module's cleanup would wait behind it. The `after` does not await: a task can be
    # awaited once.
    waiter =
      try do
        waiter = Task.async(fn -> unboxed(fn -> behind(test, second) end) end)
        if postgres?(), do: assert_waiting()
        waiter
      after
        send(holder.pid, :release)
      end

    # Longer than SQLite's busy timeout of 5 seconds.
    [first_answer, second_answer] = Task.await_many([holder, waiter], 15_000)
    {first_answer, second_answer}
  end

  # The package's own transaction joins this one, so the call returns with its lock still
  # held. The lock goes when this function ends and the outer transaction commits.
  defp hold(test, first) do
    {:ok, answer} =
      Repo.transaction(fn ->
        answer = first.()
        send(test, {:holding, answer})

        receive do
          :release -> answer
        end
      end)

    answer
  end

  # On PostgreSQL the task says which backend it is before it calls, so the test can ask
  # whether that backend is waiting. Inside unboxed/1 a task keeps one connection for all
  # its queries, so the backend that reports is the one that then waits.
  defp behind(test, second) do
    if postgres?() do
      %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
      send(test, {:backend, backend})
    end

    second.()
  end

  # Asks, on a connection of the test's own, whether the second call's backend is waiting
  # for a lock, again and again until it is or 5 seconds have passed. The query is its own
  # pause: there is no sleep between tries.
  defp assert_waiting do
    assert_receive {:backend, backend}, 5_000
    deadline = System.monotonic_time(:millisecond) + 5_000

    assert unboxed(fn -> waiting?(backend, deadline) end),
           "the second call was never seen waiting for the first"
  end

  defp waiting?(backend, deadline) do
    %{rows: [[waiting]]} =
      Repo.query!("SELECT cardinality(pg_blocking_pids($1)) > 0", [backend])

    cond do
      waiting -> true
      System.monotonic_time(:millisecond) > deadline -> false
      true -> waiting?(backend, deadline)
    end
  end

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

  # update/4 and regenerate/2 look at a key and then change it. Each begins with an update
  # that changes nothing and takes the key's row lock, so a second call waits for the first
  # and then sees what it left. With a plain read in its place, every test in this block
  # fails on PostgreSQL: the second call reads the key as it was before the first.
  describe "one call held open, and a second behind it:" do
    test "a rename behind a rename starts from the name the first one left", %{key: key} do
      {first, second} =
        held(
          fn -> ApiKeys.update(@actor, key.id, "roof", "") end,
          fn -> ApiKeys.update(@actor, key.id, "mast", "") end
        )

      assert {:ok, %Key{name: "roof"}} = first
      assert {:ok, %Key{name: "mast"}} = second

      assert [first_event, second_event] = events_of(key, :updated)
      assert first_event.details == %{"name" => %{"from" => "sensor", "to" => "roof"}}
      assert second_event.details == %{"name" => %{"from" => "roof", "to" => "mast"}}
      assert stored(key).name == "mast"
    end

    test "a rename behind the same rename finds nothing to change", %{key: key} do
      rename = fn -> ApiKeys.update(@actor, key.id, "roof", "") end

      {first, second} = held(rename, rename)

      assert {:ok, %Key{name: "roof"}} = first
      assert first == second

      assert [event] = events_of(key, :updated)
      assert event.details == %{"name" => %{"from" => "sensor", "to" => "roof"}}
    end

    test "an update behind a rename is not merged with it: the later one wins", %{key: key} do
      # The second caller read the key before the rename, and sends the old name back with
      # its new description.
      {first, second} =
        held(
          fn -> ApiKeys.update(@actor, key.id, "roof", "") end,
          fn -> ApiKeys.update(@actor, key.id, "sensor", "on the mast") end
        )

      assert {:ok, %Key{name: "roof", description: ""}} = first
      assert {:ok, %Key{name: "sensor", description: "on the mast"} = returned} = second
      assert returned == %{stored(key) | secret_hash: nil}

      # Its event says what it replaced: the name the rename had just set.
      assert [_first_event, second_event] = events_of(key, :updated)

      assert second_event.details == %{
               "name" => %{"from" => "roof", "to" => "sensor"},
               "description" => %{"from" => "", "to" => "on the mast"}
             }
    end

    test "an update behind a retire is refused, and changes nothing", %{key: key} do
      {first, second} =
        held(
          fn -> ApiKeys.retire(@actor, key.id, "contract ended") end,
          fn -> ApiKeys.update(@actor, key.id, "roof", "") end
        )

      assert {:ok, %Key{state: :retired} = retired} = first
      assert second == {:error, :retired}

      assert Enum.map(events_of(key), & &1.action) == [:created, :retired]
      assert %{stored(key) | secret_hash: nil} == retired
    end

    test "a regenerate behind a regenerate starts from the hint the first one left", %{
      key: key,
      secret: original
    } do
      regenerate = fn -> ApiKeys.regenerate(@actor, key.id) end

      {first, second} = held(regenerate, regenerate)

      assert {:ok, first_key, first_secret} = first
      assert {:ok, second_key, second_secret} = second

      assert [first_event, second_event] = events_of(key, :regenerated)

      assert first_event.details["secret_hint"] ==
               %{"from" => key.secret_hint, "to" => first_key.secret_hint}

      assert second_event.details["secret_hint"] ==
               %{"from" => first_key.secret_hint, "to" => second_key.secret_hint}

      # Only the later secret verifies.
      assert verify(original) == {:error, :unknown}
      assert verify(first_secret) == {:error, :unknown}
      assert {:ok, %Key{}} = verify(second_secret)
    end

    # export_key/3 changes nothing on the key, and begins with the same update all the same.
    # It is what makes the hash in a record the key's hash at the time of the exported
    # event. With a plain read in its place, the export below would not wait on PostgreSQL:
    # it would read the key as it was before the regenerate, and answer a record with a
    # hash that no secret has any more.
    test "an export behind a regenerate answers a record with the new hash", %{key: key} do
      {first, second} =
        held(
          fn -> ApiKeys.regenerate(@actor, key.id) end,
          fn -> ApiKeys.export_key(@actor, key.id) end
        )

      assert {:ok, regenerated, "ak_" <> random} = first
      assert {:ok, record} = second

      # On SQLite too: the export cannot begin until the regenerate has committed.
      assert record["secret_hash"] == sha256_hex(random)
      assert record["secret_hint"] == regenerated.secret_hint
      assert record["secret_hash"] == stored(key).secret_hash
      assert Enum.map(events_of(key), & &1.action) == [:created, :regenerated, :exported]
    end

    test "a regenerate behind an export leaves the record with the hash the key had", %{
      key: key,
      secret: "ak_" <> random
    } do
      {first, second} =
        held(
          fn -> ApiKeys.export_key(@actor, key.id) end,
          fn -> ApiKeys.regenerate(@actor, key.id) end
        )

      assert {:ok, record} = first
      assert {:ok, regenerated, _secret} = second

      # The record is of the key as it was when the exported event was written: the hash
      # of the first secret. The regenerate waited, and its event comes after.
      assert record["secret_hash"] == sha256_hex(random)
      assert record["secret_hint"] == key.secret_hint
      assert Enum.map(events_of(key), & &1.action) == [:created, :exported, :regenerated]

      # The key has moved on since, and the record has not.
      row = stored(key)
      assert row.secret_hash != record["secret_hash"]
      assert %{row | secret_hash: nil} == regenerated

      assert [event] = events_of(key, :regenerated)
      assert event.details["secret_hint"]["from"] == record["secret_hint"]
    end

    test "an export behind a retire is refused, and writes nothing", %{key: key} do
      {first, second} =
        held(
          fn -> ApiKeys.retire(@actor, key.id, "contract ended") end,
          fn -> ApiKeys.export_key(@actor, key.id) end
        )

      assert {:ok, %Key{state: :retired} = retired} = first
      assert second == {:error, :retired}

      assert Enum.map(events_of(key), & &1.action) == [:created, :retired]
      assert %{stored(key) | secret_hash: nil} == retired
    end

    # The suspended answer is decided on the row the update returned, with the key held. On
    # PostgreSQL the export began while the key was still active, so an answer taken from a
    # read made before the wait would be a record.
    test "an export behind a suspend is refused, and writes nothing", %{key: key} do
      {first, second} =
        held(
          fn -> ApiKeys.suspend(@actor, key.id) end,
          fn -> ApiKeys.export_key(@actor, key.id) end
        )

      assert {:ok, %Key{state: :suspended} = suspended} = first
      assert second == {:error, :suspended}

      assert Enum.map(events_of(key), & &1.action) == [:created, :suspended]
      assert %{stored(key) | secret_hash: nil} == suspended
    end

    # The unique index on the hash decides whether a key already has it, and not a read
    # made beforehand. On PostgreSQL the second import's insert waits for the first, which
    # has inserted the hash and not yet committed, and is refused when it commits.
    test "an import behind an import of the same record is refused", %{key: key} do
      record = free_record!(key)

      {first, second} =
        held(
          fn -> ApiKeys.import_key(@actor, record) end,
          fn -> ApiKeys.import_key(@actor, record) end
        )

      assert {:ok, %Key{} = copy} = first
      assert second == {:error, :already_exists}

      assert [row] = unboxed(fn -> Repo.all(copies(record, key)) end)
      assert row.id == copy.id
      assert Enum.map(events_of(copy), & &1.action) == [:imported]
    end
  end

  describe "twenty at once:" do
    test "imports of one record make one key, and the others answer :already_exists", %{
      key: key,
      secret: secret
    } do
      record = free_record!(key)

      answers = race(List.duplicate(fn -> ApiKeys.import_key(@actor, record) end, 20))

      assert length(answers) == 20
      assert [{:ok, %Key{} = copy}] = Enum.filter(answers, &match?({:ok, _key}, &1))
      assert Enum.count(answers, &(&1 == {:error, :already_exists})) == 19
      assert copy.id != key.id

      # One row has the record's hash, and one event says where it came from.
      assert [row] = unboxed(fn -> Repo.all(copies(record, key)) end)
      assert %{row | secret_hash: nil} == copy
      assert stored(key).secret_hash != record["secret_hash"]

      assert [event] = events_of(copy)
      assert event.action == :imported
      assert event.details["source_id"] == key.id

      # The secret the setup key was created with is the copy's now.
      assert {:ok, verified} = verify(secret)
      assert verified.id == copy.id
    end

    test "renames of one key, each to a name of its own, leave a chain of events", %{key: key} do
      answers =
        race(for n <- 1..20, do: fn -> ApiKeys.update(@actor, key.id, "name #{n}", "") end)

      assert length(answers) == 20

      for answer <- answers do
        assert {:ok, %Key{}} = answer
      end

      # Every rename starts from the name the one before it left. An event whose "from" is
      # not that name was written from a key read before another call changed it.
      events = events_of(key, :updated)
      assert length(events) == 20
      assert stored(key).name == assert_chain(events, "name", "sensor")
    end

    test "updates of one key to the same name write one event", %{key: key} do
      answers = race(List.duplicate(fn -> ApiKeys.update(@actor, key.id, "roof", "") end, 20))

      assert length(answers) == 20

      for answer <- answers do
        assert {:ok, %Key{name: "roof"}} = answer
      end

      # The first makes the change, and the rest find nothing to change.
      assert [event] = events_of(key, :updated)
      assert event.details == %{"name" => %{"from" => "sensor", "to" => "roof"}}
    end

    test "regenerates of one key leave a chain of hints and one secret that verifies", %{
      key: key,
      secret: original
    } do
      answers = race(List.duplicate(fn -> ApiKeys.regenerate(@actor, key.id) end, 20))

      secrets = for {:ok, %Key{}, secret} <- answers, do: secret
      assert length(secrets) == 20
      assert length(Enum.uniq(secrets)) == 20

      events = events_of(key, :regenerated)
      assert length(events) == 20
      row = stored(key)
      assert row.secret_hint == assert_chain(events, "secret_hint", key.secret_hint)

      # Exactly one of the secrets verifies: the one whose hash is stored.
      assert [verified] = Enum.filter(secrets, &match?({:ok, _key}, verify(&1)))
      "ak_" <> random = verified
      assert sha256_hex(random) == row.secret_hash
      assert binary_part(random, 0, 4) == row.secret_hint
      assert verify(original) == {:error, :unknown}
    end

    test "exports of one key answer the same record, write an event each and leave the key", %{
      key: key
    } do
      # An older time, so that an export that set updated_at would show.
      then = clock() - 3_600

      unboxed(fn ->
        {1, _} = Repo.update_all(from(k in Key, where: k.id == ^key.id), set: [updated_at: then])
      end)

      row = stored(key)
      from = clock()

      answers =
        race(List.duplicate(fn -> ApiKeys.export_key(@actor, key.id, "to us-east") end, 20))

      assert length(answers) == 20
      assert [{:ok, record}] = Enum.uniq(answers)
      assert record["source_id"] == key.id
      assert record["secret_hash"] == row.secret_hash
      assert record["export_notes"] == "to us-east"

      events = events_of(key, :exported)
      assert length(events) == 20

      for event <- events do
        assert event.actor == @actor
        assert event.details == %{"export_notes" => "to us-east"}
        assert event.inserted_at in from..clock()
      end

      # Twenty exports, and the key is as it was: updated_at included.
      assert stored(key) == row
      assert row.updated_at == then
    end

    test "renames and a retire: nothing is renamed after the retire", %{key: key} do
      renames =
        for n <- 1..19, do: fn -> {:update, ApiKeys.update(@actor, key.id, "name #{n}", "")} end

      retire = fn -> {:retire, ApiKeys.retire(@actor, key.id, "contract ended")} end

      answers = race(Enum.shuffle([retire | renames]))

      assert [{:ok, %Key{state: :retired}}] = for({:retire, answer} <- answers, do: answer)
      updates = for {:update, answer} <- answers, do: answer
      assert length(updates) == 19

      for answer <- updates do
        assert match?({:ok, %Key{}}, answer) or answer == {:error, :retired}
      end

      # No event follows the retired event.
      events = events_of(key)
      retired = List.last(events)
      assert retired.action == :retired
      assert Enum.count(events, &(&1.action == :retired)) == 1

      # Each update that answered a key wrote one event, and they chain from the first name.
      updated = events_of(key, :updated)
      assert length(updated) == Enum.count(updates, &match?({:ok, _key}, &1))

      row = stored(key)
      assert row.name == assert_chain(updated, "name", "sensor")
      assert row.state == :retired
      assert row.updated_at == retired.inserted_at
    end

    test "regenerates and a retire: no secret is issued after the retire", %{
      key: key,
      secret: original
    } do
      regenerates =
        for _n <- 1..19, do: fn -> {:regenerate, ApiKeys.regenerate(@actor, key.id)} end

      retire = fn -> {:retire, ApiKeys.retire(@actor, key.id, "contract ended")} end

      answers = race(Enum.shuffle([retire | regenerates]))

      assert [{:ok, %Key{state: :retired}}] = for({:retire, answer} <- answers, do: answer)
      regenerated = for {:regenerate, answer} <- answers, do: answer
      assert length(regenerated) == 19

      for answer <- regenerated do
        assert match?({:ok, %Key{}, _secret}, answer) or answer == {:error, :retired}
      end

      # No event follows the retired event.
      events = events_of(key)
      retired = List.last(events)
      assert retired.action == :retired
      assert Enum.count(events, &(&1.action == :retired)) == 1

      # Each regenerate that answered a secret wrote one event, and their hints chain from
      # the key's first hint.
      secrets = for {:ok, %Key{}, secret} <- regenerated, do: secret
      regenerations = events_of(key, :regenerated)
      assert length(regenerations) == length(secrets)

      row = stored(key)
      assert row.secret_hint == assert_chain(regenerations, "secret_hint", key.secret_hint)
      assert row.state == :retired
      assert row.updated_at == retired.inserted_at

      # One secret belongs to the retired key: the last one issued, or the key's first secret
      # if no regenerate got in before the retire. Every other secret is unknown.
      all = [original | secrets]
      assert [last] = Enum.filter(all, &match?({:error, {:retired, _key}}, verify(&1)))
      "ak_" <> random = last
      assert sha256_hex(random) == row.secret_hash
      assert binary_part(random, 0, 4) == row.secret_hint
      if secrets == [], do: assert(last == original)

      for secret <- all, secret != last do
        assert verify(secret) == {:error, :unknown}
      end
    end

    test "renames, suspends and unsuspends: the names chain and the states alternate", %{
      key: key
    } do
      renames = for n <- 1..10, do: fn -> ApiKeys.update(@actor, key.id, "name #{n}", "") end
      suspends = List.duplicate(fn -> ApiKeys.suspend(@actor, key.id) end, 5)
      unsuspends = List.duplicate(fn -> ApiKeys.unsuspend(@actor, key.id) end, 5)

      # Nothing raises: a call that raised would end its task, and the test with it.
      answers = race(Enum.shuffle(renames ++ suspends ++ unsuspends))

      assert length(answers) == 20

      for answer <- answers do
        assert {:ok, %Key{}} = answer
      end

      # A suspended key can be renamed, so all ten renames are made, each from the name the
      # one before it left.
      updated = events_of(key, :updated)
      assert length(updated) == 10
      row = stored(key)
      assert row.name == assert_chain(updated, "name", "sensor")

      # The state changes alternate among themselves, as they do without the renames.
      changes =
        for %{action: action} <- events_of(key), action in [:suspended, :unsuspended], do: action

      assert changes == [:suspended, :unsuspended] |> Stream.cycle() |> Enum.take(length(changes))

      last_state = if List.last(changes) == :suspended, do: :suspended, else: :active
      assert row.state == last_state
    end

    test "verifies of one key all answer it, and its use is recorded once", %{
      key: key,
      secret: secret
    } do
      from = clock()

      {answers, log} =
        with_log(fn -> race(List.duplicate(fn -> ApiKeys.verify(secret) end, 20)) end)

      times = from..clock()
      assert length(answers) == 20

      # Each call answers the key as it read it: with no last use, or with the one another
      # call had just recorded.
      for answer <- answers do
        assert {:ok, %Key{} = verified} = answer
        assert verified.last_used_at == nil or verified.last_used_at in times
        assert %{verified | last_used_at: nil} == key
      end

      # Only last_used_at changed, and no event was written. How many of the twenty wrote
      # cannot be seen from here. That one update changes the row and the next does not is
      # shown in schema_test.exs.
      row = stored(key)
      assert row.last_used_at in times
      assert %{row | last_used_at: nil, secret_hash: nil} == key
      assert Enum.map(events_of(key), & &1.action) == [:created]

      # No write failed. A failed write is logged, and nothing else here logs.
      assert log == ""
    end
  end

  # verify/1 reads a key and then records its use, and takes no lock in between. A change to
  # the key can therefore land between the two. The first call is the change, held open
  # before it commits, and the second is a verify of the key's secret.
  #
  # On PostgreSQL the verify reads the key as it was before the change, answers from that,
  # and its update then waits for the change's row lock. held/2 lets the change commit only
  # once that wait has been seen, so the two overlap on every run, and the update goes on
  # against the row the change left.
  #
  # On SQLite held/2 shows no overlap, and the verify may as well run after the change has
  # committed. Each test says what holds in either order.
  describe "a change held open, and a verify behind it:" do
    # The update matches on the secret's hash, the one verify/1 found the key by. Without
    # that condition the late use of the old secret would set the time the regenerate had
    # just cleared, and the new secret would look as if a sender had picked it up.
    test "a use of the old secret behind a regenerate is not recorded on the new one", %{
      key: key,
      secret: old
    } do
      {first, second} =
        held(
          fn -> ApiKeys.regenerate(@actor, key.id) end,
          fn -> ApiKeys.verify(old) end
        )

      assert {:ok, regenerated, new} = first

      # The sender of the old secret was let in, if the verify read the key before the
      # regenerate committed. On PostgreSQL it always did.
      if postgres?() do
        assert second == {:ok, key}
      else
        assert second in [{:ok, key}, {:error, :unknown}]
      end

      # Either way no use is recorded: the key is as the regenerate left it.
      row = stored(key)
      assert row.last_used_at == nil
      assert %{row | secret_hash: nil} == regenerated

      # A use of the new secret is.
      assert {:ok, %Key{}} = verify(new)
      assert is_integer(stored(key).last_used_at)
    end

    # The update has no condition on the state, on purpose. The verify answered {:ok, key}
    # and the sender was let in, so the use happened, and is recorded though the key has
    # been retired meanwhile. It is the one write that lands on a retired key. It leaves
    # updated_at alone, which stays the time the key was retired.
    test "a use behind a retire is recorded on the retired key", %{key: key, secret: secret} do
      from = clock()

      {first, second} =
        held(
          fn -> ApiKeys.retire(@actor, key.id, "contract ended") end,
          fn -> ApiKeys.verify(secret) end
        )

      times = from..clock()
      assert {:ok, %Key{state: :retired} = retired} = first
      row = stored(key)

      if postgres?(), do: assert({:ok, _key} = second)

      case second do
        # The verify read the key before the retire committed.
        {:ok, verified} ->
          assert verified == key
          assert row.last_used_at in times

        # It read the key afterwards, and a refused key's use is not recorded.
        {:error, {:retired, refused}} ->
          assert refused == retired
          assert row.last_used_at == nil
      end

      # In either order the retirement is as retire/3 left it.
      assert %{row | last_used_at: nil, secret_hash: nil} == retired
      assert Enum.map(events_of(key), & &1.action) == [:created, :retired]
    end
  end
end
