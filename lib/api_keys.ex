defmodule ApiKeys do
  @moduledoc """
  Manages API keys for machine senders: key generation, hashing, state transitions and the
  audit trail.

  The package keeps its keys in its own database, in the tables `api_keys` and
  `api_key_events`, and migrates that database when it starts.
  """
end
