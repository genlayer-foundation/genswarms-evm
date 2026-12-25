defmodule Genswarms.Evm.Rpc do
  @moduledoc """
  Ethereum JSON-RPC transport over `curl` (the genswarms engine runs without `:httpc`
  in some OTP builds; every genswarms package shells out to curl the same way).

  The endpoint URL may embed a provider API key, so it is passed to curl through a
  chmod-600 `--config` tempfile, never argv where `ps` would show it. Errors are scrubbed
  of every URL part before they are returned or logged.

  `call/3,4` returns `{:ok, result}` | `{:error, reason}`; `call!/3,4` raises. Typed
  wrappers cover what a signer and a chain client need. No business logic lives here.

  ## Ordered failover

  `rpc_url` is one URL, a comma-separated string of URLs, or a list of URL strings: up
  to 4 same-chain endpoints in all. Requests go to the first. These move on to the next
  endpoint:

    * curl transport failures;
    * the transient HTTP statuses 408/425/429/500/502/503/504 *without* a valid JSON-RPC
      answer;
    * a JSON-RPC `error` that means "rate limited" (see below), whatever the HTTP status.
      Some providers answer a rate limit with HTTP 200 and a JSON-RPC error body.

  Any other JSON-RPC `error`, a malformed response, or a non-transient HTTP failure is
  terminal. `eth_sendRawTransaction` **never** fails over or retries: an ambiguous
  broadcast is reconciled by the signer's durable ledger (same-nonce rebroadcast), not by
  sending the same bytes somewhere else.

  ## Rate limits

  A JSON-RPC error is a rate limit when its code is `-32005` (EIP-1474 "limit exceeded")
  or `-32017`, or its message says "rate limit", "too many requests" or "limit exceeded"
  (case-insensitive; messages that mention a revert or gas are never matched by text, so
  a contract's revert reason cannot trigger it). Internally such an attempt fails with
  `{:rate_limited, code, "rpc-N"}`, which `retryable?/1` accepts.

  When the endpoint that is rate limited is the last one left (or the only one), the same
  endpoint is retried up to `:rate_limit_retries` times (default 2), sleeping
  `:rate_limit_backoff_ms` (default 500) and doubling before each retry. HTTP 429
  without a JSON-RPC answer gets the same treatment.

  If every attempt is rate limited, `call/4` returns the provider's answer in the usual
  shape, `{:error, {:rpc_error, method, error}}` (or `{:transient_http, 429, "rpc-N"}`),
  so callers that match on it keep working. Use `rate_limited?/1` to tell a rate limit
  apart from other errors.

  Options: `:timeout_s` (default 120), `:user_agent` (default `"genswarms-evm"`; some
  public RPCs reject clients without one), `:rate_limit_retries` (default 2, `0`
  disables), `:rate_limit_backoff_ms` (default 500), `:sleep` (a 1-arity function given
  milliseconds; default `Process.sleep/1`, injectable for tests).
  """

  require Logger

  @timeout_s 120
  @max_endpoints 4
  @transient_http_statuses [408, 425, 429, 500, 502, 503, 504]
  @status_marker "\n__GENSWARMS_HTTP_STATUS__:"
  @user_agent "genswarms-evm"
  @rate_limit_retries 2
  @rate_limit_backoff_ms 500
  @rate_limit_codes [-32_005, -32_017]
  @rate_limit_message ~r/rate[ _-]?limit|too many requests|limit exceeded/i
  @never_text_matched ~r/revert|gas/i

  def call(rpc_url, method, params), do: call(rpc_url, method, params, [])

  def call(rpc_url, method, params, opts) do
    body = Jason.encode!(%{jsonrpc: "2.0", id: 1, method: method, params: params})
    timeout_s = Keyword.get(opts, :timeout_s, @timeout_s)
    user_agent = Keyword.get(opts, :user_agent, @user_agent)
    retries = Keyword.get(opts, :rate_limit_retries, @rate_limit_retries)
    backoff_ms = Keyword.get(opts, :rate_limit_backoff_ms, @rate_limit_backoff_ms)
    sleep = Keyword.get(opts, :sleep, &Process.sleep/1)

    if not (is_integer(timeout_s) and timeout_s > 0),
      do: raise(ArgumentError, ":timeout_s must be a positive integer")

    if not (is_integer(retries) and retries >= 0),
      do: raise(ArgumentError, ":rate_limit_retries must be a non-negative integer")

    if not (is_integer(backoff_ms) and backoff_ms >= 0),
      do: raise(ArgumentError, ":rate_limit_backoff_ms must be a non-negative integer")

    if not is_function(sleep, 1), do: raise(ArgumentError, ":sleep must be a 1-arity function")

    # eth_sendRawTransaction never retries on the same endpoint either.
    retries = if method == "eth_sendRawTransaction", do: 0, else: retries
    request = %{method: method, body: body, timeout_s: timeout_s, user_agent: user_agent}
    rpc_endpoints = endpoints(rpc_url)
    last_index = length(rpc_endpoints) - 1

    rpc_endpoints
    |> Enum.with_index(1)
    |> Enum.reduce_while({:error, {:no_rpc_endpoints, method}}, fn {url, ordinal}, _last ->
      last? = ordinal - 1 >= last_index

      attempts =
        if last?, do: {retries, backoff_ms, sleep}, else: {0, backoff_ms, sleep}

      case attempt_with_retries(url, request, ordinal, attempts) do
        {:ok, result} ->
          {:halt, {:ok, result}}

        {:error, reason, returned} ->
          if retryable?(reason) and method != "eth_sendRawTransaction" and not last? do
            Logger.warning(
              "[evm.rpc] #{method} failed on rpc-#{ordinal} (#{reason_class(reason)}); trying rpc-#{ordinal + 1}"
            )

            {:cont, {:error, returned}}
          else
            {:halt, {:error, returned}}
          end
      end
    end)
  end

  # One endpoint, plus bounded same-endpoint retries while it reports a rate limit.
  defp attempt_with_retries(url, request, ordinal, {retries_left, delay_ms, sleep}) do
    case attempt(url, request, ordinal) do
      {:ok, _result} = ok ->
        ok

      {:error, reason, _returned} = error ->
        if retries_left > 0 and rate_limited?(reason) do
          Logger.warning(
            "[evm.rpc] #{request.method} rate limited on rpc-#{ordinal} (#{reason_class(reason)}); retrying in #{delay_ms} ms"
          )

          sleep.(delay_ms)
          attempt_with_retries(url, request, ordinal, {retries_left - 1, delay_ms * 2, sleep})
        else
          error
        end
    end
  end

  @doc """
  Normalise and validate the configured endpoints (order kept, max 4, distinct).

  Accepts one URL, a comma-separated string of URLs, or a list of URL strings (a list
  element may itself be comma-separated). A list is the failover order, first to last.
  """
  def endpoints(rpc_url) when is_binary(rpc_url), do: rpc_url |> split_endpoints() |> validate()

  def endpoints(rpc_urls) when is_list(rpc_urls) do
    if not Enum.all?(rpc_urls, &is_binary/1),
      do: raise(ArgumentError, "RPC endpoints must be URL strings")

    rpc_urls |> Enum.flat_map(&split_endpoints/1) |> validate()
  end

  def endpoints(_other),
    do: raise(ArgumentError, "RPC endpoints must be a URL string or a list of URL strings")

  defp split_endpoints(rpc_url) do
    rpc_url
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp validate(parsed) do
    case length(parsed) do
      0 ->
        raise ArgumentError, "configure at least one RPC endpoint"

      count when count > @max_endpoints ->
        raise ArgumentError, "configure at most #{@max_endpoints} RPC endpoints"

      _ ->
        identities = Enum.map(parsed, &endpoint_identity/1)

        if Enum.uniq(identities) == identities,
          do: parsed,
          else: raise(ArgumentError, "configure distinct RPC endpoints")
    end
  end

  defp endpoint_identity(url) do
    uri = URI.parse(url)
    path = String.trim_trailing(uri.path || "", "/")
    {uri.scheme, uri.host && String.downcase(uri.host), uri.port, path, uri.query}
  end

  @doc false
  def retryable?({:curl_failed, _code, _ordinal}), do: true
  def retryable?({:transient_http, _status, _ordinal}), do: true
  def retryable?({:rate_limited, _code, _ordinal}), do: true
  def retryable?(_reason), do: false

  @doc """
  True when `reason` is a rate limit: the internal `{:rate_limited, code, ordinal}`, an
  HTTP 429 without a JSON-RPC answer, or a `{:rpc_error, method, error}` (as returned by
  `call/4`) whose JSON-RPC error is a rate limit.
  """
  def rate_limited?({:rate_limited, _code, _ordinal}), do: true
  def rate_limited?({:transient_http, 429, _ordinal}), do: true
  def rate_limited?({:rpc_error, _method, error}) when is_map(error), do: rate_limit_error?(error)
  def rate_limited?(_reason), do: false

  defp rate_limit_error?(error) do
    code = Map.get(error, "code")
    message = Map.get(error, "message")

    code in @rate_limit_codes or
      (code != 3 and is_binary(message) and Regex.match?(@rate_limit_message, message) and
         not Regex.match?(@never_text_matched, message))
  end

  @doc """
  Boot check: at least `min_endpoints` endpoints, and every one reports
  `expected_chain_id`. Raises `ArgumentError` naming the endpoint by ordinal (never URL).
  """
  def verify_endpoints!(rpc_url, expected_chain_id, min_endpoints \\ 1)
      when is_integer(expected_chain_id) and expected_chain_id > 0 and is_integer(min_endpoints) and
             min_endpoints > 0 do
    rpc_endpoints = endpoints(rpc_url)

    if length(rpc_endpoints) < min_endpoints do
      raise ArgumentError,
            "configure at least #{min_endpoints} RPC endpoints; got #{length(rpc_endpoints)}"
    end

    rpc_endpoints
    |> Enum.with_index(1)
    |> Enum.each(fn {url, ordinal} ->
      observed =
        try do
          chain_id(url)
        rescue
          _ ->
            raise ArgumentError,
                  "rpc-#{ordinal} identity unavailable; every configured endpoint must be reachable"
        end

      if observed != expected_chain_id do
        raise ArgumentError,
              "rpc-#{ordinal} reports chain #{observed}, expected #{expected_chain_id}"
      end
    end)

    :ok
  end

  # {:ok, result} | {:error, reason, returned}: `reason` drives failover and retries;
  # `returned` is what `call/4` hands back if this is the final attempt.
  defp attempt(url, request, ordinal) do
    case raw_attempt(url, request, ordinal) do
      {:ok, _result} = ok ->
        ok

      {:error, {:rpc_error, _method, error} = reason} ->
        if rate_limit_error?(error),
          do: {:error, {:rate_limited, Map.get(error, "code"), "rpc-#{ordinal}"}, reason},
          else: {:error, reason, reason}

      {:error, reason} ->
        {:error, reason, reason}
    end
  end

  defp raw_attempt(url, request, ordinal) do
    %{method: method, body: body, timeout_s: timeout_s, user_agent: user_agent} = request

    with_url_config(url, fn config_path ->
      args = [
        "--config",
        config_path,
        "-sS",
        "--max-time",
        Integer.to_string(timeout_s),
        "--write-out",
        @status_marker <> "%{http_code}",
        "-X",
        "POST",
        "-H",
        "Content-Type: application/json",
        "-A",
        user_agent,
        "--data-binary",
        body
      ]

      case System.cmd(curl_bin(), args, stderr_to_stdout: true) do
        {out, 0} ->
          with {:ok, response_body, status} <- split_http(out) do
            case Jason.decode(response_body) do
              {:ok, %{"result" => result}} ->
                {:ok, result}

              {:ok, %{"error" => error}} when is_map(error) ->
                {:error, {:rpc_error, method, scrub_value(error, url)}}

              _ when status in @transient_http_statuses ->
                {:error, {:transient_http, status, "rpc-#{ordinal}"}}

              _ ->
                {:error, {:bad_rpc_response, method, "rpc-#{ordinal} http #{status}"}}
            end
          else
            _ -> {:error, {:bad_rpc_response, method, "rpc-#{ordinal} missing HTTP status"}}
          end

        {_err, code} ->
          {:error, {:curl_failed, code, "rpc-#{ordinal}"}}
      end
    end)
  end

  # The URL rides a 0600 tempfile created with :exclusive so no other process can
  # pre-create or read it; deleted in `after`.
  defp with_url_config(url, fun) do
    path =
      Path.join(
        System.tmp_dir!(),
        "gse-rpc-" <> (:crypto.strong_rand_bytes(12) |> Base.encode16(case: :lower)) <> ".conf"
      )

    try do
      {:ok, fd} = :file.open(path, [:write, :exclusive, :binary])
      :ok = File.chmod(path, 0o600)
      :ok = IO.binwrite(fd, ~s(url = "#{escape_config(url)}"\n))
      :ok = File.close(fd)
      fun.(path)
    after
      File.rm(path)
    end
  end

  defp escape_config(url), do: url |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")

  defp split_http(out) do
    case :binary.matches(out, @status_marker) |> List.last() do
      {position, marker_size} ->
        body = binary_part(out, 0, position)

        status_text =
          binary_part(out, position + marker_size, byte_size(out) - position - marker_size)

        case Integer.parse(String.trim(status_text)) do
          {status, ""} -> {:ok, body, status}
          _ -> {:error, :bad_http_status}
        end

      nil ->
        {:error, :missing_http_status}
    end
  end

  defp scrub_value(value, url) when is_binary(value), do: scrub(value, url)

  defp scrub_value(value, url) when is_map(value),
    do: Map.new(value, fn {k, v} -> {scrub_value(k, url), scrub_value(v, url)} end)

  defp scrub_value(value, url) when is_list(value), do: Enum.map(value, &scrub_value(&1, url))
  defp scrub_value(value, _url), do: value

  defp scrub(value, url) do
    uri = URI.parse(url)

    [url, uri.host, uri.path, uri.userinfo, uri.query]
    |> Enum.filter(&(is_binary(&1) and byte_size(&1) > 1))
    |> Enum.flat_map(fn part -> [part | String.split(part, ":")] end)
    |> Enum.filter(&(byte_size(&1) > 1))
    |> Enum.uniq()
    |> Enum.sort_by(&byte_size/1, :desc)
    |> Enum.reduce(value, &String.replace(&2, &1, "[redacted]"))
  end

  defp reason_class({:curl_failed, _, _}), do: "transport"
  defp reason_class({:transient_http, status, _}), do: "http-#{status}"
  defp reason_class({:rate_limited, code, _}), do: "rate-limited, code #{inspect(code)}"

  def call!(rpc_url, method, params), do: call!(rpc_url, method, params, [])

  def call!(rpc_url, method, params, opts) do
    case call(rpc_url, method, params, opts) do
      {:ok, result} -> result
      {:error, reason} -> raise "rpc #{method} failed: #{inspect(reason)}"
    end
  end

  # ── typed helpers ─────────────────────────────────────────────────────────────
  def chain_id(rpc, opts \\ []), do: call!(rpc, "eth_chainId", [], opts) |> hex_to_int()
  def gas_price(rpc), do: call!(rpc, "eth_gasPrice", []) |> hex_to_int()

  def nonce(rpc, addr),
    do: call!(rpc, "eth_getTransactionCount", [addr, "pending"]) |> hex_to_int()

  @doc "Transactions `addr` has mined up to and including `block`. Raises if unknown."
  def nonce_at(rpc, addr, block) when is_integer(block),
    do: call!(rpc, "eth_getTransactionCount", [addr, block_param(block)]) |> hex_to_int()

  @doc "The block with its full transactions. Raises if the endpoint does not have it."
  def block_with_txs(rpc, number) when is_integer(number) and number >= 0 do
    %{"transactions" => _} =
      call!(rpc, "eth_getBlockByNumber", [int_to_hex(number), true])
  end

  def block_timestamp(rpc) do
    call!(rpc, "eth_getBlockByNumber", ["latest", false])["timestamp"] |> hex_to_int()
  end

  @doc "eth_getBlockByNumber for an explicit block number; returns the raw block map."
  def block_by_number(rpc, number) when is_integer(number) and number >= 0,
    do: call!(rpc, "eth_getBlockByNumber", [int_to_hex(number), false])

  def block_number(rpc), do: call!(rpc, "eth_blockNumber", []) |> hex_to_int()

  @doc "Number of the `finalized` block. Raises on a missing or malformed answer (never downgrades)."
  def finalized_block_number(rpc) do
    case call!(rpc, "eth_getBlockByNumber", ["finalized", false]) do
      %{"number" => "0x" <> hex} when byte_size(hex) > 0 ->
        case Integer.parse(hex, 16) do
          {number, ""} -> number
          _ -> raise "invalid finalized block response"
        end

      _ ->
        raise "invalid finalized block response"
    end
  end

  @doc "eth_getBalance — native balance (wei) of `addr`."
  def balance(rpc, addr, opts \\ []),
    do: call!(rpc, "eth_getBalance", [addr, "latest"], opts) |> hex_to_int()

  @doc "eth_estimateGas — `{:ok, gas}` | `{:error, _}` (can revert)."
  def estimate_gas(rpc, tx) do
    case call(rpc, "eth_estimateGas", [tx]) do
      {:ok, hex} -> {:ok, hex_to_int(hex)}
      other -> other
    end
  end

  @doc "eth_call a view at `block` (tag or integer); raises; returns raw 0x-hex."
  def eth_call(rpc, to, data, block \\ "latest"),
    do: call!(rpc, "eth_call", [%{to: to, data: data}, block_param(block)])

  @doc """
  Non-raising eth_call with a full call object (`from`, `to`, `data`, `gasPrice`, …).
  `{:ok, hex}` | `{:error, reason}`; a revert is an error.
  """
  def call_tx(rpc, tx, block \\ "latest") when is_map(tx),
    do: call(rpc, "eth_call", [tx, block_param(block)])

  @doc "Non-raising eth_call with an explicit `from` (caller-gated views)."
  def eth_call_as(rpc, from, to, data),
    do: call(rpc, "eth_call", [%{from: from, to: to, data: data}, "latest"])

  def max_priority_fee(rpc), do: call!(rpc, "eth_maxPriorityFeePerGas", []) |> hex_to_int()

  def base_fee(rpc) do
    %{"baseFeePerGas" => hex} = call!(rpc, "eth_getBlockByNumber", ["latest", false])
    hex_to_int(hex)
  end

  def code(rpc, addr), do: call!(rpc, "eth_getCode", [addr, "latest"])

  @doc "eth_sendRawTransaction — never fails over (see moduledoc)."
  def send_raw(rpc, raw_hex), do: call(rpc, "eth_sendRawTransaction", [raw_hex])

  @doc "eth_getTransactionReceipt — the receipt map, or `nil` if not yet mined."
  def receipt(rpc, hash), do: call!(rpc, "eth_getTransactionReceipt", [hash])

  def get_logs(rpc, filter), do: call!(rpc, "eth_getLogs", [filter])

  # ── hex ───────────────────────────────────────────────────────────────────────
  def hex_to_int("0x"), do: 0
  def hex_to_int("0x" <> h), do: String.to_integer(h, 16)
  def hex_to_int(int) when is_integer(int), do: int

  def int_to_hex(n) when is_integer(n) and n >= 0, do: "0x" <> Integer.to_string(n, 16)

  defp block_param(block) when is_integer(block) and block >= 0, do: int_to_hex(block)
  defp block_param(block) when is_binary(block), do: block

  defp curl_bin, do: System.find_executable("curl") || "curl"
end
