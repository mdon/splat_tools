defmodule SplatTools.Camera do
  @moduledoc """
  Derives a camera that frames a splat.

  Every viewer and thumbnail renderer needs a starting viewpoint, and no
  converter supplies one — `splat-transform`'s default camera is a fixed
  `2,1,-2` looking at the origin regardless of what the scene actually
  contains, which points at nothing for most real captures.

  ## Percentiles, not extremes

  Bounds come from percentiles rather than min/max. A real capture has stray
  splats — reconstruction noise flung far from the scene — and a single one is
  enough to inflate the bounding box by an order of magnitude and push the
  camera so far back the room becomes a dot. Trimming the outer 1% at each end
  costs nothing and is the difference between a usable framing and a wasted
  render.

  Note that the trim is a whole number of splats: at the 1% default it removes
  nothing at all until there are at least 100 of them. That is the right
  behaviour — on tiny inputs every point is signal — but it does mean small
  fixtures exercise the min/max path, not the percentile one.

  ## Rows, not columns

  Non-finite values are filtered by **row**: if any of a splat's x, y or z is
  NaN, the whole splat is dropped. Filtering each axis independently would
  disagree with `--filter-nan`, which drops whole splats — so a row of
  `{NaN, 1.0e9, 0.0}` would contribute its enormous `y` to the bounds while
  being absent from the converted file, and the camera would frame geometry
  that is not there.
  """

  alias SplatTools.Error

  @typedoc "A camera pose, in the scene's own coordinate space."
  @type t :: %{
          position: {float(), float(), float()},
          target: {float(), float(), float()},
          fov: float()
        }

  @typedoc "Axis-aligned bounds, as `{min, max}` per axis."
  @type bounds :: %{x: {float(), float()}, y: {float(), float()}, z: {float(), float()}}

  @default_fov 50.0
  @default_percentile 0.01
  @default_margin 0.25
  @default_elevation 0.35

  @doc """
  Computes percentile bounds from packed little-endian float32 columns.

  Takes the output shape of `Ply.columns!/3` — one binary per property — so no
  intermediate list of boxed floats is built for the whole file.

  ## Options

    * `:percentile` — fraction trimmed from each end, default
      `#{@default_percentile}`. `0.0` gives true min/max. Must be in
      `[0.0, 0.5)`: at `0.5` every value is trimmed, and above it the trim
      crosses over and returns a low above the high.
  """
  @spec bounds(%{String.t() => binary()}, keyword()) :: {:ok, bounds()} | {:error, Error.t()}
  def bounds(columns, opts \\ []) do
    with {:ok, percentile} <-
           validate_percentile(Keyword.get(opts, :percentile, @default_percentile)),
         {:ok, axes} <- fetch_axes(columns),
         {:ok, {xs, ys, zs}} <- decode_finite_rows(axes) do
      {:ok,
       %{
         x: percentile_range(xs, percentile),
         y: percentile_range(ys, percentile),
         z: percentile_range(zs, percentile)
       }}
    end
  end

  defp validate_percentile(percentile)
       when is_number(percentile) and percentile >= 0 and percentile < 0.5 do
    {:ok, percentile}
  end

  defp validate_percentile(percentile) do
    {:error,
     Error.new(:bad_option,
       detail:
         ":percentile must be a number in [0.0, 0.5), got #{inspect(percentile)} — " <>
           "at 0.5 the trim consumes every value and beyond it the bounds invert"
     )}
  end

  defp fetch_axes(columns) do
    case Enum.reject(~w(x y z), &is_binary(Map.get(columns, &1))) do
      [] ->
        {:ok, {columns["x"], columns["y"], columns["z"]}}

      missing ->
        {:error,
         Error.new(:no_geometry,
           detail: "no #{Enum.join(missing, ", ")} column — got #{inspect(Map.keys(columns))}"
         )}
    end
  end

  # Walks the three columns in lockstep so a non-finite value drops its whole
  # row. A trailing partial value, or columns of differing lengths, means the
  # caller was handed something other than what it thinks — reported rather
  # than silently truncated.
  defp decode_finite_rows({x, y, z}) do
    with :ok <- check_column_sizes(x, y, z) do
      case take_rows(x, y, z, [], [], []) do
        {[], [], []} ->
          {:error, Error.new(:no_geometry, detail: "no splat has finite x, y and z")}

        {xs, ys, zs} ->
          {:ok, {xs, ys, zs}}
      end
    end
  end

  defp check_column_sizes(x, y, z) do
    sizes = [byte_size(x), byte_size(y), byte_size(z)]

    cond do
      Enum.any?(sizes, &(rem(&1, 4) != 0)) ->
        {:error,
         Error.new(:no_geometry,
           detail:
             "a position column is not a whole number of float32 values " <>
               "(#{Enum.join(sizes, ", ")} bytes) — the source may not be float32 positions"
         )}

      Enum.uniq(sizes) != [hd(sizes)] ->
        {:error,
         Error.new(:no_geometry,
           detail: "the x, y and z columns differ in length (#{Enum.join(sizes, ", ")} bytes)"
         )}

      true ->
        :ok
    end
  end

  defp take_rows(
         <<x::little-float-32, x_rest::binary>>,
         <<y::little-float-32, y_rest::binary>>,
         <<z::little-float-32, z_rest::binary>>,
         xs,
         ys,
         zs
       ) do
    take_rows(x_rest, y_rest, z_rest, [x | xs], [y | ys], [z | zs])
  end

  # At least one of the three failed the float match, which is how a non-finite
  # value presents itself — the BEAM has no term for NaN or infinity. Four
  # bytes are consumed from each column so the rows stay aligned.
  defp take_rows(
         <<_::binary-size(4), x_rest::binary>>,
         <<_::binary-size(4), y_rest::binary>>,
         <<_::binary-size(4), z_rest::binary>>,
         xs,
         ys,
         zs
       ) do
    take_rows(x_rest, y_rest, z_rest, xs, ys, zs)
  end

  defp take_rows(_x, _y, _z, xs, ys, zs), do: {xs, ys, zs}

  defp percentile_range(values, percentile) do
    sorted = Enum.sort(values)
    count = length(sorted)
    drop = trunc(count * percentile)

    {Enum.at(sorted, min(drop, count - 1)), Enum.at(sorted, max(count - 1 - drop, 0))}
  end

  @doc """
  Derives a camera that frames the given bounds.

  Places the camera on a diagonal from the scene centre, far enough back that
  the whole bounding sphere fits the vertical field of view, with a margin.

  ## Options

    * `:fov` — vertical field of view in degrees, default `#{@default_fov}`.
      Must be in `(0, 180)`.
    * `:margin` — extra distance as a fraction, default `#{@default_margin}`
    * `:elevation` — how far above centre to sit, as a fraction of scene
      height, default `#{@default_elevation}`
  """
  @spec from_bounds(bounds(), keyword()) :: {:ok, t()} | {:error, Error.t()}
  def from_bounds(bounds, opts \\ []) do
    with {:ok, fov} <- validate_fov(Keyword.get(opts, :fov, @default_fov)),
         {:ok, margin} <- validate_fraction(Keyword.get(opts, :margin, @default_margin), :margin),
         {:ok, elevation} <-
           validate_fraction(Keyword.get(opts, :elevation, @default_elevation), :elevation) do
      {:ok, place(bounds, fov, margin, elevation)}
    end
  end

  defp place(bounds, fov, margin, elevation) do
    centre = {mid(bounds.x), mid(bounds.y), mid(bounds.z)}
    {sx, sy, sz} = {span(bounds.x), span(bounds.y), span(bounds.z)}

    radius = :math.sqrt(sx * sx + sy * sy + sz * sz) / 2
    distance = framing_distance(radius, fov) * (1 + margin)

    {cx, cy, cz} = centre
    horizontal = distance / :math.sqrt(2)

    position = {
      cx + horizontal,
      cy + sy * elevation + distance * 0.15,
      cz + horizontal
    }

    %{position: position, target: centre, fov: fov}
  end

  defp validate_fov(fov) when is_number(fov) and fov > 0 and fov < 180, do: {:ok, fov / 1}

  defp validate_fov(fov) do
    {:error,
     Error.new(:bad_option,
       detail: ":fov must be a number of degrees in (0, 180), got #{inspect(fov)}"
     )}
  end

  defp validate_fraction(value, _name) when is_number(value) and value >= 0, do: {:ok, value}

  defp validate_fraction(value, name) do
    {:error,
     Error.new(:bad_option,
       detail: ":#{name} must be a non-negative number, got #{inspect(value)}"
     )}
  end

  # A scene with no extent at all — a single point, or every splat stacked at
  # one coordinate — has zero radius, which would put the camera exactly on
  # the target and render nothing. One unit back is arbitrary but visible.
  # (A flat plane is not this case: it has two nonzero spans and so a real
  # radius.)
  defp framing_distance(radius, _fov) when radius <= 0.0, do: 1.0

  # The limiting ray is *tangent* to the bounding sphere, so the half-angle is
  # opposite the radius in a right triangle whose hypotenuse is the distance:
  # sin(θ) = r/d, hence d = r / sin(θ). Using tan gives d = r / tan(θ), which
  # is always too close and clips the sphere — invisibly at a narrow field of
  # view and a generous margin, obviously at `margin: 0.0` or a wide one.
  defp framing_distance(radius, fov) do
    half_fov = fov * :math.pi() / 360.0
    radius / :math.sin(half_fov)
  end

  defp mid({low, high}), do: (low + high) / 2
  defp span({low, high}), do: abs(high - low)

  @doc """
  Derives a camera directly from packed columns.

  The common path: `Ply.columns!/3` then this.
  """
  @spec from_columns(%{String.t() => binary()}, keyword()) :: {:ok, t()} | {:error, Error.t()}
  def from_columns(columns, opts \\ []) do
    with {:ok, bounds} <- bounds(columns, opts) do
      from_bounds(bounds, opts)
    end
  end

  @doc """
  Formats a camera as `splat-transform`'s `x,y,z` argument form.

      iex> SplatTools.Camera.to_arg({1.0, 2.0, 3.5})
      "1.0,2.0,3.5"
  """
  @spec to_arg({float(), float(), float()}) :: String.t()
  def to_arg({x, y, z}) do
    Enum.map_join([x, y, z], ",", &:erlang.float_to_binary(&1 / 1, [:short]))
  end
end
