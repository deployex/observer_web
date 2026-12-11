defmodule Observer.Web.ApiTraceTest do
  use Observer.Web.ConnCase, async: false

  import Mox

  alias Observer.Web.Mocks.RpcStubber
  alias Observer.Web.Mocks.TelemetryStubber
  alias ObserverWeb.Tracer
  alias ObserverWeb.TracerFixtures

  @fixtures "ObserverWeb.TracerFixtures"
  @adding "module=#{@fixtures}&function=testing_adding_fun"

  setup :set_mox_global

  setup do
    RpcStubber.defaults()
    TelemetryStubber.defaults()

    :ok
  end

  # Keeps calling `fun` from another process until the test ends, so a blocking trace request
  # has something to see.
  defp call_repeatedly(fun) do
    caller = spawn(fn -> repeat(fun) end)
    on_exit(fn -> Process.exit(caller, :kill) end)
    caller
  end

  defp repeat(fun) do
    fun.()

    receive do
    after
      2 -> repeat(fun)
    end
  end

  defp trace_messages_in_mailbox do
    {:messages, messages} = Process.info(self(), :messages)

    Enum.filter(messages, fn message ->
      is_tuple(message) and
        elem(message, 0) in [
          :new_trace_message,
          :tool_report,
          :stop_tracing,
          :trace_session_timeout
        ]
    end)
  end

  describe "GET /trace" do
    test "reports an idle tracer with its tools and limits", %{conn: conn} do
      conn = get(conn, "/observer-api/trace")

      assert %{
               "status" => "idle",
               "tools" => ["count", "display", "duration"],
               "match_specs" => ["return_trace", "exception_trace", "caller"],
               "limits" => %{
                 "max_messages" => %{
                   "count" => %{"default" => 100, "max" => 1000},
                   "duration" => %{"default" => 100, "max" => 1000},
                   "display" => %{"default" => 5, "max" => 50}
                 },
                 "timeout_seconds" => %{"default" => 10, "max" => 60}
               }
             } = json_response(conn, 200)
    end

    test "reports a running session", %{conn: conn} do
      functions = [
        %{
          node: Node.self(),
          module: TracerFixtures,
          function: :testing_fun,
          arity: 1,
          match_spec: []
        }
      ]

      assert {:ok, %{session_id: session_id}} = Tracer.start_trace(functions, %{tool: :count})
      on_exit(fn -> Tracer.stop_trace(session_id) end)

      assert %{"status" => "running"} = conn |> get("/observer-api/trace") |> json_response(200)
    end

    test "is open to read-only access", %{conn: conn} do
      conn = get(conn, "/observer-api-read-only/trace")

      assert %{"status" => "idle"} = json_response(conn, 200)
    end

    test "is listed in the index", %{conn: conn} do
      assert %{"endpoints" => endpoints} = conn |> get("/observer-api/") |> json_response(200)
      assert "trace" in endpoints
    end
  end

  describe "GET /trace/functions" do
    test "lists the functions of an Elixir module", %{conn: conn} do
      conn = get(conn, "/observer-api/trace/functions?module=#{@fixtures}")

      assert %{"node" => node, "module" => @fixtures, "functions" => functions} =
               json_response(conn, 200)

      assert node == to_string(Node.self())
      assert "testing_adding_fun/2" in functions
      assert "testing_fun/1" in functions
      assert functions == Enum.sort(functions)
    end

    test "accepts an Erlang module with or without the colon", %{conn: conn} do
      for module <- [":lists", "lists"] do
        conn = get(conn, "/observer-api/trace/functions?module=#{module}")

        assert %{"module" => ":lists", "functions" => functions} = json_response(conn, 200)
        assert "keyfind/3" in functions
      end
    end

    test "accepts the Elixir. prefix", %{conn: conn} do
      conn = get(conn, "/observer-api/trace/functions?module=Elixir.#{@fixtures}")

      assert %{"module" => @fixtures} = json_response(conn, 200)
    end

    test "is a 400 without a module", %{conn: conn} do
      conn = get(conn, "/observer-api/trace/functions")

      assert json_response(conn, 400) == %{"error" => "missing module"}
    end

    test "is a 404 for a module the node doesn't know, and creates no atom", %{conn: conn} do
      name = "NeverLoaded.Module#{System.unique_integer([:positive])}"

      conn = get(conn, "/observer-api/trace/functions?module=#{name}")

      assert json_response(conn, 404) == %{"error" => "unknown module"}

      for candidate <- [name, "Elixir." <> name] do
        assert_raise ArgumentError, fn -> String.to_existing_atom(candidate) end
      end
    end

    test "is a 404 for an atom that isn't a module", %{conn: conn} do
      conn = get(conn, "/observer-api/trace/functions?module=not_a_module_just_an_atom")

      assert json_response(conn, 404) == %{"error" => "unknown module"}
    end

    test "is a 404 for an unknown node", %{conn: conn} do
      conn = get(conn, "/observer-api/trace/functions?module=#{@fixtures}&node=ghost@nowhere")

      assert json_response(conn, 404) == %{"error" => "unknown node"}
    end
  end

  describe "POST /trace with the count tool" do
    test "counts calls until max_messages is reached", %{conn: conn} do
      call_repeatedly(fn -> TracerFixtures.testing_adding_fun(1, 2) end)

      conn = post(conn, "/observer-api/trace?#{@adding}&max_messages=3&timeout_seconds=5")

      assert %{
               "node" => node,
               "module" => @fixtures,
               "function" => "testing_adding_fun",
               "arity" => nil,
               "tool" => "count",
               "max_messages" => 3,
               "timeout_seconds" => 5,
               "ended_by" => "max_messages",
               "calls" => 3,
               "counts" => [count]
             } = json_response(conn, 200)

      assert node == to_string(Node.self())

      assert count == %{
               "node" => node,
               "function" => "#{@fixtures}.testing_adding_fun/2",
               "count" => 3
             }
    end

    test "ends by timeout when the function is never called", %{conn: conn} do
      conn = post(conn, "/observer-api/trace?#{@adding}&timeout_seconds=1")

      assert %{
               "ended_by" => "timeout",
               "calls" => 0,
               "counts" => [],
               "max_messages" => 100,
               "timeout_seconds" => 1
             } = json_response(conn, 200)

      assert Tracer.state().status == :idle
    end

    test "leaves nothing of the session in the request process's mailbox", %{conn: conn} do
      call_repeatedly(fn -> TracerFixtures.testing_adding_fun(1, 2) end)

      conn = post(conn, "/observer-api/trace?#{@adding}&max_messages=2&timeout_seconds=5")

      assert %{"ended_by" => "max_messages"} = json_response(conn, 200)
      assert trace_messages_in_mailbox() == []
      assert Tracer.state().status == :idle
    end

    test "takes its parameters from a parsed JSON body", %{conn: conn} do
      call_repeatedly(fn -> TracerFixtures.testing_adding_fun(1, 2) end)

      conn =
        post(conn, "/observer-api/trace", %{
          "module" => @fixtures,
          "function" => "testing_adding_fun",
          "arity" => 2,
          "max_messages" => 2,
          "timeout_seconds" => 5
        })

      assert %{"arity" => 2, "max_messages" => 2, "calls" => 2, "ended_by" => "max_messages"} =
               json_response(conn, 200)
    end

    test "traces only the given arity", %{conn: conn} do
      conn = post(conn, "/observer-api/trace?#{@adding}&arity=7")

      assert json_response(conn, 404) == %{"error" => "unknown function"}
    end
  end

  describe "POST /trace with the duration tool" do
    test "reports how long the calls took", %{conn: conn} do
      call_repeatedly(fn -> TracerFixtures.testing_adding_fun(1, 2) end)

      conn =
        post(
          conn,
          "/observer-api/trace?#{@adding}&tool=duration&max_messages=4&timeout_seconds=5"
        )

      assert %{
               "tool" => "duration",
               "ended_by" => "max_messages",
               "calls" => 2,
               "durations" => [duration]
             } = json_response(conn, 200)

      assert %{
               "function" => "#{@fixtures}.testing_adding_fun/2",
               "calls" => 2,
               "min_us" => min,
               "max_us" => max,
               "avg_us" => avg,
               "total_us" => total
             } = duration

      assert min <= avg and avg <= max
      assert total >= max
    end
  end

  describe "POST /trace with the display tool" do
    test "returns one line per event, with the arguments", %{conn: conn} do
      call_repeatedly(fn -> TracerFixtures.testing_adding_fun(41, 1) end)

      conn =
        post(conn, "/observer-api/trace?#{@adding}&tool=display&max_messages=2&timeout_seconds=5")

      assert %{
               "tool" => "display",
               "ended_by" => "max_messages",
               "message_count" => 2,
               "messages" => [first, second]
             } = json_response(conn, 200)

      assert %{"index" => 1, "type" => "call", "node" => _node, "content" => content} = first
      assert content =~ "#{@fixtures}.testing_adding_fun(41, 1)"
      assert %{"index" => 2, "type" => "call"} = second
    end

    test "adds the return value with match_spec=return_trace", %{conn: conn} do
      call_repeatedly(fn -> TracerFixtures.testing_adding_fun(41, 1) end)

      conn =
        post(
          conn,
          "/observer-api/trace?#{@adding}&tool=display&match_spec=return_trace" <>
            "&max_messages=2&timeout_seconds=5"
        )

      assert %{"messages" => messages} = json_response(conn, 200)
      assert Enum.any?(messages, &(&1["type"] == "return_from"))
      assert Enum.any?(messages, &(&1["content"] =~ "return_value: 42"))
    end

    test "caps max_messages and timeout_seconds", %{conn: conn} do
      call_repeatedly(fn -> TracerFixtures.testing_adding_fun(1, 2) end)

      conn =
        post(
          conn,
          "/observer-api/trace?#{@adding}&tool=display&max_messages=99999&timeout_seconds=99999"
        )

      assert %{
               "max_messages" => 50,
               "timeout_seconds" => 60,
               "message_count" => 50,
               "ended_by" => "max_messages"
             } = json_response(conn, 200)
    end

    test "does not mark a long multi-byte argument as truncated when it fits in the character limit",
         %{conn: conn} do
      call_repeatedly(fn -> TracerFixtures.testing_fun(String.duplicate("あ", 3000)) end)

      conn =
        post(
          conn,
          "/observer-api/trace?module=#{@fixtures}&function=testing_fun&tool=display" <>
            "&max_messages=1&timeout_seconds=5"
        )

      assert %{"messages" => [%{"content" => content}]} = json_response(conn, 200)
      refute content =~ "(truncated)"
      assert String.length(content) < 4_096
    end

    test "truncates content over the character limit", %{conn: conn} do
      call_repeatedly(fn -> TracerFixtures.testing_fun(String.duplicate("a", 5_000)) end)

      conn =
        post(
          conn,
          "/observer-api/trace?module=#{@fixtures}&function=testing_fun&tool=display" <>
            "&max_messages=1&timeout_seconds=5"
        )

      assert %{"messages" => [%{"content" => content}]} = json_response(conn, 200)
      assert String.ends_with?(content, "... (truncated)")
      assert String.length(content) - String.length("... (truncated)") == 4_096
    end
  end

  describe "POST /trace validation" do
    test "is a 400 without a module", %{conn: conn} do
      conn = post(conn, "/observer-api/trace?function=testing_adding_fun")

      assert json_response(conn, 400) == %{"error" => "missing module"}
    end

    test "is a 400 without a function", %{conn: conn} do
      conn = post(conn, "/observer-api/trace?module=#{@fixtures}")

      assert json_response(conn, 400) == %{"error" => "missing function"}
    end

    test "is a 400 for an unknown tool", %{conn: conn} do
      conn = post(conn, "/observer-api/trace?#{@adding}&tool=flame_graph")

      assert json_response(conn, 400) == %{"error" => "invalid tool"}
    end

    test "is a 400 for an invalid arity", %{conn: conn} do
      for arity <- ["two", "-1", "2.5"] do
        conn = post(conn, "/observer-api/trace?#{@adding}&arity=#{arity}")

        assert json_response(conn, 400) == %{"error" => "invalid arity"}
      end
    end

    test "is a 400 for an unknown match_spec", %{conn: conn} do
      conn = post(conn, "/observer-api/trace?#{@adding}&tool=display&match_spec=process_dump")

      assert json_response(conn, 400) == %{"error" => "invalid match_spec"}
    end

    test "is a 400 for a match_spec on an aggregating tool", %{conn: conn} do
      conn = post(conn, "/observer-api/trace?#{@adding}&tool=count&match_spec=caller")

      assert json_response(conn, 400) == %{"error" => "invalid match_spec"}
    end

    test "is a 404 for an unknown module", %{conn: conn} do
      conn = post(conn, "/observer-api/trace?module=Nope.Nope&function=run")

      assert json_response(conn, 404) == %{"error" => "unknown module"}
    end

    test "is a 404 for an unknown function", %{conn: conn} do
      conn = post(conn, "/observer-api/trace?module=#{@fixtures}&function=nope")

      assert json_response(conn, 404) == %{"error" => "unknown function"}
    end

    test "is a 404 for an unknown node", %{conn: conn} do
      conn = post(conn, "/observer-api/trace?#{@adding}&node=ghost@nowhere")

      assert json_response(conn, 404) == %{"error" => "unknown node"}
    end

    test "falls back to the defaults on invalid limits", %{conn: conn} do
      call_repeatedly(fn -> TracerFixtures.testing_adding_fun(1, 2) end)

      conn =
        post(
          conn,
          "/observer-api/trace?#{@adding}&tool=display&max_messages=abc&timeout_seconds=0"
        )

      assert %{"max_messages" => 5, "timeout_seconds" => 10, "message_count" => 5} =
               json_response(conn, 200)
    end

    test "starts no session when validation fails", %{conn: conn} do
      post(conn, "/observer-api/trace?module=#{@fixtures}&function=nope")

      assert Tracer.state().status == :idle
    end
  end

  describe "POST /trace access" do
    test "is a 409 while another session is running", %{conn: conn} do
      functions = [
        %{
          node: Node.self(),
          module: TracerFixtures,
          function: :testing_fun,
          arity: 1,
          match_spec: []
        }
      ]

      assert {:ok, %{session_id: session_id}} = Tracer.start_trace(functions, %{tool: :count})
      on_exit(fn -> Tracer.stop_trace(session_id) end)

      conn = post(conn, "/observer-api/trace?#{@adding}")

      assert %{"error" => "trace already running", "reason" => reason} = json_response(conn, 409)
      assert reason =~ "one session at a time"
      assert Tracer.state().session_id == session_id
    end

    test "is a 403 for read-only access", %{conn: conn} do
      conn = post(conn, "/observer-api-read-only/trace?#{@adding}")

      assert %{"error" => "forbidden", "reason" => reason} = json_response(conn, 403)
      assert reason =~ ":start_trace"
      assert Tracer.state().status == :idle
    end

    test "is a 403 on a forbidden mount", %{conn: conn} do
      conn = post(conn, "/observer-api-limited/trace?#{@adding}")

      assert json_response(conn, 403) == %{"error" => "forbidden"}
    end

    test "allows the count tool with :start_trace alone", %{conn: conn} do
      call_repeatedly(fn -> TracerFixtures.testing_adding_fun(1, 2) end)

      conn = post(conn, "/observer-api-trace-only/trace?#{@adding}&max_messages=1")

      assert %{"calls" => 1} = json_response(conn, 200)
    end

    test "refuses the display tool without :inspect_state", %{conn: conn} do
      conn = post(conn, "/observer-api-trace-only/trace?#{@adding}&tool=display")

      assert %{"error" => "forbidden", "reason" => reason} = json_response(conn, 403)
      assert reason =~ ":inspect_state"
      assert Tracer.state().status == :idle
    end
  end
end
