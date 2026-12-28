System.put_env("ENDPOINT_TEST_HOST", "example.com")
System.put_env("ENDPOINT_TEST_PORT", "80")
System.put_env("ENDPOINT_TEST_ASSET_HOST", "assets.example.com")
System.put_env("ENDPOINT_TEST_ASSET_PORT", "443")

defmodule Phoenix.Endpoint.EndpointTest do
  use ExUnit.Case, async: true
  use RouterHelper

  import ExUnit.CaptureLog

  @config [
    url: [host: {:system, "ENDPOINT_TEST_HOST"}, path: "/api"],
    static_url: [host: "static.example.com"],
    server: false,
    http: [port: 80],
    https: [port: 443],
    force_ssl: [subdomains: true],
    cache_manifest_skip_vsn: false,
    cache_static_manifest: "../../../../test/fixtures/digest/compile/cache_manifest.json",
    pubsub_server: :endpoint_pub
  ]

  Application.put_env(:phoenix, __MODULE__.Endpoint, @config)

  defmodule Endpoint do
    use Phoenix.Endpoint, otp_app: :phoenix

    # Assert endpoint variables
    assert @otp_app == :phoenix
    assert code_reloading? == false
    assert debug_errors? == false
  end

  defmodule NoConfigEndpoint do
    use Phoenix.Endpoint, otp_app: :phoenix
  end

  defmodule SystemTupleEndpoint do
    use Phoenix.Endpoint, otp_app: :phoenix
  end

  defmodule TelemetryEventEndpoint do
    use Phoenix.Endpoint, otp_app: :phoenix
  end

  defmodule TaggingSender do
    @behaviour Phoenix.PubSub.Sender

    def send(pid, tag, message, state) do
      Kernel.send(pid, {tag, message})
      state
    end
  end

  setup_all do
    ExUnit.CaptureLog.capture_log(fn -> start_supervised!(Endpoint) end)
    start_supervised!({Phoenix.PubSub, name: :endpoint_pub})
    on_exit(fn -> Application.delete_env(:phoenix, :serve_endpoints) end)
    :ok
  end

  test "defines child_spec/1" do
    assert Endpoint.child_spec([]) == %{
             id: Endpoint,
             start: {Endpoint, :start_link, [[]]},
             type: :supervisor
           }
  end

  test "warns if there is no configuration for an endpoint" do
    assert ExUnit.CaptureLog.capture_log(fn ->
             NoConfigEndpoint.start_link()
           end) =~ "no configuration"
  end

  test "has reloadable configuration" do
    endpoint_id = Endpoint.config(:endpoint_id)
    assert Endpoint.config(:url) == [host: {:system, "ENDPOINT_TEST_HOST"}, path: "/api"]
    assert Endpoint.config(:static_url) == [host: "static.example.com"]
    assert Endpoint.url() == "https://example.com"
    assert Endpoint.path("/") == "/api/"
    assert Endpoint.static_url() == "https://static.example.com"
    assert Endpoint.struct_url() == %URI{scheme: "https", host: "example.com", port: 443}

    config =
      @config
      |> put_in([:url, :port], 1234)
      |> put_in([:static_url, :port], 456)

    assert Endpoint.config_change([{Endpoint, config}], []) == :ok
    assert Endpoint.config(:endpoint_id) == endpoint_id

    assert Enum.sort(Endpoint.config(:url)) ==
             [host: {:system, "ENDPOINT_TEST_HOST"}, path: "/api", port: 1234]

    assert Enum.sort(Endpoint.config(:static_url)) ==
             [host: "static.example.com", port: 456]

    assert Endpoint.url() == "https://example.com:1234"
    assert Endpoint.path("/") == "/api/"
    assert Endpoint.static_url() == "https://static.example.com:456"
    assert Endpoint.struct_url() == %URI{scheme: "https", host: "example.com", port: 1234}
  end

  test "{:system, env_var} tuples are deprecated" do
    Application.put_env(:phoenix, __MODULE__.SystemTupleEndpoint,
      url: [
        host: {:system, "ENDPOINT_TEST_HOST"},
        port: {:system, "ENDPOINT_TEST_PORT"}
      ],
      static_url: [
        host: {:system, "ENDPOINT_TEST_ASSET_HOST"},
        port: {:system, "ENDPOINT_TEST_ASSET_PORT"}
      ]
    )

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        start_supervised!(SystemTupleEndpoint)
      end)

    assert log =~ ~S|host: System.get_env("ENDPOINT_TEST_HOST")|
    assert log =~ ~S|port: System.get_env("ENDPOINT_TEST_PORT")|
    assert log =~ ~S|host: System.get_env("ENDPOINT_TEST_ASSET_HOST")|
    assert log =~ ~S|port: System.get_env("ENDPOINT_TEST_ASSET_PORT")|
  end

  test "start_link/2 should emit an Endpoint init event" do
    # Set up the test telemetry event
    :telemetry.attach(
      [:test, :endpoint, :init, :handler],
      [:phoenix, :endpoint, :init],
      &__MODULE__.validate_init_event/4,
      nil
    )

    Application.put_env(:phoenix, __MODULE__.TelemetryEventEndpoint, server: false)
    start_supervised!(TelemetryEventEndpoint)
  after
    :telemetry.detach([:test, :endpoint, :init, :handler])
  end

  def validate_init_event(event, measurements, metadata, _config) do
    assert event == [:phoenix, :endpoint, :init]
    assert Process.whereis(TelemetryEventEndpoint) == metadata.pid
    assert metadata.module == TelemetryEventEndpoint
    assert metadata.otp_app == :phoenix
    assert metadata.config == [server: false]
    assert Map.has_key?(measurements, :system_time)
  end

  test "sets script name when using path" do
    conn = conn(:get, "https://example.com/")
    assert Endpoint.call(conn, []).script_name == ~w"api"

    conn = put_in(conn.script_name, ~w(foo))
    assert Endpoint.call(conn, []).script_name == ~w"api"
  end

  @tag :capture_log
  test "redirects http requests to https on force_ssl" do
    conn = Endpoint.call(conn(:get, "/"), [])
    assert get_resp_header(conn, "location") == ["https://example.com/"]
    assert conn.halted
  end

  test "sends hsts on https requests on force_ssl" do
    conn = Endpoint.call(conn(:get, "https://example.com/"), [])

    assert get_resp_header(conn, "strict-transport-security") ==
             ["max-age=31536000; includeSubDomains"]
  end

  test "warms up caches on load and config change" do
    assert Endpoint.config_change([{Endpoint, @config}], []) == :ok

    assert Endpoint.config(:cache_static_manifest_latest) ==
             %{"foo.css" => "foo-d978852bea6530fcd197b5445ed008fd.css"}

    assert Endpoint.static_path("/foo.css") == "/foo-d978852bea6530fcd197b5445ed008fd.css?vsn=d"

    # Trigger a config change and the cache should be warmed up again
    config =
      put_in(
        @config[:cache_static_manifest],
        "../../../../test/fixtures/digest/compile/cache_manifest_upgrade.json"
      )

    assert Endpoint.config_change([{Endpoint, config}], []) == :ok
    assert Endpoint.config(:cache_static_manifest_latest) == %{"foo.css" => "foo-ghijkl.css"}
    assert Endpoint.static_path("/foo.css") == "/foo-ghijkl.css?vsn=d"
  end

  test "uses correct path accordingly to vsn setting" do
    config = put_in(@config[:cache_manifest_skip_vsn], false)
    assert Endpoint.config_change([{Endpoint, config}], []) == :ok
    assert Endpoint.static_path("/foo.css") == "/foo-d978852bea6530fcd197b5445ed008fd.css?vsn=d"

    config = put_in(@config[:cache_manifest_skip_vsn], true)
    assert Endpoint.config_change([{Endpoint, config}], []) == :ok
    assert Endpoint.static_path("/foo.css") == "/foo-d978852bea6530fcd197b5445ed008fd.css"
  end

  test "uses correct path for resources with fragment identifier" do
    config = put_in(@config[:cache_manifest_skip_vsn], false)
    assert Endpoint.config_change([{Endpoint, config}], []) == :ok

    assert Endpoint.static_path("/foo.css#info") ==
             "/foo-d978852bea6530fcd197b5445ed008fd.css?vsn=d#info"

    # assert that even multiple presences of a number sign are treated as a fragment
    assert Endpoint.static_path("/foo.css#info#me") ==
             "/foo-d978852bea6530fcd197b5445ed008fd.css?vsn=d#info#me"
  end

  @tag :capture_log
  test "uses url configuration for static path" do
    Application.put_env(:phoenix, __MODULE__.UrlEndpoint, url: [path: "/api"])

    defmodule UrlEndpoint do
      use Phoenix.Endpoint, otp_app: :phoenix
    end

    UrlEndpoint.start_link()
    assert UrlEndpoint.path("/phoenix.png") =~ "/api/phoenix.png"
    assert UrlEndpoint.static_path("/phoenix.png") =~ "/api/phoenix.png"
  after
    :code.purge(__MODULE__.UrlEndpoint)
    :code.delete(__MODULE__.UrlEndpoint)
  end

  @tag :capture_log
  test "uses static_url configuration for static path" do
    Application.put_env(:phoenix, __MODULE__.StaticEndpoint, static_url: [path: "/static"])

    defmodule StaticEndpoint do
      use Phoenix.Endpoint, otp_app: :phoenix
    end

    StaticEndpoint.start_link()
    assert StaticEndpoint.path("/phoenix.png") =~ "/phoenix.png"
    assert StaticEndpoint.static_path("/phoenix.png") =~ "/static/phoenix.png"
  after
    :code.purge(__MODULE__.StaticEndpoint)
    :code.delete(__MODULE__.StaticEndpoint)
  end

  @tag :capture_log
  test "can find the running address and port for an endpoint" do
    Application.put_env(:phoenix, __MODULE__.AddressEndpoint,
      http: [ip: {127, 0, 0, 1}, port: 0],
      server: true
    )

    defmodule AddressEndpoint do
      use Phoenix.Endpoint, otp_app: :phoenix
    end

    AddressEndpoint.start_link()
    assert {:ok, {{127, 0, 0, 1}, port}} = AddressEndpoint.server_info(:http)
    assert is_integer(port)
  after
    :code.purge(__MODULE__.AddressEndpoint)
    :code.delete(__MODULE__.AddressEndpoint)
  end

  @socket_dispatch_start [:phoenix, :socket_dispatch, :start]
  @socket_dispatch_stop [:phoenix, :socket_dispatch, :stop]
  @socket_dispatch_events [@socket_dispatch_start, @socket_dispatch_stop]

  def message_pid(event, measures, metadata, test_pid) do
    send(test_pid, {:telemetry_event, event, {measures, metadata}})
  end

  test "phoenix.socket_dispatch.start and .stop are emitted on sockets", context do
    Application.put_env(:phoenix, __MODULE__.SocketEndpoint, static_url: [path: "/static"])

    defmodule TestSocket do
      @behaviour Phoenix.Socket.Transport
      def child_spec(_), do: :ignore
      def connect(_), do: {:ok, []}
      def init(state), do: {:ok, state}
      def handle_in(_, state), do: {:ok, state}
      def handle_info(_, state), do: {:ok, state}
      def terminate(_, _), do: :ok
    end

    defmodule SocketEndpoint do
      use Phoenix.Endpoint, otp_app: :phoenix

      socket "/custom/:socket_var", TestSocket, websocket: [early_validate_upgrade: false], log: :debug
    end

    :telemetry.attach_many(context.test, @socket_dispatch_events, &__MODULE__.message_pid/4, self())
    Logger.enable(self())

    SocketEndpoint.start_link()

    assert capture_log(fn -> SocketEndpoint.call(conn(:get, "/custom/value/websocket"), []) end) =~ """
           [debug] Processing with Phoenix.Transports.WebSocket
           """

    assert_received {:telemetry_event, [:phoenix, :socket_dispatch, :start], {_, metadata}}

    assert metadata.plug == Phoenix.Transports.WebSocket
    assert metadata.route == "/custom/:socket_var/websocket"
    assert metadata.path_params == %{"socket_var" => "value"}
    assert metadata.log == :debug
    assert metadata.user_socket == TestSocket

    assert_received {:telemetry_event, [:phoenix, :socket_dispatch, :stop], {_, _}}
  after
    :telemetry.detach(context.test)
    :code.purge(__MODULE__.SocketEndpoint)
    :code.delete(__MODULE__.SocketEndpoint)
  end

  test "injects pubsub broadcast with configured server" do
    Endpoint.subscribe("sometopic")
    some = spawn(fn -> :ok end)

    Endpoint.broadcast_from(some, "sometopic", "event1", %{key: :val})

    assert_receive %Phoenix.Socket.Broadcast{
      event: "event1",
      payload: %{key: :val},
      topic: "sometopic"
    }

    Endpoint.broadcast_from!(some, "sometopic", "event2", %{key: :val})

    assert_receive %Phoenix.Socket.Broadcast{
      event: "event2",
      payload: %{key: :val},
      topic: "sometopic"
    }

    Endpoint.broadcast("sometopic", "event3", %{key: :val})

    assert_receive %Phoenix.Socket.Broadcast{
      event: "event3",
      payload: %{key: :val},
      topic: "sometopic"
    }

    Endpoint.broadcast!("sometopic", "event4", %{key: :val})

    assert_receive %Phoenix.Socket.Broadcast{
      event: "event4",
      payload: %{key: :val},
      topic: "sometopic"
    }

    Endpoint.local_broadcast_from(some, "sometopic", "event1", %{key: :val})

    assert_receive %Phoenix.Socket.Broadcast{
      event: "event1",
      payload: %{key: :val},
      topic: "sometopic"
    }

    Endpoint.local_broadcast("sometopic", "event3", %{key: :val})

    assert_receive %Phoenix.Socket.Broadcast{
      event: "event3",
      payload: %{key: :val},
      topic: "sometopic"
    }
  end

  test "pubsub broadcasts are delivered through the subscription sender" do
    Endpoint.subscribe("sendertopic", sender: {TaggingSender, :tagged})
    some = spawn(fn -> :ok end)

    Endpoint.broadcast("sendertopic", "event1", %{key: :val})
    assert_receive {:tagged, %Phoenix.Socket.Broadcast{event: "event1", topic: "sendertopic"}}

    Endpoint.broadcast_from!(some, "sendertopic", "event2", %{key: :val})
    assert_receive {:tagged, %Phoenix.Socket.Broadcast{event: "event2", topic: "sendertopic"}}

    Endpoint.local_broadcast("sendertopic", "event3", %{key: :val})
    assert_receive {:tagged, %Phoenix.Socket.Broadcast{event: "event3", topic: "sendertopic"}}

    refute_received %Phoenix.Socket.Broadcast{}
  end

  test "pubsub uses the application environment when the endpoint is not started" do
    defmodule PubSubEnvEndpoint do
      use Phoenix.Endpoint, otp_app: :phoenix
    end

    Application.put_env(:phoenix, PubSubEnvEndpoint, pubsub_server: :endpoint_pub)
    PubSubEnvEndpoint.subscribe("envtopic")
    PubSubEnvEndpoint.broadcast("envtopic", "event1", %{key: :val})
    assert_receive %Phoenix.Socket.Broadcast{event: "event1", topic: "envtopic"}
  after
    Application.delete_env(:phoenix, __MODULE__.PubSubEnvEndpoint)
    :code.purge(__MODULE__.PubSubEnvEndpoint)
    :code.delete(__MODULE__.PubSubEnvEndpoint)
  end

  test "loads cache manifest from specified application" do
    config =
      put_in(
        @config[:cache_static_manifest],
        {:phoenix, "../../../../test/fixtures/digest/compile/cache_manifest.json"}
      )

    assert Endpoint.config_change([{Endpoint, config}], []) == :ok
    assert Endpoint.static_path("/foo.css") == "/foo-d978852bea6530fcd197b5445ed008fd.css?vsn=d"
  end

  test "server?/2 returns true for explicitly true server", config do
    endpoint = Module.concat(__MODULE__, config.test)
    Application.put_env(:phoenix, endpoint, server: true)
    assert Phoenix.Endpoint.server?(:phoenix, endpoint)
  end

  test "server?/2 returns false for explicitly false server", config do
    Application.put_env(:phoenix, :serve_endpoints, true)
    endpoint = Module.concat(__MODULE__, config.test)
    Application.put_env(:phoenix, endpoint, server: false)
    refute Phoenix.Endpoint.server?(:phoenix, endpoint)
  end

  test "server?/2 returns true for global serve_endpoints as true", config do
    Application.put_env(:phoenix, :serve_endpoints, true)
    endpoint = Module.concat(__MODULE__, config.test)
    Application.put_env(:phoenix, endpoint, [])
    assert Phoenix.Endpoint.server?(:phoenix, endpoint)
  end

  test "server?/2 returns false for no global serve_endpoints config", config do
    Application.delete_env(:phoenix, :serve_endpoints)
    endpoint = Module.concat(__MODULE__, config.test)
    Application.put_env(:phoenix, endpoint, [])
    refute Phoenix.Endpoint.server?(:phoenix, endpoint)
  end

  test "static_path/1 validates paths are local/safe" do
    safe_path = "/some_safe_path"
    assert Endpoint.static_path(safe_path) == safe_path

    assert_raise ArgumentError, ~r/unsafe characters/, fn ->
      Endpoint.static_path("/\\unsafe_path")
    end

    assert_raise ArgumentError, ~r/expected a path starting with a single/, fn ->
      Endpoint.static_path("//invalid_path")
    end

    # characters a browser's URL parser strips, turning the path scheme-relative
    for unsafe <- [
          "/\t/example.com",
          "/%09/example.com",
          "/\n/example.com",
          "/\r/example.com",
          "/\n\t/example.com"
        ] do
      assert_raise ArgumentError, ~r/unsafe characters/, fn ->
        Endpoint.static_path(unsafe)
      end
    end
  end

  test "static_integrity/1 validates paths are local/safe" do
    safe_path = "/some_safe_path"
    assert is_nil(Endpoint.static_integrity(safe_path))

    assert_raise ArgumentError, ~r/unsafe characters/, fn ->
      Endpoint.static_integrity("/\\unsafe_path")
    end

    assert_raise ArgumentError, ~r/expected a path starting with a single/, fn ->
      Endpoint.static_integrity("//invalid_path")
    end

    # characters a browser's URL parser strips, turning the path scheme-relative
    for unsafe <- [
          "/\t/example.com",
          "/%09/example.com",
          "/\n/example.com",
          "/\r/example.com",
          "/\n\t/example.com"
        ] do
      assert_raise ArgumentError, ~r/unsafe characters/, fn ->
        Endpoint.static_integrity(unsafe)
      end
    end
  end

  test "validates websocket and longpoll socket options" do
    assert_raise ArgumentError, ~r/unknown keys \[:invalid\]/, fn ->
      defmodule MyInvalidSocketEndpoint1 do
        use Phoenix.Endpoint, otp_app: :phoenix

        socket "/ws", UserSocket, websocket: [path: "/ws", check_origin: false, invalid: true]
      end
    end

    assert_raise ArgumentError, ~r/unknown keys \[:drainer\]/, fn ->
      defmodule MyInvalidSocketEndpoint2 do
        use Phoenix.Endpoint, otp_app: :phoenix

        socket "/ws", UserSocket, longpoll: [path: "/ws", check_origin: false, drainer: []]
      end
    end

    assert_raise ArgumentError, ~r/:max_channels_per_transport must be a positive integer/, fn ->
      defmodule MyInvalidSocketEndpoint3 do
        use Phoenix.Endpoint, otp_app: :phoenix

        socket "/ws", UserSocket, max_channels_per_transport: nil
      end
    end

    assert_raise ArgumentError, ~r/:max_channels_per_transport must be a positive integer/, fn ->
      defmodule MyInvalidSocketEndpoint4 do
        use Phoenix.Endpoint, otp_app: :phoenix

        socket "/ws", UserSocket, longpoll: true, max_channels_per_transport: 0
      end
    end

    assert_raise ArgumentError,
                 ~r/:max_parse_heap_size must be a positive integer or :infinity/,
                 fn ->
                   defmodule MyInvalidSocketEndpoint5 do
                     use Phoenix.Endpoint, otp_app: :phoenix

                     socket "/ws", UserSocket, max_parse_heap_size: 0
                   end
                 end

    assert_raise ArgumentError,
                 ~r/:max_parse_heap_size must be a positive integer or :infinity/,
                 fn ->
                   defmodule MyInvalidSocketEndpoint6 do
                     use Phoenix.Endpoint, otp_app: :phoenix

                     socket "/ws", UserSocket, longpoll: true, max_parse_heap_size: %{size: 1_000}
                   end
                 end

    defmodule MyUnlimitedParseSocketEndpoint do
      use Phoenix.Endpoint, otp_app: :phoenix

      socket "/ws", UserSocket, max_parse_heap_size: :infinity
    end
  end
end
