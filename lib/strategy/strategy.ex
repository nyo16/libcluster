defmodule Cluster.Strategy do
  @moduledoc """
  This module defines the behaviour for implementing clustering strategies.
  """
  defmacro __using__(_) do
    quote do
      @behaviour Cluster.Strategy

      @impl true
      def child_spec(args) do
        %{id: __MODULE__, type: :worker, start: {__MODULE__, :start_link, [args]}}
      end

      defoverridable child_spec: 1
    end
  end

  @type topology :: atom
  @type bad_nodes :: [{node, reason :: term}]
  @type mfa_tuple :: {module, atom, [term]}
  @type strategy_args :: [Cluster.Strategy.State.t()]

  # Required for supervision of the strategy
  @callback child_spec(strategy_args) :: Supervisor.child_spec()
  # Starts the strategy
  @callback start_link(strategy_args) :: {:ok, pid} | :ignore | {:error, reason :: term}

  @max_atom_characters 255
  @default_connect_concurrency 8

  @doc """
  Given a list or MapSet of node names, attempts to connect to all of them.
  Returns `:ok` if all nodes connected, or `{:error, [{node, reason}, ..]}`
  if we failed to connect to some nodes.

  All failures are logged.
  """
  @spec connect_nodes(topology, mfa_tuple, mfa_tuple, [atom()] | MapSet.t(atom())) ::
          :ok | {:error, bad_nodes}
  def connect_nodes(_topology, {_, _, _}, {_, _, _}, []), do: :ok

  def connect_nodes(_topology, {_, _, _}, {_, _, _}, %MapSet{map: map}) when map_size(map) == 0,
    do: :ok

  def connect_nodes(topology, {_, _, _} = connect, {_, _, _} = list_nodes, [node]) do
    current_node = Node.self()

    if node == current_node do
      :ok
    else
      connected = list_connected_nodes(list_nodes)

      if :lists.member(node, connected) do
        :ok
      else
        validate_mfa!(connect, 1)

        case do_connect_node(topology, connect, node) do
          :ok -> :ok
          {:error, reason} -> {:error, [{node, reason}]}
        end
      end
    end
  end

  def connect_nodes(topology, {_, _, _} = connect, {_, _, _} = list_nodes, nodes)
      when is_list(nodes) or is_struct(nodes, MapSet) do
    current_node = Node.self()
    connected = list_connected_nodes(list_nodes)

    need_connect =
      nodes
      |> difference(connected)
      |> remove_node(current_node)

    case need_connect do
      [] ->
        :ok

      [node] ->
        validate_mfa!(connect, 1)

        case do_connect_node(topology, connect, node) do
          :ok -> :ok
          {:error, reason} -> {:error, [{node, reason}]}
        end

      many ->
        validate_mfa!(connect, 1)

        # Shuffle to reduce simultaneous bidirectional distribution handshake collisions
        # when many nodes start together.
        bad_nodes =
          many
          |> Enum.shuffle()
          |> Task.async_stream(
            fn n -> {n, do_connect_node(topology, connect, n)} end,
            max_concurrency: @default_connect_concurrency,
            ordered: false,
            timeout: :infinity
          )
          |> Enum.reduce([], fn
            {:ok, {_n, :ok}}, acc ->
              acc

            {:ok, {n, {:error, reason}}}, acc ->
              [{n, reason} | acc]

            {:exit, reason}, acc ->
              Cluster.Logger.warn(topology, fn ->
                "connect worker exited unexpectedly: #{inspect(reason)}"
              end)

              acc
          end)

        case bad_nodes do
          [] -> :ok
          _ -> {:error, bad_nodes}
        end
    end
  end

  @doc """
  Given a list or MapSet of node names, attempts to disconnect from all of them.
  Returns `:ok` if all nodes disconnected, or `{:error, [{node, reason}, ..]}`
  if we failed to disconnect from some nodes.

  All failures are logged.
  """
  @spec disconnect_nodes(topology, mfa_tuple, mfa_tuple, [atom()] | MapSet.t(atom())) ::
          :ok | {:error, bad_nodes}
  def disconnect_nodes(_topology, {_, _, _}, {_, _, _}, []), do: :ok

  def disconnect_nodes(_topology, {_, _, _}, {_, _, _}, %MapSet{map: map})
      when map_size(map) == 0,
      do: :ok

  def disconnect_nodes(topology, {_, _, _} = disconnect, {_, _, _} = list_nodes, [node]) do
    current_node = Node.self()

    if node == current_node do
      :ok
    else
      connected = list_connected_nodes(list_nodes)

      if :lists.member(node, connected) do
        validate_mfa!(disconnect, 1)

        case do_disconnect_node(topology, disconnect, node) do
          :ok -> :ok
          {:error, reason} -> {:error, [{node, reason}]}
        end
      else
        :ok
      end
    end
  end

  def disconnect_nodes(topology, {_, _, _} = disconnect, {_, _, _} = list_nodes, nodes)
      when is_list(nodes) or is_struct(nodes, MapSet) do
    current_node = Node.self()
    connected = list_connected_nodes(list_nodes)

    need_disconnect =
      nodes
      |> intersection(connected)
      |> remove_node(current_node)

    case need_disconnect do
      [] ->
        :ok

      many ->
        validate_mfa!(disconnect, 1)

        bad_nodes =
          Enum.reduce(many, [], fn n, acc ->
            case do_disconnect_node(topology, disconnect, n) do
              :ok -> acc
              {:error, reason} -> [{n, reason} | acc]
            end
          end)

        case bad_nodes do
          [] -> :ok
          _ -> {:error, bad_nodes}
        end
    end
  end

  def intersection(_a, []), do: []
  def intersection([], _b), do: []
  def intersection(%MapSet{map: map}, _b) when map_size(map) == 0, do: []

  def intersection(%MapSet{} = a, b) when is_list(b) do
    MapSet.intersection(a, MapSet.new(b))
  end

  def intersection(a, b) when is_list(a) and is_list(b) do
    a |> MapSet.new() |> MapSet.intersection(MapSet.new(b))
  end

  def difference(%MapSet{} = a, []), do: a
  def difference(a, []) when is_list(a), do: MapSet.new(a)
  def difference([], _b), do: []
  def difference(%MapSet{map: map}, _b) when map_size(map) == 0, do: []

  def difference(%MapSet{} = a, b) when is_list(b) do
    MapSet.difference(a, MapSet.new(b))
  end

  def difference(a, b) when is_list(a) and is_list(b) do
    a |> MapSet.new() |> MapSet.difference(MapSet.new(b))
  end

  @doc false
  def valid_node_name?(name) when is_binary(name) do
    case :binary.match(name, "@") do
      {pos, 1} when pos > 0 and pos < byte_size(name) - 1 ->
        # Ensure there is no second "@" and check UTF-8 validity and atom codepoint limit.
        rest_start = pos + 1
        rest_len = byte_size(name) - rest_start

        :binary.match(name, "@", scope: {rest_start, rest_len}) == :nomatch and
          String.valid?(name) and
          within_atom_limit?(name)

      _ ->
        false
    end
  end

  def valid_node_name?(_), do: false

  @doc false
  def reschedule_timer(key, message, interval) when is_integer(interval) and interval >= 0 do
    case Process.get(key) do
      ref when is_reference(ref) -> Process.cancel_timer(ref, async: true, info: false)
      _ -> :ok
    end

    ref = Process.send_after(self(), message, interval)
    Process.put(key, ref)
    ref
  end

  @doc false
  def jittered_interval(interval, config) when is_integer(interval) and interval >= 0 do
    case Keyword.get(config, :polling_jitter, 0) do
      jitter when is_integer(jitter) and jitter > 0 ->
        interval + :rand.uniform(jitter)

      _ ->
        interval
    end
  end

  defp within_atom_limit?(name) when byte_size(name) <= @max_atom_characters, do: true

  defp within_atom_limit?(name) do
    codepoint_count(name, 0) <= @max_atom_characters
  end

  defp codepoint_count(<<>>, count), do: count
  defp codepoint_count(_, count) when count > @max_atom_characters, do: count
  defp codepoint_count(<<_::utf8, rest::binary>>, count), do: codepoint_count(rest, count + 1)

  defp remove_node([], _node), do: []

  defp remove_node(%MapSet{} = set, node) do
    set |> MapSet.delete(node) |> MapSet.to_list()
  end

  defp list_connected_nodes({:erlang, :nodes, [:connected]}), do: :erlang.nodes(:connected)

  defp list_connected_nodes({list_mod, list_fun, list_args}) do
    ensure_exported!(list_mod, list_fun, length(list_args))
    apply(list_mod, list_fun, list_args)
  end

  defp validate_mfa!({:net_kernel, :connect_node, []}, 1), do: :ok
  defp validate_mfa!({:erlang, :disconnect_node, []}, 1), do: :ok

  defp validate_mfa!({mod, fun, args}, extra_arity) do
    ensure_exported!(mod, fun, length(args) + extra_arity)
  end

  defp invoke_node_mfa({:net_kernel, :connect_node, []}, n), do: :net_kernel.connect_node(n)
  defp invoke_node_mfa({:erlang, :disconnect_node, []}, n), do: :erlang.disconnect_node(n)
  defp invoke_node_mfa({mod, fun, []}, n), do: apply(mod, fun, [n])
  defp invoke_node_mfa({mod, fun, args}, n), do: apply(mod, fun, args ++ [n])

  defp do_connect_node(topology, connect, n) do
    start = System.monotonic_time()

    case invoke_node_mfa(connect, n) do
      true ->
        :telemetry.execute(
          [:libcluster, :connect_node, :ok],
          %{duration: System.monotonic_time() - start},
          %{node: n, topology: topology}
        )

        Cluster.Logger.info(topology, fn -> "connected to #{inspect(n)}" end)
        :ok

      false ->
        :telemetry.execute(
          [:libcluster, :connect_node, :error],
          %{duration: System.monotonic_time() - start},
          %{node: n, topology: topology, reason: :unreachable}
        )

        Cluster.Logger.warn(topology, fn -> "unable to connect to #{inspect(n)}" end)
        {:error, false}

      :ignored ->
        :telemetry.execute(
          [:libcluster, :connect_node, :error],
          %{duration: System.monotonic_time() - start},
          %{node: n, topology: topology, reason: :not_part_of_network}
        )

        Cluster.Logger.warn(topology, fn ->
          "unable to connect to #{inspect(n)}: not part of network"
        end)

        {:error, :ignored}

      reason ->
        :telemetry.execute(
          [:libcluster, :connect_node, :error],
          %{duration: System.monotonic_time() - start},
          %{node: n, topology: topology, reason: inspect(reason)}
        )

        Cluster.Logger.warn(topology, fn ->
          "unable to connect to #{inspect(n)}: #{inspect(reason)}"
        end)

        {:error, reason}
    end
  end

  defp do_disconnect_node(topology, disconnect, n) do
    start = System.monotonic_time()

    case invoke_node_mfa(disconnect, n) do
      true ->
        :telemetry.execute(
          [:libcluster, :disconnect_node, :ok],
          %{duration: System.monotonic_time() - start},
          %{node: n, topology: topology}
        )

        Cluster.Logger.info(topology, fn -> "disconnected from #{inspect(n)}" end)
        :ok

      false ->
        :telemetry.execute(
          [:libcluster, :disconnect_node, :error],
          %{duration: System.monotonic_time() - start},
          %{node: n, topology: topology, reason: :already_disconnected}
        )

        Cluster.Logger.warn(topology, fn ->
          "disconnect from #{inspect(n)} failed because we're already disconnected"
        end)

        :ok

      :ignored ->
        :telemetry.execute(
          [:libcluster, :disconnect_node, :error],
          %{duration: System.monotonic_time() - start},
          %{node: n, topology: topology, reason: :not_part_of_network}
        )

        Cluster.Logger.warn(topology, fn ->
          "disconnect from #{inspect(n)} failed because it is not part of the network"
        end)

        :ok

      reason ->
        :telemetry.execute(
          [:libcluster, :disconnect_node, :error],
          %{duration: System.monotonic_time() - start},
          %{node: n, topology: topology, reason: inspect(reason)}
        )

        Cluster.Logger.warn(topology, fn ->
          "disconnect from #{inspect(n)} failed with: #{inspect(reason)}"
        end)

        {:error, reason}
    end
  end

  defp ensure_exported!(mod, fun, arity) do
    unless function_exported?(mod, fun, arity) do
      raise "#{mod}.#{fun}/#{arity} is undefined!"
    end
  end
end
