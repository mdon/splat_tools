defmodule SplatTools.Inspect do
  @moduledoc """
  Identifies a Gaussian-splat PLY without decoding it.

  This is the admission gate. A splat capture is 62 float32 per vertex — 248
  bytes each — so a gigabyte file holds roughly 4.2 million rows and 260
  million values. Handing one to a converter that then rejects it costs
  minutes of CPU and gigabytes of memory; reading the header costs a few
  kilobytes.

  Everything here works from the PLY header alone.
  """

  alias SplatTools.Error

  @typedoc """
  What a file turned out to be.

    * `:splat` — a Gaussian-splat point cloud
    * `:mesh` — an ordinary PLY with faces
    * `:point_cloud` — vertices with no splat properties and no faces
  """
  @type kind :: :splat | :mesh | :point_cloud

  @type t :: %{
          kind: kind(),
          splat_count: non_neg_integer(),
          sh_bands: 0..3,
          sh_coefficients: non_neg_integer(),
          bytes_per_splat: pos_integer() | :variable,
          format: Ply.Header.format(),
          properties: [String.t()],
          has_normals: boolean()
        }

  # The exact properties every 3DGS exporter writes. Matching names rather
  # than counting prefixes matters: `scale_cat`, `scale_dog`, `scale_eel` is
  # three properties starting with "scale_" and is not a splat, and admitting
  # it means the rest of the pipeline decodes nonsense without complaint.
  @required ~w(x y z opacity)
  @scales ~w(scale_0 scale_1 scale_2)
  @rotations ~w(rot_0 rot_1 rot_2 rot_3)
  @dc ~w(f_dc_0 f_dc_1 f_dc_2)
  @rest_prefix "f_rest_"

  # Positions are read back as packed float32. A file storing them as float64
  # would be chopped into float32 pairs and produce bounds that are wrong
  # without being obviously wrong, so it is not admitted as a splat.
  @position_type :float32

  @doc """
  Inspects a PLY and reports what it is.

  Accepts anything `Ply.info/1` accepts — a path, or `{:binary, contents}`.

      {:ok, info} = SplatTools.Inspect.run("capture.ply")
      info.kind         #=> :splat
      info.splat_count  #=> 1_284_331
      info.sh_bands     #=> 3
  """
  @spec run(Ply.source()) :: {:ok, t()} | {:error, Error.t()}
  def run(source) do
    case Ply.info(source) do
      {:ok, header} -> classify(header)
      {:error, error} -> {:error, Error.from_ply(error)}
    end
  end

  @doc "Same as `run/1`, raising on error."
  @spec run!(Ply.source()) :: t()
  def run!(source) do
    case run(source) do
      {:ok, info} -> info
      {:error, error} -> raise error
    end
  end

  @doc """
  Whether a file is a Gaussian-splat point cloud.

  A convenience over `run/1` for callers that only need a yes or no; an
  unreadable file answers `false` rather than raising.
  """
  @spec splat?(Ply.source()) :: boolean()
  def splat?(source) do
    match?({:ok, %{kind: :splat}}, run(source))
  end

  defp classify(header) do
    case Ply.Header.element(header, "vertex") do
      {:ok, vertex} ->
        classify_vertex(header, vertex)

      :error ->
        {:error, Error.new(:not_a_splat, detail: "the file declares no \"vertex\" element")}
    end
  end

  defp classify_vertex(header, vertex) do
    names = Ply.Element.property_names(vertex)
    rest_count = count_prefixed(names, @rest_prefix)

    info = %{
      kind: kind(header, vertex, names),
      splat_count: vertex.count,
      sh_bands: sh_bands(rest_count),
      sh_coefficients: rest_count,
      bytes_per_splat: vertex.record_size,
      format: header.format,
      properties: names,
      has_normals: Enum.all?(~w(nx ny nz), &(&1 in names))
    }

    {:ok, info}
  end

  defp kind(header, vertex, names) do
    cond do
      splat_properties?(vertex, names) -> :splat
      has_faces?(header) -> :mesh
      true -> :point_cloud
    end
  end

  defp splat_properties?(vertex, names) do
    Enum.all?(@required ++ @scales ++ @rotations ++ @dc, &(&1 in names)) and
      float32_positions?(vertex)
  end

  defp float32_positions?(vertex) do
    Enum.all?(~w(x y z), fn axis ->
      match?(%{type: @position_type}, Enum.find(vertex.properties, &(&1.name == axis)))
    end)
  end

  defp has_faces?(header) do
    Enum.any?(header.elements, &(&1.name in ~w(face faces)))
  end

  defp count_prefixed(names, prefix) do
    Enum.count(names, &String.starts_with?(&1, prefix))
  end

  # Spherical harmonics are stored as 3 coefficients per band beyond the first,
  # so 45 `f_rest_*` properties is degree 3 (15 coefficients × 3 channels).
  # A file with an unexpected count is reported at the nearest lower degree
  # rather than rejected — trimmed exports exist.
  @spec sh_bands(non_neg_integer()) :: 0..3
  defp sh_bands(rest_count) when rest_count >= 45, do: 3
  defp sh_bands(rest_count) when rest_count >= 24, do: 2
  defp sh_bands(rest_count) when rest_count >= 9, do: 1
  defp sh_bands(_rest_count), do: 0

  @doc """
  Asserts that a source really is a splat, for callers that go on to convert it.

  Conversion is minutes of CPU and gigabytes of memory, so it is worth
  spending a few kilobytes to find out first.
  """
  @spec require_splat(Ply.source()) :: {:ok, t()} | {:error, Error.t()}
  def require_splat(source) do
    with {:ok, info} <- run(source) do
      case info.kind do
        :splat ->
          {:ok, info}

        other ->
          {:error,
           Error.new(:not_a_splat,
             detail:
               "expected a Gaussian-splat point cloud, found #{other} " <>
                 "(properties: #{Enum.join(Enum.take(info.properties, 8), ", ")}…)"
           )}
      end
    end
  end
end
