defmodule SplatToolsTest do
  use ExUnit.Case, async: true

  alias SplatTools.{Camera, Transform}

  @fixtures Path.expand("fixtures", __DIR__)

  defp fixture(name), do: Path.join(@fixtures, name)

  describe "inspect_file/1 — classification" do
    test "identifies a Gaussian-splat point cloud" do
      assert {:ok, info} = SplatTools.inspect_file(fixture("splat_sh0.ply"))

      assert info.kind == :splat
      assert info.splat_count == 4
      assert info.format == :binary_little_endian
      # 17 float32 properties in the SH0 fixture
      assert info.bytes_per_splat == 68
      assert info.has_normals
    end

    test "a mesh is not mistaken for a splat" do
      assert {:ok, %{kind: :mesh}} = SplatTools.inspect_file(fixture("ascii_cube.ply"))
      refute SplatTools.splat?(fixture("ascii_cube.ply"))
    end

    test "classification does not depend on the body encoding" do
      assert {:ok, %{kind: :mesh}} = SplatTools.inspect_file(fixture("binary_le_cube.ply"))
    end

    test "a point cloud with neither faces nor splat properties is its own kind" do
      source = "ply\nformat ascii 1.0\nelement vertex 1\nproperty float x\nend_header\n1.0\n"
      assert {:ok, %{kind: :point_cloud}} = SplatTools.inspect_file({:binary, source})
    end

    test "reads only the header, so file size is irrelevant" do
      # A declared count far beyond the actual body must still classify: the
      # whole point is to answer before paying to decode.
      source =
        "ply\nformat binary_little_endian 1.0\nelement vertex 99999999\n" <>
          Enum.map_join(
            ~w(x y z opacity scale_0 scale_1 scale_2 rot_0 rot_1 rot_2 rot_3 f_dc_0 f_dc_1 f_dc_2),
            "",
            &"property float #{&1}\n"
          ) <> "end_header\n"

      assert {:ok, info} = SplatTools.inspect_file({:binary, source})
      assert info.kind == :splat
      assert info.splat_count == 99_999_999
    end

    test "a file with no vertex element is rejected" do
      source = "ply\nformat ascii 1.0\nelement thing 0\nproperty float x\nend_header\n"
      assert {:error, %{kind: :not_a_splat}} = SplatTools.inspect_file({:binary, source})
    end

    test "an unreadable file reports the underlying reader's message" do
      assert {:error, %{kind: :invalid_ply, detail: detail}} =
               SplatTools.inspect_file({:binary, "not a ply"})

      assert detail =~ "PLY"
    end

    test "splat?/1 answers false rather than raising on junk" do
      refute SplatTools.splat?({:binary, "nonsense"})
      refute SplatTools.splat?("no/such/file.ply")
    end
  end

  describe "inspect_file/1 — spherical harmonics" do
    defp splat_source(rest_count) do
      base =
        ~w(x y z opacity scale_0 scale_1 scale_2 rot_0 rot_1 rot_2 rot_3 f_dc_0 f_dc_1 f_dc_2)

      rest = for i <- 0..(rest_count - 1)//1, do: "f_rest_#{i}"

      "ply\nformat ascii 1.0\nelement vertex 0\n" <>
        Enum.map_join(base ++ rest, "", &"property float #{&1}\n") <> "end_header\n"
    end

    test "derives the band count from the f_rest property count" do
      # 3 coefficients per channel per band beyond the first.
      for {rest_count, expected} <- [{0, 0}, {9, 1}, {24, 2}, {45, 3}] do
        assert {:ok, %{sh_bands: ^expected, sh_coefficients: ^rest_count}} =
                 SplatTools.inspect_file({:binary, splat_source(rest_count)}),
               "#{rest_count} f_rest properties"
      end
    end

    test "an unexpected count reports the nearest lower band rather than failing" do
      # Trimmed exports exist; refusing them would be worse than approximating.
      assert {:ok, %{sh_bands: 1}} = SplatTools.inspect_file({:binary, splat_source(12)})
    end
  end

  describe "require_splat/1" do
    test "passes a splat through" do
      assert {:ok, %{kind: :splat}} =
               SplatTools.Inspect.require_splat(fixture("splat_sh0.ply"))
    end

    test "rejects a mesh and says what it found" do
      assert {:error, %{kind: :not_a_splat, detail: detail}} =
               SplatTools.Inspect.require_splat(fixture("ascii_cube.ply"))

      assert detail =~ "mesh"
    end
  end

  describe "camera framing" do
    defp columns(points) do
      %{
        "x" => pack(Enum.map(points, &elem(&1, 0))),
        "y" => pack(Enum.map(points, &elem(&1, 1))),
        "z" => pack(Enum.map(points, &elem(&1, 2)))
      }
    end

    defp pack(values), do: for(v <- values, into: <<>>, do: <<v::little-float-32>>)

    test "bounds cover the data" do
      points = for i <- 1..100, do: {i * 1.0, i * 2.0, i * 3.0}

      assert {:ok, bounds} = Camera.bounds(columns(points), percentile: 0.0)
      assert bounds.x == {1.0, 100.0}
      assert bounds.y == {2.0, 200.0}
    end

    # The reason percentiles exist: one stray splat is enough to inflate the
    # box by orders of magnitude and push the camera so far back the scene
    # becomes a dot.
    test "a single outlier does not blow up the bounds" do
      points = for(i <- 1..100, do: {i * 1.0, 0.0, 0.0}) ++ [{1_000_000.0, 0.0, 0.0}]
      cols = columns(points)

      {:ok, trimmed} = Camera.bounds(cols, percentile: 0.02)
      {:ok, raw} = Camera.bounds(cols, percentile: 0.0)

      assert elem(raw.x, 1) == 1_000_000.0
      assert elem(trimmed.x, 1) < 200.0
    end

    test "non-finite values are skipped rather than propagated" do
      # Real captures contain NaN — that is why splat-transform ships
      # --filter-nan — and a NaN in the bounds poisons every derived number.
      # Little-endian NaN is <<0, 0, 0xC0, 0x7F>>. Writing the big-endian
      # byte order here instead yields a valid denormal, not a NaN — which is
      # its own lesson about byte order in packed columns.
      binary = <<1.0::little-float-32, 0, 0, 0xC0, 0x7F, 3.0::little-float-32>>
      cols = %{"x" => binary, "y" => binary, "z" => binary}

      assert {:ok, bounds} = Camera.bounds(cols, percentile: 0.0)
      assert bounds.x == {1.0, 3.0}
    end

    test "a column with no finite values is reported" do
      nan = <<0, 0, 0xC0, 0x7F>>
      cols = %{"x" => nan, "y" => nan, "z" => nan}

      assert {:error, %{kind: :no_geometry}} = Camera.bounds(cols)
    end

    test "a missing position column is reported" do
      assert {:error, %{kind: :no_geometry, detail: detail}} =
               Camera.bounds(%{"x" => <<1.0::little-float-32>>})

      assert detail =~ "y"
    end

    test "the camera looks at the centre of the bounds" do
      bounds = %{x: {-10.0, 10.0}, y: {0.0, 4.0}, z: {-10.0, 10.0}}
      assert {:ok, camera} = Camera.from_bounds(bounds)

      assert camera.target == {0.0, 2.0, 0.0}
      assert camera.fov == 50.0
    end

    # The limiting ray is tangent to the bounding sphere, so the distance is
    # r/sin(half_fov). Solving with tan instead puts the camera closer than
    # the sphere's own tangent line and clips the scene — which the default
    # margin hides, so this checks with the margin turned off.
    test "the camera sits far enough back to see the whole scene, with no margin" do
      bounds = %{x: {-1.0, 1.0}, y: {-1.0, 1.0}, z: {-1.0, 1.0}}
      assert {:ok, camera} = Camera.from_bounds(bounds, margin: 0.0, elevation: 0.0)

      radius = :math.sqrt(3 * 2 * 2) / 2
      half_fov = 50.0 * :math.pi() / 360.0

      assert distance_from_origin(camera.position) >= radius / :math.sin(half_fov)
    end

    test "the camera sits far enough back to see the whole scene" do
      bounds = %{x: {-10.0, 10.0}, y: {-10.0, 10.0}, z: {-10.0, 10.0}}
      assert {:ok, camera} = Camera.from_bounds(bounds)

      {px, _py, pz} = camera.position
      radius = :math.sqrt(3 * 20 * 20) / 2
      distance = :math.sqrt(px * px + pz * pz)

      assert distance > radius
    end

    test "a wider field of view lets the camera sit closer" do
      bounds = %{x: {-10.0, 10.0}, y: {-10.0, 10.0}, z: {-10.0, 10.0}}

      assert {:ok, narrow} = Camera.from_bounds(bounds, fov: 20.0)
      assert {:ok, wide} = Camera.from_bounds(bounds, fov: 90.0)

      assert distance_from_origin(wide.position) < distance_from_origin(narrow.position)
    end

    # Every splat stacked on one coordinate has zero radius, which would put
    # the camera exactly on its target and render nothing. (A flat plane is
    # not this case — two nonzero spans give it a real radius.)
    test "a scene with no extent still produces a usable camera" do
      bounds = %{x: {5.0, 5.0}, y: {5.0, 5.0}, z: {5.0, 5.0}}
      assert {:ok, camera} = Camera.from_bounds(bounds)

      assert camera.target == {5.0, 5.0, 5.0}
      refute camera.position == camera.target
    end

    test "a flat plane is framed by its real radius, not the degenerate fallback" do
      bounds = %{x: {-50.0, 50.0}, y: {0.0, 0.0}, z: {-50.0, 50.0}}
      assert {:ok, camera} = Camera.from_bounds(bounds)

      assert distance_from_origin(camera.position) > 50.0
    end

    # An inverted percentile silently returned a low above the high, and a
    # negative one returned nil and crashed several frames later.
    test "a percentile outside [0.0, 0.5) is refused" do
      columns = %{
        "x" => <<1.0::little-float-32>>,
        "y" => <<1.0::little-float-32>>,
        "z" => <<1.0::little-float-32>>
      }

      for bad <- [0.5, 0.6, 1.0, -0.01, :half, nil] do
        assert {:error, %{kind: :bad_option}} = Camera.bounds(columns, percentile: bad),
               "percentile #{inspect(bad)} was accepted"
      end
    end

    test "a field of view outside (0, 180) is refused" do
      bounds = %{x: {0.0, 1.0}, y: {0.0, 1.0}, z: {0.0, 1.0}}

      for bad <- [0.0, -10.0, 180.0, 200.0, "50"] do
        assert {:error, %{kind: :bad_option}} = Camera.from_bounds(bounds, fov: bad),
               "fov #{inspect(bad)} was accepted"
      end
    end

    test "formats a position the way splat-transform expects" do
      assert Camera.to_arg({1.0, 2.5, -3.0}) == "1.0,2.5,-3.0"
    end
  end

  describe "measure/2" do
    test "derives bounds and a camera from a real file" do
      assert {:ok, %{bounds: bounds, camera: camera}} =
               SplatTools.measure(fixture("splat_sh0.ply"))

      assert {low, high} = bounds.x
      assert low <= high
      assert camera.target != camera.position
    end
  end

  describe "the external tool" do
    test "reports its absence with an install instruction rather than crashing" do
      # Whether or not it is installed here, the message must be actionable.
      case Transform.version() do
        {:ok, version} -> assert version =~ ~r/\d+\.\d+/
        {:error, error} -> assert Exception.message(error) =~ "npm install"
      end
    end

    test "rejects a preview path that is not .webp" do
      # splat-transform writes no other image format, so failing here beats
      # failing minutes later inside the tool.
      assert {:error, %{kind: :bad_option} = error} =
               Transform.render_preview("in.ply", "out.png")

      assert Exception.message(error) =~ ".webp"
    end

    test "rejects an out-of-range SH band count at the call site" do
      assert {:error, %{kind: :bad_option} = error} =
               Transform.convert("in.ply", "out.sog", sh_bands: 9)

      assert Exception.message(error) =~ "0..3"
    end
  end

  describe "compression_ratio/1" do
    test "reports how much smaller the output is" do
      assert SplatTools.compression_ratio(%{source_bytes: 1000, sog_bytes: 100}) == 10.0
    end

    test "a zero-length output does not divide by zero" do
      assert SplatTools.compression_ratio(%{source_bytes: 1000, sog_bytes: 0}) == 0.0
    end
  end

  describe "prepare/3 failure paths" do
    test "a source that is not a splat never reaches the converter" do
      assert {:error, %{kind: :not_a_splat}} =
               SplatTools.prepare(fixture("ascii_cube.ply"), "/tmp/never_created_xyz")

      refute File.exists?("/tmp/never_created_xyz")
    end

    test "an unreadable source is reported" do
      assert {:error, %{kind: :invalid_ply}} =
               SplatTools.prepare("no/such/file.ply", "/tmp/st_none")
    end

    test "measure reports a source it cannot read" do
      assert {:error, %{kind: :invalid_ply}} = SplatTools.measure({:binary, "junk"})
    end

    test "measure reports a file with no vertex element" do
      source = "ply\nformat ascii 1.0\nelement thing 0\nproperty float x\nend_header\n"
      assert {:error, _} = SplatTools.measure({:binary, source})
    end
  end

  defp distance_from_origin({x, y, z}), do: :math.sqrt(x * x + y * y + z * z)
end
