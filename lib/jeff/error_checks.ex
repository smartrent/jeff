defmodule Jeff.ErrorChecks do
  @moduledoc false

  import Bitwise

  @spec crc(binary()) :: pos_integer()
  def crc(data) when is_binary(data) do
    crc_defn = :cerlc.init(:crc16_aug_ccitt)
    :cerlc.calc_crc(data, crc_defn)
  end

  @spec checksum(binary()) :: 0..255
  def checksum(data) when is_binary(data) do
    <<i <- data>>
    |> for(do: i)
    |> Enum.sum()
    |> band(0xFF)
    |> Kernel.-(256)
    |> Kernel.-()
    |> band(0xFF)
  end
end
