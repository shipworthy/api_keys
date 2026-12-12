defmodule ApiKeys.Schema.Event do
  @moduledoc """
  An audit event recording one change to a key, stored in the `api_key_events` table.

  ## Fields

  - `id` - an auto-incrementing integer, which orders the events
  - `key_id` - the id of the key that changed
  - `action` - `:created`, `:suspended`, `:unsuspended`, `:retired`, `:regenerated` or
    `:updated`
  - `actor` - the opaque string the host supplied for who made the change, of any length
  - `details` - what the change was, as a map with string keys, in a shape fixed per action
  - `inserted_at` - when the change was made, in Unix epoch seconds
  """

  use Ecto.Schema

  @timestamps_opts [type: :integer, autogenerate: {System, :os_time, [:second]}]

  @type t :: %__MODULE__{}

  schema "api_key_events" do
    field :key_id, :binary_id

    field :action, Ecto.Enum,
      values: [:created, :suspended, :unsuspended, :retired, :regenerated, :updated]

    field :actor, :string
    field :details, :map
    timestamps(updated_at: false)
  end
end
