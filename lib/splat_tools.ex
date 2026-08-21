defmodule SplatTools do
  @moduledoc """
  Server-side toolkit for 3D Gaussian splat assets.

  Takes what a splat trainer produces — a large PLY — and turns it into
  something a browser can load, plus the metadata an application needs to
  store alongside it.

      {:ok, asset} = SplatTools.prepare("capture.ply", "priv/static/scans")

      asset.sog          #=> "priv/static/scans/capture.sog"
      asset.splat_count  #=> 1_284_331
      asset.camera       #=> %{position: {…}, target: {…}, fov: 50.0}

  ## What runs where

  Elixir owns decisions and records; the bytes are somebody else's job.
  Validation, argument construction, metadata extraction, camera framing and
  error reporting are here. Compression is `splat-transform`, the
  MIT-licensed converter from PlayCanvas — a gigabyte PLY is 4.2 million rows
  and 260 million float extractions, and its encoder needs k-means clustering
  and a spatial sort that no library on Hex or crates.io provides.

  This is the same shape as every other media type: shell out for the codec,
  own the pipeline.

  ## Install the converter

      npm install -g @playcanvas/splat-transform

  `SplatTools.Transform.available?/0` says whether it is there;
  `SplatTools.Transform.version/0` says which version.

  ## Store the camera, not just the file

  `prepare/3` derives a framing camera and returns it. Persist it next to the
  file. No splat format carries a viewpoint — PlayCanvas's own publish flow
  stores a camera pose rather than a preview image — and without one a viewer
  opens pointing at nothing.

  ## Non-finite values are normal

  Real training output contains NaN, which is why `splat-transform` ships a
  `--filter-nan` flag and why it is on by default here. Bounds computation
  skips non-finite values rather than propagating them.
  """

  alias SplatTools.{Camera, Error, Transform}

  @typedoc "A prepared asset and everything worth recording about it."
  @type asset :: %{
          source: Path.t(),
          sog: Path.t(),
          preview: Path.t() | nil,
          splat_count: non_neg_integer(),
          sh_bands: 0..3,
          bytes_per_splat: pos_integer(),
          source_bytes: non_neg_integer(),
          sog_bytes: non_neg_integer(),
          bounds: Camera.bounds(),
          camera: Camera.t()
        }

  @doc """
  Inspects a splat file from its header alone.

  Cheap on any file, because it reads only the header — worth doing before
  anything that costs minutes.

  See `SplatTools.Inspect.run/1`.
  """
  @spec inspect_file(Ply.source()) :: {:ok, SplatTools.Inspect.t()} | {:error, Error.t()}
  defdelegate inspect_file(source), to: SplatTools.Inspect, as: :run

  @doc "Whether a file is a Gaussian-splat point cloud."
  @spec splat?(Ply.source()) :: boolean()
  defdelegate splat?(source), to: SplatTools.Inspect

  @doc """
  Prepares a splat for web delivery.

  Validates the file, converts it to SOG, computes bounds and a framing
  camera, and reports everything worth persisting.

  ## Options

    * `:name` — base name for outputs, default the source's basename
    * `:sh_bands` — see `SplatTools.Transform.convert/3`
    * `:preview` — also render a `.webp` preview. **Off by default: it needs
      a GPU or a software Vulkan driver**, and failing a whole conversion for
      a thumbnail would be the wrong trade.
    * `:timeout` — milliseconds for the conversion

  ## Examples

      {:ok, asset} = SplatTools.prepare("room.ply", "priv/static/scans")
      {:ok, asset} = SplatTools.prepare("room.ply", "out", sh_bands: 0, preview: true)
  """
  @spec prepare(Path.t(), Path.t(), keyword()) :: {:ok, asset()} | {:error, Error.t()}
  def prepare(source, output_dir, opts \\ []) do
    name = Keyword.get(opts, :name, Path.basename(source, Path.extname(source)))
    sog_path = Path.join(output_dir, name <> ".sog")

    with {:ok, info} <- SplatTools.Inspect.require_splat(source),
         :ok <- ensure_dir(output_dir),
         {:ok, camera_data} <- measure(source),
         {:ok, _} <- Transform.convert(source, sog_path, opts),
         {:ok, preview} <- maybe_preview(source, output_dir, name, camera_data.camera, opts) do
      {:ok, build_asset(source, sog_path, preview, info, camera_data)}
    end
  end

  defp build_asset(source, sog_path, preview, info, camera_data) do
    %{
      source: source,
      sog: sog_path,
      preview: preview,
      splat_count: info.splat_count,
      sh_bands: info.sh_bands,
      bytes_per_splat: info.bytes_per_splat,
      source_bytes: file_size(source),
      sog_bytes: file_size(sog_path),
      bounds: camera_data.bounds,
      camera: camera_data.camera
    }
  end

  @doc """
  Computes bounds and a framing camera without converting anything.

  Reads the positions columnar — packed binaries rather than millions of
  boxed floats — so it stays cheap on a large capture.

  ## Options

  Passed through to `SplatTools.Camera`; `:percentile` (default `0.01`) is the
  one that matters, since stray splats otherwise inflate the bounds.
  """
  @spec measure(Ply.source(), keyword()) ::
          {:ok, %{bounds: Camera.bounds(), camera: Camera.t()}} | {:error, Error.t()}
  def measure(source, opts \\ []) do
    with {:ok, columns} <- read_positions(source),
         {:ok, bounds} <- Camera.bounds(columns, opts) do
      {:ok, %{bounds: bounds, camera: Camera.from_bounds(bounds, opts)}}
    end
  end

  defp read_positions(source) do
    case Ply.columns(source, "vertex") do
      {:ok, columns} -> {:ok, Map.take(columns, ~w(x y z))}
      {:error, error} -> {:error, Error.from_ply(error)}
    end
  end

  defp maybe_preview(source, output_dir, name, camera, opts) do
    if Keyword.get(opts, :preview, false) do
      path = Path.join(output_dir, name <> ".webp")

      case Transform.render_preview(source, path, Keyword.put(opts, :camera, camera)) do
        {:ok, path} -> {:ok, path}
        {:error, _} = error -> error
      end
    else
      {:ok, nil}
    end
  end

  defp ensure_dir(dir) do
    case File.mkdir_p(dir) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error,
         Error.new(:bad_output, detail: "could not create #{dir}: #{:file.format_error(reason)}")}
    end
  end

  defp file_size(path) do
    case File.stat(path) do
      {:ok, %{size: size}} -> size
      _ -> 0
    end
  end

  @doc """
  How much smaller the converted file is, as a ratio.

      iex> SplatTools.compression_ratio(%{source_bytes: 1000, sog_bytes: 100})
      10.0
  """
  @spec compression_ratio(%{source_bytes: non_neg_integer(), sog_bytes: non_neg_integer()}) ::
          float()
  def compression_ratio(%{sog_bytes: 0}), do: 0.0
  def compression_ratio(%{source_bytes: source, sog_bytes: sog}), do: source / sog
end
