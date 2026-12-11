defmodule Observer.Web.Crashdump.PageLiveTest do
  use Observer.Web.ConnCase, async: false

  import Mock
  import Mox

  alias Observer.Web.Mocks.RpcStubber
  alias Observer.Web.Mocks.TelemetryStubber
  alias ObserverWeb.CrashdumpFixtures

  setup [
    :set_mox_global,
    :verify_on_exit!
  ]

  setup do
    original_dirs = Application.get_env(:observer_web, :crashdump_dirs)

    :ok = Supervisor.terminate_child(ObserverWeb.Application, ObserverWeb.Crashdump.Server)
    {:ok, _pid} = Supervisor.restart_child(ObserverWeb.Application, ObserverWeb.Crashdump.Server)

    on_exit(fn ->
      restore(:crashdump_dirs, original_dirs)
    end)

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:observer_web, key)
  defp restore(key, value), do: Application.put_env(:observer_web, key, value)

  # The row labels of the process details panel.
  defp detail_labels(html) do
    ~r/<td class="py-1 pr-4 font-semibold[^"]*">\s*([^<]+?)\s*<\/td>/
    |> Regex.scan(html, capture: :all_but_first)
    |> List.flatten()
  end

  defp await_loaded(index_live, retries \\ 100)

  defp await_loaded(_index_live, 0), do: raise("dump never finished loading")

  defp await_loaded(index_live, retries) do
    if render(index_live) =~ "Slogan:" do
      :ok
    else
      Process.sleep(100)
      await_loaded(index_live, retries - 1)
    end
  end

  test "Offers upload and lists dumps on the host", %{conn: conn} do
    %{dir: dir} = CrashdumpFixtures.ensure_dump!()
    Application.put_env(:observer_web, :crashdump_dirs, [dir])

    RpcStubber.defaults()
    TelemetryStubber.defaults()

    {:ok, _index_live, html} = live(conn, "/observer/crashdump")

    assert html =~ "Upload a crash dump"
    assert html =~ "Crash Dumps on this host"
    assert html =~ "erl_crash.dump"
    assert html =~ "MODIFIED"
  end

  test "Shows the upload zone and handles validate/submit without a pending entry", %{conn: conn} do
    Application.delete_env(:observer_web, :crashdump_dirs)

    RpcStubber.defaults()
    TelemetryStubber.defaults()

    {:ok, index_live, html} = live(conn, "/observer/crashdump")

    assert html =~ "Upload a crash dump"
    # No host directory configured, so no host-dump table
    refute html =~ "Crash Dumps on this host"

    # The validate handler exists (LiveView needs it for upload entry tracking)
    index_live
    |> element("#crashdump-upload-form")
    |> render_change(%{"_target" => ["dump"]})

    # Submitting with no pending entry is a no-op (the empty-consume branch)
    index_live
    |> element("#crashdump-upload-form")
    |> render_submit()

    refute render(index_live) =~ "Slogan:"
  end

  test "Lists, loads from the host directory and browses a real crash dump", %{conn: conn} do
    %{dir: dir} = CrashdumpFixtures.ensure_dump!()
    Application.put_env(:observer_web, :crashdump_dirs, [dir])

    RpcStubber.defaults()
    TelemetryStubber.defaults()

    {:ok, index_live, _html} = live(conn, "/observer/crashdump")

    index_live
    |> element("#crashdump-load-0", "LOAD")
    |> render_click()

    await_loaded(index_live)

    html = render(index_live)
    assert html =~ "observer web test crash"
    assert html =~ "Processes at crash time"
    assert html =~ "CURRENT FUNCTION"
    assert html =~ "REDUCTIONS"

    # Search and sort re-rank the table
    html =
      index_live
      |> element("#crashdump-update-form")
      |> render_change(%{sort_by: "reds", search: "init"})

    assert html =~ "Processes at crash time"

    index_live
    |> element("#crashdump-update-form")
    |> render_change(%{sort_by: "memory", search: ""})

    # Drill into the first process and close the panel again
    html =
      index_live
      |> element("#crashdump-select-row-0")
      |> render_click()

    assert html =~ "stack dump"
    assert "stack dump" in detail_labels(html)
    refute html =~ ~s(id="crashdump-state-hidden")

    html =
      index_live
      |> element("#crashdump-details-close")
      |> render_click()

    refute html =~ "stack dump"

    # Out-of-range and non-numeric indexes are ignored
    render_click(index_live, "crashdump-select-row", %{"index" => "99999"})
    render_click(index_live, "crashdump-load", %{"index" => "99999"})
    render_click(index_live, "crashdump-select-row", %{"index" => "abc"})

    # REFRESH re-lists the dump files
    index_live
    |> element("#crashdump-refresh", "REFRESH")
    |> render_click()

    assert render(index_live) =~ "erl_crash.dump"
  end

  describe "read-only access" do
    test "does not offer or register the upload", %{conn: conn} do
      Application.delete_env(:observer_web, :crashdump_dirs)

      RpcStubber.defaults()
      TelemetryStubber.defaults()

      {:ok, index_live, html} = live(conn, "/observer-read-only/crashdump")

      assert html =~ ~s(id="crashdump-upload-forbidden")
      refute html =~ "Upload a crash dump"
      refute has_element?(index_live, "#crashdump-upload-form")

      # No upload was registered on the LiveView, so a client cannot push a file at all.
      refute Map.has_key?(:sys.get_state(index_live.pid).socket.assigns, :uploads)
    end

    test "blocks the upload event sent directly", %{conn: conn} do
      RpcStubber.defaults()
      TelemetryStubber.defaults()

      {:ok, index_live, _html} = live(conn, "/observer-read-only/crashdump")

      Process.flag(:trap_exit, true)

      catch_exit(render_submit(index_live, "crashdump-upload", %{}))

      assert_receive {:EXIT, _pid, {%Observer.Web.AccessError{}, _stacktrace}}
    end

    test "lists the host dumps but does not let one be loaded", %{conn: conn} do
      %{dir: dir} = CrashdumpFixtures.ensure_dump!()
      Application.put_env(:observer_web, :crashdump_dirs, [dir])

      RpcStubber.defaults()
      TelemetryStubber.defaults()

      {:ok, index_live, html} = live(conn, "/observer-read-only/crashdump")

      assert html =~ "Crash Dumps on this host"
      assert html =~ ~s(id="crashdump-load-forbidden")
      assert has_element?(index_live, "#crashdump-load-0[disabled]")
    end

    test "blocks the load event sent directly", %{conn: conn} do
      %{dir: dir} = CrashdumpFixtures.ensure_dump!()
      Application.put_env(:observer_web, :crashdump_dirs, [dir])

      RpcStubber.defaults()
      TelemetryStubber.defaults()

      {:ok, index_live, _html} = live(conn, "/observer-read-only/crashdump")

      Process.flag(:trap_exit, true)

      catch_exit(render_click(index_live, "crashdump-load", %{"index" => "0"}))

      assert_receive {:EXIT, _pid, {%Observer.Web.AccessError{}, _stacktrace}}
      assert ObserverWeb.Crashdump.status() == :idle
    end
  end

  describe "access to load a host dump only" do
    test "loads a host dump but hides what the dumped process held", %{conn: conn} do
      %{dir: dir} = CrashdumpFixtures.ensure_dump!()
      Application.put_env(:observer_web, :crashdump_dirs, [dir])

      RpcStubber.defaults()
      TelemetryStubber.defaults()

      {:ok, index_live, html} = live(conn, "/observer-load-dump-only/crashdump")

      refute html =~ ~s(id="crashdump-load-forbidden")
      refute has_element?(index_live, "#crashdump-load-0[disabled]")

      index_live
      |> element("#crashdump-load-0", "LOAD")
      |> render_click()

      await_loaded(index_live)

      html =
        index_live
        |> element("#crashdump-select-row-0")
        |> render_click()

      assert html =~ ~s(id="crashdump-state-hidden")

      labels = detail_labels(html)

      # What the process was is still shown; what it held is not.
      assert "memory" in labels
      assert "reds" in labels

      for hidden <- ["int state", "dict", "msg q", "last calls", "stack dump"] do
        refute hidden in labels
      end
    end
  end

  test "does not register the upload when the parser is unavailable", %{conn: conn} do
    Application.delete_env(:observer_web, :crashdump_dirs)

    RpcStubber.defaults()
    TelemetryStubber.defaults()

    with_mock ObserverWeb.Crashdump, [:passthrough], available?: fn -> false end do
      {:ok, index_live, html} = live(conn, "/observer/crashdump")

      assert html =~ "application is not available on this node"
      refute has_element?(index_live, "#crashdump-upload-form")
      refute html =~ ~s(id="crashdump-upload-forbidden")
    end
  end
end
