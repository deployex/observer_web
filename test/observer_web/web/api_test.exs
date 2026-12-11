defmodule Observer.Web.ApiTest do
  use Observer.Web.ConnCase, async: false

  import Mox

  alias Observer.Web.Mocks.RpcStubber
  alias Observer.Web.Mocks.TelemetryStubber
  alias Observer.Web.Test.Router

  setup :set_mox_global

  setup do
    RpcStubber.defaults()
    TelemetryStubber.defaults()

    :ok
  end

  test "GET / lists endpoints and nodes", %{conn: conn} do
    conn = get(conn, "/observer-api/")

    assert %{"endpoints" => endpoints, "nodes" => nodes, "version" => version} =
             json_response(conn, 200)

    assert version == to_string(Application.spec(:observer_web, :vsn))
    assert version =~ ~r/\A\d+\.\d+\.\d+/
    assert "process" in endpoints
    assert "system" in endpoints
    assert "processes" in endpoints
    assert "mnesia" in endpoints
    assert "network" in endpoints
    assert "logs" in endpoints
    assert "metrics" in endpoints
    assert "crashdump" in endpoints
    assert to_string(Node.self()) in nodes
  end

  test "GET /system returns the runtime snapshot", %{conn: conn} do
    conn = get(conn, "/observer-api/system")

    assert %{"node" => node, "info" => info, "limits" => limits, "allocators" => allocators} =
             json_response(conn, 200)

    assert node == to_string(Node.self())
    assert info["otp_release"] == to_string(:erlang.system_info(:otp_release))
    assert Enum.any?(limits, &(&1["name"] == "Processes"))
    assert Enum.any?(allocators, &(&1["name"] == "binary_alloc"))
  end

  test "GET /processes ranks processes with bounded limit", %{conn: conn} do
    conn = get(conn, "/observer-api/processes?sort_by=memory&limit=5")

    assert %{"processes" => rows, "sort_by" => "memory", "process_count" => count} =
             json_response(conn, 200)

    assert count > 0
    assert length(rows) == 5

    memories = Enum.map(rows, & &1["memory"])
    assert memories == Enum.sort(memories, :desc)

    assert %{"pid" => "#PID" <> _rest, "name" => _name} = hd(rows)
    refute Map.has_key?(hd(rows), "reductions_diff")
  end

  test "GET /processes falls back to defaults on invalid params", %{conn: conn} do
    conn = get(conn, "/observer-api/processes?sort_by=bogus&limit=bogus")

    assert %{"sort_by" => "reductions", "processes" => rows} = json_response(conn, 200)
    assert length(rows) <= 50
  end

  test "GET /processes does not crash on a nested limit query param", %{conn: conn} do
    conn = get(conn, "/observer-api/processes?limit[a]=1")

    assert %{"processes" => rows} = json_response(conn, 200)
    assert length(rows) <= 50
  end

  test "GET /ets lists tables with serialized owners", %{conn: conn} do
    conn = get(conn, "/observer-api/ets")

    assert %{"tables" => tables} = json_response(conn, 200)
    assert tables != []
    assert %{"name" => _name, "owner" => "#PID" <> _rest, "size" => _size} = hd(tables)
  end

  test "GET /mnesia reports not running when Mnesia is down", %{conn: conn} do
    conn = get(conn, "/observer-api/mnesia")

    assert %{"running" => false, "tables" => []} = json_response(conn, 200)
  end

  test "GET /mnesia ranks tables by memory with bounded limit", %{conn: conn} do
    :ok = :mnesia.start()
    on_exit(fn -> :mnesia.stop() end)

    :mnesia.create_table(:api_test_small, attributes: [:key], ram_copies: [node()])
    :mnesia.create_table(:api_test_big, attributes: [:key, :padding], ram_copies: [node()])
    :mnesia.dirty_write({:api_test_big, :row, :binary.copy(<<0>>, 10_000)})

    conn = get(conn, "/observer-api/mnesia?limit=1")

    assert %{"running" => true, "tables" => [table]} = json_response(conn, 200)
    assert table["name"] == "api_test_big"
  end

  test "GET /mnesia reports unreachable nodes with a 502", %{conn: conn} do
    stub(ObserverWeb.RpcMock, :call, fn _node, _module, _function, _args, _timeout ->
      {:badrpc, :nodedown}
    end)

    conn = get(conn, "/observer-api/mnesia")

    assert %{"error" => "could not read node"} = json_response(conn, 502)
  end

  test "GET /network lists inet ports and sockets", %{conn: conn} do
    conn = get(conn, "/observer-api/network")

    assert %{"node" => node, "ports" => ports, "sockets" => sockets} = json_response(conn, 200)
    assert node == to_string(Node.self())
    assert is_list(ports)
    assert is_list(sockets)

    for port <- ports do
      assert %{"port" => "#Port" <> _rest} = port
      refute Map.has_key?(port, "recv_diff")
      refute Map.has_key?(port, "inet")
    end

    for socket <- sockets do
      assert %{"id" => _id, "kind" => kind} = socket
      refute Map.has_key?(socket, "id_str")
      refute Map.has_key?(socket, "info")
      if is_binary(kind), do: refute(String.starts_with?(kind, ":"))
    end
  end

  test "GET /network reports unreachable nodes with a 502", %{conn: conn} do
    stub(ObserverWeb.RpcMock, :call, fn _node, _module, _function, _args, _timeout ->
      {:badrpc, :nodedown}
    end)

    conn = get(conn, "/observer-api/network")

    assert %{"error" => "could not read node"} = json_response(conn, 502)
  end

  test "GET /logs lists file-backed logger handlers", %{conn: conn} do
    path = scratch_log_path()
    File.write!(path, "hello\n")
    add_handler(:api_test_logs_handler, path)

    conn = get(conn, "/observer-api/logs")

    assert %{"handlers" => handlers} = json_response(conn, 200)

    assert %{"id" => "api_test_logs_handler", "file" => ^path} =
             Enum.find(handlers, &(&1["id"] == "api_test_logs_handler"))
  end

  test "GET /logs/tail reads the end of a file-backed handler", %{conn: conn} do
    path = scratch_log_path()
    File.write!(path, "line one\nline two\n")
    add_handler(:api_test_tail_handler, path)

    conn = get(conn, "/observer-api/logs/tail?file=#{URI.encode_www_form(path)}")

    assert %{"node" => node, "file" => ^path, "tail" => tail} = json_response(conn, 200)
    assert node == to_string(Node.self())
    assert %{"content" => content, "truncated?" => false} = tail
    assert content =~ "line two"
  end

  test "GET /logs/tail bounds the read with max_bytes", %{conn: conn} do
    path = scratch_log_path()
    File.write!(path, String.duplicate("x", 1_000) <> "\ntail\n")
    add_handler(:api_test_tail_bounded_handler, path)

    conn =
      get(conn, "/observer-api/logs/tail?file=#{URI.encode_www_form(path)}&max_bytes=10")

    assert %{"tail" => %{"truncated?" => true, "content" => content}} = json_response(conn, 200)
    assert content =~ "tail"
  end

  test "GET /logs/tail without a file returns a 400", %{conn: conn} do
    conn = get(conn, "/observer-api/logs/tail")

    assert %{"error" => "missing file"} = json_response(conn, 400)
  end

  test "GET /logs/tail rejects a path that isn't a known logger file", %{conn: conn} do
    conn = get(conn, "/observer-api/logs/tail?file=/etc/passwd")

    assert %{"error" => "unknown file"} = json_response(conn, 404)
  end

  test "GET /logs/tail reports a tail read failure with a 502", %{conn: conn} do
    path = scratch_log_path()
    File.write!(path, "hello\n")

    stub(ObserverWeb.RpcMock, :call, fn
      _node, :logger, :get_handler_config, [], _timeout ->
        [%{id: :api_test_unreachable_handler, module: :logger_std_h, config: %{file: path}}]

      _node, :erl_eval, :exprs, _args, _timeout ->
        {:badrpc, :nodedown}
    end)

    conn = get(conn, "/observer-api/logs/tail?file=#{URI.encode_www_form(path)}")

    assert %{"error" => "could not read node"} = json_response(conn, 502)
  end

  test "GET /logs reports unreachable nodes with a 502, not an empty list", %{conn: conn} do
    stub(ObserverWeb.RpcMock, :call, fn _node, _module, _function, _args, _timeout ->
      {:badrpc, :nodedown}
    end)

    conn = get(conn, "/observer-api/logs")

    assert %{"error" => "could not read node"} = json_response(conn, 502)
  end

  test "GET /logs/tail reports unreachable nodes with a 502, not an unknown-file 404",
       %{conn: conn} do
    stub(ObserverWeb.RpcMock, :call, fn _node, _module, _function, _args, _timeout ->
      {:badrpc, :nodedown}
    end)

    conn = get(conn, "/observer-api/logs/tail?file=/var/log/app.log")

    assert %{"error" => "could not read node"} = json_response(conn, 502)
  end

  test "GET /logs/tail does not crash on a nested max_bytes query param", %{conn: conn} do
    path = scratch_log_path()
    File.write!(path, "line one\nline two\n")
    add_handler(:api_test_nested_param_handler, path)

    conn = get(conn, "/observer-api/logs/tail?file=#{URI.encode_www_form(path)}&max_bytes[a]=1")

    assert %{"tail" => %{"content" => content}} = json_response(conn, 200)
    assert content =~ "line two"
  end

  test "GET /metrics lists active services and their metric keys", %{conn: conn} do
    stub(ObserverWeb.TelemetryMock, :get_keys_by_node, fn node ->
      if node == Node.self(), do: ["vm.memory.total"], else: []
    end)

    conn = get(conn, "/observer-api/metrics")

    assert %{"mode" => "local", "services" => services} = json_response(conn, 200)

    assert %{"service" => service, "keys" => ["vm.memory.total"]} =
             Enum.find(services, &(&1["service"] == to_string(Node.self())))

    assert service == to_string(Node.self())
  end

  test "GET /metrics/data returns a time series for a known service and key", %{conn: conn} do
    stub(ObserverWeb.TelemetryMock, :list_data_by_node_key, fn node, key, opts ->
      assert node == Node.self()
      assert key == "vm.memory.total"
      assert opts[:from] == 15
      assert opts[:order] == :asc

      [%ObserverWeb.Telemetry.Data{timestamp: 1_700_000_000, value: 42, unit: "byte"}]
    end)

    conn =
      get(conn, "/observer-api/metrics/data?node=#{Node.self()}&key=vm.memory.total")

    assert %{
             "node" => node,
             "key" => "vm.memory.total",
             "from" => 15,
             "order" => "asc",
             "points" => [point]
           } = json_response(conn, 200)

    assert node == to_string(Node.self())
    assert %{"timestamp" => 1_700_000_000, "value" => 42, "unit" => "byte"} = point
  end

  test "GET /metrics/data honors from and order query params", %{conn: conn} do
    stub(ObserverWeb.TelemetryMock, :list_data_by_node_key, fn _node, _key, opts ->
      assert opts[:from] == 60
      assert opts[:order] == :desc

      []
    end)

    conn =
      get(
        conn,
        "/observer-api/metrics/data?node=#{Node.self()}&key=vm.memory.total&from=60&order=desc"
      )

    assert %{"from" => 60, "order" => "desc", "points" => []} = json_response(conn, 200)
  end

  test "GET /metrics/data caps an excessive from value", %{conn: conn} do
    stub(ObserverWeb.TelemetryMock, :list_data_by_node_key, fn _node, _key, opts ->
      assert opts[:from] == 10_080
      []
    end)

    conn =
      get(
        conn,
        "/observer-api/metrics/data?node=#{Node.self()}&key=vm.memory.total&from=999999"
      )

    assert %{"from" => 10_080} = json_response(conn, 200)
  end

  test "GET /metrics/data without node returns a 400", %{conn: conn} do
    conn = get(conn, "/observer-api/metrics/data?key=vm.memory.total")

    assert %{"error" => "missing node"} = json_response(conn, 400)
  end

  test "GET /metrics/data without key returns a 400", %{conn: conn} do
    conn = get(conn, "/observer-api/metrics/data?node=#{Node.self()}")

    assert %{"error" => "missing key"} = json_response(conn, 400)
  end

  test "GET /metrics/data rejects a node that isn't a currently active service", %{conn: conn} do
    conn = get(conn, "/observer-api/metrics/data?node=unknown@nohost&key=vm.memory.total")

    assert %{"error" => "unknown node"} = json_response(conn, 404)
  end

  test "GET /metrics reports a crashing adapter with a 502", %{conn: conn} do
    stub(ObserverWeb.TelemetryMock, :get_keys_by_node, fn _node -> raise "boom" end)

    conn = get(conn, "/observer-api/metrics")

    assert %{"error" => "could not read node"} = json_response(conn, 502)
  end

  test "GET /metrics/data reports a crashing adapter with a 502", %{conn: conn} do
    stub(ObserverWeb.TelemetryMock, :list_data_by_node_key, fn _node, _key, _opts ->
      raise "boom"
    end)

    conn = get(conn, "/observer-api/metrics/data?node=#{Node.self()}&key=vm.memory.total")

    assert %{"error" => "could not read node"} = json_response(conn, 502)
  end

  test "GET /apps lists running applications", %{conn: conn} do
    conn = get(conn, "/observer-api/apps")

    assert %{"applications" => apps} = json_response(conn, 200)
    assert Enum.any?(apps, &(&1["name"] == "observer_web"))
    assert %{"version" => _version, "description" => _description} = hd(apps)
  end

  test "GET /crashdump reports not configured when no directory is set", %{conn: conn} do
    original = Application.get_env(:observer_web, :crashdump_dirs)
    Application.delete_env(:observer_web, :crashdump_dirs)
    on_exit(fn -> restore_env(:crashdump_dirs, original) end)

    conn = get(conn, "/observer-api/crashdump")

    assert %{"configured" => false, "dumps" => []} = json_response(conn, 200)
  end

  test "GET /crashdump lists dump files from the configured directories", %{conn: conn} do
    original = Application.get_env(:observer_web, :crashdump_dirs)
    %{dir: dir, path: path} = ObserverWeb.CrashdumpFixtures.ensure_dump!()
    Application.put_env(:observer_web, :crashdump_dirs, [dir])
    on_exit(fn -> restore_env(:crashdump_dirs, original) end)

    conn = get(conn, "/observer-api/crashdump")

    assert %{"configured" => true, "dumps" => [dump]} = json_response(conn, 200)
    assert dump["path"] == path
    assert dump["name"] == "erl_crash.dump"
    assert is_integer(dump["size"])
    assert is_integer(dump["mtime"])
  end

  test "unknown nodes are rejected with a 404", %{conn: conn} do
    conn = get(conn, "/observer-api/system?node=unknown@nohost")

    assert %{"error" => "unknown node"} = json_response(conn, 404)
  end

  test "unreachable nodes are reported with a 502", %{conn: conn} do
    stub(ObserverWeb.RpcMock, :call, fn _node, _module, _function, _args, _timeout ->
      {:badrpc, :nodedown}
    end)

    conn = get(conn, "/observer-api/system")

    assert %{"error" => "could not read node"} = json_response(conn, 502)
  end

  test "forbidden access renders a 403", %{conn: conn} do
    conn = get(conn, "/observer-api-limited/system")

    assert %{"error" => "forbidden"} = json_response(conn, 403)
  end

  test "the api routes are not shadowed by the dashboard", %{conn: conn} do
    conn = get(conn, "/observer-api-limited/")

    assert json_response(conn, 403)
  end

  defp scratch_log_path do
    Path.join(
      System.tmp_dir!(),
      "observer_web_api_test_#{System.unique_integer([:positive])}.log"
    )
  end

  defp add_handler(id, path) do
    :ok = :logger.add_handler(id, :logger_std_h, %{config: %{file: to_charlist(path)}})

    on_exit(fn ->
      :logger.remove_handler(id)
      File.rm(path)
    end)
  end

  defp restore_env(key, nil), do: Application.delete_env(:observer_web, key)
  defp restore_env(key, value), do: Application.put_env(:observer_web, key, value)

  describe "GET /process" do
    setup do
      {:ok, agent} = Agent.start_link(fn -> "api-test-secret-state" end)

      Agent.update(agent, fn state ->
        Process.put(:secret_key, "api-test-secret-dict")
        state
      end)

      %{agent: agent}
    end

    test "returns one process in detail", %{conn: conn, agent: agent} do
      conn = get(conn, "/observer-api/process", pid: inspect(agent))

      assert %{
               "node" => node,
               "pid" => pid,
               "status" => _status,
               "class" => _class,
               "message_queue_len" => 0,
               "memory" => %{"total" => total, "heap_size" => _},
               "relations" => %{"links" => links, "ancestors" => _, "monitors" => _}
             } = json_response(conn, 200)

      assert node == to_string(Node.self())
      assert pid == inspect(agent)
      assert total > 0
      # start_link/1 linked the agent to this test process.
      assert inspect(self()) in links
    end

    test "never returns the state or the dictionary", %{conn: conn, agent: agent} do
      conn = get(conn, "/observer-api/process", pid: inspect(agent))

      body = response(conn, 200)

      refute body =~ "api-test-secret"
      refute Map.has_key?(Jason.decode!(body), "state")
      refute Map.has_key?(Jason.decode!(body), "dictionary")
    end

    test "reports a registered name", %{conn: conn} do
      pid = Process.whereis(ObserverWeb.Application)

      conn = get(conn, "/observer-api/process", pid: inspect(pid))

      assert %{"registered_name" => "ObserverWeb.Application", "class" => "supervisor"} =
               json_response(conn, 200)
    end

    test "accepts the pid with or without its #PID<> wrapper", %{conn: conn, agent: agent} do
      "#PID" <> bracketed = inspect(agent)
      bare = bracketed |> String.trim_leading("<") |> String.trim_trailing(">")

      for form <- [bracketed, bare] do
        assert %{"pid" => pid} =
                 conn |> get("/observer-api/process", pid: form) |> json_response(200)

        assert pid == inspect(agent)
      end
    end

    test "without a pid returns a 400", %{conn: conn} do
      conn = get(conn, "/observer-api/process")

      assert json_response(conn, 400) == %{"error" => "missing pid"}
    end

    test "rejects a malformed pid with a 400", %{conn: conn} do
      for pid <- [
            "not-a-pid",
            "#PID<0.1>",
            "<0.1.2.3>",
            "0.1.x",
            "#Port<0.1>",
            "<0.1.2",
            "0.1.2>",
            "#PID0.1.2"
          ] do
        conn = get(conn, "/observer-api/process", pid: pid)

        assert json_response(conn, 400) == %{"error" => "invalid pid"}
      end
    end

    test "does not crash on a nested pid query param", %{conn: conn} do
      conn = get(conn, "/observer-api/process?pid[a]=1")

      assert json_response(conn, 400) == %{"error" => "missing pid"}
    end

    test "rejects a pid on a node this VM has never seen with a 400", %{conn: conn} do
      conn = get(conn, "/observer-api/process", pid: "#PID<99999.1.0>")

      assert json_response(conn, 400) == %{"error" => "invalid pid"}
    end

    test "reports a dead process with a 404", %{conn: conn} do
      pid = spawn(fn -> :ok end)
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}

      conn = get(conn, "/observer-api/process", pid: inspect(pid))

      assert json_response(conn, 404) == %{"error" => "unknown process"}
    end
  end

  describe "GET /apps/tree" do
    test "returns the application's supervision tree", %{conn: conn} do
      conn = get(conn, "/observer-api/apps/tree", app: "observer_web", depth: "5")

      assert %{
               "node" => node,
               "app" => "observer_web",
               "depth" => 5,
               "limit" => 50,
               "tree" => tree
             } = json_response(conn, 200)

      assert node == to_string(Node.self())
      assert %{"kind" => "application", "id" => "#PID" <> _, "children" => [_ | _]} = tree

      nodes = flatten_tree(tree)

      assert Enum.any?(nodes, &(&1["kind"] == "supervisor"))
      assert Enum.any?(nodes, &(&1["name"] == "ObserverWeb.Application"))
      assert Enum.any?(nodes, &(&1["name"] == "ObserverWeb.Crashdump.Server"))
      assert Enum.all?(nodes, &(&1["relation"] in ["link", "monitor", "monitored_by"]))
      assert Enum.all?(nodes, &(&1["children_count"] >= length(&1["children"])))
    end

    test "depth bounds how far the tree is expanded", %{conn: conn} do
      conn = get(conn, "/observer-api/apps/tree", app: "observer_web", depth: "1")

      assert %{"depth" => 1, "tree" => tree} = json_response(conn, 200)

      assert [_ | _] = tree["children"]

      for child <- tree["children"] do
        assert child["children"] == []
      end

      # The cut is visible: at least one unexpanded node still reports its children.
      assert Enum.any?(tree["children"], &(&1["children_count"] > 0))
    end

    test "limit bounds the children listed per node", %{conn: conn} do
      conn = get(conn, "/observer-api/apps/tree", app: "observer_web", depth: "5", limit: "1")

      assert %{"limit" => 1, "tree" => tree} = json_response(conn, 200)

      nodes = flatten_tree(tree)

      assert Enum.all?(nodes, &(length(&1["children"]) <= 1))
      assert Enum.any?(nodes, &(&1["children_count"] > 1))
    end

    test "falls back to defaults on invalid depth and limit", %{conn: conn} do
      conn = get(conn, "/observer-api/apps/tree?app=observer_web&depth=abc&limit[a]=1")

      assert %{"depth" => 3, "limit" => 50} = json_response(conn, 200)
    end

    test "caps an excessive depth", %{conn: conn} do
      conn = get(conn, "/observer-api/apps/tree", app: "kernel", depth: "9999")

      assert %{"depth" => 20} = json_response(conn, 200)
    end

    test "without an app returns a 400", %{conn: conn} do
      conn = get(conn, "/observer-api/apps/tree")

      assert json_response(conn, 400) == %{"error" => "missing app"}
    end

    test "rejects an application that isn't running without creating an atom", %{conn: conn} do
      name = "never_an_application_#{System.unique_integer([:positive])}"

      conn = get(conn, "/observer-api/apps/tree", app: name)

      assert json_response(conn, 404) == %{"error" => "unknown app"}
      assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
    end

    test "unknown nodes are rejected with a 404", %{conn: conn} do
      conn = get(conn, "/observer-api/apps/tree", app: "kernel", node: "nope@nowhere")

      assert json_response(conn, 404) == %{"error" => "unknown node"}
    end
  end

  defp flatten_tree(%{"children" => children} = node) do
    [node | Enum.flat_map(children, &flatten_tree/1)]
  end

  describe "GET /ets ranking" do
    test "returns every table and the total without parameters", %{conn: conn} do
      conn = get(conn, "/observer-api/ets")

      assert %{"tables" => tables, "total" => total} = json_response(conn, 200)
      assert total == length(tables)
      assert total > 0
    end

    test "limit bounds the tables and ranks them by memory", %{conn: conn} do
      conn = get(conn, "/observer-api/ets", limit: "3")

      assert %{"tables" => tables, "total" => total} = json_response(conn, 200)
      assert length(tables) == 3
      assert total > 3

      memories = Enum.map(tables, & &1["memory"])
      assert memories == Enum.sort(memories, :desc)
    end

    test "sort_by=size ranks by size", %{conn: conn} do
      conn = get(conn, "/observer-api/ets", sort_by: "size", limit: "5")

      assert %{"tables" => tables} = json_response(conn, 200)

      sizes = Enum.map(tables, & &1["size"])
      assert sizes == Enum.sort(sizes, :desc)
    end

    test "an unknown sort_by falls back to memory with the default limit", %{conn: conn} do
      conn = get(conn, "/observer-api/ets", sort_by: "nope")

      assert %{"tables" => tables} = json_response(conn, 200)
      assert length(tables) <= 50

      memories = Enum.map(tables, & &1["memory"])
      assert memories == Enum.sort(memories, :desc)
    end
  end

  describe "hints on empty results" do
    test "GET /logs explains an empty handler list", %{conn: conn} do
      conn = get(conn, "/observer-api/logs")

      case json_response(conn, 200) do
        %{"handlers" => []} = body -> assert body["hint"] =~ "file-backed"
        %{"handlers" => [_ | _]} = body -> refute Map.has_key?(body, "hint")
      end
    end

    test "GET /crashdump explains a missing directory", %{conn: conn} do
      original = Application.get_env(:observer_web, :crashdump_dirs)
      Application.delete_env(:observer_web, :crashdump_dirs)
      on_exit(fn -> original && Application.put_env(:observer_web, :crashdump_dirs, original) end)

      conn = get(conn, "/observer-api/crashdump")

      assert %{"configured" => false, "dumps" => [], "hint" => hint} = json_response(conn, 200)
      assert hint =~ "crashdump_dirs"
    end

    test "GET /metrics/data explains empty points only without a retention period", %{
      conn: conn
    } do
      node = to_string(Node.self())
      original = Application.get_env(:observer_web, :data_retention_period)

      on_exit(fn ->
        if original,
          do: Application.put_env(:observer_web, :data_retention_period, original),
          else: Application.delete_env(:observer_web, :data_retention_period)
      end)

      TelemetryStubber.defaults()
      |> stub(:list_active_nodes, fn -> [Node.self()] end)
      |> stub(:list_data_by_node_key, fn _node, _key, _opts -> [] end)

      Application.delete_env(:observer_web, :data_retention_period)

      assert %{"points" => [], "hint" => hint} =
               conn
               |> get("/observer-api/metrics/data", node: node, key: "vm.memory.total")
               |> json_response(200)

      assert hint =~ "data_retention_period"

      Application.put_env(:observer_web, :data_retention_period, :timer.minutes(30))

      body =
        conn
        |> get("/observer-api/metrics/data", node: node, key: "vm.memory.total")
        |> json_response(200)

      assert body["points"] == []
      refute Map.has_key?(body, "hint")
    end
  end

  describe "guides/openapi.yaml" do
    # Read with a regex rather than a YAML parser, so the test needs no extra dependency:
    # a path is a key indented by exactly two spaces under the top-level `paths:`.
    defp openapi_paths do
      [_before, paths] =
        "guides/openapi.yaml" |> File.read!() |> String.split(~r/^paths:\n/m, parts: 2)

      ~r{^  (/[^:\s]*):\s*$}m
      |> Regex.scan(paths, capture: :all_but_first)
      |> List.flatten()
      |> MapSet.new()
    end

    # The test router mounts the API several times; only the "/observer-api" mount is compared.
    defp mounted_api_paths do
      for %{path: path, plug: Observer.Web.Api} <- Router.__routes__(),
          relative = relative_api_path(path),
          into: MapSet.new() do
        relative
      end
    end

    defp relative_api_path("/observer-api"), do: "/"
    defp relative_api_path("/observer-api/" <> rest), do: "/" <> rest
    defp relative_api_path(_other_mount), do: nil

    test "describes every mounted route and nothing else" do
      assert openapi_paths() == mounted_api_paths()
    end

    test "lists every top-level endpoint the index reports", %{conn: conn} do
      %{"endpoints" => endpoints} = conn |> get("/observer-api/") |> json_response(200)

      for endpoint <- endpoints do
        assert ("/" <> endpoint) in openapi_paths()
      end
    end
  end
end
