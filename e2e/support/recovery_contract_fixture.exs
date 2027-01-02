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

IO.puts("recovery-contract: verified #{Enum.join(Enum.sort(names), ",")}")
