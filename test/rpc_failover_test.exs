# Same-chain RPC failover over loopback HTTP; no live provider.
#
#   mix test test/rpc_failover_test.exs

defmodule Genswarms.Evm.RpcFailoverTest.Server do
  def start(status, body), do: start_sequence([{status, body}])

  # Answers with each {status, body} in turn; the last one repeats.
  def start_sequence([_ | _] = responses) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    {:ok, requests} = Agent.start_link(fn -> [] end)
    spawn(fn -> accept_loop(listener, requests, responses) end)

    %{listener: listener, requests: requests, url: "http://127.0.0.1:#{port}"}
  end

  def stop(%{listener: listener, requests: requests}) do
    :gen_tcp.close(listener)

    try do
      Agent.stop(requests)
    catch
      :exit, _ -> :ok
    end
  end

  def requests(server), do: Agent.get(server.requests, &Enum.reverse/1)

  def closed_url do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    :gen_tcp.close(listener)
    "http://127.0.0.1:#{port}"
  end

  defp accept_loop(listener, requests, [{status, body} | rest] = responses) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        {headers, req_body} = read_request(socket, "")
        request = req_body |> Jason.decode!() |> Map.put("__headers", headers)
        Agent.update(requests, &[request | &1])
        send_response(socket, status, body)
        accept_loop(listener, requests, if(rest == [], do: responses, else: rest))

      {:error, _closed} ->
        :ok
    end
  end

  defp send_response(socket, status, body) do
    :gen_tcp.send(socket, [
      "HTTP/1.1 #{status} test\r\nContent-Type: application/json\r\nContent-Length: ",
      Integer.to_string(byte_size(body)),
      "\r\nConnection: close\r\n\r\n",
      body
    ])

    :gen_tcp.close(socket)
  end

  defp read_request(socket, acc) do
    {:ok, chunk} = :gen_tcp.recv(socket, 0, 5_000)
    acc = acc <> chunk

    case String.split(acc, "\r\n\r\n", parts: 2) do
      [headers, body] ->
        content_length =
          headers
          |> String.split("\r\n")
          |> Enum.find_value(fn line ->
            case String.split(String.downcase(line), "content-length:", parts: 2) do
              ["", value] -> String.to_integer(String.trim(value))
              _ -> nil
            end
          end)

        if byte_size(body) >= content_length,
          do: {String.downcase(headers), binary_part(body, 0, content_length)},
          else: read_request(socket, acc)

      [_headers] ->
        read_request(socket, acc)
    end
  end
end

defmodule Genswarms.Evm.RpcFailoverTest do
  use ExUnit.Case, async: false

  alias Genswarms.Evm.{Chain, Rpc}
  alias Genswarms.Evm.RpcFailoverTest.Server

  defp result(value), do: Jason.encode!(%{jsonrpc: "2.0", id: 1, result: value})

  defp rpc_error(code, message),
    do: Jason.encode!(%{jsonrpc: "2.0", id: 1, error: %{code: code, message: message}})

  defp start_server(status, body) do
    server = Server.start(status, body)
    on_exit(fn -> Server.stop(server) end)
    server
  end

  test "endpoints preserve order and reject empty or unbounded lists" do
    assert Rpc.endpoints("https://a.example, https://b.example ,") == [
             "https://a.example",
             "https://b.example"
           ]

    assert_raise ArgumentError, ~r/at least one RPC endpoint/, fn -> Rpc.endpoints("") end

    assert_raise ArgumentError, ~r/at most 4 RPC endpoints/, fn ->
      Rpc.endpoints(Enum.map_join(1..5, ",", &"https://rpc-#{&1}.example"))
    end
  end

  test "endpoints accept a list of URLs as the failover order" do
    assert Rpc.endpoints(["https://a.example", " https://b.example "]) == [
             "https://a.example",
             "https://b.example"
           ]

    assert Rpc.endpoints(["https://a.example"]) == ["https://a.example"]

    assert Rpc.endpoints(["https://a.example,https://b.example", "https://c.example"]) == [
             "https://a.example",
             "https://b.example",
             "https://c.example"
           ]

    assert_raise ArgumentError, ~r/at least one RPC endpoint/, fn -> Rpc.endpoints([]) end
    assert_raise ArgumentError, ~r/at least one RPC endpoint/, fn -> Rpc.endpoints(["", " "]) end

    assert_raise ArgumentError, ~r/at most 4 RPC endpoints/, fn ->
      Rpc.endpoints(Enum.map(1..5, &"https://rpc-#{&1}.example"))
    end

    assert_raise ArgumentError, ~r/distinct RPC endpoints/, fn ->
      Rpc.endpoints(["https://a.example", "https://A.example/"])
    end

    assert_raise ArgumentError, ~r/must be URL strings/, fn ->
      Rpc.endpoints(["https://a.example", :b])
    end

    assert_raise ArgumentError, ~r/URL string or a list/, fn -> Rpc.endpoints(nil) end
  end

  test "a list of endpoints fails over in order" do
    secondary = start_server(200, result("0xa4b1"))

    assert {:ok, "0xa4b1"} = Rpc.call([Server.closed_url(), secondary.url], "eth_chainId", [])
    assert [%{"method" => "eth_chainId"}] = Server.requests(secondary)
  end

  test "endpoint verification accepts a list of endpoints" do
    first = start_server(200, result("0xa4b1"))
    second = start_server(200, result("0xa4b1"))

    assert :ok = Rpc.verify_endpoints!([first.url, second.url], 42_161, 2)
  end

  test "a transport failure reaches the next endpoint" do
    secondary = start_server(200, result("0xa4b1"))

    assert {:ok, "0xa4b1"} =
             Rpc.call("#{Server.closed_url()},#{secondary.url}", "eth_chainId", [])

    assert [%{"method" => "eth_chainId"}] = Server.requests(secondary)
  end

  test "only the selected transient HTTP statuses fail over without an RPC answer" do
    for status <- [408, 425, 429, 500, 502, 503, 504] do
      primary = start_server(status, "temporarily unavailable")
      secondary = start_server(200, result("0xa4b1"))

      assert {:ok, "0xa4b1"} =
               Rpc.call("#{primary.url},#{secondary.url}", "eth_chainId", [])

      assert length(Server.requests(primary)) == 1
      assert length(Server.requests(secondary)) == 1
    end
  end

  test "a valid JSON-RPC error is terminal even under transient HTTP status" do
    primary = start_server(503, rpc_error(3, "execution reverted"))
    secondary = start_server(200, result("0xunexpected"))

    assert {:error, {:rpc_error, "eth_call", %{"code" => 3}}} =
             Rpc.call("#{primary.url},#{secondary.url}", "eth_call", [])

    assert Server.requests(secondary) == []
  end

  @conduit_message "Rate Limit Exceeded. Please get an api key to increase your rate limit."

  defp no_sleep, do: [sleep: fn ms -> send(self(), {:slept, ms}) end]

  defp start_sequence(responses) do
    server = Server.start_sequence(responses)
    on_exit(fn -> Server.stop(server) end)
    server
  end

  test "a rate-limit JSON-RPC error under HTTP 200 fails over to the next endpoint" do
    for {code, message} <- [
          {-32_017, @conduit_message},
          {-32_005, "limit exceeded"},
          {-32_000, "Too Many Requests"},
          {-32_603, "daily request RATE LIMIT reached"},
          {nil, "rate-limit exceeded"}
        ] do
      error = %{message: message}
      error = if code, do: Map.put(error, :code, code), else: error
      primary = start_server(200, Jason.encode!(%{jsonrpc: "2.0", id: 1, error: error}))
      secondary = start_server(200, result("0xa4b1"))

      assert {:ok, "0xa4b1"} =
               Rpc.call([primary.url, secondary.url], "eth_estimateGas", [], no_sleep())

      assert length(Server.requests(primary)) == 1
      assert length(Server.requests(secondary)) == 1
      refute_received {:slept, _}
    end
  end

  test "rate limits are classified as retryable; other JSON-RPC errors are not" do
    assert Rpc.retryable?({:rate_limited, -32_017, "rpc-1"})
    assert Rpc.rate_limited?({:rate_limited, -32_005, "rpc-2"})
    assert Rpc.rate_limited?({:transient_http, 429, "rpc-1"})
    assert Rpc.rate_limited?({:rpc_error, "eth_call", %{"code" => -32_017, "message" => "x"}})

    for error <- [
          %{"code" => 3, "message" => "execution reverted: rate limit exceeded"},
          %{"code" => -32_000, "message" => "execution reverted: too many requests"},
          %{"code" => -32_000, "message" => "gas limit exceeded"},
          %{"code" => -32_000, "message" => "nonce too low"},
          %{"code" => -32_602, "message" => "invalid params"}
        ] do
      refute Rpc.rate_limited?({:rpc_error, "eth_call", error}), inspect(error)
    end

    refute Rpc.retryable?({:rpc_error, "eth_call", %{"code" => -32_017}})
    refute Rpc.rate_limited?({:transient_http, 503, "rpc-1"})
  end

  test "a revert whose reason mentions a rate limit stays terminal" do
    primary = start_server(200, rpc_error(3, "execution reverted: rate limit exceeded"))
    secondary = start_server(200, result("0xunexpected"))

    assert {:error, {:rpc_error, "eth_call", %{"code" => 3}}} =
             Rpc.call([primary.url, secondary.url], "eth_call", [], no_sleep())

    assert Server.requests(secondary) == []
    refute_received {:slept, _}
  end

  test "the last endpoint is retried with backoff while rate limited, then succeeds" do
    limited = {200, rpc_error(-32_017, @conduit_message)}
    only = start_sequence([limited, limited, {200, result("0x10")}])

    assert {:ok, "0x10"} = Rpc.call(only.url, "eth_blockNumber", [], no_sleep())
    assert length(Server.requests(only)) == 3
    assert_received {:slept, 500}
    assert_received {:slept, 1000}
  end

  test "rate-limit retries happen only on the last endpoint, after failover" do
    primary = start_server(200, rpc_error(-32_017, @conduit_message))
    secondary = start_sequence([{429, "slow down"}, {200, result("0x1")}])

    assert {:ok, "0x1"} =
             Rpc.call([primary.url, secondary.url], "eth_call", [], no_sleep())

    assert length(Server.requests(primary)) == 1
    assert length(Server.requests(secondary)) == 2
    assert_received {:slept, 500}
    refute_received {:slept, _}
  end

  test "exhausted rate-limit retries return the usual rpc_error shape" do
    only = start_server(200, rpc_error(-32_017, @conduit_message))

    assert {:error, {:rpc_error, "eth_call", %{"code" => -32_017}} = reason} =
             Rpc.call(only.url, "eth_call", [],
               rate_limit_retries: 1,
               rate_limit_backoff_ms: 7,
               sleep: fn ms -> send(self(), {:slept, ms}) end
             )

    assert Rpc.rate_limited?(reason)
    assert length(Server.requests(only)) == 2
    assert_received {:slept, 7}
    refute_received {:slept, _}
  end

  test "rate-limit retries can be disabled" do
    only = start_server(429, "slow down")

    assert {:error, {:transient_http, 429, "rpc-1"}} =
             Rpc.call(only.url, "eth_chainId", [], [rate_limit_retries: 0] ++ no_sleep())

    assert length(Server.requests(only)) == 1
    refute_received {:slept, _}
  end

  test "a rate-limited sendRaw neither fails over nor retries" do
    primary = start_server(200, rpc_error(-32_017, @conduit_message))
    secondary = start_server(200, result("0xsecond-broadcast"))

    assert {:error, {:rpc_error, "eth_sendRawTransaction", %{"code" => -32_017}}} =
             Rpc.call(
               [primary.url, secondary.url],
               "eth_sendRawTransaction",
               ["0xdeadbeef"],
               no_sleep()
             )

    only = start_server(200, rpc_error(-32_017, @conduit_message))

    assert {:error, _} =
             Rpc.call(only.url, "eth_sendRawTransaction", ["0xdeadbeef"], no_sleep())

    assert length(Server.requests(primary)) == 1
    assert Server.requests(secondary) == []
    assert length(Server.requests(only)) == 1
    refute_received {:slept, _}
  end

  test "rate-limit options are validated" do
    assert_raise ArgumentError, ~r/rate_limit_retries/, fn ->
      Rpc.call("http://127.0.0.1:1", "eth_chainId", [], rate_limit_retries: -1)
    end

    assert_raise ArgumentError, ~r/sleep/, fn ->
      Rpc.call("http://127.0.0.1:1", "eth_chainId", [], sleep: :nope)
    end
  end

  test "malformed and incomplete successful responses are terminal" do
    for body <- ["not json", Jason.encode!(%{jsonrpc: "2.0", id: 1})] do
      primary = start_server(200, body)
      secondary = start_server(200, result("0xunexpected"))

      assert {:error, _reason} =
               Rpc.call("#{primary.url},#{secondary.url}", "eth_chainId", [])

      assert Server.requests(secondary) == []
    end
  end

  test "a non-transient HTTP failure is terminal" do
    primary = start_server(400, "bad request")
    secondary = start_server(200, result("0xunexpected"))

    assert {:error, _reason} =
             Rpc.call("#{primary.url},#{secondary.url}", "eth_chainId", [])

    assert Server.requests(secondary) == []
  end

  test "an ambiguous sendRaw transport failure never broadcasts to endpoint two" do
    secondary = start_server(200, result("0xsecond-broadcast"))

    assert {:error, _reason} =
             Rpc.call(
               "#{Server.closed_url()},#{secondary.url}",
               "eth_sendRawTransaction",
               ["0xdeadbeef"]
             )

    assert Server.requests(secondary) == []
  end

  test "getLogs failover preserves the exact filter" do
    primary = start_server(503, "busy")
    secondary = start_server(200, result([]))

    filter = %{
      "address" => "0x1111111111111111111111111111111111111111",
      "fromBlock" => "0x64",
      "toBlock" => "0xc7",
      "topics" => ["0xabc"]
    }

    assert {:ok, []} =
             Rpc.call("#{primary.url},#{secondary.url}", "eth_getLogs", [filter])

    assert [%{"method" => "eth_getLogs", "params" => [^filter]}] = Server.requests(secondary)
  end

  test "returned failures do not echo provider bodies or endpoint secrets" do
    secret_url = start_server(200, "provider echoed /v2/super-secret?key=also-secret")

    assert {:error, reason} = Rpc.call(secret_url.url, "eth_chainId", [])
    rendered = inspect(reason)

    refute rendered =~ "super-secret"
    refute rendered =~ "also-secret"
    refute rendered =~ secret_url.url
  end

  test "nested JSON-RPC error data cannot echo endpoint credentials or URL parts" do
    error = %{
      jsonrpc: "2.0",
      id: 1,
      error: %{
        code: -32_000,
        data: %{
          trace: [
            "provider 127.0.0.1 echoed alice:credential-secret",
            %{"request" => "/v2/path-secret?key=query-secret"}
          ]
        }
      }
    }

    server = start_server(200, Jason.encode!(error))

    rpc =
      server.url
      |> String.replace("http://", "http://alice:credential-secret@")
      |> Kernel.<>("/v2/path-secret?key=query-secret")

    assert {:error, {:rpc_error, "eth_call", scrubbed}} = Rpc.call(rpc, "eth_call", [])
    rendered = inspect(scrubbed)

    for secret <- ["127.0.0.1", "alice", "credential-secret", "path-secret", "query-secret"] do
      refute rendered =~ secret
    end
  end

  test "typed malformed results fail before another endpoint is consulted" do
    primary = start_server(200, result("not-hex"))
    secondary = start_server(200, result("0xa4b1"))

    assert_raise FunctionClauseError, fn -> Rpc.chain_id("#{primary.url},#{secondary.url}") end
    assert Server.requests(secondary) == []
  end

  test "finalized block reads require a numbered finalized block" do
    valid = start_server(200, result(%{"number" => "0x50"}))
    assert Rpc.finalized_block_number(valid.url) == 80

    for malformed <- [nil, %{}, %{"number" => "latest"}] do
      server = start_server(200, result(malformed))

      assert_raise RuntimeError, ~r/invalid finalized block/, fn ->
        Rpc.finalized_block_number(server.url)
      end
    end

    assert [%{"method" => "eth_getBlockByNumber", "params" => ["finalized", false]}] =
             Server.requests(valid)
  end

  test "endpoint verification accepts only the expected chain on every endpoint" do
    first = start_server(200, result("0xa4b1"))
    second = start_server(200, result("0xa4b1"))

    verified =
      try do
        apply(Rpc, :verify_endpoints!, ["#{first.url},#{second.url}", 42_161, 2])
      rescue
        error -> {:missing_or_failed, error.__struct__}
      end

    assert verified == :ok
    assert length(Server.requests(first)) == 1
    assert length(Server.requests(second)) == 1
  end

  test "endpoint verification rejects equivalent URLs before probing" do
    endpoint = start_server(200, result("0xa4b1"))

    duplicates = [
      {endpoint.url, endpoint.url},
      {endpoint.url, endpoint.url <> "/"},
      {"https://RPC.vendor.example", "https://rpc.vendor.example/"},
      {"https://rpc.vendor.example", "https://rpc.vendor.example:443"},
      {"https://rpc.vendor.example/api", "https://rpc.vendor.example/api/"}
    ]

    for {first, duplicate} <- duplicates do
      assert_raise ArgumentError, ~r/distinct RPC endpoints/, fn ->
        Rpc.endpoints("#{first},#{duplicate}")
      end
    end

    assert Server.requests(endpoint) == []
  end

  test "endpoint verification reports a wrong chain by ordinal without URLs" do
    first = start_server(200, result("0xa4b1"))
    second = start_server(200, result("0x1"))

    error =
      assert_raise ArgumentError, fn ->
        apply(Rpc, :verify_endpoints!, ["#{first.url},#{second.url}", 42_161, 2])
      end

    assert Exception.message(error) =~ "rpc-2"
    assert Exception.message(error) =~ "42161"
    refute Exception.message(error) =~ first.url
    refute Exception.message(error) =~ second.url
  end

  test "chain handle enforces its configured endpoint minimum when verifying" do
    only = start_server(200, result("0x66eee"))

    assert_raise ArgumentError, ~r/configure at least 2 RPC endpoints; got 1/, fn ->
      Chain.new(
        rpc: only.url,
        chain_id: 421_614,
        signer: self(),
        sender: "0x01",
        verify: true,
        min_rpc_endpoints: 2
      )
    end
  end

  test "chain handle enforces its configured chain id when verifying" do
    wrong_chain = start_server(200, result("0xa4b1"))

    assert_raise ArgumentError, ~r/rpc-1 reports chain 42161, expected 421614/, fn ->
      Chain.new(
        rpc: wrong_chain.url,
        chain_id: 421_614,
        signer: self(),
        sender: "0x01",
        verify: true
      )
    end
  end

  test "requests carry a user agent (some public RPCs reject clients without one)" do
    server = start_server(200, result("0x107d"))
    assert {:ok, "0x107d"} = Rpc.call(server.url, "eth_chainId", [], user_agent: "my-runner")
    assert [%{"__headers" => headers}] = Server.requests(server)
    assert headers =~ "user-agent: my-runner"
  end

  test "shared transport exposes caller-gated and EIP-1559 reads" do
    call = start_server(200, result("0xabc"))
    priority = start_server(200, result("0x2"))
    base = start_server(200, result(%{"baseFeePerGas" => "0x3"}))

    assert Rpc.eth_call_as(call.url, "0xfrom", "0xto", "0xdata") == {:ok, "0xabc"}
    assert Rpc.max_priority_fee(priority.url) == 2
    assert Rpc.base_fee(base.url) == 3

    assert [%{"method" => "eth_call", "params" => [%{"from" => "0xfrom"}, "latest"]}] =
             Server.requests(call)
  end
end
