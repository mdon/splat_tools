defmodule SplatTools do
  @moduledoc """
  Server-side toolkit for 3D Gaussian splat assets.

  Takes what a splat trainer produces — a large PLY — and turns it into
  something a browser can load, plus the metadata an application needs to
  store alongside it.

      {:ok, asset} = SplatTools.prepare("capture.ply", "priv/static/scans")

      asset.sog                 #=> "priv/static/scans/capture.sog"
      asset.source_splat_count  #=> 1_284_331
      asset.camera              #=> %{position: {…}, target: {…}, fov: 50.0}

  ## What runs where

  Elixir owns decisions and records; the bytes are somebody else's job.
  Validation, argument construction, metadata extraction, camera framing and
  error reporting are here. Compression is `splat-transform`, the MIT-licensed
  converter from PlayCanvas — a gigabyte PLY is 4.2 million rows and 260
  million float extractions, and its encoder needs k-means clustering and a
  spatial sort that no library on Hex or crates.io provides.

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
  drops the whole splat when any of its coordinates is non-finite, matching
  what the converter does, so the camera frames the geometry that actually
  ends up in the file.
  """

  alias SplatTools.{Camera, Error, Transform}

  @typedoc """
  A prepared asset and everything worth recording about it.

  `source_splat_count`, `sh_coefficients` and `bytes_per_splat` describe the
  **source** file, which is the only thing that can be known without decoding
  the output again. With `nan_filtered` true — the default — the delivered
  file holds no more splats than that, and usually fewer.

  `bounds` and `camera` describe the source geometry too, so passing a
  transforming flag through `:extra_args` will move the output out from under
  them.
  """
  @type asset :: %{
          source: Path.t(),
          sog: Path.t(),
          preview: Path.t() | nil,
          preview_error: Error.t() | nil,
          source_splat_count: non_neg_integer(),
          nan_filtered: boolean(),
          sh_bands: 0..3,
          sh_coefficients: non_neg_integer(),
          bytes_per_splat: pos_integer() | :variable,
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

    * `:name` — base name for outputs, default the source's basename. A plain
      filename: anything with a path separator is refused, since it would
      place the output outside `output_dir`.
    * `:sh_bands` — see `SplatTools.Transform.convert/3`
    * `:preview` — also render a `.webp` preview, from the converted file.
      **Off by default: it needs a GPU or a software Vulkan driver.** A preview
      that fails does not fail the conversion — that would be the wrong trade,
      and it would mean discarding a finished `.sog` over a thumbnail. The
      asset comes back with `preview: nil` and the reason in `preview_error`.
    * `:timeout` — milliseconds for the conversion
    * `:percentile`, `:fov`, `:margin`, `:elevation` — camera framing, see
      `SplatTools.Camera`

  ## Examples

      {:ok, asset} = SplatTools.prepare("room.ply", "priv/static/scans")
      {:ok, asset} = SplatTools.prepare("room.ply", "out", sh_bands: 0, preview: true)
  """
  @spec prepare(Path.t(), Path.t(), keyword()) :: {:ok, asset()} | {:error, Error.t()}
  def prepare(source, output_dir, opts \\ []) do
    with {:ok, name} <- output_name(source, opts),
         {:ok, info} <- SplatTools.Inspect.require_splat(source),
         :ok <- ensure_dir(output_dir),
         {:ok, camera_data} <- measure(source, opts),
         sog_path = Path.join(output_dir, name <> ".sog"),
         {:ok, _} <- Transform.convert(source, sog_path, opts) do
      finish(source, sog_path, output_dir, name, info, camera_data, opts)
    end
  end

  # The preview is rendered from the converted file rather than the source, so
  # it shows what will actually be served — and so it inherits the NaN
  # filtering the conversion already did instead of meeting the dirty data
  # again.
  #
  # A preview failure does not fail the conversion. The option's own
  # documentation says failing a whole conversion for a thumbnail would be the
  # wrong trade, and the alternative turned out to be worse than untidy: the
  # conversion has already replaced whatever was at the destination, so
  # deleting it on a preview failure destroys a deliverable that existed
  # before the call. The error travels in the asset instead of being swallowed.
  defp finish(source, sog_path, output_dir, name, info, camera_data, opts) do
    {preview, preview_error} =
      case maybe_preview(sog_path, output_dir, name, camera_data.camera, opts) do
        {:ok, preview} -> {preview, nil}
        {:error, error} -> {nil, error}
      end

    {:ok,
     source
     |> build_asset(sog_path, preview, info, camera_data, opts)
     |> Map.put(:preview_error, preview_error)}
  end

  # A name is a filename, not a path. `name: "../../elsewhere"` would
  # otherwise write outside output_dir entirely.
  defp output_name(source, opts) do
    name = Keyword.get(opts, :name, Path.basename(source, Path.extname(source)))

    cond do
      not is_binary(name) or name == "" ->
        {:error,
         Error.new(:bad_option, detail: ":name must be a non-empty string, got #{inspect(name)}")}

      Path.basename(name) != name or name in [".", ".."] ->
        {:error,
         Error.new(:bad_option,
           detail:
             ":name must be a plain filename with no path separators, got #{inspect(name)} — " <>
               "it would place the output outside the directory given"
         )}

      true ->
        {:ok, name}
    end
  end

  defp build_asset(source, sog_path, preview, info, camera_data, opts) do
    %{
      source: source,
      sog: sog_path,
      preview: preview,
      source_splat_count: info.splat_count,
      nan_filtered: Keyword.get(opts, :filter_nan, true),
      # `-H n` caps the bands rather than setting them, so asking for 3 from a
      # file that carries 0 still produces 0. Reporting the request would put
      # a number in the caller's database that the file does not support.
      sh_bands: min(Keyword.get(opts, :sh_bands, info.sh_bands), info.sh_bands),
      sh_coefficients: info.sh_coefficients,
      bytes_per_splat: info.bytes_per_splat,
      source_bytes: file_size(source),
      sog_bytes: file_size(sog_path),
      bounds: camera_data.bounds,
      camera: camera_data.camera
    }
  end

  @doc """
  Computes bounds and a framing camera without converting anything.

  Reads only the position columns, packed — a capture carries around sixty
  properties and this needs three, so the other fifty-seven are never decoded.
  The three that are still become a list of floats per axis, which is the cost
  of sorting for a percentile: budget roughly 140 bytes per splat, so a
  4-million-splat capture peaks near 600 MB.

  ## Options

  Passed to `SplatTools.Camera`; `:percentile` (default `0.01`) is the one
  that matters, since stray splats otherwise inflate the bounds.
  """
  @spec measure(Ply.source(), keyword()) ::
          {:ok, %{bounds: Camera.bounds(), camera: Camera.t()}} | {:error, Error.t()}
  def measure(source, opts \\ []) do
    with {:ok, columns} <- read_positions(source),
         {:ok, bounds} <- Camera.bounds(columns, opts),
         {:ok, camera} <- Camera.from_bounds(bounds, opts) do
      {:ok, %{bounds: bounds, camera: camera}}
    end
  end

  defp read_positions(source) do
    case Ply.columns(source, "vertex", properties: ~w(x y z)) do
      {:ok, columns} -> {:ok, columns}
      {:error, error} -> {:error, Error.from_ply(error)}
    end
  end

  defp maybe_preview(input, output_dir, name, camera, opts) do
    if Keyword.get(opts, :preview, false) do
      path = Path.join(output_dir, name <> ".webp")

      Transform.render_preview(input, path, Keyword.put(opts, :camera, camera))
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
