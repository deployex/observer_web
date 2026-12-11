defmodule Observer.Web.Api.Crashdump do
  @moduledoc """
  The crash dump resources of `Observer.Web.Api`: what the Crashdump page does, for a client
  that has no browser.

  A dump is read in two steps. `load/2` parses one of the files `list/0` returns, and
  `info/0`, `processes/1` and `process/2` then answer from the loaded dump. One dump is
  loaded at a time, on the node the API is mounted on, shared with the Crashdump page:
  loading another replaces it for everyone.

  The rules a request has to meet:

    * Loading needs the `:load_crashdump` access action, as on the dashboard. `:read_only`
      access is refused, and can still read a dump someone else loaded.
    * Only a path `list/0` returned is loaded, never a free path.
    * What a dumped process held - its internal state, dictionary, messages, last calls and
      stack - is only returned with `:inspect_state`. Without it `process/2` answers with what
      the process was and `state_hidden: true`.

  Every function returns `{status, payload}` for `Observer.Web.Api` to encode.
  """

  alias Observer.Web.Resolver
  alias ObserverWeb.Crashdump

  @default_timeout_seconds 30
  @max_timeout_seconds 120
  @poll_ms 100

  @default_limit 50
  @max_limit 1_000

  # The names `GET /processes` uses for a live node, mapped to the fields of a dumped process
  @sort_by %{"memory" => :memory, "reductions" => :reds, "message_queue_len" => :msg_q_len}

  @no_crashdump_dirs_hint "No crash dump directory is configured. Set " <>
                            "`config :observer_web, crashdump_dirs: [...]` on the node the API " <>
                            "is mounted on to list the dumps found there."

  @no_dump_loaded_hint "Load one of the dumps of GET /crashdump with POST /crashdump/load."

  @loading_hint "A dump is being loaded. POST /crashdump/load with the same path waits for " <>
                  "it, and GET /crashdump reports when it is loaded."

  @type response :: {pos_integer(), map()}

  @doc """
  The dumps found in the allowlisted directories, and the dump that is loaded, if any.
  """
  @spec list() :: response()
  def list do
    case Crashdump.list_dumps() do
      {:ok, dumps} ->
        {200, %{configured: true, dumps: dumps, loaded: loaded()}}

      {:error, :not_configured} ->
        {200, %{configured: false, dumps: [], loaded: loaded(), hint: @no_crashdump_dirs_hint}}
    end
  end

  @doc """
  Loads the dump at `path` and waits for the parser, at most `timeout_seconds`. Answers 200
  with the general information of the dump once it is loaded, and 202 when the parser is still
  at work by then: `list/0` reports when it is done, and so does calling this again with the
  same path, which waits for the load already under way instead of starting another.
  """
  @spec load(map(), Resolver.access()) :: response()
  def load(params, access) do
    timeout_seconds =
      bounded(params["timeout_seconds"], @default_timeout_seconds, @max_timeout_seconds)

    with :ok <- check_access(access),
         {:ok, path} <- fetch_path(params),
         :ok <- start(path) do
      await(path, System.monotonic_time(:millisecond) + :timer.seconds(timeout_seconds))
    end
  end

  @doc """
  General information about the loaded dump: why the node crashed, when, and how much it held.
  """
  @spec info() :: response()
  def info do
    with {:loaded, path} <- Crashdump.status(),
         {:ok, info} <- Crashdump.general_info() do
      {200, Map.put(info, :path, path)}
    else
      _not_loaded -> no_dump_loaded()
    end
  end

  @doc """
  The processes of the loaded dump, ranked by `sort_by` and bounded by `limit`. `search`
  keeps the ones whose name or pid contains it.
  """
  @spec processes(map()) :: response()
  def processes(params) do
    with {:loaded, path} <- Crashdump.status(),
         {:ok, processes} <- Crashdump.processes() do
      {name, field} = sort_by(params["sort_by"])
      search = search(params["search"])
      limit = bounded(params["limit"], @default_limit, @max_limit)

      rows =
        processes
        |> Enum.filter(&matches?(&1, search))
        |> Enum.sort_by(&(&1[field] || 0), :desc)

      {200,
       %{
         path: path,
         sort_by: name,
         total: length(processes),
         matched: length(rows),
         processes: rows |> Enum.take(limit) |> Enum.map(&summary/1)
       }}
    else
      _not_loaded -> no_dump_loaded()
    end
  end

  @doc """
  One process of the loaded dump, by a pid from `processes/1`. What the process held is left
  out without the `:inspect_state` access action.
  """
  @spec process(map(), Resolver.access()) :: response()
  def process(params, access) do
    with {:ok, pid} <- parse_pid(params["pid"]),
         {:loaded, _path} <- Crashdump.status(),
         {:ok, details} <- Crashdump.proc_details(pid) do
      inspect_state? = Resolver.can?(:inspect_state, access)

      details =
        if inspect_state?, do: details, else: Map.drop(details, Crashdump.state_fields())

      {200,
       details
       |> Map.reject(fn {_field, value} -> is_nil(value) end)
       |> Map.put(:state_hidden, not inspect_state?)}
    else
      {:error, :not_found} -> {404, %{error: "unknown process"}}
      {status, payload} when is_integer(status) -> {status, payload}
      _not_loaded -> no_dump_loaded()
    end
  end

  defp loaded(status \\ Crashdump.status()) do
    case status do
      :idle -> %{status: "idle"}
      {:loading, path, percent} -> %{status: "loading", path: path, percent: percent}
      {:loaded, path} -> %{status: "loaded", path: path}
    end
  end

  defp check_access(access) do
    if Resolver.can?(:load_crashdump, access) do
      :ok
    else
      {403,
       %{error: "forbidden", reason: "Loading a dump needs the :load_crashdump access action."}}
    end
  end

  defp fetch_path(%{"path" => path}) when is_binary(path) and path != "", do: {:ok, path}
  defp fetch_path(_params), do: {400, %{error: "missing path"}}

  defp start(path) do
    case Crashdump.load(path) do
      :ok ->
        :ok

      {:error, reason} when reason in [:unknown_dump, :not_configured] ->
        {404, %{error: "unknown dump", reason: "The path is not one GET /crashdump lists."}}

      {:error, :load_in_progress} ->
        join(path)

      {:error, :crashdump_viewer_unavailable} ->
        {501,
         %{
           error: "parser unavailable",
           reason: "The :observer application is not part of the release of this node."
         }}

      # coveralls-ignore-start
      {:error, reason} ->
        {409, %{error: "could not load the dump", reason: inspect(reason)}}
        # coveralls-ignore-stop
    end
  end

  # A second request for the dump that is being loaded waits for that load: it is how a
  # client that was answered 202 keeps waiting. Any other path has to wait its turn.
  defp join(path) do
    case Crashdump.status() do
      {:loading, ^path, _percent} ->
        :ok

      _other ->
        {409, %{error: "load in progress", reason: "Another dump is being loaded."}}
    end
  end

  defp await(path, deadline) do
    case Crashdump.status() do
      {:loaded, ^path} ->
        # Another request may have started a load since the status was read
        case info() do
          {200, info} -> {200, Map.put(info, :status, "loaded")}
          _replaced -> not_finished()
        end

      {:loading, ^path, percent} ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(@poll_ms)
          await(path, deadline)
        else
          {202,
           %{
             status: "loading",
             path: path,
             percent: percent,
             hint:
               "The parser is still at work. POST /crashdump/load with the same path " <>
                 "keeps waiting, and GET /crashdump reports when the dump is loaded."
           }}
        end

      # The parser gave up, or someone loaded another dump meanwhile
      _other ->
        not_finished()
    end
  end

  defp not_finished do
    {422, %{error: "could not load the dump", reason: "The parser did not finish reading it."}}
  end

  # A dump that is still being parsed cannot be read either: the hint says to wait for it
  # rather than to load one.
  defp no_dump_loaded do
    case Crashdump.status() do
      {:loading, _path, _percent} = status ->
        {409, %{error: "no dump loaded", loaded: loaded(status), hint: @loading_hint}}

      _other ->
        {409, %{error: "no dump loaded", hint: @no_dump_loaded_hint}}
    end
  end

  defp sort_by(value) do
    case Map.fetch(@sort_by, value) do
      {:ok, field} -> {value, field}
      :error -> {"memory", :memory}
    end
  end

  # Plug decodes a nested parameter (`search[a]=b`) into a map or a list: only text counts
  defp search(value) when is_binary(value), do: String.downcase(value)
  defp search(_absent), do: ""

  # A JSON body carries a number, the query string its text. Anything else is the default.
  defp bounded(value, _default, max) when is_integer(value) and value > 0, do: min(value, max)

  defp bounded(value, default, max) when is_binary(value) do
    case Integer.parse(value) do
      {integer, ""} when integer > 0 -> min(integer, max)
      _invalid -> default
    end
  end

  defp bounded(_value, default, _max), do: default

  defp matches?(_process, ""), do: true

  defp matches?(process, search),
    do: String.contains?(String.downcase("#{process.name} #{process.pid}"), search)

  defp summary(process) do
    %{
      pid: process.pid,
      name: process.name,
      state: process.state,
      current_function: process.current_func,
      message_queue_len: process.msg_q_len,
      reductions: process.reds,
      memory: process.memory,
      stack_heap: process.stack_heap
    }
  end

  # The parser looks a process up by the text of its pid, "<0.42.0>"
  defp parse_pid(value) when is_binary(value) do
    case Regex.run(~r/\A(?:#PID)?<?(\d+\.\d+\.\d+)>?\z/, value) do
      [_all, numbers] -> {:ok, "<#{numbers}>"}
      nil -> {400, %{error: "invalid pid"}}
    end
  end

  defp parse_pid(_missing), do: {400, %{error: "missing pid"}}
end
