defmodule Observer.Web.ApiCrashdumpTest do
  use Observer.Web.ConnCase, async: false

  import Mock
  import Mox

  alias Observer.Web.Mocks.RpcStubber
  alias Observer.Web.Mocks.TelemetryStubber
  alias ObserverWeb.Crashdump
  alias ObserverWeb.CrashdumpFixtures

  setup :set_mox_global

  setup do
    RpcStubber.defaults()
    TelemetryStubber.defaults()

    original_dirs = Application.get_env(:observer_web, :crashdump_dirs)
    %{dir: dir, path: path} = CrashdumpFixtures.ensure_dump!()
    Application.put_env(:observer_web, :crashdump_dirs, [dir])

    # Every test starts with no dump loaded
    :ok = Supervisor.terminate_child(ObserverWeb.Application, ObserverWeb.Crashdump.Server)
    {:ok, _pid} = Supervisor.restart_child(ObserverWeb.Application, ObserverWeb.Crashdump.Server)

    on_exit(fn ->
      if original_dirs,
        do: Application.put_env(:observer_web, :crashdump_dirs, original_dirs),
        else: Application.delete_env(:observer_web, :crashdump_dirs)
    end)

    %{path: path, query: URI.encode_query(%{path: path})}
  end

  defp load!(conn, query) do
    assert %{"status" => "loaded"} =
             conn |> post("/observer-api/crashdump/load?#{query}") |> json_response(200)
  end

  describe "GET /crashdump" do
    test "says that no dump is loaded", %{conn: conn} do
      assert %{"configured" => true, "loaded" => %{"status" => "idle"}} =
               conn |> get("/observer-api/crashdump") |> json_response(200)
    end

    test "says which dump is loaded", %{conn: conn, path: path, query: query} do
      load!(conn, query)

      assert %{"loaded" => %{"status" => "loaded", "path" => ^path}} =
               conn |> get("/observer-api/crashdump") |> json_response(200)
    end
  end

  describe "POST /crashdump/load" do
    test "loads a listed dump and answers with what it is", %{
      conn: conn,
      path: path,
      query: query
    } do
      conn = post(conn, "/observer-api/crashdump/load?#{query}")

      assert %{"status" => "loaded", "path" => ^path, "slogan" => slogan, "num_procs" => procs} =
               json_response(conn, 200)

      assert slogan =~ "observer web test crash"
      assert String.to_integer(procs) > 0
      assert Crashdump.status() == {:loaded, path}
    end

    test "reads the path from a parsed JSON body", %{conn: conn, path: path} do
      conn =
        post(conn, "/observer-api/crashdump/load", %{"path" => path, "timeout_seconds" => 20})

      assert %{"status" => "loaded"} = json_response(conn, 200)
    end

    test "is a 400 without a path", %{conn: conn} do
      conn = post(conn, "/observer-api/crashdump/load")

      assert json_response(conn, 400) == %{"error" => "missing path"}
    end

    test "is a 404 for a path that is not listed", %{conn: conn, path: path} do
      # A real file, next to the dump, that the list does not have
      other = Path.join(Path.dirname(path), "notes.txt")
      File.write!(other, "not a dump")
      on_exit(fn -> File.rm(other) end)

      conn = post(conn, "/observer-api/crashdump/load?#{URI.encode_query(%{path: other})}")

      assert %{"error" => "unknown dump"} = json_response(conn, 404)
      assert Crashdump.status() == :idle
    end

    test "is a 404 when no directory is configured", %{conn: conn, query: query} do
      Application.delete_env(:observer_web, :crashdump_dirs)

      conn = post(conn, "/observer-api/crashdump/load?#{query}")

      assert %{"error" => "unknown dump"} = json_response(conn, 404)
    end

    test "is a 403 for read-only access", %{conn: conn, query: query} do
      conn = post(conn, "/observer-api-read-only/crashdump/load?#{query}")

      assert %{"error" => "forbidden", "reason" => reason} = json_response(conn, 403)
      assert reason =~ ":load_crashdump"
      assert Crashdump.status() == :idle
    end

    test "is a 403 on a forbidden mount", %{conn: conn, query: query} do
      conn = post(conn, "/observer-api-limited/crashdump/load?#{query}")

      assert json_response(conn, 403) == %{"error" => "forbidden"}
    end

    test "is a 409 while another dump is being loaded", %{conn: conn, query: query} do
      with_mock Crashdump, [:passthrough], load: fn _path -> {:error, :load_in_progress} end do
        conn = post(conn, "/observer-api/crashdump/load?#{query}")

        assert %{"error" => "load in progress"} = json_response(conn, 409)
      end
    end

    test "is a 501 without the parser on the node", %{conn: conn, query: query} do
      with_mock Crashdump, [:passthrough],
        load: fn _path -> {:error, :crashdump_viewer_unavailable} end do
        conn = post(conn, "/observer-api/crashdump/load?#{query}")

        assert %{"error" => "parser unavailable"} = json_response(conn, 501)
      end
    end

    test "is a 202 when the parser is still at work at the timeout", %{conn: conn, path: path} do
      query = URI.encode_query(%{path: path, timeout_seconds: 1})

      with_mock Crashdump, [:passthrough],
        load: fn _path -> :ok end,
        status: fn -> {:loading, path, 40} end do
        conn = post(conn, "/observer-api/crashdump/load?#{query}")

        assert %{"status" => "loading", "path" => ^path, "percent" => 40, "hint" => _hint} =
                 json_response(conn, 202)
      end
    end

    test "waits for the load under way when the same dump is asked for again", %{
      conn: conn,
      path: path
    } do
      query = URI.encode_query(%{path: path, timeout_seconds: 1})

      with_mock Crashdump, [:passthrough],
        load: fn _path -> {:error, :load_in_progress} end,
        status: fn -> {:loading, path, 40} end do
        conn = post(conn, "/observer-api/crashdump/load?#{query}")

        assert %{"status" => "loading", "path" => ^path, "hint" => hint} =
                 json_response(conn, 202)

        assert hint =~ "same path"
      end
    end

    test "is a 409 when the load under way is of another dump", %{conn: conn, query: query} do
      with_mock Crashdump, [:passthrough],
        load: fn _path -> {:error, :load_in_progress} end,
        status: fn -> {:loading, "/another/erl_crash.dump", 40} end do
        conn = post(conn, "/observer-api/crashdump/load?#{query}")

        assert %{"error" => "load in progress"} = json_response(conn, 409)
      end
    end

    test "is a 422 when the dump is replaced as soon as it is loaded", %{
      conn: conn,
      path: path,
      query: query
    } do
      with_mock Crashdump, [:passthrough],
        load: fn _path -> :ok end,
        status: fn -> {:loaded, path} end,
        general_info: fn -> {:error, :no_dump_loaded} end do
        conn = post(conn, "/observer-api/crashdump/load?#{query}")

        assert %{"error" => "could not load the dump"} = json_response(conn, 422)
      end
    end

    test "falls back to the default timeout on a value that is not a number", %{
      conn: conn,
      path: path
    } do
      conn =
        post(conn, "/observer-api/crashdump/load", %{
          "path" => path,
          "timeout_seconds" => %{"nested" => 1}
        })

      assert %{"status" => "loaded"} = json_response(conn, 200)
    end

    test "is a 422 when the parser gives up", %{conn: conn, query: query} do
      with_mock Crashdump, [:passthrough], load: fn _path -> :ok end, status: fn -> :idle end do
        conn = post(conn, "/observer-api/crashdump/load?#{query}")

        assert %{"error" => "could not load the dump"} = json_response(conn, 422)
      end
    end
  end

  describe "GET /crashdump/info" do
    test "is a 409 with a hint when no dump is loaded", %{conn: conn} do
      conn = get(conn, "/observer-api/crashdump/info")

      assert %{"error" => "no dump loaded", "hint" => hint} = json_response(conn, 409)
      assert hint =~ "POST /crashdump/load"
    end

    test "says to wait while a dump is being loaded", %{conn: conn, path: path} do
      with_mock Crashdump, [:passthrough], status: fn -> {:loading, path, 40} end do
        conn = get(conn, "/observer-api/crashdump/info")

        assert %{
                 "error" => "no dump loaded",
                 "loaded" => %{"status" => "loading", "path" => ^path, "percent" => 40},
                 "hint" => hint
               } = json_response(conn, 409)

        assert hint =~ "being loaded"
      end
    end

    test "answers with why the node crashed, for read-only access too", %{
      conn: conn,
      path: path,
      query: query
    } do
      load!(conn, query)

      conn = get(conn, "/observer-api-read-only/crashdump/info")

      assert %{"path" => ^path, "slogan" => slogan, "node_name" => _node, "created" => _created} =
               json_response(conn, 200)

      assert slogan =~ "observer web test crash"
    end
  end

  describe "GET /crashdump/processes" do
    test "is a 409 when no dump is loaded", %{conn: conn} do
      conn = get(conn, "/observer-api/crashdump/processes")

      assert %{"error" => "no dump loaded"} = json_response(conn, 409)
    end

    test "ranks the processes by memory and bounds them", %{conn: conn, query: query} do
      load!(conn, query)

      conn = get(conn, "/observer-api/crashdump/processes?limit=5")

      assert %{
               "sort_by" => "memory",
               "total" => total,
               "matched" => total,
               "processes" => rows
             } = json_response(conn, 200)

      assert total > 5
      assert length(rows) == 5

      memories = Enum.map(rows, & &1["memory"])
      assert memories == Enum.sort(memories, :desc)

      assert %{"pid" => "<" <> _pid, "state" => _state, "reductions" => _reds} = hd(rows)
    end

    test "sorts by another field and keeps what search matches", %{conn: conn, query: query} do
      load!(conn, query)

      conn = get(conn, "/observer-api/crashdump/processes?sort_by=reductions&search=CODE_server")

      assert %{"sort_by" => "reductions", "matched" => 1, "processes" => [process]} =
               json_response(conn, 200)

      assert process["name"] == "code_server"
    end

    test "falls back to memory on an unknown sort_by", %{conn: conn, query: query} do
      load!(conn, query)

      conn = get(conn, "/observer-api/crashdump/processes?sort_by=nope&limit=nope")

      assert %{"sort_by" => "memory"} = json_response(conn, 200)
    end

    test "ignores parameters that are not text", %{conn: conn, query: query} do
      load!(conn, query)

      for nested <- ["limit[a]=1", "search[a]=code", "search[]=code", "sort_by[a]=memory"] do
        conn = get(conn, "/observer-api/crashdump/processes?#{nested}")

        assert %{"sort_by" => "memory", "total" => total, "matched" => total} =
                 json_response(conn, 200)
      end
    end
  end

  describe "GET /crashdump/process" do
    setup %{conn: conn, query: query} do
      load!(conn, query)

      %{"processes" => [%{"pid" => pid}]} =
        conn
        |> get("/observer-api/crashdump/processes?search=code_server")
        |> json_response(200)

      %{pid: pid}
    end

    test "returns what the process held with full access", %{conn: conn, pid: pid} do
      conn = get(conn, "/observer-api/crashdump/process?#{URI.encode_query(%{pid: pid})}")

      assert %{"pid" => ^pid, "name" => "code_server", "state_hidden" => false} =
               details = json_response(conn, 200)

      assert Map.has_key?(details, "stack_dump")
      assert Map.has_key?(details, "memory")
    end

    test "accepts the pid without its brackets", %{conn: conn, pid: pid} do
      numbers = pid |> String.trim_leading("<") |> String.trim_trailing(">")

      conn = get(conn, "/observer-api/crashdump/process?pid=#{numbers}")

      assert %{"pid" => ^pid} = json_response(conn, 200)
    end

    test "leaves out what the process held without :inspect_state", %{conn: conn, pid: pid} do
      for mount <- ["/observer-api-read-only", "/observer-api-load-dump-only"] do
        conn = get(conn, "#{mount}/crashdump/process?#{URI.encode_query(%{pid: pid})}")

        assert %{"pid" => ^pid, "state_hidden" => true, "memory" => _memory} =
                 details = json_response(conn, 200)

        for hidden <- ~w(int_state dict msg_q last_calls stack_dump) do
          refute Map.has_key?(details, hidden)
        end
      end
    end

    test "is a 400 without a pid or with a malformed one", %{conn: conn} do
      assert conn |> get("/observer-api/crashdump/process") |> json_response(400) ==
               %{"error" => "missing pid"}

      assert conn |> get("/observer-api/crashdump/process?pid=nope") |> json_response(400) ==
               %{"error" => "invalid pid"}
    end

    test "is a 404 for a process the dump does not have", %{conn: conn} do
      conn = get(conn, "/observer-api/crashdump/process?pid=%3C0.999999.0%3E")

      assert json_response(conn, 404) == %{"error" => "unknown process"}
    end
  end

  test "GET /crashdump/process is a 409 when no dump is loaded", %{conn: conn} do
    conn = get(conn, "/observer-api/crashdump/process?pid=%3C0.1.0%3E")

    assert %{"error" => "no dump loaded"} = json_response(conn, 409)
  end

  test "a load-only credential loads a dump", %{conn: conn, query: query} do
    conn = post(conn, "/observer-api-load-dump-only/crashdump/load?#{query}")

    assert %{"status" => "loaded"} = json_response(conn, 200)
  end
end
