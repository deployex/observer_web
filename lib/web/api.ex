defmodule Observer.Web.Api do
  @moduledoc """
  JSON API over the Observer Web collectors, mounted with `Observer.Web.Router.observer_api/2`.

  The API is aimed at automation and AI agents: every `GET` endpoint returns a bounded,
  JSON-encoded snapshot of the same data the dashboard pages render, collected through the
  existing RPC layer, so it works against any node in the cluster. `POST /trace` is the one
  endpoint that acts on the observed system. It and `POST /crashdump/load`, which parses a
  crash dump on the node the API is mounted on, are the two `:read_only` access is refused.

  ## Endpoints

  Most endpoints accept an optional `node` query parameter (defaults to the local node). The
  value must match a node currently visible in the cluster, anything else is a `404`. `/metrics`,
  `/metrics/data` and `/crashdump` are the exceptions - see below.

  * `GET /` - available endpoints, visible nodes and the Observer Web `version`, so a client
    can tell which of the endpoints below this mount supports.
  * `GET /system` - runtime info, VM limits, allocator utilization (`ObserverWeb.SystemInfo`).
  * `GET /processes?sort_by=reductions|memory|message_queue_len&limit=50` - etop-style process
    ranking (`ObserverWeb.Processes`). `reductions` are cumulative since process start.
  * `GET /process?pid=<pid>` - one process in detail (`ObserverWeb.Apps.Process`): names,
    status and class, message queue length, memory breakdown and its relations (links,
    monitors, ancestors). `pid` is a value from `GET /processes` or `GET /apps/tree`
    (`#PID<0.123.0>`, `<0.123.0>` and `0.123.0` are all accepted) and already identifies its
    node, so there is no `node` parameter. The process's state, dictionary and messages are
    never read or returned. `400` if `pid` is missing or malformed, `404` if its node isn't
    visible or the process is gone.
  * `GET /ets?sort_by=memory|size&limit=50` - ETS tables with size/memory/owner metadata
    (`ObserverWeb.Ets`). Without `sort_by` and `limit` every table is returned in the node's
    own order; with either, tables are ranked (by memory unless `sort_by=size`) and bounded.
    `total` is always the number of tables on the node.
  * `GET /mnesia?limit=50` - Mnesia tables with size/memory/owner metadata, ranked by memory
    (`ObserverWeb.Mnesia`). `running: false` with an empty `tables` list when Mnesia isn't
    running on the node.
  * `GET /network?limit=50` - inet ports and NIF sockets, each ranked by transfer volume and
    independently bounded by `limit` (`ObserverWeb.Network`).
  * `GET /logs` - the node's file-backed `:logger` handlers (`ObserverWeb.Logs`). An empty
    list comes with a `hint`: the node logs somewhere, just not to a file.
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
    missing points, not a `502`. An empty `points` list while no `:data_retention_period` is
    configured comes with a `hint` saying so, since history is only kept when it is.
  * `GET /apps` - running applications with description and version (`ObserverWeb.Apps`).
  * `GET /apps/tree?app=<name>&depth=3&limit=50` - one application's process tree
    (`ObserverWeb.Apps.info/2`): the application master, its supervisors and workers, plus the
    ports and processes each worker links to or monitors. Every node has `id`, `name`, `kind`
    (`application`, `supervisor`, `process`, `port`, `reference`), `relation` to its parent
    (`link`, `monitor`, `monitored_by`), `children_count` and `children`. `depth` (default 3,
    capped at 20) is how many levels below the root are expanded and `limit` how many
    children are listed per node; `children_count` is always the real number, so a node with
    fewer `children` than `children_count` was cut by one of the two. `app` must be a name
    from `GET /apps`: `400` if it's missing, `404` if it isn't running on the node.
  * `GET /crashdump` - `erl_crash.dump` files found in the host-allowlisted `:crashdump_dirs`
    (`ObserverWeb.Crashdump`), newest first. Takes no `node` parameter - dumps are only ever
    read from the dashboard's own host, never fetched from a remote node. `configured: false`
    with an empty `dumps` list and a `hint` when no directory is configured. `loaded` says
    which dump is loaded or being loaded (`status` is `idle`, `loading` or `loaded`); a mount
    whose answer has no `loaded` is a release without the four endpoints below.
  * `POST /crashdump/load` - parses one of those dumps (`Observer.Web.Api.Crashdump`), given
    its `path` in the query string or in a JSON body. One dump is loaded at a time, shared
    with the Crashdump page. The request blocks until the dump is loaded or
    `timeout_seconds` passed (default 30, capped at 120): `200` with the general information
    of the dump, or `202` with `status: loading` while the parser is still at work. The same
    request sent again waits for the load under way rather than starting another. Needs the
    `:load_crashdump` access action: `403` otherwise. `400` without a `path`, `404` if it is
    not a listed dump, `409` while another dump is being loaded, `422` if the file could not
    be parsed, `501` if the node has no `:observer` application.
  * `GET /crashdump/info` - the loaded dump in general: the slogan it crashed with, when,
    the node, and how many processes, tables, timers and atoms it held. `409` with a `hint`
    when no dump is loaded, as for the two endpoints below; while one is being loaded the
    answer also carries `loaded`, with its `path` and `percent`.
  * `GET /crashdump/processes?sort_by=memory|reductions|message_queue_len&limit=50&search=` -
    the processes of the loaded dump, ranked by memory unless `sort_by` says otherwise.
    `search` keeps the ones whose name or pid contains it; `total` counts every process of
    the dump and `matched` the ones kept.
  * `GET /crashdump/process?pid=<pid>` - one process of the loaded dump, `pid` being a value
    from `GET /crashdump/processes`. What the process held - its internal state, dictionary,
    messages, last calls and stack - is only returned with the `:inspect_state` access
    action; without it they are left out and `state_hidden` is `true`. `400` if `pid` is
    missing or malformed, `404` if the dump has no such process.

  * `GET /trace` - whether a trace session is running (`status` is `idle` or `running`), the
    tools and match specs `POST /trace` accepts, and its limits. Takes no `node` parameter:
    the tracer runs on the node the API is mounted on, whichever node it traces.
  * `GET /trace/functions?module=<module>` - the functions of one module loaded on the node, as
    `name/arity` strings. `module` is written as Elixir prints it (`MyApp.Worker`, `:lists`);
    `400` if it's missing, `404` if the node hasn't loaded it.
  * `POST /trace` - traces one function and answers when the session ends
    (`Observer.Web.Api.Trace`). Parameters go in the query string or in a JSON body the host's
    pipeline has already parsed: `module` and `function` (required), `arity` (every arity of
    the function when absent), `tool`, `max_messages`, `timeout_seconds`, `match_spec` and
    `node`. The request blocks until `max_messages` trace events were seen or
    `timeout_seconds` passed (default 10, capped at 60), and `ended_by` says which.
      * `tool=count` (the default) answers with how often each function was called, and
        `tool=duration` with the calls, minimum, maximum, average and total time in
        microseconds. Neither sees an argument. `max_messages` defaults to 100, capped at
        1000; `duration` spends two events on a call, one entering and one returning.
      * `tool=display` answers with one formatted line per event, including the call's
        arguments. `max_messages` defaults to 5, capped at 50. `match_spec` adds
        `return_trace`, `exception_trace` or `caller` to it.
      * Needs the `:start_trace` access action, and `tool=display` needs `:inspect_state` as
        well: `403` otherwise. `400` on a missing or invalid parameter, `404` if the node,
        module or function is unknown, `409` while another session is running - the tracer
        holds one at a time, shared with the Tracing and Profiling pages.

  A `hint` is only ever present on an empty result whose cause is configuration rather than
  the system being quiet. It is prose for whoever reads the response, not a stable identifier.

  Access control goes through the same `Observer.Web.Resolver` used by the dashboard:
  `{:forbidden, _}` access renders a `403`. Every `GET` endpoint is read-only, so both `:all`
  and `:read_only` access are accepted there; `POST /trace` and `POST /crashdump/load` check
  the access actions listed above, and `GET /crashdump/process` returns less without
  `:inspect_state`. A `POST` also has to pass the host's own pipeline, so mount the API where
  no CSRF token is expected (an `:api` pipeline, not `:browser`).
  """

  @behaviour Plug

  import Plug.Conn

  alias Observer.Web.Api.Crashdump
  alias Observer.Web.Api.Trace
  alias Observer.Web.Resolver
  alias ObserverWeb.Apps
  alias ObserverWeb.Ets
  alias ObserverWeb.Logs
  alias ObserverWeb.Mnesia
  alias ObserverWeb.Network
  alias ObserverWeb.Processes
  alias ObserverWeb.SystemInfo
  alias ObserverWeb.Telemetry

  @endpoints ~w(system processes process ets mnesia network logs metrics apps crashdump trace)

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

  @ets_sort_by_values %{"memory" => :memory, "size" => :size}

  @default_tree_depth 3
  @max_tree_depth 20

  # One :sys.get_status/2 into the process to classify it; kept short since a busy process
  # only costs the class name, not the response.
  @process_info_timeout 100

  @no_log_handlers_hint "This node has no file-backed :logger handler, so there is nothing to tail. " <>
                          "It may still log to the console or to a collector; see the " <>
                          "\"Logs\" section of the installation guide to add a file handler."

  @no_retention_hint "No points were recorded for this window and `data_retention_period` is " <>
                       "not configured, so metric history is not kept. Set " <>
                       "`config :observer_web, data_retention_period: :timer.minutes(30)` " <>
                       "(or longer) to make past points available."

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

      access ->
        conn
        |> put_private(:observer_web_access, access)
        |> dispatch(action)
    end
  end

  defp dispatch(conn, :index) do
    send_json(conn, 200, %{
      version: version(),
      endpoints: @endpoints,
      nodes: Enum.map(known_nodes(), &to_string/1)
    })
  end

  # The pid already says which node it lives on, so this skips resolve_node/1 as well.
  defp dispatch(conn, :process), do: render_process(conn)

  # Unlike every other action, these two resolve against Telemetry's own tracked services
  # rather than the distributed-node list, so they skip the generic resolve_node/1 path.
  defp dispatch(conn, :metrics), do: render_metrics(conn)
  defp dispatch(conn, :metrics_data), do: render_metrics_data(conn)

  # Crash dumps are only ever read from the dashboard's own host, so there's no node to
  # resolve at all - this also skips resolve_node/1.
  defp dispatch(conn, :crashdump), do: send_result(conn, Crashdump.list())
  defp dispatch(conn, :crashdump_info), do: send_result(conn, Crashdump.info())

  defp dispatch(conn, :crashdump_processes),
    do: send_result(conn, Crashdump.processes(conn.query_params))

  defp dispatch(conn, :crashdump_process),
    do: send_result(conn, Crashdump.process(conn.query_params, conn.private.observer_web_access))

  defp dispatch(conn, :crashdump_load) do
    send_result(conn, Crashdump.load(request_params(conn), conn.private.observer_web_access))
  end

  # The tracer always runs on the node the API is mounted on, so its status has no node.
  defp dispatch(conn, :trace_status), do: send_result(conn, Trace.status())

  defp dispatch(conn, :trace_run) do
    params = request_params(conn)

    case resolve_node(params["node"]) do
      {:ok, node} ->
        send_result(conn, Trace.run(node, params, conn.private.observer_web_access))

      :error ->
        send_json(conn, 404, %{error: "unknown node"})
    end
  rescue
    # Listing a node's modules and functions is an RPC that raises when the node goes away.
    error -> send_json(conn, 502, %{error: "could not read node", reason: inspect(error)})
  end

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
        total = length(tables)

        tables =
          tables
          |> rank_ets(conn.query_params["sort_by"], conn.query_params["limit"])
          |> Enum.map(fn table ->
            table
            |> Map.update!(:handle, &inspect/1)
            |> Map.update!(:owner, &inspect/1)
          end)

        send_json(conn, 200, %{node: to_string(node), total: total, tables: tables})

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
        payload = %{node: to_string(node), handlers: handlers}
        send_json(conn, 200, put_hint(payload, handlers == [], @no_log_handlers_hint))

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

  defp render(conn, :trace_functions, node) do
    send_result(conn, Trace.functions(node, conn.query_params))
  rescue
    error -> send_json(conn, 502, %{error: "could not read node", reason: inspect(error)})
  end

  defp render(conn, :apps, node) do
    send_json(conn, 200, %{node: to_string(node), applications: Apps.list(node)})
  rescue
    # Apps.list is not error-shaped: a node vanishing mid-request surfaces as a raise.
    error -> send_json(conn, 502, %{error: "could not read node", reason: inspect(error)})
  end

  defp render(conn, :apps_tree, node) do
    case conn.query_params["app"] do
      app_param when is_binary(app_param) -> render_apps_tree(conn, node, app_param)
      _missing -> send_json(conn, 400, %{error: "missing app"})
    end
  rescue
    # Neither Apps.list nor Apps.info is error-shaped, same as :apps above - and the tree is
    # walked while its processes keep starting and stopping.
    error -> send_json(conn, 502, %{error: "could not read node", reason: inspect(error)})
  end

  # The app query value only becomes an atom if it matches an application running on the
  # node - a crafted value never allocates one.
  defp render_apps_tree(conn, node, app_param) do
    running = node |> Apps.list() |> Enum.map(& &1.name)

    case find_by_string(running, app_param) do
      {:ok, app} ->
        depth =
          parse_bounded_integer(conn.query_params["depth"], @default_tree_depth, @max_tree_depth)

        limit = parse_limit(conn.query_params["limit"])

        send_json(conn, 200, %{
          node: to_string(node),
          app: to_string(app),
          depth: depth,
          limit: limit,
          tree: node |> Apps.info(app) |> encode_tree(depth, limit)
        })

      :error ->
        send_json(conn, 404, %{error: "unknown app"})
    end
  end

  defp encode_tree(%Apps{} = item, depth, limit) do
    children = if depth > 0, do: Enum.take(item.children, limit), else: []

    %{
      id: encode_tree_id(item.id),
      name: item.name,
      kind: Apps.kind(item),
      relation: Apps.relation(item),
      children_count: length(item.children),
      children: Enum.map(children, &encode_tree(&1, depth - 1, limit))
    }
  end

  defp encode_tree_id(nil), do: nil
  defp encode_tree_id(id), do: inspect(id)

  defp render_process(conn) do
    with {:ok, pid} <- parse_pid(conn.query_params["pid"]),
         {:ok, node} <- find_node(node(pid)),
         %Apps.Process{} = info <-
           Apps.Process.info(pid, @process_info_timeout, inspect_state?: false) do
      send_json(conn, 200, encode_process(info, node))
    else
      {:error, reason} -> send_json(conn, 400, %{error: reason})
      :unknown_node -> send_json(conn, 404, %{error: "unknown node"})
      :undefined -> send_json(conn, 404, %{error: "unknown process"})
    end
  rescue
    # Apps.Process.info is not error-shaped: a node vanishing mid-request surfaces as a raise.
    error -> send_json(conn, 502, %{error: "could not read node", reason: inspect(error)})
  end

  # Only a string shaped like a pid reaches list_to_pid/1, which still raises for one that
  # names a node this VM has never been connected to. The three alternatives require `<`/`>`
  # in matched pairs, never independently - "<0.123.0" or "0.123.0>" is rejected, not silently
  # accepted as "0.123.0".
  defp parse_pid(value) when is_binary(value) do
    case Regex.run(~r/\A(?:#PID<(\d+\.\d+\.\d+)>|<(\d+\.\d+\.\d+)>|(\d+\.\d+\.\d+))\z/, value) do
      [_all | captures] ->
        numbers = Enum.find(captures, &(&1 != ""))
        {:ok, :erlang.list_to_pid(~c"<" ++ String.to_charlist(numbers) ++ ~c">")}

      nil ->
        {:error, "invalid pid"}
    end
  rescue
    ArgumentError -> {:error, "invalid pid"}
  end

  defp parse_pid(_missing), do: {:error, "missing pid"}

  defp find_node(node) do
    if node in known_nodes(), do: {:ok, node}, else: :unknown_node
  end

  # `state`, `dictionary` and `phx_lv_socket` are nil here (inspect_state?: false) and are
  # left out rather than sent as nulls: this endpoint has no way to return them.
  defp encode_process(%Apps.Process{} = info, node) do
    %{
      node: to_string(node),
      pid: inspect(info.pid),
      registered_name: encode_registered_name(info.registered_name),
      label: info.label,
      status: info.meta.status,
      class: info.meta.class,
      initial_call: info.meta.init,
      current_function: info.meta.current,
      priority: info.priority,
      trap_exit: info.trap_exit,
      message_queue_len: info.message_queue_len,
      memory: info.memory,
      relations: Map.new(info.relations, fn {key, value} -> {key, encode_relation(value)} end)
    }
  end

  # An unregistered process reports [] as its registered name.
  defp encode_registered_name(name) when is_atom(name) and not is_nil(name), do: inspect(name)
  defp encode_registered_name(_unregistered), do: nil

  defp encode_relation(values) when is_list(values), do: Enum.map(values, &inspect/1)
  defp encode_relation(nil), do: nil
  defp encode_relation(value), do: inspect(value)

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

        payload = %{
          node: to_string(node),
          key: key,
          from: from,
          order: to_string(order),
          points: points
        }

        send_json(
          conn,
          200,
          put_hint(payload, points == [] and not retention?(), @no_retention_hint)
        )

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

  # Without either parameter every table comes back in the node's own order, as it always
  # has; asking for a sort or a limit ranks them (by memory unless told otherwise).
  defp rank_ets(tables, nil, nil), do: tables

  defp rank_ets(tables, sort_by, limit) do
    key = Map.get(@ets_sort_by_values, sort_by, :memory)

    rank_by(tables, &(Map.get(&1, key) || 0), parse_limit(limit))
  end

  defp put_hint(payload, true, hint), do: Map.put(payload, :hint, hint)
  defp put_hint(payload, false, _hint), do: payload

  defp retention? do
    Application.get_env(:observer_web, :data_retention_period) not in [nil, 0]
  end

  defp version do
    case Application.spec(:observer_web, :vsn) do
      # coveralls-ignore-start
      nil -> "unknown"
      # coveralls-ignore-stop
      vsn -> to_string(vsn)
    end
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

  # A JSON body only counts when the host's pipeline parsed it; the API never reads the
  # body itself. Body values win over the query string.
  defp request_params(%Plug.Conn{body_params: %Plug.Conn.Unfetched{}} = conn),
    do: conn.query_params

  defp request_params(conn), do: Map.merge(conn.query_params, conn.body_params)

  defp send_result(conn, {status, payload}), do: send_json(conn, status, payload)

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
