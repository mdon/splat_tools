defmodule SplatTools.IntegrationTest do
  @moduledoc """
  Exercises the real `splat-transform` binary.

  Skipped when it is not installed, so a checkout without the Node toolchain
  still runs a green suite — but these are the tests that actually prove the
  wrapper, because a mocked subprocess only proves the mock.
  """

  use ExUnit.Case, async: false

  alias SplatTools.Transform

  @fixtures Path.expand("fixtures", __DIR__)

  setup_all do
    if Transform.available?() do
      :ok
    else
      {:ok, skip: true}
    end
  end

  setup context do
    if context[:skip], do: {:ok, skip: true}, else: :ok
  end

  defp fixture(name), do: Path.join(@fixtures, name)

  defp skip_without_tool do
    unless Transform.available?() do
      ExUnit.configuration()
      throw(:skip)
    end
  end

  describe "against the installed binary" do
    @tag :integration
    test "reports a version" do
      skip_without_tool()

      assert {:ok, version} = Transform.version()
      assert version =~ ~r/^\d+\.\d+\.\d+/
    catch
      :skip -> :ok
    end

    @tag :integration
    @tag :tmp_dir
    test "converts a splat to SOG", %{tmp_dir: tmp_dir} do
      skip_without_tool()

      output = Path.join(tmp_dir, "out.sog")
      assert {:ok, ^output} = Transform.convert(fixture("splat_sh0.ply"), output)
      assert File.stat!(output).size > 0
    catch
      :skip -> :ok
    end

    # The JSON payload sits between a version banner and a summary line, so it
    # is neither at the start of the output nor at the end. Taking everything
    # after the first brace pulls in the trailing text and fails to parse.
    @tag :integration
    test "parses statistics out of decorated output" do
      skip_without_tool()

      assert {:ok, stats} = Transform.stats(fixture("splat_sh0.ply"))
      assert stats["numGaussians"] == 4
      assert stats["gaussian"] == true
      assert stats["shBands"] == 0
    catch
      :skip -> :ok
    end

    @tag :integration
    @tag :tmp_dir
    test "prepare/3 produces an asset with everything worth persisting", %{tmp_dir: tmp_dir} do
      skip_without_tool()

      assert {:ok, asset} = SplatTools.prepare(fixture("splat_sh0.ply"), tmp_dir)

      assert asset.source_splat_count == 4
      assert asset.sh_bands == 0
      assert asset.nan_filtered
      assert File.exists?(asset.sog)
      assert asset.sog_bytes > 0
      assert asset.source_bytes > 0
      assert asset.preview == nil

      # The camera must actually point somewhere, since no splat format
      # carries a viewpoint and a viewer without one opens facing nothing.
      assert asset.camera.position != asset.camera.target
      assert asset.camera.fov > 0
    catch
      :skip -> :ok
    end

    @tag :integration
    @tag :tmp_dir
    test "a non-splat is rejected before the converter is invoked", %{tmp_dir: tmp_dir} do
      skip_without_tool()

      assert {:error, %{kind: :not_a_splat}} =
               SplatTools.prepare(fixture("ascii_cube.ply"), tmp_dir)

      # Nothing should have been written for a file that never converts.
      assert File.ls!(tmp_dir) == []
    catch
      :skip -> :ok
    end

    @tag :integration
    @tag :tmp_dir
    test "a failing conversion reports the command and the tool's own output", %{tmp_dir: tmp_dir} do
      skip_without_tool()

      missing = Path.join(tmp_dir, "does_not_exist.ply")

      assert {:error, error} = Transform.convert(missing, Path.join(tmp_dir, "out.sog"))
      assert error.kind in [:conversion_failed, :bad_output]

      message = Exception.message(error)
      assert message =~ "splat-transform"
    catch
      :skip -> :ok
    end

    @tag :integration
    @tag :tmp_dir
    test "dropping spherical harmonics still produces a valid file", %{tmp_dir: tmp_dir} do
      skip_without_tool()

      output = Path.join(tmp_dir, "lite.sog")
      assert {:ok, ^output} = Transform.convert(fixture("splat_sh0.ply"), output, sh_bands: 0)
      assert File.stat!(output).size > 0
    catch
      :skip -> :ok
    end
  end

  describe "options exercised against the real binary" do
    @tag :integration
    @tag :tmp_dir
    test "prepare/3 renders a preview when asked and a GPU is present", %{tmp_dir: tmp_dir} do
      skip_without_tool()

      # There is no CPU rasterisation path, so this legitimately fails on a
      # headless machine — the point is that it fails *cleanly* rather than
      # taking the whole conversion down with it.
      assert {:ok, asset} = SplatTools.prepare(fixture("splat_sh0.ply"), tmp_dir, preview: true)

      # A preview needs a GPU, so on a headless machine it legitimately fails —
      # and a failure no longer fails the conversion. Both outcomes are valid;
      # what must hold is that the .sog exists either way and that a missing
      # preview says why.
      assert File.exists?(asset.sog)

      if asset.preview do
        assert String.ends_with?(asset.preview, ".webp")
        assert File.exists?(asset.preview)
        refute asset.preview_error
      else
        assert asset.preview_error
        assert is_binary(Exception.message(asset.preview_error))
      end
    catch
      :skip -> :ok
    end

    # splat-transform refuses to clobber an existing file, so before outputs
    # were staged through a temporary sibling the second attempt at any job
    # failed permanently — an Oban retry could never succeed.
    @tag :integration
    @tag :tmp_dir
    test "converting twice to the same path succeeds", %{tmp_dir: tmp_dir} do
      skip_without_tool()

      output = Path.join(tmp_dir, "repeat.sog")

      assert {:ok, ^output} = Transform.convert(fixture("splat_sh0.ply"), output)
      assert {:ok, ^output} = Transform.convert(fixture("splat_sh0.ply"), output)
      assert File.stat!(output).size > 0
    catch
      :skip -> :ok
    end

    # A zero exit status is not proof that this invocation wrote anything: an
    # argument the tool reads as a flag makes it print something and exit
    # without touching its input, and a file already sitting at the
    # destination would be reported as a fresh result.
    @tag :integration
    @tag :tmp_dir
    test "a stale file at the destination is never passed off as new output", %{tmp_dir: tmp_dir} do
      skip_without_tool()

      output = Path.join(tmp_dir, "stale.sog")
      File.write!(output, "DATA FROM LAST WEEK")

      assert {:error, _} = Transform.convert("--version", output)
      assert File.read!(output) == "DATA FROM LAST WEEK"
    catch
      :skip -> :ok
    end

    # A failed conversion must not leave a partial file where the next run
    # will find it.
    @tag :integration
    @tag :tmp_dir
    test "a failed conversion leaves no output behind", %{tmp_dir: tmp_dir} do
      skip_without_tool()

      output = Path.join(tmp_dir, "doomed.sog")

      assert {:error, _} =
               Transform.convert(fixture("splat_sh0.ply"), output,
                 extra_args: ["--definitely-not-a-flag"]
               )

      assert File.ls!(tmp_dir) == []
    catch
      :skip -> :ok
    end

    @tag :integration
    @tag :tmp_dir
    test "a custom output name is honoured", %{tmp_dir: tmp_dir} do
      skip_without_tool()

      assert {:ok, asset} =
               SplatTools.prepare(fixture("splat_sh0.ply"), tmp_dir, name: "renamed")

      assert Path.basename(asset.sog) == "renamed.sog"
    catch
      :skip -> :ok
    end

    # `name: "../../elsewhere"` would otherwise write outside the directory
    # the caller named.
    @tag :integration
    @tag :tmp_dir
    test "a name that escapes the output directory is refused", %{tmp_dir: tmp_dir} do
      skip_without_tool()

      for bad <- ["../escaped", "sub/nested", "..", "/absolute"] do
        assert {:error, %{kind: :bad_option}} =
                 SplatTools.prepare(fixture("splat_sh0.ply"), Path.join(tmp_dir, "sub"),
                   name: bad
                 ),
               "#{bad} was accepted as a name"
      end
    catch
      :skip -> :ok
    end

    # These were accepted and silently discarded, so a caller asking for a
    # tighter trim or a wider lens got the defaults.
    @tag :integration
    @tag :tmp_dir
    test "camera options reach the camera", %{tmp_dir: tmp_dir} do
      skip_without_tool()

      assert {:ok, default} = SplatTools.prepare(fixture("splat_sh0.ply"), tmp_dir)

      assert {:ok, wide} =
               SplatTools.prepare(fixture("splat_sh0.ply"), Path.join(tmp_dir, "wide"), fov: 90.0)

      assert default.camera.fov == 50.0
      assert wide.camera.fov == 90.0
    catch
      :skip -> :ok
    end

    @tag :integration
    @tag :tmp_dir
    test "an invalid camera option is refused before conversion runs", %{tmp_dir: tmp_dir} do
      skip_without_tool()

      assert {:error, %{kind: :bad_option}} =
               SplatTools.prepare(fixture("splat_sh0.ply"), tmp_dir, percentile: 0.9)

      assert File.ls!(tmp_dir) == []
    catch
      :skip -> :ok
    end

    @tag :integration
    @tag :tmp_dir
    test "the output directory is created when absent", %{tmp_dir: tmp_dir} do
      skip_without_tool()

      nested = Path.join([tmp_dir, "a", "b", "c"])
      refute File.exists?(nested)

      assert {:ok, asset} = SplatTools.prepare(fixture("splat_sh0.ply"), nested)
      assert File.exists?(asset.sog)
    catch
      :skip -> :ok
    end

    @tag :integration
    @tag :tmp_dir
    test "extra_args reach the command", %{tmp_dir: tmp_dir} do
      skip_without_tool()

      # An unknown flag must surface the tool's own complaint rather than
      # being swallowed.
      assert {:error, error} =
               Transform.convert(fixture("splat_sh0.ply"), Path.join(tmp_dir, "x.sog"),
                 extra_args: ["--definitely-not-a-flag"]
               )

      assert error.kind in [:conversion_failed, :bad_output]
    catch
      :skip -> :ok
    end
  end
end
