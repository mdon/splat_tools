defmodule SplatTools.Error do
  @moduledoc """
  Describes a failure to inspect, convert, or measure a splat asset.

  Conversion failures are usually a missing tool or a rejected file rather
  than a bug, so the message is written for whoever has to fix it — including
  the command that was run, so it can be reproduced by hand.
  """

  defexception [:kind, :detail, :command, :exit_status, :output]

  @typedoc """
  What went wrong:

    * `:tool_missing` — `splat-transform` is not installed
    * `:not_a_splat` — the file is not a Gaussian-splat point cloud
    * `:invalid_ply` — the file could not be read as PLY at all
    * `:conversion_failed` — the external tool ran and returned an error
    * `:timeout` — the external tool exceeded its time budget
    * `:bad_output` — the tool succeeded but produced nothing usable
    * `:no_geometry` — the file has no points to measure or frame
    * `:bad_option` — an option was outside the range it is defined for
  """
  @type kind ::
          :tool_missing
          | :not_a_splat
          | :invalid_ply
          | :conversion_failed
          | :timeout
          | :bad_output
          | :no_geometry
          | :bad_option

  @type t :: %__MODULE__{
          kind: kind(),
          detail: String.t() | nil,
          command: String.t() | nil,
          exit_status: integer() | nil,
          output: String.t() | nil
        }

  @doc "Builds an error."
  @spec new(kind(), keyword()) :: t()
  def new(kind, opts \\ []) do
    %__MODULE__{
      kind: kind,
      detail: opts[:detail],
      command: opts[:command],
      exit_status: opts[:exit_status],
      output: opts[:output]
    }
  end

  @doc """
  Wraps a `Ply.Error` while keeping its message.

  The underlying reader already reports byte offsets and property names;
  discarding that in favour of "invalid file" would throw away the only
  actionable part.
  """
  @spec from_ply(Exception.t()) :: t()
  def from_ply(error) do
    new(:invalid_ply, detail: Exception.message(error))
  end

  @impl true
  def message(%__MODULE__{} = error) do
    [describe(error.kind), error.detail, command_line(error), tail(error.output)]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  defp describe(:tool_missing), do: "splat-transform is not installed."
  defp describe(:not_a_splat), do: "not a Gaussian-splat file:"
  defp describe(:invalid_ply), do: "could not read the PLY:"
  defp describe(:conversion_failed), do: "splat-transform failed:"
  defp describe(:timeout), do: "splat-transform timed out:"
  defp describe(:bad_output), do: "splat-transform produced unusable output:"
  defp describe(:no_geometry), do: "nothing to measure:"
  defp describe(:bad_option), do: "invalid option:"

  defp command_line(%{command: nil}), do: nil
  defp command_line(%{command: command}), do: "\n  command: #{command}"

  # The last few lines are where a CLI puts its actual complaint; the rest is
  # usually a banner.
  defp tail(nil), do: nil

  defp tail(output) do
    excerpt =
      output
      |> String.trim()
      |> String.split("\n")
      |> Enum.take(-5)
      |> Enum.join("\n  ")

    if excerpt == "", do: nil, else: "\n  output: #{excerpt}"
  end
end
