defmodule Jeff.Reply.ErrorCode do
  @moduledoc """
  Negative Acknowledge – Error Response

  OSDP v2.2 Specification Reference: 7.3 (Tables 46 and 47)

  The osdp_NAK reply data field carries the error code in byte 0, optionally
  followed by bytes 1–N of additional data for error codes that define it
  (for example, `0x09` "Unable to process command record" may carry an array
  of completion codes).

  Fields:

    * `:code` - the error code from byte 0. `nil` when the PD sent a NAK with
      an empty data field, which the spec does not allow but some PDs do.
      The `Jeff` command functions treat an empty NAK as an error, like any
      other NAK. `Jeff.file_transfer` is the exception: it returns the bare
      `%ErrorCode{}` on any NAK.
    * `:description` - human readable description of `:code`, or `nil` if the
      code is unknown or missing.
    * `:data` - any bytes after the error code, kept as-is. `<<>>` when the PD
      sent only the error code.
  """

  defstruct [:code, :description, data: <<>>]

  @type t :: %__MODULE__{
          code: byte() | nil,
          description: String.t() | nil,
          data: binary()
        }

  @description %{
    0x00 => "No error",
    0x01 => "Message check character(s) error (bad cksum/crc)",
    0x02 => "Command length error",
    0x03 => "Unknown Command Code - Command not implemented by PD",
    0x04 => "Unexpected sequence number detected in the header",
    0x05 => "This PD does not support the security block that was received",
    0x06 => "Encrypted communication is required to process this command",
    0x07 => "BIO_TYPE not supported",
    0x08 => "BIO_FORMAT not supported",
    0x09 => "Unable to process command record"
  }

  @spec new(byte() | nil, binary()) :: t()
  def new(code, data \\ <<>>) do
    %__MODULE__{code: code, description: description(code), data: data}
  end

  @doc """
  Decode an osdp_NAK reply data field.

  Byte 0 is the error code and any remaining bytes are kept in `:data`. An
  empty (or missing) data field decodes to a `nil` code.
  """
  @spec decode(binary() | nil) :: t()
  def decode(<<code, data::binary>>), do: new(code, data)
  def decode(empty) when empty in [<<>>, nil], do: new(nil)

  defp description(code), do: @description[code]
end
