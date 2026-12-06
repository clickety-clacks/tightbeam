defmodule Tightbeam.Recognition.Failure do
  @moduledoc """
  Why a post-commit follow-up attempt failed, in a form safe to log and store.

  A failure is described by a class and a code. The class names the kind of
  failure: a loaded exception module, `throw`, `exit` or `error`, or
  `recognition` for a failure the recognition worker reports itself. The code
  says which one, and is always one of:

    * a fixed code from this module (`callback-throw`, `build-changed`,
      `malformed-data`, `remedy-dispatch-failed`, ...), optionally followed by
      the tag of its cause;
    * a fixed SQLite phrase code (`constraint-unique`, `database-locked`, ...);
    * a reason name from a fixed list of runtime reasons (`timeout`, `noproc`,
      `badarg`, ...);
    * `msg:` and a short hash of an exception message whose cause has no
      fixed code, so distinct causes stay distinct without the message text.

  Nothing else is kept. A message, payload, closure, prompt text or any other
  free-form term can embed request contents, so no string from the failure,
  however identifier-like, is copied into a code. Row ids and sources are
  replaced by an opaque reference.

  The worker raises this exception where it used to raise a generic database
  error with a fixed message, so the cause reaches the attempt record.
  """

  defexception [:code, :cause, message: "post-commit recognition failed"]

  @type t :: %__MODULE__{code: String.t(), cause: String.t() | nil, message: String.t()}

  @doc "Raise a recognition failure with a fixed code and the tag of its cause."
  @spec raise!(String.t(), String.t(), term()) :: no_return()
  def raise!(code, message, cause \\ nil) when is_binary(code) and is_binary(message),
    do: raise(%__MODULE__{code: code, cause: cause && tag(cause), message: message})

  @doc """
  The class and code for a failure value: an exception, a `{kind, reason}`
  pair caught from a throw or exit, or any other term.
  """
  @spec describe(term()) :: %{class: String.t(), code: String.t() | nil}
  def describe(%__MODULE__{code: code, cause: nil}), do: %{class: "recognition", code: code}

  def describe(%__MODULE__{code: code, cause: cause}),
    do: %{class: "recognition", code: "#{code}:#{cause}"}

  def describe(%{__exception__: true, __struct__: module} = error),
    do: %{class: module_name(module), code: exception_code(error)}

  def describe({kind, reason}) when kind in [:throw, :exit, :error],
    do: %{class: Atom.to_string(kind), code: tag(reason)}

  def describe(other), do: %{class: "term", code: tag(other)}

  @doc """
  A row id for a log line: always an opaque reference to it. A caller may
  supply a row's id, and a supplied id cannot be told from a generated one by
  its spelling, so no id is logged as it is. The reference is stable, so an
  operator holding the id can find its log lines.
  """
  @spec reference(term()) :: String.t()
  def reference(id) when is_binary(id), do: digest("ref", id)
  def reference(_id), do: "ref:other"

  @doc "An opaque reference to a free-form value such as a follow-up's source."
  @spec digest(String.t(), String.t()) :: String.t()
  def digest(prefix, value) when is_binary(value) do
    hash = :crypto.hash(:sha256, value) |> Base.encode16(case: :lower) |> binary_part(0, 16)
    "#{prefix}:#{hash}"
  end

  # SQLite reports constraint and locking failures in fixed phrases; keep the
  # phrase's meaning, never the rest of the message.
  @sqlite_codes [
    {"UNIQUE constraint failed", "constraint-unique"},
    {"FOREIGN KEY constraint failed", "constraint-foreign-key"},
    {"CHECK constraint failed", "constraint-check"},
    {"NOT NULL constraint failed", "constraint-not-null"},
    {"database is locked", "database-locked"},
    {"database is busy", "database-busy"},
    {"no such table", "no-such-table"},
    {"no such column", "no-such-column"},
    {"disk I/O error", "disk-io"},
    {"database or disk is full", "disk-full"},
    {"attempt to write a readonly database", "read-only"}
  ]

  # Fixed messages raised by follow-up handlers, so a flagged row names the
  # cause. A message may carry request contents around its fixed part; only the
  # code is kept.
  @message_codes [
    {~r/\Afiling remedy .* has a settled episode without producer identity\z/s,
     "remedy-settled-without-producer"},
    {~r/\Afiling remedy .* has no decision request binding\z/s, "remedy-no-request-binding"},
    {~r/\Afiling remedy .* for .* failed: /s, "remedy-dispatch-failed"},
    {~r/\Afiling remedy database owner is unavailable\z/, "remedy-owner-unavailable"},
    {~r/\Arow rule recognition is not loaded\z/, "rules-not-loaded"}
  ]

  # A database refusal is named by SQLite's fixed phrase when there is one,
  # otherwise by a digest of its message, like any other exception.
  defp exception_code(%{__struct__: module} = error)
       when module in [Tightbeam.DB.Error, Exqlite.Error],
       do: sqlite_code(Map.get(error, :message)) || message_code(error)

  # A query inside a transaction that SQLite refuses fails its match on
  # `{:ok, _}` with the refusal as the unmatched term.
  defp exception_code(%MatchError{term: {:error, message}} = error),
    do: sqlite_code(message) || message_code(error)

  defp exception_code(%MatchError{} = error), do: message_code(error)

  defp exception_code(error), do: field_code(error) || message_code(error)

  defp field_code(error) do
    Enum.find_value([:code, :reason, :kind], fn field ->
      case Map.get(error, field) do
        value when is_atom(value) and not is_nil(value) -> known_reason(value)
        _ -> nil
      end
    end)
  end

  defp message_code(error) do
    case safe_message(error) do
      message when is_binary(message) and message != "" ->
        Enum.find_value(@message_codes, fn {pattern, code} ->
          if message =~ pattern, do: code
        end) || digest("msg", message)

      _ ->
        nil
    end
  end

  defp safe_message(error) do
    Exception.message(error)
  rescue
    _ -> nil
  end

  defp sqlite_code(message) when is_binary(message) do
    Enum.find_value(@sqlite_codes, fn {phrase, code} ->
      if String.contains?(message, phrase), do: code
    end)
  end

  defp sqlite_code(_message), do: nil

  # Runtime and library reasons that name a cause without carrying data. Any
  # other atom could have been made from data, so only its type is kept.
  @known_reasons ~w(
    normal shutdown kill killed timeout noproc noconnection nodedown
    badarg badarith badmatch badarity badfun badkey badmap badrecord
    case_clause cond_clause function_clause if_clause try_clause with_clause
    undef system_limit not_found closed busy locked overloaded
    enoent eacces enospc eexist econnrefused econnreset etimedout nxdomain einval
    rules_not_loaded deadline_exceeded ok error exit throw stop
  )a

  @doc false
  # The tag of a term: a known reason's name, a tagged tuple's tag, a loaded
  # exception's module, otherwise only the term's type.
  def tag(value) when is_boolean(value) or is_nil(value), do: inspect(value)

  def tag(value) when is_atom(value),
    do: known_reason(value) || if(exception_module?(value), do: module_name(value), else: "atom")

  def tag(%{__exception__: true, __struct__: module}), do: module_name(module)
  def tag(value) when is_tuple(value) and tuple_size(value) > 0, do: tuple_tag(elem(value, 0))
  def tag(value) when is_binary(value), do: "binary"
  def tag(value) when is_list(value), do: "list"
  def tag(value) when is_map(value), do: "map"
  def tag(value) when is_integer(value), do: "integer"
  def tag(value) when is_float(value), do: "float"
  def tag(value) when is_function(value), do: "function"
  def tag(value) when is_pid(value), do: "pid"
  def tag(value) when is_reference(value), do: "reference"
  def tag(value) when is_tuple(value), do: "tuple"
  def tag(_value), do: "other"

  defp tuple_tag(head) when is_atom(head), do: tag(head)
  defp tuple_tag(_head), do: "tuple"

  defp known_reason(value) when value in @known_reasons, do: Atom.to_string(value)
  defp known_reason(_value), do: nil

  # The vocabulary describe/1 writes classes and codes from.
  @fixed_classes ~w(recognition throw exit error term)
  @fixed_codes ~w(callback-throw callback-exit replay-throw replay-exit returned-error
                  malformed-data unknown-outcome build-changed task-exit)
  @type_tags ~w(true false nil atom binary list map integer float function pid reference tuple other)
  @tag_words @type_tags ++ Enum.map(@known_reasons, &Atom.to_string/1)
  @single_codes @fixed_codes ++
                  @tag_words ++
                  Enum.map(@sqlite_codes, &elem(&1, 1)) ++
                  Enum.map(@message_codes, &elem(&1, 1))

  @doc """
  A class read back from storage: kept only if describe/1 could have written
  it (a fixed class or a loaded exception module's name), otherwise `"unknown"`.
  """
  @spec recognized_class(term()) :: String.t()
  def recognized_class(class) when class in @fixed_classes, do: class

  def recognized_class(class) when is_binary(class),
    do: if(exception_name?(class), do: class, else: "unknown")

  def recognized_class(_class), do: "unknown"

  @doc """
  A code read back from storage: kept only in a form describe/1 writes,
  otherwise `nil`. Those forms are a message digest (`msg:` and 16 hex
  digits); one word (a fixed code, an SQLite phrase code, a message code, a
  reason or type tag, or the name of an exception this build ships); or a
  fixed code with the tag of its cause (`callback-exit:timeout`).
  """
  @spec recognized_code(term()) :: String.t() | nil
  def recognized_code(code) when is_binary(code) do
    case String.split(code, ":") do
      ["msg", digest] -> if digest =~ ~r/\A[0-9a-f]{16}\z/, do: code
      [word] -> if word in @single_codes or exception_name?(word), do: code
      [fixed, tag] -> if fixed in @fixed_codes and tag_word?(tag), do: code
      _ -> nil
    end
  end

  def recognized_code(_code), do: nil

  defp tag_word?(tag), do: tag in @tag_words or exception_name?(tag)

  @doc """
  The failure a follow-up raises at replay when its transitions could not be
  built when its change committed: the stored class and code, as far as they
  are words this module writes.
  """
  @spec unbuildable(term()) :: t()
  def unbuildable(cause) do
    cause = if is_map(cause), do: cause, else: %{}

    %__MODULE__{
      code: "unbuildable:" <> recognized_class(cause["class"]),
      cause: recognized_code(cause["code"]),
      message: "the follow-up could not be built when its change committed"
    }
  end

  # Never creates an atom: a name this build has no atom for is not one of its
  # exceptions. An existing atom names code this build already ships.
  defp exception_name?(name) do
    module = String.to_existing_atom("Elixir." <> name)

    Code.ensure_loaded?(module) and function_exported?(module, :exception, 1) and
      module_name(module) == name
  rescue
    ArgumentError -> false
  end

  @doc """
  The name of a module this build has loaded, or `nil`. A module atom read
  from stored bytes then names only code this build already runs.
  """
  @spec loaded_module_name(atom()) :: String.t() | nil
  def loaded_module_name(module) when is_atom(module) do
    if Code.ensure_loaded?(module), do: module_name(module)
  end

  defp exception_module?(module),
    do: :erlang.module_loaded(module) and function_exported?(module, :exception, 1)

  defp module_name(module) when is_atom(module) do
    name = module |> Atom.to_string() |> String.replace_prefix("Elixir.", "")
    if name =~ ~r/\A[A-Za-z0-9_.]{1,80}\z/, do: name, else: "other"
  end
end
