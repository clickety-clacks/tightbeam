# Checkout smoke scripts also run outside MIX_ENV=test. Load only their client
# support, leaving the rest of the test support out of the caller's code path.
unless Code.ensure_loaded?(Tightbeam.ClientE2E) do
  sources = [
    Path.join(__DIR__, "client_e2e.ex") | Path.wildcard(Path.join(__DIR__, "client_e2e/*.ex"))
  ]

  {:ok, _modules, _warnings} = Kernel.ParallelCompiler.compile(sources, return_diagnostics: true)
end
