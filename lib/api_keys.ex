defmodule ApiKeys do
  @moduledoc """
  Manages API keys for machine senders: key generation, hashing, state transitions and the
  audit trail.

  The package keeps its keys in its own database, in the tables `api_keys` and
  `api_key_events`, and migrates that database when it starts.

  ## Secrets

  A secret is what a sender presents: a prefix followed by 64 lower-case hex characters, such
  as `ak_3f9a…`. It is returned once, by `create/4` or `regenerate/2`, whichever made it, and
  is not kept. The package stores a SHA-256 hash of the part after the prefix, and that
  part's first 4 characters as a hint.

  ## The prefix

  The prefix is one setting for the whole deployment, `"ak_"` unless configured:

      config :api_keys, prefix: "ak_"

  It is read on every call. A prefix that is empty or not a string raises an `ArgumentError`,
  when the application starts and from `create/4`, `regenerate/2`, `verify/1`, `export_key/3`
  and `import_key/2`. Changing the prefix after keys have been issued stops them verifying,
  because senders still hold the old strings.

  ## Keys

  Functions return keys as `ApiKeys.Schema.Key` structs, with two differences from the stored
  row. `state` is the state that applies, so it is `:expired` once the key's `expires_at` has
  passed, and `secret_hash` is `nil`.

  Every time is an integer count of Unix epoch seconds.

  ## State changes

  A key is `:active` when it is created or imported. `suspend/2` stops it working and
  `unsuspend/2` makes it work again. `retire/3` ends it for good: no change can be made to a retired key. A key
  whose `expires_at` has passed is `:expired`, and can only be retired.

  Each change writes an event in the same transaction as the change, and the key's
  `updated_at` and the event carry the same time. Suspending a suspended key, or
  unsuspending an active one, succeeds and writes nothing.

  ## A new secret, name or description

  `regenerate/2` replaces a key's secret in place: the key keeps its id, and the old secret
  stops verifying at once. `update/4` changes the name and the description. Both work on an
  active or a suspended key, and neither on a retired or an expired one. Each writes an
  event with the old and the new value, in the same transaction as the change.

  Changes to one key are made one after another. A second call for the same key waits for
  the first, then sees what it left, so an event's old value is the value that was replaced.
  Two updates at the same moment are not merged: the later one wins. An update that changes
  nothing succeeds and writes nothing.

  ## Last use

  `verify/1` records when a key was last used, in its `last_used_at`, at most once a minute
  for a key. An admin reads it to tell whether a key is still in use, and so whether it is
  safe to retire. `regenerate/2` clears it, which shows whether the new secret has been
  picked up.

  Recording a use is not a change to the key: it writes no event and does not move
  `updated_at`. It is best effort. A use that cannot be recorded is logged as a warning, and
  the secret is verified all the same.

  A use is recorded for a key that worked when its secret was checked. If the key is
  suspended or retired in the moment between the check and the write, the use is still
  recorded, because the sender was let in. That is the one thing that can be written to a
  retired key.

  ## Copying a key

  Instances that do not share a database each hold their own keys, and nothing synchronises
  them. `export_key/3` answers an export record for an active key: a plain map that describes
  the key, with the hash of its secret and without the secret. `import_key/2` on another
  instance makes a copy of the key from it, so that one sender can use one secret with
  both. The copy is made by hand, once: the package on one instance never contacts another.

  Exporting is not a change to the key: it writes an `exported` event, and the key's
  `updated_at` stays where it was.

  The copy is a key of its own, with a new id and a history that begins with an `imported`
  event. Nothing follows it. Suspending, retiring, renaming or regenerating one of the two
  does nothing to the other: a key retired on one instance still verifies on the other. A
  key's events show that it was exported or imported, and warning an admin who is about to
  change such a key is left to the host.

  Both instances must be configured with the same prefix, and how a record is carried from
  one to the other is the host's business. A record is not signed, so whoever carries it
  can change it. Nor does it go out of date when its key changes: a record exported before
  a `regenerate/2` can be imported after it. The import makes a new key, and that key
  accepts the secret that was replaced.

  ## Listing

  `list/1` returns keys, most recently updated first, and can be narrowed to some states and
  to keys updated since a time. `list_events/2` returns the events of one key, newest first:
  its audit trail, with the old and the new value of whatever each change replaced.

  Neither paginates. Each returns at most `limit` rows, 100 unless another limit is passed,
  and gives no sign that rows were left out. A caller that needs to know asks for one more
  row than it will show: if the extra row comes back, there are more.

  An option that either function does not know, or a bad value for one, raises an
  `ArgumentError`.
  """

  import Ecto.Query, only: [from: 2, where: 2, where: 3]

  alias ApiKeys.ExportRecord
  alias ApiKeys.Prefix
  alias ApiKeys.Repo
  alias ApiKeys.Schema.Event
  alias ApiKeys.Schema.Key
  alias ApiKeys.Text

  require Logger

  # The smallest and the largest value a signed 64-bit integer holds. The time columns are
  # that wide, and so is a number the databases take as a parameter.
  @min_int64 -9_223_372_036_854_775_808
  @max_int64 9_223_372_036_854_775_807

  # The most code points a reason given to retire/3 may have. It is copied into the event,
  # and an event should stay small.
  @reason_max 5_000

  # Passed to every query that has a secret's hash among its parameters. Ecto logs a query
  # with its parameters at the debug level, and a hash does not belong in a log.
  @unlogged [log: false]

  # The options list/1 and list_events/2 take, each with the value used when it is left out.
  # For states and updated_since that is nil, which means no filter. nil is not a value a
  # caller may pass for either.
  @list_options [states: nil, updated_since: nil, limit: 100]
  @list_events_options [limit: 100]

  @typedoc "An option of `list/1`."
  @type list_option ::
          {:states, [Key.state()]} | {:updated_since, integer()} | {:limit, pos_integer()}

  @typedoc """
  An export record: what `export_key/3` answers for a key, and what `import_key/2` makes a copy
  from.

  A plain map with string keys, whose values are strings, integers and `nil`, so it comes
  through JSON unchanged. How it is serialised and carried to another instance is the
  host's business. Its fields:

  - `"format_version"` - `1`. The version of the record's format: which fields a record has
    and what they mean. It is not the version of the key or of the package
  - `"prefix"` - the prefix configured on the instance that exported the key
  - `"source_id"` - the id of the exported key
  - `"name"` and `"description"` - as on the key
  - `"secret_hint"` - as on the key: 4 characters, without the prefix
  - `"secret_hash"` - the SHA-256 hash of the secret's random part, as 64 lower-case hex
    characters
  - `"expires_at"` - when the key ends, in epoch seconds, or `nil` for a key that never
    expires. It is the end time and not a lifetime, so a copy ends when the key does
  - `"export_notes"` - the notes given to `export_key/3`, or `""`

  A record holds the hash and never the secret. The hash cannot be presented as a secret,
  and the secret cannot be worked back from it. The record is a plain map all the same,
  with nothing hidden from `inspect/1`: a host that logs a record logs the hash.
  """
  @type export_record :: %{String.t() => String.t() | integer() | nil}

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
          key = Repo.insert!(changeset, @unlogged)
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

  ## Last use

  An answer of `{:ok, key}` also records that the key was used, in its `last_used_at`. It
  does so at most once a minute for a key, so the stored time can be up to 60 seconds behind
  the key's true last use. A key that is refused is not recorded as used.

  The key returned is the key as it was read, before this use was recorded: its
  `last_used_at` is the time stored by an earlier call, or `nil` on a first use.

  Recording a use is not a change to the key. It writes no event and leaves `updated_at` as
  it was.

  It is also best effort. If the write fails, the answer is still `{:ok, key}`: a database
  that cannot be written to does not turn a valid key away. A warning is logged that names
  the key by its id, as in
  `ApiKeys.verify/1: the last use of key <id> was not recorded (<error>)`, nothing is
  retried, and the next call for the key tries again. The call can wait for the write
  before it answers, for as long as the database makes it wait.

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
  Retires a key for good. Its secret stops verifying, and no change can be made to the key
  afterwards.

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

  @doc """
  Gives a key a new secret, and returns the key with it.

  The secret is returned here and nowhere else. The old secret stops verifying when this
  returns: there is no time in which both work. The key keeps its id, name, description,
  state and expiry. A suspended key stays suspended, so its new secret does not verify until
  the key is unsuspended. The key's `last_used_at` is cleared, which shows whether the new
  secret has been picked up.

  The old secret stops verifying on this instance, and nowhere else. A copy of the key on
  another instance still accepts it. So does a key made later from an export record that
  `export_key/3` answered before this call: `import_key/2` takes such a record, here or on
  another instance. After a secret has leaked, destroy the records exported from the key
  as well, and see to the copies made from them.

  `actor` names who is making the change, and is recorded in the key's `regenerated` event
  with the old and the new secret hint.

  Answers `{:error, :not_found}` when no key has that id, which includes an id that is not a
  UUID, `{:error, :retired}` for a retired key and `{:error, :expired}` for an expired one.
  Nothing is written on any error, and the old secret keeps its answer.

  Two calls for one key at the same moment are made one after the other. Both answer
  `{:ok, key, secret}`, and only the later secret verifies.

  Raises an `ArgumentError` for an actor that is not a string of valid UTF-8, contains a NUL
  byte, or is empty or only whitespace. The actor is checked before the id.

  ## Examples

      {:ok, key, secret} = ApiKeys.regenerate("admin@example.com", key.id)
  """
  @spec regenerate(String.t(), term()) ::
          {:ok, Key.t(), String.t()} | {:error, :not_found | :retired | :expired}
  def regenerate(actor, id) do
    prefix = Prefix.fetch!()
    check_actor!(actor)

    # Made before the transaction, so the key is held only for the two writes.
    random = random_part()
    hint = binary_part(random, 0, 4)
    fields = [secret_hash: hash(random), secret_hint: hint, last_used_at: nil]

    with {:ok, id} <- cast_id(id),
         {:ok, key} <- change_key(id, actor, :regenerated, &replace_secret(&1, fields, hint)) do
      {:ok, key, prefix <> random}
    end
  end

  @doc """
  Changes a key's name and description.

  Both are passed, also when only one is to change, and both follow the rules of `create/4`.
  The name is trimmed before it is checked, compared and stored. The description is used as
  given. `actor` names who is making the change, and is recorded in the key's `updated`
  event, which holds the old and the new value of each field that changed.

  Answers `{:ok, key}` with the key as it now is. When the name and the description are
  those the key already has, the answer is `{:ok, key}` too: nothing is written, and the
  key's `updated_at` stays as it was.

  Answers, at the first of these that applies:

  - `{:error, :not_found}` when no key has that id, which includes an id that is not a UUID
  - `{:error, :retired}` for a retired key
  - `{:error, :expired}` for an expired key
  - `{:error, :invalid_name}` for a name that is not a string of valid UTF-8, or that, once
    trimmed, is empty, is longer than 50 characters or contains a control character
  - `{:error, :invalid_description}` for a description that is longer than 10,000
    characters, is not a string of valid UTF-8, or contains a NUL byte

  Nothing is written on any error. A retired or expired key is answered as such even when
  the name is invalid or nothing would change.

  Two calls for one key at the same moment are made one after the other, and are not
  merged: the key ends with the name and the description of the later call, and that call's
  event records what it replaced.

  Raises an `ArgumentError` for an actor that is not a string of valid UTF-8, contains a NUL
  byte, or is empty or only whitespace. The actor is checked before the id, the name and the
  description.

  ## Examples

      {:ok, key} = ApiKeys.update("admin@example.com", key.id, "roof sensor", key.description)
  """
  @spec update(String.t(), term(), String.t(), String.t()) ::
          {:ok, Key.t()}
          | {:error, :not_found | :retired | :expired | :invalid_name | :invalid_description}
  def update(actor, id, name, description) do
    check_actor!(actor)

    with {:ok, id} <- cast_id(id) do
      change_key(id, actor, :updated, &edit(&1, name, description))
    end
  end

  @doc """
  Answers an export record for an active key.

  An export record is a plain map that describes the key: what another instance of the
  package, with a database of its own, needs to make a copy that accepts the same secret.
  It holds the hash of the secret and never the secret. `t:export_record/0` gives its
  fields.

  `actor` names who is exporting the key, and is recorded in the key's `exported` event.
  `notes` is optional free text of at most 5,000 characters, counted in Unicode code points,
  that says where the key is going, such as `"eu-west to us-east"`. The notes are stored as
  given, not trimmed, in the event, and are carried in the record.

  Exporting is not a change to the key. It writes the `exported` event and nothing else:
  the key's `updated_at` stays as it was, so the key keeps its place in `list/1`.

  Answers, at the first of these that applies:

  - `{:error, :not_found}` when no key has that id, which includes an id that is not a UUID
  - `{:error, :retired}` for a retired key
  - `{:error, :expired}` for an expired key, which a suspended key whose expiry has passed
    is too
  - `{:error, :suspended}` for a suspended key. A copy starts active, so a copy of a
    suspended key would work where the key itself does not
  - `{:error, :invalid_notes}` for notes that are longer than 5,000 characters, are not a
    string of valid UTF-8, or contain a NUL byte

  Nothing is written on any error. A key that cannot be exported is answered as such even
  when the notes are invalid.

  The key is held from before its hash is read until the event is written, as `regenerate/2`
  holds it. The hash in the record is therefore the key's hash at the time of the event,
  and a `regenerate/2` that arrives meanwhile waits.

  The record is a plain map, with nothing hidden from `inspect/1`: a host that logs a
  record logs the hash.

  Raises an `ArgumentError` for an actor that is not a string of valid UTF-8, contains a NUL
  byte, or is empty or only whitespace. The actor is checked before the id and the notes.

  ## Examples

      {:ok, record} = ApiKeys.export_key("admin@example.com", key.id)

      {:ok, record} = ApiKeys.export_key("admin@example.com", key.id, "eu-west to us-east")
  """
  @spec export_key(String.t(), term(), String.t()) ::
          {:ok, export_record()}
          | {:error, :not_found | :retired | :expired | :suspended | :invalid_notes}
  def export_key(actor, id, notes \\ "") do
    prefix = Prefix.fetch!()
    check_actor!(actor)

    with {:ok, id} <- cast_id(id) do
      change_key(id, actor, :exported, &export_decision(&1, prefix, notes))
    end
  end

  @doc """
  Makes a key from an export record: a copy of a key that another instance exported.

  `record` is what `export_key/3` answered on the other instance: a map with string keys, as it
  is once the JSON it was carried in has been decoded. `t:export_record/0` gives its
  fields. `actor` names who is importing the key, and is recorded in the copy's `imported`
  event.

  The copy is a key of its own. It has a new id, it is active, and it has not been used:
  its `last_used_at` is `nil`. Its `inserted_at` and `updated_at` are the time of the
  import. Its name, description, secret hint and `expires_at` are the record's, so it ends
  when the key it was made from ends. It accepts the same secret, which is not returned
  here: the package never had it, and the sender already holds it.

  The copy's events begin with `imported`, which holds what a `created` event holds, the
  record's `"source_id"` and its `"export_notes"`. The events of the key it was made from
  are not copied, and the id is recorded and never looked up.

  Nothing follows the copy. After the import the two keys are separate: a change to one
  does nothing to the other, and importing the record again does not put that right.

  A record stays good after the key it was exported from changes. `regenerate/2` gives
  that key another hash and frees the one in the record. So a record exported before a
  `regenerate/2` is imported after it, here or on another instance. The import makes a
  new key, and the secret that was replaced verifies again, against that key.

  Nothing in the record is trusted. Answers, at the first of these that applies:

  - `{:error, :invalid_record}` for anything that is not a map, or a map with no
    `"format_version"`, such as a record with atom keys or JSON that was not decoded
  - `{:error, :unknown_format_version}` for a `"format_version"` other than the integer
    `1`. Another instance may run another version of the package, and this one does not
    guess what it was handed
  - `{:error, :invalid_record}` for a field that is missing, a field that is not one of the
    nine, or a value that `export_key/3` would not have written: a hash that is not 64
    lower-case hex characters, a name that `create/4` would not store as it stands, and so
    on. A record that `export_key/3` wrote passes, so this means the record was damaged or
    changed on the way
  - `{:error, :prefix_mismatch}` when the record's prefix is not the one configured here.
    The hash covers the part of the secret after the prefix, so the copy would be stored
    and never verify
  - `{:error, :expired}` when the record's `"expires_at"` has passed. The copy could never
    verify
  - `{:error, :already_exists}` when a key here already has the record's hash, whatever
    that key's state: the record was imported before, or it is being imported into the
    instance it came from. Of two imports of one record at the same moment, one makes the
    key

  Nothing is written on any error.

  A record is not signed. Whoever carries it from one instance to the other can change it,
  its expiry included, and protecting it on the way is the host's business. Nothing can
  check that the hash is the hash of a strong secret either: a record is trusted to hold
  the hash of a secret this package made.

  Raises an `ArgumentError` for an actor that is not a string of valid UTF-8, contains a NUL
  byte, or is empty or only whitespace. The actor is checked before the record.

  ## Examples

      {:ok, record} = ApiKeys.export_key("admin@example.com", key.id, "eu-west to us-east")
      json = Jason.encode!(record)

      # On the other instance:
      {:ok, copy} = ApiKeys.import_key("admin@example.com", Jason.decode!(json))
  """
  @spec import_key(String.t(), term()) ::
          {:ok, Key.t()}
          | {:error,
             :invalid_record
             | :unknown_format_version
             | :prefix_mismatch
             | :expired
             | :already_exists}
  def import_key(actor, record) do
    prefix = Prefix.fetch!()
    check_actor!(actor)
    # One clock read: to see whether the record's expiry has passed, and for the copy's
    # inserted and updated times and its event.
    now = now()

    # The record is checked without the database: its fields, then its prefix, then its
    # expiry. Only a record that passes all three reaches the insert.
    with {:ok, fields} <- ExportRecord.parse(record),
         :ok <- same_prefix(fields.prefix, prefix),
         :ok <- not_expired(fields.expires_at, now) do
      insert_copy(fields, actor, now)
    end
  end

  @doc """
  Returns keys, most recently updated first.

  Each key is as `get/1` returns it: its `state` is the state that applies, and it carries
  no hash. Keys updated in the same second are ordered by id, descending.

  ## Options

  - `:states` - a list of the states to include, from `:active`, `:suspended`, `:retired`
    and `:expired`. Left out, keys in every state are returned. An empty list returns no
    keys. The filter is on the state that applies, so `states: [:active]` leaves out a key
    whose expiry has passed, and `states: [:expired]` returns it
  - `:updated_since` - a time in epoch seconds. Only keys whose `updated_at` is at or after
    it are returned. Left out, there is no time bound
  - `:limit` - the most keys to return. Defaults to 100

  The states and the time are applied before the limit, so the limit cuts what they leave.

  Changing a key moves it to the top: `update/4`, `suspend/2`, `unsuspend/2`, `regenerate/2`
  and `retire/3` all set its `updated_at`. Using a key does not, and exporting one with
  `export_key/3` does not, because neither is a change to the key. A retired key's
  `updated_at` is the time it was retired, so
  `list(states: [:retired], updated_since: time)` returns the keys retired since then.
  Expiring writes nothing, so `:updated_since` cannot find keys by when they expired: read
  `expires_at` on the keys of `list(states: [:expired])`.

  There is no pagination. Keys beyond the limit are left out with no sign that they exist,
  so a result of exactly `:limit` keys may have been cut. To find out, ask for one more key
  than will be shown.

  Raises an `ArgumentError` for options that are not a keyword list, an option this function
  does not take, an option given twice, or a bad value: `:states` that is not a list of the
  four states, a `:limit` that is not a positive integer, or an `:updated_since` that is not
  an integer. `nil` is a bad value for each, and so is a number that does not fit in 64
  bits. These are mistakes in the calling code.

  ## Examples

      keys = ApiKeys.list()

      working = ApiKeys.list(states: [:active, :suspended], limit: 500)

      a_day_ago = System.os_time(:second) - 24 * 60 * 60
      retired_today = ApiKeys.list(states: [:retired], updated_since: a_day_ago)
  """
  @spec list([list_option()]) :: [Key.t()]
  def list(opts \\ []) do
    %{states: states, updated_since: since, limit: limit} =
      options!(opts, @list_options, "ApiKeys.list/1")

    if states == [] do
      # No state is asked for, so no key can match, and there is nothing to ask the
      # database.
      []
    else
      # One clock read, for the state filter in the query and for the state each key is
      # returned with. With two, a key the query matched as active could be returned as
      # :expired a second later, and list(states: [:active]) would answer a key that is not
      # active.
      now = now()

      from(k in Key, order_by: [desc: k.updated_at, desc: k.id], limit: ^limit)
      |> in_states(states, now)
      |> updated_since(since)
      |> Repo.all()
      |> Enum.map(&returned(&1, now))
    end
  end

  @doc """
  Returns the events of one key, newest first.

  An event records one change to the key, or its export: who made it, when, and what it
  was. The shape of an event's `details` is given in `ApiKeys.Schema.Event`. A key's first
  event is `:created`, or `:imported` for a copy made by `import_key/2`, so its events, read
  from the last to the first, replay its history. Old names stay readable here after a
  rename.

  An id that matches no key answers an empty list, and so does an id that is not a UUID.

  ## Options

  - `:limit` - the most events to return. Defaults to 100

  There is no pagination. Events beyond the limit are left out with no sign that they exist,
  so a result of exactly `:limit` events may have been cut, and a cut history can look
  complete. To find out, ask for one more event than will be shown.

  Raises an `ArgumentError` for options that are not a keyword list, an option other than
  `:limit`, `:limit` given twice, or a `:limit` that is not a positive integer. `nil` is a
  bad value, and so is a number that does not fit in 64 bits. The options are checked
  before the id, so a bad option raises whatever the id is.

  ## Examples

      events = ApiKeys.list_events(key.id)

      [latest] = ApiKeys.list_events(key.id, limit: 1)
  """
  @spec list_events(term(), [{:limit, pos_integer()}]) :: [Event.t()]
  def list_events(key_id, opts \\ []) do
    %{limit: limit} = options!(opts, @list_events_options, "ApiKeys.list_events/2")

    # The key is not looked up. An id with no key has no events, and the one query says so.
    case Ecto.UUID.cast(key_id) do
      {:ok, id} ->
        Repo.all(from e in Event, where: e.key_id == ^id, order_by: [desc: e.id], limit: ^limit)

      :error ->
        []
    end
  end

  # The state filter of list/1. With no states given there is none. A state named twice
  # counts once, which also keeps the condition to four terms at most.
  defp in_states(query, nil, _now), do: query

  defp in_states(query, states, now) do
    where(query, ^Key.applied_state_in(Enum.uniq(states), now))
  end

  defp updated_since(query, nil), do: query
  defp updated_since(query, since), do: where(query, [k], k.updated_at >= ^since)

  # Checks the options given to list/1 or list_events/2, and answers them as a map with the
  # defaults filled in. `defaults` holds the options the function takes.
  #
  # Everything wrong raises an ArgumentError: a bad option is a mistake in the host's code,
  # and ignoring it would hide it. `state:` typed for `states:` would quietly return keys in
  # every state, and of an option given twice one value would quietly be dropped. That is
  # also why this is checked here and not by a guard on the function, which would raise a
  # FunctionClauseError for a map. Nothing is read from the database before it.
  #
  # The messages name the option and never repeat a value, which may be long.
  defp options!(opts, defaults, function) do
    if not Keyword.keyword?(opts) do
      bad_option!(function, "the options must be a keyword list")
    end

    given =
      Enum.reduce(opts, %{}, fn {option, value}, given ->
        cond do
          not Keyword.has_key?(defaults, option) ->
            bad_option!(function, "unknown option #{inspect(option)}. #{known(defaults)}")

          Map.has_key?(given, option) ->
            bad_option!(function, "#{inspect(option)} is given more than once")

          not valid_option?(option, value) ->
            bad_option!(function, "#{inspect(option)} must be #{expected(option)}")

          true ->
            Map.put(given, option, value)
        end
      end)

    Map.merge(Map.new(defaults), given)
  end

  @spec bad_option!(String.t(), String.t()) :: no_return()
  defp bad_option!(function, problem), do: raise(ArgumentError, "#{function}: #{problem}")

  defp known(defaults) do
    case Enum.map(Keyword.keys(defaults), &inspect/1) do
      [only] -> "The only option is #{only}."
      names -> "The options are #{Enum.join(Enum.drop(names, -1), ", ")} and #{List.last(names)}."
    end
  end

  # A number must fit in 64 bits. The databases take it as a parameter of that width, and
  # with the check made here both behave the same, as with a lifetime in create/4 whose end
  # time would not fit.
  defp valid_option?(:states, states), do: states?(states)

  defp valid_option?(:updated_since, time) do
    is_integer(time) and time >= @min_int64 and time <= @max_int64
  end

  defp valid_option?(:limit, limit), do: is_integer(limit) and limit > 0 and limit <= @max_int64

  # Walks the list itself, so that a value that is not a list, or is an improper one, is
  # answered and nothing is raised for it here.
  defp states?([state | rest]) when state in [:active, :suspended, :retired, :expired] do
    states?(rest)
  end

  defp states?([]), do: true
  defp states?(_other), do: false

  defp expected(:states), do: "a list of :active, :suspended, :retired and :expired"
  defp expected(:updated_since), do: "an integer of epoch seconds that fits in 64 bits"
  defp expected(:limit), do: "a positive integer that fits in 64 bits"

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

  # A call that depends on what the key holds: regenerate/2, update/4 and export_key/3. The
  # first two need the key's values before they change them, for the event's "from" and, in
  # update/4, to see whether anything differs. The key is taken first, then `decide` is
  # asked what to do with it, then the change and its event are written, all in one
  # transaction. The clock is read once, for the expiry condition, the key's updated time
  # and the event's time.
  #
  # export_key/3 changes nothing on the key, and comes through here all the same. It needs the
  # key held from before it reads the hash until its event is written, so that the hash in
  # the record is the key's hash at the time of the event, and it needs the same answers
  # for a missing, a retired and an expired key. It is the one caller that writes no row of
  # api_keys: its event and nothing else, so the key's updated_at stays where it was.
  defp change_key(id, actor, action, decide) do
    now = now()
    open = open_key(id, now)

    # This update changes nothing: it sets updated_at to itself. It is here for the row
    # lock, which PostgreSQL holds until the transaction ends, so that the row it returns is
    # still the row when the write below runs. A second call on the same key waits here,
    # then sees what the first left. Without it another call could commit between a read
    # and the write, and an event's "from" would not be the value replaced, or the hash in
    # an export record not the hash the key had when its event was written. SQLite holds
    # the write lock for the whole transaction anyway, and runs this for the row it returns.
    lock = from k in open, update: [set: [updated_at: k.updated_at]]

    {:ok, answer} =
      Repo.transaction(fn ->
        case Repo.update_all(lock, []) do
          {1, [key]} -> carry_out(decide.(key), key, open, action, actor, now)
          {0, []} -> refused(Repo.get(Key, id), now)
        end
      end)

    answer
  end

  # The key with that id, if it may be changed: it is neither retired nor expired. A key
  # works through its expires_at second, as in Key.applied_state/2. The select makes an
  # update return the row, through RETURNING, on both databases.
  defp open_key(id, now) do
    from k in Key,
      where: k.id == ^id and k.state != ^:retired,
      where: is_nil(k.expires_at) or k.expires_at >= ^now,
      select: k
  end

  # What `decide` answered for the key that is held: an error, nothing to change, the
  # columns to set and the event's details, or an event alone and the answer to give.
  defp carry_out({:error, _reason} = error, _key, _open, _action, _actor, _now), do: error

  # Nothing was written, so the transaction commits with nothing in it.
  defp carry_out(:unchanged, key, _open, _action, _actor, now), do: {:ok, returned(key, now)}

  defp carry_out({:write, fields, details}, _key, open, action, actor, now) do
    # The write repeats the conditions of the no-op update, not retired and not expired, and
    # must change exactly one row. While the key is held they cannot fail. They are here for
    # the day the no-op update is taken out as dead code: a write that then found the key
    # retired would change no row, this match would fail, and the call would raise and roll
    # back. Without them it would change a retired key. There is no answer for "no row",
    # because only broken code can get there.
    {1, [key]} = Repo.update_all(open, [set: fields ++ [updated_at: now]], @unlogged)
    insert_event!(key, action, actor, details, now)
    {:ok, returned(key, now)}
  end

  # export_key/3: the event, and no write to the key. No row of api_keys is written after the
  # no-op update, which set updated_at to itself, so the key's updated_at is as it was, and
  # the event's time is the time of the export. The answer was built by `decide` from the
  # key while it was held. It is not a key, so nothing is taken off it here.
  defp carry_out({:event, details, answer}, key, _open, action, actor, now) do
    insert_event!(key, action, actor, details, now)
    {:ok, answer}
  end

  # The answer when the no-op update matched no row, from the key read just afterwards. The
  # key is missing, retired or expired. All three are permanent, so the read cannot find
  # anything else, and there is no other clause.
  defp refused(nil, _now), do: {:error, :not_found}

  defp refused(key, now) do
    case Key.applied_state(key, now) do
      :retired -> {:error, :retired}
      :expired -> {:error, :expired}
    end
  end

  # regenerate/2 always writes. The event is written even when the new hint equals the old
  # one, once in 65,536 times: the hash changed all the same.
  defp replace_secret(key, fields, hint) do
    {:write, fields, %{"secret_hint" => %{"from" => key.secret_hint, "to" => hint}}}
  end

  # What update/4 does with the key it holds. The changeset is built on the stored row, so
  # its changes are the fields that differ, with the name already trimmed, and are empty when
  # nothing differs. Its errors are read before its changes: a bad description is left out
  # of the changes, and would otherwise look like one that did not differ.
  defp edit(key, name, description) do
    changeset = Key.changeset(key, name, description)

    with :ok <- check_fields(changeset) do
      if changeset.changes == %{} do
        :unchanged
      else
        {:write, Keyword.new(changeset.changes), edit_details(key, changeset.changes)}
      end
    end
  end

  # What export_key/3 does with the key it holds. The no-op update has already turned away a
  # retired and an expired key, so the key here is active or suspended, and its stored state
  # is the state that applies. The answer for a suspended key is decided on the held row,
  # so no other call can change the key under it.
  #
  # The key is answered before the notes: a key that cannot be exported is said to be so
  # whatever the notes are, as retire/3 answers a retired key before a bad reason.
  defp export_decision(%Key{state: :suspended}, _prefix, _notes), do: {:error, :suspended}

  defp export_decision(%Key{} = key, prefix, notes) do
    if ExportRecord.notes_valid?(notes) do
      # Built from the row as held, so the record carries the hash. That is the purpose of
      # a record. The event carries the notes and not the hash.
      {:event, %{"export_notes" => notes}, ExportRecord.build(key, prefix, notes)}
    else
      {:error, :invalid_notes}
    end
  end

  # The record's prefix must be the one configured here. The hash covers the random part
  # only, so a copy made under another prefix would be stored without complaint and never
  # verify: verify/1 answers :unknown for the sender's secret before it reads the database.
  defp same_prefix(prefix, prefix), do: :ok
  defp same_prefix(_theirs, _ours), do: {:error, :prefix_mismatch}

  # A record whose expiry has passed is refused: the copy could never verify. The rule is
  # Key.applied_state/2's, asked of a key with that expiry, so that the second in which a
  # record stops being importable is the second in which a key stops working.
  defp not_expired(expires_at, now) do
    case Key.applied_state(%Key{expires_at: expires_at}, now) do
      :expired -> {:error, :expired}
      :active -> :ok
    end
  end

  # The copy and its event, in one transaction, as create/4 writes a key and its event. The
  # id comes from the schema, which generates one, and the state from its default, active.
  # The timestamps are set here, from the one clock read.
  #
  # There is no read before the insert. The unique index on the hash decides whether a key
  # already has it, so of two imports of one record at the same moment, one makes the key.
  # The transaction begins with a write, like every transaction of the package.
  #
  # The changeset is Key.changeset/3 again, though ExportRecord.parse/1 has already checked
  # the name and the description with it: every key row is made through it.
  defp insert_copy(fields, actor, now) do
    changeset =
      %Key{}
      |> Key.changeset(fields.name, fields.description)
      |> Ecto.Changeset.change(
        secret_hint: fields.secret_hint,
        secret_hash: fields.secret_hash,
        expires_at: fields.expires_at,
        inserted_at: now,
        updated_at: now
      )
      |> Ecto.Changeset.unique_constraint(:secret_hash)

    result =
      Repo.transaction(fn ->
        # One error is expected, and is matched: the hash is already a key's. There is no
        # clause for any other, because only broken code can get there: the fields were
        # checked by parse/1, and the hash's is the only constraint the changeset names.
        # Another error therefore fails the match, and the call raises and rolls back. With
        # a clause for any error, a name that parse/1 let through and the changeset refused
        # would be told to an admin as a key that already exists.
        case Repo.insert(changeset, @unlogged) do
          {:ok, key} ->
            insert_event!(key, :imported, actor, imported_details(key, fields), now)
            key

          {:error, %{errors: [secret_hash: {_message, [{:constraint, :unique} | _name]}]}} ->
            Repo.rollback(:already_exists)
        end
      end)

    with {:ok, key} <- result do
      {:ok, returned(key, now)}
    end
  end

  # Each changed field with the value it replaced, taken from the row that is held.
  defp edit_details(key, changes) do
    Map.new(changes, fn {field, to} ->
      {Atom.to_string(field), %{"from" => Map.fetch!(key, field), "to" => to}}
    end)
  end

  # An actor names who made a change, so an empty one defeats the audit trail. It is stored
  # as given, not trimmed.
  #
  # The actor is the only text whose bad values raise. It comes from the host's code, while
  # the name, the description and the reason are typed by an admin and are answered. Left to
  # the databases, PostgreSQL raised on invalid UTF-8 or a NUL byte and SQLite stored most
  # of them, so the check is made here, for both. The value is kept out of the messages: it
  # may be long, or not printable.
  defp check_actor!(actor) do
    cond do
      not is_binary(actor) or not String.valid?(actor) ->
        raise ArgumentError, "the actor must be a string of valid UTF-8"

      String.contains?(actor, <<0>>) ->
        raise ArgumentError, "the actor must not contain a NUL byte"

      String.trim(actor) == "" ->
        raise ArgumentError, "the actor must not be empty or only whitespace"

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
       when is_integer(seconds) and seconds > 0 and now + seconds <= @max_int64,
       do: {:ok, now + seconds}

  defp expires_at(_other, _now), do: {:error, :invalid_expiry}

  # The part of a secret after the prefix: 32 random bytes as 64 lower-case hex characters.
  defp random_part, do: Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

  # The hash is taken over the random part as text, the 64 hex characters the sender holds,
  # not over the 32 bytes they encode, and never over the prefix.
  defp hash(random), do: Base.encode16(:crypto.hash(:sha256, random), case: :lower)

  defp verify_random(random) do
    hash = hash(random)

    case Repo.get_by(Key, [secret_hash: hash], @unlogged) do
      nil -> {:error, :unknown}
      row -> verified(row, hash, now())
    end
  end

  # The answer for the row a secret matched, at the time `now`.
  #
  # The clock is read once, by the caller. The one time decides the state that applies and
  # whether a use is due, and is the time written. With a second read the state could be
  # judged in one second and the use recorded in the next. No test can show a second read.
  #
  # The answer comes from the row as it was read, so the key returned carries the last-used
  # time stored before this call, and not the one this call writes.
  defp verified(row, hash, now) do
    case returned(row, now) do
      %Key{state: :active} = key ->
        record_use(row, hash, now)
        {:ok, key}

      %Key{state: state} = key ->
        {:error, {state, key}}
    end
  end

  # Records the use of an active key, if one is due. Key.last_use_due?/2 is asked first, of
  # the row in hand, so that a key in steady use costs one write a minute and not a round
  # trip for every request. The update repeats the rule, for the calls that read the row at
  # the same moment.
  defp record_use(row, hash, now) do
    if Key.last_use_due?(row, now), do: write_use(row.id, hash, now)

    :ok
  end

  # Best effort. verify/1 has decided its answer by now, and a database that cannot take
  # the write must not turn a valid key away. Whatever the update raises is logged and
  # dropped, a timeout included. Nothing is retried: the stored time stays as it was, and
  # the next verify of the key tries again. Only the update is covered. The read before it
  # still raises, because without the read there is no answer to give.
  #
  # How many rows the update changed is not looked at. None is a normal outcome, when
  # another call recorded the use first or the key has been regenerated since the read.
  #
  # The warning names the key by its id. It gives the exception's module and not its
  # message: a database error's message can carry the values of the statement, and the
  # secret's hash is one of them.
  defp write_use(id, hash, now) do
    Repo.update_all(Key.last_use_update(id, hash, now), [], @unlogged)
    :ok
  rescue
    error ->
      Logger.warning(
        "ApiKeys.verify/1: the last use of key #{id} was not recorded " <>
          "(#{inspect(error.__struct__)})"
      )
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

  # What a created event holds, with where the copy came from: the id of the key on the
  # instance that exported it, and the notes given there. The hint is here and the hash is
  # not, though the record held both.
  defp imported_details(key, fields) do
    Map.merge(created_details(key), %{
      "source_id" => fields.source_id,
      "export_notes" => fields.export_notes
    })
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
