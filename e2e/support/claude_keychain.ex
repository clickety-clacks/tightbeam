defmodule Tightbeam.E2E.ClaudeKeychain do
  @moduledoc "A macOS Keychain of a test's own for Claude's sign-in."

  import ExUnit.Assertions

  @doc """
  Makes a real Keychain in `dir`, which goes with the sandbox, and a `security`
  there that runs each command on it. Claude and Tightbeam find `security` on
  `PATH`. Claude saves a login with `security -i`, which reads its command from
  stdin.
  """
  def create!(dir) do
    keychain = Path.join(dir, "e2e.keychain-db")

    for args <- [
          ["create-keychain", "-p", "e2e", keychain],
          ["set-keychain-settings", keychain]
        ] do
      {out, code} = System.cmd("/usr/bin/security", args, stderr_to_stdout: true)
      assert code == 0, "security #{hd(args)} failed: #{out}"
    end

    security = Path.join(dir, "security")

    File.write!(security, """
    #!/bin/sh
    if [ "$1" = -i ]; then
      sed '/^add-generic-password/ s#$# "#{keychain}"#' | /usr/bin/security -i
      exit
    fi
    exec /usr/bin/security "$@" '#{keychain}'
    """)

    File.chmod!(security, 0o755)
  end
end
