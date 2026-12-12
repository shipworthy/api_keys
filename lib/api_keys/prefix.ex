defmodule ApiKeys.Prefix do
  @moduledoc false

  # The fixed string every secret starts with: one setting for the whole deployment,
  # `config :api_keys, prefix: "ak_"`.
  #
  # It is read on every call, not compiled in, so a host can set it in config/runtime.exs.

  @default "ak_"

  @doc """
  Returns the configured prefix, or `"ak_"` when none is set.

  Raises an `ArgumentError` for a prefix that is empty or not a string. An empty prefix would
  make every string look like a key, and `ApiKeys.verify/1` could no longer answer `:unknown`
  without a database read.
  """
  @spec fetch!() :: String.t()
  def fetch! do
    case Application.get_env(:api_keys, :prefix, @default) do
      prefix when is_binary(prefix) and prefix != "" ->
        prefix

      other ->
        raise ArgumentError,
              "the :prefix setting of :api_keys must be a non-empty string, got: " <>
                inspect(other)
    end
  end
end
