defmodule ApiKeys.TransactionTest do
  # Shows that a change and its event are one transaction: with the events table gone, the
  # event cannot be written, and the change to the key must be undone with it.
  #
  # Not async: on PostgreSQL the DROP TABLE locks the events table until the test's
  # transaction is rolled back, and tests running at the same time would queue behind it.
  use ExUnit.Case, async: false

  import Ecto.Query

  alias ApiKeys.Repo
  alias ApiKeys.Schema.Key

  @actor "admin@example.com"

  setup do
    :ok = ApiKeys.TestSandbox.checkout()
  end

  defp create! do
    {:ok, key, _secret} = ApiKeys.create(@actor, "sensor")
    key
  end

  defp set!(key, fields) do
    {1, _} = Repo.update_all(from(k in Key, where: k.id == ^key.id), set: fields)
    :ok
  end

  defp stored(key), do: Repo.get!(Key, key.id)

  # An older time, so a change made in the same second as the key was created would show.
  defp an_hour_ago, do: System.os_time(:second) - 3_600

  # Makes every event insert fail for the rest of the test. DDL is transactional on both
  # databases, so the table is back when the sandbox rolls the test's transaction back.
  defp drop_events_table!, do: Repo.query!("DROP TABLE api_key_events")

  # The two databases raise their own error for a missing table. Read from configuration,
  # not from ApiKeys.Repo.__adapter__/0, which the compiler knows the one answer of.
  defp missing_table_error do
    if Application.get_env(:api_keys, :adapter) == Ecto.Adapters.SQLite3,
      do: Exqlite.Error,
      else: Postgrex.Error
  end

  # The call raises because its event has nowhere to go, and the key is left as it was.
  defp assert_undone(key, change) do
    set!(key, updated_at: an_hour_ago())
    row = stored(key)
    drop_events_table!()

    assert_raise missing_table_error(), ~r/api_key_events/, change

    assert stored(key) == row
  end

  test "a suspend whose event cannot be written leaves the key as it was" do
    key = create!()

    assert_undone(key, fn -> ApiKeys.suspend(@actor, key.id) end)
    assert stored(key).state == :active
  end

  test "an unsuspend whose event cannot be written leaves the key as it was" do
    key = create!()
    set!(key, state: :suspended)

    assert_undone(key, fn -> ApiKeys.unsuspend(@actor, key.id) end)
    assert stored(key).state == :suspended
  end

  test "a retire whose event cannot be written leaves the key as it was" do
    key = create!()

    assert_undone(key, fn -> ApiKeys.retire(@actor, key.id, "contract ended") end)
    assert stored(key).state == :active
  end

  test "a regenerate whose event cannot be written leaves the key and its secret as they were" do
    {:ok, key, secret} = ApiKeys.create(@actor, "sensor")
    # A last use, so that clearing it would show.
    set!(key, last_used_at: an_hour_ago())
    was = stored(key)

    # assert_undone compares the whole row: the hash, the hint and the last use included.
    assert_undone(key, fn -> ApiKeys.regenerate(@actor, key.id) end)
    assert stored(key).secret_hash == was.secret_hash
    assert stored(key).last_used_at == was.last_used_at
    assert {:ok, _key} = ApiKeys.verify(secret)
  end

  test "an update whose event cannot be written leaves the key as it was" do
    key = create!()

    assert_undone(key, fn -> ApiKeys.update(@actor, key.id, "roof sensor", "on the roof") end)
    assert stored(key).name == "sensor"
  end

  test "an export whose event cannot be written raises, and leaves the key as it was" do
    # An export writes no row of api_keys, so there is no change to undo. What this shows is
    # that the event is not optional: with nowhere to write it, no record is answered.
    key = create!()

    assert_undone(key, fn -> ApiKeys.export_key(@actor, key.id, "eu-west to us-east") end)
    assert stored(key).state == :active
  end

  test "an export that is refused does not need the events table" do
    # The other side of the test above: it fails at the event insert, not earlier. A
    # suspended key is refused before any event is written, so it is still answered.
    key = create!()
    set!(key, state: :suspended)
    drop_events_table!()

    assert ApiKeys.export_key(@actor, key.id) == {:error, :suspended}
  end

  test "an update with nothing to change does not need the events table" do
    # The other side of the test above: it fails at the event insert, not earlier. An update
    # that finds nothing to change inserts no event, so it still answers.
    key = create!()
    {:ok, updated} = ApiKeys.update(@actor, key.id, "roof sensor", "on the roof")
    drop_events_table!()

    assert ApiKeys.update(@actor, key.id, "roof sensor", "on the roof") == {:ok, updated}
  end

  test "a create whose event cannot be written leaves no key" do
    create!()
    keys = Repo.aggregate(Key, :count)
    drop_events_table!()

    assert_raise missing_table_error(), ~r/api_key_events/, fn ->
      ApiKeys.create(@actor, "sensor")
    end

    assert Repo.aggregate(Key, :count) == keys
  end

  test "an import whose event cannot be written leaves no key" do
    # The record's hash has to be free here. While the key it was exported from still has
    # it, the import is refused at the key insert and never reaches the event, so nothing
    # would raise. The key is therefore regenerated, which gives it another hash. The
    # export and the regenerate write events of their own, so they come before the table
    # goes.
    key = create!()
    {:ok, record} = ApiKeys.export_key(@actor, key.id)
    {:ok, _key, _secret} = ApiKeys.regenerate(@actor, key.id)
    keys = Repo.aggregate(Key, :count)
    drop_events_table!()

    assert_raise missing_table_error(), ~r/api_key_events/, fn ->
      ApiKeys.import_key(@actor, record)
    end

    # The copy was inserted before its event failed, and went with it.
    assert Repo.aggregate(Key, :count) == keys
    assert Repo.get_by(Key, secret_hash: record["secret_hash"]) == nil
  end

  test "an import that is refused does not need the events table" do
    # The other side of the test above: it fails at the event insert, not earlier. A record
    # whose hash a key still has is refused at the key insert, so it is still answered.
    key = create!()
    {:ok, record} = ApiKeys.export_key(@actor, key.id)
    keys = Repo.aggregate(Key, :count)
    drop_events_table!()

    assert ApiKeys.import_key(@actor, record) == {:error, :already_exists}
    assert Repo.aggregate(Key, :count) == keys
  end

  test "a change that writes no event does not need the events table" do
    # The other side of the tests above: they fail at the event insert, not earlier. A
    # suspend of a suspended key inserts no event, so it still answers.
    key = create!()
    {:ok, suspended} = ApiKeys.suspend(@actor, key.id)
    drop_events_table!()

    assert ApiKeys.suspend(@actor, key.id) == {:ok, suspended}
  end
end
