defmodule Observer.Web.Api.Trace do
  @moduledoc """
  The tracing resources of `Observer.Web.Api`: the only part of the JSON API that changes the
  observed system instead of reading it.

  A trace is one blocking request. `run/3` starts an `ObserverWeb.Tracer` session, waits in the
  request process until the session reaches its message limit or its timeout, and answers with
  the result, so there is no session to poll or to forget about. The tracer holds a single
  session at a time, shared with the Tracing and Profiling pages, and stops it when the
  requesting process dies.

  The rules a request has to meet:

    * The `:start_trace` access action, as on the dashboard. `:read_only` access is refused.
    * The `display` tool returns call arguments and return values, which is the data a process
      holds, so it also needs `:inspect_state`. `count` and `duration` trace with the `:arity`
      flag and never see an argument.
    * `module` and `function` must name a function loaded on the node. They are matched against
      what the node reports, never turned into atoms.
    * `max_messages` and `timeout_seconds` are capped here, below the limits of
      `ObserverWeb.Tracer` itself, because an HTTP client waits for the answer.

  Every function returns `{status, payload}` for `Observer.Web.Api` to encode.
  """

  alias Observer.Web.Resolver
  alias ObserverWeb.Rpc
  alias ObserverWeb.Tracer

  @tools %{"count" => :count, "duration" => :duration, "display" => :display}
  @default_tool :count

  # Only one match spec per session: the tracer runs the first clause that matches, so a second
  # one would never apply. `process_dump` is left out, its output is a whole process dump.
  @match_specs ~w(return_trace exception_trace caller)

  # `display` answers with one entry per message, the other tools with an aggregate.
  @message_limits %{
    display: %{default: 5, max: 50},
    count: %{default: 100, max: 1_000},
    duration: %{default: 100, max: 1_000}
  }

  @default_timeout_seconds 10
  @max_timeout_seconds 60

  # How long past the session timeout the request waits for the tracer's own timeout message
  # before stopping the session itself.
  @grace_ms 2_000

  @max_content_length 4_096

  @rpc_timeout 5_000

  @type response :: {pos_integer(), map()}

  @doc """
  Whether a session is running, and what a `run/3` request may ask for.
  """
  @spec status() :: response()
  def status do
    {200,
     %{
       status: Tracer.state().status,
       tools: @tools |> Map.keys() |> Enum.sort(),
       match_specs: @match_specs,
       limits: %{
         max_messages: @message_limits,
         timeout_seconds: %{default: @default_timeout_seconds, max: @max_timeout_seconds}
       }
     }}
  end

  @doc """
  The functions of one module loaded on `node`, as `name/arity` strings.
  """
  @spec functions(node(), map()) :: response()
  def functions(node, params) do
    with {:ok, module} <- resolve_module(node, params["module"]) do
      names = node |> Tracer.get_module_functions_info(module) |> Map.fetch!(:functions)

      {200,
       %{
         node: to_string(node),
         module: inspect(module),
         functions: names |> Map.keys() |> Enum.sort()
       }}
    end
  end

  @doc """
  Traces one function on `node` and answers when the session ends.
  """
  @spec run(node(), map(), Resolver.access()) :: response()
  def run(node, params, access) do
    with :ok <- authorize(access),
         {:ok, tool} <- parse_tool(params["tool"]),
         :ok <- authorize_tool(tool, access),
         {:ok, match_spec} <- parse_match_spec(tool, params["match_spec"]),
         {:ok, arity} <- parse_arity(params["arity"]),
         {:ok, module} <- resolve_module(node, params["module"]),
         {:ok, functions} <- resolve_functions(node, module, params["function"], arity) do
      limits = Map.fetch!(@message_limits, tool)

      session = %{
        node: node,
        module: module,
        function: params["function"],
        arity: arity,
        tool: tool,
        match_spec: match_spec,
        max_messages: bounded(params["max_messages"], limits.default, limits.max),
        timeout_seconds:
          bounded(params["timeout_seconds"], @default_timeout_seconds, @max_timeout_seconds)
      }

      start(session, functions)
    end
  end

  ### ==========================================================================
  ### Session
  ### ==========================================================================

  defp start(session, functions) do
    functions =
      Enum.map(functions, fn %{name: name, arity: arity} ->
        %{
          node: session.node,
          module: session.module,
          function: name,
          arity: arity,
          match_spec: session.match_spec
        }
      end)

    timeout_ms = session.timeout_seconds * 1_000

    attrs = %{
      max_messages: session.max_messages,
      session_timeout_ms: timeout_ms,
      tool: session.tool
    }

    case Tracer.start_trace(functions, attrs) do
      {:ok, %{session_id: session_id}} ->
        deadline = System.monotonic_time(:millisecond) + timeout_ms + @grace_ms
        {ended_by, collected} = collect(session_id, deadline, %{messages: [], report: nil})

        {200,
         session
         |> describe()
         |> Map.put(:ended_by, ended_by)
         |> Map.merge(encode(session.tool, collected))}

      {:error, :already_started} ->
        {409,
         %{
           error: "trace already running",
           reason:
             "The tracer holds one session at a time, shared with the Tracing and " <>
               "Profiling pages. Try again once it ends."
         }}
    end
  end

  # Everything the tracer sends for this session lands in the request process's mailbox, and is
  # matched on the session id so nothing else in there is touched.
  defp collect(session_id, deadline, acc) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:new_trace_message, ^session_id, node, index, type, content} ->
        message = %{node: to_string(node), index: index, type: type, content: truncate(content)}
        collect(session_id, deadline, %{acc | messages: [message | acc.messages]})

      {:tool_report, ^session_id, report} ->
        collect(session_id, deadline, %{acc | report: report})

      {:stop_tracing, ^session_id} ->
        {"max_messages", drain(session_id, acc)}

      {:trace_session_timeout, ^session_id} ->
        {"timeout", drain(session_id, acc)}
    after
      remaining ->
        # coveralls-ignore-start
        Tracer.stop_trace(session_id)
        {"timeout", drain(session_id, acc)}
        # coveralls-ignore-stop
    end
  end

  # The session is over: take what is already in the mailbox and leave nothing of it behind
  # for the web server's own receive loop.
  defp drain(session_id, acc) do
    receive do
      {:new_trace_message, ^session_id, node, index, type, content} ->
        message = %{node: to_string(node), index: index, type: type, content: truncate(content)}
        drain(session_id, %{acc | messages: [message | acc.messages]})

      {:tool_report, ^session_id, report} ->
        drain(session_id, %{acc | report: report})

      {tag, ^session_id} when tag in [:stop_tracing, :trace_session_timeout] ->
        drain(session_id, acc)
    after
      0 -> acc
    end
  end

  ### ==========================================================================
  ### Encoding
  ### ==========================================================================

  defp describe(session) do
    %{
      node: to_string(session.node),
      module: inspect(session.module),
      function: session.function,
      arity: if(session.arity == :any, do: nil, else: session.arity),
      tool: session.tool,
      max_messages: session.max_messages,
      timeout_seconds: session.timeout_seconds
    }
  end

  defp encode(:display, %{messages: messages}) do
    %{message_count: length(messages), messages: Enum.reverse(messages)}
  end

  defp encode(:count, %{report: report}) do
    counts =
      Enum.map(report || [], fn {{node, module, function, arity, _message}, count} ->
        %{node: to_string(node), function: mfa(module, function, arity), count: count}
      end)

    %{calls: counts |> Enum.map(& &1.count) |> Enum.sum(), counts: counts}
  end

  # Without an aggregation mode the duration tool reports one sample per finished call.
  defp encode(:duration, %{report: report}) do
    durations =
      (report || [])
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map(fn {{node, module, function, arity, _message}, samples} ->
        total = Enum.sum(samples)

        %{
          node: to_string(node),
          function: mfa(module, function, arity),
          calls: length(samples),
          min_us: Enum.min(samples),
          max_us: Enum.max(samples),
          avg_us: round(total / length(samples)),
          total_us: total
        }
      end)
      |> Enum.sort_by(& &1.total_us, :desc)

    %{calls: durations |> Enum.map(& &1.calls) |> Enum.sum(), durations: durations}
  end

  defp mfa(module, function, arity), do: "#{inspect(module)}.#{function}/#{arity}"

  defp truncate(content) do
    if String.length(content) > @max_content_length do
      String.slice(content, 0, @max_content_length) <> "... (truncated)"
    else
      content
    end
  end

  ### ==========================================================================
  ### Validation
  ### ==========================================================================

  defp authorize(access) do
    if Resolver.can?(:start_trace, access) do
      :ok
    else
      {403, %{error: "forbidden", reason: "Tracing needs the :start_trace access action."}}
    end
  end

  defp authorize_tool(:display, access) do
    if Resolver.can?(:inspect_state, access) do
      :ok
    else
      {403,
       %{
         error: "forbidden",
         reason:
           "The display tool returns call arguments and return values, which needs the " <>
             ":inspect_state access action. The count and duration tools do not."
       }}
    end
  end

  defp authorize_tool(_aggregating_tool, _access), do: :ok

  defp parse_tool(nil), do: {:ok, @default_tool}

  defp parse_tool(value) do
    case Map.fetch(@tools, value) do
      {:ok, tool} -> {:ok, tool}
      :error -> {400, %{error: "invalid tool"}}
    end
  end

  defp parse_match_spec(_tool, nil), do: {:ok, []}
  defp parse_match_spec(:display, value) when value in @match_specs, do: {:ok, [value]}
  defp parse_match_spec(_tool, _value), do: {400, %{error: "invalid match_spec"}}

  defp parse_arity(nil), do: {:ok, :any}
  defp parse_arity(arity) when is_integer(arity) and arity >= 0, do: {:ok, arity}

  defp parse_arity(value) when is_binary(value) do
    case Integer.parse(value) do
      {arity, ""} when arity >= 0 -> {:ok, arity}
      _invalid -> {400, %{error: "invalid arity"}}
    end
  end

  defp parse_arity(_value), do: {400, %{error: "invalid arity"}}

  # `ObserverWeb.Common`, `Elixir.ObserverWeb.Common`, `:lists` and `lists` are all accepted.
  # The value is compared with the modules the node has loaded and never creates an atom.
  defp resolve_module(node, value) when is_binary(value) do
    loaded = Tracer.get_modules(node)

    case Enum.find(loaded, &(value in [inspect(&1), Atom.to_string(&1)])) do
      nil -> load_module(node, value)
      module -> {:ok, module}
    end
  end

  defp resolve_module(_node, _missing), do: {400, %{error: "missing module"}}

  # A node running in interactive mode (development) loads a module on its first call, so a
  # module nobody called yet is missing from the list above. If its name is already an atom,
  # ask the node to load it; a name that was never an atom is not a module anywhere.
  defp load_module(node, value) do
    candidates = [value, "Elixir." <> value, String.trim_leading(value, ":")]

    loaded =
      Enum.find_value(candidates, fn name ->
        with {:ok, module} <- existing_atom(name),
             {:module, ^module} <- Rpc.call(node, :code, :ensure_loaded, [module], @rpc_timeout) do
          module
        else
          _not_a_module -> nil
        end
      end)

    case loaded do
      nil -> {404, %{error: "unknown module"}}
      module -> {:ok, module}
    end
  end

  defp existing_atom(name) do
    {:ok, String.to_existing_atom(name)}
  rescue
    ArgumentError -> :error
  end

  defp resolve_functions(node, module, function, arity) when is_binary(function) do
    functions =
      node
      |> Tracer.get_module_functions_info(module)
      |> Map.fetch!(:functions)
      |> Map.values()
      |> Enum.filter(fn %{name: name, arity: function_arity} ->
        Atom.to_string(name) == function and arity in [:any, function_arity]
      end)

    case functions do
      [] -> {404, %{error: "unknown function"}}
      functions -> {:ok, functions}
    end
  end

  defp resolve_functions(_node, _module, _missing, _arity),
    do: {400, %{error: "missing function"}}

  defp bounded(value, _default, max) when is_integer(value) and value > 0, do: min(value, max)

  defp bounded(value, default, max) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} when int > 0 -> min(int, max)
      _invalid -> default
    end
  end

  defp bounded(_value, default, _max), do: default
end
