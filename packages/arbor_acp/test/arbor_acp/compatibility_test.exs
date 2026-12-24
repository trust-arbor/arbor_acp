defmodule Arbor.ACP.CompatTest do
  use ExUnit.Case, async: true

  alias Arbor.ACP.Compat, as: ACPCompat

  @sha_a String.duplicate("a", 40)
  @sha_b String.duplicate("b", 40)

  @manifest %{
    "schemaVersion" => 1,
    "catalog" => %{
      "source" => "https://example.test/agents.md",
      "agents" => ["Agent One", "Agent Two"]
    },
    "registry" => %{
      "source" => "https://example.test/registry.json",
      "agents" => [
        %{"id" => "agent-one", "version" => "1.0.0"},
        %{"id" => "agent-two", "version" => "2.0.0"}
      ]
    },
    "adapterUpstreams" => [
      %{
        "id" => "reference-adapter",
        "adapter" => "Arbor.ACP.Adapters.Reference",
        "repository" => "https://github.com/example/reference-adapter",
        "branch" => "main",
        "commit" => @sha_a
      }
    ],
    "interopAgents" => [
      %{
        "id" => "agent-one",
        "catalogName" => "Agent One",
        "tier" => "initialize",
        "command" => ["agent-one", "--acp"]
      }
    ]
  }

  describe "validate_manifest/1" do
    test "accepts a complete reviewed manifest" do
      assert :ok = ACPCompat.validate_manifest(@manifest)
    end

    test "rejects duplicate executable entries" do
      duplicate = hd(@manifest["interopAgents"])
      manifest = put_in(@manifest, ["interopAgents"], [duplicate, duplicate])

      assert {:error, :duplicate_interop_agents} = ACPCompat.validate_manifest(manifest)
    end

    test "requires HTTPS drift sources" do
      manifest = put_in(@manifest, ["catalog", "source"], "http://example.test/agents.md")

      assert {:error, {:invalid_source, "catalog"}} = ACPCompat.validate_manifest(manifest)
    end

    test "requires full immutable upstream revisions" do
      manifest = put_in(@manifest, ["adapterUpstreams", Access.at(0), "commit"], "main")

      assert {:error, :invalid_adapter_upstreams} = ACPCompat.validate_manifest(manifest)
    end

    test "rejects mutable npx package commands" do
      manifest =
        put_in(
          @manifest,
          ["interopAgents", Access.at(0), "command"],
          ["npx", "-y", "agent-one"]
        )

      assert {:error, :invalid_interop_agents} = ACPCompat.validate_manifest(manifest)
    end
  end

  describe "parse_catalog/1" do
    test "reads plain and linked names from the first column of the agent table" do
      markdown = """
      # Agents

      > [card] [Install from the registry](https://example.test/registry.md)

      - [A bullet outside the table](https://example.test/bullet)

      ## Manual setup

      | Agent | Command or setup instructions |
      | - | - |
      | acp-llm-adapter | [Adapter for DeepSeek](https://example.test/adapter) |
      | [Docker Agent (cagent)](https://example.test/cagent) | [Serve over ACP](https://example.test/docs) |
      | [GitHub Copilot CLI](https://example.test/copilot) | [`copilot --acp`](https://example.test/a) ([preview](https://example.test/b)) |
      | Docker's helper | `helper acp` |
      | Pipe \\| Agent | `pipe acp` |

      ## Add an Agent

      | Client | Notes |
      | :--- | :--- |
      | Not An Agent | ignored |
      """

      assert {:ok,
              [
                "Docker Agent (cagent)",
                "Docker's helper",
                "GitHub Copilot CLI",
                "Pipe | Agent",
                "acp-llm-adapter"
              ]} = ACPCompat.parse_catalog(markdown)
    end

    test "keeps only the text of a link that does not start the name cell" do
      markdown = """
      | Agent | Command |
      |---|---|
      | Foo ([site](https://example.test/foo)) | `foo acp` |
      """

      assert {:ok, ["Foo (site)"]} = ACPCompat.parse_catalog(markdown)
    end

    test "reads link text with brackets and destinations with parentheses" do
      markdown = """
      | Agent | Command |
      | - | - |
      | [Agent [beta]](https://example.test/beta) | `beta acp` |
      | [Wiki](https://example.test/wiki/Wiki_(agent)) | `wiki acp` |
      | Foo ([bar](https://example.test/wiki/Foo_(bar))) | `foo acp` |
      | [Docs](/docs/docs) (preview) | `docs acp` |
      """

      assert {:ok, ["Agent [beta]", "Docs", "Foo (bar)", "Wiki"]} =
               ACPCompat.parse_catalog(markdown)
    end

    test "ignores tables and bullets in code blocks" do
      markdown = """
      ```markdown
      | Agent | Command |
      | - | - |
      | Fenced Example | `example acp` |
      ```

      ~~~~
      - [Fenced Bullet](https://example.test/fenced)
      ~~~
      ~~~~

          | Agent | Command |
          | - | - |
          | Indented Example | `example acp` |

      | Agent | Command |
      | - | - |
      | Real | `real acp` |
      """

      assert {:ok, ["Real"]} = ACPCompat.parse_catalog(markdown)

      fenced_bullet_only = """
      ```
      - [Fenced Bullet](https://example.test/fenced)
      ```
      """

      assert {:error, :no_catalog_agents_found} = ACPCompat.parse_catalog(fenced_bullet_only)

      code_span = """
      ```acp``` is the command line.

      | Agent | Command |
      | - | - |
      | After Span | `after acp` |
      """

      assert {:ok, ["After Span"]} = ACPCompat.parse_catalog(code_span)
    end

    test "ends a table where the next agent table starts" do
      markdown = """
      | Agent | Command |
      | - | - |
      | One | `one` |
      | Agent | Command |
      | :--- | :--- |
      | Two | `two` |
      """

      assert {:ok, ["One", "Two"]} = ACPCompat.parse_catalog(markdown)
    end

    test "strips only one outer pipe from each side of a row" do
      markdown = """
      || Agent | Command |
      || - | - |
      || Shifted | `shifted acp` |

      | Agent | Command |
      | - | - |
      || `second column` |
      | Escaped \\|
      """

      assert {:ok, ["Escaped |"]} = ACPCompat.parse_catalog(markdown)

      bad_separator = """
      | Agent | Command |
      | - ||
      | Foo | `foo acp` |
      """

      assert {:error, :no_catalog_agents_found} = ACPCompat.parse_catalog(bad_separator)
    end

    test "extracts only the primary link from agent bullets on the older page" do
      markdown = """
      # Agents

      The following agents can be used with an ACP Client:

      - [Agent Two](https://example.test/two)
      - [Agent One](https://example.test/one) (via [adapter](https://example.test/adapter))
      """

      assert {:ok, ["Agent One", "Agent Two"]} = ACPCompat.parse_catalog(markdown)
    end

    test "fails closed when the page has neither an agent table nor agent bullets" do
      assert {:error, :no_catalog_agents_found} = ACPCompat.parse_catalog("# Agents\nNo list")

      other_table = """
      | Client | Command |
      | - | - |
      | Zed | `zed` |
      """

      assert {:error, :no_catalog_agents_found} = ACPCompat.parse_catalog(other_table)

      header_only = """
      | Agent | Command |
      | - | - |
      """

      assert {:error, :no_catalog_agents_found} = ACPCompat.parse_catalog(header_only)
    end

    test "fails closed on an empty agent table even when the page has bullets" do
      markdown = """
      - [ACP Registry](https://example.test/registry)

      | Agent | Command |
      | - | - |
      | | `nameless acp` |
      """

      assert {:error, :no_catalog_agents_found} = ACPCompat.parse_catalog(markdown)

      header_only = """
      - [ACP Registry](https://example.test/registry)

      | Agent | Command |
      | - | - |
      """

      assert {:error, :no_catalog_agents_found} = ACPCompat.parse_catalog(header_only)
    end
  end

  describe "registry_snapshot/1" do
    test "keeps stable identity and version fields in id order" do
      registry = %{
        "agents" => [
          %{"id" => "z", "version" => "2.0.0", "description" => "ignored"},
          %{"id" => "a", "version" => "1.0.0", "distribution" => %{}}
        ]
      }

      assert {:ok,
              [
                %{"id" => "a", "version" => "1.0.0"},
                %{"id" => "z", "version" => "2.0.0"}
              ]} = ACPCompat.registry_snapshot(registry)
    end
  end

  describe "compare/2" do
    test "reports catalog, registry, and adapter upstream drift" do
      snapshots = %{
        catalog: ["Agent One", "Agent Three"],
        registry: [
          %{"id" => "agent-one", "version" => "1.1.0"},
          %{"id" => "agent-three", "version" => "3.0.0"}
        ],
        upstreams: %{"reference-adapter" => @sha_b}
      }

      drift = ACPCompat.compare(@manifest, snapshots)

      assert %{
               "kind" => "catalog",
               "added" => ["Agent Three"],
               "removed" => ["Agent Two"]
             } in drift

      assert registry = Enum.find(drift, &(&1["kind"] == "registry"))
      assert registry["added"] == ["agent-three"]
      assert registry["removed"] == ["agent-two"]

      assert registry["versionChanges"] == [
               %{
                 "id" => "agent-one",
                 "expectedVersion" => "1.0.0",
                 "actualVersion" => "1.1.0"
               }
             ]

      assert upstream = Enum.find(drift, &(&1["kind"] == "adapter_upstream"))
      assert upstream["expected"] == @sha_a
      assert upstream["actual"] == @sha_b
      assert upstream["compareUrl"] =~ "/compare/#{@sha_a}...#{@sha_b}"
    end

    test "returns no drift for matching snapshots" do
      snapshots = %{
        catalog: @manifest["catalog"]["agents"],
        registry: @manifest["registry"]["agents"],
        upstreams: %{"reference-adapter" => @sha_a}
      }

      assert ACPCompat.compare(@manifest, snapshots) == []
    end
  end

  test "duplicate remote registry ids cannot mask drift" do
    agents = @manifest["registry"]["agents"]

    assert {:error, :invalid_registry_agent} =
             ACPCompat.registry_snapshot(%{"agents" => agents ++ agents})
  end

  test "only forward registry bumps alone are report-only" do
    snapshots = %{
      catalog: @manifest["catalog"]["agents"],
      registry: [
        %{"id" => "agent-one", "version" => "1.0.1"},
        %{"id" => "agent-two", "version" => "2.1.0"}
      ],
      upstreams: %{"reference-adapter" => @sha_a}
    }

    report = %{errors: [], drift: ACPCompat.compare(@manifest, snapshots)}
    refute ACPCompat.blocking?(report)
    assert ACPCompat.format_report(report) =~ "report-only"
    assert ACPCompat.format_report(report) =~ "1.0.1"
    assert ACPCompat.blocking?(%{report | errors: [%{"source" => "catalog"}]})

    for changed <- [
          %{snapshots | catalog: []},
          %{snapshots | upstreams: %{"reference-adapter" => @sha_b}},
          %{snapshots | registry: tl(snapshots.registry)},
          %{snapshots | registry: [%{"id" => "new", "version" => "1.0.0"} | snapshots.registry]},
          put_in(snapshots, [:registry, Access.at(0), "version"], "0.9.0"),
          put_in(snapshots, [:registry, Access.at(0), "version"], "invalid")
        ] do
      assert ACPCompat.blocking?(%{report | drift: ACPCompat.compare(@manifest, changed)})
    end
  end

  describe "check_remote/2" do
    test "fetches all source types through the injected HTTP client" do
      parent = self()

      http_client = fn url, headers, _timeout, _options ->
        send(parent, {:request, url, headers})

        case url do
          "https://example.test/agents.md" ->
            {:ok,
             "- [Agent One](https://example.test/one)\n" <>
               "- [Agent Two](https://example.test/two)\n"}

          "https://example.test/registry.json" ->
            {:ok, Jason.encode!(%{"agents" => @manifest["registry"]["agents"]})}

          "https://api.github.com/repos/example/reference-adapter/commits/main" ->
            {:ok, Jason.encode!(%{"sha" => @sha_a})}
        end
      end

      report = ACPCompat.check_remote(@manifest, http_client: http_client)

      assert report.drift == []
      assert report.errors == []
      assert_receive {:request, "https://example.test/agents.md", _headers}
      assert_receive {:request, "https://example.test/registry.json", _headers}

      assert_receive {:request,
                      "https://api.github.com/repos/example/reference-adapter/commits/main",
                      _headers}
    end

    test "reports source failures without treating empty fetches as authoritative removals" do
      http_client = fn _url, _headers, _timeout, _options -> {:error, :offline} end

      report = ACPCompat.check_remote(@manifest, http_client: http_client)

      assert length(report.errors) == 3
      assert Enum.any?(report.errors, &(&1["source"] == "catalog"))
      assert Enum.any?(report.errors, &(&1["source"] == "registry"))
      assert Enum.any?(report.errors, &(&1["source"] == "adapter_upstream:reference-adapter"))
    end

    test "does not forward the GitHub token on a cross-origin redirect" do
      parent = self()
      secret = "compat-redirect-secret-#{System.unique_integer([:positive])}"

      # Use a different hostname and port for the second origin, but bind
      # the assigned IPv4 loopback address (macOS need not have 127.0.0.2).
      # Assert that the hop itself never occurs, even if a client would strip
      # Authorization before following it.
      {_target_pid, target_port} =
        start_http_stub(
          fn request ->
            send(parent, {:target_request, request.headers})

            http_response(
              200,
              [{"content-type", "application/json"}],
              Jason.encode!(%{"sha" => @sha_a})
            )
          end,
          {127, 0, 0, 1}
        )

      location = "http://localhost:#{target_port}/leaked.json"

      # Prove the exact redirect destination is reachable before asserting no replay.
      assert {:ok, _body} = replay_http_get(location, [], 2_000, autoredirect: false)
      assert_receive {:target_request, _probe_headers}

      {_origin_pid, origin_port} =
        start_http_stub(fn request ->
          send(parent, {:origin_request, request.headers})
          http_response(302, [{"location", location}], "")
        end)

      http_client = fn url, headers, timeout, options ->
        cond do
          String.starts_with?(url, "https://api.github.com/") ->
            replay_http_get(
              "http://127.0.0.1:#{origin_port}/repos/example/reference-adapter/commits/main",
              headers,
              timeout,
              options
            )

          url == @manifest["catalog"]["source"] ->
            {:ok,
             "- [Agent One](https://example.test/one)\n" <>
               "- [Agent Two](https://example.test/two)\n"}

          url == @manifest["registry"]["source"] ->
            {:ok, Jason.encode!(%{"agents" => @manifest["registry"]["agents"]})}
        end
      end

      report =
        ACPCompat.check_remote(@manifest,
          http_client: http_client,
          github_token: secret,
          timeout: 2_000
        )

      assert_receive {:origin_request, origin_headers}
      assert authorization_value(origin_headers) == "Bearer #{secret}"

      refute_received {:target_request, _headers}

      assert Enum.any?(report.errors, fn error ->
               error["source"] == "adapter_upstream:reference-adapter"
             end)
    end

    test "default HTTP client does not follow a catalog redirect to a second origin" do
      parent = self()

      {_target_pid, target_port} =
        start_http_stub(
          fn request ->
            send(parent, {:target_request, request.headers})

            http_response(
              200,
              [{"content-type", "text/markdown"}],
              "- [Agent One](https://example.test/one)\n- [Agent Two](https://example.test/two)\n"
            )
          end,
          {127, 0, 0, 1}
        )

      location = "http://localhost:#{target_port}/agents.md"

      # Prove the exact redirect destination is reachable before asserting no replay.
      assert {:ok, _body} = replay_http_get(location, [], 2_000, autoredirect: false)
      assert_receive {:target_request, _probe_headers}

      {_origin_pid, origin_port} =
        start_http_stub(fn request ->
          send(parent, {:origin_request, request.headers})
          http_response(302, [{"location", location}], "")
        end)

      # Use the production http_get (no injected client). Catalog is a local
      # http:// origin; registry and GitHub are pointed at addresses that fail
      # without a network hop so this only exercises the default client.
      manifest =
        @manifest
        |> put_in(["catalog", "source"], "http://127.0.0.1:#{origin_port}/agents.md")
        |> put_in(["registry", "source"], "http://127.0.0.1:1/registry.json")
        |> put_in(
          ["adapterUpstreams", Access.at(0), "repository"],
          "https://example.test/not-github"
        )

      report = ACPCompat.check_remote(manifest, timeout: 2_000)

      assert_receive {:origin_request, _origin_headers}
      refute_received {:target_request, _headers}

      assert Enum.any?(report.errors, fn error ->
               error["source"] == "catalog"
             end)
    end
  end

  describe "interop_agent/2" do
    test "returns only explicitly reviewed executable entries" do
      assert {:ok, %{"command" => ["agent-one", "--acp"]}} =
               ACPCompat.interop_agent(@manifest, "agent-one")

      assert {:error, :unknown_agent} = ACPCompat.interop_agent(@manifest, "not-reviewed")
    end
  end

  describe "checked-in manifest" do
    test "tracks the full catalog baseline and all adapter reference repositories" do
      assert {:ok, manifest} = ACPCompat.load_manifest()
      assert length(manifest["catalog"]["agents"]) == 60
      assert "Empryo" in manifest["catalog"]["agents"]
      assert "Piⁿ" in manifest["catalog"]["agents"]
      assert length(manifest["registry"]["agents"]) == 46

      repositories = Enum.map(manifest["adapterUpstreams"], & &1["repository"])

      assert "https://github.com/agentclientprotocol/claude-agent-acp" in repositories
      assert "https://github.com/agentclientprotocol/codex-acp" in repositories
      assert "https://github.com/svkozak/pi-acp" in repositories
      assert "https://github.com/zai-org/ZCode" in repositories

      assert Enum.sort(Enum.map(manifest["adapterUpstreams"], & &1["id"])) ==
               ~w(claude-agent-acp codex-acp pi-acp zcode)

      assert Enum.sort(Enum.map(manifest["interopAgents"], & &1["id"])) ==
               ~w(claude-acp codex-acp gemini pi-acp)
    end
  end

  defp replay_http_get(url, headers, timeout, options) do
    _ = Application.ensure_all_started(:inets)

    request = {String.to_charlist(url), charlist_headers(headers)}
    http_options = [timeout: timeout, connect_timeout: timeout] ++ List.wrap(options)

    case :httpc.request(:get, request, http_options, body_format: :binary) do
      {:ok, {{_, status, _}, _response_headers, body}} when status in 200..299 ->
        {:ok, body}

      {:ok, {{_, status, reason}, _response_headers, _body}} ->
        {:error, {:http_error, status, to_string(reason)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp charlist_headers(headers) do
    Enum.map(headers, fn {name, value} ->
      {String.to_charlist(name), String.to_charlist(value)}
    end)
  end

  defp authorization_value(headers) do
    Enum.find_value(headers, fn {name, value} ->
      if name == "authorization", do: value
    end)
  end

  defp start_http_stub(handler, ip \\ {127, 0, 0, 1}) do
    {:ok, listen} =
      :gen_tcp.listen(0, [
        :binary,
        active: false,
        packet: :raw,
        reuseaddr: true,
        ip: ip,
        backlog: 16
      ])

    {:ok, port} = :inet.port(listen)

    pid =
      spawn_link(fn ->
        http_stub_loop(listen, handler)
      end)

    on_exit(fn ->
      if Process.alive?(pid), do: Process.exit(pid, :kill)
      :gen_tcp.close(listen)
    end)

    {pid, port}
  end

  defp http_stub_loop(listen, handler) do
    case :gen_tcp.accept(listen, 5_000) do
      {:ok, socket} ->
        _ = serve_http_stub(socket, handler)
        :gen_tcp.close(socket)
        http_stub_loop(listen, handler)

      {:error, :timeout} ->
        http_stub_loop(listen, handler)

      {:error, _reason} ->
        :ok
    end
  end

  defp serve_http_stub(socket, handler) do
    with {:ok, request} <- recv_http_request(socket) do
      :gen_tcp.send(socket, handler.(request))
    end
  end

  defp recv_http_request(socket), do: recv_http_request(socket, "")

  defp recv_http_request(socket, acc) do
    case :gen_tcp.recv(socket, 0, 2_000) do
      {:ok, data} ->
        acc = acc <> data

        case String.split(acc, "\r\n\r\n", parts: 2) do
          [header_block, _body] -> {:ok, parse_http_request(header_block)}
          _ -> recv_http_request(socket, acc)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_http_request(header_block) do
    [request_line | header_lines] = String.split(header_block, "\r\n")
    [method, path | _] = String.split(request_line, " ")

    headers =
      Enum.map(header_lines, fn line ->
        [name, value] = String.split(line, ":", parts: 2)
        {String.downcase(String.trim(name)), String.trim(value)}
      end)

    %{method: method, path: path, headers: headers}
  end

  defp http_response(status, headers, body) when is_binary(body) do
    status_line =
      case status do
        200 -> "HTTP/1.1 200 OK"
        302 -> "HTTP/1.1 302 Found"
        _ -> "HTTP/1.1 #{status} X"
      end

    header_lines =
      [
        {"content-length", Integer.to_string(byte_size(body))},
        {"connection", "close"}
        | headers
      ]
      |> Enum.map(fn {name, value} -> "#{name}: #{value}" end)
      |> Enum.join("\r\n")

    "#{status_line}\r\n#{header_lines}\r\n\r\n#{body}"
  end
end
