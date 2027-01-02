# Loaded only by the package's release eval; never by the source Mix runtime.
# Reads the shipped modules: every harness the package knows, dormant ones
# included, must implement the recovery operation, and the recovery dispatcher
# must accept each of them. It starts no gateway and makes no provider request.
alias Tightbeam.Harness
alias Tightbeam.Harness.RecoveryProbe

callbacks = Harness.behaviour_info(:callbacks)
optional = Harness.behaviour_info(:optional_callbacks)

unless {:recovery_check, 4} in callbacks and {:recovery_check, 4} not in optional do
  raise "recovery_check/4 is not a required harness callback in the package"
end

known = Harness.known()

# The package ships every production and dormant adapter, and no test fixture.
names = Enum.map(known, & &1.wire_name())

for name <- ~w(claude codex cursor pi antigravity opencode),
    name not in names,
    do: raise("the package does not know the #{name} harness: #{inspect(names)}")

if "fixture" in names, do: raise("the package ships the test fixture harness")

missing =
  for module <- known,
      not (Code.ensure_loaded?(module) and function_exported?(module, :recovery_check, 4)) or
        not RecoveryProbe.supported_harness?(module.wire_name()),
      do: module.wire_name()

if missing != [], do: raise("harnesses without a recovery check: #{inspect(missing)}")

# Cursor is registered and supported (it runs the shared conformance suite and
# the recovery dispatcher accepts it) but stays dormant at runtime unless an
# operator enables it: a new route cannot resolve it.
cursor = Harness.known_module("cursor")

unless cursor == Tightbeam.Harness.Cursor and RecoveryProbe.supported_harness?("cursor"),
  do: raise("Cursor is not a registered, supported harness in the package")

if Harness.enabled_module("cursor") != nil or cursor in Harness.all(),
  do: raise("Cursor is enabled at runtime in the package's default configuration")

IO.puts("recovery-contract: verified #{Enum.join(Enum.sort(names), ",")}")
