defmodule ObserverWeb.Apps.ProcessTest do
  use ExUnit.Case, async: false

  import Mox

  alias Observer.Web.Mocks.RpcStubber
  alias ObserverWeb.Apps.Process, as: AppsPort

  setup :verify_on_exit!

  test "info/1" do
    RpcStubber.defaults()

    kernel_pid = :application_controller.get_master(:kernel)

    assert %{error_handler: :error_handler, memory: _, relations: %{links: [head, tail]}} =
             AppsPort.info(kernel_pid)

    assert %{error_handler: :error_handler, memory: _, relations: _} = AppsPort.info(head)
    assert %{error_handler: :error_handler, memory: _, relations: _} = AppsPort.info(tail)
    invalid_pid = "<0.11111.0>" |> String.to_charlist() |> :erlang.list_to_pid()
    assert :undefined = AppsPort.info(invalid_pid)
    process = Process.whereis(Elixir.ObserverWeb.Application)

    assert %{error_handler: :error_handler, memory: _, relations: _} =
             AppsPort.info(process)
  end

  describe "info/3 with inspect_state?" do
    setup do
      RpcStubber.defaults()

      {:ok, agent} = Agent.start_link(fn -> "process-test-secret-state" end)

      Agent.update(agent, fn state ->
        Process.put(:secret_key, "process-test-secret-dict")
        state
      end)

      %{agent: agent}
    end

    test "returns the state and dictionary by default", %{agent: agent} do
      info = AppsPort.info(agent)

      assert info.state =~ "process-test-secret-state"
      assert info.dictionary[:secret_key] == "process-test-secret-dict"
    end

    test "returns neither state nor dictionary when disabled", %{agent: agent} do
      info = AppsPort.info(agent, 100, inspect_state?: false)

      assert info.state == nil
      assert info.dictionary == nil
      assert info.phx_lv_socket == nil
      refute inspect(info) =~ "process-test-secret"

      # What the process is (rather than what it holds) is still reported.
      assert info.pid == agent
      assert info.memory.total > 0
      assert info.relations.ancestors != []
    end

    test "does not ask the process for its state when disabled" do
      # A process that never answers system messages would make :sys.get_state/2 run into its
      # timeout; with a long timeout, a prompt answer shows the state was never requested.
      pid = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> Process.exit(pid, :kill) end)

      {micros, info} = :timer.tc(fn -> AppsPort.info(pid, 5_000, inspect_state?: false) end)

      assert info.state == nil
      assert micros < 2_000_000
    end
  end

  describe "memory/1" do
    test "returns the same memory figures as info/1" do
      RpcStubber.defaults()

      {:ok, agent} = Agent.start_link(fn -> :ok end)

      assert %{
               total: total,
               stack_and_heap: _,
               heap_size: _,
               stack_size: _,
               gc_min_heap_size: _,
               gc_full_sweep_after: _
             } = AppsPort.memory(agent)

      assert total > 0
      assert Map.keys(AppsPort.memory(agent)) == Map.keys(AppsPort.info(agent).memory)
    end

    test "returns :undefined for a dead process" do
      RpcStubber.defaults()

      invalid_pid = "<0.11111.0>" |> String.to_charlist() |> :erlang.list_to_pid()

      assert :undefined = AppsPort.memory(invalid_pid)
    end

    test "only asks for memory items" do
      test_pid = self()

      stub(ObserverWeb.RpcMock, :pinfo, fn pid, information ->
        send(test_pid, {:pinfo_items, information})
        :rpc.pinfo(pid, information)
      end)

      AppsPort.memory(self())

      assert_receive {:pinfo_items, items}
      refute :dictionary in items
      assert :memory in items
    end
  end
end
