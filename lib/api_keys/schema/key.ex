defmodule ApiKeys.Schema.Key do
  @moduledoc """
  An API key, stored in the `api_keys` table.

  ## Fields

  - `id` - a UUID, the key's only identifier
  - `name` - a label of at most 50 characters, not unique
  - `description` - free text of at most 10,000 characters, `""` by default
  - `state` - `:active`, `:suspended` or `:retired` as stored. Expired is never stored: it is
    computed from `expires_at`. A key returned by `ApiKeys` carries the state that applies,
    which may be `:expired`
  - `secret_hint` - the first 4 characters of the secret's random part
  - `secret_hash` - SHA-256 of the secret's random part, as 64 lower-case hex characters. It
    is `nil` on every key returned by `ApiKeys`
  - `last_used_at` - when the key's secret was last verified, or `nil`. It is recorded at
    most once a minute, so it can be up to 60 seconds behind the true last use, and it is
    set back to `nil` when the secret is regenerated
  - `expires_at` - when the key stops working, or `nil` for a key that never expires
  - `inserted_at` / `updated_at` - when the key was created, or imported if it is a copy
    made by `ApiKeys.import_key/2`, and when it was last changed. Using a key does not move
    `updated_at`

  Every time is an integer count of Unix epoch seconds.
  """

  use Ecto.Schema

  import Ecto.Changeset
  import Ecto.Query, only: [dynamic: 2, from: 2]

  alias ApiKeys.Text

  @primary_key {:id, :binary_id, autogenerate: true}
  @timestamps_opts [type: :integer, autogenerate: {System, :os_time, [:second]}]

  # The most code points a name may have. PostgreSQL enforces it through the column size.
  # SQLite ignores column sizes, so the changeset checks it too.
  @name_max 50

  # The most code points a description may have. No database enforces it: the column is text
  # on both, so the changeset is the only check.
  @description_max 10_000

  # A key's last use is recorded at most once in this many seconds. A constant, not a
  # setting: no host needs another value, and a setting could be put to 0.
  @last_use_interval 60

  @type state :: :active | :suspended | :retired | :expired

  @type t :: %__MODULE__{
          id: Ecto.UUID.t() | nil,
          name: String.t() | nil,
          description: String.t(),
          state: state(),
          secret_hint: String.t() | nil,
          secret_hash: String.t() | nil,
          last_used_at: integer() | nil,
          expires_at: integer() | nil,
          inserted_at: integer() | nil,
          updated_at: integer() | nil
        }

  schema "api_keys" do
    field :name, :string
    field :description, :string, default: ""
    field :state, Ecto.Enum, values: [:active, :suspended, :retired], default: :active
    field :secret_hint, :string
    field :secret_hash, :string, redact: true
    field :last_used_at, :integer
    field :expires_at, :integer
    timestamps()
  end

  @doc false
  # The changeset for a key's name and description.
  #
  # The name is trimmed first, and every check runs on the trimmed name. It is invalid when
  # it is not a string of valid UTF-8, is empty, holds a control character, or has more than
  # 50 code points.
  #
  # The description is checked and stored as given, not trimmed. It is invalid when it is
  # not a string of valid UTF-8, holds a NUL byte, or has more than 10,000 code points. Both
  # fields are checked, so a changeset can carry an error on each.
  #
  # Built with change/2, not cast/4: the values come from code, not from request parameters,
  # and cast replaces a value it considers empty, such as a description of spaces, with the
  # field's default.
  @spec changeset(t(), term(), term()) :: Ecto.Changeset.t()
  def changeset(%__MODULE__{} = key, name, description) do
    changeset =
      if is_binary(name) and String.valid?(name) do
        key
        |> change(name: String.trim(name))
        |> validate_required([:name])
        |> validate_change(:name, &validate_no_control_characters/2)
        # Code points, to match PostgreSQL's column size. Ecto counts graphemes by default,
        # and a name with combining characters could then pass here and raise in the
        # database.
        |> validate_length(:name, max: @name_max, count: :codepoints)
      else
        key
        |> change()
        |> add_error(:name, "must be a string of valid UTF-8")
      end

    put_description(changeset, description)
  end

  # A bad description is left out of the changes. It may not be a string at all, and may be
  # megabytes long, so nothing should carry it further. Its error does not repeat it either.
  # The cap goes into the error as its count, as in Ecto's own length errors, so the message
  # does not repeat the number.
  defp put_description(changeset, description) do
    if Text.valid?(description, @description_max) do
      change(changeset, description: description)
    else
      add_error(
        changeset,
        :description,
        "must be a string of valid UTF-8 with no NUL byte and at most %{count} characters",
        count: @description_max
      )
    end
  end

  # Control characters are Unicode's category Cc: NUL, tab, newline, escape and the like.
  # PostgreSQL refuses a NUL byte in a text value and SQLite stores one, and a newline or an
  # escape sequence in a name could forge a line in a host's log or change a terminal. The
  # name is trimmed before this runs, so whitespace at either end is already gone.
  defp validate_no_control_characters(:name, name) do
    if name =~ ~r/\p{Cc}/u, do: [name: "must not contain control characters"], else: []
  end

  @doc false
  # The state that applies to a key at the time `now`, in epoch seconds: retired wins over
  # expired, and expired wins over the stored state. A key works through its `expires_at`
  # second and is expired after it.
  @spec applied_state(t(), integer()) :: state()
  def applied_state(%__MODULE__{state: :retired}, _now), do: :retired

  def applied_state(%__MODULE__{expires_at: expires_at}, now)
      when is_integer(expires_at) and expires_at < now,
      do: :expired

  def applied_state(%__MODULE__{state: state}, _now), do: state

  @doc false
  # The rule of applied_state/2 a second time, as the condition of a query: the state that
  # applies to the key at the time `now` is one of `states`. It is for a query whose first
  # binding is the key, and `states` must not be empty.
  #
  # ApiKeys.list/1 filters with it, so that the filter runs in the database, before the
  # limit. The two functions sit together because they must agree: a key that list/1 finds
  # under a state has to carry that state when it is returned. The time is an argument, as
  # in applied_state/2, so that a test can put a key exactly on its expiry second.
  @spec applied_state_in([state(), ...], integer()) :: Ecto.Query.dynamic_expr()
  def applied_state_in([first | rest], now) do
    Enum.reduce(rest, applies(first, now), fn state, condition ->
      dynamic([k], ^condition or ^applies(state, now))
    end)
  end

  # Each state is interpolated, so that Ecto casts it through the enum, as for any value
  # compared with the state column.
  defp applies(:retired, _now), do: dynamic([k], k.state == ^:retired)

  defp applies(:expired, now) do
    dynamic([k], k.state != ^:retired and not is_nil(k.expires_at) and k.expires_at < ^now)
  end

  # A key works through its expires_at second.
  defp applies(state, now) when state in [:active, :suspended] do
    dynamic([k], k.state == ^state and (is_nil(k.expires_at) or k.expires_at >= ^now))
  end

  @doc false
  # Whether a use of the key at the time `now` is due to be recorded: no use has been
  # recorded yet, or the one recorded is more than a minute old. A time exactly a minute old
  # is not due, and nor is one ahead of `now`, as after the clock was set back.
  #
  # ApiKeys.verify/1 asks this of the row it has read, so that a busy key costs one write a
  # minute and not one for every request.
  @spec last_use_due?(t(), integer()) :: boolean()
  def last_use_due?(%__MODULE__{last_used_at: nil}, _now), do: true

  def last_use_due?(%__MODULE__{last_used_at: last_used_at}, now),
    do: last_used_at < now - @last_use_interval

  @doc false
  # The rule of last_use_due?/2 a second time, as an update for Repo.update_all/2: it sets
  # last_used_at to `now` on the key with this id and this secret hash, if a use is due.
  #
  # The rule is repeated in the query because the row verify/1 read may be stale by the time
  # it writes. Of several calls that all read an old time, the database lets one write. The
  # two functions sit together because they must agree, and the time is an argument so that
  # a test can put a row exactly a minute back.
  #
  # The hash is the one verify/1 found the key by. If the key has been regenerated since, it
  # no longer matches, and a late use of the old secret is not shown as a use of the new one.
  #
  # There is no condition on the state or the expiry, on purpose. verify/1 answered from the
  # row it read. If the key was suspended or retired, or passed its expiry, between that
  # read and this write, the sender was still let in, and the use is recorded.
  #
  # It goes through update_all, so updated_at does not move.
  @spec last_use_update(Ecto.UUID.t(), String.t(), integer()) :: Ecto.Query.t()
  def last_use_update(id, secret_hash, now) do
    from k in __MODULE__,
      where: k.id == ^id and k.secret_hash == ^secret_hash,
      where: is_nil(k.last_used_at) or k.last_used_at < ^(now - @last_use_interval),
      update: [set: [last_used_at: ^now]]
  end
end
