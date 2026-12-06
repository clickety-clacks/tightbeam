defmodule Tightbeam.ArchitectureChildren do
  alias Tightbeam.{Application, Gateway, GuardGatewayFixture}

  def run(output) do
    GuardGatewayFixture.run!(fn %{config: config} ->
      root = Application.children(config)
      runtime = Application.runtime_child(Gateway.children_after_preflight(config))
      %{start: {Supervisor, :start_link, [children, opts]}} = runtime

      lines =
        [supervisor_line(Application.root_opts(), "")] ++
          Enum.map(root, &child_line(&1, "  ")) ++
          [supervisor_line(opts, "  ")] ++ Enum.map(children, &child_line(&1, "    "))

      File.write!(output, Enum.join(lines, "\n"))
    end)

    IO.puts("architecture children rendered")
  end

  defp supervisor_line(opts, indent) do
    "#{indent}- `#{inspect(opts[:name])}` — `#{inspect(opts[:strategy])}`, " <>
      "#{opts[:max_restarts]} restarts / #{opts[:max_seconds]} seconds"
  end

  defp child_line(child, indent) do
    %{id: id, start: {_module, _fun, args}} = Supervisor.child_spec(child, [])

    name =
      case args do
        [opts] when is_list(opts) -> Keyword.get(opts, :name)
        _ -> nil
      end

    label =
      case id do
        {Tightbeam.Credentials, _host} -> "Tightbeam.Credentials (per configured host)"
        {Bandit, _} -> "Bandit (HTTP and WebSocket listener)"
        _ -> inspect(name || id)
      end

    "#{indent}- `#{label}`"
  end
end

[payload, base, output] = System.argv()
System.argv([payload, base])
Tightbeam.ArchitectureChildren.run(output)
