defmodule SplatTools.TestLock do
  @moduledoc false

  # macOS `chflags uchg` / Linux `chattr +i` make a file unrenameable while
  # still reporting as an ordinary file to lstat — which is exactly the shape
  # that slips past the pre-flight and fails mid-batch. Neither is available
  # everywhere (`chattr +i` needs CAP_LINUX_IMMUTABLE, which containers
  # usually lack), so the tests that need it are tagged `:immutable_file` and
  # excluded below when a probe fails.
  def lockable?(dir \\ System.tmp_dir!()) do
    probe = Path.join(dir, ".lock-probe-#{System.unique_integer([:positive])}")
    File.write!(probe, "x")
    result = lock(probe) == :ok
    unlock(probe)
    File.rm(probe)
    result
  end

  def lock(path), do: flag(["uchg", path], ["+i", path])
  def unlock(path), do: flag(["nouchg", path], ["-i", path])

  defp flag(chflags_args, chattr_args) do
    cond do
      System.find_executable("chflags") -> run("chflags", chflags_args)
      System.find_executable("chattr") -> run("chattr", chattr_args)
      true -> :error
    end
  end

  defp run(command, args) do
    case System.cmd(command, args, stderr_to_stdout: true) do
      {_, 0} -> :ok
      _ -> :error
    end
  end
end

# Tests that need something this machine lacks are excluded (and counted as
# excluded) rather than failing or passing vacuously.
skipped =
  [
    {SplatTools.Transform.available?(), :integration,
     "splat-transform is not installed (npm install -g @playcanvas/splat-transform)"},
    {SplatTools.TestLock.lockable?(), :immutable_file,
     "files cannot be made immutable here (needs chflags uchg or chattr +i)"}
  ]
  |> Enum.reject(fn {available?, _tag, _why} -> available? end)

for {_, tag, why} <- skipped do
  IO.puts("Excluding #{inspect(tag)} tests: #{why}")
end

ExUnit.start(exclude: Enum.map(skipped, fn {_, tag, _} -> tag end))
