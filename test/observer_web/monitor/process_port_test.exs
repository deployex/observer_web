defmodule ObserverWeb.Monitor.ProcessPortTest do
  use ExUnit.Case, async: false

  alias ObserverWeb.Monitor
  alias ObserverWeb.Monitor.ProcessPort

  import Mox

  setup [
    :set_mox_global,
    :verify_on_exit!
  ]

  setup do
    # Clear any existing telemetry handlers
    on_exit(fn ->
      :telemetry.list_handlers([])
      |> Enum.each(fn %{id: id} -> :telemetry.detach(id) end)
    end)

    ObserverWeb.TelemetryMock
    |> stub(:push_data, fn _event -> :ok end)

    ObserverWeb.RpcMock
    |> stub(:pinfo, fn pid, information -> :rpc.pinfo(pid, information) end)
    |> stub(:call, fn node, module, function, args, timeout ->
      :rpc.call(node, module, function, args, timeout)
    end)

    :ok
  end

  describe "start_link/1" do
    test "starts the GenServer with default config" do
      pid = Process.whereis(ProcessPort)
      assert is_pid(pid)
      assert Process.alive?(pid)
    end
  end

  describe "start_id_monitor/1 and stop_id_monitor/1" do
    test "monitors a process and returns process info" do
      test_pid = spawn(fn -> Process.sleep(:infinity) end)

      {:ok, info} = Monitor.start_id_monitor(test_pid)

      assert %ProcessPort{} = info
      assert is_binary(info.id)
      assert String.starts_with?(info.id, "pid_")
      assert info.metric == "vm.process.memory.#{info.id}.total"

      # Clean up
      Process.exit(test_pid, :kill)
      Monitor.stop_id_monitor(test_pid)
    end

    test "monitors a port and returns port info" do
      {:ok, port} = :gen_tcp.listen(0, [])

      {:ok, info} = Monitor.start_id_monitor(port)

      assert %ProcessPort{} = info
      assert is_binary(info.id)
      assert String.starts_with?(info.id, "port_")
      assert info.metric == "vm.port.memory.#{info.id}.total"

      # Clean up
      :gen_tcp.close(port)
      Monitor.stop_id_monitor(port)
    end

    test "returns same info when attaching same process twice" do
      test_pid = spawn(fn -> Process.sleep(:infinity) end)

      {:ok, info1} = Monitor.start_id_monitor(test_pid)
      {:ok, info2} = Monitor.start_id_monitor(test_pid)

      assert info1 == info2

      # Clean up
      Process.exit(test_pid, :kill)
      Monitor.stop_id_monitor(test_pid)
    end

    test "stops monitoring a process" do
      test_pid = spawn(fn -> Process.sleep(:infinity) end)

      {:ok, _info} = Monitor.start_id_monitor(test_pid)
      assert :ok = Monitor.stop_id_monitor(test_pid)

      # Verify it's no longer monitored
      assert {:error, :not_found} = Monitor.id_info(test_pid)

      # Clean up
      Process.exit(test_pid, :kill)
    end

    test "stop_id_monitor returns :ok even if process not monitored" do
      test_pid = spawn(fn -> Process.sleep(:infinity) end)

      assert :ok = Monitor.stop_id_monitor(test_pid)

      # Clean up
      Process.exit(test_pid, :kill)
    end

    test "stop_id_monitor handles errors gracefully" do
      # Create a fake PID that doesn't exist on this node
      fake_pid = :erlang.list_to_pid(~c"<0.999999.0>")

      assert :ok = Monitor.stop_id_monitor(fake_pid)
    end
  end

  describe "id_info/1" do
    test "returns process info for monitored process" do
      test_pid = spawn(fn -> Process.sleep(:infinity) end)

      {:ok, expected_info} = Monitor.start_id_monitor(test_pid)
      {:ok, retrieved_info} = Monitor.id_info(test_pid)

      assert retrieved_info == expected_info

      # Clean up
      Process.exit(test_pid, :kill)
      Monitor.stop_id_monitor(test_pid)
    end

    test "returns error for non-monitored process" do
      test_pid = spawn(fn -> Process.sleep(:infinity) end)

      assert {:error, :not_found} = Monitor.id_info(test_pid)

      # Clean up
      Process.exit(test_pid, :kill)
    end

    test "returns error when Pid is not present" do
      # Create a fake PID on a non-existent node
      fake_pid = :erlang.list_to_pid(~c"<0.999999.0>")

      assert {:error, :not_found} = Monitor.id_info(fake_pid)
    end
  end

  describe "handle_info(:refresh_metrics, _)" do
    test "removes dead processes from monitoring" do
      test_pid = spawn(fn -> :ok end)
      # Ensure process dies
      Process.sleep(10)

      {:ok, _info} = Monitor.start_id_monitor(test_pid)

      # Trigger refresh - should detect dead process
      send(Process.whereis(ProcessPort), :refresh_metrics)
      Process.sleep(100)

      # Process should no longer be in monitored list
      assert {:error, :not_found} = Monitor.id_info(test_pid)
    end

    test "updates metrics for monitored ports" do
      {:ok, port} = :gen_tcp.listen(0, [])

      {:ok, _info} = Monitor.start_id_monitor(port)

      # Trigger refresh manually
      send(Process.whereis(ProcessPort), :refresh_metrics)
      Process.sleep(100)

      # Port should still be monitored
      assert {:ok, _info} = Monitor.id_info(port)

      # Clean up
      :gen_tcp.close(port)
      Monitor.stop_id_monitor(port)
    end

    test "removes closed ports from monitoring" do
      {:ok, port} = :gen_tcp.listen(0, [])
      {:ok, _info} = Monitor.start_id_monitor(port)

      # Close the port
      :gen_tcp.close(port)

      # Trigger refresh - should detect closed port
      send(Process.whereis(ProcessPort), :refresh_metrics)
      Process.sleep(100)

      # Port should no longer be in monitored list
      assert {:error, :not_found} = Monitor.id_info(port)
    end
  end

  describe "identifier naming" do
    test "names a process after its pid without the inspect punctuation" do
      test_pid = spawn(fn -> Process.sleep(:infinity) end)

      {:ok, info} = Monitor.start_id_monitor(test_pid)

      expected =
        test_pid
        |> inspect()
        |> String.replace(["#PID<", ">"], "")
        |> String.replace(".", "_")

      assert info.id == "pid_" <> expected
      assert info.metric == "vm.process.memory.pid_#{expected}.total"

      Process.exit(test_pid, :kill)
      Monitor.stop_id_monitor(test_pid)
    end

    test "names a port after its identifier without the inspect punctuation" do
      {:ok, port} = :gen_tcp.listen(0, [])

      {:ok, info} = Monitor.start_id_monitor(port)

      expected =
        port
        |> inspect()
        |> String.replace(["#Port<", ">"], "")
        |> String.replace(".", "_")

      assert info.id == "port_" <> expected
      assert info.metric == "vm.port.memory.port_#{expected}.total"

      :gen_tcp.close(port)
      Monitor.stop_id_monitor(port)
    end
  end

  describe "publishing" do
    # Monitoring one identifier first loads every module and atom the code path itself needs,
    # so the count taken afterwards only moves if an identifier adds atoms of its own.
    test "monitoring further processes and ports creates no atoms" do
      warm_up = spawn(fn -> Process.sleep(:infinity) end)
      {:ok, _info} = Monitor.start_id_monitor(warm_up)
      send(Process.whereis(ProcessPort), :refresh_metrics)
      _ = :sys.get_state(ProcessPort)
      Monitor.stop_id_monitor(warm_up)

      atoms_before = :erlang.system_info(:atom_count)

      pids = for _ <- 1..25, do: spawn(fn -> Process.sleep(:infinity) end)
      ports = for _ <- 1..5, do: elem(:gen_tcp.listen(0, []), 1)

      for id <- pids ++ ports, do: {:ok, _info} = Monitor.start_id_monitor(id)
      send(Process.whereis(ProcessPort), :refresh_metrics)
      _ = :sys.get_state(ProcessPort)
      for id <- pids ++ ports, do: :ok = Monitor.stop_id_monitor(id)

      assert :erlang.system_info(:atom_count) == atoms_before

      Enum.each(pids, &Process.exit(&1, :kill))
      Enum.each(ports, &:gen_tcp.close/1)
    end

    test "attaches no telemetry handler" do
      test_pid = spawn(fn -> Process.sleep(:infinity) end)

      handlers_before = :telemetry.list_handlers([])
      {:ok, _info} = Monitor.start_id_monitor(test_pid)

      assert :telemetry.list_handlers([]) == handlers_before

      Process.exit(test_pid, :kill)
      Monitor.stop_id_monitor(test_pid)
    end

    test "pushes a process's memory under its metric on refresh" do
      test_pid = self()
      monitored = spawn(fn -> Process.sleep(:infinity) end)

      stub(ObserverWeb.TelemetryMock, :push_data, fn event ->
        send(test_pid, {:pushed, event})
        :ok
      end)

      {:ok, info} = Monitor.start_id_monitor(monitored)
      send(Process.whereis(ProcessPort), :refresh_metrics)

      assert_receive {:pushed, %{metrics: [metric], measurements: measurements, reporter: node}}

      assert node == Node.self()
      assert metric.name == info.metric
      assert metric.type == "summary"
      assert metric.unit == ""
      assert metric.info == ""
      assert metric.tags == %{}
      assert is_integer(metric.value) and metric.value > 0
      assert metric.value == measurements.total
      assert Map.has_key?(measurements, :heap_size)

      Process.exit(monitored, :kill)
      Monitor.stop_id_monitor(monitored)
    end

    test "pushes a port's memory under its metric on refresh" do
      test_pid = self()
      {:ok, port} = :gen_tcp.listen(0, [])

      stub(ObserverWeb.TelemetryMock, :push_data, fn event ->
        send(test_pid, {:pushed, event})
        :ok
      end)

      {:ok, info} = Monitor.start_id_monitor(port)
      send(Process.whereis(ProcessPort), :refresh_metrics)

      assert_receive {:pushed, %{metrics: [metric], measurements: %{total: total}}}

      assert metric.name == info.metric
      assert metric.value == total

      :gen_tcp.close(port)
      Monitor.stop_id_monitor(port)
    end

    test "pushes a gap when monitoring stops" do
      test_pid = self()
      monitored = spawn(fn -> Process.sleep(:infinity) end)

      {:ok, info} = Monitor.start_id_monitor(monitored)

      stub(ObserverWeb.TelemetryMock, :push_data, fn event ->
        send(test_pid, {:pushed, event})
        :ok
      end)

      Monitor.stop_id_monitor(monitored)

      assert_receive {:pushed, %{metrics: [metric], measurements: measurements}}

      assert metric.name == info.metric
      assert metric.value == nil
      assert measurements.total == nil

      Process.exit(monitored, :kill)
    end
  end
end
