defmodule ApiKeys.VerifyTest do
  use ExUnit.Case, async: true

  import Ecto.Query

  alias ApiKeys.Repo
  alias ApiKeys.Schema.Event
  alias ApiKeys.Schema.Key
  alias Ecto.Adapters.SQL.Sandbox

  @actor "admin@example.com"

  # A test tagged :no_database checks out no connection, so any query it makes raises.
  setup tags do
    if tags[:no_database], do: :ok, else: Sandbox.checkout(Repo)
  end

  defp create!(lifetime \\ nil) do
    {:ok, key, secret} = ApiKeys.create(@actor, "sensor", "", lifetime)
    {key, secret}
  end

  # Writes columns of a key directly: suspend and retire do not exist yet, and a key cannot
  # be created already expired.
  defp set!(key, fields) do
    {1, _} = Repo.update_all(from(k in Key, where: k.id == ^key.id), set: fields)
    :ok
  end

  defp clock, do: System.os_time(:second)

  defp an_hour_ago, do: clock() - 3_600

  defp random_part, do: Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

  defp stored(key), do: Repo.get!(Key, key.id)

  defp row_counts, do: {Repo.aggregate(Key, :count), Repo.aggregate(Event, :count)}

  # Verifies the secret, and answers what verify/1 answered with the span of clock readings
  # the call was made in. verify/1 reads the clock itself, so a time it writes cannot be
  # known exactly. It is one of these, however many seconds turned over meanwhile.
  defp verify_timed(secret) do
    from = clock()
    answer = ApiKeys.verify(secret)
    {answer, from..clock()}
  end

  # How many queries the function made. Ecto reports each query in the process that ran it,
  # so the handler passes on only those of this test, and not those of tests running beside
  # it. The handler is a named function: telemetry logs a notice about an anonymous one.
  defp queries(fun) do
    handler = {__MODULE__, make_ref()}
    :ok = :telemetry.attach(handler, [:api_keys, :repo, :query], &__MODULE__.report/4, self())

    try do
      fun.()
    after
      :telemetry.detach(handler)
    end

    reported()
  end

  @doc false
  def report(_event, _measurements, _metadata, test) do
    if self() == test, do: send(test, :query)
  end

  defp reported(count \\ 0) do
    receive do
      :query -> reported(count + 1)
    after
      0 -> count
    end
  end

  describe "a secret that works" do
    test "answers the key it belongs to" do
      {key, secret} = create!()

      assert {:ok, verified} = ApiKeys.verify(secret)
      assert verified == key
    end

    test "answers the right key among several" do
      {_first, _secret} = create!()
      {second, secret} = create!()
      {_third, _secret} = create!()

      assert {:ok, verified} = ApiKeys.verify(secret)
      assert verified.id == second.id
    end

    test "works for a key whose expiry is still ahead" do
      {key, secret} = create!(3_600)

      assert {:ok, verified} = ApiKeys.verify(secret)
      assert verified.id == key.id
      assert verified.state == :active
    end

    test "returns a key without its hash" do
      {_key, secret} = create!()

      assert {:ok, verified} = ApiKeys.verify(secret)
      assert verified.secret_hash == nil
    end
  end

  describe "a secret that matches no key" do
    test "answers :unknown" do
      {_key, _secret} = create!()

      assert ApiKeys.verify("ak_" <> random_part()) == {:error, :unknown}
    end

    test "answers :unknown for a real secret that has been altered" do
      {_key, "ak_" <> random = secret} = create!()

      assert ApiKeys.verify("ak_" <> String.upcase(random)) == {:error, :unknown}
      assert ApiKeys.verify(secret <> "\n") == {:error, :unknown}
      assert ApiKeys.verify(" " <> secret) == {:error, :unknown}
      assert ApiKeys.verify(String.slice(secret, 0..-2//1)) == {:error, :unknown}
      assert ApiKeys.verify("ak_") == {:error, :unknown}
    end

    test "answers :unknown for a value without the prefix" do
      {_key, "ak_" <> random = secret} = create!()

      assert ApiKeys.verify(random) == {:error, :unknown}
      assert ApiKeys.verify("AK_" <> random) == {:error, :unknown}
      assert ApiKeys.verify("Bearer " <> secret) == {:error, :unknown}
      assert ApiKeys.verify("") == {:error, :unknown}
    end

    test "answers :unknown for a value that is not a string" do
      for value <- [nil, 123, :secret, ~c"ak_abc", ["ak_abc"]] do
        assert ApiKeys.verify(value) == {:error, :unknown}
      end
    end

    @tag :no_database
    test "reads nothing from the database for a value without the prefix" do
      # No connection is checked out here, so a query raises. That is what makes the
      # assertions below mean something, and the last one shows a prefixed value does query.
      assert_raise DBConnection.OwnershipError, fn -> Repo.aggregate(Key, :count) end

      for value <- [random_part(), "", "Bearer ak_" <> random_part(), nil, 123] do
        assert ApiKeys.verify(value) == {:error, :unknown}
      end

      assert_raise DBConnection.OwnershipError, fn ->
        ApiKeys.verify("ak_" <> random_part())
      end
    end
  end

  describe "a secret of a key that may not be used" do
    test "answers :suspended with the key" do
      {key, secret} = create!()
      set!(key, state: :suspended)

      assert {:error, {:suspended, refused}} = ApiKeys.verify(secret)
      assert refused.id == key.id
      assert refused.state == :suspended
    end

    test "answers :retired with the key" do
      {key, secret} = create!()
      set!(key, state: :retired)

      assert {:error, {:retired, refused}} = ApiKeys.verify(secret)
      assert refused.id == key.id
      assert refused.state == :retired
    end

    test "answers :expired with the key, though the stored state is active" do
      {key, secret} = create!(60)
      set!(key, expires_at: an_hour_ago())

      assert {:error, {:expired, refused}} = ApiKeys.verify(secret)
      assert refused.id == key.id
      assert refused.state == :expired
      assert Repo.get!(Key, key.id).state == :active
    end

    test "answers :expired one second after the expiry" do
      # The other half of the boundary, a key that still works in its expiry second, is
      # tested through Key.applied_state/2: against the real clock it would depend on the
      # second not turning over between the write and the read.
      {key, secret} = create!(60)
      set!(key, expires_at: System.os_time(:second) - 1)

      assert {:error, {:expired, refused}} = ApiKeys.verify(secret)
      assert refused.id == key.id
    end

    test "is a two-element error, so a host matching only {:error, _} refuses the key" do
      {suspended, suspended_secret} = create!()
      {retired, retired_secret} = create!()
      {expired, expired_secret} = create!(60)
      set!(suspended, state: :suspended)
      set!(retired, state: :retired)
      set!(expired, expires_at: an_hour_ago())

      for secret <- [suspended_secret, retired_secret, expired_secret, "ak_" <> random_part()] do
        answer =
          case ApiKeys.verify(secret) do
            {:ok, _key} -> :allow
            {:error, _} -> :deny
          end

        assert answer == :deny
      end
    end

    test "retired wins over expired" do
      {key, secret} = create!(60)
      set!(key, state: :retired, expires_at: an_hour_ago())

      assert {:error, {:retired, refused}} = ApiKeys.verify(secret)
      assert refused.state == :retired
    end

    test "expired wins over suspended" do
      {key, secret} = create!(60)
      set!(key, state: :suspended, expires_at: an_hour_ago())

      assert {:error, {:expired, refused}} = ApiKeys.verify(secret)
      assert refused.state == :expired
    end

    test "returns the key without its hash" do
      {key, secret} = create!()
      set!(key, state: :suspended)

      assert {:error, {:suspended, refused}} = ApiKeys.verify(secret)
      assert refused.secret_hash == nil
    end
  end

  # A successful verify records when the key was used, at most once a minute. The minute
  # itself, to the second, is tested in schema_test.exs with the time as an argument: here
  # the stored times are an hour or half a minute old, far from the boundary, so no test
  # depends on a second turning over.
  describe "recording the last use" do
    test "a first use is stored, and the key is returned as it was read" do
      {key, secret} = create!()

      {answer, times} = verify_timed(secret)

      assert answer == {:ok, key}
      assert key.last_used_at == nil
      assert stored(key).last_used_at in times
    end

    test "a second use straight after returns the time the first stored, and stores nothing" do
      {key, secret} = create!()
      {:ok, _first} = ApiKeys.verify(secret)
      row = stored(key)

      assert {:ok, second} = ApiKeys.verify(secret)
      assert is_integer(row.last_used_at)
      assert second.last_used_at == row.last_used_at
      assert stored(key) == row
    end

    test "a use an hour old is replaced, and the key returned carries the old time" do
      {key, secret} = create!()
      then = an_hour_ago()
      set!(key, last_used_at: then)

      {answer, times} = verify_timed(secret)

      assert {:ok, verified} = answer
      assert verified.last_used_at == then
      assert stored(key).last_used_at in times
    end

    test "a use half a minute old is left alone" do
      {key, secret} = create!()
      set!(key, last_used_at: clock() - 30)
      row = stored(key)

      assert {:ok, verified} = ApiKeys.verify(secret)
      assert verified.last_used_at == row.last_used_at
      assert stored(key) == row
    end

    test "changes nothing else on the key, and writes no event" do
      {key, secret} = create!(3_600)
      # Older times, so that an updated_at moved to now would show.
      set!(key, inserted_at: an_hour_ago(), updated_at: an_hour_ago())
      row = stored(key)
      before = row_counts()

      {answer, times} = verify_timed(secret)

      assert {:ok, _key} = answer
      used = stored(key)
      assert used.last_used_at in times
      assert used == %{row | last_used_at: used.last_used_at}
      assert row_counts() == before
    end

    test "a refused key's use is not recorded" do
      for last_used_at <- [nil, an_hour_ago()],
          {reason, fields} <- [
            suspended: [state: :suspended],
            retired: [state: :retired],
            expired: [expires_at: an_hour_ago()]
          ] do
        {key, secret} = create!()
        set!(key, [last_used_at: last_used_at] ++ fields)
        row = stored(key)

        assert {:error, {^reason, _key}} = ApiKeys.verify(secret)
        assert stored(key) == row
      end
    end

    test "an unknown secret records nothing" do
      {key, _secret} = create!()
      row = stored(key)
      before = row_counts()

      assert ApiKeys.verify("ak_" <> random_part()) == {:error, :unknown}
      assert stored(key) == row
      assert row_counts() == before
    end

    test "only the key that was used is touched" do
      {used, secret} = create!()
      {other, _secret} = create!()
      row = stored(other)

      assert {:ok, _key} = ApiKeys.verify(secret)
      assert is_integer(stored(used).last_used_at)
      assert stored(other) == row
    end

    test "after a regenerate the old secret records nothing, and the new one's first use shows" do
      {key, old} = create!()
      {:ok, _key} = ApiKeys.verify(old)
      {:ok, regenerated, new} = ApiKeys.regenerate(@actor, key.id)
      assert stored(key).last_used_at == nil

      assert ApiKeys.verify(old) == {:error, :unknown}
      assert stored(key).last_used_at == nil

      {answer, times} = verify_timed(new)

      assert answer == {:ok, regenerated}
      assert stored(key).last_used_at in times
    end

    # The update carries the once-a-minute rule itself, so the rows come out the same
    # whether or not verify/1 asks first. What asking first saves is the query, and only a
    # count of queries shows it.
    test "a use that is not due costs the read and no second query" do
      {key, secret} = create!()

      assert queries(fn -> ApiKeys.verify(secret) end) == 2
      assert queries(fn -> ApiKeys.verify(secret) end) == 1

      set!(key, last_used_at: an_hour_ago())
      assert queries(fn -> ApiKeys.verify(secret) end) == 2
    end

    test "a refused key and an unknown secret cost the read and no second query" do
      {key, secret} = create!()
      set!(key, state: :suspended)

      assert queries(fn -> ApiKeys.verify(secret) end) == 1
      assert queries(fn -> ApiKeys.verify("ak_" <> random_part()) end) == 1
    end
  end
end
