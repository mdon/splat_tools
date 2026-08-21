defmodule SplatTools.Transform do
  @moduledoc """
  Runs `splat-transform`, the MIT-licensed converter from PlayCanvas.

  This module builds arguments, runs the command, and interprets what comes
  back. It never touches splat data itself — a gigabyte PLY is 4.2 million
  rows and 260 million float extractions, which is not a BEAM workload under
  any strategy, and the encoder it would have to reimplement involves k-means
  clustering and a spatial sort that no Elixir or Rust library provides.

  That is the same shape as every other media type: shell out for the codec,
  own the orchestration.

  ## Install

      npm install -g @playcanvas/splat-transform

  Requires Node 22 or newer.
  """

  alias SplatTools.Error

  @executable "splat-transform"

  # Conversion of a large capture is minutes, not seconds — a 2M-splat scene
  # with full spherical harmonics spends most of its time in k-means. The
  # default is generous because being killed at 95% is worse than waiting.
  @default_timeout :timer.minutes(45)

  @doc "Whether `splat-transform` is on `PATH`."
  @spec available?() :: boolean()
  def available?, do: System.find_executable(@executable) != nil

  @doc """
  The installed version, or `{:error, _}` if the tool is missing.
  """
  @spec version() :: {:ok, String.t()} | {:error, Error.t()}
  def version do
    with {:ok, output} <- run(["--version"], timeout: :timer.seconds(30)) do
      case Regex.run(~r/(\d+\.\d+\.\d+)/, output) do
        [_, version] -> {:ok, version}
        _ -> {:ok, String.trim(output)}
      end
    end
  end

  @doc """
  Converts a splat file to another format, chosen by the output extension.

  `.sog` is the web delivery format — roughly 45× smaller than the source PLY
  on a real capture, and readable by browser viewers.

  ## Options

    * `:sh_bands` — spherical-harmonic bands to keep, `0..3`. Dropping them is
      a **build-time** optimisation far more than a bandwidth one: SOG's
      palette already compresses SH to about 2 bytes per splat, so `0` makes
      encoding roughly 25× faster while the file shrinks only about a quarter.
    * `:filter_nan` — drop splats with non-finite values. Real training output
      contains them. Defaults to `true`.
    * `:timeout` — milliseconds, default 45 minutes.
    * `:extra_args` — appended verbatim, for flags this wrapper does not model.

  ## Examples

      SplatTools.Transform.convert("capture.ply", "capture.sog")
      SplatTools.Transform.convert("capture.ply", "lite.sog", sh_bands: 0)
  """
  @spec convert(Path.t(), Path.t(), keyword()) :: {:ok, Path.t()} | {:error, Error.t()}
  def convert(input, output, opts \\ []) do
    args =
      [input] ++
        filter_args(opts) ++
        sh_args(opts) ++
        Keyword.get(opts, :extra_args, []) ++
        [output]

    with {:ok, _output} <- run(args, opts) do
      confirm_written(output, args)
    end
  end

  defp filter_args(opts) do
    if Keyword.get(opts, :filter_nan, true), do: ["--filter-nan"], else: []
  end

  defp sh_args(opts) do
    case Keyword.get(opts, :sh_bands) do
      nil -> []
      bands when bands in 0..3 -> ["-H", Integer.to_string(bands)]
      other -> raise ArgumentError, ":sh_bands must be 0..3, got #{inspect(other)}"
    end
  end

  # A zero exit status is not proof of a file: a converter can decline to
  # write and still succeed, and an empty file downstream is far more
  # confusing than a failure here.
  defp confirm_written(output, args) do
    case File.stat(output) do
      {:ok, %{size: size}} when size > 0 ->
        {:ok, output}

      {:ok, %{size: 0}} ->
        {:error,
         Error.new(:bad_output,
           detail: "wrote an empty file at #{output}",
           command: command_line(args)
         )}

      {:error, reason} ->
        {:error,
         Error.new(:bad_output,
           detail: "reported success but no file exists at #{output} (#{inspect(reason)})",
           command: command_line(args)
         )}
    end
  end

  @doc """
  Renders a preview image.

  Output must be `.webp` — the renderer writes nothing else, and a `.png`
  path fails at the tool rather than here.

  ⚠️ **Requires a GPU or a software Vulkan driver.** There is no CPU
  rasterisation path: without a WebGPU device the tool reports
  *"writeImage requires a createDevice function"*. On a headless server that
  means installing `mesa-vulkan-drivers` and `libvulkan1` for llvmpipe.

  ## Options

    * `:camera` — a `SplatTools.Camera` pose. Strongly recommended: the
      default camera is a fixed position that points at nothing in most real
      scenes.
    * `:resolution` — `{width, height}`, default `{1024, 576}`.
  """
  @spec render_preview(Path.t(), Path.t(), keyword()) :: {:ok, Path.t()} | {:error, Error.t()}
  def render_preview(input, output, opts \\ []) do
    if Path.extname(output) != ".webp" do
      raise ArgumentError,
            "preview output must be .webp — splat-transform writes no other image format, " <>
              "got #{inspect(Path.extname(output))}"
    end

    {width, height} = Keyword.get(opts, :resolution, {1024, 576})

    args =
      [input, output, "--resolution", "#{width}x#{height}"] ++
        camera_args(Keyword.get(opts, :camera))

    with {:ok, _} <- run(args, opts) do
      confirm_written(output, args)
    end
  end

  defp camera_args(nil), do: []

  defp camera_args(%{position: position, target: target}) do
    [
      "--camera-pos",
      SplatTools.Camera.to_arg(position),
      "--camera-target",
      SplatTools.Camera.to_arg(target)
    ]
  end

  @doc """
  Reports per-column statistics as parsed JSON.

  Useful for a quick look, but `SplatTools.Camera.bounds/2` is the better
  source for framing: these are min/max, and a single stray splat inflates
  them enough to ruin a camera.
  """
  @spec stats(Path.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def stats(input, opts \\ []) do
    args = [input, "null", "--stats", "json"]

    with {:ok, output} <- run(args, opts) do
      decode_json(output, args)
    end
  end

  defp decode_json(output, args) do
    case extract_json(output) do
      nil ->
        {:error,
         Error.new(:bad_output,
           detail: "no JSON object in the output",
           command: command_line(args),
           output: output
         )}

      json ->
        case Jason.decode(json) do
          {:ok, decoded} ->
            {:ok, decoded}

          {:error, error} ->
            {:error,
             Error.new(:bad_output,
               detail: "output was not valid JSON: #{Exception.message(error)}",
               command: command_line(args),
               output: output
             )}
        end
    end
  end

  # The JSON is sandwiched between a version banner and a summary line
  # ("· 4 gaussians · 0 SH bands"), so it is neither at the start of the
  # output nor at the end. Taking everything after the first brace pulls in
  # that trailing text and fails to parse.
  #
  # Braces are counted rather than searching for the last one, and quoted
  # strings are skipped, so a brace inside a JSON string value cannot end the
  # scan early.
  @doc false
  @spec extract_json(String.t()) :: String.t() | nil
  def extract_json(output) do
    case :binary.match(output, "{") do
      :nomatch -> nil
      {start, _} -> scan_object(output, start)
    end
  end

  defp scan_object(output, start) do
    case scan(output, start, 0, false, false) do
      nil -> nil
      stop -> binary_part(output, start, stop - start + 1)
    end
  end

  defp scan(output, index, _depth, _in_string?, _escaped?) when index >= byte_size(output),
    do: nil

  defp scan(output, index, depth, in_string?, true),
    do: scan(output, index + 1, depth, in_string?, false)

  defp scan(output, index, depth, true, false), do: scan_in_string(output, index, depth)
  defp scan(output, index, depth, false, false), do: scan_in_code(output, index, depth)

  defp scan_in_string(output, index, depth) do
    case :binary.at(output, index) do
      ?\\ -> scan(output, index + 1, depth, true, true)
      ?" -> scan(output, index + 1, depth, false, false)
      _ -> scan(output, index + 1, depth, true, false)
    end
  end

  defp scan_in_code(output, index, depth) do
    case :binary.at(output, index) do
      ?" -> scan(output, index + 1, depth, true, false)
      ?{ -> scan(output, index + 1, depth + 1, false, false)
      ?} when depth == 1 -> index
      ?} -> scan(output, index + 1, depth - 1, false, false)
      _ -> scan(output, index + 1, depth, false, false)
    end
  end

  @doc """
  Runs `splat-transform` with the given arguments.

  Exposed because this wrapper does not model every flag, and shelling out to
  a tool you cannot reach past is worse than no wrapper.
  """
  @spec run([String.t()], keyword()) :: {:ok, String.t()} | {:error, Error.t()}
  def run(args, opts \\ []) do
    if available?() do
      execute(args, Keyword.get(opts, :timeout, @default_timeout))
    else
      {:error,
       Error.new(:tool_missing,
         detail: "install it with: npm install -g @playcanvas/splat-transform (needs Node 22+)"
       )}
    end
  end

  # System.cmd/3 has no timeout, and a hung converter would otherwise pin an
  # Oban worker forever, so the call runs in a task that can be killed.
  defp execute(args, timeout) do
    task =
      Task.async(fn ->
        System.cmd(@executable, args, stderr_to_stdout: true)
      end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {output, 0}} ->
        {:ok, output}

      {:ok, {output, status}} ->
        {:error,
         Error.new(:conversion_failed,
           command: command_line(args),
           exit_status: status,
           output: output
         )}

      nil ->
        {:error,
         Error.new(:timeout,
           detail: "exceeded #{div(timeout, 1000)}s",
           command: command_line(args)
         )}

      {:exit, reason} ->
        {:error,
         Error.new(:conversion_failed,
           detail: "the command exited: #{inspect(reason)}",
           command: command_line(args)
         )}
    end
  end

  defp command_line(args), do: Enum.join([@executable | args], " ")
end
