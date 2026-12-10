defmodule ObserverWeb.PhxLvSocketTest do
  use ExUnit.Case, async: false

  import Mock
  import Mox

  alias Observer.Web.Mocks.RpcStubber
  alias ObserverWeb.Telemetry.Producer.PhxLvSocket

  setup :verify_on_exit!

  test "Check the phoenix liveview socket info is being published" do
    RpcStubber.defaults()

    with_mock :telemetry,
      execute: fn [:phoenix, :liveview, :socket, :"observer.web"],
                  %{
                    supervisors: _,
                    total: _,
                    connected: _
                  },
                  %{} ->
        :ok
      end,
      attach: fn _id, _event, _handler, _config ->
        :ok
      end do
      assert :ok == PhxLvSocket.process()
    end
  end

  describe "connected?/1" do
    test "counts a process that reached the LiveView mount" do
      pid = spawn_with_initial_call({MyAppWeb.PageLive, :mount, 3})

      assert PhxLvSocket.connected?(pid)
    end

    test "ignores a channel process still waiting for its join" do
      pid = spawn_with_initial_call({Phoenix.LiveView.Channel, :init, 1})

      refute PhxLvSocket.connected?(pid)
    end

    test "ignores a process without the dictionary entry" do
      pid = spawn_idle(fn -> :ok end)

      refute PhxLvSocket.connected?(pid)
    end

    test "ignores a dead process and a restarting child" do
      pid = spawn(fn -> :ok end)
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}

      refute PhxLvSocket.connected?(pid)
      refute PhxLvSocket.connected?(:restarting)
    end

    test "answers without waiting on a process that never handles system messages" do
      # A plain process never replies to :sys.get_state/2, so an answer here proves the
      # check does not go through the target's mailbox.
      pid = spawn_with_initial_call({MyAppWeb.PageLive, :mount, 3})

      assert PhxLvSocket.connected?(pid)
      assert {:message_queue_len, 0} = Process.info(pid, :message_queue_len)
    end
  end

  defp spawn_with_initial_call(initial_call) do
    spawn_idle(fn -> Process.put(:"$initial_call", initial_call) end)
  end

  defp spawn_idle(setup) do
    parent = self()

    pid =
      spawn(fn ->
        setup.()
        send(parent, {:ready, self()})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:ready, ^pid}
    on_exit(fn -> send(pid, :stop) end)
    pid
  end
end
