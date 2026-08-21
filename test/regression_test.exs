defmodule SplatTools.RegressionTest do
  @moduledoc """
  One test per defect found in external review.

  These are the cases that were wrong once. Each names the wrong behaviour as
  well as the right one, because a test that only asserts the fix reads as
  arbitrary the next time someone is tempted to simplify it.
  """

  use ExUnit.Case, async: true

  alias SplatTools.{Camera, Inspect, Transform}

  defp floats(values), do: for(v <- values, into: <<>>, do: <<v::little-float-32>>)

  @nan <<0x00, 0x00, 0xC0, 0x7F>>
  @infinity <<0x00, 0x00, 0x80, 0x7F>>

  describe "the admission gate" do
    # splat_properties?/1 counted properties by prefix, so three columns
    # beginning with "scale_" satisfied the scale requirement whatever they
    # were actually called.
    test "properties that merely share a prefix are not a splat" do
      header = """
      ply
      format binary_little_endian 1.0
      element vertex 1
      property float x
      property float y
      property float z
      property float opacity
      property float scale_cat
      property float scale_dog
      property float scale_eel
      property float rot_a
      property float rot_b
      property float rot_c
      property float rot_d
      property float f_dc_red
      property float f_dc_green
      property float f_dc_blue
      end_header
      """

      body = floats(List.duplicate(1.0, 14))

      assert {:ok, info} = Inspect.run({:binary, header <> body})
      refute info.kind == :splat
    end

    test "the exactly-named properties are a splat" do
      assert {:ok, %{kind: :splat}} = Inspect.run(fixture("splat_sh0.ply"))
    end

    # Positions are read back as packed float32. A float64 file was admitted
    # and then chopped into float32 pairs, producing bounds that were wrong
    # without looking wrong.
    test "float64 positions are not admitted as a splat" do
      header = """
      ply
      format binary_little_endian 1.0
      element vertex 1
      property double x
      property double y
      property double z
      property float opacity
      property float scale_0
      property float scale_1
      property float scale_2
      property float rot_0
      property float rot_1
      property float rot_2
      property float rot_3
      property float f_dc_0
      property float f_dc_1
      property float f_dc_2
      end_header
      """

      body =
        <<1.0::little-float-64, 2.0::little-float-64, 3.0::little-float-64>> <>
          floats(List.duplicate(1.0, 11))

      assert {:ok, info} = Inspect.run({:binary, header <> body})
      refute info.kind == :splat
    end
  end

  describe "non-finite filtering" do
    # Filtering each axis independently disagreed with --filter-nan, which
    # drops whole splats. A row of {NaN, 1.0e9, 0.0} contributed its enormous
    # y to the bounds while being absent from the converted file, so the
    # camera framed geometry that was not there.
    test "a non-finite coordinate drops its whole row" do
      columns = %{
        "x" => floats([1.0]) <> @nan <> floats([3.0]),
        "y" => floats([1.0]) <> floats([1.0e9]) <> floats([3.0]),
        "z" => floats([1.0]) <> floats([0.0]) <> floats([3.0])
      }

      assert {:ok, bounds} = Camera.bounds(columns, percentile: 0.0)

      assert bounds.x == {1.0, 3.0}
      assert bounds.y == {1.0, 3.0}, "the dropped row's y still reached the bounds"
    end

    test "infinities are dropped as well as NaN" do
      columns = %{
        "x" => floats([1.0]) <> @infinity,
        "y" => floats([1.0]) <> floats([500.0]),
        "z" => floats([1.0]) <> floats([500.0])
      }

      assert {:ok, bounds} = Camera.bounds(columns, percentile: 0.0)
      assert bounds.y == {1.0, 1.0}
    end

    test "a file where no row is fully finite is reported, not silently empty" do
      columns = %{"x" => @nan, "y" => floats([1.0]), "z" => floats([1.0])}

      assert {:error, %{kind: :no_geometry}} = Camera.bounds(columns)
    end

    # A column whose size is not a multiple of four dropped its trailing bytes
    # and reported success, which means the caller was handed something other
    # than what it asked for and never found out.
    test "a column that is not a whole number of float32 values is reported" do
      columns = %{
        "x" => floats([1.0]) <> <<0>>,
        "y" => floats([1.0]),
        "z" => floats([1.0])
      }

      assert {:error, %{kind: :no_geometry, detail: detail}} = Camera.bounds(columns)
      assert detail =~ "float32"
    end

    test "columns of different lengths are reported" do
      columns = %{
        "x" => floats([1.0, 2.0]),
        "y" => floats([1.0]),
        "z" => floats([1.0])
      }

      assert {:error, %{kind: :no_geometry, detail: detail}} = Camera.bounds(columns)
      assert detail =~ "differ in length"
    end
  end

  describe "framing geometry" do
    # The limiting ray is tangent to the bounding sphere, so d = r/sin(θ).
    # Solving with tan gives a distance shorter than the sphere's own tangent
    # line, which clips the scene — hidden by the default margin, obvious at
    # margin: 0.0 or a wide field of view.
    test "the framing distance uses the tangent-ray solution, not tan" do
      radius = :math.sqrt(3.0) / 2
      bounds = %{x: {-0.5, 0.5}, y: {-0.5, 0.5}, z: {-0.5, 0.5}}

      assert {:ok, camera} = Camera.from_bounds(bounds, margin: 0.0, elevation: 0.0, fov: 90.0)

      half_fov = 90.0 * :math.pi() / 360.0
      {x, y, z} = camera.position
      distance = :math.sqrt(x * x + y * y + z * z)

      assert distance >= radius / :math.sin(half_fov)
      assert distance > radius / :math.tan(half_fov)
    end

    # An inverted percentile returned a low above its high and reported
    # success; a negative one returned nil and raised several frames later.
    test "a percentile at or beyond 0.5 cannot invert the bounds" do
      columns = %{
        "x" => floats(Enum.map(1..100, &(&1 * 1.0))),
        "y" => floats(Enum.map(1..100, &(&1 * 1.0))),
        "z" => floats(Enum.map(1..100, &(&1 * 1.0)))
      }

      assert {:error, %{kind: :bad_option}} = Camera.bounds(columns, percentile: 0.6)

      assert {:ok, bounds} = Camera.bounds(columns, percentile: 0.49)
      {low, high} = bounds.x
      assert low <= high
    end

    test "a negative percentile is refused rather than yielding a nil bound" do
      columns = %{"x" => floats([1.0]), "y" => floats([1.0]), "z" => floats([1.0])}

      assert {:error, %{kind: :bad_option}} = Camera.bounds(columns, percentile: -0.5)
    end

    # fov: 0.0 divided by zero; fov: 200.0 placed the camera inside the scene,
    # both without complaint.
    test "a degenerate field of view is refused rather than dividing by zero" do
      bounds = %{x: {-1.0, 1.0}, y: {-1.0, 1.0}, z: {-1.0, 1.0}}

      assert {:error, %{kind: :bad_option}} = Camera.from_bounds(bounds, fov: 0.0)
      assert {:error, %{kind: :bad_option}} = Camera.from_bounds(bounds, fov: 200.0)
    end
  end

  describe "reporting the command" do
    # error_test.exs claims the failing command can be re-run. An unquoted
    # path containing a space is two arguments when it is read back.
    test "a path with a space is quoted" do
      assert {:error, error} = Transform.convert("/no/such file.ply", "/tmp/out.sog")

      case error.command do
        nil -> :ok
        command -> assert command =~ "'/no/such file.ply'"
      end
    end
  end

  describe "extracting JSON" do
    # Taking the first `{` in the output found the banner's decoration rather
    # than the payload.
    test "a brace-shaped fragment in the banner is not mistaken for the payload" do
      assert Transform.extract_json(~s(splat-transform {v1.2}\n{"n": 4}\ndone)) == %{"n" => 4}
    end

    test "an empty object earlier in the output does not win" do
      assert Transform.extract_json(~s(options {}\n{"n": 4}\ndone)) == %{"n" => 4}
    end
  end

  # Defects the FIRST fix round introduced. Fixing a review's findings creates
  # its own bugs, which is the argument for reviewing again afterwards.
  describe "second-pass regressions" do
    @describetag :integration

    setup do
      unless SplatTools.Transform.available?(), do: raise("splat-transform not installed")
      :ok
    end

    # Path.extname/1 sees only the LAST extension, so "out.compressed.ply"
    # staged as "out.compressed.tmp-N.ply" — which splat-transform reads as a
    # plain .ply. Zero exit status, a file at the right path, and no
    # compression: the only silent one of the lot.
    @tag :tmp_dir
    test "a multi-part output name keeps its format", %{tmp_dir: tmp_dir} do
      output = Path.join(tmp_dir, "out.compressed.ply")

      assert {:ok, ^output} = SplatTools.Transform.convert(fixture("splat_sh0.ply"), output)

      header = output |> File.read!() |> binary_part(0, 200)

      assert header =~ "element chunk",
             "the file is a plain PLY — the compressed format was silently lost"
    end

    # meta.json is a format chosen by the whole filename, and it writes .webp
    # files beside itself. Staging by rename could neither name it correctly
    # nor collect the sidecars.
    @tag :tmp_dir
    test "a multi-file output brings its sidecars with it", %{tmp_dir: tmp_dir} do
      output = Path.join(tmp_dir, "meta.json")

      assert {:ok, ^output} = SplatTools.Transform.convert(fixture("splat_sh0.ply"), output)

      written = File.ls!(tmp_dir)

      assert "meta.json" in written
      assert Enum.any?(written, &String.ends_with?(&1, ".webp"))
      refute Enum.any?(written, &String.starts_with?(&1, ".splat_tools-"))
    end

    @tag :tmp_dir
    test "no staging directory is left behind on failure", %{tmp_dir: tmp_dir} do
      assert {:error, _} =
               SplatTools.Transform.convert(fixture("splat_sh0.ply"), Path.join(tmp_dir, "x.sog"),
                 extra_args: ["--definitely-not-a-flag"]
               )

      assert File.ls!(tmp_dir) == []
    end

    # Staging made convert overwrite the destination, and prepare/3 then
    # deleted the .sog when the preview failed — so a deliverable that existed
    # before the call was replaced and then removed.
    @tag :tmp_dir
    test "a failed preview does not destroy the converted file", %{tmp_dir: tmp_dir} do
      # A directory where the preview wants to write is a deterministic
      # failure, which beats relying on whether this machine has a GPU.
      File.mkdir_p!(Path.join(tmp_dir, "splat_sh0.webp"))

      assert {:ok, asset} = SplatTools.prepare(fixture("splat_sh0.ply"), tmp_dir, preview: true)

      assert asset.preview == nil
      assert asset.preview_error

      # The conversion is what the caller asked for, and it succeeded.
      assert File.exists?(asset.sog)
      assert File.stat!(asset.sog).size > 0
    end

    # -H caps the bands rather than setting them, and this is the number the
    # docs tell the caller to persist.
    @tag :tmp_dir
    test "sh_bands reports what the file has, not what was asked for", %{tmp_dir: tmp_dir} do
      assert {:ok, asset} =
               SplatTools.prepare(fixture("splat_sh0.ply"), tmp_dir, sh_bands: 3)

      assert asset.sh_bands == 0, "reported the requested cap rather than the actual bands"
    end
  end

  describe "second-pass regressions without the tool" do
    # candidate_spans/1 ran a fresh balanced walk from every { and [, and an
    # unmatched opener scanned to end of output each time. A 1.1 MB log with a
    # stray brace on 5% of its lines took 5.6 seconds.
    test "extracting JSON from a large log with stray braces stays fast" do
      log =
        1..10_000
        |> Enum.map_join(fn i -> "line #{i} { stray\n" end)
        |> Kernel.<>(~s({"numGaussians": 4}\ndone))

      {microseconds, result} = :timer.tc(fn -> Transform.extract_json(log) end)

      assert result == %{"numGaussians" => 4}

      assert microseconds < 500_000,
             "took #{div(microseconds, 1000)}ms on #{byte_size(log)} bytes"
    end

    test "a payload after an unmatched opener is still found" do
      assert Transform.extract_json(~s({ oops\n{"n": 4}\ndone)) == %{"n" => 4}
    end

    # The timeout reported the time *remaining* when it fired — always about
    # zero — rather than the budget that was exceeded.
    test "a timeout names the budget it exceeded" do
      Application.put_env(:splat_tools, :executable, "/bin/sh")
      on_exit(fn -> Application.delete_env(:splat_tools, :executable) end)

      assert {:error, error} = Transform.run(["-c", "sleep 5"], timeout: 1200)
      assert error.detail =~ "exceeded 1s"
      refute error.detail =~ "exceeded 0s"
    end

    # A converter that printed for a long time before failing attached every
    # byte to the error: `yes` under a 300ms timeout produced 64 MB.
    test "a chatty failure does not retain unbounded output" do
      Application.put_env(:splat_tools, :executable, "/bin/sh")
      on_exit(fn -> Application.delete_env(:splat_tools, :executable) end)

      assert {:error, error} = Transform.run(["-c", "yes"], timeout: 400)
      assert byte_size(error.output) <= 128 * 1024
      assert is_binary(Exception.message(error))
    end

    # Closing a port does not discard messages it has already delivered. Left
    # in place they surface as unexpected handle_info callbacks in whatever
    # GenServer or Oban worker made the call.
    test "a timeout leaves no port messages in the caller's mailbox" do
      Application.put_env(:splat_tools, :executable, "/bin/sh")
      on_exit(fn -> Application.delete_env(:splat_tools, :executable) end)

      task =
        Task.async(fn ->
          {:error, _} = Transform.run(["-c", "yes"], timeout: 300)
          Process.sleep(150)
          {:messages, messages} = Process.info(self(), :messages)
          messages
        end)

      assert Task.await(task, 10_000) == []
    end

    # A port links to whoever opened it, so a trapping caller receives an EXIT
    # instead of dying. With no clause for it the loop sat there until the
    # deadline and reported a timeout that never happened.
    test "a trapping caller is not killed by the port" do
      Application.put_env(:splat_tools, :executable, "/bin/sh")
      on_exit(fn -> Application.delete_env(:splat_tools, :executable) end)

      parent = self()

      pid =
        spawn(fn ->
          Process.flag(:trap_exit, true)
          send(parent, {:done, Transform.run(["-c", "sleep 0.1; exit 3"], timeout: 5_000)})
        end)

      assert_receive {:done, {:error, %{kind: :conversion_failed}}}, 10_000
      refute Process.alive?(pid)
    end

    # Every other invalid option returns an error tuple. The first attempt at
    # this only relabelled the exception — a caller still could not handle it
    # the way it handles every other bad option, which is the whole point.
    test "a malformed camera is rejected with an error tuple, not an exception" do
      for bad <- [%{nonsense: true}, %{position: [1, 2, 3], target: [0, 0, 0]}, "camera", 42] do
        assert {:error, %{kind: :bad_option} = error} =
                 Transform.render_preview("in.ply", "out.webp", camera: bad)

        assert Exception.message(error) =~ ":position and :target",
               "camera #{inspect(bad)} was not rejected clearly"
      end
    end
  end

  # Defects the SECOND fix round introduced, or claimed to fix and did not.
  # Found by the review round covering the previously-unreviewed promote
  # rewrite, live in published 0.1.0 and 0.1.1.
  describe "the failing file in a promotion" do
    setup do
      dir = Path.join(System.tmp_dir!(), "fp#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)

      on_exit(fn ->
        # Anything left immutable would make rm_rf fail silently.
        System.cmd("sh", [
          "-c",
          "find #{dir} -flags +uchg -exec chflags nouchg {} + 2>/dev/null; true"
        ])

        File.rm_rf!(dir)
        Application.delete_env(:splat_tools, :executable)
      end)

      {:ok, dir: dir}
    end

    # A fake converter that writes its outputs and then makes one of its OWN
    # staged files immutable, so the stash of the target succeeds and the
    # forward rename then fails — the shape whose rollback forgot the failing
    # name: its original sat in staging's backup folder and the rm_rf
    # destroyed it. A failed conversion that silently REMOVED a pre-existing
    # destination file.
    test "a failed forward rename does not destroy the file's original", %{dir: dir} do
      File.write!(Path.join(dir, "meta.json"), "META-ORIGINAL")
      File.write!(Path.join(dir, "side.webp"), "SIDE-ORIGINAL")
      input = Path.join(dir, "in.ply")
      File.write!(input, "x")

      fake = Path.join(dir, "fake-converter")

      File.write!(fake, """
      #!/bin/sh
      for last; do :; done
      staging_dir=$(dirname "$last")
      echo new-meta > "$last"
      echo new-side > "$staging_dir/side.webp"
      chflags uchg "$staging_dir/side.webp"
      exit 0
      """)

      File.chmod!(fake, 0o755)
      Application.put_env(:splat_tools, :executable, fake)

      assert {:error, %{kind: :bad_output}} =
               Transform.convert(input, Path.join(dir, "meta.json"))

      assert File.read!(Path.join(dir, "meta.json")) == "META-ORIGINAL"

      assert File.exists?(Path.join(dir, "side.webp")),
             "the failing file's original was destroyed by the rollback"

      assert File.read!(Path.join(dir, "side.webp")) == "SIDE-ORIGINAL"
    end

    # File.exists? follows symlinks, so a dangling link at a destination name
    # was "absent" — never stashed, unrestorable. stash and undo now rename
    # unconditionally, which operates on the link itself.
    test "a dangling symlink at the destination survives a rollback", %{dir: dir} do
      # Role assignment matters, and the first version of this test got it
      # backwards: APFS lists side.webp before meta.json, so making the SIDE
      # file the immutable one failed the batch before the symlinked name was
      # ever touched — and the test passed with the File.exists? guards
      # reverted, pinning nothing. The immutable file must be the one that
      # sorts LAST on this filesystem, so the symlinked name is stashed (and
      # must be restored) before the failure lands.
      File.ln_s!("does-not-exist-target", Path.join(dir, "side.webp"))
      input = Path.join(dir, "in.ply")
      File.write!(input, "x")

      fake = Path.join(dir, "fake-converter")

      File.write!(fake, """
      #!/bin/sh
      for last; do :; done
      staging_dir=$(dirname "$last")
      echo new-meta > "$last"
      echo new-side > "$staging_dir/side.webp"
      chflags uchg "$last"
      exit 0
      """)

      File.chmod!(fake, 0o755)
      Application.put_env(:splat_tools, :executable, fake)

      assert {:error, _} = Transform.convert(input, Path.join(dir, "meta.json"))

      # The dangling link was stashed, then put back when the batch rolled
      # back — judged with lstat, since exists? is exactly the wrong question
      # for a dangling link.
      assert {:ok, %{type: :symlink}} = File.lstat(Path.join(dir, "side.webp"))
      assert File.read_link!(Path.join(dir, "side.webp")) == "does-not-exist-target"
    end
  end

  # Outstanding from an earlier round, found live in the published 0.1.0.
  describe "a configured executable that is not executable" do
    setup do
      dir = Path.join(System.tmp_dir!(), "exe#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      on_exit(fn -> Application.delete_env(:splat_tools, :executable) end)
      {:ok, dir: dir}
    end

    # File.regular? says yes to a file whose executable bit is gone — which
    # happens to anything that has been through a zip, or copied by a tool
    # that does not preserve modes. available?/0 then reported the tool as
    # ready and every call raised :eacces out of a function whose spec
    # promises an error tuple.
    test "is not reported as available", %{dir: dir} do
      tool = Path.join(dir, "splat-transform")
      File.write!(tool, "#!/bin/sh\necho hi\n")
      File.chmod!(tool, 0o644)

      Application.put_env(:splat_tools, :executable, tool)

      refute Transform.available?()
    end

    test "produces an error tuple rather than raising", %{dir: dir} do
      tool = Path.join(dir, "splat-transform")
      File.write!(tool, "#!/bin/sh\necho hi\n")
      File.chmod!(tool, 0o644)

      Application.put_env(:splat_tools, :executable, tool)

      assert {:error, %{kind: :tool_missing}} = Transform.run(["--version"])
      assert {:error, %{kind: :tool_missing}} = Transform.version()
    end

    # The documented value for :executable is "./node_modules/.bin/
    # splat-transform", which npm creates as a **symlink**. File.stat/1
    # follows links and File.lstat/1 does not, so a later "hardening" to
    # lstat would leave this suite green while breaking the one use case the
    # option exists for.
    test "an npm-style bin symlink resolves", %{dir: dir} do
      real = Path.join(dir, "cli.js")
      File.write!(real, "#!/bin/sh\necho 'v9.9.9'\n")
      File.chmod!(real, 0o755)

      bin = Path.join(dir, "splat-transform")
      File.ln_s!(real, bin)

      Application.put_env(:splat_tools, :executable, bin)

      assert Transform.available?()
      assert {:ok, "9.9.9"} = Transform.version()
    end

    test "a symlink to a non-executable target is refused", %{dir: dir} do
      real = Path.join(dir, "cli.js")
      File.write!(real, "#!/bin/sh\necho hi\n")
      File.chmod!(real, 0o644)

      bin = Path.join(dir, "splat-transform")
      File.ln_s!(real, bin)

      Application.put_env(:splat_tools, :executable, bin)

      refute Transform.available?()
    end

    test "the error says to chmod, not to reinstall", %{dir: dir} do
      tool = Path.join(dir, "splat-transform")
      File.write!(tool, "#!/bin/sh\necho hi\n")
      File.chmod!(tool, 0o644)

      Application.put_env(:splat_tools, :executable, tool)

      assert {:error, error} = Transform.version()
      message = Exception.message(error)

      assert message =~ "chmod +x"
      refute message =~ "npm install"
    end

    test "a nil executable is an error, not a FunctionClauseError" do
      Application.put_env(:splat_tools, :executable, nil)

      refute Transform.available?()
      assert {:error, %{kind: :tool_missing}} = Transform.version()
    end

    test "an executable one still works", %{dir: dir} do
      tool = Path.join(dir, "splat-transform")
      File.write!(tool, "#!/bin/sh\necho 'v9.9.9'\n")
      File.chmod!(tool, 0o755)

      Application.put_env(:splat_tools, :executable, tool)

      assert Transform.available?()
      assert {:ok, "9.9.9"} = Transform.version()
    end
  end

  describe "third-pass regressions" do
    setup do
      Application.put_env(:splat_tools, :executable, "/bin/sh")
      on_exit(fn -> Application.delete_env(:splat_tools, :executable) end)
      :ok
    end

    # The accumulator is newest-first, so flattening it without reversing gave
    # the output in reverse block order and taking a suffix kept the OLDEST
    # bytes — discarding the converter's actual complaint, which is the only
    # reason the output is attached to the error at all.
    test "the retained output is the tail, where the error is" do
      script =
        "for i in $(seq 1 40000); do echo \"padding $i aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"; done; " <>
          "echo 'REAL_ERROR: corrupt at row 4211'; exit 1"

      assert {:error, error} = Transform.run(["-c", script], timeout: 60_000)

      assert error.output =~ "REAL_ERROR", "the error message was trimmed away"
      assert error.output =~ "padding 39999", "the retained bytes are not the most recent"
      assert byte_size(error.output) <= 192 * 1024
    end

    # A port links to its owner, so a caller that traps exits — which a
    # GenServer and an Oban worker both do — receives {:EXIT, port, :normal}
    # after an ordinary SUCCESS. Draining only the timeout path covered the
    # one case that cannot happen.
    test "a trapping caller's mailbox is empty after a successful run" do
      parent = self()

      spawn(fn ->
        Process.flag(:trap_exit, true)
        {:ok, _} = Transform.run(["-c", "echo hi"], timeout: 5_000)
        Process.sleep(200)
        {:messages, messages} = Process.info(self(), :messages)
        send(parent, {:mailbox, messages})
      end)

      assert_receive {:mailbox, []}, 10_000
    end

    test "a trapping caller's mailbox is empty after a failure" do
      parent = self()

      spawn(fn ->
        Process.flag(:trap_exit, true)
        {:error, _} = Transform.run(["-c", "exit 3"], timeout: 5_000)
        Process.sleep(200)
        {:messages, messages} = Process.info(self(), :messages)
        send(parent, {:mailbox, messages})
      end)

      assert_receive {:mailbox, []}, 10_000
    end

    # div(400, 1000) is 0, so every sub-second budget reported "exceeded 0s".
    test "a sub-second timeout names the budget in milliseconds" do
      assert {:error, error} = Transform.run(["-c", "sleep 5"], timeout: 400)

      assert error.detail =~ "400ms"
      refute error.detail =~ "0s"
    end

    test "an infinite timeout does not raise" do
      assert {:ok, _} = Transform.run(["-c", "echo ok"], timeout: :infinity)
    end

    # String state carried across the whole output, so one unbalanced quote in
    # a log line swallowed everything after it. JSON forbids a raw newline
    # inside a string, so a newline ends the state.
    test "a stray quote before the payload does not poison the scan" do
      assert Transform.extract_json(~s(oops \" unterminated\n{"n":5}\ndone)) == %{"n" => 5}
    end

    test "a quote inside a real JSON string still works" do
      assert Transform.extract_json(~s(banner\n{"a":"say \\"hi\\""}\ndone)) == %{
               "a" => ~s(say "hi")
             }
    end

    # A fixed cap of twenty candidates stepped past the payload when the
    # output carried more small balanced fragments than that first.
    # Candidates are largest-first, so an oversized one at the front is
    # exactly when the payload is still behind it — abandoning there lost a
    # value that was present and affordable.
    test "an unparseable giant span does not hide the payload behind it" do
      giant = "[" <> String.duplicate("not json,", 20_000) <> "]"

      assert Transform.extract_json(giant <> "\n" <> ~s({"n":9}) <> "\ndone") == %{"n" => 9}
    end

    test "many small fragments before the payload do not hide it" do
      bar = Enum.map_join(1..40, "\n", fn i -> "[#{String.duplicate("=", i)}]" end)

      assert Transform.extract_json(bar <> "\n" <> ~s({"n":4}) <> "\ndone") == %{"n" => 4}
    end
  end

  describe "third-pass regressions with the tool" do
    @describetag :integration

    setup do
      unless SplatTools.Transform.available?(), do: raise("splat-transform not installed")
      :ok
    end

    # Promotion renamed file by file with no rollback, so a failure part way
    # left the destination holding files from two different runs — an asset
    # that is internally inconsistent and indistinguishable from a good one.
    # A directory at the destination is caught by the pre-flight, before
    # anything moves. That is the easy half.
    @tag :tmp_dir
    test "a promotion blocked before it starts replaces nothing", %{tmp_dir: tmp_dir} do
      output = Path.join(tmp_dir, "meta.json")
      assert {:ok, _} = Transform.convert(fixture("splat_sh0.ply"), output)

      contents = snapshot(tmp_dir)

      victim = contents |> Map.keys() |> Enum.find(&String.ends_with?(&1, ".webp"))
      File.rm!(Path.join(tmp_dir, victim))
      File.mkdir_p!(Path.join(tmp_dir, victim))

      assert {:error, %{kind: :bad_output}} =
               Transform.convert(fixture("splat_sh0.ply"), output)

      for {name, bytes} <- contents, name != victim do
        assert File.read!(Path.join(tmp_dir, name)) == bytes,
               "#{name} was replaced by a conversion that then failed"
      end

      refute Enum.any?(File.ls!(tmp_dir), &String.starts_with?(&1, ".splat_tools-"))
    end

    # The hard half, and the one the first attempt at this test never reached.
    # A locked file passes the pre-flight — lstat reports it as an ordinary
    # file — and fails at the rename, part way through the batch. Rolling the
    # new files back into staging then loses the *old* ones with it, so a
    # partially-updated asset became a missing file.
    @tag :tmp_dir
    test "a promotion that fails part way restores what was there", %{tmp_dir: tmp_dir} do
      unless lockable?(tmp_dir), do: raise("cannot lock files on this filesystem")

      output = Path.join(tmp_dir, "meta.json")
      assert {:ok, _} = Transform.convert(fixture("splat_sh0.ply"), output)

      contents = snapshot(tmp_dir)

      # Lock the file that sorts last, so earlier ones move before it fails.
      victim = contents |> Map.keys() |> Enum.sort() |> List.last()
      lock(Path.join(tmp_dir, victim))

      result = Transform.convert(fixture("splat_sh0.ply"), output)
      unlock(Path.join(tmp_dir, victim))

      assert {:error, %{kind: :bad_output}} = result

      for {name, bytes} <- contents do
        assert File.exists?(Path.join(tmp_dir, name)), "#{name} was destroyed by a failed run"

        assert File.read!(Path.join(tmp_dir, name)) == bytes,
               "#{name} was left holding a failed run's bytes"
      end

      refute Enum.any?(File.ls!(tmp_dir), &String.starts_with?(&1, ".splat_tools-"))
    end

    # A staging directory that cannot be created is one error; one that cannot
    # be *listed* is another, and the File.ls! -> File.ls change was about the
    # second. The first attempt at this test only reached the first.
    @tag :tmp_dir
    test "a staging directory that cannot be created is an error", %{tmp_dir: tmp_dir} do
      File.write!(Path.join(tmp_dir, "wall"), "")

      assert {:error, %SplatTools.Error{}} =
               Transform.convert(fixture("splat_sh0.ply"), Path.join([tmp_dir, "wall", "x.sog"]))
    end

    @tag :tmp_dir
    test "a staging directory that cannot be listed is an error", %{tmp_dir: tmp_dir} do
      # Executable but not readable: the tool can still write into it by name,
      # and File.ls then fails with EACCES.
      output = Path.join(tmp_dir, "out.sog")

      task =
        Task.async(fn ->
          Process.sleep(150)

          case Enum.find(File.ls!(tmp_dir), &String.starts_with?(&1, ".splat_tools-")) do
            nil -> :missed
            name -> File.chmod!(Path.join(tmp_dir, name), 0o111)
          end
        end)

      result = Transform.convert(fixture("splat_sh0.ply"), output)
      Task.await(task, 10_000)

      # Restore permissions so the tmp dir can be cleaned up.
      for name <- File.ls!(tmp_dir), String.starts_with?(name, ".splat_tools-") do
        File.chmod!(Path.join(tmp_dir, name), 0o755)
      end

      # Either it raced and succeeded, or it failed — but never with an
      # exception, which is the whole point.
      assert match?({:ok, _}, result) or match?({:error, %SplatTools.Error{}}, result)
    end

    @tag :tmp_dir
    test "sweep_staging removes what a killed caller left behind", %{tmp_dir: tmp_dir} do
      leftover = Path.join(tmp_dir, ".splat_tools-1234-5678")
      File.mkdir_p!(leftover)
      File.write!(Path.join(leftover, "partial.sog"), "half a file")
      File.mkdir_p!(Path.join(tmp_dir, "keep-me"))

      assert Transform.sweep_staging(tmp_dir, older_than: 0) == 1

      refute File.exists?(leftover)
      assert File.exists?(Path.join(tmp_dir, "keep-me"))
    end

    # A conversion of a large capture runs for minutes. A sweep with no age
    # limit deletes the staging directory out from under one that is still
    # going — which then fails, reporting that it wrote no file. The
    # documentation says to run this on a schedule, so it has to be safe to.
    @tag :tmp_dir
    test "sweep_staging leaves a fresh directory alone", %{tmp_dir: tmp_dir} do
      fresh = Path.join(tmp_dir, ".splat_tools-1234-9999")
      File.mkdir_p!(fresh)

      assert Transform.sweep_staging(tmp_dir) == 0
      assert File.exists?(fresh)
    end

    # A file that merely shares the prefix is not a staging directory.
    @tag :tmp_dir
    test "sweep_staging does not delete a plain file", %{tmp_dir: tmp_dir} do
      decoy = Path.join(tmp_dir, ".splat_tools-notes.txt")
      File.write!(decoy, "important")

      assert Transform.sweep_staging(tmp_dir, older_than: 0) == 0
      assert File.read!(decoy) == "important"
    end

    test "sweeping a directory that does not exist is harmless" do
      assert Transform.sweep_staging("/definitely/not/here") == 0
    end
  end

  defp fixture(name), do: Path.join([__DIR__, "fixtures", name])

  # Compared by content rather than mtime: File.stat's mtime is whole-second
  # granularity, so two writes in the same second are indistinguishable and a
  # replacement could pass unnoticed.
  defp snapshot(dir) do
    dir
    |> File.ls!()
    |> Enum.reject(&String.starts_with?(&1, "."))
    |> Map.new(&{&1, File.read!(Path.join(dir, &1))})
  end

  # macOS `chflags uchg` / Linux `chattr +i` make a file unrenameable while
  # still reporting as an ordinary file to lstat — which is exactly the shape
  # that slips past the pre-flight and fails mid-batch.
  defp lockable?(dir) do
    probe = Path.join(dir, ".lock-probe")
    File.write!(probe, "x")
    result = lock(probe) == :ok
    unlock(probe)
    File.rm(probe)
    result
  end

  defp lock(path), do: flag(path, ["uchg", path], ["+i", path])
  defp unlock(path), do: flag(path, ["nouchg", path], ["-i", path])

  defp flag(_path, chflags_args, chattr_args) do
    cond do
      System.find_executable("chflags") ->
        case System.cmd("chflags", chflags_args, stderr_to_stdout: true) do
          {_, 0} -> :ok
          _ -> :error
        end

      System.find_executable("chattr") ->
        case System.cmd("chattr", chattr_args, stderr_to_stdout: true) do
          {_, 0} -> :ok
          _ -> :error
        end

      true ->
        :error
    end
  end
end
