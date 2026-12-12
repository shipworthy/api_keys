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
  """

  alias ApiKeys.Prefix
  alias ApiKeys.Repo
  alias ApiKeys.Schema.Event
  alias ApiKeys.Schema.Key

  # The largest value the 64-bit time columns hold.
  @max_time 9_223_372_036_854_775_807

  @doc """
  Creates a key and returns it with its secret.

  The secret is returned here and nowhere else. `actor` is an opaque string naming who is
  making the change, such as an admin's login email, and is recorded in the key's `created`
  event.

  `name` is a label of at most 50 characters, counted in Unicode code points, and need not be
  unique. Leading and trailing whitespace is removed before it is checked and stored.
  `description` is stored as given. `expires_after_seconds` is the key's lifetime, or `nil`
  for a key that never expires.

  Answers `{:error, :invalid_name}` for a name that is not a string of valid UTF-8, or that,
  once trimmed, is empty, is longer than 50 characters or contains a control character, such
  as a newline. Answers `{:error, :invalid_expiry}` for a lifetime that is neither `nil` nor
  a positive integer, or that is too long for the end time to be stored. The name is checked
  first. Nothing is written on either error.

  Raises an `ArgumentError` for an actor or description that is not a string of valid UTF-8
  or that contains a NUL byte, and for an actor that is empty or only whitespace. These are
  mistakes in the calling code, and nothing is written.

  ## Examples

      {:ok, key, secret} = ApiKeys.create("admin@example.com", "sensor")

      {:ok, key, secret} =
        ApiKeys.create("admin@example.com", "trial", "30-day trial", 30 * 24 * 60 * 60)
  """
  @spec create(String.t(), String.t(), String.t(), pos_integer() | nil) ::
          {:ok, Key.t(), String.t()} | {:error, :invalid_name | :invalid_expiry}
  def create(actor, name, description \\ "", expires_after_seconds \\ nil) do
    prefix = Prefix.fetch!()
    check_actor!(actor)
    check_text!(description, "description")
    now = now()
    changeset = Key.changeset(%Key{}, name, description)

    with :ok <- check_name(changeset),
         {:ok, expires_at} <- expires_at(expires_after_seconds, now) do
      random = random_part()

      changeset =
        Ecto.Changeset.change(changeset,
          secret_hint: binary_part(random, 0, 4),
          secret_hash: hash(random),
          expires_at: expires_at
        )

      {:ok, key} =
        Repo.transaction(fn ->
          key = Repo.insert!(changeset)
          insert_event!(key, :created, actor, created_details(key))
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

  # An actor names who made a change, so an empty one defeats the audit trail. It is stored
  # as given, not trimmed.
  defp check_actor!(actor) do
    check_text!(actor, "actor")

    if String.trim(actor) == "" do
      raise ArgumentError, "the actor must not be empty or only whitespace"
    end

    :ok
  end

  # Free text the host supplies. Left to the databases, PostgreSQL raised on invalid UTF-8
  # or a NUL byte and SQLite stored most of them, so the check is made here, for both. The
  # value is kept out of the message: it may be long, or not printable.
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

  # The changeset validates the name only, so any error in it is a name error.
  defp check_name(%Ecto.Changeset{valid?: true}), do: :ok
  defp check_name(%Ecto.Changeset{}), do: {:error, :invalid_name}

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

  defp insert_event!(key, action, actor, details) do
    Repo.insert!(%Event{key_id: key.id, action: action, actor: actor, details: details})
  end

  # Prepares a key for return: it carries the state that applies, which may be :expired, and
  # no hash. The struct is for reading. It never goes back into a changeset, where :expired
  # would fail the enum.
  defp returned(key, now) do
    %{key | state: Key.applied_state(key, now), secret_hash: nil}
  end

  defp now, do: System.os_time(:second)
end
