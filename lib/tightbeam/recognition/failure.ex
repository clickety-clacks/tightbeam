defmodule Tightbeam.Recognition.Failure do
  @moduledoc """
  Why a post-commit follow-up attempt failed, in a form safe to log and store.

  A failure is described by a class and a code. The class names the kind of
  failure: an exception module, `throw` or `exit`, or `recognition` for a
  failure the recognition worker reports itself. The code says which one,
  from a fixed vocabulary or the identifier-shaped tag of the underlying
  reason. Neither ever carries a message, a payload, a closure, prompt text or
  any other free-form term: an exception message or an exit reason can embed
  any of those, so only their shape is kept.

  The worker raises this exception where it used to raise a generic database
  error with a fixed message, so the cause reaches the attempt record.
  """

  defexception [:code, :cause, message: "post-commit recognition failed"]

  @type t :: %__MODULE__{code: String.t(), cause: String.t() | nil, message: String.t()}

  @doc "Raise a recognition failure with a fixed code and the shape of its cause."
  @spec raise!(String.t(), String.t(), term()) :: no_return()
  def raise!(code, message, cause \\ nil) when is_binary(code) and is_binary(message),
    do: raise(%__MODULE__{code: code, cause: cause && tag(cause), message: message})

  @doc """
  The sanitised class and code for a failure value: an exception, a
  `{kind, reason}` pair caught from a throw or exit, or any other term.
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
    {"database or disk is full", "disk-full"}
  ]

  defp exception_code(%{__struct__: module} = error)
       when module in [Tightbeam.DB.Error, Exqlite.Error],
       do: sqlite_code(Map.get(error, :message))

  # A query inside a transaction that SQLite refuses fails its match on
  # `{:ok, _}` with the refusal as the unmatched term.
  defp exception_code(%MatchError{term: {:error, message}}), do: sqlite_code(message)
  defp exception_code(%MatchError{}), do: nil

  defp exception_code(error) do
    Enum.find_value([:code, :reason, :kind], fn field ->
      case Map.get(error, field) do
        value when is_atom(value) and not is_nil(value) -> tag(value)
        _ -> nil
      end
    end)
  end

  defp sqlite_code(message) when is_binary(message) do
    Enum.find_value(@sqlite_codes, fn {phrase, code} ->
      if String.contains?(message, phrase), do: code
    end)
  end

  defp sqlite_code(_message), do: nil

  @doc false
  # The identifier-shaped tag of a term: an atom's name, a tagged tuple's tag,
  # an exception's module, otherwise only the term's type.
  def tag(value) when is_boolean(value) or is_nil(value), do: safe(inspect(value))
  def tag(value) when is_atom(value), do: value |> Atom.to_string() |> safe()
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

  defp module_name(module) when is_atom(module),
    do: module |> Atom.to_string() |> String.replace_prefix("Elixir.", "") |> safe()

  defp safe(text) do
    if text =~ ~r/\A[A-Za-z0-9_.:-]{1,80}\z/, do: text, else: "other"
  end
end
