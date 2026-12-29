defmodule Jeff.ACUShutdownTest do
  # Ensures that stopping an ACU also stops the processes started by its
  # transport (Circuits.UART GenServer + OS port program, and Jeff.Tracer).
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Jeff.{ACU, Transport}

  @stop_timeout 2_000

  # `/dev/null` is not a tty, so the UART open fails (e.g. with `:einval` on
  # macOS, likely `:enotty` on Linux). Either way it is not `:enoent` or
  # `:eagain`, so the transport stays alive in its reconnect backoff loop. That keeps a real ACU,
  # Transport, UART and Tracer running without serial hardware.
  @host_port "/dev/null"

  describe "without serial hardware" do
    test "GenServer.stop(acu) stops the UART and Tracer" do
      capture_log(fn ->
        {acu, conn, helpers} = start_acu(@host_port)

        :ok = GenServer.stop(acu)

        assert_all_down([conn | helpers])
      end)
    end

    test "Transport.close/1 stops the UART and Tracer" do
      capture_log(fn ->
        {acu, conn, helpers} = start_acu(@host_port)

        assert :ok = Transport.close(conn)

        assert_all_down([conn | helpers])
        # A :normal transport exit does not take the ACU down with it. If the
        # ACU had exited with any other reason, `GenServer.stop/1` would exit
        # with that reason instead of returning :ok.
        assert :ok = GenServer.stop(acu)
      end)
    end

    test "stopping the transport without close/1 stops the UART and Tracer" do
      capture_log(fn ->
        {acu, conn, helpers} = start_acu(@host_port)

        :ok = GenServer.stop(conn)

        assert_all_down([conn | helpers])
        :ok = GenServer.stop(acu)
      end)
    end

    test "cleanup tolerates a dead Tracer and kills an unresponsive UART" do
      capture_log(fn ->
        {acu, conn, [uart, tracer] = helpers} = start_acu(@host_port)
        on_exit(fn -> Enum.each(helpers, &Process.exit(&1, :kill)) end)

        # A :normal Tracer exit leaves the transport running with a dead pid
        :ok = GenServer.stop(tracer)
        assert_all_down([tracer])
        # Make sure the transport has handled the Tracer's EXIT first
        _ = :sys.get_state(conn)
        assert Process.alive?(conn)

        # Block the UART inside a callback so it cannot answer the graceful
        # stop; the transport must fall back to killing it.
        test_pid = self()

        spawn(fn ->
          :sys.replace_state(uart, fn st ->
            send(test_pid, :uart_blocked)
            Process.sleep(10_000)
            st
          end)
        end)

        assert_receive :uart_blocked
        :ok = GenServer.stop(conn)

        assert_all_down([conn, uart])
        :ok = GenServer.stop(acu)
      end)
    end

    test "a :normal UART exit stops the transport, the Tracer and the ACU" do
      capture_log(fn ->
        {acu, conn, [uart, tracer]} = start_acu(@host_port)
        # The ACU is expected to exit with a non-normal reason, which would
        # take the test process down through the start_link link.
        Process.unlink(acu)
        acu_ref = Process.monitor(acu)

        :ok = GenServer.stop(uart, :normal)

        assert_receive {:DOWN, ^acu_ref, :process, ^acu, {:shutdown, {:uart_exit, :normal}}},
                       @stop_timeout

        assert_all_down([uart, conn, tracer])
      end)
    end

    test "a UART that dies during a call stops the ACU with :uart_exit" do
      capture_log(fn ->
        {acu, conn, [uart, tracer]} = start_acu(@host_port)
        Process.unlink(acu)
        acu_ref = Process.monitor(acu)
        test_pid = self()

        # Hold the UART inside a callback so the transport's next call into it
        # is still waiting when the UART is killed
        spawn(fn ->
          :sys.replace_state(uart, fn st ->
            send(test_pid, :uart_blocked)
            Process.sleep(10_000)
            st
          end)
        end)

        assert_receive :uart_blocked
        # The caller gets no reply, so make the call from a throwaway process
        spawn(fn -> Transport.send(conn, <<0x53>>) end)
        await_waiting_on(conn, uart)

        Process.exit(uart, :kill)

        assert_receive {:DOWN, ^acu_ref, :process, ^acu, {:shutdown, {:uart_exit, :killed}}},
                       @stop_timeout

        assert_all_down([uart, conn, tracer])
      end)
    end

    test "killing the ACU stops the transport, the UART and the Tracer" do
      capture_log(fn ->
        {acu, conn, helpers} = start_acu(@host_port)
        Process.unlink(acu)

        Process.exit(acu, :kill)

        assert_all_down([acu, conn | helpers])
      end)
    end

    # A killed parent takes the transport down through the link even without
    # trap_exit. A parent that exits :normal without calling close/1 does not,
    # so this is the case that needs the transport to trap exits.
    test "a parent exiting :normal without close/1 stops the UART and Tracer" do
      capture_log(fn ->
        test_pid = self()

        parent =
          spawn(fn ->
            {:ok, conn} = Transport.start_link(@host_port)
            send(test_pid, {:conn, conn})
            receive do: (:exit -> :ok)
          end)

        assert_receive {:conn, conn}
        {:links, links} = Process.info(conn, :links)
        helpers = Enum.filter(links, &(is_pid(&1) and &1 != parent))
        assert length(helpers) == 2

        send(parent, :exit)

        assert_all_down([parent, conn | helpers])
      end)
    end
  end

  # Runs against a real serial device, such as one end of a tty0tty pair:
  #
  #     JEFF_TEST_SERIAL_PORT=/dev/tnt0 mix test --include serial
  describe "with a serial device" do
    @describetag :serial

    setup do
      case System.get_env("JEFF_TEST_SERIAL_PORT") do
        nil -> flunk("set JEFF_TEST_SERIAL_PORT to run :serial tests")
        port -> %{port: port}
      end
    end

    test "GenServer.stop(acu) stops the UART and Tracer", %{port: port} do
      {acu, conn, [uart | _] = helpers} = start_acu(port)
      # The transport opens the port asynchronously after start_link returns
      name = await_open_port_name(uart)
      assert Path.basename(name) == Path.basename(port)

      :ok = GenServer.stop(acu)

      assert_all_down([conn | helpers])
    end

    test "Transport.close/1 stops the UART and Tracer", %{port: port} do
      {acu, conn, helpers} = start_acu(port)

      assert :ok = Transport.close(conn)

      assert_all_down([conn | helpers])
      :ok = GenServer.stop(acu)
    end
  end

  defp start_acu(port) do
    {:ok, acu} = ACU.start_link(serial_port: port)
    %{conn: conn} = ACU.state(acu)

    {:links, links} = Process.info(conn, :links)
    helpers = Enum.filter(links, &(is_pid(&1) and &1 != acu))

    # Circuits.UART GenServer and Jeff.Tracer
    assert length(helpers) == 2
    assert Enum.all?(helpers, &Process.alive?/1)

    {acu, conn, helpers}
  end

  # `Circuits.UART.configuration/1` returns `{name, opts}`, where `name` is the
  # opened port binary, or `:closed` until the port is open.
  defp await_open_port_name(uart, tries \\ 50)

  defp await_open_port_name(_uart, 0), do: flunk("the UART never opened its port")

  defp await_open_port_name(uart, tries) do
    case Circuits.UART.configuration(uart) do
      {name, _opts} when is_binary(name) ->
        name

      _ ->
        Process.sleep(20)
        await_open_port_name(uart, tries - 1)
    end
  end

  # Waits until `pid` is blocked in a GenServer.call to `target`, which shows
  # up as a monitor on it
  defp await_waiting_on(pid, target, tries \\ 50)

  defp await_waiting_on(_pid, _target, 0), do: flunk("the call never reached the UART")

  defp await_waiting_on(pid, target, tries) do
    {:monitors, monitors} = Process.info(pid, :monitors)

    unless {:process, target} in monitors do
      Process.sleep(20)
      await_waiting_on(pid, target, tries - 1)
    end
  end

  defp assert_all_down(pids) do
    for pid <- pids do
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _}, @stop_timeout
    end
  end
end
