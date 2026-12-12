defmodule ApiKeys.Schema.Key do
  @moduledoc """
  An API key, stored in the `api_keys` table.

  ## Fields

  - `id` - a UUID, the key's only identifier
  - `name` - a label of at most 50 characters, not unique
  - `description` - free text, `""` by default
  - `state` - `:active`, `:suspended` or `:retired` as stored. Expired is never stored: it is
    computed from `expires_at`
  - `secret_hint` - the first 4 characters of the secret's random part
  - `secret_hash` - SHA-256 of the secret's random part, as 64 lower-case hex characters
  - `last_used_at` - when the key was last verified, or `nil`
  - `expires_at` - when the key stops working, or `nil` for a key that never expires
  - `inserted_at` / `updated_at` - set by Ecto

  Every time is an integer count of Unix epoch seconds.
  """

  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}
  @timestamps_opts [type: :integer, autogenerate: {System, :os_time, [:second]}]

  @type t :: %__MODULE__{}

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
end
