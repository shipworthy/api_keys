defmodule ApiKeys.ExportRecord do
  @moduledoc false

  # The format of an export record, in one place: the plain map ApiKeys.export_key/3 answers
  # for a key, from which ApiKeys.import_key/2 on another instance makes a copy.
  # `ApiKeys.export_record/0` documents the fields for a host.
  #
  # The format is written down twice here, once by build/3 and once by parse/1. What holds
  # the two together is a test: a record that export_key/3 answered, taken through JSON, is
  # imported.

  alias ApiKeys.Schema.Key
  alias ApiKeys.Text

  # The version of the record's format: which fields a record has and what they mean. It is
  # not the version of the key, of the package or of the database. It changes only when the
  # format changes in a way an older reader of records would misread.
  @format_version 1

  # The most code points export notes may have. They are copied into an event on each side,
  # and an event should stay small. The same cap as the reason given to ApiKeys.retire/3.
  @notes_max 5_000

  # The largest value a signed 64-bit integer holds. The expires_at column is that wide.
  @max_int64 9_223_372_036_854_775_807

  @typedoc """
  The fields of a record that `parse/1` has checked, under atom keys. The version is left
  out: a record that was parsed has the one version there is.
  """
  @type fields :: %{
          prefix: String.t(),
          source_id: Ecto.UUID.t(),
          name: String.t(),
          description: String.t(),
          secret_hint: String.t(),
          secret_hash: String.t(),
          expires_at: pos_integer() | nil,
          export_notes: String.t()
        }

  @doc """
  Whether `notes` may be given to `ApiKeys.export_key/3`: a string of valid UTF-8, with no NUL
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

  @doc """
  Checks a record handed to `ApiKeys.import_key/2`, and answers its fields.

  A record comes from outside the instance, through whatever carried it, so nothing in it
  is trusted. Nothing is read from the database here. The answers, at the first that
  applies:

  - `{:error, :invalid_record}` for anything that is not a map, and for a map with no
    `"format_version"`. A struct is a map with no such key, and a record with atom keys is
    another
  - `{:error, :unknown_format_version}` for a version other than the integer `1`. The match
    is strict, so `1.0` and `"1"` are other versions. A record of another version is not
    looked at further: its fields may mean something else
  - `{:error, :invalid_record}` for a field that is missing, a field that is not one of the
    nine, or a value that `ApiKeys.export_key/3` would not have written

  There is one answer for every bad field, because a record that `export_key/3` wrote passes
  them all: a failure means the record was damaged or changed on the way.
  """
  @spec parse(term()) :: {:ok, fields()} | {:error, :invalid_record | :unknown_format_version}
  def parse(%{"format_version" => @format_version} = record), do: fields(record)
  def parse(%{"format_version" => _other}), do: {:error, :unknown_format_version}
  def parse(_other), do: {:error, :invalid_record}

  # The nine keys and no others: the eight matched here and the version, which parse/1 has
  # matched, in a map of nine.
  defp fields(
         %{
           "prefix" => prefix,
           "source_id" => source_id,
           "name" => name,
           "description" => description,
           "secret_hint" => hint,
           "secret_hash" => hash,
           "expires_at" => expires_at,
           "export_notes" => notes
         } = record
       )
       when map_size(record) == 9 do
    if prefix?(prefix) and source_id?(source_id) and name_and_description?(name, description) and
         hint?(hint) and hash?(hash) and expires_at?(expires_at) and notes_valid?(notes) do
      {:ok,
       %{
         prefix: prefix,
         source_id: source_id,
         name: name,
         description: description,
         secret_hint: hint,
         secret_hash: hash,
         expires_at: expires_at,
         export_notes: notes
       }}
    else
      {:error, :invalid_record}
    end
  end

  defp fields(_record), do: {:error, :invalid_record}

  # Whether it is the prefix of the importing instance is for ApiKeys.import_key/2 to say. It
  # is not stored.
  defp prefix?(prefix), do: is_binary(prefix) and prefix != ""

  # A UUID in the form build/3 writes it: lower case, with hyphens. Ecto.UUID.cast/1 also
  # takes the same id in upper case, and any 16 bytes as a raw UUID, and answers each in
  # that one form. So the id is in the form only if the cast gives it back unchanged. The
  # id is copied into an event and never looked up.
  defp source_id?(source_id), do: Ecto.UUID.cast(source_id) == {:ok, source_id}

  # The rules ApiKeys.create/4 has for the two, from the same changeset. The changeset
  # trims the name before it checks it, so a name that is valid may still not be the name
  # that would be stored. The record must hold the name as stored: one that differs from
  # its trimmed self was not written by build/3.
  defp name_and_description?(name, description) do
    changeset = Key.changeset(%Key{}, name, description)

    changeset.valid? and Ecto.Changeset.fetch_change(changeset, :name) == {:ok, name}
  end

  # The hint and the hash are checked for their shape, for correctness and not for safety.
  # A hash of the wrong shape can never match what ApiKeys.verify/1 computes, so it lets no
  # one in. Left unchecked, a hash in upper case, or with a newline after it, would be
  # stored and answered as a key that never verifies, and the same hash in another case
  # would get past the unique index.
  #
  # The pattern is the whole check, and is anchored with \A and \z. `$` would also match
  # before a newline that ends the string. There is no check of the size in front of it:
  # that would refuse the newline before the pattern was asked, and a test could no longer
  # tell \z from $.
  defp hint?(hint), do: is_binary(hint) and hint =~ ~r/\A[0-9a-f]{4}\z/

  defp hash?(hash), do: is_binary(hash) and hash =~ ~r/\A[0-9a-f]{64}\z/

  # The time the key ends, in epoch seconds, or nil for a key that never expires. Whether
  # it has passed is for ApiKeys.import_key/2 to say, which has the clock. A float is not an
  # integer, so a time that JSON carried as 1830000000.0 is refused.
  defp expires_at?(nil), do: true

  defp expires_at?(expires_at) do
    is_integer(expires_at) and expires_at > 0 and expires_at <= @max_int64
  end
end
