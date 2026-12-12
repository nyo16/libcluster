defmodule Cluster.Strategy.ErlangHosts do
  @moduledoc """
  This clustering strategy relies on Erlang's built-in distribution protocol by
  using a `.hosts.erlang` file (as used by the `:net_adm` module).

  Please see [the net_adm docs](http://erlang.org/doc/man/net_adm.html) for more details.

  In short, the following is the gist of how it works:

  > File `.hosts.erlang` consists of a number of host names written as Erlang terms. It is looked for in the current work
  > directory, the user's home directory, and $OTP_ROOT (the root directory of Erlang/OTP), in that order.

  This looks a bit like the following in practice:

  ```erlang
  'super.eua.ericsson.se'.
  'renat.eua.ericsson.se'.
  'grouse.eua.ericsson.se'.
  'gauffin1.eua.ericsson.se'.

  ```

  You can have `libcluster` automatically connect nodes on startup for you by configuring
  the strategy like below:

      config :libcluster,
        topologies: [
          erlang_hosts_example: [
            strategy: #{__MODULE__},
            config: [timeout: 30_000]
          ]
        ]

  An optional timeout can be specified in the config. This is the timeout that
  will be used in the GenServer to connect the nodes. This defaults to
  `:infinity` meaning that the connection process will only happen when the
  worker is started. Any integer timeout will result in the connection process
  being triggered. In the example above, it has been configured for 30 seconds.
  """
  use GenServer
  use Cluster.Strategy

  alias Cluster.Strategy.State

  @timer_key {__MODULE__, :reconnect_timer}
  @epmd_lookup_concurrency 8

  def start_link([%State{topology: topology} = state]) do
    case :net_adm.host_file() do
      {:error, _} ->
        Cluster.Logger.warn(topology, "couldn't find .hosts.erlang file - not joining cluster")
        :ignore

      file ->
        new_state = %State{state | :meta => file}
        GenServer.start_link(__MODULE__, [new_state])
    end
  end

  @impl true
  def init([%State{config: config} = state]) do
    if Keyword.get(config, :async_init, false) do
      {:ok, state, {:continue, :connect}}
    else
      new_state = connect_hosts(state)
      schedule_reconnect(new_state)
      {:ok, new_state}
    end
  end

  @impl true
  def handle_continue(:connect, state) do
    new_state = connect_hosts(state)
    schedule_reconnect(new_state)
    {:noreply, new_state}
  end

  @impl true
  def handle_info(:timeout, state) do
    handle_info(:connect, state)
  end

  def handle_info(:connect, state) do
    new_state = connect_hosts(state)
    schedule_reconnect(new_state)
    {:noreply, new_state}
  end

  def handle_info(_message, state) do
    {:noreply, state}
  end

  defp schedule_reconnect(state) do
    case configured_timeout(state) do
      :infinity ->
        :ok

      timeout when is_integer(timeout) and timeout >= 0 ->
        Cluster.Strategy.reschedule_timer(@timer_key, :connect, timeout)

      other ->
        Cluster.Logger.warn(state.topology, fn ->
          "ignoring invalid :timeout option for ErlangHosts strategy: #{inspect(other)}"
        end)

        :ok
    end
  end

  defp configured_timeout(%State{config: config}) do
    Keyword.get(config, :timeout, :infinity)
  end

  defp connect_hosts(%State{meta: hosts_file} = state) do
    self_node = node()

    nodes =
      hosts_file
      |> Task.async_stream(
        fn host -> {:net_adm.names(host), host} end,
        max_concurrency: @epmd_lookup_concurrency,
        ordered: false,
        timeout: 10_000,
        on_timeout: :kill_task
      )
      |> Enum.reduce([], fn
        {:ok, {{:ok, names}, host}}, acc ->
          Enum.reduce(names, acc, fn {name, _}, inner_acc ->
            full_name = "#{name}@#{host}"

            if Cluster.Strategy.valid_node_name?(full_name) do
              node_atom = String.to_atom(full_name)
              if node_atom == self_node, do: inner_acc, else: [node_atom | inner_acc]
            else
              inner_acc
            end
          end)

        _, acc ->
          acc
      end)

    Cluster.Strategy.connect_nodes(state.topology, state.connect, state.list_nodes, nodes)
    state
  end
end
