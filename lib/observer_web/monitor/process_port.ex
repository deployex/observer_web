defmodule ObserverWeb.Monitor.ProcessPort do
  @moduledoc """
  Publishes the memory of the processes and ports a user chose to monitor, once per poll
  interval, under a metric named after the identifier (`vm.process.memory.pid_0_123_0.total`).

  The samples go straight to `ObserverWeb.Telemetry.push_data/1` rather than through a
  `:telemetry` event per identifier. Event names have to be atoms, so an event per pid or port
  would add an atom to the VM - which never frees them - for every identifier ever monitored.
  """

  use GenServer

  alias ObserverWeb.Apps
  alias ObserverWeb.Telemetry
  alias ObserverWeb.Telemetry.Consumer

  @default_poll_interval 1_000

  @type t :: %__MODULE__{
          id: String.t(),
          metric: String.t()
        }

  defstruct [:id, :metric]

  ### ==========================================================================
  ### Callback functions
  ### ==========================================================================

  @spec start_link(any()) :: :ignore | {:error, any()} | {:ok, pid()}
  def start_link(args) do
    GenServer.start_link(__MODULE__, args, name: __MODULE__)
  end

  @impl true
  def init(_args) do
    poll_interval =
      Application.get_env(:observer_web, :beam_vm_process_port_poller_interval_ms) ||
        @default_poll_interval

    :timer.send_interval(poll_interval, :refresh_metrics)

    {:ok, %{}}
  end

  @impl true
  def handle_call({:id_info, pid_or_port}, _from, monitored_ids) do
    case monitored_ids[pid_or_port] do
      nil ->
        {:reply, {:error, :not_found}, monitored_ids}

      info ->
        {:reply, {:ok, info}, monitored_ids}
    end
  end

  def handle_call({:attach_id, pid_or_port}, _from, monitored_ids) do
    case monitored_ids[pid_or_port] do
      nil ->
        id_info = id_to_struct(pid_or_port)

        {:reply, {:ok, id_info}, Map.put(monitored_ids, pid_or_port, id_info)}

      info ->
        # Already in the list of monitored ids
        {:reply, {:ok, info}, monitored_ids}
    end
  end

  def handle_call({:detach_id, pid_or_port}, _from, monitored_ids) do
    case monitored_ids[pid_or_port] do
      nil ->
        {:reply, :ok, monitored_ids}

      info ->
        # Add a gap in the chart to indicate that data sending was disabled
        publish(info, empty_memory_data(pid_or_port))

        {:reply, :ok, Map.drop(monitored_ids, [pid_or_port])}
    end
  end

  @impl true
  def handle_info(:refresh_metrics, monitored_ids) do
    updated_monitored_ids =
      Enum.reduce(monitored_ids, %{}, fn
        {pid, process_info}, acc when is_pid(pid) ->
          # Only the memory figures are published, so skip the state and dictionary a full
          # Apps.Process.info/1 would read from the process on every refresh.
          case Apps.Process.memory(pid) do
            %{} = memory ->
              publish(process_info, Map.merge(empty_memory_data(pid), memory))

              Map.put(acc, pid, process_info)

            :undefined ->
              # NOTE: The process is either dead or not available (remove)
              acc
          end

        {port, port_info}, acc when is_port(port) ->
          case Apps.Port.info(port) do
            %Apps.Port{memory: memory} ->
              publish(port_info, %{total: memory})

              Map.put(acc, port, port_info)

            :undefined ->
              # NOTE: The port is either dead or not available (remove)
              acc
          end
      end)

    {:noreply, updated_monitored_ids}
  end

  ### ==========================================================================
  ### Public APIs
  ### ==========================================================================

  @spec start_id_monitor(pid_or_port :: pid() | port()) ::
          {:ok, __MODULE__.t()} | {:error, :rescued}
  def start_id_monitor(pid_or_port) do
    target_node = node(pid_or_port)

    try do
      GenServer.call({__MODULE__, target_node}, {:attach_id, pid_or_port})
    catch
      _, _ ->
        {:error, :rescued}
    end
  end

  @spec stop_id_monitor(pid_or_port :: pid() | port()) :: :ok
  def stop_id_monitor(pid_or_port) do
    target_node = node(pid_or_port)

    try do
      GenServer.call({__MODULE__, target_node}, {:detach_id, pid_or_port})
    catch
      _, _ ->
        :ok
    end
  end

  @spec id_info(pid_or_port :: pid() | port()) :: {:ok, map} | {:error, :not_found | :rescued}
  def id_info(pid_or_port) do
    target_node = node(pid_or_port)

    try do
      GenServer.call({__MODULE__, target_node}, {:id_info, pid_or_port})
    catch
      _, _ ->
        {:error, :rescued}
    end
  end

  ### ==========================================================================
  ### Private Functions
  ### ==========================================================================
  defp empty_memory_data(pid) when is_pid(pid) do
    %{
      total: nil,
      stack_and_heap: nil,
      heap_size: nil,
      stack_size: nil,
      gc_min_heap_size: nil,
      gc_full_sweep_after: nil
    }
  end

  defp empty_memory_data(port) when is_port(port), do: %{total: nil}

  # Shaped exactly like what `Consumer.handle_event/4` builds for a `summary` of the `total`
  # measurement, so storage and the charts see no difference.
  defp publish(%__MODULE__{metric: metric}, measurements) do
    total = measurements[:total]

    Telemetry.push_data(%{
      metrics: [
        %Consumer{
          name: metric,
          type: "summary",
          value: total,
          unit: "",
          info: info(total),
          tags: %{}
        }
      ],
      measurements: measurements,
      reporter: Node.self()
    })
  end

  defp info(value) when is_number(value), do: ""
  defp info(_gap), do: " (WARNING! measurement should be a number)"

  defp id_to_struct(pid) when is_pid(pid) do
    id = "pid_" <> sanitize(pid, "#PID<")

    %__MODULE__{id: id, metric: "vm.process.memory.#{id}.total"}
  end

  defp id_to_struct(port) when is_port(port) do
    id = "port_" <> sanitize(port, "#Port<")

    %__MODULE__{id: id, metric: "vm.port.memory.#{id}.total"}
  end

  defp sanitize(pid_or_port, prefix) do
    pid_or_port
    |> inspect()
    |> String.replace_prefix(prefix, "")
    |> String.replace_suffix(">", "")
    |> String.replace(".", "_")
  end
end
