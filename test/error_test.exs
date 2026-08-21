defmodule SplatTools.ErrorTest do
  use ExUnit.Case, async: true

  alias SplatTools.Error

  test "every kind has a readable description" do
    kinds = [
      :tool_missing,
      :not_a_splat,
      :invalid_ply,
      :conversion_failed,
      :timeout,
      :bad_output,
      :no_geometry
    ]

    for kind <- kinds do
      message = kind |> Error.new() |> Exception.message()
      assert is_binary(message) and message != "", "#{kind}"
    end
  end

  # Conversion failures are usually a missing tool or a rejected file rather
  # than a bug, so the message has to be reproducible by hand.
  test "the failing command is quoted so it can be re-run" do
    message =
      Error.new(:conversion_failed,
        command: "splat-transform in.ply out.sog",
        exit_status: 1,
        output: "banner\nline\nError: unsupported input"
      )
      |> Exception.message()

    assert message =~ "splat-transform in.ply out.sog"
    assert message =~ "unsupported input"
  end

  # The last lines are where a CLI puts its actual complaint; the rest is a
  # banner nobody needs in an exception.
  test "only the tail of a long output is quoted" do
    output = Enum.map_join(1..50, "\n", &"line #{&1}")
    message = Error.new(:conversion_failed, output: output) |> Exception.message()

    assert message =~ "line 50"
    refute message =~ "line 1\n"
  end

  test "absent fields are omitted rather than printed as nil" do
    message = Error.new(:tool_missing) |> Exception.message()

    refute message =~ "nil"
    assert message =~ "not installed"
  end

  test "empty output adds no quoted section" do
    # The kind description itself ends in "output:", so the assertion has to
    # target the quoted block rather than the word.
    message = Error.new(:bad_output, output: "   ") |> Exception.message()
    refute message =~ ~r/
\s+output:/
  end

  # The PLY reader already reports byte offsets and property names; replacing
  # that with "invalid file" would throw away the actionable part.
  test "a wrapped reader error keeps its message" do
    ply_error = Ply.Error.new(:truncated, offset: 900, element: "vertex", row: 12)
    error = Error.from_ply(ply_error)

    assert error.kind == :invalid_ply
    message = Exception.message(error)
    assert message =~ "vertex"
    assert message =~ "900"
  end

  test "errors can be raised" do
    assert_raise SplatTools.Error, fn -> raise Error.new(:tool_missing) end
  end
end
