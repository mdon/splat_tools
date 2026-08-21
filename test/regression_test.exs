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

  defp fixture(name), do: Path.join([__DIR__, "fixtures", name])
end
