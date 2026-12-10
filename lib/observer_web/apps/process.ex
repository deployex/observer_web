defmodule ObserverWeb.Apps.Process do
  @moduledoc """
  Retrieve process links and information

  ## References:
   * https://github.com/shinyscorpion/wobserver
  """

  alias ObserverWeb.Apps.Helper
  alias ObserverWeb.ProcessLabel
  alias ObserverWeb.Rpc

  @default_get_state_timeout 100

  @type t :: %__MODULE__{
          pid: pid(),
          registered_name: atom() | nil,
          label: String.t() | nil,
          priority: :low | :normal | :high | :max,
          trap_exit: boolean(),
          message_queue_len: non_neg_integer(),
          error_handler: module() | :none,
          relations: %{
            group_leader: pid() | nil,
            ancestors: [pid()],
            links: [pid()] | nil,
            monitored_by: [pid()] | nil,
            monitors: [pid() | {module(), term()}] | nil
          },
          memory: %{
            total: non_neg_integer(),
            stack_and_heap: non_neg_integer(),
            heap_size: non_neg_integer(),
            stack_size: non_neg_integer(),
            gc_min_heap_size: non_neg_integer(),
            gc_full_sweep_after: non_neg_integer()
          },
          meta: %{
            init: String.t(),
            current: String.t(),
            status: :running | :waiting | :exiting | :garbage_collecting | :suspended | :runnable,
            class: :supervisor | :application | :unknown | atom()
          },
          state: String.t() | nil,
          dictionary: keyword() | nil,
          phx_lv_socket: Phoenix.LiveView.Socket.t() | nil
        }

  defstruct [
    :pid,
    :registered_name,
    :label,
    :priority,
    :trap_exit,
    :message_queue_len,
    :error_handler,
    :relations,
    :memory,
    :meta,
    :state,
    :dictionary,
    :phx_lv_socket
  ]

  @process_full [
    :registered_name,
    :priority,
    :trap_exit,
    :initial_call,
    :current_function,
    :message_queue_len,
    :error_handler,
    :group_leader,
    :links,
    :memory,
    :total_heap_size,
    :heap_size,
    :stack_size,
    :min_heap_size,
    :garbage_collection,
    :status,
    :dictionary,
    :monitored_by,
    :monitors
  ]

  @process_memory [
    :memory,
    :total_heap_size,
    :heap_size,
    :stack_size,
    :garbage_collection
  ]

  @doc """
  Creates a complete overview of process stats based on the given `pid`.

  ## Options

    * `:inspect_state?` - whether to read what the process holds: its state, its process
      dictionary and, for a LiveView, its socket. Defaults to `true`. When `false` the state is
      never requested with `:sys.get_state/2` and `state`, `dictionary` and `phx_lv_socket`
      come back as `nil`, so the process can be shown to a user who may not see its data
      (see the `:inspect_state` action in `Observer.Web.Resolver`).
  """
  @spec info(pid :: pid(), timeout :: non_neg_integer(), opts :: keyword()) ::
          :undefined | ObserverWeb.Apps.Process.t()
  def info(pid, timeout \\ @default_get_state_timeout, opts \\ []) do
    inspect_state? = Keyword.get(opts, :inspect_state?, true)

    process_info(pid, @process_full, &structure_full(&1, &2, &3, inspect_state?), timeout)
  end

  @doc """
  Reads only the memory figures of `pid`, the same map `info/3` returns under `:memory`.

  It asks for nothing else - no state, no dictionary, no `:sys` call into the process - so it
  is the one to use from a poller.
  """
  @spec memory(pid :: pid()) :: :undefined | map()
  def memory(pid) do
    case Rpc.pinfo(pid, @process_memory) do
      :undefined -> :undefined
      data -> structure_memory(data)
    end
  end

  @spec state(pid :: pid(), timeout :: non_neg_integer()) :: {:ok, any()} | {:error, String.t()}
  def state(pid, timeout \\ @default_get_state_timeout) do
    if pid != self() do
      try do
        state = :sys.get_state(pid, timeout)
        {:ok, state}
      catch
        _, reason ->
          {:error,
           "Could not retrieve the state for pid: #{inspect(pid)} reason: #{inspect(reason)}"}
      end
    else
      {:error,
       "The requester’s PID is identical to the target PID, so the state cannot be requested."}
    end
  end

  ### ==========================================================================
  ### Private functions
  ### ==========================================================================
  defp process_info(pid, information, structurer, timeout) do
    case Rpc.pinfo(pid, information) do
      :undefined -> :undefined
      data -> structurer.(data, pid, timeout)
    end
  end

  defp process_status_module(pid) do
    {:status, ^pid, {:module, class}, _} = :sys.get_status(pid, 100)
    class
  catch
    # coveralls-ignore-start
    _, _ ->
      :unknown
      # coveralls-ignore-stop
  end

  defp initial_call(data) do
    dictionary_init =
      data
      |> Keyword.get(:dictionary, [])
      |> Keyword.get(:"$initial_call", nil)

    case dictionary_init do
      nil ->
        Keyword.get(data, :initial_call, nil)

      call ->
        call
    end
  end

  # Structurers

  defp structure_full(data, pid, timeout, inspect_state?) do
    dictionary = Keyword.get(data, :dictionary)

    meta = structure_meta(data, pid)

    {state, phx_lv_socket} = structure_state(pid, meta, timeout, inspect_state?)

    %__MODULE__{
      pid: pid,
      registered_name: Keyword.get(data, :registered_name, nil),
      # `:dictionary` is already part of @process_full, so the label costs no extra round trip.
      label: ProcessLabel.from_dictionary(dictionary),
      priority: Keyword.get(data, :priority, :normal),
      trap_exit: Keyword.get(data, :trap_exit, false),
      message_queue_len: Keyword.get(data, :message_queue_len, 0),
      error_handler: Keyword.get(data, :error_handler, :none),
      relations: %{
        group_leader: Keyword.get(data, :group_leader, nil),
        ancestors: Keyword.get(dictionary, :"$ancestors", []),
        links: Keyword.get(data, :links, nil),
        monitored_by: Keyword.get(data, :monitored_by, nil),
        monitors: Keyword.get(data, :monitors, nil)
      },
      memory: structure_memory(data),
      meta: meta,
      state: state,
      # The dictionary is still read above (label, ancestors and initial call come from it),
      # but it is only handed back when its contents may be shown.
      dictionary: if(inspect_state?, do: dictionary),
      phx_lv_socket: phx_lv_socket
    }
  end

  defp structure_state(_pid, _meta, _timeout, false), do: {nil, nil}

  defp structure_state(pid, %{class: class}, _timeout, true)
       when class in [:unknown, :application] do
    {"Could not retrieve the state for pid: #{inspect(pid)}. Reason: state is not available - see Overview class for more information",
     nil}
  end

  defp structure_state(pid, _meta, timeout, true) do
    case state(pid, timeout) do
      {:ok, %{socket: %Phoenix.LiveView.Socket{}} = state} ->
        new_state = %{state | socket: "Phoenix.LiveView.Socket", components: "hidden"}
        {to_string(:io_lib.format("~tp", [new_state])), state.socket}

      {:ok, state} ->
        {to_string(:io_lib.format("~tp", [state])), nil}

      {:error, reason} ->
        {reason, nil}
    end
  end

  defp structure_memory(data) do
    gc = Keyword.get(data, :garbage_collection, [])

    %{
      total: Keyword.get(data, :memory, 0),
      stack_and_heap: Keyword.get(data, :total_heap_size, 0),
      heap_size: Keyword.get(data, :heap_size, 0),
      stack_size: Keyword.get(data, :stack_size, 0),
      gc_min_heap_size: Keyword.get(gc, :min_heap_size, 0),
      gc_full_sweep_after: Keyword.get(gc, :fullsweep_after, 0)
    }
  end

  defp structure_meta(data, pid) do
    init = initial_call(data)

    class =
      case init do
        {:supervisor, _, _} -> :supervisor
        {:application_master, _, _} -> :application
        _ -> process_status_module(pid)
      end

    %{
      init: Helper.format_function(init),
      current: Helper.format_function(Keyword.get(data, :current_function)),
      status: Keyword.get(data, :status),
      class: class
    }
  end
end
