defmodule SplatTools.Camera do
  @moduledoc """
  Derives a camera that frames a splat.

  Every viewer and thumbnail renderer needs a starting viewpoint, and no
  converter supplies one — `splat-transform`'s default camera is a fixed
  `2,1,-2` looking at the origin regardless of what the scene actually
  contains, which points at nothing for most real captures.

  ## Percentiles, not extremes

  Bounds come from percentiles rather than min/max. A real capture has stray
  splats — reconstruction noise flung far from the scene — and a single one
  is enough to inflate the bounding box by an order of magnitude and push the
  camera so far back the room becomes a dot. Trimming the outer 1% at each end
  costs nothing and is the difference between a usable framing and a wasted
  render.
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

  @doc """
  Computes percentile bounds from packed little-endian float32 columns.

  Takes the output shape of `Ply.columns!/3` — one binary per property — so no
  intermediate list of boxed floats is built.

  ## Options

    * `:percentile` — fraction trimmed from each end, default `#{@default_percentile}`.
      `0.0` gives true min/max.
  """
  @spec bounds(%{String.t() => binary()}, keyword()) :: {:ok, bounds()} | {:error, Error.t()}
  def bounds(columns, opts \\ []) do
    percentile = Keyword.get(opts, :percentile, @default_percentile)

    with {:ok, x} <- axis_bounds(columns, "x", percentile),
         {:ok, y} <- axis_bounds(columns, "y", percentile),
         {:ok, z} <- axis_bounds(columns, "z", percentile) do
      {:ok, %{x: x, y: y, z: z}}
    end
  end

  defp axis_bounds(columns, axis, percentile) do
    case Map.fetch(columns, axis) do
      {:ok, binary} -> percentile_range(binary, axis, percentile)
      :error -> {:error, Error.new(:no_geometry, detail: "no #{inspect(axis)} column")}
    end
  end

  defp percentile_range(binary, axis, percentile) do
    values = decode_finite(binary)

    case values do
      [] ->
        {:error,
         Error.new(:no_geometry, detail: "the #{inspect(axis)} column has no finite values")}

      _ ->
        sorted = Enum.sort(values)
        count = length(sorted)
        drop = trunc(count * percentile)

        low = Enum.at(sorted, min(drop, count - 1))
        high = Enum.at(sorted, max(count - 1 - drop, 0))

        {:ok, {low, high}}
    end
  end

  # NaN and infinity are real in captured data — filtering them here is why
  # bounds survive a file that has not been cleaned.
  defp decode_finite(binary), do: decode_finite(binary, [])

  defp decode_finite(<<value::little-float-32, rest::binary>>, acc),
    do: decode_finite(rest, [value | acc])

  # A non-finite bit pattern fails the float match rather than raising, so it
  # is skipped by consuming its four bytes.
  defp decode_finite(<<_skip::binary-size(4), rest::binary>>, acc), do: decode_finite(rest, acc)
  defp decode_finite(_remainder, acc), do: acc

  @doc """
  Derives a camera that frames the given bounds.

  Places the camera on a diagonal from the scene centre, far enough back that
  the whole bounding sphere fits the vertical field of view, with a margin.

  ## Options

    * `:fov` — vertical field of view in degrees, default `#{@default_fov}`
    * `:margin` — extra distance as a fraction, default `0.25`
    * `:elevation` — how far above centre to sit, as a fraction of scene
      height, default `0.35`
  """
  @spec from_bounds(bounds(), keyword()) :: t()
  def from_bounds(bounds, opts \\ []) do
    fov = Keyword.get(opts, :fov, @default_fov)
    margin = Keyword.get(opts, :margin, 0.25)
    elevation = Keyword.get(opts, :elevation, 0.35)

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

  # A degenerate scene — a single point, or a perfectly flat plane — has zero
  # radius, which would put the camera exactly on the target and render
  # nothing. One unit back is arbitrary but visible.
  defp framing_distance(radius, _fov) when radius <= 0.0, do: 1.0

  defp framing_distance(radius, fov) do
    half_fov = fov * :math.pi() / 360.0
    radius / :math.tan(half_fov)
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
      {:ok, from_bounds(bounds, opts)}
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
