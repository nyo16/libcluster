defmodule Cluster.Strategy.Gossip.Socket do
  @moduledoc false
  # UDP socket setup shared by the gossip strategies.

  @default_port 45892
  @default_addr {0, 0, 0, 0}
  @default_multicast_addr {233, 252, 1, 32}
  @sol_socket 0xFFFF
  @so_reuseport 0x0200
  @windows_so_reuseaddr 0x0004

  @type context :: [port: :inet.port_number(), if_addr: :inet.ip4_address()]

  @doc """
  Opens the gossip socket described by a strategy's `config`.

  `active` is the socket's initial active mode. Returns the socket together with the
  address and port heartbeats are sent to.
  """
  @spec open(keyword, true | :once | pos_integer()) ::
          {:ok, :gen_udp.socket(), :inet.ip4_address(), :inet.port_number()}
          | {:error, term, context}
  def open(config, active) do
    port = Keyword.get(config, :port, @default_port)
    broadcast_only? = Keyword.get(config, :broadcast_only, false)
    ttl = Keyword.get(config, :multicast_ttl, 1)
    multicast_if = Keyword.get(config, :multicast_if)

    with {:ok, ip} <- sanitize_ip(Keyword.get(config, :if_addr, @default_addr)),
         {:ok, multicast_addr} <-
           sanitize_ip(Keyword.get(config, :multicast_addr, @default_multicast_addr)),
         {:ok, multicast_opts} <-
           build_multicast_opts(broadcast_only?, multicast_if, multicast_addr, ttl) do
      options =
        [
          :binary,
          active: active,
          ip: ip,
          reuseaddr: true,
          broadcast: true
        ] ++ multicast_opts ++ reuse_port()

      case :gen_udp.open(port, options) do
        {:ok, socket} -> {:ok, socket, multicast_addr, port}
        {:error, reason} -> {:error, reason, [port: port, if_addr: ip]}
      end
    else
      {:error, reason} ->
        {:error, reason, [port: port, if_addr: Keyword.get(config, :if_addr, @default_addr)]}
    end
  end

  defp build_multicast_opts(true, _multicast_if, _multicast_addr, _ttl), do: {:ok, []}

  defp build_multicast_opts(false, nil, multicast_addr, ttl) do
    {:ok,
     [
       multicast_ttl: ttl,
       multicast_loop: true,
       add_membership: {multicast_addr, {0, 0, 0, 0}}
     ]}
  end

  defp build_multicast_opts(false, multicast_if, multicast_addr, ttl) do
    with {:ok, mif} <- sanitize_ip(multicast_if) do
      {:ok,
       [
         multicast_if: mif,
         multicast_ttl: ttl,
         multicast_loop: true,
         add_membership: {multicast_addr, mif}
       ]}
    end
  end

  defp reuse_port() do
    case :os.type() do
      {:unix, os_name} when os_name in [:darwin, :freebsd, :openbsd, :netbsd] ->
        [{:raw, @sol_socket, @so_reuseport, <<1::native-32>>}]

      {:win32, _} ->
        # Set the native option explicitly: the inet driver's cached Windows
        # reuse flags can suppress setsockopt even when the OS option is unset.
        [{:raw, @sol_socket, @windows_so_reuseaddr, <<1::native-32>>}]

      _ ->
        []
    end
  end

  defp sanitize_ip({_a, _b, _c, _d} = ip), do: {:ok, ip}

  defp sanitize_ip(ip) when is_binary(ip) do
    case :inet.parse_ipv4_address(String.to_charlist(ip)) do
      {:ok, addr} -> {:ok, addr}
      {:error, _} -> {:error, {:invalid_ip_address, ip}}
    end
  end

  defp sanitize_ip(other), do: {:error, {:invalid_ip_address, other}}
end
