Code.require_file("../../support/http_client.exs", __DIR__)

defmodule Phoenix.Integration.LongPollChannelsTest do
  # TODO: use parameterized tests once we require Elixir 1.18
  use ExUnit.Case

  import ExUnit.CaptureLog

  alias Phoenix.Integration.HTTPClient
  alias Phoenix.Socket.{Broadcast, Message, V1, V2}
  alias __MODULE__.Endpoint

  @moduletag :capture_log
  @port 5808
  @pool_size 1

  Application.put_env(:phoenix, Endpoint,
    https: false,
    http: [port: @port],
    secret_key_base: String.duplicate("abcdefgh", 8),
    server: true,
    drainer: false,
    pubsub_server: __MODULE__
  )

  defmodule RoomChannel do
    use Phoenix.Channel, log_join: :info, log_handle_in: :info

    intercept ["new_msg", "bin_ack"]

    def join(topic, message, socket) do
      Process.register(self(), String.to_atom(topic))
      send(self(), {:after_join, message})
      {:ok, socket}
    end

    def handle_info({:after_join, message}, socket) do
      broadcast(socket, "user_entered", %{user: message["user"]})
      push(socket, "joined", Map.merge(%{status: "connected"}, socket.assigns))
      {:noreply, socket}
    end

    def handle_in("bin", {:binary, _bin}, socket) do
      broadcast!(socket, "bin_ack", %{})
      {:noreply, socket}
    end

    def handle_in("new_msg", message, socket) do
      broadcast!(socket, "new_msg", message)
      {:noreply, socket}
    end

    def handle_in("boom", _message, _socket) do
      raise "boom"
    end

    def handle_in("binary_frames", _message, socket) do
      push(socket, "text_push", %{"body" => "hello world"})
      push(socket, "binary_push", {:binary, <<0xFF, 0xFE>>})
      broadcast!(socket, "binary_broadcast", {:binary, <<0xFD>>})
      {:reply, {:ok, {:binary, <<0xFC>>}}, socket}
    end

    def handle_out(event, payload, socket) do
      push(socket, event, Map.put(payload, "transport", inspect(socket.transport)))
      {:noreply, socket}
    end
  end

  defmodule UserSocketConnectInfo do
    use Phoenix.Socket

    channel "room:*", RoomChannel

    def connect(params, socket, connect_info) do
      unless params["logging"] == "enabled", do: Logger.put_process_level(self(), :none)
      address = Tuple.to_list(connect_info.peer_data.address) |> Enum.join(".")
      trace_context_headers = Enum.into(connect_info.trace_context_headers, %{})
      uri = Map.from_struct(connect_info.uri)
      x_headers = Enum.into(connect_info.x_headers, %{})

      connect_info =
        connect_info
        |> update_in([:peer_data], &Map.put(&1, :address, address))
        |> Map.put(:trace_context_headers, trace_context_headers)
        |> Map.put(:uri, uri)
        |> Map.put(:x_headers, x_headers)

      socket =
        socket
        |> assign(:user_id, params["user_id"])
        |> assign(:connect_info, connect_info)

      {:ok, socket}
    end

    def id(socket) do
      if id = socket.assigns.user_id, do: "user_sockets:#{id}"
    end
  end

  defmodule UserSocket do
    use Phoenix.Socket

    channel "room:*", RoomChannel

    def connect(%{"reject" => "true"}, _socket) do
      :error
    end

    def connect(%{"custom_error" => "true"}, _socket) do
      {:error, :custom}
    end

    # the params of the transport are not for the socket
    def connect(params, _socket)
        when is_map_key(params, "phx:ack") or is_map_key(params, "phx:seq") or
               is_map_key(params, "phx:resume") do
      {:error, :transport_params}
    end

    def connect(params, socket) do
      unless params["logging"] == "enabled", do: Logger.put_process_level(self(), :none)
      {:ok, assign(socket, :user_id, params["user_id"])}
    end

    def resume(%{"reject_resume" => "true"}, _socket, _connect_info), do: :error

    # answers after the plug stopped waiting, which is 200ms in these tests
    def resume(%{"slow_resume" => result} = params, socket, connect_info) do
      Process.sleep(300)
      params = Map.delete(params, "slow_resume")

      if result == "reject",
        do: :error,
        else: resume(params, socket, connect_info)
    end

    def resume(params, socket, _connect_info) do
      {:ok, assign(socket, :resumed_with, params["resumed_with"])}
    end

    def id(socket) do
      if id = socket.assigns.user_id, do: "user_sockets:#{id}"
    end
  end

  defmodule SlowSocket do
    @behaviour Phoenix.Socket.Transport

    def child_spec(_opts), do: :ignore
    def connect(_), do: {:ok, %{}}
    def init(state), do: {:ok, state}

    def handle_in(_message, state) do
      Process.sleep(:infinity)
      {:ok, state}
    end

    def handle_info(_message, state), do: {:ok, state}
    def terminate(_reason, _state), do: :ok
  end

  defmodule Endpoint do
    use Phoenix.Endpoint, otp_app: :phoenix

    socket "/ws", UserSocket,
      longpoll: [
        window_ms: 200,
        pubsub_timeout_ms: 200,
        check_origin: ["//example.com"]
      ]

    socket "/ws/admin", UserSocket,
      longpoll: [
        window_ms: 200,
        pubsub_timeout_ms: 200,
        check_origin: ["//example.com"]
      ]

    socket "/ws/limited", UserSocket,
      longpoll: [
        window_ms: 200,
        pubsub_timeout_ms: 200,
        check_origin: ["//example.com"]
      ],
      max_channels_per_transport: 1

    socket "/ws/parse_limited", UserSocket,
      longpoll: [
        window_ms: 200,
        pubsub_timeout_ms: 200,
        check_origin: ["//example.com"]
      ],
      max_parse_heap_size: 16_000

    socket "/ws/connect_info", UserSocketConnectInfo,
      longpoll: [
        window_ms: 200,
        pubsub_timeout_ms: 200,
        check_origin: ["//example.com"],
        connect_info: [:trace_context_headers, :x_headers, :peer_data, :uri]
      ]

    socket "/ws/slow", SlowSocket,
      longpoll: [
        window_ms: 100,
        pubsub_timeout_ms: 200,
        check_origin: ["//example.com"]
      ]

    socket "/ws/long_window", UserSocket,
      longpoll: [
        window_ms: 5_000,
        pubsub_timeout_ms: 200,
        check_origin: ["//example.com"]
      ]
  end

  setup %{adapter: adapter} do
    config = Application.get_env(:phoenix, Endpoint)
    Application.put_env(:phoenix, Endpoint, Keyword.merge(config, adapter: adapter))
    capture_log(fn -> start_supervised!(Endpoint) end)
    start_supervised!({Phoenix.PubSub, name: __MODULE__, pool_size: @pool_size})
    :ok
  end

  setup config do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(Phoenix.Transports.Session.Supervisor) do
      DynamicSupervisor.terminate_child(Phoenix.Transports.Session.Supervisor, pid)
    end

    {:ok, topic: "room:" <> to_string(config.test)}
  end

  def assert_down(topic) do
    ref = Process.monitor(Process.whereis(:"#{topic}"))
    assert_receive {:DOWN, ^ref, :process, _pid, _}
  end

  @doc """
  Helper method to maintain token session state when making HTTP requests.

  Like phoenix.js, it numbers the messages it sends and acknowledges the ones it
  received, unless the params already have "phx:seq" or "phx:ack".

  Returns a response with body decoded into JSON map.
  """
  def poll(method, path, vsn, params, json \\ nil, headers \\ %{}) do
    {serializer, json} = serializer(vsn, json)

    headers =
      if is_list(json) do
        Map.merge(%{"content-type" => "application/x-ndjson"}, headers)
      else
        Map.merge(%{"content-type" => "application/json"}, headers)
      end

    params = number(method, params)
    body = encode(serializer, json)
    query_string = params |> Map.put("vsn", vsn) |> URI.encode_query()
    url = "http://127.0.0.1:#{@port}#{path}/longpoll?" <> query_string
    {:ok, resp} = HTTPClient.request(method, url, headers, body)
    resp = decode_body(serializer, resp)
    numbered(method, params, json, resp)
    resp
  end

  defp number(:get, %{"token" => token} = params) do
    Map.put_new_lazy(params, "phx:ack", fn ->
      to_string(Process.get({:ack, session_key(token)}, 0))
    end)
  end

  defp number(:post, %{"token" => token} = params) do
    Map.put_new_lazy(params, "phx:seq", fn ->
      to_string(Process.get({:seq, session_key(token)}, 0) + 1)
    end)
  end

  defp number(_method, params), do: params

  defp numbered(:get, %{"token" => token}, _json, %{body: %{"last" => last}})
       when is_integer(last) do
    key = {:ack, session_key(token)}
    Process.put(key, max(Process.get(key, 0), last))
  end

  defp numbered(:post, %{"token" => token, "phx:seq" => seq}, json, %{body: %{"status" => 200}}) do
    count = if is_list(json), do: length(json), else: 1
    key = {:seq, session_key(token)}
    Process.put(key, max(Process.get(key, 0), String.to_integer(seq) + count - 1))
  end

  defp numbered(_method, _params, _json, _resp), do: :ok

  # The pubsub mode signs another token for the same session.
  defp session_key(token) do
    case Phoenix.Token.verify(Endpoint, Atom.to_string(__MODULE__), token) do
      {:ok, {:v1, _id, pid, _topic}} -> pid
      _ -> token
    end
  end

  # Polls until a message matching `fun` arrives and returns all messages received.
  defp poll_until(vsn, session, fun, acc \\ []) do
    resp = poll(:get, "/ws", vsn, session)
    assert resp.body["status"] == 200
    acc = acc ++ resp.body["messages"]
    if Enum.any?(acc, fun), do: acc, else: poll_until(vsn, session, fun, acc)
  end

  defp serializer("2." <> _, json), do: {V2.JSONSerializer, json}
  defp serializer(_, nil), do: {V1.JSONSerializer, nil}

  defp serializer(_, batch) when is_list(batch) do
    {V1.JSONSerializer, for(msg <- batch, do: Map.delete(msg, "join_ref"))}
  end

  defp serializer(_, %{} = json) do
    {V1.JSONSerializer, json}
  end

  defp decode_body(serializer, %{} = resp) do
    resp
    |> update_in([:body], &Phoenix.json_library().decode!(&1))
    |> update_in([:body, "messages"], fn messages ->
      for msg <- messages || [] do
        case msg do
          %{"binary" => base64} -> {:binary, Base.decode64!(base64)}
          text -> serializer.decode!(text, opcode: :text)
        end
      end
    end)
  end

  defp encode(_vsn, nil), do: ""

  defp encode(V2.JSONSerializer = serializer, batch) when is_list(batch) do
    batch
    |> Enum.map(&encode(serializer, &1))
    |> Enum.join("\n")
  end

  defp encode(V2.JSONSerializer, %{} = map) do
    case map["payload"] do
      {:binary, data} ->
        %{"topic" => topic, "event" => event, "join_ref" => join_ref, "ref" => ref} = map
        ref = to_string(ref)
        ref_size = byte_size(ref)
        join_ref = to_string(join_ref)
        join_ref_size = byte_size(join_ref)
        topic_size = byte_size(topic)
        event_size = byte_size(event)

        Base.encode64(<<
          0::size(8),
          join_ref_size::size(8),
          ref_size::size(8),
          topic_size::size(8),
          event_size::size(8),
          join_ref::binary-size(join_ref_size),
          ref::binary-size(ref_size),
          topic::binary-size(topic_size),
          event::binary-size(event_size),
          data::binary
        >>)

      _ ->
        Phoenix.json_library().encode!([
          map["join_ref"],
          map["ref"],
          map["topic"],
          map["event"],
          map["payload"]
        ])
    end
  end

  defp encode(V1.JSONSerializer, %{} = map), do: Phoenix.json_library().encode!(map)

  @doc """
  Joins a long poll socket.

  Returns the long polling session token.

  If the mode is local, the session will point to a local
  process. If the mode is pubsub, the session will use the
  pubsub system.
  """
  def join(
        path,
        topic,
        vsn,
        join_ref,
        mode \\ :local,
        payload \\ %{},
        params \\ %{},
        headers \\ %{}
      )

  def join(path, topic, vsn, join_ref, :local, payload, params, headers) do
    resp = poll(:get, path, vsn, params, %{}, headers)
    assert resp.body["token"]
    assert resp.body["status"] == 410
    assert resp.status == 200

    session = resp.body |> Map.take(["token"]) |> Map.merge(params)

    resp =
      poll(
        :post,
        path,
        vsn,
        session,
        %{
          "topic" => topic,
          "event" => "phx_join",
          "ref" => "1",
          "join_ref" => join_ref,
          "payload" => payload
        },
        headers
      )

    assert resp.body["status"] == 200
    session
  end

  def join(path, topic, vsn, join_ref, :pubsub, payload, params, headers) do
    session = join(path, topic, vsn, join_ref, :local, payload, params, headers)

    {:ok, {:v1, _id, pid, topic}} =
      Phoenix.Token.verify(Endpoint, Atom.to_string(__MODULE__), session["token"])

    %{
      "token" =>
        Phoenix.Token.sign(Endpoint, Atom.to_string(__MODULE__), {:v1, "unknown", pid, topic})
    }
  end

  def join_existing_session(path, session, topic, vsn, ref, join_ref) do
    resp =
      poll(:post, path, vsn, session, %{
        "topic" => topic,
        "event" => "phx_join",
        "ref" => ref,
        "join_ref" => join_ref,
        "payload" => %{}
      })

    assert resp.body["status"] == 200
    resp
  end

  # Makes the session wait before it handles its next flush.
  #
  # The caller receives `{:flush_blocked, server, release}` once the session
  # waits. The session continues when it receives `release`.
  defp block_next_flush(session) do
    {:ok, {:v1, _id, server, _topic}} =
      Phoenix.Token.verify(Endpoint, Atom.to_string(__MODULE__), session["token"])

    parent = self()
    release = make_ref()

    :sys.install(
      server,
      {fn
         _state, {:in, flush}, _proc_state when elem(flush, 0) == :flush ->
           send(parent, {:flush_blocked, server, release})

           receive do
             ^release -> :done
           end

         state, _event, _proc_state ->
           state
       end, nil}
    )
  end

  defp await_expired(server, retries \\ 200) do
    {:messages, messages} = Process.info(server, :messages)

    cond do
      Enum.any?(messages, &match?({:expired, _client_ref, _ref}, &1)) ->
        :ok

      retries == 0 ->
        flunk("the listen did not expire")

      true ->
        Process.sleep(5)
        await_expired(server, retries - 1)
    end
  end

  defp drain_until(path, vsn, session, fun) do
    resp = poll(:get, path, vsn, session)
    assert resp.body["status"] == 200

    if Enum.any?(resp.body["messages"], fun) do
      resp.body["last"]
    else
      drain_until(path, vsn, session, fun)
    end
  end

  defp await_pending_poll(session, retries \\ 200) do
    {:ok, {:v1, _id, server, _topic}} =
      Phoenix.Token.verify(Endpoint, Atom.to_string(__MODULE__), session["token"])

    cond do
      match?({:poll, _, _}, :sys.get_state(server).client) ->
        :ok

      retries == 0 ->
        flunk("the listen did not register with the session")

      true ->
        Process.sleep(5)
        await_pending_poll(session, retries - 1)
    end
  end

  for %{adapter: adapter} <- [
        %{adapter: Bandit.PhoenixAdapter},
        %{adapter: Phoenix.Endpoint.Cowboy2Adapter}
      ] do
    describe "adapter: #{inspect(adapter)}" do
      @describetag adapter: adapter

      for mode <- [:local, :pubsub] do
        @mode mode
        @vsn "1.0.0"

        test "#{@mode}: joins and poll messages" do
          session = join("/ws", "room:lobby", @vsn, "1", @mode)

          # pull messages
          resp = poll(:get, "/ws", @vsn, session)
          assert resp.body["status"] == 200

          [phx_reply, user_entered, status_msg] = resp.body["messages"]

          assert phx_reply == %Message{
                   event: "phx_reply",
                   payload: %{"response" => %{}, "status" => "ok"},
                   ref: "1",
                   topic: "room:lobby"
                 }

          assert %Message{
                   event: "joined",
                   payload: %{"status" => "connected", "user_id" => nil},
                   ref: nil,
                   join_ref: nil,
                   topic: "room:lobby"
                 } = status_msg

          assert user_entered == %Message{
                   event: "user_entered",
                   payload: %{"user" => nil},
                   ref: nil,
                   join_ref: nil,
                   topic: "room:lobby"
                 }

          # poll without messages sends 204 no_content
          resp = poll(:get, "/ws", @vsn, session)
          assert resp.body["status"] == 204
        end

        test "#{@mode}: rejects the 101st channel join by default" do
          prefix = "room:limit-#{System.unique_integer([:positive])}"
          first_topic = "#{prefix}-1"
          session = join("/ws", first_topic, @vsn, "1", @mode)

          for index <- 1..100 do
            topic = "#{prefix}-#{index}"

            if index > 1 do
              join_existing_session(
                "/ws",
                session,
                topic,
                @vsn,
                to_string(index),
                to_string(index)
              )
            end

            resp = poll(:get, "/ws", @vsn, session)
            assert resp.body["status"] == 200

            assert [
                     %Message{
                       event: "phx_reply",
                       payload: %{"response" => %{}, "status" => "ok"},
                       topic: ^topic
                     },
                     %Message{
                       event: "user_entered",
                       payload: %{"user" => nil},
                       topic: ^topic
                     },
                     %Message{
                       event: "joined",
                       payload: %{"status" => "connected", "user_id" => nil},
                       topic: ^topic
                     }
                   ] = resp.body["messages"]
          end

          overflow_topic = "#{prefix}-101"
          resp = join_existing_session("/ws", session, overflow_topic, @vsn, "101", "101")
          assert resp.body["status"] == 200

          resp = poll(:get, "/ws", @vsn, session)
          assert resp.body["status"] == 200

          assert [
                   %Message{
                     event: "phx_reply",
                     payload: %{
                       "response" => %{"reason" => "too many channels joined"},
                       "status" => "error"
                     },
                     ref: "101",
                     topic: ^overflow_topic
                   }
                 ] = resp.body["messages"]
        end

        test "#{@mode}: closes the socket when a message needs more than max_parse_heap_size" do
          topic = "room:parse-limited-#{System.unique_integer([:positive])}"

          session =
            join("/ws/parse_limited", topic, @vsn, "1", @mode, %{}, %{"logging" => "enabled"})

          %{transport_pid: server} = :sys.get_state(Process.whereis(String.to_atom(topic)))
          ref = Process.monitor(server)

          resp =
            poll(:post, "/ws/parse_limited", @vsn, session, %{
              "topic" => topic,
              "event" => "new_msg",
              "ref" => "2",
              "payload" => %{"body" => "hi!"}
            })

          assert resp.body["status"] == 200

          log =
            ExUnit.CaptureLog.capture_log(fn ->
              # Decoding 300_000 integers needs more than 16_000 words
              poll(:post, "/ws/parse_limited", @vsn, session, %{
                "topic" => topic,
                "event" => "new_msg",
                "ref" => "3",
                "payload" => %{"body" => List.duplicate(1, 300_000)}
              })

              assert_receive {:DOWN, ^ref, :process, ^server, {:shutdown, :max_parse_heap_size}},
                             5_000
            end)

          assert log =~ "needs more memory to decode than :max_parse_heap_size allows"
          assert poll(:post, "/ws/parse_limited", @vsn, session).body["status"] == 410
        end

        test "#{@mode}: honors max_channels_per_transport given to socket/3" do
          prefix = "room:limited-#{System.unique_integer([:positive])}"
          first_topic = "#{prefix}-1"
          session = join("/ws/limited", first_topic, @vsn, "1", @mode)

          resp = poll(:get, "/ws/limited", @vsn, session)
          assert resp.body["status"] == 200

          assert [
                   %Message{
                     event: "phx_reply",
                     payload: %{"response" => %{}, "status" => "ok"},
                     topic: ^first_topic
                   },
                   %Message{event: "user_entered", topic: ^first_topic},
                   %Message{event: "joined", topic: ^first_topic}
                 ] = resp.body["messages"]

          overflow_topic = "#{prefix}-2"
          resp = join_existing_session("/ws/limited", session, overflow_topic, @vsn, "2", "2")
          assert resp.body["status"] == 200

          resp = poll(:get, "/ws/limited", @vsn, session)
          assert resp.body["status"] == 200

          assert [
                   %Message{
                     event: "phx_reply",
                     payload: %{
                       "response" => %{"reason" => "too many channels joined"},
                       "status" => "error"
                     },
                     ref: "2",
                     topic: ^overflow_topic
                   }
                 ] = resp.body["messages"]
        end

        test "#{@mode}: transport x_headers are extracted to the socket connect_info" do
          session =
            join("/ws/connect_info", "room:lobby", @vsn, "1", @mode, %{}, %{}, %{
              "x-application" => "Phoenix"
            })

          # pull messages
          resp = poll(:get, "/ws/connect_info", @vsn, session)
          assert resp.body["status"] == 200

          [_phx_reply, _user_entered, status_msg] = resp.body["messages"]

          assert %{"connect_info" => %{"x_headers" => %{"x-application" => "Phoenix"}}} =
                   status_msg.payload
        end

        test "#{@mode}: transport trace_context_headers are extracted to the socket connect_info" do
          ctx_headers = %{
            "traceparent" => "00-0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331-01",
            "tracestate" => "congo=t61rcWkgMz"
          }

          session =
            join("/ws/connect_info", "room:lobby", @vsn, "1", @mode, %{}, %{}, ctx_headers)

          # pull messages
          resp = poll(:get, "/ws/connect_info", @vsn, session)
          assert resp.body["status"] == 200

          [_phx_reply, _user_entered, status_msg] = resp.body["messages"]

          assert %{"connect_info" => %{"trace_context_headers" => ^ctx_headers}} =
                   status_msg.payload
        end

        test "#{@mode}: transport peer_data is extracted to the socket connect_info" do
          session =
            join("/ws/connect_info", "room:lobby", @vsn, "1", @mode, %{}, %{}, %{
              "x-application" => "Phoenix"
            })

          # pull messages
          resp = poll(:get, "/ws/connect_info", @vsn, session)
          assert resp.body["status"] == 200

          [_phx_reply, _user_entered, status_msg] = resp.body["messages"]

          assert %{"connect_info" => %{"peer_data" => %{"address" => "127.0.0.1"}}} =
                   status_msg.payload
        end

        test "#{@mode}: transport uri is extracted to the socket connect_info" do
          session =
            join("/ws/connect_info", "room:lobby", @vsn, "1", @mode, %{}, %{}, %{
              "x-application" => "Phoenix"
            })

          # pull messages
          resp = poll(:get, "/ws/connect_info", @vsn, session)
          assert resp.body["status"] == 200

          [_phx_reply, _user_entered, status_msg] = resp.body["messages"]
          query = "vsn=#{@vsn}"

          assert %{
                   "connect_info" => %{
                     "uri" => %{
                       "host" => "127.0.0.1",
                       "path" => "/ws/connect_info/longpoll",
                       "query" => ^query,
                       "scheme" => "http"
                     }
                   }
                 } = status_msg.payload
        end

        test "#{@mode}: publishing events" do
          Phoenix.PubSub.subscribe(__MODULE__, "room:lobby")
          session = join("/ws", "room:lobby", @vsn, "1", @mode)

          # Publish successfully
          resp =
            poll(:post, "/ws", @vsn, session, %{
              "topic" => "room:lobby",
              "event" => "new_msg",
              "ref" => "1",
              # no join_ref required on regular messages
              "payload" => %{"body" => "hi!"}
            })

          assert resp.body["status"] == 200
          assert_receive %Broadcast{event: "new_msg", payload: %{"body" => "hi!"}}

          # Get published message
          resp = poll(:get, "/ws", @vsn, session)
          assert resp.body["status"] == 200

          assert List.last(resp.body["messages"]) == %Message{
                   event: "new_msg",
                   payload: %{"transport" => ":longpoll", "body" => "hi!"},
                   ref: nil,
                   join_ref: nil,
                   topic: "room:lobby"
                 }

          # Publish event to an unjoined room
          capture_log(fn ->
            Phoenix.PubSub.subscribe(__MODULE__, "room:private-room")

            resp =
              poll(:post, "/ws", @vsn, session, %{
                "topic" => "room:private-room",
                "event" => "new_msg",
                "ref" => "12300",
                "payload" => %{"body" => "this method shouldn't send!'"}
              })

            assert resp.body["status"] == 200
            refute_receive %Broadcast{event: "new_msg"}

            # Get join error
            resp = poll(:get, "/ws", @vsn, session)
            assert resp.body["status"] == 200

            assert List.last(resp.body["messages"]) == %Message{
                     join_ref: nil,
                     event: "phx_reply",
                     payload: %{
                       "response" => %{"reason" => "unmatched topic"},
                       "status" => "error"
                     },
                     ref: "12300",
                     topic: "room:private-room"
                   }
          end)
        end

        test "#{@mode}: no join_ref is required on non-join messages" do
          vsn = "2.0.0"
          Phoenix.PubSub.subscribe(__MODULE__, "room:lobby")
          session = join("/ws", "room:lobby", vsn, "1", @mode)

          resp =
            poll(:post, "/ws", vsn, session, %{
              "topic" => "room:lobby",
              "event" => "new_msg",
              "ref" => "2",
              "payload" => %{"body" => "hi!"}
            })

          assert resp.body["status"] == 200
          assert_receive %Broadcast{event: "new_msg", payload: %{"body" => "hi!"}}
        end

        test "#{@mode}: rejects requests without message numbers" do
          vsn = "2.0.0"
          session = join("/ws", "room:lobby", vsn, "1", @mode)
          # clients before Phoenix v1.8.20 neither acknowledge nor number their messages
          url = "http://127.0.0.1:#{@port}/ws/longpoll?" <> URI.encode_query(session)

          log =
            capture_log(fn ->
              {:ok, resp} = HTTPClient.request(:get, url, %{}, "")
              assert Phoenix.json_library().decode!(resp.body)["status"] == 410

              headers = %{"content-type" => "application/x-ndjson"}
              {:ok, resp} = HTTPClient.request(:post, url, headers, "[]")
              assert Phoenix.json_library().decode!(resp.body)["status"] == 410
            end)

          assert log =~ "rejected a GET request without the phx:ack parameter"
          assert log =~ "rejected a POST request without the phx:seq parameter"
        end

        test "#{@mode}: stops when a node forwards requests without message numbers" do
          # nodes before Phoenix v1.8.20 forward requests without the numbers
          for {topic, request} <- [
                {"room:flush", {:flush, self(), make_ref()}},
                {"room:dispatch", {:dispatch, self(), {"[]", :text}, make_ref()}}
              ] do
            # the socket only logs when we enable it
            params = %{"logging" => "enabled"}
            session = join("/ws", topic, "2.0.0", "1", @mode, %{}, params)

            {:ok, {:v1, _id, server, _topic}} =
              Phoenix.Token.verify(Endpoint, Atom.to_string(__MODULE__), session["token"])

            ref = Process.monitor(server)

            log =
              capture_log(fn ->
                send(server, request)
                assert_receive {:DOWN, ^ref, :process, ^server, {:shutdown, :unnumbered}}
              end)

            assert log =~ "received a long-poll request without message numbers"
          end
        end

        test "#{@mode}: resends messages until the client acknowledges them" do
          vsn = "2.0.0"

          # new sessions tell clients that they keep messages
          resp = poll(:get, "/ws", vsn, %{})
          assert resp.body["status"] == 410
          assert resp.body["last"] == 0

          session = join("/ws", "room:lobby", vsn, "1", @mode)
          resp = poll(:get, "/ws", vsn, Map.put(session, "phx:ack", "0"))
          assert resp.body["status"] == 200
          assert [_reply, _user_entered, _joined] = messages = resp.body["messages"]
          assert resp.body["last"] == 3

          # the response got lost, so the client polls with the previous ack
          resp = poll(:get, "/ws", vsn, Map.put(session, "phx:ack", "0"))
          assert resp.body["status"] == 200
          assert resp.body["messages"] == messages
          assert resp.body["last"] == 3

          # new messages are sent with the ones the client did not acknowledge
          Endpoint.broadcast("room:lobby", "new_msg", %{"body" => "hi"})
          Process.sleep(50)
          resp = poll(:get, "/ws", vsn, Map.put(session, "phx:ack", "2"))
          assert [%Message{event: "joined"}, %Message{event: "new_msg"}] = resp.body["messages"]
          assert resp.body["last"] == 4

          # a late poll acknowledging fewer messages does not bring back dropped ones
          resp = poll(:get, "/ws", vsn, Map.put(session, "phx:ack", "1"))
          assert [%Message{event: "joined"}, %Message{event: "new_msg"}] = resp.body["messages"]

          # without messages, the last message is the acknowledged one
          resp = poll(:get, "/ws", vsn, Map.put(session, "phx:ack", "4"))
          assert resp.body["status"] == 204
          assert resp.body["last"] == 4
        end

        test "#{@mode}: ignores acknowledgements of messages we did not send" do
          vsn = "2.0.0"
          session = join("/ws", "room:lobby", vsn, "1", @mode)

          {:ok, {:v1, _id, server, _topic}} =
            Phoenix.Token.verify(Endpoint, Atom.to_string(__MODULE__), session["token"])

          Process.sleep(50)
          ref = make_ref()
          send(server, {:flush, self(), ref, 100})
          assert_receive {:messages, [_reply, _user_entered, _joined], ^ref, 3}
        end

        test "#{@mode}: closes when the client keeps polling without acknowledging" do
          vsn = "2.0.0"
          session = join("/ws", "room:lobby", vsn, "1", @mode)

          # the window is 200ms, so the client must acknowledge messages within 300ms
          statuses =
            for _ <- 1..8 do
              Process.sleep(100)
              poll(:get, "/ws", vsn, Map.put(session, "phx:ack", "0")).body["status"]
            end

          assert [200, 200 | _] = statuses
          assert List.last(statuses) == 410
        end

        test "#{@mode}: closes when the client acknowledges slower than messages arrive" do
          vsn = "2.0.0"
          session = join("/ws", "room:lobby", vsn, "1", @mode)

          statuses =
            for ack <- 0..11 do
              for _ <- 1..5, do: Endpoint.broadcast!("room:lobby", "new_msg", %{"body" => "hi"})
              Process.sleep(100)
              poll(:get, "/ws", vsn, Map.put(session, "phx:ack", "#{ack}")).body["status"]
            end

          assert [200, 200 | _] = statuses
          assert List.last(statuses) == 410
        end

        test "#{@mode}: drops messages the client sends again" do
          vsn = "2.0.0"
          Phoenix.PubSub.subscribe(__MODULE__, "room:lobby")
          session = join("/ws", "room:lobby", vsn, "1", @mode)

          message = fn body ->
            %{
              "topic" => "room:lobby",
              "event" => "new_msg",
              "ref" => body,
              "payload" => %{"body" => body}
            }
          end

          resp = poll(:post, "/ws", vsn, Map.put(session, "phx:seq", "2"), [message.("a")])
          # the seq tells the client that we drop messages it sends again
          assert resp.body["status"] == 200
          assert resp.body["seq"] == 2
          assert_receive %Broadcast{event: "new_msg", payload: %{"body" => "a"}}

          # the response got lost, so the client sends the message again with the next one
          batch = [message.("a"), message.("b")]
          resp = poll(:post, "/ws", vsn, Map.put(session, "phx:seq", "2"), batch)
          assert resp.body["status"] == 200
          assert_receive %Broadcast{event: "new_msg", payload: %{"body" => "b"}}
          refute_received %Broadcast{event: "new_msg", payload: %{"body" => "a"}}
        end

        test "#{@mode}: closes when messages arrive out of order" do
          vsn = "2.0.0"
          session = join("/ws", "room:lobby", vsn, "1", @mode)

          message = %{
            "topic" => "room:lobby",
            "event" => "new_msg",
            "ref" => "1",
            "payload" => %{"body" => "a"}
          }

          # the join was message 1, so message 3 means we lost message 2
          resp = poll(:post, "/ws", vsn, Map.put(session, "phx:seq", "3"), [message])
          assert resp.body["status"] == 200

          resp = poll(:get, "/ws", vsn, Map.put(session, "phx:ack", "0"))
          assert resp.body["status"] == 410
        end

        test "#{@mode}: checks the socket when the client resumes" do
          vsn = "2.0.0"
          session = join("/ws", "room:lobby", vsn, "1", @mode)

          params =
            Map.merge(session, %{"phx:ack" => "0", "phx:resume" => "1", "resumed_with" => "a"})

          resp = poll(:get, "/ws", vsn, params)
          assert resp.body["status"] == 200
          assert [_reply, _user_entered, _joined] = resp.body["messages"]

          # the channel keeps running
          assert Process.whereis(:"room:lobby")

          # the resume callback assigns resumed_with, which channels joined afterwards
          # push with their joined message
          join_existing_session("/ws", session, "room:resumed", vsn, "2", "2")
          messages = poll_until(vsn, session, &match?(%Message{event: "joined"}, &1))

          assert %Message{payload: %{"resumed_with" => "a"}} =
                   Enum.find(messages, &match?(%Message{event: "joined"}, &1))
        end

        test "#{@mode}: answers the poll that resumes without waiting for messages" do
          vsn = "2.0.0"
          session = join("/ws", "room:lobby", vsn, "1", @mode)
          resp = poll(:get, "/ws", vsn, Map.put(session, "phx:ack", "0"))
          assert resp.body["last"] == 3

          # the client reports that it recovered once it has the answer
          params = Map.merge(session, %{"phx:ack" => "3", "phx:resume" => "1"})
          {time, resp} = :timer.tc(fn -> poll(:get, "/ws", vsn, params) end)
          assert resp.body["status"] == 204
          assert resp.body["last"] == 3
          # other polls wait 200ms for messages in these tests
          assert time < 200_000

          # the session does not notify the poll anymore
          Endpoint.broadcast("room:lobby", "new_msg", %{"body" => "hi"})
          resp = poll(:get, "/ws", vsn, Map.put(session, "phx:ack", "3"))
          assert [%Message{event: "new_msg"}] = resp.body["messages"]
        end

        test "#{@mode}: does not send messages when a slow resume is rejected" do
          vsn = "2.0.0"
          session = join("/ws", "room:lobby", vsn, "1", @mode)

          params =
            Map.merge(session, %{"phx:ack" => "0", "phx:resume" => "1", "slow_resume" => "reject"})

          resp = poll(:get, "/ws", vsn, params)
          assert resp.body["status"] == 204
          assert resp.body["messages"] == []
          assert_down("room:lobby")

          resp = poll(:get, "/ws", vsn, Map.put(session, "phx:ack", "0"))
          assert resp.body["status"] == 410
        end

        test "#{@mode}: sends messages when a slow resume is accepted" do
          vsn = "2.0.0"
          session = join("/ws", "room:lobby", vsn, "1", @mode)

          params =
            Map.merge(session, %{"phx:ack" => "0", "phx:resume" => "1", "slow_resume" => "accept"})

          resp = poll(:get, "/ws", vsn, params)
          assert resp.body["status"] == 200
          assert [_reply, _user_entered, _joined] = resp.body["messages"]
        end

        test "#{@mode}: stops the socket when it rejects the resume" do
          vsn = "2.0.0"
          session = join("/ws", "room:lobby", vsn, "1", @mode)

          params =
            Map.merge(session, %{"phx:ack" => "0", "phx:resume" => "1", "reject_resume" => "true"})

          resp = poll(:get, "/ws", vsn, params)
          assert resp.body["status"] == 410
          refute resp.body["token"]
          assert_down("room:lobby")

          # the client starts a new session
          resp = poll(:get, "/ws", vsn, Map.put(session, "phx:ack", "0"))
          assert resp.body["status"] == 410
          assert resp.body["token"]
        end

        test "#{@mode}: lonpoll publishing batch events on v2 protocol" do
          vsn = "2.0.0"
          Phoenix.PubSub.subscribe(__MODULE__, "room:lobby")
          session = join("/ws", "room:lobby", vsn, "1", @mode)

          # Publish successfully
          resp =
            poll(:post, "/ws", vsn, session, [
              %{
                "topic" => "room:lobby",
                "event" => "new_msg",
                "ref" => "2",
                "join_ref" => "1",
                "payload" => %{"body" => "hi1"}
              },
              %{
                "topic" => "room:lobby",
                "event" => "new_msg",
                "ref" => "3",
                "join_ref" => "1",
                "payload" => %{"body" => "hi2"}
              },
              %{
                "topic" => "room:lobby",
                "event" => "new_msg",
                "ref" => "stale",
                "join_ref" => "stale",
                "payload" => %{"body" => "stale"}
              }
            ])

          assert resp.body["status"] == 200
          assert_receive %Broadcast{event: "new_msg", payload: %{"body" => "hi1"}}
          assert_receive %Broadcast{event: "new_msg", payload: %{"body" => "hi2"}}
          refute_receive %Broadcast{event: "new_msg", payload: %{"body" => "stale"}}

          # Publish base64 binary successfully
          resp =
            poll(:post, "/ws", vsn, session, [
              %{
                "topic" => "room:lobby",
                "event" => "bin",
                "join_ref" => "1",
                "ref" => "4",
                "payload" => {:binary, <<1, 2, 3>>}
              },
              %{
                "topic" => "room:lobby",
                "event" => "new_msg",
                "ref" => "5",
                "join_ref" => "1",
                "payload" => %{"body" => "hi3"}
              }
            ])

          assert resp.body["status"] == 200
          assert_receive %Broadcast{event: "bin_ack", payload: %{}}
          assert_receive %Broadcast{event: "new_msg", payload: %{"body" => "hi3"}}

          # Get published message
          resp = poll(:get, "/ws", vsn, session)
          assert resp.body["status"] == 200

          assert [
                   _phx_reply,
                   _user_entered,
                   _joined,
                   %Message{
                     topic: "room:lobby",
                     event: "new_msg",
                     payload: %{"body" => "hi1", "transport" => ":longpoll"},
                     ref: nil,
                     join_ref: "1"
                   },
                   %Message{
                     topic: "room:lobby",
                     event: "new_msg",
                     payload: %{"body" => "hi2", "transport" => ":longpoll"},
                     ref: nil,
                     join_ref: "1"
                   },
                   %Message{
                     topic: "room:lobby",
                     event: "bin_ack",
                     payload: %{"transport" => ":longpoll"},
                     ref: nil,
                     join_ref: "1"
                   },
                   %Message{
                     topic: "room:lobby",
                     event: "new_msg",
                     payload: %{"body" => "hi3", "transport" => ":longpoll"},
                     ref: nil,
                     join_ref: "1"
                   }
                 ] = resp.body["messages"]
        end

        test "#{@mode}: shuts down after timeout" do
          session = join("/ws", "room:lobby", @vsn, "1", @mode)

          channel = Process.whereis(:"room:lobby")
          assert channel
          Process.monitor(channel)

          assert_receive({:DOWN, _, :process, ^channel, {:shutdown, :inactive}}, 5000)
          resp = poll(:post, "/ws", @vsn, session)
          assert resp.body["status"] == 410
        end

        test "#{@mode}: listen gets messages flushed after its window with the next poll" do
          vsn = "2.0.0"
          session = Map.put(join("/ws", "room:lobby", vsn, "1", @mode), "phx:ack", "0")
          block_next_flush(session)

          listen = Task.async(fn -> poll(:get, "/ws", vsn, session) end)
          assert_receive {:flush_blocked, server, release}

          # the listen does not wait for the session, which keeps the messages it sends
          await_expired(server)
          assert Task.await(listen).body["status"] == 204
          send(server, release)

          resp = poll(:get, "/ws", vsn, session)
          assert [%Message{event: "phx_reply"}, _user_entered, _joined] = resp.body["messages"]
          assert resp.body["last"] == 3
        end

        test "#{@mode}: answers a waiting poll with 410 when its session disconnects", %{
          topic: topic
        } do
          vsn = "2.0.0"
          session = join("/ws/long_window", topic, vsn, "1", @mode, %{}, %{"user_id" => "457"})

          last =
            drain_until("/ws/long_window", vsn, session, &match?(%Message{event: "joined"}, &1))

          waiting = Map.put(session, "phx:ack", to_string(last))

          listen = Task.async(fn -> poll(:get, "/ws/long_window", vsn, waiting) end)
          await_pending_poll(session)

          Endpoint.broadcast("user_sockets:457", "disconnect", %{})

          resp = Task.await(listen, 1_000)
          assert resp.body["status"] == 410
        end
      end

      test "does not pass the params of the transport to the socket" do
        # UserSocket.connect/2 rejects these params. If they reached the socket,
        # the transport would answer 403 instead of starting a session.
        params = %{"phx:ack" => "0", "phx:seq" => "1", "phx:resume" => "1"}
        resp = poll(:get, "/ws", "2.0.0", params)
        assert resp.body["status"] == 410
        assert resp.body["token"]
      end

      test "publish responds with 408 when transport_dispatch times out" do
        resp = poll(:get, "/ws/slow", "2.0.0", %{}, nil)
        assert resp.body["status"] == 410
        assert resp.status == 200

        session = Map.take(resp.body, ["token"])

        resp =
          poll(:post, "/ws/slow", "2.0.0", session, [
            %{
              "topic" => "room:lobby",
              "event" => "ping",
              "ref" => "1",
              "join_ref" => "1",
              "payload" => %{}
            }
          ])

        assert resp.status == 200
        assert resp.body["status"] == 408
      end

      test "ignores ndjson batch entries after the first 100", %{topic: topic} do
        vsn = "2.0.0"
        join_ref = "1"
        session = join("/ws", topic, vsn, join_ref)
        Phoenix.PubSub.subscribe(__MODULE__, topic)

        messages =
          for n <- 1..101 do
            %{
              "topic" => topic,
              "event" => "new_msg",
              "ref" => to_string(n + 1),
              "join_ref" => join_ref,
              "payload" => %{"body" => "msg#{n}"}
            }
          end

        resp = poll(:post, "/ws", vsn, session, messages)
        assert resp.body["status"] == 200

        new_msg_bodies =
          for _ <- 1..100 do
            assert_receive %Broadcast{event: "new_msg", payload: %{"body" => body}}
            body
          end

        assert new_msg_bodies == for(n <- 1..100, do: "msg#{n}")
        refute_receive %Broadcast{event: "new_msg", payload: %{"body" => "msg101"}}
      end

      test "sends binary frames base64-encoded next to text frames", %{topic: topic} do
        vsn = "2.0.0"
        session = join("/ws", topic, vsn, "1")

        resp =
          poll(:post, "/ws", vsn, session, %{
            "topic" => topic,
            "event" => "binary_frames",
            "ref" => "2",
            "join_ref" => "1",
            "payload" => %{}
          })

        assert resp.body["status"] == 200

        # the channel sends the reply last, so all frames are buffered once it arrives
        messages =
          poll_until(vsn, session, &match?({:binary, <<1, _::binary>>}, &1))
          |> Enum.drop_while(&(not match?(%Message{event: "text_push"}, &1)))

        {:socket_push, :binary, push} =
          V2.JSONSerializer.encode!(%Message{
            join_ref: "1",
            topic: topic,
            event: "binary_push",
            payload: {:binary, <<0xFF, 0xFE>>}
          })

        {:socket_push, :binary, broadcast} =
          V2.JSONSerializer.fastlane!(%Broadcast{
            topic: topic,
            event: "binary_broadcast",
            payload: {:binary, <<0xFD>>}
          })

        {:socket_push, :binary, reply} =
          V2.JSONSerializer.encode!(%Phoenix.Socket.Reply{
            join_ref: "1",
            ref: "2",
            topic: topic,
            status: :ok,
            payload: {:binary, <<0xFC>>}
          })

        assert [
                 %Message{event: "text_push", payload: %{"body" => "hello world"}},
                 {:binary, ^push},
                 {:binary, ^broadcast},
                 {:binary, ^reply}
               ] = messages
      end
    end

    for {serializer, vsn, join_ref} <- [
          {V1.JSONSerializer, "1.0.0", nil},
          {V2.JSONSerializer, "2.0.0", "1"}
        ] do
      @vsn vsn
      @join_ref join_ref

      describe "adapter: #{inspect(adapter)} - with #{vsn} serializer #{inspect(serializer)}" do
        @describetag adapter: adapter

        test "refuses connects that error with 403 response" do
          resp = poll(:get, "/ws", @vsn, %{"reject" => "true"}, %{})
          assert resp.body["status"] == 403

          resp = poll(:get, "/ws", @vsn, %{"custom_error" => "true"}, %{})
          assert resp.body["status"] == 403
        end

        test "refuses unallowed origins" do
          capture_log(fn ->
            resp = poll(:get, "/ws", @vsn, %{}, nil, %{"origin" => "https://example.com"})
            assert resp.body["status"] == 410

            resp = poll(:get, "/ws", @vsn, %{}, nil, %{"origin" => "http://notallowed.com"})
            assert resp.body["status"] == 403
          end)
        end

        test "filter params on join" do
          log =
            capture_log(fn ->
              join(
                "/ws",
                "room:lobby",
                @vsn,
                @join_ref,
                :local,
                %{"foo" => "bar", "password" => "shouldnotshow"},
                %{"logging" => "enabled"}
              )
            end)

          assert log =~ "Parameters: %{\"foo\" => \"bar\", \"password\" => \"[FILTERED]\"}"
        end

        test "sends phx_error if a channel server abnormally exits", %{topic: topic} do
          session = join("/ws", topic, @vsn, @join_ref)

          capture_log(fn ->
            resp =
              poll(:post, "/ws", @vsn, session, %{
                "topic" => topic,
                "event" => "boom",
                "ref" => @join_ref,
                "join_ref" => @join_ref,
                "payload" => %{}
              })

            assert resp.body["status"] == 200
            assert resp.status == 200
          end)

          assert_down(topic)

          resp = poll(:get, "/ws", @vsn, session)
          [_phx_reply, _user_entered, _joined, chan_error] = resp.body["messages"]

          assert chan_error == %Message{
                   event: "phx_error",
                   payload: %{"reason" => "channel_crash"},
                   topic: topic,
                   ref: @join_ref,
                   join_ref: @join_ref
                 }
        end

        test "ignores stale join refs and accepts a nil join ref on phx_leave" do
          session = join("/ws", "room:lobby", @vsn, @join_ref)

          resp =
            poll(:post, "/ws", @vsn, session, %{
              "topic" => "room:lobby",
              "event" => "phx_leave",
              "join_ref" => "stale",
              "ref" => "stale",
              "payload" => %{}
            })

          assert resp.body["status"] == 200
          assert resp.status == 200

          resp =
            poll(:post, "/ws", @vsn, session, %{
              "topic" => "room:lobby",
              "event" => "phx_leave",
              "ref" => "2",
              "payload" => %{}
            })

          assert resp.body["status"] == 200
          assert resp.status == 200

          resp = poll(:get, "/ws", @vsn, session)
          [_phx_reply, _joined, _user_entered, _leave_reply, phx_close] = resp.body["messages"]

          assert phx_close == %Message{
                   event: "phx_close",
                   payload: %{},
                   ref: @join_ref,
                   join_ref: @join_ref,
                   topic: "room:lobby"
                 }
        end

        test "shuts down when receiving disconnect broadcasts on socket's id" do
          resp = poll(:get, "/ws", @vsn, %{"user_id" => "456"}, %{})
          session = Map.take(resp.body, ["token"])

          for topic <- ["room:lpdisconnect1", "room:lpdisconnect2"] do
            poll(:post, "/ws", @vsn, session, %{
              "topic" => topic,
              "event" => "phx_join",
              "ref" => "1",
              "payload" => %{}
            })
          end

          chan1 = Process.whereis(:"room:lpdisconnect1")
          assert chan1
          chan2 = Process.whereis(:"room:lpdisconnect2")
          assert chan2
          Process.monitor(chan1)
          Process.monitor(chan2)

          Endpoint.broadcast("user_sockets:456", "disconnect", %{})

          assert_receive {:DOWN, _, :process, ^chan1, {:shutdown, :disconnected}}
          assert_receive {:DOWN, _, :process, ^chan2, {:shutdown, :disconnected}}

          poll(:get, "/ws", @vsn, session)
          assert resp.body["status"] == 410
        end

        test "refuses non-matching versions" do
          log =
            capture_log(fn ->
              resp =
                poll(:get, "/ws", "123.1.1", %{}, nil, %{"origin" => "https://example.com"})

              assert resp.body["status"] == 403
            end)

          assert log =~
                   "The client's requested transport version \"123.1.1\" does not match server's version"
        end

        test "forces application/json content-type" do
          session = join("/ws", "room:lobby", @vsn, @join_ref)

          resp =
            poll(
              :post,
              "/ws",
              @vsn,
              session,
              %{
                "topic" => "room:lobby",
                "event" => "phx_leave",
                "ref" => "2",
                "join_ref" => @join_ref,
                "payload" => %{}
              },
              %{"content-type" => ""}
            )

          assert resp.body["status"] == 200
          assert resp.status == 200
        end
      end
    end
  end
end
