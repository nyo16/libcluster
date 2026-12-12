defmodule Cluster.Strategy.Kubernetes do
  @default_polling_interval 5_000
  @kubernetes_master "kubernetes.default.svc"
  @service_account_path "/var/run/secrets/kubernetes.io/serviceaccount"

  @moduledoc """
  This clustering strategy works by fetching endpoints, pods, or EndpointSlices, filtered by
  given Kubernetes namespace and label.

  > This strategy requires a service account with the ability to list endpoints or pods. If you want
  > to avoid that, you could use one of the DNS-based strategies instead.
  >
  > See `Cluster.Strategy.Kubernetes.DNS` and `Cluster.Strategy.Kubernetes.DNSSRV`.
  > EndpointSlice lookup needs `list` permission for `discovery.k8s.io/endpointslices` instead.

  It assumes that all Erlang nodes are using longnames - `<basename>@<ip_or_domain>`:

  + all nodes are using the same `<basename>`
  + all nodes are using unique `<ip_or_domain>`

  In `<basename>@<ip_or_domain>`:

  + `<basename>` would be the value configured by `:kubernetes_node_basename` option.
  + `<ip_or_domain>` would be the value which is controlled by following options:
     - `:kubernetes_namespace`
     - `:kubernetes_selector`
     - `:kubernetes_service_name`
     - `:kubernetes_ip_lookup_mode`
     - `:kubernetes_use_cached_resources`
     - `:mode`

  ## Getting `<basename>`

  As said above, the basename is configured by `:kubernetes_node_basename` option.

  The basename of each peer's running node must match `:kubernetes_node_basename`. The Mix release name is
  only the default basename in the examples below; an explicit `RELEASE_NODE` can override it.
  See [Kubernetes node naming](readme.html#kubernetes-node-naming) for runtime release configuration
  and troubleshooting long names, peer identities and connectivity.

  ## Getting `<ip_or_domain>`

  ### `:kubernetes_namespace` and `:kubernetes_selector` option

  These options select a namespace and a label selector on the resource being queried.
  Labels on Pods or legacy Endpoints are not automatically usable as EndpointSlice selectors.

  ### `:kubernetes_ip_lookup_mode` option

  These option configures where to lookup the required IP.

  Available values:

  + `:endpoints` (default)
  + `:pods`
  + `:endpoint_slices`

  #### :endpoints

  When setting this value, this strategy will lookup IP from endpoints.

  In order for your endpoints to be found they should be returned when you run:

      kubectl get endpoints -l app=myapp

  Then, this strategy will fetch the addresses of all endpoints with that label and attempt to
  connect.

  #### :pods

  When setting this value, this strategy will lookup IP from pods directly.

  In order for your pods to be found they should be returned when you run:

      kubectl get pods -l app=myapp

  This strategy attempts to connect pods with that label and a nonempty pod IP, excluding pods
  with a non-null `metadata.deletionTimestamp` or a terminal phase (`Succeeded` or `Failed`).
  Other pods remain discoverable even when they are not Ready, so applications can make
  readiness depend on cluster formation without blocking discovery.

  #### :endpoint_slices

  This opt-in mode uses `discovery.k8s.io/v1`, available since Kubernetes 1.21. It lists all
  matching EndpointSlices and combines their IPv4 and IPv6 addresses, removing duplicates.
  FQDN address types are not supported. An endpoint is eligible unless `ready` is explicitly
  `false` or `terminating` is explicitly `true`; missing conditions use the API defaults.
  `serving` does not override these rules. Services that publish not-ready addresses can still
  support discovery before application readiness, but terminating endpoints are excluded.

  Select slices explicitly by their labels, typically the Service association:

      kubernetes_ip_lookup_mode: :endpoint_slices,
      kubernetes_namespace: "default",
      kubernetes_selector: "kubernetes.io/service-name=myapp",
      kubernetes_node_basename: "myapp"

  `:kubernetes_service_name` retains its hostname-formatting role; it does not add a discovery
  filter. When migrating, replace an old selector such as `app=myapp` if that label is not
  present on the slices. Verify selection with:

      kubectl get endpointslices -n default -l kubernetes.io/service-name=myapp

  Grant the service account namespace-scoped `list` permission using the
  [example Role](https://github.com/bitwalker/libcluster/blob/main/priv/endpointslice-viewer.yaml)
  and bind it with a RoleBinding. No legacy Endpoints, Pod,
  `get`, or `watch` permission is needed for this mode. The existing lookup modes and default
  remain available; a permission error never triggers a fallback to another resource.

  Lists request pages of up to 500 slices. All pages must succeed before membership changes;
  HTTP errors (including authorization or expired continuation), transport failures and invalid
  responses retain the previous membership until a fresh list on the next poll. A successful
  empty list removes previous members. This mode polls; it does not watch the API.

  ### `kubernetes_use_cached_resources` option

  This option requests `resourceVersion=0`, allowing a cached response that may be stale.
  Kubernetes resource versions are opaque identifiers, not counters. EndpointSlice continuation
  requests omit resourceVersion to follow the server's snapshot token. Older API servers may
  ignore page limits when the initial request uses resourceVersion=0.

  ### `:mode` option

  These option configures how to build the longname.

  Available values:

  + `:ip` (default)
  + `:dns`
  + `:hostname`

  #### :ip

  In this mode, the IP address is used directly. The longname will be something like:

      myapp@<ip>

  Getting this mode to work requires:

  1. exposing pod IP from Kubernetes to the Erlang node.
  2. setting the name of Erlang node according to the exposed information

  First, expose required information from Kubernetes as environment variables of Erlang node:

      # deployment.yaml
      env:
      - name: POD_IP
        valueFrom:
          fieldRef:
            fieldPath: status.podIP

  Then, set the name of Erlang node by using the exposed environment variables. If you use mix releases, you
  can configure the required options in `rel/env.sh.eex`:

      # rel/env.sh.eex
      export RELEASE_DISTRIBUTION=name
      export RELEASE_NODE="<%= @release.name %>@${POD_IP}"

  > `export RELEASE_DISTRIBUTION=name` will append a `-name` option to the `start` command directly
  > and requires no further changes to the `vm.args`.

  #### :hostname

  In this mode, the hostname is used directly. The longname will be something like:

      myapp@<hostname>.<service_name>.<namespace>.svc.<cluster_domain>

  Getting `:hostname` mode to work requires:

  1. deploying pods as a StatefulSet (otherwise, hostname is not set for pods)
  2. setting `:kubernetes_service_name` to the name of the Kubernetes service that is being lookup
  3. setting the name of Erlang node according to hostname of pods

  Then, set the name of Erlang node by using the hostname of pod. If you use mix releases, you can
  configure the required options in `rel/env.sh.eex`:

      # rel/env.sh.eex
      export RELEASE_DISTRIBUTION=name
      export RELEASE_NODE="<%= @release.name %>@$(hostname -f)"

  > `hostname -f` returns the whole FQDN, which is something like:
  > `$(hostname).${SERVICE_NAME}.${NAMESPACE}.svc.${CLUSTER_DOMAIN}"`.

  #### :dns

  In this mode, an IP-based pod A record is used. The longname will be something like:

      myapp@<pod_a_record>.<namespace>.pod.<cluster_domain>

  Getting `:dns` mode to work requires:

  1. exposing pod IP from Kubernetes to the Erlang node
  2. setting the name of Erlang node according to the exposed information

  First, expose required information from Kubernetes as environment variables of Erlang node:

      # deployment.yaml
      env:
      - name: NAMESPACE
        valueFrom:
          fieldRef:
            fieldPath: metadata.namespace
      - name: POD_IP
        valueFrom:
          fieldRef:
            fieldPath: status.podIP

  Then, set the name of Erlang node by using the exposed environment variables. If you use mix
  releases, you can configure the required options in `rel/env.sh.eex`:

      # rel/env.sh.eex
      export POD_A_RECORD=$(echo $POD_IP | sed 's/\./-/g')
      export CLUSTER_DOMAIN=cluster.local  # modify this value according to your actual situation
      export RELEASE_DISTRIBUTION=name
      export RELEASE_NODE="<%= @release.name %>@${POD_A_RECORD}.${NAMESPACE}.pod.${CLUSTER_DOMAIN}"

  IP-derived Pod DNS names require support from your cluster DNS configuration. CoreDNS needs
  `pods insecure` or `pods verified`; Pod records are disabled by default. IPv6 formatting
  replaces colons with hyphens, preserving compression (`2001:db8::1` becomes `2001-db8--1`).
  Older CoreDNS verified implementations recognize only a Pod's primary IP, so secondary
  dual-stack addresses may not resolve. Check your DNS implementation before using this mode.

  ### Which mode is the best one?

  There is no best, only the best for you:

  + If you're not using a StatefulSet, use `:ip` or `:dns`.
  + If you're using a StatefulSet, use `:hostname`.

  And, there is one thing that can be taken into consideration. When using `:ip` or `:dns`, you
  can establish a remote shell (as well as run observer) by using `kubectl port-forward` in combination
  with some entries in `/etc/hosts`.

  ## Polling Interval

  The default interval to sync topologies is `#{@default_polling_interval}`
  (#{div(@default_polling_interval, 1000)} seconds). You can configure it with `:polling_interval` option.

  ## Membership during shutdown

  Changes to discovered membership take effect on the next successful poll that observes them.
  API/controller updates and cached responses can add delay; failed disconnections are retried
  on subsequent polls.

  In `:endpoints` mode, discovery uses the API's ready `addresses` and ignores
  `notReadyAddresses`. Removal therefore depends on the controller or operator updating the
  Endpoints resource. In `:pods` mode, a deletion timestamp or terminal phase removes a pod;
  changing readiness alone does not remove it.
  EndpointSlice discovery additionally excludes explicit terminating conditions, even when a
  Service's `publishNotReadyAddresses` setting makes the endpoint appear ready.

  Removing an endpoint does not prevent incoming distribution connections. A departing node
  can reconnect through its own still-running discovery strategies: it may continue to discover
  surviving nodes even after those nodes stop discovering it. After a successful disconnect,
  later polls do not continuously evict a peer that reconnects. This can happen with just
  two nodes, without transitive connections. Topologies may intentionally discover other service
  roles, so absence of the local node from one topology is not a signal to shut it down.

  Coordinate a planned departure in the application:

  1. Stop **all** local discovery strategies through their supervising parent, so they cannot
     reconnect the departing node or restart during draining. With the supervision tree in the
     README, stop the cluster supervisor through its parent:

         :ok = Supervisor.terminate_child(MyApp.Supervisor, Cluster.Supervisor)

     Use your actual parent and child ID, which may differ from the supervisor's registered
     name. Repeat for any other discovery supervisors. Calling `GenServer.stop/1` on a permanent
     strategy worker allows its supervisor to restart it; stopping one topology leaves others
     able to reconnect. Terminating discovery does not itself close existing connections.
  2. Stop accepting new work and withdraw application readiness. Verify that the resource used
     by the surviving nodes no longer advertises the departing peer. Services with
     `publishNotReadyAddresses: true` can continue advertising it despite readiness withdrawal;
     legacy Endpoints has no termination condition to filter. EndpointSlice mode excludes
     endpoints explicitly marked `terminating`, including when their `ready` condition is true.
  3. Allow surviving nodes to observe that change and complete a successful poll and
     disconnection. Check the actual API response and their connected-node state rather than
     assuming a fixed sleep is sufficient. API/controller lag, caching and request failures
     can delay convergence. Drain application work with a deadline before stopping the BEAM;
     cluster membership does not migrate in-flight work or update an application's routing cache.

  Run this coordination while the application can still process it, for example from an
  application-owned shutdown hook. Kubernetes starts endpoint updates concurrently with pod
  shutdown, so a `preStop` hook cannot guarantee it runs before membership withdrawal. Include
  hook execution, observation and work draining in `terminationGracePeriodSeconds`; see the
  [Kubernetes termination flow](https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle/#pod-termination-flow).
  This sequence prevents local discovery retries; application-initiated or transitive distribution
  connections can still reconnect a peer. Strict admission control requires a separate policy.

  ## Getting cluster information

  > In general, you don't need to read this, the default values will work.

  This strategy fetchs information of endpoints or pods by accessing the REST API provided by
  Kubernetes.

  The base URL of the REST API has two parts:

      <master_name>.<cluster_domain>

  `<master_name>` is configured by following options:

  + `:kubernetes_master` - the default value is `#{@kubernetes_master}`

  `<cluster_domain>` is configured by following options and environment variables:

  + `:kubernetes_cluster_name` - the default value is `cluster`, and the final cluster domain will be `<cluster_name>.local`
  + `CLUSTER_DOMAIN` - when this environment variable is provided, `:kubernetes_cluster_name` will be ignored

  > `<master_name>` and `<cluster_domain>` also affect each other, checkout the source code for more
  > details.

  Besides the base URL of the REST API, a service account must be provided. The service account is
  configured by following options:

  + `:kubernetes_service_account_path` - the default value is `#{@service_account_path}`

  By default, the service account directory must contain a readable `ca.crt` that trusts the
  Kubernetes API server. TLS peer and hostname verification are always enabled. If the CA file
  is missing or invalid, discovery fails without sending the bearer token, retains the last
  known membership, and retries on the next poll. Restore the mounted CA file to resume discovery.

  ### Explicitly trusted self-signed servers

  For an API server that presents a self-signed server certificate, configure a separate PEM file:

      kubernetes_trusted_peer_cert_file: "/var/run/secrets/kubernetes-api/peers.pem"

  This optional setting selects trust in the complete server certificates listed in that file.
  When set, the service-account `ca.crt` is not used and there is no fallback to CA trust. When
  unset or `nil`, the default CA verification above applies. A self-signed CA that issues a
  separate server certificate belongs in `ca.crt`; it does not need this setting.

  The peer file must contain one or more PEM `CERTIFICATE` entries, with no private keys or
  invalid certificate entries. Only a listed self-signed certificate can authenticate the server;
  another certificate with the same public key is not sufficient. Its signature, validity dates,
  hostname or IP address, and critical extensions are checked. Extended key usage, when present,
  must permit `serverAuth`; key usage, when present, must permit `digitalSignature`. Certificates
  restricted to static RSA key encipherment are not supported in this mode. Configure the API
  hostname/IP that the certificate identifies; the port is not part of that identity.

  Obtain peer certificates through a trusted channel and mount the file read-only. The file is
  reloaded on each poll. For rotation, atomically replace it with a bundle containing both the
  old and new certificates, rotate the server, then remove the old certificate. A listed expired
  certificate does not prevent another listed valid certificate from working. EndpointSlice
  pagination uses the trust bundle loaded at the start of that poll.

  Missing, empty, unreadable or invalid peer files fail discovery before credentials are sent,
  preserve membership, and recover when the file is repaired. Peer mode opens a fresh TLS
  connection for every request and disables session resumption, so later polls cannot reuse
  removed trust. Redirects are not followed in this mode; configure the API's final address.

  ## An example configuration

      config :libcluster,
        topologies: [
          erlang_nodes_in_k8s: [
            strategy: #{__MODULE__},
            config: [
              mode: :ip,
              kubernetes_node_basename: "myapp",
              kubernetes_selector: "app=myapp",
              kubernetes_namespace: "my_namespace",
              polling_interval: 10_000
            ]
          ]
        ]

  """
  use GenServer
  use Cluster.Strategy
  import Cluster.Logger

  alias Cluster.Strategy.State
  alias Cluster.Strategy.Kubernetes.EndpointSlice
  alias Cluster.Strategy.Kubernetes.TLS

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

  defp load(%State{topology: topology, meta: previous_nodes} = state) do
    new_nodelist =
      case get_nodes(state) do
        {:ok, nodes} ->
          discovered = MapSet.new(nodes)
          removed = MapSet.difference(previous_nodes, discovered)

          discovered =
            if MapSet.size(removed) == 0 do
              discovered
            else
              case Cluster.Strategy.disconnect_nodes(
                     topology,
                     state.disconnect,
                     state.list_nodes,
                     removed
                   ) do
                :ok ->
                  discovered

                {:error, bad_nodes} ->
                  # Add back the nodes which should have been removed, but which couldn't be for some reason
                  Enum.reduce(bad_nodes, discovered, fn {n, _}, acc ->
                    MapSet.put(acc, n)
                  end)
              end
            end

          case Cluster.Strategy.connect_nodes(
                 topology,
                 state.connect,
                 state.list_nodes,
                 discovered
               ) do
            :ok ->
              discovered

            {:error, bad_nodes} ->
              # Remove the nodes which should have been added, but couldn't be for some reason
              Enum.reduce(bad_nodes, discovered, fn {n, _}, acc ->
                MapSet.delete(acc, n)
              end)
          end

        :error ->
          # Preserve previous membership without mutating it on discovery failure.
          previous_nodes
      end

    interval = Cluster.Strategy.jittered_interval(polling_interval(state), state.config)
    Cluster.Strategy.reschedule_timer(@timer_key, :load, interval)

    %State{state | meta: new_nodelist}
  end

  defp polling_interval(%State{config: config}) do
    Keyword.get(config, :polling_interval, @default_polling_interval)
  end

  @spec get_token(String.t()) :: {:ok, String.t()} | {:error, term()}
  defp get_token(service_account_path) do
    path = Path.join(service_account_path, "token")

    case File.read(path) do
      {:ok, content} -> {:ok, String.trim(content)}
      {:error, :enoent} -> {:ok, ""}
      {:error, reason} -> {:error, {:token_read_failed, reason}}
    end
  end

  @spec get_namespace(String.t(), String.t() | nil) :: String.t()
  if Mix.env() == :test do
    defp get_namespace(_service_account_path, nil), do: "__libcluster_test"
  else
    @namespace_cache_key {__MODULE__, :namespace}

    defp get_namespace(service_account_path, nil) do
      case Process.get(@namespace_cache_key) do
        {^service_account_path, ns} ->
          ns

        _ ->
          path = Path.join(service_account_path, "namespace")

          case File.read(path) do
            {:ok, content} ->
              ns = String.trim(content)
              Process.put(@namespace_cache_key, {service_account_path, ns})
              ns

            {:error, _} ->
              ""
          end
      end
    end
  end

  defp get_namespace(_, namespace), do: namespace

  @spec get_nodes(State.t()) :: {:ok, [atom()]} | :error
  defp get_nodes(%State{topology: topology, config: config} = state) do
    service_account_path =
      Keyword.get(config, :kubernetes_service_account_path, @service_account_path)

    cluster_name = Keyword.get(config, :kubernetes_cluster_name, "cluster")
    master_name = Keyword.get(config, :kubernetes_master, @kubernetes_master)
    cluster_domain = System.get_env("CLUSTER_DOMAIN", "#{cluster_name}.local")

    master = resolve_master(master_name, cluster_domain)
    url = "https://#{master}"
    peer_file = Keyword.get(config, :kubernetes_trusted_peer_cert_file)

    case TLS.options(service_account_path, peer_file, url) do
      {:ok, http_options, request_options} ->
        get_nodes(state, service_account_path, url, http_options, request_options)

      {:error, reason} ->
        error(topology, fn -> "cannot configure kubernetes TLS trust: #{inspect(reason)}" end)
        :error
    end
  end

  defp resolve_master(master_name, cluster_domain) do
    case :inet.parse_address(String.to_charlist(master_name)) do
      {:ok, {_, _, _, _}} ->
        master_name

      {:ok, {_, _, _, _, _, _, _, _}} ->
        "[#{master_name}]"

      {:error, _} ->
        cond do
          cluster_domain == "" ->
            master_name

          String.ends_with?(master_name, cluster_domain) ->
            master_name

          String.ends_with?(master_name, ".") ->
            # The dot at the end is used to determine that the name is "final"
            master_name

          String.contains?(master_name, ":") ->
            # Explicit host:port or bracketed IPv6 literal should not have cluster_domain appended
            master_name

          :else ->
            master_name <> "." <> cluster_domain
        end
    end
  end

  defp get_nodes(
         %State{topology: topology, config: config},
         service_account_path,
         base_url,
         http_options,
         request_options
       ) do
    namespace = get_namespace(service_account_path, Keyword.get(config, :kubernetes_namespace))
    app_name = Keyword.get(config, :kubernetes_node_basename)
    selector = Keyword.get(config, :kubernetes_selector)
    ip_lookup_mode = Keyword.get(config, :kubernetes_ip_lookup_mode, :endpoints)
    use_cache = Keyword.get(config, :kubernetes_use_cached_resources, false)
    resource_version = if use_cache, do: 0, else: nil

    cond do
      app_name != nil and selector != nil and
          ip_lookup_mode in [:endpoints, :pods, :endpoint_slices] ->
        case get_token(service_account_path) do
          {:ok, token} ->
            fetch_nodes(
              topology,
              config,
              base_url,
              http_options,
              request_options,
              token,
              namespace,
              selector,
              ip_lookup_mode,
              resource_version
            )

          {:error, reason} ->
            error(topology, fn ->
              "cannot read kubernetes service account token: #{inspect(reason)}"
            end)

            :error
        end

      app_name == nil ->
        warn(
          topology,
          "kubernetes strategy is selected, but :kubernetes_node_basename is not configured!"
        )

        {:ok, []}

      selector == nil ->
        warn(
          topology,
          "kubernetes strategy is selected, but :kubernetes_selector is not configured!"
        )

        {:ok, []}

      ip_lookup_mode not in [:endpoints, :pods, :endpoint_slices] ->
        warn(
          topology,
          "kubernetes strategy is selected, but :kubernetes_ip_lookup_mode is invalid: #{inspect(ip_lookup_mode)}"
        )

        :error

      :else ->
        warn(topology, "kubernetes strategy is selected, but is not configured!")
        {:ok, []}
    end
  end

  defp fetch_nodes(
         topology,
         config,
         base_url,
         http_options,
         request_options,
         token,
         namespace,
         selector,
         ip_lookup_mode,
         resource_version
       ) do
    query_params =
      []
      |> apply_param(:labelSelector, selector)
      |> apply_param(:resourceVersion, resource_version)

    path =
      case ip_lookup_mode do
        :endpoints ->
          "api/v1/namespaces/#{namespace}/endpoints"

        :pods ->
          "api/v1/namespaces/#{namespace}/pods"

        :endpoint_slices ->
          "apis/discovery.k8s.io/v1/namespaces/#{namespace}/endpointslices"
      end

    headers = [
      {~c"authorization", ~c"Bearer #{token}"},
      {~c"accept-encoding", ~c"gzip"}
    ]

    url = "#{base_url}/#{path}"

    if ip_lookup_mode == :endpoint_slices do
      case EndpointSlice.list(
             url,
             headers,
             http_options,
             request_options,
             query_params,
             namespace
           ) do
        {:ok, nodes} ->
          {:ok, format_nodes(nodes, config)}

        {:error, reason} ->
          error(topology, fn -> "cannot list kubernetes EndpointSlices: #{inspect(reason)}" end)
          :error
      end
    else
      query = URI.encode_query(query_params, :rfc3986)

      case :httpc.request(:get, {~c"#{url}?#{query}", headers}, http_options, request_options) do
        {:ok, {{_version, 200, _status}, resp_headers, body}} ->
          with {:ok, raw_body} <- maybe_gunzip(resp_headers, body),
               {:ok, decoded} <- Jason.decode(raw_body) do
            {:ok,
             parse_response(ip_lookup_mode, decoded, namespace)
             |> format_nodes(config)}
          else
            {:error, reason} ->
              error(topology, fn ->
                "cannot decode kubernetes response: #{inspect(reason)}"
              end)

              :error
          end

        {:ok, {{_version, 403, _status}, resp_headers, body}} ->
          msg = extract_error_message(resp_headers, body)
          warn(topology, fn -> "cannot query kubernetes (unauthorized): #{msg}" end)
          :error

        {:ok, {{_version, code, status}, _headers, body}} ->
          warn(topology, fn -> "cannot query kubernetes (#{code} #{status}): #{inspect(body)}" end)

          :error

        {:error, reason} ->
          error(topology, fn -> "request to kubernetes failed!: #{inspect(reason)}" end)
          :error
      end
    end
  end

  @doc false
  def maybe_gunzip(headers, body) do
    gzip? =
      Enum.any?(headers, fn {k, v} ->
        :string.lowercase(k) == ~c"content-encoding" and
          :string.find(:string.lowercase(v), ~c"gzip") != :nomatch
      end)

    if gzip? do
      try do
        {:ok, :zlib.gunzip(body)}
      rescue
        _ -> {:error, :invalid_gzip_body}
      end
    else
      {:ok, body}
    end
  end

  defp extract_error_message(resp_headers, body) do
    with {:ok, raw_body} <- maybe_gunzip(resp_headers, body),
         {:ok, %{"message" => msg}} when is_binary(msg) <- Jason.decode(raw_body) do
      msg
    else
      _ -> inspect(body)
    end
  end

  defp apply_param(params, key, value) when value != nil do
    [{key, value} | params]
  end

  defp apply_param(params, _key, _value), do: params

  defp parse_response(:endpoints, resp, namespace) do
    case resp do
      %{"items" => items} when is_list(items) ->
        Enum.flat_map(items, fn
          %{"subsets" => subsets} = endpoint when is_list(subsets) ->
            endpoint_namespace = get_in(endpoint, ["metadata", "namespace"]) || namespace

            Enum.flat_map(subsets, fn
              %{"addresses" => addresses} when is_list(addresses) ->
                Enum.flat_map(addresses, fn
                  %{"ip" => ip} = address when is_binary(ip) and ip != "" ->
                    ns = get_in(address, ["targetRef", "namespace"]) || endpoint_namespace
                    [%{ip: ip, namespace: ns, hostname: address["hostname"]}]

                  _ ->
                    []
                end)

              _ ->
                []
            end)

          _ ->
            []
        end)

      _ ->
        []
    end
  end

  defp parse_response(:pods, resp, _namespace) do
    case resp do
      %{"items" => items} when is_list(items) ->
        Enum.flat_map(items, fn
          %{"metadata" => %{"deletionTimestamp" => timestamp}} when not is_nil(timestamp) ->
            []

          %{"status" => %{"phase" => phase}} when phase in ["Succeeded", "Failed"] ->
            []

          %{
            "status" => %{"podIP" => ip},
            "metadata" => %{"namespace" => ns},
            "spec" => pod_spec
          }
          when is_binary(ip) and ip != "" and is_map(pod_spec) ->
            [%{ip: ip, namespace: ns, hostname: pod_spec["hostname"]}]

          _ ->
            []
        end)

      _ ->
        []
    end
  end

  defp format_nodes(nodes, config) do
    mode = Keyword.get(config, :mode, :ip)
    app_name = Keyword.fetch!(config, :kubernetes_node_basename)
    cluster_name = Keyword.get(config, :kubernetes_cluster_name, "cluster")
    service_name = Keyword.get(config, :kubernetes_service_name)

    cluster_domain =
      case System.get_env("CLUSTER_DOMAIN") do
        domain when is_binary(domain) and domain != "" -> String.trim_trailing(domain, ".")
        _ -> "#{cluster_name}.local"
      end

    Enum.reduce(nodes, [], fn node_info, acc ->
      case format_node(mode, node_info, app_name, cluster_domain, service_name) do
        nil -> acc
        node_atom -> [node_atom | acc]
      end
    end)
    |> Enum.reverse()
  end

  defp format_node(:ip, %{ip: ip}, app_name, _cluster_domain, _service_name) do
    to_valid_node_atom("#{app_name}@#{ip}")
  end

  defp format_node(
         :hostname,
         %{hostname: hostname, namespace: namespace},
         app_name,
         cluster_domain,
         service_name
       )
       when is_binary(hostname) and hostname != "" and is_binary(service_name) and
              service_name != "" do
    to_valid_node_atom(
      "#{app_name}@#{hostname}.#{service_name}.#{namespace}.svc.#{cluster_domain}"
    )
  end

  defp format_node(:hostname, _node_info, _app_name, _cluster_domain, _service_name), do: nil

  defp format_node(:dns, %{ip: ip, namespace: namespace}, app_name, cluster_domain, _service_name) do
    ip = String.replace(ip, [".", ":"], "-")
    to_valid_node_atom("#{app_name}@#{ip}.#{namespace}.pod.#{cluster_domain}")
  end

  defp format_node(_mode, _node_info, _app_name, _cluster_domain, _service_name), do: nil

  defp to_valid_node_atom(name) do
    if Cluster.Strategy.valid_node_name?(name) do
      String.to_atom(name)
    else
      nil
    end
  end
end
