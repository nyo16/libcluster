defmodule Cluster.Strategy.Rancher do
  @moduledoc """
  This clustering strategy is specific to the Rancher container platform.
  It works by querying the platform's metadata API for containers belonging to
  the same service as the node and attempts to connect them.
  (see: http://rancher.com/docs/rancher/latest/en/rancher-services/metadata-service/)

  It assumes that all nodes share a base name and are using longnames of the form
  `<basename@<ip>` where the `<ip>` is unique for each node.

  A way to assign a name to a node on boot in an app running as a Distillery release is:

  Create a wrapper script which will interpolate the current ip of the container.

  ```sh
  #!/bin/sh

  export CONTAINER_IP="$(hostname -I | cut -f1 -d' ')"
  export REPLACE_OS_VARS=true

  /app/bin/app "$@"
  ```

  ```
  # vm.args
  -name app@${CONTAINER_IP}
  ```

  An example configuration is below:


      config :libcluster,
        topologies: [
          rancher_example: [
            strategy: #{__MODULE__},
            config: [
              node_basename: "myapp",
              polling_interval: 10_000]]]
  """

  use GenServer
  use Cluster.Strategy
  import Cluster.Logger

  alias Cluster.Strategy.State

  @default_polling_interval 5_000
  @rancher_metadata_base_url "http://rancher-metadata"
  @http_options [timeout: 15_000, connect_timeout: 5_000, autoredirect: false]
  @timer_key {__MODULE__, :poll_timer}

  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @impl true
  def init([%State{meta: nil} = state]) do
    init([%State{state | :meta => MapSet.new()}])
  end

  def init([%State{config: config} = state]) do
    if Keyword.get(config, :async_init, false) do
      {:ok, state, {:continue, :load}}
    else
      {:ok, load(state)}
    end
  end

  @impl true
  def handle_continue(:load, state) do
    {:noreply, load(state)}
  end

  @impl true
  def handle_info(:timeout, state) do
    handle_info(:load, state)
  end

  def handle_info(:load, %State{} = state) do
    {:noreply, load(state)}
  end

  def handle_info(_, state) do
    {:noreply, state}
  end

  defp load(
         %State{
           topology: topology,
           connect: connect,
           disconnect: disconnect,
           list_nodes: list_nodes,
           meta: meta
         } = state
       ) do
    new_nodelist =
      case get_nodes(state) do
        {:ok, nodes} ->
          new_nodelist = MapSet.new(nodes)
          removed = MapSet.difference(meta, new_nodelist)

          if MapSet.size(removed) == 0 do
            new_nodelist
          else
            case Cluster.Strategy.disconnect_nodes(
                   topology,
                   disconnect,
                   list_nodes,
                   removed
                 ) do
              :ok ->
                new_nodelist

              {:error, bad_nodes} ->
                # Add back the nodes which should have been removed, but which couldn't be for some reason
                Enum.reduce(bad_nodes, new_nodelist, fn {n, _}, acc ->
                  MapSet.put(acc, n)
                end)
            end
          end

        :error ->
          meta
      end

    new_nodelist =
      case Cluster.Strategy.connect_nodes(
             topology,
             connect,
             list_nodes,
             new_nodelist
           ) do
        :ok ->
          new_nodelist

        {:error, bad_nodes} ->
          # Remove the nodes which should have been added, but couldn't be for some reason
          Enum.reduce(bad_nodes, new_nodelist, fn {n, _}, acc ->
            MapSet.delete(acc, n)
          end)
      end

    interval = Cluster.Strategy.jittered_interval(polling_interval(state), state.config)
    Cluster.Strategy.reschedule_timer(@timer_key, :load, interval)

    %{state | :meta => new_nodelist}
  end

  defp polling_interval(%{config: config}) do
    Keyword.get(config, :polling_interval, @default_polling_interval)
  end

  @spec get_nodes(State.t()) :: {:ok, [atom()]} | :error
  defp get_nodes(%State{topology: topology, config: config}) do
    case Keyword.get(config, :node_basename) do
      app_name when is_binary(app_name) and app_name != "" ->
        endpoints_path = "latest/self/service"
        headers = [{~c"accept", ~c"application/json"}]

        case :httpc.request(
               :get,
               {~c"#{@rancher_metadata_base_url}/#{endpoints_path}", headers},
               @http_options,
               body_format: :binary
             ) do
          {:ok, {{_version, 200, _status}, _headers, body}} ->
            case Jason.decode(body) do
              {:ok, decoded} ->
                {:ok, parse_response(app_name, decoded)}

              {:error, reason} ->
                error(topology, fn ->
                  "cannot decode Rancher Metadata API response: #{inspect(reason)}"
                end)

                :error
            end

          {:ok, {{_version, code, status}, _headers, body}} ->
            warn(topology, fn ->
              "cannot query Rancher Metadata API (#{code} #{status}): #{inspect(body)}"
            end)

            :error

          {:error, reason} ->
            error(topology, fn ->
              "request to Rancher Metadata API failed!: #{inspect(reason)}"
            end)

            :error
        end

      app_name ->
        warn(
          topology,
          "rancher strategy is selected, but :node_basename is invalid, got: #{inspect(app_name)}"
        )

        {:ok, []}
    end
  end

  defp parse_response(app_name, %{"containers" => containers}) when is_list(containers) do
    Enum.reduce(containers, [], fn
      %{"ips" => [ip | _]}, acc when is_binary(ip) and ip != "" ->
        name = "#{app_name}@#{ip}"

        if Cluster.Strategy.valid_node_name?(name) do
          [String.to_atom(name) | acc]
        else
          acc
        end

      _, acc ->
        acc
    end)
    |> Enum.reverse()
  end

  defp parse_response(_app_name, _resp), do: []
end
