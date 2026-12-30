defmodule Phoenix.Transports.Session do
  @moduledoc false
  #
  # A socket session that outlives the requests or connections of its transport.
  #
  # The session runs the socket handler, so it is the `transport_pid` of the socket
  # and its channels. Transports talk to it through short-lived processes, such as
  # the request processes of long polling or the process of a WebSocket, so a client
  # can resume the session after one of them failed. A resumable WebSocket attaches
  # to the session as its pipe, which receives our messages as we send them, while
  # long polling requests them.
  #
  #   WebSocket client <--> Pipe <-------------------+
  #                               :pipe_*, :resume   |
  #                                                  v
  #                                               Session <--> socket handler
  #                                                  ^
  #   LongPoll client                                |
  #     GET  <--> request process :flush, :resume ---+
  #     POST <--> request process :dispatch ---------+
  #
  # Both directions number their messages, starting at 1:
  #
  #   * The session numbers the messages it sends and keeps them until the client
  #     acknowledges them with the number of the last message it received. It sends
  #     all messages after the acknowledged one again, together with the number of
  #     the last one, so the client can drop the ones it already received.
  #
  #   * The client numbers the messages it sends. The session drops the ones it
  #     already received, as the client sends them again when it did not get our
  #     response. Messages must arrive in order, as a gap means we lost messages.
  #
  # The numbers do not depend on how a transport groups messages.
  #
  # Long polling addresses the session with a `client_ref`, which is the pid of the
  # request process when it runs on a node we are connected to, or the PubSub
  # topic it subscribed to otherwise. Pipes talk to the session directly, so they
  # must run on a node we are connected to.
  #
  # The session knows the transport the client uses. A client that used another
  # transport must first resume the session, for example with a "phx:resume" poll.
  # Until then, we reject its polls and POSTs.
  #
  # The token of the session is all a client needs to resume it. The socket does not
  # check the new connection, as if the previous one had not failed.

  use GenServer, restart: :temporary
  alias Phoenix.PubSub
  require Logger

  # the WebSocket close codes we use when the session stops, see RFC 6455
  @close_codes %{normal: 1000, internal_error: 1011, service_restart: 1012}

  @doc """
  Starts a session for a socket that its transport connected already.
  """
  def start(endpoint, handler, handler_state, transport, options) do
    priv_topic = priv_topic()
    arg = {:connected, endpoint, handler, handler_state, transport, options, priv_topic}

    case DynamicSupervisor.start_child(__MODULE__.Supervisor, {__MODULE__, arg}) do
      {:ok, pid} -> {:ok, pid, priv_topic}
      {:error, _} = error -> error
    end
  end

  @doc """
  Returns a new private topic, which the session subscribes to.
  """
  def priv_topic do
    "phx:lp:" <>
      Base.encode64(:crypto.strong_rand_bytes(16)) <>
      (System.system_time(:millisecond) |> Integer.to_string())
  end

  @doc """
  Signs the token that clients use to reach the session.
  """
  def sign_token(endpoint, data, opts) do
    Phoenix.Token.sign(
      endpoint,
      Atom.to_string(endpoint.config(:pubsub_server)),
      data,
      opts[:crypto]
    )
  end

  @doc """
  Verifies a token signed with `sign_token/3`.
  """
  def verify_token(endpoint, signed, opts) do
    Phoenix.Token.verify(
      endpoint,
      Atom.to_string(endpoint.config(:pubsub_server)),
      signed,
      opts[:crypto]
    )
  end

  def start_link(arg) do
    GenServer.start_link(__MODULE__, arg)
  end

  # A WebSocket connects the socket in its request process before it starts a session.
  # It needs the conn to answer a failed connect, and the :resumable option can decide
  # against a session after connecting.
  def init({:connected, endpoint, handler, handler_state, transport, options, priv_topic}) do
    # detached sessions count against the limit until a client attaches
    if transport == :detached do
      {:ok, _} = Registry.register(Phoenix.Transports.Detached.Registry, self(), nil)
    end

    {:ok, handler_state} = handler.init(handler_state)
    {:ok, init_state(endpoint, handler, handler_state, transport, options, priv_topic)}
  end

  # Long polling connects the socket in the session. Sockets that long poll have always
  # run connect/1 and init/1 in the same process, so a connect/1 that depends on self(),
  # the process dictionary or Logger metadata keeps working.
  def init({endpoint, handler, options, params, priv_topic, connect_info}) do
    config = %{
      endpoint: endpoint,
      transport: :longpoll,
      options: options,
      params: params,
      connect_info: connect_info
    }

    case handler.connect(config) do
      {:ok, handler_state} ->
        {:ok, handler_state} = handler.init(handler_state)
        {:ok, init_state(endpoint, handler, handler_state, :longpoll, options, priv_topic)}

      :error ->
        :ignore

      {:error, _reason} ->
        :ignore
    end
  end

  defp init_state(endpoint, handler, handler_state, transport, options, priv_topic) do
    state = %{
      handler: {handler, handler_state},
      # the transport the client connected or resumed with last
      transport: transport,
      # the messages the client did not acknowledge yet,
      # as {seq, queued_at, opcode, payload}
      out: :queue.new(),
      # the number of the last message we numbered and sent
      out_seq: 0,
      sent: 0,
      # when the client last polled or lost its pipe, see inactive?/1
      last_client_poll: now_ms(),
      # the number of the last message we received
      in_seq: 0,
      # how long we wait for the client, which depends on its transport
      window_ms: window_ms(Keyword.fetch!(options, :window_ms)),
      shutdown_timer: nil,
      pubsub_server: endpoint.config(:pubsub_server),
      priv_topic: priv_topic,
      # how we reach the client: nil, a connection that receives our messages as we send
      # them, such as a WebSocket, as {:pipe, pid, monitor}, or a request waiting for
      # messages as {:poll, client_ref, ref}
      client: nil,
      # the close code the socket asked for when it stopped
      close_code: nil
    }

    :ok = PubSub.subscribe(state.pubsub_server, priv_topic)
    schedule_inactive_shutdown(state)
  end

  ## Long polling without resuming
  #
  # The client uses another transport and did not resume the session to long poll,
  # so we reject these requests and keep running for our client.

  def handle_info({:dispatch, client_ref, _body, ref, _seq}, %{transport: transport} = state)
      when transport != :longpoll do
    reject(state, client_ref, ref)
  end

  def handle_info({:flush, client_ref, ref, _ack}, %{transport: transport} = state)
      when transport != :longpoll do
    reject(state, client_ref, ref)
  end

  ## Incoming messages

  def handle_info({:dispatch, client_ref, body, ref, seq}, state) do
    receive_in({:poll, client_ref, ref}, seq, body, state)
  end

  # Nodes before Phoenix v1.8.20 forward requests without the numbers of the messages,
  # as do newer nodes for older clients. We cannot serve them, as we would send our
  # messages again and again, so we stop and the client starts a new session.
  def handle_info({:dispatch, _client_ref, _body, _ref}, state), do: stop_unnumbered(state)
  def handle_info({:flush, _client_ref, _ref}, state), do: stop_unnumbered(state)

  # Pipes number the messages they receive, starting after the last one we received
  # when they attached.
  def handle_info({:pipe_in, pipe, seq, frame}, state) do
    receive_in({:pipe, pipe}, seq, frame, state)
  end

  # Answers a request that checks if the session is reachable, and serves as an echo
  # after a :flush: we handle messages in order, so the echo arrives after the answer
  # to the flush.
  def handle_info({:subscribe, client_ref, ref}, state) do
    send_client(state, client_ref, {:subscribe, ref})
    {:noreply, state}
  end

  # Transports find the session by the pid in the token. A pid can belong to another
  # session after this one stopped, so a client that resumes also sends the topic of
  # the token, which only this session has. We reject a mismatch but keep running for
  # our own client.
  def handle_info({event, client_ref, ref, _arg, priv_topic}, state)
      when event in [:resume, :pipe_attach] and priv_topic != state.priv_topic do
    reject(state, client_ref, ref)
  end

  # A client resumes the session after a failed request or connection,
  # and can continue with another transport.
  def handle_info({:resume, client_ref, ref, {transport, window_ms}, _priv_topic}, state) do
    if state.transport == :detached do
      :ok = Registry.unregister(Phoenix.Transports.Detached.Registry, self())
    end

    send_client(state, client_ref, {:resumed, ref})
    # the client gave up on the WebSocket we have, for example to long poll instead
    state = %{detach(state) | transport: transport}
    # The client continues with the window of its transport. Long polling holds
    # a poll for the window of its options, which must not look like inactivity.
    window_ms = window_ms(window_ms)

    state =
      if window_ms == state.window_ms do
        state
      else
        schedule_inactive_shutdown(%{state | window_ms: window_ms})
      end

    {:noreply, state}
  end

  ## Pipes

  # A connection that receives our messages as we send them, such as a WebSocket.
  # It replaces the previous one, which the client gave up on, or a waiting poll.
  def handle_info({:pipe_attach, pipe, ref, ack, _priv_topic}, state) do
    state = detach(state)
    send(pipe, {:attached, ref, state.in_seq, state.out_seq})
    state = acknowledge(state, ack)
    state = %{state | client: {:pipe, pipe, Process.monitor(pipe)}}

    if :queue.is_empty(state.out) do
      {:noreply, state}
    else
      frames = for {_, _, opcode, payload} <- :queue.to_list(state.out), do: {opcode, payload}
      send(pipe, {:push_frames, frames})
      {:noreply, sent(state)}
    end
  end

  def handle_info({:pipe_ack, _pipe, ack}, state) do
    {:noreply, acknowledge(state, ack)}
  end

  # The client closes the session, as opposed to losing its connection.
  def handle_info({:pipe_close, pipe}, %{client: {:pipe, pipe, _}} = state) do
    {:stop, {:shutdown, :closed}, %{state | close_code: @close_codes.normal}}
  end

  def handle_info({:pipe_close, _pipe}, state) do
    {:noreply, state}
  end

  def handle_info({:pipe_control, pipe, frame}, %{client: {:pipe, pipe, _}} = state) do
    %{handler: {handler, handler_state}} = state

    if function_exported?(handler, :handle_control, 2) do
      handle_result(state, handler, handler.handle_control(frame, handler_state))
    else
      {:noreply, state}
    end
  end

  def handle_info({:pipe_control, _pipe, _frame}, state) do
    {:noreply, state}
  end

  # The reply to a heartbeat goes to the WebSocket that sent it, without a number,
  # as there is no point in sending it again over another connection.
  def handle_info({:pipe_heartbeat, pipe, {body, opcode}}, %{client: {:pipe, pipe, _}} = state) do
    %{handler: {handler, handler_state}} = state

    case handler.handle_in({body, opcode: opcode}, handler_state) do
      {:reply, _status, {opcode, reply}, handler_state} ->
        send(pipe, {:push_frames, [{opcode, IO.iodata_to_binary(reply)}]})
        {:noreply, %{state | handler: {handler, handler_state}}}

      {:ok, handler_state} ->
        {:noreply, %{state | handler: {handler, handler_state}}}

      {:stop, reason, handler_state} ->
        {:stop, reason, %{state | handler: {handler, handler_state}}}
    end
  end

  def handle_info({:pipe_heartbeat, _pipe, _frame}, state) do
    {:noreply, state}
  end

  def handle_info({:DOWN, ref, _, _, _}, %{client: {:pipe, _, ref}} = state) do
    {:noreply, lost_client(%{state | client: nil})}
  end

  ## Outgoing messages

  # The client acknowledges the last message it received with each poll, so we send
  # the messages after it until it did, as the response of a poll can get lost.
  def handle_info({:flush, client_ref, ref, ack}, state) do
    # A pipe can still attach after the client resumed with long polling instead.
    state = detach(acknowledge(%{state | last_client_poll: now_ms()}, ack))

    if :queue.is_empty(state.out) do
      {:noreply, %{state | client: {:poll, client_ref, ref}}}
    else
      send_client(state, client_ref, {:messages, poll_payloads(state), ref, state.out_seq})
      {:noreply, %{sent(state) | client: nil}}
    end
  end

  def handle_info({:expired, client_ref, ref}, %{client: {:poll, client_ref, ref}} = state) do
    {:noreply, %{state | client: nil}}
  end

  def handle_info({:expired, _client_ref, _ref}, state) do
    {:noreply, state}
  end

  def handle_info({:timeout, ref, :shutdown_if_inactive}, %{shutdown_timer: ref} = state) do
    cond do
      inactive?(state) ->
        {:stop, {:shutdown, :inactive}, state}

      unacknowledged?(state) ->
        {:stop, {:shutdown, :unacknowledged}, state}

      true ->
        {:noreply, schedule_inactive_shutdown(state)}
    end
  end

  # A canceled timer may already have delivered its message.
  def handle_info({:timeout, _ref, :shutdown_if_inactive}, state), do: {:noreply, state}

  def handle_info(message, state) do
    %{handler: {handler, handler_state}} = state
    handle_result(state, handler, handler.handle_info(message, handler_state))
  end

  def terminate(reason, state) do
    %{handler: {handler, handler_state}} = state

    try do
      handler.terminate(reason, handler_state)
    after
      case state.client do
        {:poll, client_ref, ref} ->
          send_client(state, client_ref, {:closed, ref})

        {:pipe, pipe, _ref} ->
          send(pipe, {:session_closed, state.close_code || close_code(reason)})

        nil ->
          :ok
      end
    end

    :ok
  end

  defp close_code(:normal), do: @close_codes.normal
  # the socket was disconnected, see Phoenix.Socket.id/1, which closes a WebSocket normally
  defp close_code({:shutdown, :disconnected}), do: @close_codes.normal
  defp close_code({:shutdown, :restart}), do: @close_codes.service_restart
  defp close_code(_reason), do: @close_codes.internal_error

  # The client gave up on the pipe and resumes the session over a new one.
  defp detach(%{client: {:pipe, pipe, ref}} = state) do
    Process.demonitor(ref, [:flush])
    send(pipe, {:detached, self()})
    lost_client(%{state | client: nil})
  end

  defp detach(state), do: state

  # A pipe can be idle for longer than the window, so when it goes away, the client
  # gets a new window to resume the session. It must still acknowledge the messages
  # in the queue within the window that started with them, see unacknowledged?/1.
  defp lost_client(state), do: %{state | last_client_poll: now_ms()}

  defp reject(state, client_ref, ref) do
    send_client(state, client_ref, {:rejected, ref})
    {:noreply, state}
  end

  # The client sends messages again when it did not get the response to its request,
  # or over a new pipe while the one it gave up on still delivers them.
  defp receive_in(from, seq, _frame, %{in_seq: in_seq} = state) when seq <= in_seq do
    report_in(from, :ok, state)
    {:noreply, state}
  end

  # We cannot process the message, as we lost the ones before it. A pipe
  # learns about it from the close code.
  defp receive_in(from, seq, _frame, %{in_seq: in_seq} = state) when seq > in_seq + 1 do
    with {:poll, _client_ref, _ref} <- from do
      report_in(from, :error, state)
    end

    {:stop, {:shutdown, :out_of_order}, %{state | close_code: @close_codes.internal_error}}
  end

  defp receive_in(from, _seq, frame, state) do
    process_in(from, frame, state)
  end

  defp process_in(from, {body, opcode}, state) do
    %{handler: {handler, handler_state}} = state
    state = %{state | in_seq: state.in_seq + 1}

    case handler.handle_in({body, opcode: opcode}, handler_state) do
      {:reply, status, {opcode, reply}, handler_state} ->
        state = %{state | handler: {handler, handler_state}}
        report_in(from, if(status == :ok, do: :ok, else: :error), state)
        publish_reply(state, opcode, reply)

      {:ok, handler_state} ->
        state = %{state | handler: {handler, handler_state}}
        report_in(from, :ok, state)
        {:noreply, state}

      {:stop, reason, handler_state} ->
        state = %{state | handler: {handler, handler_state}}
        report_in(from, :error, state)
        {:stop, reason, state}
    end
  end

  # A request reports the status of its messages in its response,
  # while a pipe tells the client which messages we received.
  defp report_in({:poll, client_ref, ref}, status, state) do
    send_client(state, client_ref, {status, ref})
  end

  defp report_in({:pipe, pipe}, _status, state) do
    send(pipe, {:in_seq, state.in_seq})
  end

  defp handle_result(state, handler, result) do
    case result do
      {:push, {opcode, reply}, handler_state} ->
        publish_reply(%{state | handler: {handler, handler_state}}, opcode, reply)

      {:reply, _status, {opcode, reply}, handler_state} ->
        publish_reply(%{state | handler: {handler, handler_state}}, opcode, reply)

      {:ok, handler_state} ->
        {:noreply, %{state | handler: {handler, handler_state}}}

      {:stop, reason, handler_state} ->
        {:stop, reason, %{state | handler: {handler, handler_state}}}
    end
  end

  defp publish_reply(state, _opcode, reply) when is_map(reply) do
    IO.warn(
      "Returning a map from the LongPolling serializer is deprecated. " <>
        "Please return JSON encoded data instead (see Phoenix.Socket.Serializer)"
    )

    publish_reply(state, :text, Phoenix.json_library().encode_to_iodata!(reply))
  end

  # Browsers don't deliver ping and pong frames to the client, so it could not count
  # them. They only apply to the current WebSocket, so we drop them if there is none.
  # Long polling has no control frames and treats them like any other message.
  defp publish_reply(state, opcode, reply)
       when opcode in [:ping, :pong] and state.transport != :longpoll do
    with {:pipe, pipe, _ref} <- state.client do
      send(pipe, {:push_frames, [{opcode, reply}]})
    end

    {:noreply, state}
  end

  defp publish_reply(state, opcode, reply) do
    # A client that acknowledges slower than messages arrive must not be able to
    # grow the buffer indefinitely, so we close when the oldest message has been
    # in the queue for longer than the window.
    if unacknowledged?(state) do
      {:stop, {:shutdown, :unacknowledged}, state}
    else
      seq = state.out_seq + 1
      payload = IO.iodata_to_binary(reply)
      out = :queue.in({seq, now_ms(), opcode, payload}, state.out)
      state = %{state | out: out, out_seq: seq}

      case state.client do
        {:pipe, pipe, _ref} ->
          send(pipe, {:push_frames, [{opcode, payload}]})
          {:noreply, sent(state)}

        {:poll, client_ref, ref} ->
          send_client(state, client_ref, {:now_available, ref})
          {:noreply, state}

        nil ->
          {:noreply, state}
      end
    end
  end

  # The poll response is a JSON document, which cannot hold arbitrary bytes.
  # Binary frames are sent base64-encoded in an object, so clients can tell
  # them apart from text frames, which are sent as strings.
  defp poll_payloads(state) do
    for {_seq, _queued_at, opcode, payload} <- :queue.to_list(state.out) do
      if opcode == :binary, do: %{"binary" => Base.encode64(payload)}, else: payload
    end
  end

  # Drops the messages up to the acknowledged one. A late poll can acknowledge
  # an older message, which drops nothing, and a client cannot acknowledge
  # messages we did not send.
  defp acknowledge(state, ack) do
    %{state | out: drop_until(state.out, min(ack, state.sent))}
  end

  defp drop_until(queue, ack) do
    case :queue.peek(queue) do
      {:value, {seq, _, _, _}} when seq <= ack -> drop_until(:queue.drop(queue), ack)
      _ -> queue
    end
  end

  defp sent(state), do: %{state | sent: state.out_seq}

  # A client that long polls is gone when it stopped polling. A pipe can be idle
  # for longer than the window, and tells us when it goes away.
  defp inactive?(%{client: {:pipe, _, _}}), do: false
  defp inactive?(state), do: now_ms() - state.last_client_poll > state.window_ms

  defp unacknowledged?(state) do
    case :queue.peek(state.out) do
      {:value, {_seq, queued_at, _, _}} -> now_ms() - queued_at > state.window_ms
      :empty -> false
    end
  end

  defp stop_unnumbered(state) do
    Logger.error(
      "Phoenix.Transports.Session received a long-poll request without message " <>
        "numbers, which nodes and clients before Phoenix v1.8.20 send, and stops the session. " <>
        "If you do rolling deploys, deploy Phoenix v1.8.20 or a later v1.8 release first. " <>
        "Browsers that still run an older phoenix.js client must reload the page"
    )

    {:stop, {:shutdown, :unnumbered}, state}
  end

  defp send_client(state, client_ref, msg) when is_binary(client_ref),
    do: PubSub.broadcast_from!(state.pubsub_server, self(), client_ref, msg)

  defp send_client(_state, client_ref, msg) when is_pid(client_ref),
    do: send(client_ref, msg)

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp window_ms(window_ms), do: trunc(window_ms * 1.5)

  defp schedule_inactive_shutdown(state) do
    if state.shutdown_timer, do: Process.cancel_timer(state.shutdown_timer)
    ref = :erlang.start_timer(state.window_ms, self(), :shutdown_if_inactive)
    %{state | shutdown_timer: ref}
  end
end
