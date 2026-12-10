defmodule Observer.Web.Api do
  @moduledoc """
  Read-only JSON API over the Observer Web collectors, mounted with
  `Observer.Web.Router.observer_api/2`.

  The API is aimed at automation and AI agents: every endpoint returns a bounded, JSON-encoded
  snapshot of the same data the dashboard pages render, collected through the existing RPC
  layer, so it works against any node in the cluster.

  ## Endpoints

  Most endpoints accept an optional `node` query parameter (defaults to the local node). The
  value must match a node currently visible in the cluster, anything else is a `404`. `/metrics`,
  `/metrics/data` and `/crashdump` are the exceptions - see below.

  * `GET /` - available endpoints and visible nodes.
  * `GET /system` - runtime info, VM limits, allocator utilization (`ObserverWeb.SystemInfo`).
  * `GET /processes?sort_by=reductions|memory|message_queue_len&limit=50` - etop-style process
    ranking (`ObserverWeb.Processes`). `reductions` are cumulative since process start.
  * `GET /ets` - every ETS table with size/memory/owner metadata (`ObserverWeb.Ets`).
  * `GET /mnesia?limit=50` - Mnesia tables with size/memory/owner metadata, ranked by memory
    (`ObserverWeb.Mnesia`). `running: false` with an empty `tables` list when Mnesia isn't
    running on the node.
  * `GET /network?limit=50` - inet ports and NIF sockets, each ranked by transfer volume and
    independently bounded by `limit` (`ObserverWeb.Network`).
  * `GET /logs` - the node's file-backed `:logger` handlers (`ObserverWeb.Logs`).
  * `GET /logs/tail?file=<path>&max_bytes=65536` - the last chunk of one of those files.
    `file` must exactly match a path from `/logs`; `400` if it's missing, `404` if it doesn't
    match a handler.
  * `GET /metrics` - every active service `ObserverWeb.Telemetry` is tracking and the metric
    keys available for each. Takes no `node` parameter - unlike every other endpoint here, this
    one lists across all of them. `mode` is `local`, `observer`, `broadcast`, or `null`; under
    `broadcast` there's no queryable history (data only flows live over PubSub), so `services`
    is always `[]`.
  * `GET /metrics/data?node=<service>&key=<metric_key>&from=15&order=asc` - that service's time
    series for one metric key, both from `GET /metrics`. `from` is minutes of history (capped at
    10080, a week); `400` if `node` or `key` is missing, `404` if `node` isn't a currently
    active service. In `:local`/`:observer` mode this is itself an RPC per minute requested, on
    a node that may no longer be reachable; unlike every RPC-backed endpoint above, a failed one
    is indistinguishable from "no data recorded for that minute" (an `ObserverWeb.Telemetry`
    limitation, not one specific to this API) - so a node going down mid-window shows up as
    missing points, not a `502`.
  * `GET /apps` - running applications with description and version (`ObserverWeb.Apps`).
  * `GET /crashdump` - `erl_crash.dump` files found in the host-allowlisted `:crashdump_dirs`
    (`ObserverWeb.Crashdump`), newest first. Takes no `node` parameter - dumps are only ever
    read from the dashboard's own host, never fetched from a remote node. `configured: false`
    with an empty `dumps` list when no directory is configured.

  Access control goes through the same `Observer.Web.Resolver` used by the dashboard:
  `{:forbidden, _}` access renders a `403`. Since every endpoint is read-only, both `:all` and
  `:read_only` access are accepted.
  """

  @behaviour Plug

  import Plug.Conn

  alias Observer.Web.Resolver
  alias ObserverWeb.Crashdump
  alias ObserverWeb.Ets
  alias ObserverWeb.Logs
  alias ObserverWeb.Mnesia
  alias ObserverWeb.Network
  alias ObserverWeb.Processes
  alias ObserverWeb.SystemInfo
  alias ObserverWeb.Telemetry

  @endpoints ~w(system processes ets mnesia network logs metrics apps crashdump)

  @sort_by_values %{
    "reductions" => :reductions,
    "memory" => :memory,
    "message_queue_len" => :message_queue_len
  }

  @default_limit 50
  @max_limit 1_000

  @default_metrics_from 15
  @max_metrics_from 10_080

  @order_values %{"asc" => :asc, "desc" => :desc}

  # Telemetry.get_keys_by_node/1 is an RPC with an :infinity timeout in :local mode (see
  # ObserverWeb.Telemetry.Storage) - bounding it here, per node, keeps one stuck node from
  # hanging this endpoint for every caller instead of just going slow.
  @metrics_fanout_timeout 5_000

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, action: action, resolver: resolver) do
    conn = fetch_query_params(conn)

    user = Resolver.call_with_fallback(resolver, :resolve_user, [conn])

    case Resolver.call_with_fallback(resolver, :resolve_access, [user]) do
      {:forbidden, _path} ->
        send_json(conn, 403, %{error: "forbidden"})

      _read_only_or_all ->
        dispatch(conn, action)
    end
  end

  defp dispatch(conn, :index) do
    send_json(conn, 200, %{
      endpoints: @endpoints,
      nodes: Enum.map(known_nodes(), &to_string/1)
    })
  end

  # Unlike every other action, these two resolve against Telemetry's own tracked services
  # rather than the distributed-node list, so they skip the generic resolve_node/1 path.
  defp dispatch(conn, :metrics), do: render_metrics(conn)
  defp dispatch(conn, :metrics_data), do: render_metrics_data(conn)

  # Crash dumps are only ever read from the dashboard's own host, so there's no node to
  # resolve at all - this also skips resolve_node/1.
  defp dispatch(conn, :crashdump), do: render_crashdump(conn)

  defp dispatch(conn, action) do
    case resolve_node(conn.query_params["node"]) do
      {:ok, node} -> render(conn, action, node)
      :error -> send_json(conn, 404, %{error: "unknown node"})
    end
  end

  defp render(conn, :system, node) do
    case SystemInfo.node_info(node) do
      {:ok, node_info} ->
        send_json(conn, 200, %{
          node: to_string(node),
          info: node_info,
          limits: SystemInfo.limits(node),
          allocators: SystemInfo.allocators(node)
        })

      {:error, reason} ->
        send_json(conn, 502, %{error: "could not read node", reason: inspect(reason)})
    end
  end

  defp render(conn, :processes, node) do
    sort_by = Map.get(@sort_by_values, conn.query_params["sort_by"], :reductions)
    limit = parse_limit(conn.query_params["limit"])

    case Processes.sample(node) do
      {:ok, sample} ->
        rows =
          sample
          |> Processes.rank(sort_by, limit)
          |> Enum.map(fn row ->
            row
            |> Map.delete(:reductions_diff)
            |> Map.update!(:pid, &inspect/1)
          end)

        send_json(conn, 200, %{
          node: to_string(node),
          process_count: sample.process_count,
          run_queue: sample.run_queue,
          memory: sample.memory,
          sort_by: sort_by,
          processes: rows
        })

      {:error, reason} ->
        send_json(conn, 502, %{error: "could not read node", reason: inspect(reason)})
    end
  end

  defp render(conn, :ets, node) do
    case Ets.list_tables(node) do
      {:ok, tables} ->
        tables =
          Enum.map(tables, fn table ->
            table
            |> Map.update!(:handle, &inspect/1)
            |> Map.update!(:owner, &inspect/1)
          end)

        send_json(conn, 200, %{node: to_string(node), tables: tables})

      {:error, reason} ->
        send_json(conn, 502, %{error: "could not read node", reason: inspect(reason)})
    end
  end

  defp render(conn, :mnesia, node) do
    limit = parse_limit(conn.query_params["limit"])

    case Mnesia.list_tables(node) do
      {:ok, tables} ->
        tables = rank_by(tables, & &1.memory, limit)
        send_json(conn, 200, %{node: to_string(node), running: true, tables: tables})

      {:error, :mnesia_not_running} ->
        send_json(conn, 200, %{node: to_string(node), running: false, tables: []})

      {:error, reason} ->
        send_json(conn, 502, %{error: "could not read node", reason: inspect(reason)})
    end
  end

  defp render(conn, :network, node) do
    limit = parse_limit(conn.query_params["limit"])

    case Network.sample(node) do
      {:ok, %{ports: ports, sockets: sockets}} ->
        send_json(conn, 200, %{
          node: to_string(node),
          ports: ports |> Network.rank_ports(:total, limit) |> Enum.map(&encode_port/1),
          sockets:
            sockets
            |> rank_by(&(&1.read_bytes + &1.write_bytes), limit)
            |> Enum.map(&encode_socket/1)
        })

      {:error, reason} ->
        send_json(conn, 502, %{error: "could not read node", reason: inspect(reason)})
    end
  end

  defp render(conn, :logs, node) do
    case Logs.list_handlers(node) do
      {:ok, handlers} ->
        send_json(conn, 200, %{node: to_string(node), handlers: handlers})

      {:error, reason} ->
        send_json(conn, 502, %{error: "could not read node", reason: inspect(reason)})
    end
  end

  defp render(conn, :logs_tail, node) do
    case conn.query_params["file"] do
      nil ->
        send_json(conn, 400, %{error: "missing file"})

      file ->
        max_bytes = parse_max_bytes(conn.query_params["max_bytes"])
        result = if max_bytes, do: Logs.tail(node, file, max_bytes), else: Logs.tail(node, file)

        case result do
          {:ok, tail} ->
            send_json(conn, 200, %{node: to_string(node), file: file, tail: tail})

          {:error, :not_a_logger_file} ->
            send_json(conn, 404, %{error: "unknown file"})

          {:error, reason} ->
            send_json(conn, 502, %{error: "could not read node", reason: inspect(reason)})
        end
    end
  end

  defp render(conn, :apps, node) do
    send_json(conn, 200, %{node: to_string(node), applications: ObserverWeb.Apps.list(node)})
  rescue
    # Apps.list is not error-shaped: a node vanishing mid-request surfaces as a raise.
    error -> send_json(conn, 502, %{error: "could not read node", reason: inspect(error)})
  end

  defp render_crashdump(conn) do
    case Crashdump.list_dumps() do
      {:ok, dumps} -> send_json(conn, 200, %{configured: true, dumps: dumps})
      {:error, :not_configured} -> send_json(conn, 200, %{configured: false, dumps: []})
    end
  end

  defp render_metrics(conn) do
    nodes = Telemetry.list_active_nodes()

    services =
      nodes
      |> Task.async_stream(&fetch_service/1,
        timeout: @metrics_fanout_timeout,
        on_timeout: :kill_task
      )
      |> Enum.zip(nodes)
      |> Enum.map(&service_or_raise/1)

    send_json(conn, 200, %{mode: Telemetry.cached_mode(), services: services})
  rescue
    # Telemetry's adapter is configurable (Application.get_env(:observer_web, Telemetry)) and
    # not error-shaped - a custom one misbehaving surfaces as a raise, same as :apps below.
    # fetch_service/1 catches its own raises and returns them instead of letting the task
    # crash, since Task.async_stream links tasks to the caller: an uncaught task crash would
    # exit this process outright rather than reach this rescue.
    error -> send_json(conn, 502, %{error: "could not read node", reason: inspect(error)})
  end

  # A task that timed out (on_timeout: :kill_task) degrades to an empty key list for that one
  # service - every other service still answered. A task that actually raised re-raises here,
  # in this process, so the whole request fails the same way every other endpoint's RPC
  # failure does, instead of being treated the same as a mere timeout.
  defp service_or_raise({{:ok, {:ok, service}}, _node}), do: service
  defp service_or_raise({{:ok, {:error, error}}, _node}), do: raise(error)
  defp service_or_raise({{:exit, _reason}, node}), do: %{service: to_string(node), keys: []}

  defp fetch_service(node) do
    {:ok, %{service: to_string(node), keys: Telemetry.get_keys_by_node(node)}}
  rescue
    error -> {:error, error}
  end

  defp render_metrics_data(conn) do
    case {conn.query_params["node"], conn.query_params["key"]} do
      {nil, _key} -> send_json(conn, 400, %{error: "missing node"})
      {_node, nil} -> send_json(conn, 400, %{error: "missing key"})
      {node_param, key} -> render_metrics_data(conn, node_param, key)
    end
  end

  defp render_metrics_data(conn, node_param, key) do
    case resolve_metrics_node(node_param) do
      {:ok, node} ->
        from = parse_metrics_from(conn.query_params["from"])
        order = Map.get(@order_values, conn.query_params["order"], :asc)

        points =
          node
          |> Telemetry.list_data_by_node_key(key, from: from, order: order)
          |> Enum.map(&encode_metric_point/1)

        send_json(conn, 200, %{
          node: to_string(node),
          key: key,
          from: from,
          order: to_string(order),
          points: points
        })

      :error ->
        send_json(conn, 404, %{error: "unknown node"})
    end
  rescue
    # Telemetry's adapter is configurable and not error-shaped, and encode_metric_point/1 can
    # only match a %Telemetry.Data{} - either a misbehaving custom adapter or one returning a
    # shape Storage itself never would surfaces as a raise here, same as :apps below.
    error -> send_json(conn, 502, %{error: "could not read node", reason: inspect(error)})
  end

  # Matched against Telemetry.list_active_nodes/0, never built from the raw param - the
  # underlying Telemetry.list_data_by_node_key/3 calls String.to_existing_atom/1 on a binary
  # node, which raises ArgumentError for anything that was never a real node name.
  defp resolve_metrics_node(value), do: find_by_string(Telemetry.list_active_nodes(), value)

  defp encode_metric_point(%Telemetry.Data{} = point), do: Map.from_struct(point)

  # The node query value only becomes a node if it matches a currently known node - crafted
  # values never reach RPC and never allocate atoms.
  defp resolve_node(nil), do: {:ok, Node.self()}
  defp resolve_node(value), do: find_by_string(known_nodes(), value)

  defp find_by_string(candidates, value) do
    case Enum.find(candidates, &(to_string(&1) == value)) do
      nil -> :error
      item -> {:ok, item}
    end
  end

  # recv_diff/send_diff are meaningless off a single sample (they'd just equal the cumulative
  # counters); the raw `inet` keyword list can also hold terms Jason can't encode.
  defp encode_port(row) do
    row
    |> Map.update!(:port, &inspect/1)
    |> Map.drop([:inet, :recv_diff, :send_diff])
  end

  # `info` is dropped - it's the raw `:socket.info/1` map, which can hold terms (tuples, refs)
  # Jason can't encode; every other field is already a plain scalar.
  defp encode_socket(row) do
    row
    |> Map.put(:id, row.id_str)
    |> Map.drop([:id_str, :info])
  end

  # Shared by /mnesia and the /network sockets, which have no cross-sample diff to rank by
  # (unlike ports, where Network.rank_ports/4 handles the previous-sample delta).
  defp rank_by(items, value_fun, limit) do
    items
    |> Enum.sort_by(value_fun, :desc)
    |> Enum.take(limit)
  end

  defp known_nodes, do: [Node.self() | Node.list()]

  defp parse_limit(value), do: parse_bounded_integer(value, @default_limit, @max_limit)

  # No default fallback here, unlike parse_limit/1: Logs.tail/2's own default kicks in when
  # this returns nil, so an invalid or absent value behaves exactly like an absent one.
  defp parse_max_bytes(value), do: parse_positive_integer(value)

  defp parse_metrics_from(value) do
    parse_bounded_integer(value, @default_metrics_from, @max_metrics_from)
  end

  defp parse_bounded_integer(value, default, max) do
    case parse_positive_integer(value) do
      nil -> default
      int -> min(int, max)
    end
  end

  # Plug decodes a nested query param (e.g. `limit[a]=1`) into a map, not a binary - matching
  # on `is_binary` up front avoids Integer.parse/1's FunctionClauseError on anything else.
  defp parse_positive_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} when int > 0 -> int
      _invalid -> nil
    end
  end

  defp parse_positive_integer(_non_binary), do: nil

  # sobelow_skip ["XSS.SendResp"]
  # Sobelow flags any send_resp/2 body as potential XSS since it can't verify the response is
  # non-HTML. The content-type is explicitly "application/json" above and every payload is
  # Jason-encoded, so there's no HTML for a browser to sniff or render.
  defp send_json(conn, status, payload) do
    conn
    |> put_resp_header("content-type", "application/json; charset=utf-8")
    |> send_resp(status, Jason.encode!(payload))
    |> halt()
  end
end
