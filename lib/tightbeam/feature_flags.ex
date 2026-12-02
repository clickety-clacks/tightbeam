defmodule Tightbeam.FeatureFlags do
  @moduledoc """
  Feature flags, read at each use so a test or an operator can
  change them without a restart. The register is `docs/feature-flags.md`.
  """

  @doc """
  Whether subtree rules are enabled: role-anchored rule scope, the `roles`
  filter, and the facts, operator and reminder form built on them.

  Configured as `config :tightbeam, :subtree_rules, true`, or with
  `TIGHTBEAM_SUBTREE_RULES=true` for a packaged gateway. Disabled by default.
  When disabled, Tightbeam uses the legacy rule loader and refuses saved-rule commands.
  """
  @spec subtree_rules?() :: boolean()
  def subtree_rules?, do: Application.get_env(:tightbeam, :subtree_rules, false) == true

  @doc """
  Whether new routes are validated against the harness registry: the selected
  adapter must own the catalog entry's credential provider, explicit `--harness`
  wins over the archetype preference at spawn, and Main and Tour Guide seeding,
  host moves and queued harness changes resolve their provider through
  `Tightbeam.Harness.Route`.

  Configured as `config :tightbeam, :registry_routes, true`, or with
  `TIGHTBEAM_REGISTRY_ROUTES=true` for a packaged gateway. Disabled by default.
  When disabled, write paths record and check providers as before.
  """
  @spec registry_routes?() :: boolean()
  def registry_routes?, do: Application.get_env(:tightbeam, :registry_routes, false) == true

  @doc "Whether launching the interactive Antigravity CLI is opted in."
  @spec antigravity_interactive?() :: boolean()
  def antigravity_interactive?,
    do: Application.get_env(:tightbeam, :antigravity_interactive, false) == true
end
