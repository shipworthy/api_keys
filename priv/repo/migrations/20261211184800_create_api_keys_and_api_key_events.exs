defmodule ApiKeys.Repo.Migrations.CreateApiKeysAndApiKeyEvents do
  use Ecto.Migration

  # Every time column holds Unix epoch seconds in a big integer.

  def change do
    create table(:api_keys, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :name, :string, null: false, size: 50
      add :description, :text, null: false, default: ""
      add :state, :string, null: false, default: "active"
      # The first 4 characters of the secret's random part.
      add :secret_hint, :string, null: false
      # SHA-256 of the secret's random part, as 64 hex characters.
      add :secret_hash, :string, null: false
      # Null until the first successful verify.
      add :last_used_at, :bigint
      # Null for a key that never expires.
      add :expires_at, :bigint
      timestamps(type: :bigint)
    end

    create unique_index(:api_keys, [:secret_hash])

    # The integer id gives the events a stable order.
    create table(:api_key_events) do
      add :key_id, references(:api_keys, type: :binary_id, on_delete: :restrict), null: false
      add :action, :string, null: false
      # Text, not string: the actor is whatever the host supplies, and a string column
      # is capped at 255 characters on PostgreSQL.
      add :actor, :text, null: false
      add :details, :map, null: false
      add :inserted_at, :bigint, null: false
    end

    create index(:api_key_events, [:key_id, :id])
  end
end
