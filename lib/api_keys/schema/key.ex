defmodule ApiKeys.Schema.Key do
  @moduledoc """
  An API key, stored in the `api_keys` table.

  ## Fields

  - `id` - a UUID, the key's only identifier
  - `name` - a label of at most 50 characters, not unique
  - `description` - free text, `""` by default
  - `state` - `:active`, `:suspended` or `:retired` as stored. Expired is never stored: it is
    computed from `expires_at`. A key returned by `ApiKeys` carries the state that applies,
    which may be `:expired`
  - `secret_hint` - the first 4 characters of the secret's random part
  - `secret_hash` - SHA-256 of the secret's random part, as 64 lower-case hex characters. It
    is `nil` on every key returned by `ApiKeys`
  - `last_used_at` - when the key was last verified, or `nil`
  - `expires_at` - when the key stops working, or `nil` for a key that never expires
  - `inserted_at` / `updated_at` - when the key was created, and when it was last changed.
    Using a key does not move `updated_at`

  Every time is an integer count of Unix epoch seconds.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @timestamps_opts [type: :integer, autogenerate: {System, :os_time, [:second]}]

  # The most code points a name may have. PostgreSQL enforces it through the column size.
  # SQLite ignores column sizes, so the changeset checks it too.
  @name_max 50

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
  # 50 code points. The description is stored as given.
  #
  # Built with change/2, not cast/4: the values come from code, not from request parameters,
  # and cast replaces a value it considers empty, such as a description of spaces, with the
  # field's default.
  @spec changeset(t(), term(), String.t()) :: Ecto.Changeset.t()
  def changeset(%__MODULE__{} = key, name, description) when is_binary(description) do
    if is_binary(name) and String.valid?(name) do
      key
      |> change(name: String.trim(name), description: description)
      |> validate_required([:name])
      |> validate_change(:name, &validate_no_control_characters/2)
      # Code points, to match PostgreSQL's column size. Ecto counts graphemes by default,
      # and a name with combining characters could then pass here and raise in the database.
      |> validate_length(:name, max: @name_max, count: :codepoints)
    else
      key
      |> change(description: description)
      |> add_error(:name, "must be a string of valid UTF-8")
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
end
