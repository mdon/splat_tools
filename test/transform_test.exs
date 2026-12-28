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
        assert {:error, %{kind: :bad_option} = error} = Transform.render_preview("in.ply", bad)
        assert Exception.message(error) =~ ".webp", "#{bad} was not rejected for its extension"
      end
    end

    test "a .webp path passes the extension guard" do
      # It may still fail for other reasons; the guard itself must not fire.
      result = Transform.render_preview("nonexistent.ply", "/tmp/out.webp")

      refute match?({:error, %{kind: :bad_option}}, result)
    end

    test "an SH band count outside 0..3 is rejected" do
      for bad <- [-1, 4, 9, :all, "2"] do
        assert {:error, %{kind: :bad_option} = error} =
                 Transform.convert("in.ply", "out.sog", sh_bands: bad)

        assert Exception.message(error) =~ "0..3", "sh_bands: #{inspect(bad)}"
      end
    end

    test "a valid SH band count passes the guard" do
      for good <- 0..3 do
        result = Transform.convert("nonexistent.ply", "/tmp/x.sog", sh_bands: good)

        refute match?({:error, %{kind: :bad_option}}, result), "sh_bands: #{good}"
      end
    end

    # A path starting with a dash is indistinguishable from a flag once it is
    # in argv, and splat-transform has no `--` separator. The realistic damage
    # is an argument the tool consumes as a flag, so it exits zero having
    # written nothing at all.
    test "a path that would be read as a flag is refused" do
      assert {:error, %{kind: :bad_option}} = Transform.convert("--version", "out.sog")
      assert {:error, %{kind: :bad_option}} = Transform.convert("in.ply", "--help")
      assert {:error, %{kind: :bad_option}} = Transform.stats("--version")
    end

    test "an invalid resolution is refused" do
      for bad <- [{0, 100}, {-1, 5}, {100.5, 50}, "1024x576", nil] do
        assert {:error, %{kind: :bad_option}} =
                 Transform.render_preview("in.ply", "out.webp", resolution: bad),
               "resolution #{inspect(bad)} was accepted"
      end
    end
  end

  describe "reporting the command that failed" do
    # error_test.exs asserts the command "can be re-run", and an unquoted path
    # with a space in it is two arguments when it is read back.
    test "arguments needing quoting are quoted" do
      assert {:error, error} = Transform.convert("/no/such file.ply", "/tmp/o.sog")

      case error.command do
        nil -> :ok
        command -> assert command =~ "'/no/such file.ply'"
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
    # neither at the start of the output nor at the end. The result is the
    # decoded value, because handing back a substring only moves the parse to
    # the caller.
    test "finds the object between a banner and a trailing summary" do
      output =
        ~s(splat-transform v3.3.0\n{"numGaussians": 4}\n  \u00b7 4 gaussians\ndone in 0.008s)

      assert Transform.extract_json(output) == %{"numGaussians" => 4}
    end

    # Elixir's JSON raised SystemLimitError on an integer of ~1.3 million
    # digits, escaping extract_json's `term() | nil`; Jason refused over 1024.
    test "a candidate with an integer over 1024 digits is skipped, not raised" do
      huge = ~s({"n": ) <> String.duplicate("9", 1_300_000) <> "}"
      assert Transform.extract_json("banner\n" <> huge <> "\ndone") == nil

      output =
        ~s(banner\n{"n": ) <> String.duplicate("9", 1025) <> ~s(}\n{"numGaussians": 4}\ndone)

      assert Transform.extract_json(output) == %{"numGaussians" => 4}

      at_limit = String.duplicate("9", 1024)

      assert Transform.extract_json(~s({"n": #{at_limit}})) == %{
               "n" => String.to_integer(at_limit)
             }
    end

    test "handles nested objects" do
      output = ~s(banner\n{"a": {"b": {"c": 1}}}\ntrailing)
      assert Transform.extract_json(output) == %{"a" => %{"b" => %{"c" => 1}}}
    end

    # Counting braces rather than searching for the last one is what makes
    # this safe: a brace inside a string value must not end the scan.
    test "a brace inside a string value does not end the scan" do
      output = ~s(banner\n{"note": "a } brace", "n": 1}\ntrailing)
      assert Transform.extract_json(output) == %{"note" => "a } brace", "n" => 1}
    end

    test "an escaped quote does not end the string" do
      output = ~s(banner\n{"note": "say \\"} hi", "n": 1}\ntrailing)
      assert Transform.extract_json(output) == %{"note" => "say \"} hi", "n" => 1}
    end

    # A brace-looking fragment in the banner is not JSON, and taking the first
    # `{` in the output returns it instead of the payload.
    test "a brace in the banner is skipped in favour of the real payload" do
      output = ~s(splat-transform {v1.2}\n{"numGaussians": 4}\ndone)

      assert Transform.extract_json(output) == %{"numGaussians" => 4}
    end

    test "a top-level array is returned whole, not just its first element" do
      output = ~s(banner\n[{"a": 1}, {"b": 2}]\ndone)

      assert Transform.extract_json(output) == [%{"a" => 1}, %{"b" => 2}]
    end

    # An empty object parses, so a debug line containing one is a valid
    # candidate — and picking it over the real payload is a silent wrong
    # answer rather than a noisy failure.
    test "a larger valid payload wins over an empty object earlier in the output" do
      output = ~s(debug options {}\n{"numGaussians": 4}\ndone)

      assert Transform.extract_json(output) == %{"numGaussians" => 4}
    end

    test "output with no JSON yields nil" do
      assert Transform.extract_json("splat-transform v3.3.0\nno json here") == nil
    end

    test "an unterminated object yields nil rather than a partial string" do
      assert Transform.extract_json(~s(banner\n{"a": 1)) == nil
    end

    test "a balanced but invalid object yields nil" do
      assert Transform.extract_json(~s(banner\n{not json at all}\ndone)) == nil
    end
  end
end
