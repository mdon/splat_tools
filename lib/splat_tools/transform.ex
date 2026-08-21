defmodule SplatTools.Transform do
  @moduledoc """
  Runs `splat-transform`, the MIT-licensed converter from PlayCanvas.

  This module builds arguments, runs the command, and interprets what comes
  back. It never touches splat data itself — a gigabyte PLY is 4.2 million rows
  and 260 million float extractions, which is not a BEAM workload under any
  strategy, and the encoder it would have to reimplement involves k-means
  clustering and a spatial sort that no Elixir or Rust library provides.

  That is the same shape as every other media type: shell out for the codec,
  own the orchestration.

  ## Install

      npm install -g @playcanvas/splat-transform

  Requires Node 22 or newer. To point at a local install instead of `PATH`:

      config :splat_tools, executable: "./node_modules/.bin/splat-transform"

  ## Running a subprocess properly

  Two things here are less obvious than they look.

  The command runs under a `Port` rather than `System.cmd/3`, because
  `System.cmd/3` has no timeout and a `Task` wrapped around it only makes the
  *waiter* killable — `Task.shutdown/2` returns while the converter keeps
  running, holding its CPU and its output file. A port exposes the OS pid, so
  a timeout can actually signal the process.

  And output is written to a uniquely named temporary file next to the
  destination and renamed on success. A zero exit status is not evidence that
  this invocation produced anything: given an argument it treats as a flag,
  the tool prints something, exits zero, and never reads its input — and a
  stale file left at the destination by an earlier run would otherwise be
  accepted as a fresh result.
  """

  alias SplatTools.Error

  @default_executable "splat-transform"

  # Conversion of a large capture is minutes, not seconds — a 2M-splat scene
  # with full spherical harmonics spends most of its time in k-means. The
  # default is generous because being killed at 95% is worse than waiting.
  @default_timeout :timer.minutes(45)

  @doc """
  The executable this module runs.

  Configurable so a project-local install is reachable:

      config :splat_tools, executable: "./node_modules/.bin/splat-transform"
  """
  @spec executable() :: String.t()
  def executable, do: Application.get_env(:splat_tools, :executable, @default_executable)

  @doc "Whether the converter can be found."
  @spec available?() :: boolean()
  def available?, do: resolve_executable() != nil

  defp resolve_executable do
    name = executable()

    # A configured path with a separator is meant literally, not looked up on
    # PATH — which is the whole point of pointing at ./node_modules/.bin.
    if String.contains?(name, "/") do
      if File.regular?(name), do: Path.expand(name)
    else
      System.find_executable(name)
    end
  end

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

  The output is written to a temporary file beside the destination and renamed
  into place, so a failure never leaves a partial file at `output` and never
  passes off an earlier run's file as this one's work.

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
    with :ok <- check_path(input, "input"),
         :ok <- check_path(output, "output"),
         {:ok, sh} <- sh_args(opts) do
      staged(
        output,
        fn temp ->
          [input] ++ filter_args(opts) ++ sh ++ Keyword.get(opts, :extra_args, []) ++ [temp]
        end,
        opts
      )
    end
  end

  # A path beginning with a dash is indistinguishable from a flag once it is
  # in argv, and `splat-transform` has no `--` separator. Rejecting it here is
  # better than an error from deep inside the tool about something the caller
  # never asked for.
  defp check_path(path, role) when is_binary(path) do
    if String.starts_with?(path, "-") do
      {:error,
       Error.new(:bad_option,
         detail:
           "the #{role} path #{inspect(path)} begins with a dash, which the converter would " <>
             "read as a flag; prefix it with ./ if that is really the filename"
       )}
    else
      :ok
    end
  end

  defp check_path(path, role) do
    {:error,
     Error.new(:bad_option, detail: "the #{role} path must be a string, got #{inspect(path)}")}
  end

  # Writes to a unique sibling and renames on success. The sibling keeps the
  # destination's extension, because the converter picks its output format
  # from it.
  defp staged(output, build_args, opts) do
    temp = temp_sibling(output)
    args = build_args.(temp)

    result =
      with {:ok, _} <- run(args, opts),
           :ok <- confirm_written(temp, args) do
        promote(temp, output, args)
      end

    if match?({:error, _}, result), do: File.rm(temp)
    result
  end

  defp temp_sibling(output) do
    extension = Path.extname(output)
    base = Path.basename(output, extension)
    unique = System.unique_integer([:positive])

    Path.join(Path.dirname(output), "#{base}.tmp-#{unique}#{extension}")
  end

  defp promote(temp, output, args) do
    case File.rename(temp, output) do
      :ok ->
        {:ok, output}

      {:error, reason} ->
        {:error,
         Error.new(:bad_output,
           detail: "could not move the converted file into place: #{:file.format_error(reason)}",
           command: command_line(args)
         )}
    end
  end

  defp filter_args(opts) do
    if Keyword.get(opts, :filter_nan, true), do: ["--filter-nan"], else: []
  end

  defp sh_args(opts) do
    case Keyword.get(opts, :sh_bands) do
      nil ->
        {:ok, []}

      bands when bands in 0..3 ->
        {:ok, ["-H", Integer.to_string(bands)]}

      other ->
        {:error, Error.new(:bad_option, detail: ":sh_bands must be 0..3, got #{inspect(other)}")}
    end
  end

  # A zero exit status is not proof of a file. The tool can consume an
  # argument as a flag, print something, and exit zero without reading its
  # input at all — so the check is that *this* invocation created the
  # temporary path, which nothing else could have.
  defp confirm_written(path, args) do
    case File.stat(path) do
      {:ok, %{size: size}} when size > 0 ->
        :ok

      {:ok, %{size: 0}} ->
        {:error,
         Error.new(:bad_output, detail: "wrote an empty file", command: command_line(args))}

      {:error, reason} ->
        {:error,
         Error.new(:bad_output,
           detail:
             "reported success but wrote no file (#{:file.format_error(reason)}) — " <>
               "an argument may have been read as a flag",
           command: command_line(args)
         )}
    end
  end

  @doc """
  Renders a preview image.

  Output must be `.webp` — the renderer writes nothing else, and a `.png` path
  fails at the tool rather than here.

  ⚠️ **Requires a GPU or a software Vulkan driver.** There is no CPU
  rasterisation path: without a WebGPU device the tool reports *"writeImage
  requires a createDevice function"*. On a headless server that means
  installing `mesa-vulkan-drivers` and `libvulkan1` for llvmpipe.

  ## Options

    * `:camera` — a `SplatTools.Camera` pose. Strongly recommended: the default
      camera is a fixed position that points at nothing in most real scenes.
      Its `fov` is passed through, so the framing the camera was solved for is
      the framing that gets rendered.
    * `:resolution` — `{width, height}`, default `{1024, 576}`.
  """
  @spec render_preview(Path.t(), Path.t(), keyword()) :: {:ok, Path.t()} | {:error, Error.t()}
  def render_preview(input, output, opts \\ []) do
    with :ok <- check_path(input, "input"),
         :ok <- check_path(output, "output"),
         :ok <- check_webp(output),
         {:ok, resolution} <- validate_resolution(Keyword.get(opts, :resolution, {1024, 576})) do
      staged(
        output,
        fn temp ->
          [input, temp, "--resolution", resolution] ++
            filter_args(opts) ++ camera_args(Keyword.get(opts, :camera))
        end,
        opts
      )
    end
  end

  defp check_webp(output) do
    if Path.extname(output) == ".webp" do
      :ok
    else
      {:error,
       Error.new(:bad_option,
         detail:
           "the preview must be .webp — splat-transform writes no other image format, got " <>
             inspect(Path.extname(output))
       )}
    end
  end

  defp validate_resolution({width, height})
       when is_integer(width) and is_integer(height) and width > 0 and height > 0 do
    {:ok, "#{width}x#{height}"}
  end

  defp validate_resolution(other) do
    {:error,
     Error.new(:bad_option,
       detail: ":resolution must be {width, height} of positive integers, got #{inspect(other)}"
     )}
  end

  # The field of view matters as much as the position: the camera is placed at
  # the distance that makes the scene fit a particular angle, and the renderer
  # defaults to 60°, so omitting it renders a framing nobody solved for.
  defp camera_args(nil), do: []

  defp camera_args(%{position: position, target: target} = camera) do
    [
      "--camera-pos",
      SplatTools.Camera.to_arg(position),
      "--camera-target",
      SplatTools.Camera.to_arg(target)
    ] ++ fov_args(Map.get(camera, :fov))
  end

  defp fov_args(nil), do: []
  defp fov_args(fov), do: ["--camera-fov", :erlang.float_to_binary(fov / 1, [:short])]

  @doc """
  Reports per-column statistics as parsed JSON.

  Useful for a quick look, but `SplatTools.Camera.bounds/2` is the better
  source for framing: these are min/max, and a single stray splat inflates
  them enough to ruin a camera.
  """
  @spec stats(Path.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def stats(input, opts \\ []) do
    with :ok <- check_path(input, "input") do
      args = [input, "null", "--stats", "json"]

      with {:ok, output} <- run(args, opts) do
        decode_json(output, args)
      end
    end
  end

  defp decode_json(output, args) do
    case extract_json(output) do
      nil ->
        {:error,
         Error.new(:bad_output,
           detail: "no JSON value in the output",
           command: command_line(args),
           output: output
         )}

      decoded ->
        {:ok, decoded}
    end
  end

  @doc """
  Pulls the JSON value out of decorated command output.

  The payload is sandwiched between a version banner and a summary line, so it
  is neither at the start nor at the end. Every balanced candidate is tried
  and the largest one that actually parses wins — taking the first `{` finds
  `{v1.2}` in the banner, and taking everything after it swallows the summary.

  Returns the decoded value, or `nil` if nothing in the output is JSON.
  """
  @spec extract_json(String.t()) :: term() | nil
  def extract_json(output) do
    output
    |> candidate_spans()
    |> Enum.map(fn {start, stop} -> binary_part(output, start, stop - start + 1) end)
    |> Enum.sort_by(&byte_size/1, :desc)
    |> Enum.find_value(fn candidate ->
      case Jason.decode(candidate) do
        {:ok, decoded} -> decoded
        {:error, _} -> nil
      end
    end)
  end

  defp candidate_spans(output) do
    for start <- 0..(byte_size(output) - 1)//1,
        :binary.at(output, start) in [?{, ?[],
        stop = balanced_end(output, start),
        stop != nil,
        do: {start, stop}
  end

  # Walks from an opening bracket to its match, tracking nesting and skipping
  # anything inside a string, so a brace in a JSON string value cannot end the
  # scan early.
  defp balanced_end(output, start), do: scan(output, start, 0, false, false)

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
      char when char in [?{, ?[] -> scan(output, index + 1, depth + 1, false, false)
      char when char in [?}, ?]] and depth == 1 -> index
      char when char in [?}, ?]] -> scan(output, index + 1, depth - 1, false, false)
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
    case resolve_executable() do
      nil ->
        {:error,
         Error.new(:tool_missing,
           detail:
             "looked for #{inspect(executable())} — install it with: " <>
               "npm install -g @playcanvas/splat-transform (needs Node 22+)"
         )}

      path ->
        execute(path, args, Keyword.get(opts, :timeout, @default_timeout))
    end
  end

  # A Port rather than System.cmd/3, so the OS process can be signalled on
  # timeout. Wrapping System.cmd in a Task only makes the waiting BEAM process
  # killable; the converter keeps running, keeps its CPU, and keeps writing.
  defp execute(path, args, timeout) do
    port =
      Port.open({:spawn_executable, path}, [
        :binary,
        :exit_status,
        :hide,
        :stderr_to_stdout,
        args: args
      ])

    deadline = System.monotonic_time(:millisecond) + timeout

    collect(port, args, deadline, [])
  end

  defp collect(port, args, deadline, chunks) do
    remaining = deadline - System.monotonic_time(:millisecond)

    receive do
      {^port, {:data, chunk}} ->
        collect(port, args, deadline, [chunk | chunks])

      {^port, {:exit_status, 0}} ->
        {:ok, output(chunks)}

      {^port, {:exit_status, status}} ->
        {:error,
         Error.new(:conversion_failed,
           command: command_line(args),
           exit_status: status,
           output: output(chunks)
         )}
    after
      max(remaining, 0) ->
        kill(port)

        {:error,
         Error.new(:timeout,
           detail: "exceeded #{div(deadline_span(deadline), 1000)}s",
           command: command_line(args),
           output: output(chunks)
         )}
    end
  end

  defp deadline_span(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0) + 1

  # Closing the port only closes the pipe; the child goes on running. The OS
  # pid has to be signalled directly, and it is read before the close because
  # the port is gone afterwards.
  defp kill(port) do
    os_pid = with {:os_pid, pid} <- Port.info(port, :os_pid), do: pid

    safe_close(port)

    if is_integer(os_pid) do
      System.cmd("kill", ["-KILL", Integer.to_string(os_pid)], stderr_to_stdout: true)
    end

    :ok
  end

  defp safe_close(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp output(chunks), do: chunks |> Enum.reverse() |> IO.iodata_to_binary()

  # Quoted so the reported command can actually be pasted into a shell — a
  # path with a space in it is otherwise two arguments when it is read back.
  defp command_line(args), do: Enum.map_join([executable() | args], " ", &quote_arg/1)

  defp quote_arg(arg) do
    if Regex.match?(~r/\A[A-Za-z0-9_@%+=:,.\/-]+\z/, arg) do
      arg
    else
      "'" <> String.replace(arg, "'", ~S('"'"')) <> "'"
    end
  end
end
