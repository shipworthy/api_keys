defmodule ApiKeys.Text do
  @moduledoc false

  # The check for free text that an admin types and that has a cap: the reason given to
  # ApiKeys.retire/3 and a key's description. One function for both, so the two cannot drift
  # apart.

  @doc """
  Whether `text` is a string of valid UTF-8, with no NUL byte and at most `max` code points.

  The text is counted as given, not trimmed, and an empty one is valid. Anything that is not
  a string is not valid, and nothing is raised for it.

  The byte size is checked first. A code point is at most 4 bytes in UTF-8, so a text over 4
  times the cap in bytes is over the cap in code points, or is not valid UTF-8, and is
  refused either way without being counted. Counting builds a list with an element per code
  point, which for a text of several megabytes would be large, only to refuse it.
  """
  @spec valid?(term(), pos_integer()) :: boolean()
  def valid?(text, max) do
    is_binary(text) and byte_size(text) <= 4 * max and String.valid?(text) and
      not String.contains?(text, <<0>>) and length(String.codepoints(text)) <= max
  end
end
