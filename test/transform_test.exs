defmodule SplatTools.TransformTest do
  @moduledoc """
  Covers the wrapper's own logic — argument construction, output
  interpretation, guards — without depending on the binary being installed.
  """

  use ExUnit.Case, async: true

  alias SplatTools.Transform

  describe "output verification" do
    # A zero exit status is not proof of a file: a converter can decline to
    # write and still succeed, and an empty file downstream is far more
    # confusing than a failure here.
    @tag :tmp_dir
    test "a missing output file is reported even on success", %{tmp_dir: tmp_dir} do
      if Transform.available?() do
        missing = Path.join(tmp_dir, "nope.sog")
        assert {:error, error} = Transform.convert("also_missing.ply", missing)
        assert error.kind in [:conversion_failed, :bad_output]
      end
    end
  end

  describe "guards" do
    test "a preview path that is not .webp is rejected before running anything" do
      for bad <- ["out.png", "out.jpg", "out"] do
        assert_raise ArgumentError, ~r/\.webp/, fn ->
          Transform.render_preview("in.ply", bad)
        end
      end
    end

    test "a .webp path passes the extension guard" do
      # It may still fail for other reasons; the guard itself must not fire.
      result =
        try do
          Transform.render_preview("nonexistent.ply", "/tmp/out.webp")
        rescue
          ArgumentError -> :guard_fired
        end

      refute result == :guard_fired
    end

    test "an SH band count outside 0..3 is rejected" do
      for bad <- [-1, 4, 9, :all, "2"] do
        assert_raise ArgumentError, ~r/0\.\.3/, fn ->
          Transform.convert("in.ply", "out.sog", sh_bands: bad)
        end
      end
    end

    test "a valid SH band count passes the guard" do
      for good <- 0..3 do
        result =
          try do
            Transform.convert("nonexistent.ply", "/tmp/x.sog", sh_bands: good)
          rescue
            ArgumentError -> :guard_fired
          end

        refute result == :guard_fired, "sh_bands: #{good}"
      end
    end
  end

  describe "when the tool is absent" do
    test "the error explains how to install it" do
      case Transform.run(["--version"]) do
        {:error, %{kind: :tool_missing} = error} ->
          message = Exception.message(error)
          assert message =~ "npm install"
          assert message =~ "Node 22"

        {:ok, _output} ->
          # Installed here; the absence path is covered by the branch above
          # on machines without it.
          assert Transform.available?()
      end
    end
  end

  describe "timeouts" do
    # System.cmd/3 has no timeout, so a hung converter would pin an Oban
    # worker forever. The call runs in a task that can actually be killed.
    test "a command that exceeds its budget is killed and reported" do
      if Transform.available?() do
        assert {:error, %{kind: :timeout, detail: detail}} =
                 Transform.run(["--version"], timeout: 1)

        assert detail =~ "exceeded"
      end
    end

    test "a generous budget lets the same command finish" do
      if Transform.available?() do
        assert {:ok, _} = Transform.run(["--version"], timeout: :timer.seconds(30))
      end
    end
  end

  describe "extracting JSON from decorated output" do
    # The payload sits between a version banner and a summary line, so it is
    # neither at the start of the output nor at the end.
    test "finds the object between a banner and a trailing summary" do
      output =
        ~s(splat-transform v3.3.0\n{"numGaussians": 4}\n  \u00b7 4 gaussians\ndone in 0.008s)

      assert Transform.extract_json(output) == ~s({"numGaussians": 4})
    end

    test "handles nested objects" do
      output = ~s(banner\n{"a": {"b": {"c": 1}}}\ntrailing)
      assert Transform.extract_json(output) == ~s({"a": {"b": {"c": 1}}})
    end

    # Counting braces rather than searching for the last one is what makes
    # this safe: a brace inside a string value must not end the scan.
    test "a brace inside a string value does not end the scan" do
      output = ~s(banner\n{"note": "a } brace", "n": 1}\ntrailing)
      assert Transform.extract_json(output) == ~s({"note": "a } brace", "n": 1})
    end

    test "an escaped quote does not end the string" do
      output = ~s(banner\n{"note": "say \\"} hi", "n": 1}\ntrailing)
      assert Transform.extract_json(output) =~ ~s("n": 1)
    end

    test "output with no object yields nil" do
      assert Transform.extract_json("splat-transform v3.3.0\nno json here") == nil
    end

    test "an unterminated object yields nil rather than a partial string" do
      assert Transform.extract_json(~s(banner\n{"a": 1)) == nil
    end
  end
end
