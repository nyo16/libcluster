defmodule Cluster.StabilityAndPerformanceTest do
  @moduledoc false
  use Cluster.HTTPSFixture, async: false

  import ExUnit.CaptureLog

  alias Cluster.ConnectedNodes
  alias Cluster.Nodes
  alias Cluster.Strategy

  alias Cluster.Strategy.{
    AuthenticatedGossip,
    DNSPoll,
    Epmd,
    Gossip,
    Kubernetes,
    Rancher,
    State
  }

  alias Cluster.Strategy.Kubernetes.{DNS, DNSSRV}
  alias Cluster.Telemetry

  @moduletag capture_log: true

  describe "Cluster.Logger lazy debug" do
    test "does not evaluate closure when debug is disabled" do
      previous = Application.get_env(:libcluster, :debug)
      Application.put_env(:libcluster, :debug, false)

      on_exit(fn ->
        if is_nil(previous),
          do: Application.delete_env(:libcluster, :debug),
          else: Application.put_env(:libcluster, :debug, previous)
      end)

      parent = self()

      assert :ok =
               Cluster.Logger.debug(:lazy_test, fn ->
                 send(parent, :evaluated)
                 "expensive"
               end)

      refute_received :evaluated

      Application.put_env(:libcluster, :debug, true)

      log =
        capture_log(fn ->
          Cluster.Logger.debug(:lazy_test, fn ->
            send(parent, :evaluated)
            "expensive"
          end)
        end)

      assert_received :evaluated
      assert log =~ "[libcluster:lazy_test] expensive"
    end
  end

  describe "Cluster.Supervisor child_spec respect" do
    defmodule CustomSpecStrategy do
      use Cluster.Strategy

      @impl true
      def child_spec(args) do
        %{
          id: __MODULE__,
          start: {__MODULE__, :start_link, [args]},
          restart: :transient,
          shutdown: 10_000,
          type: :worker
        }
      end

      @impl true
      def start_link([%State{}]), do: :ignore
    end

    test "preserves strategy child_spec options while keeping topology as id" do
      {:ok, {sup_flags, [child_spec]}} =
        Cluster.Supervisor.init([
          [custom_topo: [strategy: CustomSpecStrategy, config: []]],
          []
        ])

      assert sup_flags.strategy == :one_for_one
      assert child_spec.id == :custom_topo
      assert child_spec.restart == :transient
      assert child_spec.shutdown == 10_000
    end
  end

  describe "Cluster.Strategy optimizations and error handling" do
    test "short-circuits empty lists and MapSets without invoking list_nodes" do
      list_nodes = {__MODULE__, :fail_if_called, []}
      connect = {Nodes, :connect, [self()]}
      disconnect = {Nodes, :disconnect, [self()]}

      assert :ok = Strategy.connect_nodes(:empty, connect, list_nodes, [])
      assert :ok = Strategy.connect_nodes(:empty, connect, list_nodes, MapSet.new())
      assert :ok = Strategy.disconnect_nodes(:empty, disconnect, list_nodes, [])
      assert :ok = Strategy.disconnect_nodes(:empty, disconnect, list_nodes, MapSet.new())
    end

    test "deduplicates candidate nodes even when connected list is empty" do
      connect = {Nodes, :connect, [self()]}
      list_nodes = {Nodes, :list_nodes, [[]]}

      assert :ok =
               Strategy.connect_nodes(:dedup, connect, list_nodes, [
                 :"a@127.0.0.1",
                 :"a@127.0.0.1"
               ])

      assert_received {:connect, :"a@127.0.0.1"}
      refute_received {:connect, :"a@127.0.0.1"}
    end

    test "connects to multiple nodes concurrently" do
      nodes = for i <- 1..4, do: String.to_atom("parallel#{i}@127.0.0.1")
      connect = {__MODULE__, :slow_connect, [self(), 60]}
      list_nodes = {Nodes, :list_nodes, [[]]}

      start = System.monotonic_time(:millisecond)
      assert :ok = Strategy.connect_nodes(:parallel, connect, list_nodes, nodes)
      elapsed = System.monotonic_time(:millisecond) - start

      # 4 serial 60ms connects would take >= 240ms; concurrent takes ~60ms
      assert elapsed < 180

      for n <- nodes do
        assert_received {:connect, ^n}
      end
    end

    test "handles unexpected connect return values without crashing and includes duration in telemetry" do
      Telemetry.setup_telemetry([:libcluster, :connect_node, :error])
      connect = {Nodes, :connect, [self(), {:error, :boom}]}
      list_nodes = {Nodes, :list_nodes, [[]]}

      assert {:error, [{:"bad@127.0.0.1", {:error, :boom}}]} =
               Strategy.connect_nodes(:err_test, connect, list_nodes, [:"bad@127.0.0.1"])

      assert_receive {:telemetry_event,
                      {[:libcluster, :connect_node, :error], %{duration: duration},
                       %{node: :"bad@127.0.0.1", topology: :err_test, reason: "{:error, :boom}"},
                       _}}

      assert is_integer(duration) and duration >= 0
    end

    test "valid_node_name?/1 validates length, utf8, and single @ correctly" do
      assert Strategy.valid_node_name?("app@127.0.0.1")
      assert Strategy.valid_node_name?(String.duplicate("é", 253) <> "@a")
      refute Strategy.valid_node_name?(String.duplicate("é", 254) <> "@a")
      refute Strategy.valid_node_name?("no-at-sign")
      refute Strategy.valid_node_name?("@host")
      refute Strategy.valid_node_name?("name@")
      refute Strategy.valid_node_name?("a@b@c")
      refute Strategy.valid_node_name?(<<"a@b", 0xFF>>)
    end
  end

  describe "Kubernetes.DNS and Kubernetes.DNSSRV stability fixes" do
    test "Kubernetes.DNS polls once on init (no double-polling bug)" do
      counter = start_supervised!({Agent, fn -> 0 end})

      state = %State{
        topology: :k8s_dns_once,
        config: [
          polling_interval: 60_000,
          service: "app",
          application_name: "node",
          resolver: fn _q ->
            Agent.update(counter, &(&1 + 1))
            {:ok, {:hostent, ~c"app", [~c"alias.local"], :inet, 4, [{10, 0, 0, 1}]}}
          end
        ],
        connect: {Nodes, :connect, [self()]},
        disconnect: {Nodes, :disconnect, [self()]},
        list_nodes: {Nodes, :list_nodes, [[]]}
      }

      server = start_supervised!({DNS, [state]})
      Process.sleep(50)
      assert :sys.get_state(server).meta == MapSet.new([:"node@10.0.0.1"])
      assert Agent.get(counter, & &1) == 1
    end

    test "Kubernetes.DNS preserves membership on transient DNS error and handles CNAME aliases" do
      nodes = start_supervised!({ConnectedNodes, self()})

      result =
        start_supervised!(
          {Agent,
           fn -> {:ok, {:hostent, ~c"app", [~c"cname.app"], :inet, 4, [{10, 0, 0, 1}]}} end}
        )

      state = %State{
        topology: :k8s_dns_preserve,
        config: [
          polling_interval: 60_000,
          service: "app",
          application_name: "node",
          resolver: fn _q -> Agent.get(result, & &1) end
        ],
        connect: {ConnectedNodes, :connect, [nodes]},
        disconnect: {ConnectedNodes, :disconnect, [nodes]},
        list_nodes: {ConnectedNodes, :list_nodes, [nodes]}
      }

      server = start_supervised!({DNS, [state]})
      assert_received {:connect, :"node@10.0.0.1"}

      Agent.update(result, fn _ -> {:error, :timeout} end)
      send(server, :load)
      assert :sys.get_state(server).meta == MapSet.new([:"node@10.0.0.1"])
      refute_received {:disconnect, _}
      assert ConnectedNodes.list_nodes(nodes) == [:"node@10.0.0.1"]
    end

    test "Kubernetes.DNSSRV polls once on init, normalizes CLUSTER_DOMAIN dot, and preserves membership on DNS error" do
      nodes = start_supervised!({ConnectedNodes, self()})
      counter = start_supervised!({Agent, fn -> 0 end}, id: :srv_counter)
      queries = start_supervised!({Agent, fn -> [] end}, id: :srv_queries)

      result =
        start_supervised!(
          {Agent,
           fn ->
             {:ok,
              {:hostent, ~c"svc", [], :srv, 1, [{0, 0, 0, ~c"pod-0.svc.ns.svc.corp.internal"}]}}
           end},
          id: :srv_result
        )

      previous_domain = System.get_env("CLUSTER_DOMAIN")
      System.put_env("CLUSTER_DOMAIN", "corp.internal")

      on_exit(fn ->
        if previous_domain,
          do: System.put_env("CLUSTER_DOMAIN", previous_domain),
          else: System.delete_env("CLUSTER_DOMAIN")
      end)

      state = %State{
        topology: :k8s_srv_fix,
        config: [
          polling_interval: 60_000,
          service: "_web._tcp.svc",
          namespace: "ns",
          application_name: "node",
          resolver: fn q ->
            Agent.update(counter, &(&1 + 1))
            Agent.update(queries, &[q | &1])
            Agent.get(result, & &1)
          end
        ],
        connect: {ConnectedNodes, :connect, [nodes]},
        disconnect: {ConnectedNodes, :disconnect, [nodes]},
        list_nodes: {ConnectedNodes, :list_nodes, [nodes]}
      }

      server = start_supervised!({DNSSRV, [state]})
      Process.sleep(50)
      assert Agent.get(counter, & &1) == 1
      assert Agent.get(queries, & &1) == [~c"_web._tcp.svc.ns.svc.corp.internal."]
      assert ConnectedNodes.list_nodes(nodes) == [:"node@pod-0.svc.ns.svc.corp.internal"]

      Agent.update(result, fn _ -> {:error, :servfail} end)
      send(server, :load)
      assert :sys.get_state(server).meta == MapSet.new([:"node@pod-0.svc.ns.svc.corp.internal"])
      refute_received {:disconnect, _}
    end
  end

  describe "Kubernetes stability and optimizations" do
    test "preserves membership on HTTP 403 with non-JSON body and on malformed HTTP 200 JSON",
         context do
      responses =
        start_supervised!(
          {Agent,
           fn ->
             [
               {200,
                Jason.encode!(%{
                  "items" => [%{"subsets" => [%{"addresses" => [%{"ip" => "10.0.0.1"}]}]}]
                })},
               {403, "<html>Forbidden</html>"},
               {200, "not-valid-json{"}
             ]
           end}
        )

      port =
        start_https(context.valid, fn ->
          Agent.get_and_update(responses, fn [head | tail] ->
            {head, if(tail == [], do: [head], else: tail)}
          end)
        end)

      nodes = start_supervised!({ConnectedNodes, self()})

      state = %State{
        topology: :k8s_resilient,
        config: [
          kubernetes_master: "localhost:#{port}",
          kubernetes_service_account_path: context.directory,
          kubernetes_namespace: "test",
          kubernetes_node_basename: "worker",
          kubernetes_selector: "app=worker",
          polling_interval: 60_000
        ],
        connect: {ConnectedNodes, :connect, [nodes]},
        disconnect: {ConnectedNodes, :disconnect, [nodes]},
        list_nodes: {ConnectedNodes, :list_nodes, [nodes]}
      }

      server = start_supervised!({Kubernetes, [state]})
      assert ConnectedNodes.list_nodes(nodes) == [:"worker@10.0.0.1"]

      # 403 non-JSON must not crash or disconnect
      send(server, :load)
      assert :sys.get_state(server).meta == MapSet.new([:"worker@10.0.0.1"])
      assert ConnectedNodes.list_nodes(nodes) == [:"worker@10.0.0.1"]

      # 200 invalid JSON must not crash or disconnect
      send(server, :load)
      assert :sys.get_state(server).meta == MapSet.new([:"worker@10.0.0.1"])
      assert ConnectedNodes.list_nodes(nodes) == [:"worker@10.0.0.1"]
    end

    test "decompresses gzipped API responses and respects CLUSTER_DOMAIN in format_nodes",
         context do
      System.put_env("CLUSTER_DOMAIN", "corp.internal")

      payload =
        Jason.encode!(%{
          "items" => [
            %{
              "metadata" => %{"namespace" => "prod"},
              "subsets" => [%{"addresses" => [%{"ip" => "10.0.0.9", "hostname" => "app-0"}]}]
            }
          ]
        })

      gzipped = :zlib.gzip(payload)

      port =
        start_https(context.valid, fn ->
          {200, gzipped, [{"content-encoding", "gzip"}]}
        end)

      state = %State{
        topology: :k8s_gzip,
        config: [
          # Also verifies host:port does not get ".corp.internal" appended
          kubernetes_master: "localhost:#{port}",
          kubernetes_service_account_path: context.directory,
          kubernetes_namespace: "prod",
          kubernetes_node_basename: "worker",
          kubernetes_selector: "app=worker",
          kubernetes_service_name: "svc",
          mode: :hostname,
          polling_interval: 60_000
        ],
        connect: {Nodes, :connect, [self()]},
        disconnect: {Nodes, :disconnect, [self()]},
        list_nodes: {Nodes, :list_nodes, [[]]}
      }

      server = start_supervised!({Kubernetes, [state]})

      assert :sys.get_state(server).meta ==
               MapSet.new([:"worker@app-0.svc.prod.svc.corp.internal"])

      assert_received {:connect, :"worker@app-0.svc.prod.svc.corp.internal"}
      assert_received {:tls_request, request}
      assert request =~ ~r/accept-encoding: gzip/i
    end

    test "default CA mode does not follow redirects with bearer token", context do
      destination = start_https(context.valid, ~s({"items":[]}))

      source =
        start_https(context.valid, fn ->
          {302, "", [{"location", "https://localhost:#{destination}/redirected"}]}
        end)

      previous = MapSet.new([:"worker@10.0.0.1"])

      state = %State{
        topology: :k8s_no_redirect,
        meta: previous,
        config: [
          kubernetes_master: "localhost:#{source}",
          kubernetes_service_account_path: context.directory,
          kubernetes_namespace: "test",
          kubernetes_node_basename: "worker",
          kubernetes_selector: "app=worker",
          polling_interval: 60_000
        ],
        connect: {Nodes, :connect, [self()]},
        disconnect: {Nodes, :disconnect, [self()]},
        list_nodes: {Nodes, :list_nodes, [MapSet.to_list(previous)]}
      }

      assert {:ok, loaded} = Kubernetes.init([state])
      assert loaded.meta == previous
      assert_receive {:tls_request, _}
      refute_receive {:tls_request, _}
    end
  end

  describe "DNSPoll and Rancher stability fixes" do
    test "DNSPoll exports child_spec/1 and handles partially missing config without crashing" do
      assert function_exported?(DNSPoll, :child_spec, 1)

      for config <- [[query: "app"], [node_basename: "node"]] do
        state = %State{
          topology: :dns_poll_partial,
          config: [polling_interval: 60_000] ++ config,
          connect: {Nodes, :connect, [self()]},
          disconnect: {Nodes, :disconnect, [self()]},
          list_nodes: {Nodes, :list_nodes, [[]]}
        }

        server = start_supervised!({DNSPoll, [state]}, id: make_ref())
        assert :sys.get_state(server).meta == MapSet.new()
      end
    end

    test "DNSPoll ignores invalid IP tuples from custom resolver without crashing" do
      state = %State{
        topology: :dns_poll_bad_ip,
        config: [
          polling_interval: 60_000,
          query: "app",
          node_basename: "node",
          resolver: fn _q -> [:not_an_ip, {10, 0, 0, 1}] end
        ],
        connect: {Nodes, :connect, [self()]},
        disconnect: {Nodes, :disconnect, [self()]},
        list_nodes: {Nodes, :list_nodes, [[]]}
      }

      server = start_supervised!({DNSPoll, [state]})
      assert :sys.get_state(server).meta == MapSet.new([:"node@10.0.0.1"])
      assert_received {:connect, :"node@10.0.0.1"}
    end

    test "Rancher preserves membership on error and skips containers with empty ips" do
      nodes = start_supervised!({ConnectedNodes, self()})

      responses =
        start_supervised!(
          {Agent,
           fn ->
             [
               Jason.encode!(%{
                 "containers" => [
                   %{"ips" => []},
                   %{"ips" => nil},
                   %{"ips" => ["10.0.0.1"]}
                 ]
               }),
               "bad-json"
             ]
           end}
        )

      Cluster.HTTPFixture.start_proxy(fn ->
        Agent.get_and_update(responses, fn [head | tail] ->
          {head, if(tail == [], do: [head], else: tail)}
        end)
      end)

      state = %State{
        topology: :rancher_resilient,
        config: [node_basename: "worker", polling_interval: 60_000],
        connect: {ConnectedNodes, :connect, [nodes]},
        disconnect: {ConnectedNodes, :disconnect, [nodes]},
        list_nodes: {ConnectedNodes, :list_nodes, [nodes]}
      }

      server = start_supervised!({Rancher, [state]})
      assert ConnectedNodes.list_nodes(nodes) == [:"worker@10.0.0.1"]

      send(server, :load)
      assert :sys.get_state(server).meta == MapSet.new([:"worker@10.0.0.1"])
      assert ConnectedNodes.list_nodes(nodes) == [:"worker@10.0.0.1"]
    end
  end

  describe "Gossip and AuthenticatedGossip stability & performance" do
    test "Gossip handles unexpected messages, invalid if_addr, and non-blocking connections" do
      invalid = %State{
        topology: :gossip_bad_ip,
        config: [if_addr: "not-an-ip", broadcast_only: true]
      }

      assert {:stop, {:udp_open_failed, {:invalid_ip_address, "not-an-ip"}, _}} =
               Gossip.init([invalid])

      state = %State{
        topology: :gossip_async,
        config: [
          port: 0,
          if_addr: "127.0.0.1",
          multicast_addr: "127.0.0.1",
          broadcast_only: true,
          socket_active: 4
        ],
        connect: {__MODULE__, :blocking_connect, [self()]},
        list_nodes: {Nodes, :list_nodes, [[]]}
      }

      server = start_supervised!({Gossip, [state]})
      send(server, :unexpected_message)
      assert Process.alive?(server)

      slow_packet = "heartbeat::" <> :erlang.term_to_binary(%{node: :"slow@127.0.0.2"})
      fast_packet = "heartbeat::" <> :erlang.term_to_binary(%{node: :"fast@127.0.0.3"})

      send(server, {:udp, nil, {127, 0, 0, 1}, 1, slow_packet})
      assert_receive {:connecting, :"slow@127.0.0.2", slow_pid}, 1_000

      # Second peer is processed immediately even while the first connect is blocked
      send(server, {:udp, nil, {127, 0, 0, 1}, 1, fast_packet})
      assert_receive {:connecting, :"fast@127.0.0.3", fast_pid}, 1_000

      send(slow_pid, :release)
      send(fast_pid, :release)
    end

    test "Gossip skips spawning connect workers for peers tracked via :nodeup" do
      state = %State{
        topology: :gossip_connected_skip,
        config: [
          port: 0,
          if_addr: "127.0.0.1",
          multicast_addr: "127.0.0.1",
          broadcast_only: true
        ],
        connect: {Nodes, :connect, [self()]},
        list_nodes: {:erlang, :nodes, [:connected]}
      }

      server = start_supervised!({Gossip, [state]})
      peer = :"gossip-connected@127.0.0.2"
      packet = "heartbeat::" <> :erlang.term_to_binary(%{node: peer})

      send(server, {:nodeup, peer})
      send(server, {:udp, nil, {127, 0, 0, 1}, 1, packet})
      _ = :sys.get_state(server)
      refute_receive {:connect, ^peer}, 100

      send(server, {:nodedown, peer})
      send(server, {:udp, nil, {127, 0, 0, 1}, 1, packet})
      assert_receive {:connect, ^peer}, 1_000
    end

    test "AuthenticatedGossip survives crashing connect workers and skips already-connected peers" do
      secret = "test-secret"

      crash_state = %State{
        topology: :ag_crash_isolation,
        config: [
          secret: secret,
          port: 0,
          if_addr: "127.0.0.1",
          multicast_addr: "127.0.0.1",
          broadcast_only: true
        ],
        connect: {__MODULE__, :crashing_connect, [self()]},
        list_nodes: {Nodes, :list_nodes, [[]]}
      }

      server = start_supervised!({AuthenticatedGossip, [crash_state]}, id: :ag_crash)
      %{meta: %{socket: socket}} = :sys.get_state(server)

      packet = seal_ag(secret, "crash-peer@127.0.0.2", System.os_time(:millisecond))
      send(server, {:udp, socket, {127, 0, 0, 1}, 1, packet})
      assert_receive {:crashing_connect, :"crash-peer@127.0.0.2"}, 1_000

      # GenServer must still be alive with connecting map cleaned up
      Process.sleep(50)
      assert Process.alive?(server)
      assert :sys.get_state(server).meta.connecting == %{}

      # Connected-peer fast path when using default list_nodes
      fast_state = %State{
        topology: :ag_connected_skip,
        config: [
          secret: secret,
          port: 0,
          if_addr: "127.0.0.1",
          multicast_addr: "127.0.0.1",
          broadcast_only: true,
          socket_active: 8
        ],
        connect: {Nodes, :connect, [self()]},
        list_nodes: {:erlang, :nodes, [:connected]}
      }

      fast_server = start_supervised!({AuthenticatedGossip, [fast_state]}, id: :ag_fast)
      %{meta: %{socket: fast_socket}} = :sys.get_state(fast_server)
      peer = :"already-connected@127.0.0.2"

      send(fast_server, {:nodeup, peer})
      assert MapSet.member?(:sys.get_state(fast_server).meta.connected, peer)

      now = System.os_time(:millisecond)

      send(
        fast_server,
        {:udp, fast_socket, {127, 0, 0, 1}, 1, seal_ag(secret, Atom.to_string(peer), now)}
      )

      _ = :sys.get_state(fast_server)
      refute_receive {:connect, ^peer}, 100

      # Once nodedown arrives, next heartbeat triggers connect again
      send(fast_server, {:nodedown, peer})

      send(
        fast_server,
        {:udp, fast_socket, {127, 0, 0, 1}, 1, seal_ag(secret, Atom.to_string(peer), now + 1)}
      )

      assert_receive {:connect, ^peer}, 1_000
    end
  end

  describe "Epmd stability" do
    test "survives unexpected messages and supports async_init" do
      state = %State{
        topology: :epmd_resilient,
        config: [hosts: [:"epmd-peer@127.0.0.1"], timeout: 60_000, async_init: true],
        connect: {Nodes, :connect, [self()]},
        list_nodes: {Nodes, :list_nodes, [[]]}
      }

      server = start_supervised!({Epmd, [state]})
      assert_receive {:connect, :"epmd-peer@127.0.0.1"}, 1_000

      send(server, :stray_message)
      assert Process.alive?(server)
      assert %State{} = :sys.get_state(server)
    end
  end

  def fail_if_called, do: raise("should not have been called")

  def slow_connect(caller, delay_ms, node) do
    Process.sleep(delay_ms)
    send(caller, {:connect, node})
    true
  end

  def blocking_connect(caller, node) do
    send(caller, {:connecting, node, self()})

    receive do
      :release -> true
    end
  end

  def crashing_connect(caller, node) do
    send(caller, {:crashing_connect, node})
    raise "boom"
  end

  defp seal_ag(secret, name, timestamp) do
    extracted = :crypto.mac(:hmac, :sha256, "libcluster authenticated gossip v1", secret)
    key = :crypto.mac(:hmac, :sha256, extracted, <<"aes-256-gcm", 1>>)
    header = <<"LCAG", 1>>
    nonce = :crypto.strong_rand_bytes(12)
    plaintext = <<timestamp::64, name::binary>>
    {body, tag} = :crypto.crypto_one_time_aead(:aes_256_gcm, key, nonce, plaintext, header, true)
    header <> nonce <> body <> tag
  end
end
