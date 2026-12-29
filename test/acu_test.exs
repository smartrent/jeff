defmodule ACUTest do
  use ExUnit.Case

  import Bitwise

  alias Jeff.{ACU, ControlInfo, ErrorChecks, FakeTransport, Reply}
  alias Jeff.Reply.ErrorCode

  # Replies with bad check bytes are logged as warnings
  @moduletag :capture_log

  @pd 0x01
  @ack 0x40
  @nak 0x41
  @id 0x61

  setup do
    acu =
      start_supervised!(
        {ACU, transport: FakeTransport, transport_opts: [test_pid: self()]},
        restart: :temporary
      )

    assert_receive {:fake_transport, transport}
    %{acu: acu, transport: transport}
  end

  describe "polling a registered PD" do
    test "a valid reply advances the sequence number", ctx do
      FakeTransport.push_replies(ctx.transport, [reply(0), reply(1)])
      ACU.add_device(ctx.acu, @pd)

      assert sent_sequences(3) == [0, 1, 2]
    end

    test "a reply with a bad CRC does not advance the sequence number", ctx do
      FakeTransport.push_replies(ctx.transport, [reply(0), corrupt(reply(1))])
      ACU.add_device(ctx.acu, @pd)

      assert sent_sequences(3) == [0, 1, 1]
    end

    test "a reply with a bad checksum does not advance the sequence number", ctx do
      replies = [reply(0, :checksum), corrupt(reply(1, :checksum))]
      FakeTransport.push_replies(ctx.transport, replies)
      ACU.add_device(ctx.acu, @pd)

      assert sent_sequences(3) == [0, 1, 1]
    end
  end

  describe "send_command_oob/4" do
    test "returns the reply when its check bytes are valid", ctx do
      FakeTransport.push_replies(ctx.transport, [reply(0)])

      assert {:ok, %Reply{name: ACK}} = ACU.send_command_oob(ctx.acu, @pd, POLL)
    end

    test "returns a timeout when the reply has bad check bytes", ctx do
      FakeTransport.push_replies(ctx.transport, [corrupt(reply(0))])

      assert ACU.send_command_oob(ctx.acu, @pd, POLL) == {:error, :timeout}
    end

    test "returns a NAK with additional error data without crashing the ACU", ctx do
      FakeTransport.push_replies(ctx.transport, [frame(0, @nak, <<0x09, 0xAA>>)])

      assert {:ok, %Reply{name: NAK, data: %ErrorCode{code: 0x09, data: <<0xAA>>}}} =
               ACU.send_command_oob(ctx.acu, @pd, ID)

      assert Process.alive?(ctx.acu)
    end
  end

  describe "check_address/2" do
    test "returns :available when the reply has valid check bytes", ctx do
      FakeTransport.push_replies(ctx.transport, [reply(0)])

      assert ACU.check_address(ctx.acu, @pd) == :available
    end

    test "returns :error when the reply has bad check bytes", ctx do
      FakeTransport.push_replies(ctx.transport, [corrupt(reply(0))])

      assert ACU.check_address(ctx.acu, @pd) == :error
    end
  end

  describe "a registered PD that NAKs the ID command" do
    test "a single-byte NAK is an error with no extra data" do
      acu = start_naking_acu(<<0x03>>)

      assert Jeff.id_report(acu, @pd) ==
               {:error,
                %ErrorCode{
                  code: 0x03,
                  description: "Unknown Command Code - Command not implemented by PD",
                  data: <<>>
                }}
    end

    test "a NAK with additional error data is an error and the ACU keeps working" do
      acu = start_naking_acu(<<0x09, 0x01, 0x02, 0x03>>)

      assert Jeff.id_report(acu, @pd) ==
               {:error,
                %ErrorCode{
                  code: 0x09,
                  description: "Unable to process command record",
                  data: <<0x01, 0x02, 0x03>>
                }}

      assert {:error, %ErrorCode{code: 0x09}} = Jeff.id_report(acu, @pd)
    end

    test "a NAK with an empty data field is an error with a nil code" do
      acu = start_naking_acu(<<>>)

      assert Jeff.id_report(acu, @pd) ==
               {:error, %ErrorCode{code: nil, description: nil, data: <<>>}}
    end

    # Unchanged by CB-316: only a non-zero code is turned into {:error, _}
    test "a NAK with code 0x00 (No error) is returned bare, not as an error" do
      acu = start_naking_acu(<<0x00>>)

      assert Jeff.id_report(acu, @pd) ==
               %ErrorCode{code: 0x00, description: "No error", data: <<>>}
    end
  end

  describe "tracing with FakeTransport" do
    test "enable_trace/2 and disable_trace/1 do not crash the ACU", ctx do
      assert Jeff.enable_trace(ctx.acu) == :ok
      assert Jeff.disable_trace(ctx.acu) == :ok
      assert Process.alive?(ctx.acu)
    end
  end

  # An ACU with a registered PD that ACKs every command except ID, which it
  # NAKs with `nak_data`
  defp start_naking_acu(nak_data) do
    responder = fn <<0x53, _address, _len::size(16), control, code, _rest::binary>> ->
      {sequence, check_scheme, _security?} = ControlInfo.decode(control)

      case code do
        @id -> {:ok, frame(sequence, @nak, nak_data, check_scheme)}
        _other -> {:ok, frame(sequence, @ack, <<>>, check_scheme)}
      end
    end

    acu =
      start_supervised!(
        {ACU, transport: FakeTransport, transport_opts: [test_pid: self(), responder: responder]},
        id: :naking_acu,
        restart: :temporary
      )

    assert_receive {:fake_transport, _transport}
    ACU.add_device(acu, @pd)
    acu
  end

  # Sequence numbers of the next `count` frames the ACU sends
  defp sent_sequences(count) do
    for _ <- 1..count do
      assert_receive {:sent, <<0x53, @pd, _len::size(16), control, _rest::binary>>}, 1_000
      {sequence, _check_scheme, _security?} = ControlInfo.decode(control)
      sequence
    end
  end

  # An ACK reply frame from the PD with valid check bytes
  defp reply(sequence, check_scheme \\ :crc), do: frame(sequence, @ack, <<>>, check_scheme)

  # A reply frame from the PD with valid check bytes
  defp frame(sequence, code, data, check_scheme \\ :crc) do
    control = ControlInfo.encode(sequence, check_scheme, false)
    check_size = if check_scheme == :crc, do: 2, else: 1
    length = 6 + byte_size(data) + check_size
    body = <<0x53, @pd ||| 0x80, length::size(16)-little, control, code, data::binary>>

    case check_scheme do
      :crc -> body <> <<ErrorChecks.crc(body)::size(16)-little>>
      :checksum -> body <> <<ErrorChecks.checksum(body)>>
    end
  end

  # Flip one bit in the last check byte, leaving the frame otherwise intact
  defp corrupt(frame) do
    size = byte_size(frame) - 1
    body = binary_part(frame, 0, size)
    <<last>> = binary_part(frame, size, 1)
    body <> <<bxor(last, 0x01)>>
  end
end
