defmodule ApiKeys do
  @moduledoc """
  Manages API keys for machine senders: key generation, hashing, state transitions and the
  audit trail.

  The package keeps its keys in its own database, in the tables `api_keys` and
  `api_key_events`, and migrates that database when it starts.

  ## Secrets

  A secret is what a sender presents: a prefix followed by 64 lower-case hex characters, such
  as `ak_3f9a…`. It is returned once, by `create/4`, and is not kept. The package stores a
  SHA-256 hash of the part after the prefix, and that part's first 4 characters as a hint.

  ## The prefix

  The prefix is one setting for the whole deployment, `"ak_"` unless configured:

      config :api_keys, prefix: "ak_"

  It is read on every call. A prefix that is empty or not a string raises an `ArgumentError`,
  when the application starts and from `create/4` and `verify/1`. Changing the prefix after
  keys have been issued stops them verifying, because senders still hold the old strings.

  ## Keys

  Functions return keys as `ApiKeys.Schema.Key` structs, with two differences from the stored
  row. `state` is the state that applies, so it is `:expired` once the key's `expires_at` has
  passed, and `secret_hash` is `nil`.

  Every time is an integer count of Unix epoch seconds.

  ## State changes

  A key is `:active` when it is created. `suspend/2` stops it working and `unsuspend/2` makes
  it work again. `retire/3` ends it for good: nothing changes a retired key. A key whose
  `expires_at` has passed is `:expired`, and can only be retired.

  Each change writes an event in the same transaction as the change, and the key's
  `updated_at` and the event carry the same time. Suspending a suspended key, or
  unsuspending an active one, succeeds and writes nothing.
  """

  import Ecto.Query, only: [from: 2, where: 3]

  alias ApiKeys.Prefix
  alias ApiKeys.Repo
  alias ApiKeys.Schema.Event
  alias ApiKeys.Schema.Key
  alias ApiKeys.Text

  # The largest value the 64-bit time columns hold.
  @max_time 9_223_372_036_854_775_807

  # The most code points a reason given to retire/3 may have. It is copied into the event,
  # and an event should stay small.
  @reason_max 5_000

  @doc """
  Creates a key and returns it with its secret.

  The secret is returned here and nowhere else. `actor` is an opaque string naming who is
  making the change, such as an admin's login email, and is recorded in the key's `created`
  event.

  `name` is a label of at most 50 characters, counted in Unicode code points, and need not be
  unique. Leading and trailing whitespace is removed before it is checked and stored.
  `description` is free text of at most 10,000 characters, counted in Unicode code points. It
  is stored as given, not trimmed. `expires_after_seconds` is the key's lifetime, or `nil`
  for a key that never expires.

  The name is checked first, then the description, then the expiry. Answers, at the first of
  these that applies:

  - `{:error, :invalid_name}` for a name that is not a string of valid UTF-8, or that, once
    trimmed, is empty, is longer than 50 characters or contains a control character, such as
    a newline
  - `{:error, :invalid_description}` for a description that is longer than 10,000
    characters, is not a string of valid UTF-8, or contains a NUL byte
  - `{:error, :invalid_expiry}` for a lifetime that is neither `nil` nor a positive integer,
    or that is too long for the end time to be stored

  Nothing is written on any error.

  Raises an `ArgumentError` for an actor that is not a string of valid UTF-8, contains a NUL
  byte, or is empty or only whitespace. That is a mistake in the calling code. The actor is
  checked before the name, the description and the expiry, and nothing is written.

  ## Examples

      {:ok, key, secret} = ApiKeys.create("admin@example.com", "sensor")

      {:ok, key, secret} =
        ApiKeys.create("admin@example.com", "trial", "30-day trial", 30 * 24 * 60 * 60)
  """
  @spec create(String.t(), String.t(), String.t(), pos_integer() | nil) ::
          {:ok, Key.t(), String.t()}
          | {:error, :invalid_name | :invalid_description | :invalid_expiry}
  def create(actor, name, description \\ "", expires_after_seconds \\ nil) do
    prefix = Prefix.fetch!()
    check_actor!(actor)
    now = now()
    changeset = Key.changeset(%Key{}, name, description)

    with :ok <- check_fields(changeset),
         {:ok, expires_at} <- expires_at(expires_after_seconds, now) do
      random = random_part()

      # The timestamps are set here, from the same clock read as the expiry and the event.
      # Ecto fills a timestamp only when it has been left empty.
      changeset =
        Ecto.Changeset.change(changeset,
          secret_hint: binary_part(random, 0, 4),
          secret_hash: hash(random),
          expires_at: expires_at,
          inserted_at: now,
          updated_at: now
        )

      {:ok, key} =
        Repo.transaction(fn ->
          key = Repo.insert!(changeset)
          insert_event!(key, :created, actor, created_details(key), now)
          key
        end)

      {:ok, returned(key, now), prefix <> random}
    end
  end

  @doc """
  Checks a secret a sender presented.

  Takes the secret as handed out, prefix included. Answers:

  - `{:ok, key}` for the secret of an active key
  - `{:error, {:suspended, key}}`, `{:error, {:retired, key}}` or `{:error, {:expired, key}}`
    for the secret of a key that may not be used, so the host can log which key was presented
  - `{:error, :unknown}` for anything else: a secret that matches no key, a value without the
    prefix, or a value that is not a string, such as `nil` from a missing header. The last
    two are answered without a database read

  Every error is a two-element tuple, so a host that matches only `{:error, _}` refuses a
  suspended, retired or expired key along with an unknown one. The second element is an atom
  for an unknown secret and a tuple for a refused key.

  ## Examples

      case ApiKeys.verify(secret) do
        {:ok, key} -> {:allow, key}
        {:error, {_reason, key}} -> {:deny, key}
        {:error, :unknown} -> :deny
      end
  """
  @spec verify(term()) ::
          {:ok, Key.t()}
          | {:error, :unknown}
          | {:error, {:suspended | :retired | :expired, Key.t()}}
  def verify(secret) do
    prefix = Prefix.fetch!()

    if is_binary(secret) and String.starts_with?(secret, prefix) do
      prefix_size = byte_size(prefix)
      verify_random(binary_part(secret, prefix_size, byte_size(secret) - prefix_size))
    else
      {:error, :unknown}
    end
  end

  @doc """
  Returns the key with the given id, or `nil`.

  An id that is not a UUID is treated like one that matches no key: the answer is `nil`, and
  nothing is raised.

  ## Examples

      key = ApiKeys.get("0b5d9c5e-5f0b-4d0e-9d57-2f1f0e6f3a11")
      nil = ApiKeys.get("not-a-uuid")
  """
  @spec get(term()) :: Key.t() | nil
  def get(id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Key{} = key <- Repo.get(Key, uuid) do
      returned(key, now())
    else
      _ -> nil
    end
  end

  @doc """
  Suspends an active key, so that its secret stops verifying until the key is unsuspended.

  `actor` names who is making the change, and is recorded in the key's `suspended` event.

  Answers `{:ok, key}` with the key as it now is. A key that is already suspended answers
  `{:ok, key}` too: nothing is written, and its `updated_at` stays as it was.

  Answers `{:error, :not_found}` when no key has that id, which includes an id that is not a
  UUID, `{:error, :retired}` for a retired key and `{:error, :expired}` for an expired one.

  The key returned is the key as this call found it. If another call unsuspends the key in
  the same instant, the answer can be `{:ok, key}` with a key that is `:active`. Read the
  state from the key, not from which function was called.

  Raises an `ArgumentError` for an actor that is not a string of valid UTF-8, contains a NUL
  byte, or is empty or only whitespace. The actor is checked before the id.

  ## Examples

      {:ok, key} = ApiKeys.suspend("admin@example.com", key.id)
      :suspended = key.state
  """
  @spec suspend(String.t(), term()) ::
          {:ok, Key.t()} | {:error, :not_found | :retired | :expired}
  def suspend(actor, id) do
    check_actor!(actor)

    with {:ok, id} <- cast_id(id) do
      change_state(id, actor, :suspended, %{})
    end
  end

  @doc """
  Unsuspends a suspended key, so that its secret verifies again.

  `actor` names who is making the change, and is recorded in the key's `unsuspended` event.

  Answers `{:ok, key}` with the key as it now is. A key that is already active answers
  `{:ok, key}` too: nothing is written, and its `updated_at` stays as it was.

  Answers `{:error, :not_found}` when no key has that id, which includes an id that is not a
  UUID, `{:error, :retired}` for a retired key and `{:error, :expired}` for an expired one. A
  suspended key whose expiry has passed is expired.

  The key returned is the key as this call found it. If another call suspends the key in the
  same instant, the answer can be `{:ok, key}` with a key that is `:suspended`. Read the
  state from the key, not from which function was called.

  Raises an `ArgumentError` for an actor that is not a string of valid UTF-8, contains a NUL
  byte, or is empty or only whitespace. The actor is checked before the id.

  ## Examples

      {:ok, key} = ApiKeys.unsuspend("admin@example.com", key.id)
      :active = key.state
  """
  @spec unsuspend(String.t(), term()) ::
          {:ok, Key.t()} | {:error, :not_found | :retired | :expired}
  def unsuspend(actor, id) do
    check_actor!(actor)

    with {:ok, id} <- cast_id(id) do
      change_state(id, actor, :unsuspended, %{})
    end
  end

  @doc """
  Retires a key for good. Its secret stops verifying, and nothing changes the key afterwards.

  An active, suspended or expired key can be retired. `actor` names who is making the change.
  `reason` is optional free text of at most 5,000 characters, counted in Unicode code points.
  It is stored as given, not trimmed, in the key's `retired` event, and cannot be added
  later.

  Answers `{:ok, key}` with the retired key, whose `updated_at` is the time it was retired.

  Answers, at the first of these that applies:

  - `{:error, :not_found}` when no key has that id, which includes an id that is not a UUID
  - `{:error, :retired}` for a key that is already retired, so a second reason is never
    dropped silently
  - `{:error, :invalid_reason}` for a reason that is longer than 5,000 characters, is not a
    string of valid UTF-8, or contains a NUL byte

  Nothing is written on any error.

  Raises an `ArgumentError` for an actor that is not a string of valid UTF-8, contains a NUL
  byte, or is empty or only whitespace. The actor is checked before the id and the reason.

  ## Examples

      {:ok, key} = ApiKeys.retire("admin@example.com", key.id)

      {:ok, key} = ApiKeys.retire("admin@example.com", key.id, "contract ended")
  """
  @spec retire(String.t(), term(), String.t()) ::
          {:ok, Key.t()} | {:error, :not_found | :retired | :invalid_reason}
  def retire(actor, id, reason \\ "") do
    check_actor!(actor)

    with {:ok, id} <- cast_id(id) do
      # A reason is typed by an admin and has a rule a person can break, the cap, so a bad
      # one is answered and never raised, unlike a bad actor. It is counted as given, not
      # trimmed, and an empty one is fine.
      if Text.valid?(reason, @reason_max) do
        change_state(id, actor, :retired, %{"reason" => reason})
      else
        refuse_reason(id)
      end
    end
  end

  # Ids arrive from URLs, so one that is not a UUID is ordinary input: it is answered like an
  # id that matches no key, and never reaches a query.
  defp cast_id(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :not_found}
    end
  end

  # A state change: a conditional update that names the states the key may start from, and
  # its event, in one transaction. The event is inserted only when the update changed a row,
  # so two simultaneous suspends write one event, not two. The clock is read once, for the
  # expiry condition, the key's updated time and the event's time.
  defp change_state(id, actor, action, details) do
    now = now()
    {starting_states, new_state} = transition(action)
    query = changeable(id, starting_states, action, now)
    # update_all does not touch updated_at by itself, so it is set here.
    changes = [state: new_state, updated_at: now]

    {:ok, answer} =
      Repo.transaction(fn ->
        case Repo.update_all(query, set: changes) do
          {1, [key]} ->
            insert_event!(key, action, actor, details, now)
            {:ok, returned(key, now)}

          {0, []} ->
            unchanged(Repo.get(Key, id), action, now)
        end
      end)

    answer
  end

  # The stored states each change may start from, and the state it sets.
  defp transition(:suspended), do: {[:active], :suspended}
  defp transition(:unsuspended), do: {[:suspended], :active}
  defp transition(:retired), do: {[:active, :suspended], :retired}

  # The key with that id, if it is in one of the states the change may start from. The
  # select makes the update return the row it changed, through RETURNING, on both databases,
  # so the key is not read again after the change.
  defp changeable(id, starting_states, action, now) do
    query = from k in Key, where: k.id == ^id and k.state in ^starting_states, select: k

    # An expired key can still be retired, and nothing else. A key works through its
    # expires_at second, as in Key.applied_state/2.
    if action == :retired do
      query
    else
      where(query, [k], is_nil(k.expires_at) or k.expires_at >= ^now)
    end
  end

  # The answer when the update changed no row, from the key read just afterwards.
  defp unchanged(nil, _action, _now), do: {:error, :not_found}

  defp unchanged(key, action, now) do
    case Key.applied_state(key, now) do
      :retired ->
        {:error, :retired}

      :expired when action != :retired ->
        {:error, :expired}

      # The key is already in the state asked for, and is answered as read. On PostgreSQL
      # another call can change the key between the update and the read, and the returned
      # key then shows that change. The update is not run again.
      _state ->
        {:ok, returned(key, now)}
    end
  end

  # A bad reason changes nothing, and is reported last: a key that does not exist, or is
  # already retired, is answered as such whatever the reason.
  defp refuse_reason(id) do
    case Repo.get(Key, id) do
      nil -> {:error, :not_found}
      %Key{state: :retired} -> {:error, :retired}
      %Key{} -> {:error, :invalid_reason}
    end
  end

  # An actor names who made a change, so an empty one defeats the audit trail. It is stored
  # as given, not trimmed.
  defp check_actor!(actor) do
    check_text!(actor, "actor")

    if String.trim(actor) == "" do
      raise ArgumentError, "the actor must not be empty or only whitespace"
    end

    :ok
  end

  # The actor is the only text whose bad values raise. It comes from the host's code, while
  # the name, the description and the reason are typed by an admin and are answered. Left to
  # the databases, PostgreSQL raised on invalid UTF-8 or a NUL byte and SQLite stored most
  # of them, so the check is made here, for both. The value is kept out of the message: it
  # may be long, or not printable.
  defp check_text!(value, label) do
    cond do
      not is_binary(value) or not String.valid?(value) ->
        raise ArgumentError, "the #{label} must be a string of valid UTF-8"

      String.contains?(value, <<0>>) ->
        raise ArgumentError, "the #{label} must not contain a NUL byte"

      true ->
        :ok
    end
  end

  # The changeset validates the name and the description, and nothing else. The name is
  # answered first when both are bad, as it comes first in the arguments.
  defp check_fields(%Ecto.Changeset{valid?: true}), do: :ok

  defp check_fields(%Ecto.Changeset{errors: errors}) do
    if Keyword.has_key?(errors, :name) do
      {:error, :invalid_name}
    else
      {:error, :invalid_description}
    end
  end

  # The time a key ends: now plus its lifetime. Elixir integers do not overflow, so the sum
  # is compared with the largest value the column holds.
  defp expires_at(nil, _now), do: {:ok, nil}

  defp expires_at(seconds, now)
       when is_integer(seconds) and seconds > 0 and now + seconds <= @max_time,
       do: {:ok, now + seconds}

  defp expires_at(_other, _now), do: {:error, :invalid_expiry}

  # The part of a secret after the prefix: 32 random bytes as 64 lower-case hex characters.
  defp random_part, do: Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

  # The hash is taken over the random part as text, the 64 hex characters the sender holds,
  # not over the 32 bytes they encode, and never over the prefix.
  defp hash(random), do: Base.encode16(:crypto.hash(:sha256, random), case: :lower)

  defp verify_random(random) do
    case Repo.get_by(Key, secret_hash: hash(random)) do
      nil ->
        {:error, :unknown}

      key ->
        case returned(key, now()) do
          %Key{state: :active} = key -> {:ok, key}
          %Key{state: state} = key -> {:error, {state, key}}
        end
    end
  end

  # String keys, so the map reads the same before and after a round trip through the
  # database.
  defp created_details(key) do
    %{
      "name" => key.name,
      "description" => key.description,
      "secret_hint" => key.secret_hint,
      "expires_at" => key.expires_at
    }
  end

  # The event carries the time of the change it records, the same one the key was given, not
  # a clock read of its own.
  defp insert_event!(key, action, actor, details, now) do
    Repo.insert!(%Event{
      key_id: key.id,
      action: action,
      actor: actor,
      details: details,
      inserted_at: now
    })
  end

  # Prepares a key for return: it carries the state that applies, which may be :expired, and
  # no hash. The struct is for reading. It never goes back into a changeset, where :expired
  # would fail the enum.
  defp returned(key, now) do
    %{key | state: Key.applied_state(key, now), secret_hash: nil}
  end

  defp now, do: System.os_time(:second)
end
