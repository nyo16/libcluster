defmodule Cluster.Strategy.Gossip do
  @moduledoc """
  This clustering strategy uses multicast UDP to gossip node names
  to other nodes on the network. These packets are listened for on
  each node as well, and a connection will be established between the
  two nodes if they are reachable on the network, and share the same
  magic cookie. In this way, a cluster of nodes may be formed dynamically.

  The gossip protocol is extremely simple, with a prelude followed by the node
  name which sent the packet. The node name is parsed from the packet, and a
  connection attempt is made. It will fail if the two nodes do not share a cookie.

  By default, the gossip occurs on port 45892, using the multicast address 233.252.1.32

  The gossip protocol is not encrypted by default, but can be by providing a secret
  in the configuration of the strategy (as shown below).
  This can also be used to run multiple clusters with the same multicast configuration,
  as nodes not sharing the same encryption key will not be connected.

  Gossip is intended for trusted networks. Encryption does not authenticate the discovery
  protocol, and anyone who can reach the gossip port can announce node names. Restrict access
  to the gossip port; configuring a secret does not make it safe to expose to untrusted senders.
  If hosts you do not control can reach the port, use `Cluster.Strategy.AuthenticatedGossip`.

  Received packets are never decoded as arbitrary Erlang terms. A heartbeat must be exactly
  the map `%{node: name}` in the external term format, where `name` is a `name@host` atom of
  at most 255 characters; anything else is ignored without creating atoms or other terms.

  Atoms are never garbage collected, so each strategy process creates at most
  `max_new_node_names` atoms (10,000 by default) for node names the VM has not seen before.
  Once that allowance is spent, a warning is logged and heartbeats naming unknown nodes are
  ignored until the strategy restarts; nodes whose names already exist as atoms, including
  every node that has connected to this one, are still discovered. Set it to `0` to accept
  only names that already exist as atoms.

  You may configure the multicast interface, multicast address, the interface address to bind to, the port,
  the TTL of the packets and the optional secret using the following settings:

      config :libcluster,
        topologies: [
          gossip_example: [
            strategy: #{__MODULE__},
            config: [
              port: 45892,
              if_addr: "0.0.0.0",
              multicast_if: "192.168.1.1",
              multicast_addr: "233.252.1.32",
              multicast_ttl: 1,
              secret: "somepassword",
              max_new_node_names: 10_000]]]

  A TTL of 1 will limit packets to the local network, and is the default TTL.

  Multiple nodes on one host share the UDP port. Windows uses the native Winsock
  `SO_REUSEADDR` option, BSD/macOS use `SO_REUSEPORT`, and Linux uses `reuseaddr`.
  Multicast must be permitted on the chosen interface and by the host firewall. A bind failure
  stops the strategy with `{:udp_open_failed, reason, [port: port, if_addr: address]}` so an
  actual port conflict remains visible.

  Optionally, `broadcast_only: true` option can be set which disables multicast and
  only uses broadcasting. This limits connectivity to local network but works on in
  scenarios where multicast is not enabled. Use `multicast_addr` as the broadcast address.

  Example for broadcast only:

      config :libcluster,
        topologies: [
          gossip_example: [
            strategy: #{__MODULE__},
            config: [
              port: 45892,
              if_addr: "0.0.0.0",
              multicast_addr: "255.255.255.255",
              broadcast_only: true]]]

  Debug logging is deactivated by default for this clustering strategy, but it can be easily activated by configuring the application:

      use Mix.Config

      config :libcluster,
        debug: true

  All the checks are done at runtime, so you can flip the debug level without being forced to shutdown your node.
  """
  use GenServer
  use Cluster.Strategy
  import Cluster.Logger

  alias Cluster.Strategy.Gossip.Socket
  alias Cluster.Strategy.State

  @default_max_new_node_names 10_000
  @default_heartbeat_interval 5_000
  @default_max_connecting 100
  @timer_key {__MODULE__, :heartbeat_timer}
  @connecting_key {__MODULE__, :connecting}
  @connected_key {__MODULE__, :connected}
  @self_node_key {__MODULE__, :self_node}
  @pkcs7_pads List.to_tuple(for n <- 1..16, do: :binary.copy(<<n>>, n))

  def start_link(args) do
    GenServer.start_link(__MODULE__, args)
  end

  @impl true
  def init([%State{config: config, list_nodes: list_nodes} = state]) do
    max_new_node_names = max_new_node_names!(config)
    active = socket_active!(config)
    _ = positive_integer!(config, :heartbeat_interval, @default_heartbeat_interval)
    _ = positive_integer!(config, :max_connecting, @default_max_connecting)

    case Socket.open(config, active) do
      {:ok, socket, multicast_addr, port} ->
        secret = Keyword.get(config, :secret, nil)
        if is_binary(secret), do: cache_key(secret)
        init_connected_tracking(list_nodes)
        cache_self_name(list_nodes)
        meta = {multicast_addr, port, socket, secret, max_new_node_names}
        state = %State{state | :meta => meta}
        {:ok, state, {:continue, nil}}

      {:error, reason, context} ->
        {:stop, {:udp_open_failed, reason, context}}
    end
  end

  defp max_new_node_names!(config) do
    case Keyword.get(config, :max_new_node_names, @default_max_new_node_names) do
      max when is_integer(max) and max >= 0 ->
        max

      other ->
        raise ArgumentError,
              "expected :max_new_node_names to be a non-negative integer, got: #{inspect(other)}"
    end
  end

  defp positive_integer!(config, key, default) do
    case Keyword.get(config, key, default) do
      value when is_integer(value) and value > 0 ->
        value

      other ->
        raise ArgumentError,
              "expected #{inspect(key)} to be a positive integer, got: #{inspect(other)}"
    end
  end

  defp socket_active!(config) do
    case Keyword.get(config, :socket_active, true) do
      active when active in [true, :once] ->
        active

      active when is_integer(active) and active > 0 ->
        active

      other ->
        raise ArgumentError,
              "expected :socket_active to be true, :once, or a positive integer, got: #{inspect(other)}"
    end
  end

  # Send stuttered heartbeats
  @impl true
  def handle_continue(_, state), do: handle_info(:heartbeat, state)

  @impl true
  def handle_info(:heartbeat, %State{meta: {multicast_addr, port, socket, _, _}} = state) do
    debug(state.topology, "heartbeat")
    cache_self_name(state.list_nodes)

    case :gen_udp.send(socket, multicast_addr, port, heartbeat(node(), state)) do
      :ok ->
        :ok

      {:error, reason} ->
        warn(state.topology, fn -> "UDP heartbeat send failed: #{inspect(reason)}" end)
    end

    interval = heartbeat_interval(state.config)
    Cluster.Strategy.reschedule_timer(@timer_key, :heartbeat, :rand.uniform(interval))
    {:noreply, state}
  end

  # Handle received heartbeats
  def handle_info(
        {:udp, socket, _ip, _port, <<"heartbeat::", _::binary>> = packet},
        %State{meta: {_, _, _, secret, _}} = state
      )
      when is_nil(secret) do
    state = handle_heartbeat(state, packet)
    maybe_rearm_once(socket, state)
  end

  def handle_info(
        {:udp, socket, _ip, _port, <<iv::binary-size(16)>> <> ciphertext},
        %State{meta: {_, _, _, secret, _}} = state
      )
      when is_binary(secret) do
    state =
      case decrypt(state, ciphertext, secret, iv) do
        {:ok, plaintext} -> handle_heartbeat(state, plaintext)
        _ -> state
      end

    maybe_rearm_once(socket, state)
  end

  def handle_info({:udp, socket, _ip, _port, _}, state) do
    maybe_rearm_once(socket, state)
  end

  def handle_info({:udp_passive, socket}, %State{meta: {_, _, socket, _, _}} = state) do
    resume_socket(socket, state)
  end

  def handle_info({:udp_error, socket, reason}, %State{meta: {_, _, socket, _, _}} = state) do
    warn(state.topology, fn -> "UDP receive error: #{inspect(reason)}" end)
    resume_socket(socket, state)
  end

  def handle_info({:udp_closed, socket}, %State{meta: {_, _, socket, _, _}} = state) do
    resume_socket(socket, state)
  end

  def handle_info({:nodeup, node}, state) do
    case Process.get(@connected_key) do
      %MapSet{} = connected -> Process.put(@connected_key, MapSet.put(connected, node))
      _ -> :ok
    end

    {:noreply, state}
  end

  def handle_info({:nodedown, node}, state) do
    case Process.get(@connected_key) do
      %MapSet{} = connected -> Process.put(@connected_key, MapSet.delete(connected, node))
      _ -> :ok
    end

    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    clear_connecting_ref(ref)
    {:noreply, state}
  end

  def handle_info(_message, state) do
    {:noreply, state}
  end

  defp maybe_rearm_once(socket, %State{config: config, meta: {_, _, own_socket, _, _}} = state)
       when not is_nil(socket) and socket == own_socket do
    if Keyword.get(config || [], :socket_active, true) == :once do
      resume_socket(socket, state)
    else
      {:noreply, state}
    end
  end

  defp maybe_rearm_once(_socket, state), do: {:noreply, state}

  defp resume_socket(socket, %State{config: config} = state) do
    # The socket backend can report udp_closed after a receive error while the
    # socket is still usable, but passive. The inet backend may remain active.
    active = Keyword.get(config || [], :socket_active, true)

    case :inet.setopts(socket, active: active) do
      :ok -> {:noreply, state}
      {:error, reason} -> {:stop, {:udp_rearm_failed, reason}, state}
    end
  end

  @impl true
  def terminate(_reason, %State{meta: {_, _, socket, _, _}}) do
    :gen_udp.close(socket)
    :ok
  end

  # Construct iodata representing packet to send
  defp heartbeat(node_name, %State{meta: {_, _, _, secret, _}})
       when is_nil(secret) do
    ["heartbeat::", :erlang.term_to_binary(%{node: node_name})]
  end

  defp heartbeat(node_name, %State{meta: {_, _, _, secret, _}} = state) when is_binary(secret) do
    payload = :erlang.term_to_binary(%{node: node_name})
    {:ok, iv, msg} = encrypt(state, ["heartbeat::", payload], 11 + byte_size(payload), secret)

    [iv, msg]
  end

  # Upon receipt of a heartbeat, we check to see if the node
  # is connected to us, and if not, we connect to it.
  # If the connection fails, it's likely because the cookie
  # is different, and thus a node we can ignore
  @spec handle_heartbeat(State.t(), binary) :: State.t()
  defp handle_heartbeat(%State{} = state, <<"heartbeat::", rest::binary>>) do
    with {:ok, name} <- decode_heartbeat(rest),
         false <- name == self_name(state.list_nodes),
         {:ok, n, state} <- node_name_to_atom(state, name) do
      debug(state.topology, fn -> "received heartbeat from #{n}" end)

      unless already_connected?(n) do
        connect_async(state, n)
      end

      state
    else
      _ -> state
    end
  end

  defp handle_heartbeat(state, _packet) do
    state
  end

  defp init_connected_tracking({:erlang, :nodes, [:connected]}) do
    :net_kernel.monitor_nodes(true)
    Process.put(@connected_key, MapSet.new(:erlang.nodes(:connected)))
  end

  defp init_connected_tracking(_), do: :ok

  defp already_connected?(node) do
    case Process.get(@connected_key) do
      %MapSet{} = connected -> MapSet.member?(connected, node)
      _ -> false
    end
  end

  defp connect_async(
         %State{topology: topology, connect: connect, list_nodes: list_nodes, config: config},
         n
       ) do
    max_connecting = Keyword.get(config || [], :max_connecting, @default_max_connecting)
    {by_node, by_ref} = connecting_state()

    already_in_flight? =
      case Map.get(by_node, n) do
        {pid, _ref} -> Process.alive?(pid)
        nil -> false
      end

    cond do
      already_in_flight? ->
        :ok

      map_size(by_node) >= max_connecting ->
        # Prune any completed workers whose :DOWN has not yet been handled
        {by_node, by_ref} = prune_dead_connecting(by_node, by_ref)

        if map_size(by_node) < max_connecting do
          spawn_connect(topology, connect, list_nodes, n, by_node, by_ref)
        else
          Process.put(@connecting_key, {by_node, by_ref})
          :ok
        end

      true ->
        spawn_connect(topology, connect, list_nodes, n, by_node, by_ref)
    end
  end

  defp spawn_connect(topology, connect, list_nodes, n, by_node, by_ref) do
    {pid, ref} =
      :erlang.spawn_opt(
        fn -> Cluster.Strategy.connect_nodes(topology, connect, list_nodes, [n]) end,
        [:monitor]
      )

    Process.put(@connecting_key, {Map.put(by_node, n, {pid, ref}), Map.put(by_ref, ref, n)})
    :ok
  end

  defp connecting_state do
    Process.get(@connecting_key) || {%{}, %{}}
  end

  defp clear_connecting_ref(ref) do
    {by_node, by_ref} = connecting_state()

    case Map.pop(by_ref, ref) do
      {nil, _} ->
        :ok

      {node, by_ref} ->
        by_node =
          case Map.get(by_node, node) do
            {_pid, ^ref} -> Map.delete(by_node, node)
            _ -> by_node
          end

        Process.put(@connecting_key, {by_node, by_ref})
    end
  end

  defp prune_dead_connecting(by_node, by_ref) do
    Enum.reduce(by_node, {%{}, by_ref}, fn {node, {pid, ref}}, {acc_node, acc_ref} ->
      if Process.alive?(pid) do
        {Map.put(acc_node, node, {pid, ref}), acc_ref}
      else
        {acc_node, Map.delete(acc_ref, ref)}
      end
    end)
  end

  defp heartbeat_interval(config) do
    case Keyword.get(config || [], :heartbeat_interval, @default_heartbeat_interval) do
      interval when is_integer(interval) and interval > 0 -> interval
      _ -> @default_heartbeat_interval
    end
  end

  defp cache_self_name(list_nodes) do
    current = node()
    name = Atom.to_string(current)

    case Process.get(@self_node_key) do
      {^current, _} ->
        :ok

      {_, _} ->
        # Node distribution identity changed (e.g. Node.start/2 after init); refresh monitor
        init_connected_tracking(list_nodes)

      nil ->
        :ok
    end

    Process.put(@self_node_key, {current, name})
    name
  end

  defp self_name(list_nodes) do
    current = node()

    case Process.get(@self_node_key) do
      {^current, name} -> name
      _ -> cache_self_name(list_nodes)
    end
  end

  # The payload comes from whoever can reach the socket, so it is matched against the one
  # shape our sender produces (the external term format of `%{node: name}`) and never handed
  # to `:erlang.binary_to_term/1,2`. Decoding arbitrary terms would intern every atom the
  # sender names, and the `:safe` option cannot be used because a newly discovered node
  # name is, by definition, an atom this node may not have yet.
  @spec decode_heartbeat(binary) :: {:ok, String.t()} | :error
  defp decode_heartbeat(<<131, 116, 1::32, rest::binary>>) do
    with {:ok, "node", rest} <- decode_atom_text(rest),
         {:ok, name, <<>>} <- decode_atom_text(rest),
         true <- Cluster.Strategy.valid_node_name?(name) do
      {:ok, name}
    else
      _ -> :error
    end
  end

  defp decode_heartbeat(_packet), do: :error

  # SMALL_ATOM_UTF8_EXT and ATOM_UTF8_EXT
  defp decode_atom_text(<<119, size, text::binary-size(size), rest::binary>>),
    do: {:ok, text, rest}

  defp decode_atom_text(<<118, size::16, text::binary-size(size), rest::binary>>),
    do: {:ok, text, rest}

  # ATOM_EXT and SMALL_ATOM_EXT carry Latin-1 text; OTP releases before 26 send them.
  defp decode_atom_text(<<100, size::16, text::binary-size(size), rest::binary>>),
    do: {:ok, :unicode.characters_to_binary(text, :latin1), rest}

  defp decode_atom_text(<<115, size, text::binary-size(size), rest::binary>>),
    do: {:ok, :unicode.characters_to_binary(text, :latin1), rest}

  defp decode_atom_text(_packet), do: :error

  # Atoms are never collected, so only a bounded number of names this node has not seen
  # before are turned into atoms. Names that already exist cost nothing and always resolve.
  defp node_name_to_atom(%State{} = state, name) do
    {:ok, String.to_existing_atom(name), state}
  rescue
    ArgumentError -> new_node_name_to_atom(state, name)
  end

  defp new_node_name_to_atom(%State{meta: {_, _, _, _, 0}}, _name), do: :error

  defp new_node_name_to_atom(%State{meta: meta} = state, name) do
    remaining = elem(meta, 4) - 1

    if remaining == 0 do
      warn(
        state.topology,
        "max_new_node_names reached; ignoring heartbeats from node names not already known"
      )
    end

    {:ok, String.to_atom(name), %State{state | meta: put_elem(meta, 4, remaining)}}
  end

  defp cache_key(password) do
    key = :crypto.hash(:sha256, password)
    Process.put({__MODULE__, :aes_key}, {password, key})
    key
  end

  defp derive_key(password) do
    case Process.get({__MODULE__, :aes_key}) do
      {^password, key} -> key
      _ -> cache_key(password)
    end
  end

  defp encrypt(_state, plaintext_iodata, plaintext_size, password) do
    iv = :crypto.strong_rand_bytes(16)
    key = derive_key(password)
    padding_size = 16 - rem(plaintext_size, 16)
    pad = elem(@pkcs7_pads, padding_size - 1)
    ciphertext = :crypto.crypto_one_time(:aes_256_cbc, key, iv, [plaintext_iodata, pad], true)

    {:ok, iv, ciphertext}
  end

  defp decrypt(_state, ciphertext, password, iv)
       when byte_size(ciphertext) > 0 and rem(byte_size(ciphertext), 16) == 0 do
    key = derive_key(password)
    padded = :crypto.crypto_one_time(:aes_256_cbc, key, iv, ciphertext, false)

    case pkcs7_unpad(padded) do
      {:ok, _plaintext} = result -> result
      :error -> {:error, :unpadding}
    end
  end

  defp decrypt(_state, _ciphertext, _password, _iv), do: {:error, :decrypt}

  #
  # Unpads a message using the PKCS #7 cryptographic message syntax.
  #
  # See: https://tools.ietf.org/html/rfc2315
  defp pkcs7_unpad(<<>>), do: :error

  defp pkcs7_unpad(message) do
    padding_size = :binary.last(message)
    message_size = byte_size(message)

    if padding_size in 1..16 and padding_size <= message_size do
      expected_pad = elem(@pkcs7_pads, padding_size - 1)

      if binary_part(message, message_size, -padding_size) === expected_pad do
        {:ok, binary_part(message, 0, message_size - padding_size)}
      else
        :error
      end
    else
      :error
    end
  end
end
