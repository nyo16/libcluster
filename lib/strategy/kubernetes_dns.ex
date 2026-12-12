defmodule Cluster.Strategy.Kubernetes.DNS do
  @default_polling_interval 5_000

  @moduledoc """
  This clustering strategy works by fetching IP addresses with the help of a headless service in
  current Kubernetes namespace.

  > This strategy requires exposing pods by a headless service.
  > If you want to avoid that, you could use `Cluster.Strategy.Kubernetes`.

  It assumes that all Erlang nodes are using longnames - `<basename>@<ip>`:

  + all nodes are using the same `<basename>`
  + all nodes are using unique `<ip>`

  In `<basename>@<ip>`:

  + `<basename>` would be the value configured by `:application_name` option.
  + `<ip>` would be the value which is controlled by following options:
     - `:service`
     - `:resolver`

  ## Getting `<basename>`

  As said above, the basename is configured by `:application_name` option.

  The basename of each peer's running node must match `:application_name`. The Mix release name is
  only the default basename in the examples below; an explicit `RELEASE_NODE` can override it.
  See [Kubernetes node naming](readme.html#kubernetes-node-naming) for runtime release configuration
  and troubleshooting long names, peer identities and connectivity.

  ## Getting `<ip>`

  It will fetch IP addresses of all pods under a headless service and attempt to connect.

  ## Setup

  Getting this strategy to work requires:

  1. exposing pod IP from Kubernetes to the Erlang node.
  2. setting a headless service for the pods
  3. setting the name of Erlang node according to the exposed information

  First, expose required information from Kubernetes as environment variables of Erlang node:

      # deployment.yaml
      env:
      - name: POD_IP
        valueFrom:
          fieldRef:
            fieldPath: status.podIP

  Second, set a headless service for the pods:

      # deployment.yaml
      apiVersion: v1
      kind: Service
      metadata:
        name: myapp-headless
      spec:
        selector:
          app: myapp
        type: ClusterIP
        clusterIP: None

  Then, set the name of Erlang node by using the exposed environment variables. If you use mix releases, you
  can configure the required options in `rel/env.sh.eex`:

      # rel/env.sh.eex
      export RELEASE_DISTRIBUTION=name
      export RELEASE_NODE="<%= @release.name %>@${POD_IP}"

  ## Polling Interval

  The default interval to sync topologies is `#{@default_polling_interval}`
  (#{div(@default_polling_interval, 1000)} seconds). You can configure it with `:polling_interval` option.

  ## An example configuration

      config :libcluster,
        topologies: [
          erlang_nodes_in_k8s: [
            strategy: #{__MODULE__},
            config: [
              service: "myapp-headless",
              application_name: "myapp",
              polling_interval: 10_000
            ]
          ]
        ]

  """
  use GenServer
  use Cluster.Strategy
  import Cluster.Logger

  alias Cluster.Strategy.State

  @timer_key {__MODULE__, :poll_timer}

  @impl true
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

  def handle_info(:load, state) do
    {:noreply, load(state)}
  end

  def handle_info(_, state) do
    {:noreply, state}
  end

  defp load(%State{topology: topology, meta: meta} = state) do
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
                   state.disconnect,
                   state.list_nodes,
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
             state.connect,
             state.list_nodes,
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

    %State{state | meta: new_nodelist}
  end

  @spec get_nodes(State.t()) :: {:ok, [atom()]} | :error
  defp get_nodes(%State{topology: topology, config: config}) do
    app_name = Keyword.get(config, :application_name)
    service = Keyword.get(config, :service)
    resolver = Keyword.get(config, :resolver, &:inet_res.getbyname(&1, :a))

    cond do
      app_name != nil and service != nil ->
        headless_service = to_charlist(service)

        case resolver.(headless_service) do
          {:ok, {:hostent, _fqdn, _aliases, :inet, _value, addresses}} ->
            {:ok, parse_response(addresses, app_name)}

          {:error, reason} ->
            error(topology, fn -> "lookup against #{service} failed: #{inspect(reason)}" end)
            :error
        end

      app_name == nil ->
        warn(
          topology,
          "kubernetes.DNS strategy is selected, but :application_name is not configured!"
        )

        {:ok, []}

      service == nil ->
        warn(topology, "kubernetes strategy is selected, but :service is not configured!")
        {:ok, []}

      :else ->
        warn(topology, "kubernetes strategy is selected, but is not configured!")
        {:ok, []}
    end
  end

  defp polling_interval(%State{config: config}) do
    Keyword.get(config, :polling_interval, @default_polling_interval)
  end

  defp parse_response(addresses, app_name) do
    Enum.reduce(addresses, [], fn addr, acc ->
      case :inet_parse.ntoa(addr) do
        {:error, _} ->
          acc

        ip ->
          name = "#{app_name}@#{ip}"

          if Cluster.Strategy.valid_node_name?(name) do
            [String.to_atom(name) | acc]
          else
            acc
          end
      end
    end)
    |> Enum.reverse()
  end
end
