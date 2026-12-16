defmodule ApiKeys.Schema.Event do
  @moduledoc """
  An audit event recording one change to a key, or its export, stored in the
  `api_key_events` table.

  `ApiKeys.list_events/2` returns the events of a key.

  ## Fields

  - `id` - an auto-incrementing integer, which orders the events
  - `key_id` - the id of the key that changed, or was exported
  - `action` - `:created`, `:suspended`, `:unsuspended`, `:retired`, `:regenerated`,
    `:updated`, `:exported` or `:imported`
  - `actor` - the opaque string the host supplied for who made the change, of any length
  - `details` - what the change was, as a map with string keys, in a shape fixed per action
  - `inserted_at` - when the change was made, in Unix epoch seconds. It equals the
    `updated_at` the change gave the key. An `:exported` event is the exception: exporting
    is not a change to the key, so its time is the time of the export, and the key's
    `updated_at` stays where it was

  ## Details

  | Action | `details` |
  |---|---|
  | `:created` | `%{"name" => "…", "description" => "…", "secret_hint" => "3f9a", "expires_at" => 1830000000}`, with `nil` for a key that never expires |
  | `:updated` | `%{"name" => %{"from" => "…", "to" => "…"}, "description" => %{"from" => "…", "to" => "…"}}`, with only the fields that changed |
  | `:regenerated` | `%{"secret_hint" => %{"from" => "3f9a", "to" => "b20e"}}` |
  | `:retired` | `%{"reason" => "…"}`, the reason as given, and `""` when none was |
  | `:suspended`, `:unsuspended` | `%{}` |
  | `:exported` | `%{"export_notes" => "…"}`, the notes as given, and `""` when none were |
  | `:imported` | `%{"name" => "…", "description" => "…", "secret_hint" => "3f9a", "expires_at" => 1830000000, "source_id" => "0b9f6c1e-…", "export_notes" => "…"}`: what `:created` holds, with the id of the key the copy was made from, on the instance that exported it, and the notes of the export record |

  A key's first event is `:created` or `:imported`. An imported key is a copy with a
  history of its own: the events of the key it was made from are not copied, and its
  `"source_id"` is recorded and never looked up.

  A `"from"` is the value the change replaced, so the events of a key replay its history.
  No event holds a secret or its hash. An `:exported` event does not: the hash is in the
  record that `ApiKeys.export_key/3` answers. An `:imported` event holds the hint and not the
  hash, though the record it was made from held both. A secret hint is the first 4
  characters of the secret's random part, without the prefix.
  """

  use Ecto.Schema

  @timestamps_opts [type: :integer, autogenerate: {System, :os_time, [:second]}]

  @type action ::
          :created
          | :suspended
          | :unsuspended
          | :retired
          | :regenerated
          | :updated
          | :exported
          | :imported

  @type t :: %__MODULE__{
          id: integer() | nil,
          key_id: Ecto.UUID.t() | nil,
          action: action() | nil,
          actor: String.t() | nil,
          details: map() | nil,
          inserted_at: integer() | nil
        }

  schema "api_key_events" do
    field :key_id, :binary_id

    field :action, Ecto.Enum,
      values: [
        :created,
        :suspended,
        :unsuspended,
        :retired,
        :regenerated,
        :updated,
        :exported,
        :imported
      ]

    field :actor, :string
    field :details, :map
    timestamps(updated_at: false)
  end
end
