defmodule Jeff.Transport do
  @moduledoc false

  use Connection
  alias Circuits.UART
  require Logger

  @type opts :: [Circuits.UART.uart_option()]

  @type t() :: [
          opts: opts(),
          port: binary(),
          uart: pid()
        ]

  defstruct opts: [], port: nil, uart: nil

  @default_opts [active: false, speed: 9600, framing: Jeff.Framing]
  @helper_stop_timeout 1_000

  @spec start_link(binary(), opts()) :: GenServer.on_start()
  def start_link(port, opts \\ []) do
    Connection.start_link(__MODULE__, {port, opts})
  end

  @spec send(GenServer.server(), binary()) :: :ok | {:error, term()}
  def send(conn, data), do: Connection.call(conn, {:send, data})

  @spec recv(GenServer.server(), non_neg_integer()) :: {:ok, binary()} | {:error, term()}
  def recv(conn, timeout) do
    Connection.call(conn, {:recv, timeout})
  end

  @spec close(GenServer.server()) :: {:close, GenServer.from()}
  def close(conn), do: Connection.call(conn, :close)

  @impl Connection
  def init({port, opts}) do
    # Trap exits so `terminate/2` runs, and stops the UART and Tracer, when the
    # parent (the process that start_linked us, e.g. Jeff.ACU) exits. The
    # gen_server loop handles the parent's exit signal itself and calls
    # `terminate/2` directly, so it never reaches `handle_info/2`.
    Process.flag(:trap_exit, true)

    {:ok, uart} = UART.start_link()

    tracer_opts =
      Application.get_env(:jeff, :tracer, [])
      |> Keyword.merge(opts[:tracer] || [])

    {:ok, tracer} = Jeff.Tracer.start_link(tracer_opts)
    trace? = tracer_opts[:enabled]

    opts =
      Keyword.merge(@default_opts, opts)
      |> Keyword.put_new(:framing, {Jeff.Framing, trace: trace?, tracer: tracer})

    s = %{port: port, opts: opts, trace?: trace?, tracer: tracer, uart: uart}

    {:connect, :init, s}
  end

  @impl Connection
  def connect(_, %{opts: opts, port: port, uart: uart} = s) do
    case uart_call(s, fn -> UART.open(uart, port, opts) end) do
      {:ok, :ok} ->
        {:ok, s}

      {:ok, {:error, reason}} when reason in [:enoent, :eagain] ->
        {:stop, describe_connect_error(reason, port, uart), s}

      {:ok, {:error, reason}} ->
        log_connect_error(reason, port, uart)
        {:backoff, 1000, s}

      {:stop, _reason, _s} = stop ->
        stop
    end
  end

  @impl Connection
  def disconnect(info, %{uart: uart} = s) do
    result =
      with {:ok, _} <- uart_call(s, fn -> UART.drain(uart) end) do
        uart_call(s, fn -> UART.close(uart) end)
      end

    case {info, result} do
      {{:close, from}, _} ->
        # Stop the linked helpers before replying, so they are gone by the
        # time `close/1` returns. A `:normal` exit would not take them down
        # through the links. A UART that is already dead does not matter here.
        s = stop_helpers(s)
        Connection.reply(from, :ok)
        {:stop, :normal, s}

      # The UART died, so there is nothing to reconnect with
      {_, {:stop, _reason, _s} = stop} ->
        stop

      # Keep the (now closed) UART pid so the reconnect reopens the same UART
      # in place. Clearing it here used to make `connect/2` call
      # `UART.open(nil, ...)`, which exited with `:noproc` and crashed the
      # transport (and, through the links, the UART and the ACU). The ACU may
      # still crash on the error itself (it matches `:ok = Transport.send/2`).
      {{:error, :closed}, _} ->
        Logger.error("Serial connection closed")
        {:connect, :reconnect, s}

      {{:error, reason}, _} ->
        Logger.error("Serial connection error: #{inspect(reason)}")
        {:connect, :reconnect, s}
    end
  end

  @impl Connection
  def terminate(_reason, s) do
    _ = stop_helpers(s)
    :ok
  end

  # Exits from the parent never get here (see `init/1`). This only sees exits
  # from the UART, the Tracer, or any other process linked to the transport.
  #
  # A `:normal` Tracer exit is ignored, as it was before trap_exit. Any UART
  # exit, including `:normal` (which only happens if something else stops it),
  # stops the transport with `{:shutdown, {:uart_exit, reason}}`, since it
  # cannot work without it. Links propagate a `{:shutdown, _}` exit, so the ACU
  # goes down right away instead of holding a dead transport, and gen_server
  # does not log it as a crash. Any other exit stops the transport with that
  # reason. That keeps the pre-trap_exit behaviour for abnormal exits, but a
  # `:normal` exit from any linked process other than the Tracer now also
  # stops the transport (nothing else links to it today). `terminate/2` still
  # stops the helpers. `stop_helpers/1` unlinks each helper before stopping
  # it, so it never triggers these clauses.
  @impl Connection
  def handle_info({:EXIT, pid, :normal}, %{tracer: pid} = s), do: {:noreply, s}

  def handle_info({:EXIT, pid, reason}, %{uart: pid} = s),
    do: {:stop, {:shutdown, {:uart_exit, reason}}, s}

  def handle_info({:EXIT, _pid, reason}, s), do: {:stop, reason, s}

  def handle_info(_msg, s), do: {:noreply, s}

  @impl Connection
  def handle_call(_, _, %{uart: nil} = s) do
    {:reply, {:error, :closed}, s}
  end

  @impl Connection
  def handle_call({:send, data}, _, %{uart: uart} = s) do
    # Add driving byte
    data = <<0xFF>> <> data
    if s.trace?, do: Jeff.Tracer.log(s.tracer, :tx, data)

    case uart_call(s, fn -> UART.write(uart, data) end) do
      {:ok, :ok} ->
        {:reply, :ok, s}

      {:ok, {:error, _} = error} ->
        {:disconnect, error, error, s}

      {:stop, _reason, _s} = stop ->
        stop
    end
  end

  def handle_call({:recv, timeout}, _, %{uart: uart} = s) do
    case uart_call(s, fn -> UART.read(uart, timeout) end) do
      {:ok, {:ok, <<>>}} ->
        {:reply, {:error, :timeout}, s}

      {:ok, {:ok, bytes} = ok} ->
        if s.trace?, do: Jeff.Tracer.log(s.tracer, :rx, bytes)
        {:reply, ok, s}

      {:ok, {:error, _} = error} ->
        {:disconnect, error, error, s}

      {:stop, _reason, _s} = stop ->
        stop
    end
  end

  def handle_call(:close, from, s) do
    {:disconnect, {:close, from}, s}
  end

  def handle_call({:set_trace, val, opts}, _from, %{trace?: val} = state) do
    # noop
    :ok = GenServer.call(state.tracer, {:configure, opts})
    {:reply, :ok, state}
  end

  def handle_call({:set_trace, val, opts}, _from, state) do
    # force as boolean
    enabled? = val == true || false
    frame_opts = [trace?: enabled?, tracer: state.tracer]

    framing =
      case state.opts[:framing] do
        nil -> {Jeff.Framing, frame_opts}
        {mod, old} -> {mod, Keyword.merge(old, frame_opts)}
        mod -> {mod, frame_opts}
      end

    case uart_call(state, fn -> UART.configure(state.uart, framing: framing) end) do
      {:ok, :ok} ->
        :ok = GenServer.call(state.tracer, {:configure, opts})
        {:reply, :ok, %{state | trace?: enabled?}}

      {:ok, err} ->
        {:reply, err, state}

      {:stop, _reason, _s} = stop ->
        stop
    end
  end

  # Runs a call into the UART and returns `{:ok, result}`. If the UART is dead,
  # or dies during the call, `GenServer.call` exits instead of returning. In
  # that case this returns the same stop that the UART's EXIT gives in
  # `handle_info/2`. Without it, a UART that died while the transport was in a
  # call would stop the transport, and through the link the ACU, with a raw
  # call-exit reason. The stop does not reply to a pending caller, so a linked
  # caller such as the ACU goes down with the transport's exit reason.
  defp uart_call(%{uart: uart} = s, fun) do
    {:ok, fun.()}
  catch
    # The UART is alive but did not answer in time. That is not a UART exit,
    # so keep the previous behaviour and let the timeout crash the transport.
    :exit, {:timeout, _} = reason ->
      exit(reason)

    :exit, reason ->
      reason =
        receive do
          {:EXIT, ^uart, exit_reason} -> exit_reason
        after
          0 -> call_exit_reason(reason)
        end

      {:stop, {:shutdown, {:uart_exit, reason}}, s}
  end

  defp call_exit_reason({reason, {GenServer, :call, _}}), do: reason
  defp call_exit_reason(reason), do: reason

  # Stops the UART and Tracer processes linked to this transport. Safe to call
  # more than once and when either process has already exited.
  defp stop_helpers(s) do
    :ok = stop_linked(s.uart)
    :ok = stop_linked(s.tracer)
    %{s | uart: nil, tracer: nil}
  end

  defp stop_linked(pid) when is_pid(pid) do
    # Unlink first so neither a kill nor an abnormal exit of the helper can
    # replace this transport's own exit reason.
    Process.unlink(pid)
    GenServer.stop(pid, :normal, @helper_stop_timeout)
  catch
    # Unresponsive helper: `GenServer.stop/3` exits with `{:timeout, _}`
    :exit, {:timeout, _} ->
      Process.exit(pid, :kill)
      :ok

    # Already dead (`:noproc`) or exited with some other reason
    :exit, _ ->
      :ok
  end

  defp stop_linked(_), do: :ok

  defp log_connect_error(reason, port, uart) do
    description = describe_connect_error(reason, port, uart)
    Logger.error("Error while opening port \"#{port}\": #{description}")
  end

  defp describe_connect_error(:enoent, _port, _uart), do: "the specified port couldn't be found"

  defp describe_connect_error(:eagain, port, uart),
    do: "the port is already opened by another process: #{eagain_processes(port, uart)}"

  defp describe_connect_error(:eacces, _port, _uart),
    do: "permission was denied when opening the port"

  defp describe_connect_error(reason, _port, _uart), do: inspect(reason)

  defp eagain_processes(port, uart) do
    for(
      {pid, prt} <- Circuits.UART.find_pids(),
      Path.basename(prt) == Path.basename(port),
      pid != uart,
      do: inspect(pid)
    )
    |> Enum.join(", ")
  end
end
