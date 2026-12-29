defmodule Jeff.FakeTransport do
  @moduledoc """
  Stand-in for `Jeff.Transport` in tests, so a `Jeff.ACU` can run without a
  serial port.

  Start the ACU with `transport: Jeff.FakeTransport` and
  `transport_opts: [test_pid: self()]`. On start the fake sends
  `{:fake_transport, pid}` to the test process. It then:

    * sends `{:sent, frame}` to the test process for every frame the ACU sends
      (without the leading driver byte the real transport adds)
    * answers each receive with the next frame queued by `push_replies/2`, or
      with `{:error, :timeout}` when the queue is empty

  Pass `responder: fun` in `transport_opts` to answer like a PD instead. When
  the queue is empty, each receive calls `fun` with the last frame the ACU sent
  and replies with what it returns (`{:ok, frame}` or `{:error, :timeout}`).
  """

  use GenServer

  @spec start_link(String.t(), keyword()) :: GenServer.on_start()
  def start_link(_serial_port, opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc "Queue reply frames, returned one per receive in order."
  @spec push_replies(GenServer.server(), [binary()]) :: :ok
  def push_replies(transport, replies) do
    GenServer.call(transport, {:push_replies, replies})
  end

  @impl GenServer
  def init(opts) do
    test_pid = Keyword.fetch!(opts, :test_pid)
    send(test_pid, {:fake_transport, self()})

    {:ok,
     %{
       last_sent: nil,
       replies: :queue.new(),
       responder: Keyword.get(opts, :responder),
       test_pid: test_pid
     }}
  end

  @impl GenServer
  def handle_call({:push_replies, replies}, _from, state) do
    replies = Enum.reduce(replies, state.replies, &:queue.in/2)
    {:reply, :ok, %{state | replies: replies}}
  end

  def handle_call({:send, data}, _from, state) do
    send(state.test_pid, {:sent, data})
    {:reply, :ok, %{state | last_sent: data}}
  end

  def handle_call({:recv, _timeout}, _from, state) do
    case :queue.out(state.replies) do
      {{:value, reply}, replies} -> {:reply, {:ok, reply}, %{state | replies: replies}}
      {:empty, _replies} -> {:reply, respond(state), state}
    end
  end

  # Accepted so Jeff.enable_trace/2 and Jeff.disable_trace/1 work; nothing is traced
  def handle_call({:set_trace, _enabled?, _opts}, _from, state) do
    {:reply, :ok, state}
  end

  def handle_call(:close, _from, state) do
    {:reply, :ok, state}
  end

  defp respond(%{responder: nil}), do: {:error, :timeout}
  defp respond(%{last_sent: nil}), do: {:error, :timeout}
  defp respond(%{responder: responder, last_sent: frame}), do: responder.(frame)
end
