defmodule Cluster.Logger do
  @moduledoc false
  require Logger

  def debug(t, msg) do
    case Application.get_env(:libcluster, :debug, false) do
      dbg when dbg in [nil, false, "false"] ->
        :ok

      _ ->
        Logger.debug(fn -> log_message(t, resolve_message(msg)) end)
    end
  end

  def info(t, msg), do: Logger.info(fn -> log_message(t, resolve_message(msg)) end)
  def warn(t, msg), do: Logger.warning(fn -> log_message(t, resolve_message(msg)) end)
  def error(t, msg), do: Logger.error(fn -> log_message(t, resolve_message(msg)) end)

  @compile {:inline, log_message: 2, resolve_message: 1}
  defp resolve_message(fun) when is_function(fun, 0), do: fun.()
  defp resolve_message(msg), do: msg

  defp log_message(t, msg) do
    "[libcluster:#{t}] #{msg}"
  end
end
