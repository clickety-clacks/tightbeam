defmodule Tightbeam.Harness.AdapterPatch do
  @moduledoc false

  require Logger

  @doc false
  def ensure!(binary_path, package_name, bundle_name, version, replacements, label, opts \\ []) do
    {package, bundle} = installed_paths(binary_path, package_name, bundle_name, opts)
    %{"version" => installed_version} = package |> File.read!() |> JSON.decode!()

    if installed_version == version do
      source = File.read!(bundle)
      patched = patch(source, replacements, label, version)

      if patched != source do
        # Preserve the bundle's own mode: npm marks bin-target bundles executable,
        # and node_modules/.bin symlinks exec them directly — a hardcoded 644 here
        # stripped the x-bit and broke every codex adapter spawn (Permission denied).
        %File.Stat{mode: mode} = File.stat!(bundle)
        temporary = bundle <> ".tightbeam-patch"
        File.write!(temporary, patched)
        File.chmod!(temporary, mode)
        File.rename!(temporary, bundle)
        :applied
      else
        :already_present
      end
    else
      Logger.warning(
        "skipping #{label} adapter patch for unsupported installed version #{installed_version}; " <>
          "expected #{version}"
      )

      :unsupported_version
    end
  end

  @doc false
  def remote_script(binary_path, package_name, bundle_name, replacements, label, opts \\ []) do
    {package, bundle} = installed_paths(binary_path, package_name, bundle_name, opts)

    encoded =
      replacements
      |> Enum.map(&encode_replacement/1)
      |> JSON.encode!()
      |> Base.encode64()

    version_check =
      case Keyword.fetch(opts, :version) do
        {:ok, version} ->
          expected = JSON.encode!(version)

          "const v=JSON.parse(fs.readFileSync(#{JSON.encode!(package)},'utf8')).version;" <>
            "if(v!==#{expected}){console.warn('skipping unsupported #{label} adapter version '+v+'; expected '+#{expected});report('unsupported version');process.exit(0);}"

        :error ->
          ""
      end

    """
    const fs=require('fs');const report=result=>fs.writeSync(1,'tightbeam adapter patch: '+result+'\\n');
    #{version_check}const p=#{JSON.encode!(bundle)};
    const rs=JSON.parse(Buffer.from(#{JSON.encode!(encoded)},'base64').toString());
    const original=fs.readFileSync(p,'utf8');let s=original;
    for(const row of rs){const a=row[0],b=row[1],opts=row[2]||{},optional=opts.optional,global=opts.global;if(global&&s.includes(a)){s=s.split(a).join(b);continue;}if(s.includes(b))continue;if(!s.includes(a)){if(optional)continue;throw new Error('unsupported #{label} adapter bundle');}s=s.replace(a,b);}
    fs.writeFileSync(p,s);
    report(s===original?'already present':'applied');
    """
    |> String.replace("\n", "")
  end

  @doc false
  def setup_detail(detail, label, :applied), do: detail <> "; #{label} adapter patch applied"

  def setup_detail(detail, label, :already_present),
    do: detail <> "; #{label} adapter patch already present"

  def setup_detail(detail, label, :unsupported_version),
    do: detail <> "; #{label} adapter patch skipped (unsupported version)"

  def setup_detail(detail, _label, _result), do: detail

  @doc false
  def remote_result({output, 0}, detail, label) do
    result =
      output
      |> String.split("\n")
      |> Enum.find_value(fn line ->
        case String.trim(line) do
          "tightbeam adapter patch: applied" -> :applied
          "tightbeam adapter patch: already present" -> :already_present
          "tightbeam adapter patch: unsupported version" -> :unsupported_version
          _ -> nil
        end
      end)

    case result do
      nil ->
        {:error, %{code: "host_unready", message: "#{label} adapter patch returned no outcome"}}

      outcome ->
        {:ok, setup_detail(detail, label, outcome)}
    end
  end

  def remote_result({output, _exit}, _detail, _label),
    do: {:error, %{code: "host_unready", message: String.trim(output)}}

  @doc false
  def patch(source, replacements, label, version) do
    Enum.reduce(replacements, source, fn entry, bytes ->
      {before, replacement, opts} = normalize_replacement(entry)

      cond do
        Keyword.get(opts, :global, false) and String.contains?(bytes, before) ->
          String.replace(bytes, before, replacement)

        String.contains?(bytes, replacement) ->
          bytes

        String.contains?(bytes, before) ->
          String.replace(bytes, before, replacement, global: false)

        Keyword.get(opts, :optional, false) ->
          bytes

        true ->
          raise "unsupported #{label} adapter #{version} bundle; patch did not apply"
      end
    end)
  end

  defp normalize_replacement({before, replacement}), do: {before, replacement, []}

  defp normalize_replacement({before, replacement, opts}) when is_list(opts),
    do: {before, replacement, opts}

  defp encode_replacement({before, replacement}), do: [before, replacement]

  defp encode_replacement({before, replacement, opts}) when is_list(opts),
    do: [before, replacement, Map.new(opts)]

  defp installed_paths(binary_path, package_name, bundle_name, opts) do
    node_modules = binary_path |> Path.dirname() |> Path.dirname()

    package_dir =
      case Keyword.get(opts, :scope, :agentclientprotocol) do
        :agentclientprotocol -> Path.join([node_modules, "@agentclientprotocol", package_name])
        :unscoped -> Path.join(node_modules, package_name)
      end

    {
      Path.join(package_dir, "package.json"),
      Path.join([package_dir, "dist", bundle_name])
    }
  end
end
