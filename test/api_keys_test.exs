defmodule ApiKeysTest do
  use ExUnit.Case
  doctest ApiKeys

  test "greets the world" do
    assert ApiKeys.hello() == :world
  end
end
