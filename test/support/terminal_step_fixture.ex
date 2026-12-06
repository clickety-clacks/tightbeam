defmodule Tightbeam.TerminalStepFixture do
  @moduledoc false

  def raise_at(step, message) do
    fn
      ^step -> raise message
      _other -> :ok
    end
  end

  def block_at(step, observer, ready_tag, release_message) do
    fn
      ^step ->
        send(observer, {ready_tag, self()})

        receive do
          ^release_message -> :ok
        end

      _other ->
        :ok
    end
  end
end
