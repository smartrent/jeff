defmodule ACUTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias Jeff.{ACU, Device, Message, Reply}
  alias Jeff.Reply.ErrorCode

  defmodule FakeTransport do
    @moduledoc false
    # Stands in for Jeff.Transport (which needs a real UART). Jeff.Transport.send/2
    # and recv/2 are plain gen_server calls, so the ACU talks to this process
    # exactly as it would to the real transport. POLL is answered with ACK and
    # ID is answered with a NAK carrying `nak_data`.
    use GenServer

    @spec start_link(binary()) :: GenServer.on_start()
    def start_link(nak_data), do: GenServer.start_link(__MODULE__, nak_data)

    @impl GenServer
    def init(nak_data), do: {:ok, %{nak_data: nak_data, last: nil}}

    @impl GenServer
    def handle_call({:send, bytes}, _from, state) do
      {:reply, :ok, %{state | last: Message.decode(bytes)}}
    end

    def handle_call({:recv, _timeout}, _from, %{last: command} = state) do
      {code, data} =
        case Jeff.Command.name(command.code) do
          ID -> {Reply.code(NAK), state.nak_data}
          _ -> {Reply.code(ACK), nil}
        end

      reply =
        Message.new(
          address: command.address ||| 0x80,
          code: code,
          data: data,
          sequence: command.sequence,
          check_scheme: command.check_scheme,
          security?: false,
          device: Device.new()
        )

      {:reply, {:ok, reply.bytes}, state}
    end

    def handle_call(:close, _from, state), do: {:reply, :ok, state}
  end

  @address 0x01

  # Jeff.ACU.init/1 opens a real serial port, so build the initial state with
  # the same ACU.init_state/2 that init/1 uses, around the fake transport, and
  # run the real ACU GenServer loop.
  defp start_acu(nak_data) do
    {:ok, conn} = FakeTransport.start_link(nak_data)

    acu =
      :proc_lib.spawn_link(fn ->
        :gen_server.enter_loop(ACU, [], ACU.init_state(conn, nil))
      end)

    _device = ACU.add_device(acu, @address)
    acu
  end

  test "single-byte NAK is returned to the caller as before" do
    acu = start_acu(<<0x03>>)

    assert {:error, error} = Jeff.id_report(acu, @address)

    assert error == %ErrorCode{
             code: 0x03,
             description: "Unknown Command Code - Command not implemented by PD",
             data: <<>>
           }

    assert Process.alive?(acu)
  end

  test "NAK with additional error data is decoded without crashing the ACU" do
    acu = start_acu(<<0x09, 0x01, 0x02, 0x03>>)

    assert {:error, error} = Jeff.id_report(acu, @address)

    assert error == %ErrorCode{
             code: 0x09,
             description: "Unable to process command record",
             data: <<0x01, 0x02, 0x03>>
           }

    assert Process.alive?(acu)

    # the ACU keeps working after the NAK
    assert {:error, %ErrorCode{code: 0x09}} = Jeff.id_report(acu, @address)
  end

  test "NAK with an empty data field is an error with a nil code" do
    acu = start_acu(<<>>)

    assert {:error, error} = Jeff.id_report(acu, @address)
    assert error == %ErrorCode{code: nil, description: nil, data: <<>>}
    assert Process.alive?(acu)
  end

  # Characterizes existing behavior, unchanged by CB-316: handle_reply/1 only
  # turns a non-zero code into {:error, _}, so a NAK with code 0x00
  # ("No error") comes back as a bare %ErrorCode{} instead of {:error, _}.
  test "current behavior: NAK with code 0x00 is returned as a bare ErrorCode, not an error" do
    acu = start_acu(<<0x00>>)

    assert Jeff.id_report(acu, @address) == %ErrorCode{
             code: 0x00,
             description: "No error",
             data: <<>>
           }

    assert Process.alive?(acu)
  end

  test "raw ACU reply for a multi-byte NAK keeps the extra bytes" do
    acu = start_acu(<<0x09, 0xAA>>)

    assert {:ok, %Reply{name: NAK, data: %ErrorCode{code: 0x09, data: <<0xAA>>}}} =
             ACU.send_command(acu, @address, ID)
  end
end
