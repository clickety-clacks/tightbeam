defmodule Tightbeam.BundledHarklightAgent do
  @moduledoc """
  Where a packaged Tightbeam's own Harklight Agent is. Apart from
  `Tightbeam.HarklightAgent`, which runs it, so the gateway can install it
  without depending on that higher layer.
  """

  @doc "Where this installation's bundled Agent belongs; nil in a source checkout."
  def path(app \\ Application.app_dir(:tightbeam)) do
    lib = Path.dirname(app)
    release = Path.dirname(lib)

    if Path.basename(lib) == "lib" and Path.basename(release) == "release",
      do: Path.join([Path.dirname(release), "libexec", "harklight-agent"])
  end

  def missing_message do
    case path() do
      nil -> "harklight-agent is not installed."
      path -> "Tightbeam's bundled Harklight Agent is missing: #{path}"
    end
  end
end
