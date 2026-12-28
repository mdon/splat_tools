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

  And output is written into a temporary *directory* beside the destination and
  moved into place on success. A zero exit status is not evidence that this
  invocation produced anything: given an argument it treats as a flag, the tool
  prints something, exits zero, and never reads its input — and a stale file
  left at the destination by an earlier run would otherwise be accepted as a
  fresh result.

  A directory rather than a renamed file because the converter picks its format
  from the *whole* filename: `.compressed.ply` is not `.ply`, and `meta.json`
  is a third format that writes `.webp` files beside itself. Renaming to stage
  changes the name, which silently changes the format.

  Note that `convert/3` replaces whatever is at the destination. Files an
  earlier run wrote under *other* names are not removed — converting to
  `meta.json` twice with different settings can leave an orphan from the first.
  """

  alias SplatTools.Error

  @default_executable "splat-transform"

  # Conversion of a large capture is minutes, not seconds — a 2M-splat scene
  # with full spherical harmonics spends most of its time in k-means. The
  # default is generous because being killed at 95% is worse than waiting.
  @default_timeout :timer.minutes(45)

  # Named so leftovers can be recognised and swept — see `sweep_staging/2`.
  @staging_prefix ".splat_tools-"

  # Where a file already at the destination is kept while it is replaced,
  # so a failed promotion can put it back.
  @backup_name ".replaced"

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
    #
    # It must be *executable*, not merely present. `File.regular?/1` says yes
    # to a file whose executable bit is gone — which happens to anything that
    # has been through a zip, or copied by a tool that does not preserve
    # modes. `available?/0` then reported the tool as ready and every call
    # raised :eacces out of a function that promises an error tuple.
    #
    # `System.find_executable/1` already applies this test on the PATH branch,
    # so this only brings the configured branch in line with it.
    cond do
      not is_binary(name) -> nil
      String.contains?(name, "/") -> if executable_file?(name), do: Path.expand(name)
      true -> System.find_executable(name)
    end
  end

  # A configured path that exists but cannot be executed is a different
  # problem from one that is absent, and "install it with npm" is unhelpful
  # advice for a file that is already sitting there.
  defp missing_detail(name) do
    cond do
      not is_binary(name) ->
        ":executable must be a string, got #{inspect(name)}"

      String.contains?(name, "/") and File.exists?(name) ->
        "#{name} exists but is not executable — try: chmod +x #{name}"

      true ->
        "looked for #{inspect(name)} — install it with: " <>
          "npm install -g @playcanvas/splat-transform (needs Node 22+)"
    end
  end

  # Any of the three execute bits — the process may be the owner, in the
  # group, or neither, and guessing which is more work than letting the
  # attempt fail informatively.
  @execute_bits 0o111

  defp executable_file?(path) do
    case File.stat(path) do
      {:ok, %{type: :regular, mode: mode}} -> Bitwise.band(mode, @execute_bits) != 0
      _otherwise -> false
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

  `.sog` is the web delivery format — typically 15–20× smaller than the source PLY
  on a real capture, and readable by browser viewers.

  The output is staged in a temporary directory beside the destination and
  moved into place only once it is complete, so a failure never leaves a
  partial file at `output` and never passes off an earlier run's file as this
  one's work. An existing file at `output` is replaced.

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

  # Staged through a temporary *directory* rather than a renamed sibling, so
  # the output keeps the exact filename the caller asked for.
  #
  # That matters more than it sounds. `splat-transform` chooses its format
  # from the whole name, not the last extension: `.compressed.ply` is a
  # different format from `.ply`, and `meta.json` is a third that also writes
  # `.webp` files beside itself. Any scheme that renames the file — inserting
  # a token before the extension — silently produces the wrong format for the
  # first, and cannot move the sidecars for the second. A directory sidesteps
  # both: the tool sees the real name, and everything it writes is collected.
  #
  # The directory is created inside the destination's own, so promoting is a
  # rename on the same filesystem rather than a copy.
  defp staged(output, build_args, opts) do
    destination = Path.dirname(output)
    staging = staging_dir(destination)
    temp = Path.join(staging, Path.basename(output))
    args = build_args.(temp)

    try do
      with :ok <- prepare_staging(staging, args),
           {:ok, _} <- run(args, opts),
           :ok <- confirm_written(temp, args) do
        promote(staging, destination, output, args)
      end
    after
      # `after` rather than a check on the result, so an ordinary failure or a
      # raise cleans up. It does **not** run when the calling process is
      # killed outright — nothing does — so a `kill` mid-conversion leaves the
      # directory behind. That is what `sweep_staging/1` is for.
      File.rm_rf(staging)
    end
  end

  # The OS pid is in the name because `System.unique_integer/1` is node-local:
  # two releases converting into the same directory draw from the same small
  # range and pick the same numbers.
  defp staging_dir(destination) do
    Path.join(
      destination,
      "#{@staging_prefix}#{:os.getpid()}-#{System.unique_integer([:positive])}"
    )
  end

  defp prepare_staging(staging, args) do
    case File.mkdir_p(staging) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error,
         Error.new(:bad_output,
           detail: "could not create a staging directory: #{:file.format_error(reason)}",
           command: command_line(args)
         )}
    end
  end

  # Everything the tool wrote is moved, not just the named output: a
  # `meta.json` conversion also emits `.webp` files beside it, and leaving
  # those in the staging directory would delete them with it.
  #
  # Anything already at the destination is moved aside first, and put back if
  # a later rename fails. Rolling the *new* files back into staging is not
  # enough and is in fact worse than doing nothing: staging is deleted when
  # the conversion ends, so a half-completed promotion that rolled back left
  # the destination missing a file it had before the call. An asset that is
  # merely stale is recoverable; one with a hole in it is not.
  defp promote(staging, destination, output, args) do
    with {:ok, names} <- list_staged(staging, args),
         :ok <- check_destinations(names, destination, args),
         {:ok, backups} <- backup_dir(staging, args) do
      move_all(names, staging, destination, backups, output, args)
    end
  end

  defp list_staged(staging, args) do
    case File.ls(staging) do
      {:ok, names} ->
        {:ok, names}

      {:error, reason} ->
        {:error,
         Error.new(:bad_output,
           detail: "could not read the staging directory: #{:file.format_error(reason)}",
           command: command_line(args)
         )}
    end
  end

  # Inside the staging directory, so it is removed with it and a rename into
  # or out of it stays on one filesystem.
  defp backup_dir(staging, args) do
    path = Path.join(staging, @backup_name)

    case File.mkdir_p(path) do
      :ok ->
        {:ok, path}

      {:error, reason} ->
        {:error,
         Error.new(:bad_output,
           detail: "could not prepare for replacement: #{:file.format_error(reason)}",
           command: command_line(args)
         )}
    end
  end

  # A destination that is a directory can never be replaced by a rename, and
  # saying so before anything moves gives a far better message than the errno
  # would. It is not the only way a rename can fail — a locked or immutable
  # file passes this and fails later — which is why the rollback below has to
  # be correct rather than merely present.
  defp check_destinations(names, destination, args) do
    Enum.reduce_while(names, :ok, fn name, :ok ->
      path = Path.join(destination, name)

      case File.lstat(path) do
        {:ok, %{type: :directory}} ->
          {:halt,
           {:error,
            Error.new(:bad_output,
              detail: "cannot write #{path}: a directory already exists there",
              command: command_line(args)
            )}}

        _absent_or_replaceable ->
          {:cont, :ok}
      end
    end)
  end

  defp move_all(names, staging, destination, backups, output, args) do
    names
    |> Enum.reject(&(&1 == @backup_name))
    |> Enum.reduce_while({:ok, []}, fn name, {:ok, done} ->
      case promote_one(name, staging, destination, backups) do
        :ok -> {:cont, {:ok, [name | done]}}
        {:error, reason} -> {:halt, {:error, reason, name, done}}
      end
    end)
    |> case do
      {:ok, _done} ->
        {:ok, output}

      {:error, reason, failed, done} ->
        Enum.each(done, &undo_one(&1, staging, destination, backups))
        restore_backup(failed, destination, backups)

        {:error,
         Error.new(:bad_output,
           detail: "could not move the converted files into place: #{:file.format_error(reason)}",
           command: command_line(args)
         )}
    end
  end

  # The FAILING name is its own case, and the first version of this rollback
  # forgot it entirely: it undid `done` — which by construction excludes the
  # name that failed — so when the stash had succeeded and the forward rename
  # then failed, the original sat stranded in the staging directory's backup
  # folder, and the `after` block's rm_rf destroyed it. A failure that
  # *removed* a pre-existing file, silently.
  #
  # A full undo_one would be wrong here: when the *stash* was what failed, the
  # target still holds the original, and undo's first move would hand it to
  # the rm_rf. Restoring the backup alone is right in both shapes — no backup
  # means the original never moved (rename fails ENOENT, ignored); a backup
  # means the target is empty and the original goes back.
  defp restore_backup(name, destination, backups) do
    _ = File.rename(Path.join(backups, name), Path.join(destination, name))
    :ok
  end

  # Move the existing file aside before overwriting it, so there is something
  # to put back.
  defp promote_one(name, staging, destination, backups) do
    target = Path.join(destination, name)

    with :ok <- stash(target, Path.join(backups, name)) do
      File.rename(Path.join(staging, name), target)
    end
  end

  # Renames unconditionally and treats "nothing there" as already stashed.
  # The previous guard was `File.exists?/1`, which follows symlinks — so a
  # dangling link at the destination counted as absent, was never stashed,
  # and a rollback could not put it back. rename/2 operates on the link
  # itself, so this handles files and links alike.
  defp stash(target, backup) do
    case File.rename(target, backup) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, _reason} = error -> error
    end
  end

  # Undone in the reverse of how it was done: take this run's file back out,
  # then restore whatever was there before. Failures are ignored because there
  # is nothing left to try, and the error already being returned is the one
  # worth reporting.
  defp undo_one(name, staging, destination, backups) do
    target = Path.join(destination, name)

    _ = File.rename(target, Path.join(staging, name))
    # Unconditional for the same symlink reason as stash/2: a stashed
    # relative link dangles from the backup directory, so File.exists? said
    # false and the restore was skipped. ENOENT (no backup) is simply ignored.
    _ = File.rename(Path.join(backups, name), target)
    :ok
  end

  @doc """
  Removes staging directories left behind in `directory`.

  Output is staged through a hidden directory that is deleted when the
  conversion ends, however it ends — except when the calling process is killed
  outright, because no cleanup runs then. Those leftovers accumulate with
  nothing to collect them, so call this at startup, or on a schedule, for any
  directory conversions write into.

  Only directories older than `:older_than` milliseconds are removed, default
  one hour. That is not a nicety: a conversion of a large capture runs for
  minutes, and a sweep with no age limit deletes the staging directory out
  from under one that is still running — which then fails, reporting that it
  wrote no file.

  Returns the number of directories removed.

      SplatTools.Transform.sweep_staging("priv/static/scans")
      SplatTools.Transform.sweep_staging("priv/static/scans", older_than: :timer.hours(6))
  """
  @spec sweep_staging(Path.t(), keyword()) :: non_neg_integer()
  def sweep_staging(directory, opts \\ []) do
    older_than = Keyword.get(opts, :older_than, :timer.hours(1))
    cutoff = System.system_time(:second) - div(older_than, 1000)

    case File.ls(directory) do
      {:ok, names} ->
        names
        |> Enum.filter(&String.starts_with?(&1, @staging_prefix))
        |> Enum.map(&Path.join(directory, &1))
        |> Enum.filter(&stale_staging_dir?(&1, cutoff))
        |> Enum.count(&match?({:ok, _}, File.rm_rf(&1)))

      {:error, _reason} ->
        0
    end
  end

  # A directory, not a file that merely shares the prefix — and old enough
  # that nothing can still be writing into it. `lstat` rather than `stat` so a
  # symlink is judged on itself and never followed into someone else's tree.
  defp stale_staging_dir?(path, cutoff) do
    case File.lstat(path, time: :posix) do
      # Inclusive, so `older_than: 0` means "everything" rather than
      # "everything except what was made this second".
      {:ok, %{type: :directory, mtime: mtime}} -> mtime <= cutoff
      _otherwise -> false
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
      with {:ok, camera} <- camera_args(Keyword.get(opts, :camera)) do
        staged(output, preview_args(input, resolution, camera, opts), opts)
      end
    end
  end

  defp preview_args(input, resolution, camera, opts) do
    fn temp ->
      [input, temp, "--resolution", resolution] ++ filter_args(opts) ++ camera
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
  defp camera_args(nil), do: {:ok, []}

  defp camera_args(%{position: {_, _, _} = position, target: {_, _, _} = target} = camera) do
    {:ok,
     [
       "--camera-pos",
       SplatTools.Camera.to_arg(position),
       "--camera-target",
       SplatTools.Camera.to_arg(target)
     ] ++ fov_args(Map.get(camera, :fov))}
  end

  # Every other invalid option in this module returns {:error, %Error{}}, and
  # this one now does too. Raising a different exception than before is not a
  # fix — the caller still cannot handle it the way it handles everything else.
  defp camera_args(other) do
    {:error,
     Error.new(:bad_option,
       detail:
         ":camera must have :position and :target as {x, y, z} tuples, got #{inspect(other)}"
     )}
  end

  defp fov_args(fov) when is_number(fov) do
    ["--camera-fov", :erlang.float_to_binary(fov / 1, [:short])]
  end

  defp fov_args(_fov), do: []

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
  # Largest-first, so the real payload beats an empty `{}` in a debug line.
  #
  # Bounded by cumulative bytes rather than a count of candidates. Deeply
  # nested output produces a span per bracket, and decoding all of them is the
  # same quadratic trap in another shape — but a fixed count is the wrong
  # bound: thirty steps of an ASCII progress bar are thirty tiny candidates,
  # and a limit of twenty would step past the payload behind them. A byte
  # budget skips cheaply over small fragments and still stops before the work
  # becomes unbounded.
  @max_json_bytes 8 * 1024 * 1024

  @spec extract_json(String.t()) :: term() | nil
  def extract_json(output) do
    output
    |> candidate_spans()
    |> Enum.sort_by(fn {start, stop} -> start - stop end)
    |> decode_within_budget(output, @max_json_bytes)
  end

  defp decode_within_budget([], _output, _budget), do: nil

  defp decode_within_budget([{start, stop} | rest], output, budget) do
    length = stop - start + 1

    if length > budget do
      # Skipped, not abandoned. Candidates are largest-first, so an oversized
      # one at the front is exactly when the payload is still behind it —
      # returning nil there loses a value that was present and affordable.
      decode_within_budget(rest, output, budget)
    else
      case output |> binary_part(start, length) |> decode_candidate() do
        {:ok, decoded} -> decoded
        :error -> decode_within_budget(rest, output, budget - length)
      end
    end
  end

  # Jason, the decoder before Elixir's JSON, refused integers over 1024
  # digits. Elixir's JSON has no limit, and one of about 1.3 million digits
  # raises SystemLimitError, which escaped this function's `term() | nil`
  # contract. The limit is kept: such a candidate is simply not the payload.
  @max_integer_digits 1024

  # decode/3 rather than decode/1 to check each integer before conversion. It
  # returns trailing bytes instead of failing on them; a candidate is a
  # balanced span, so anything left over means it was not one JSON value.
  defp decode_candidate(candidate) do
    case JSON.decode(candidate, nil, integer: &bounded_integer/1) do
      {decoded, nil, ""} -> {:ok, decoded}
      _error_or_trailing_bytes -> :error
    end
  catch
    :splat_tools_integer_too_long -> :error
  end

  defp bounded_integer(text) do
    digits = byte_size(text) - if(String.starts_with?(text, "-"), do: 1, else: 0)
    if digits > @max_integer_digits, do: throw(:splat_tools_integer_too_long)
    String.to_integer(text)
  end

  # One left-to-right pass with a stack of open brackets, rather than a fresh
  # balanced walk from every `{` and `[`. The old shape was quadratic, and an
  # *unmatched* opener scanned to end of output every time: a 1.1 MB log with
  # a stray brace on 5% of its lines took 5.6 seconds, and 100 000 unmatched
  # braces took 49. Verbose or crashing output carrying a JS object in a stack
  # trace is exactly when this runs.
  #
  # Popping on every close records nested spans too, not just top-level ones,
  # which matters because a stray unmatched opener earlier in the output would
  # otherwise swallow the real payload into a region that never closes.
  defp candidate_spans(output), do: scan_spans(output, 0, [], [], false, false)

  defp scan_spans(output, index, _open, spans, _in_string?, _escaped?)
       when index >= byte_size(output) do
    spans
  end

  defp scan_spans(output, index, open, spans, in_string?, true) do
    scan_spans(output, index + 1, open, spans, in_string?, false)
  end

  defp scan_spans(output, index, open, spans, true, false) do
    case :binary.at(output, index) do
      ?\\ ->
        scan_spans(output, index + 1, open, spans, true, true)

      ?" ->
        scan_spans(output, index + 1, open, spans, false, false)

      # JSON forbids a raw newline inside a string, so reaching one means the
      # quote that opened this was ordinary log punctuation rather than the
      # start of a JSON string. Without this, a single stray `"` anywhere
      # before the payload swallows the rest of the output.
      ?\n ->
        scan_spans(output, index + 1, open, spans, false, false)

      _ ->
        scan_spans(output, index + 1, open, spans, true, false)
    end
  end

  defp scan_spans(output, index, open, spans, false, false) do
    case :binary.at(output, index) do
      ?" ->
        scan_spans(output, index + 1, open, spans, true, false)

      char when char in [?{, ?[] ->
        scan_spans(output, index + 1, [index | open], spans, false, false)

      char when char in [?}, ?]] ->
        case open do
          [start | rest] ->
            scan_spans(output, index + 1, rest, [{start, index} | spans], false, false)

          [] ->
            scan_spans(output, index + 1, [], spans, false, false)
        end

      _ ->
        scan_spans(output, index + 1, open, spans, false, false)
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
        {:error, Error.new(:tool_missing, detail: missing_detail(executable()))}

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

    # Unlinked immediately. `Port.open/2` links, and a caller that traps exits
    # — a GenServer or an Oban worker, which is most of them — then receives
    # `{:EXIT, port, :normal}` after an ordinary successful run, where it
    # surfaces later as an unexplained `handle_info`.
    #
    # Draining the mailbox afterwards is not enough: the exit status and the
    # link signal are delivered separately, so the process can wake on the
    # status and drain before the signal has arrived. Measured, that still
    # leaked on about one run in a hundred. Not linking in the first place is
    # the only version without a race.
    #
    # Nothing is lost by it: the port's fate is already reported through
    # `:exit_status`, and the timeout below owns the case where it says
    # nothing at all.
    Process.unlink(port)

    deadline = deadline_for(timeout)

    collect(port, args, deadline, timeout, {0, []})
  end

  defp deadline_for(:infinity), do: :infinity
  defp deadline_for(timeout), do: System.monotonic_time(:millisecond) + timeout

  defp collect(port, args, deadline, timeout, chunks) do
    receive do
      {^port, {:data, chunk}} ->
        collect(port, args, deadline, timeout, add_chunk(chunks, chunk))

      {^port, {:exit_status, 0}} ->
        finish(port, {:ok, output(chunks)})

      {^port, {:exit_status, status}} ->
        finish(
          port,
          {:error,
           Error.new(:conversion_failed,
             command: command_line(args),
             exit_status: status,
             output: output(chunks)
           )}
        )

      # A port is linked to whoever opened it, so a trapping caller receives
      # this instead of dying. Without a clause for it the loop would sit here
      # until the deadline and report a timeout that never happened.
      {:EXIT, ^port, reason} ->
        {:error,
         Error.new(:conversion_failed,
           detail: "the converter's port exited: #{inspect(reason)}",
           command: command_line(args),
           output: output(chunks)
         )}
    after
      remaining(deadline) ->
        kill(port)

        finish(
          port,
          {:error,
           Error.new(:timeout,
             detail: "exceeded #{describe_timeout(timeout)}",
             command: command_line(args),
             output: output(chunks)
           )}
        )
    end
  end

  defp remaining(:infinity), do: :infinity
  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  # A sub-second budget divided into whole seconds is "exceeded 0s", which
  # tells the reader nothing about what was actually exceeded.
  defp describe_timeout(:infinity), do: "no limit"
  defp describe_timeout(ms) when ms < 1000, do: "#{ms}ms"
  defp describe_timeout(ms), do: "#{div(ms, 1000)}s"

  # Draining happens on *every* exit path, not only the timeout. A port is
  # linked to its owner, so a caller that traps exits — which a GenServer and
  # an Oban worker both do — receives `{:EXIT, port, :normal}` after an
  # ordinary successful run too, and it surfaces later as an unexplained
  # handle_info. Flushing only the timeout path covered the one case that
  # cannot happen.
  defp finish(port, result) do
    flush(port)
    result
  end

  # A converter that fails after printing for a long time would otherwise
  # attach every byte of it to the error — `yes` under a 300 ms timeout
  # produced a 64 MB error struct, and formatting it to print the last five
  # lines scanned the lot.
  #
  # The **tail** is what is kept, because that is where a CLI puts its actual
  # complaint. Getting this backwards is easy and silent: the accumulator is
  # newest-first, so flattening it without reversing yields the output in
  # reverse block order, and taking a suffix of that keeps the *oldest* bytes —
  # discarding the very error the struct exists to carry.
  #
  # The running size is carried rather than recomputed: `IO.iodata_length/1`
  # walks the list, so calling it per chunk is quadratic in chunk count.
  @max_output_bytes 64 * 1024

  defp add_chunk({size, chunks}, chunk) do
    size = size + byte_size(chunk)

    if size > @max_output_bytes * 2 do
      kept =
        [chunk | chunks]
        |> Enum.reverse()
        |> IO.iodata_to_binary()
        |> tail_bytes(@max_output_bytes)

      {byte_size(kept), [kept]}
    else
      {size, [chunk | chunks]}
    end
  end

  defp tail_bytes(binary, limit) when byte_size(binary) <= limit, do: binary

  defp tail_bytes(binary, limit) do
    binary_part(binary, byte_size(binary) - limit, limit)
  end

  # Closing a port does not discard messages it has already delivered. Left in
  # place they surface later as unexpected `handle_info` callbacks in whatever
  # GenServer or Oban worker made the call.
  defp flush(port) do
    receive do
      {^port, _anything} -> flush(port)
      {:EXIT, ^port, _reason} -> flush(port)
    after
      0 -> :ok
    end
  end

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

  defp output({_size, chunks}), do: chunks |> Enum.reverse() |> IO.iodata_to_binary()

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
