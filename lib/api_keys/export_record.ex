defmodule ApiKeys.ExportRecord do
  @moduledoc false

  # The format of an export record, in one place: the plain map ApiKeys.export/3 answers
  # for a key, from which another instance makes a copy. `ApiKeys.export_record/0` documents
  # the fields for a host.

  alias ApiKeys.Schema.Key
  alias ApiKeys.Text

  # The version of the record's format: which fields a record has and what they mean. It is
  # not the version of the key, of the package or of the database. It changes only when the
  # format changes in a way an older reader of records would misread.
  @format_version 1

  # The most code points export notes may have. They are copied into an event on each side,
  # and an event should stay small. The same cap as the reason given to ApiKeys.retire/3.
  @notes_max 5_000

  @doc """
  Whether `notes` may be given to `ApiKeys.export/3`: a string of valid UTF-8, with no NUL
  byte and at most 5,000 code points. They are counted as given, not trimmed, and empty
  notes are valid.

  One function for the notes wherever they are checked, so that the rule cannot differ
  between the place that writes a record and a place that reads one.
  """
  @spec notes_valid?(term()) :: boolean()
  def notes_valid?(notes), do: Text.valid?(notes, @notes_max)

  @doc """
  The export record of `key`, for the configured `prefix` and the `notes` given.

  `key` is the row as stored, so the record holds the key's hash. That is the point of it,
  and the one way a hash leaves the package. The id is the key's id as stored, which is a
  UUID in lower case with hyphens.
  """
  @spec build(Key.t(), String.t(), String.t()) :: ApiKeys.export_record()
  def build(%Key{} = key, prefix, notes) do
    %{
      "format_version" => @format_version,
      "prefix" => prefix,
      "source_id" => key.id,
      "name" => key.name,
      "description" => key.description,
      "secret_hint" => key.secret_hint,
      "secret_hash" => key.secret_hash,
      "expires_at" => key.expires_at,
      "export_notes" => notes
    }
  end
end
