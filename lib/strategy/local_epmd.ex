defmodule Cluster.Strategy.LocalEpmd do
  @moduledoc """
  This clustering strategy relies on Erlang's built-in distribution protocol.

  Unlike Cluster.Strategy.Epmd, this strategy assumes that all nodes are on
  the local host and can be discovered by epmd.

  Make sure `epmd` is started before you start your application, or startup
  will fail. When running with `mix`, you can do this automatically by passing
  the `--name` or `--sname` flag to start distribution.

  It should be configured as follows:

      config :libcluster,
        topologies: [
          local_epmd_example: [
            strategy: #{__MODULE__}]]

  """
  use Cluster.Strategy

  alias Cluster.Strategy.State

  def start_link([%State{} = state]) do
    case discover_nodes() do
      {:ok, nodes} ->
        Cluster.Strategy.connect_nodes(state.topology, state.connect, state.list_nodes, nodes)

      {:error, reason} ->
        Cluster.Logger.warn(state.topology, fn ->
          "unable to discover local epmd nodes: #{inspect(reason)}"
        end)
    end

    :ignore
  end

  defp discover_nodes do
    with {:ok, suffix} <- get_host_suffix(Node.self()),
         {:ok, names} <- :erl_epmd.names() do
      nodes =
        Enum.reduce(names, [], fn {n, _}, acc ->
          full_name = IO.iodata_to_binary([n, suffix])

          if Cluster.Strategy.valid_node_name?(full_name) do
            [String.to_atom(full_name) | acc]
          else
            acc
          end
        end)

      {:ok, Enum.reverse(nodes)}
    end
  end

  defp get_host_suffix(self) do
    case :string.split(Atom.to_charlist(self), ~c"@") do
      [_, suffix] when suffix != [] -> {:ok, ~c"@" ++ suffix}
      _ -> {:error, :not_distributed}
    end
  end
end
