defmodule Arbor.ACP.Internal.McpTest do
  use ExUnit.Case, async: true

  alias Arbor.ACP.Internal.Mcp

  test "extracts acp server ids and rejects duplicates or malformed entries" do
    servers = [
      %{"name" => "local", "command" => "/usr/bin/server", "args" => [], "env" => []},
      %{"type" => "acp", "name" => "tools", "serverId" => "tools"},
      %{type: :acp, name: "docs", server_id: "docs", meta: %{"trace" => "1"}}
    ]

    assert {:ok, ["tools", "docs"]} = Mcp.acp_server_ids(servers)

    assert {:error, :duplicate_mcp_server_id} =
             Mcp.acp_server_ids([
               %{"type" => "acp", "name" => "tools", "serverId" => "tools"},
               %{"type" => "acp", "name" => "again", "serverId" => "tools"}
             ])

    assert {:ok, [""]} =
             Mcp.acp_server_ids([%{"type" => "acp", "name" => "", "serverId" => ""}])

    assert {:error, :invalid_params} =
             Mcp.acp_server_ids([%{"type" => "acp", "name" => "tools", "serverId" => <<0xFF>>}])

    assert {:error, :invalid_params} =
             Mcp.acp_server_ids([
               %{"type" => "acp", "name" => "tools", "serverId" => "tools", "_meta" => %{atom: 1}}
             ])

    assert {:error, :invalid_params} = Mcp.acp_server_ids(:nope)
  end

  test "normalizes an acp server and leaves other transports unchanged" do
    assert {:acp, "tools", %{"type" => "acp", "name" => "tools", "serverId" => "tools"}} =
             Mcp.normalize_server(%{type: "acp", name: "tools", serverId: "tools", meta: nil})

    assert :other = Mcp.normalize_server(%{"type" => "http", "name" => "docs"})
    assert :invalid = Mcp.normalize_server("acp")
  end

  test "decodes an inner result, including null, ahead of an inner error" do
    assert {:ok, %{"tools" => []}} = Mcp.decode_response(%{"result" => %{"tools" => []}})
    assert {:ok, nil} = Mcp.decode_response(%{"result" => nil})

    assert {:ok, nil} =
             Mcp.decode_response(%{
               "result" => nil,
               "error" => %{"code" => 1, "message" => "ignored"}
             })

    error = %{"code" => -32_601, "message" => "Method not found", "extra" => true}
    assert {:error, {:mcp_error, ^error}} = Mcp.decode_response(%{"error" => error})

    assert {:error, {:mcp_error, %{"code" => 1, "message" => "", "data" => nil}}} =
             Mcp.decode_response(%{"error" => %{"code" => 1, "message" => "", "data" => nil}})

    assert {:error, :invalid_params} =
             Mcp.decode_response(%{
               "result" => :nope,
               "error" => %{"code" => 1, "message" => "no"}
             })

    assert {:error, :invalid_params} =
             Mcp.decode_response(%{"error" => %{"code" => 2_147_483_648, "message" => "too big"}})

    assert {:error, :invalid_params} = Mcp.decode_response(%{})
    assert Mcp.mcp_error?(%{"code" => -2_147_483_648, "message" => "low"})
    refute Mcp.mcp_error?(%{"code" => 1.0, "message" => "float"})
  end

  test "validates mcp/message params" do
    assert :ok =
             Mcp.validate_message(%{
               "serverId" => "tools",
               "requestId" => "req-1",
               "method" => "tools/list",
               "params" => nil,
               "_meta" => %{}
             })

    assert :ok =
             Mcp.validate_message(%{
               "serverId" => "",
               "requestId" => "",
               "method" => ""
             })

    assert {:error, :invalid_params} =
             Mcp.validate_message(%{
               "serverId" => <<0xFF>>,
               "requestId" => "req-1",
               "method" => "tools/list"
             })

    assert {:error, :invalid_params} =
             Mcp.validate_message(%{
               "serverId" => "tools",
               "requestId" => "req-1",
               "method" => "tools/list",
               "params" => ["not", "an", "object"]
             })
  end

  test "reserves, binds, reuses, and releases server ids" do
    table = Mcp.new()
    assert {:ok, pending} = Mcp.begin_new(table, "open-1", ["tools"])
    assert {:pending, nil} = Mcp.session_id(pending, "tools")
    assert {:error, :mcp_server_id_in_use} = Mcp.begin_new(pending, "open-2", ["tools"])

    assert {:error, :duplicate_mcp_server_id} = Mcp.begin_new(table, "open-1", ["tools", "tools"])
    assert table == Mcp.new()

    {aborted, []} = Mcp.abort(pending, "open-1")
    assert :error = Mcp.session_id(aborted, "tools")

    bound = commit_new(table, "open-1", "session-1", ["tools"])
    assert Mcp.declared?(bound, "session-1", "tools")
    assert {:ok, "session-1"} = Mcp.session_id(bound, "tools")
    assert {:error, :mcp_server_id_in_use} = Mcp.begin_new(bound, "fork-1", ["tools"])

    assert {:ok, reused} = Mcp.begin_existing(bound, "session-1", "load-1", ["tools", "docs"])
    assert {:pending, "session-1"} = Mcp.session_id(reused, "docs")
    assert {:ok, "session-1"} = Mcp.session_id(reused, "tools")

    {kept, []} = Mcp.abort(reused, "load-1")
    assert Mcp.declared?(kept, "session-1", "tools")
    assert :error = Mcp.session_id(kept, "docs")

    {:ok, replacing} = Mcp.begin_existing(kept, "session-1", "load-2", ["docs"])
    {replaced, dropped} = Mcp.commit_existing(replacing, "load-2", "session-1", ["docs"])
    assert dropped == []
    refute Mcp.declared?(replaced, "session-1", "tools")
    assert Mcp.declared?(replaced, "session-1", "docs")
    assert {:ok, freed} = Mcp.begin_new(replaced, "open-3", ["tools"])
    assert {:pending, nil} = Mcp.session_id(freed, "tools")

    {cleared, []} = Mcp.commit_existing(replaced, "load-3", "session-1", [])
    assert :error = Mcp.session_id(cleared, "docs")
  end

  test "holds ids a lifecycle call keeps or releases until it finishes" do
    table = commit_new(Mcp.new(), "open-1", "session-1", ["tools", "docs"])

    assert {:ok, keeping} = Mcp.begin_existing(table, "session-1", "keep", ["tools", "extra"])
    assert {:ok, "session-1"} = Mcp.session_id(keeping, "tools")
    assert {:ok, "session-1"} = Mcp.session_id(keeping, "docs")
    assert {:pending, "session-1"} = Mcp.session_id(keeping, "extra")

    assert {:error, :mcp_server_id_in_use} =
             Mcp.begin_existing(keeping, "session-1", "drop", [])

    assert {:error, :mcp_server_id_in_use} = Mcp.begin_new(keeping, "open-2", ["tools"])
    assert {:error, :mcp_server_id_in_use} = Mcp.begin_new(keeping, "open-2", ["docs"])
    assert {:error, :mcp_server_id_in_use} = Mcp.begin_new(keeping, "open-2", ["extra"])

    {kept, []} = Mcp.commit_existing(keeping, "keep", "session-1", ["tools", "extra"])
    assert {:ok, "session-1"} = Mcp.session_id(kept, "tools")
    assert {:ok, "session-1"} = Mcp.session_id(kept, "extra")
    refute Mcp.declared?(kept, "session-1", "docs")

    {:ok, again} = Mcp.begin_existing(table, "session-1", "keep", ["tools"])
    {released, []} = Mcp.abort(again, "keep")
    assert {:ok, "session-1"} = Mcp.session_id(released, "tools")
    assert {:ok, "session-1"} = Mcp.session_id(released, "docs")
    assert {:error, :mcp_server_id_in_use} = Mcp.begin_new(released, "open-2", ["tools"])
  end

  test "a load that releases ids blocks a concurrent claim until it commits" do
    table = commit_new(Mcp.new(), "open-1", "session-1", ["tools"])

    assert {:ok, dropping} = Mcp.begin_existing(table, "session-1", "drop", [])
    assert {:ok, "session-1"} = Mcp.session_id(dropping, "tools")

    assert {:error, :mcp_server_id_in_use} =
             Mcp.begin_existing(dropping, "session-1", "keep", ["tools"])

    assert {:error, :mcp_server_id_in_use} = Mcp.begin_new(dropping, "open-2", ["tools"])

    {cleared, []} = Mcp.commit_existing(dropping, "drop", "session-1", [])
    assert :error = Mcp.session_id(cleared, "tools")
    assert {:ok, _claimed} = Mcp.begin_new(cleared, "open-2", ["tools"])
  end

  test "commit_existing drops in-flight requests for servers removed from the session" do
    table =
      Mcp.new()
      |> commit_new("open-1", "session-1", ["tools", "docs"])
      |> track!("session-1", "tools", "req-tools", 1)
      |> track!("session-1", "docs", "req-docs", 2)

    {:ok, pending} = Mcp.begin_existing(table, "session-1", "load-1", ["docs"])
    {replaced, dropped} = Mcp.commit_existing(pending, "load-1", "session-1", ["docs"])

    assert [%{request_id: "req-tools", outer_id: 1}] = dropped
    assert Mcp.lookup(replaced, "docs", "req-docs")
    assert Mcp.lookup(replaced, "tools", "req-tools") == nil

    {released, released_requests} = Mcp.release_session(replaced, "session-1")
    assert [%{request_id: "req-docs"}] = released_requests
    assert :error = Mcp.session_id(released, "docs")
    assert {:ok, _reused} = Mcp.begin_new(released, "open-2", ["docs"])
  end

  test "release_session waits for an in-flight load hold" do
    table = commit_new(Mcp.new(), "open-1", "session-1", ["tools"])
    {:ok, held} = Mcp.begin_existing(table, "session-1", "load-1", ["tools"])
    {waiting, []} = Mcp.release_session(held, "session-1")

    assert {:ok, "session-1"} = Mcp.session_id(waiting, "tools")

    assert {:error, :mcp_server_id_in_use} = Mcp.begin_new(waiting, "open-2", ["tools"])

    {released, []} = Mcp.commit_existing(waiting, "load-1", "session-1", ["tools"])
    assert :error = Mcp.session_id(released, "tools")
    assert {:ok, _claimed} = Mcp.begin_new(released, "open-2", ["tools"])

    {:ok, again} = Mcp.begin_existing(table, "session-1", "load-2", ["tools"])
    {waiting, []} = Mcp.release_session(again, "session-1")
    {aborted, []} = Mcp.abort(waiting, "load-2")
    assert :error = Mcp.session_id(aborted, "tools")
    refute Mcp.release_pending?(aborted, "session-1")
    assert {:ok, _after_abort} = Mcp.begin_new(aborted, "open-3", ["tools"])
  end

  test "release_session covers an id reserved before the session owns any" do
    {:ok, held} = Mcp.begin_existing(Mcp.new(), "session-1", "load-1", ["tools"])
    assert {:pending, "session-1"} = Mcp.session_id(held, "tools")

    {waiting, []} = Mcp.release_session(held, "session-1")
    assert Mcp.release_pending?(waiting, "session-1")
    assert {:pending, "session-1"} = Mcp.session_id(waiting, "tools")
    assert {:error, :mcp_server_id_in_use} = Mcp.begin_new(waiting, "open-2", ["tools"])

    {released, []} = Mcp.commit_existing(waiting, "load-1", "session-1", ["tools"])
    assert :error = Mcp.session_id(released, "tools")
    refute Mcp.release_pending?(released, "session-1")
    assert {:ok, _claimed} = Mcp.begin_new(released, "open-2", ["tools"])

    {:ok, again} = Mcp.begin_existing(Mcp.new(), "session-1", "load-2", ["tools"])
    {waiting, []} = Mcp.release_session(again, "session-1")
    {aborted, []} = Mcp.abort(waiting, "load-2")
    refute Mcp.release_pending?(aborted, "session-1")
    assert :error = Mcp.session_id(aborted, "tools")

    {:ok, reopened} = Mcp.begin_existing(aborted, "session-1", "load-3", ["tools"])
    {bound, []} = Mcp.commit_existing(reopened, "load-3", "session-1", ["tools"])
    assert {:ok, "session-1"} = Mcp.session_id(bound, "tools")
  end

  test "a close waits for every in-flight reservation of a session that owns nothing" do
    {:ok, first} = Mcp.begin_existing(Mcp.new(), "session-1", "load-a", ["tools"])
    {:ok, both} = Mcp.begin_existing(first, "session-1", "load-b", ["docs"])
    {waiting, []} = Mcp.release_session(both, "session-1")

    {mid, []} = Mcp.commit_existing(waiting, "load-a", "session-1", ["tools"])
    assert :error = Mcp.session_id(mid, "tools")
    assert {:pending, "session-1"} = Mcp.session_id(mid, "docs")
    assert Mcp.release_pending?(mid, "session-1")

    {done, []} = Mcp.commit_existing(mid, "load-b", "session-1", ["docs"])
    assert :error = Mcp.session_id(done, "docs")
    refute Mcp.release_pending?(done, "session-1")
    assert {:ok, _tools} = Mcp.begin_new(done, "open-2", ["tools"])
    assert {:ok, _docs} = Mcp.begin_new(done, "open-3", ["docs"])
  end

  test "a close waits for an in-flight lifecycle call that reserved nothing" do
    {:ok, reserved} = Mcp.begin_existing(Mcp.new(), "session-1", "load-a", ["tools"])
    {:ok, both} = Mcp.begin_existing(reserved, "session-1", "load-b", [])
    {waiting, []} = Mcp.release_session(both, "session-1")
    assert Mcp.release_pending?(waiting, "session-1")

    {mid, []} = Mcp.commit_existing(waiting, "load-a", "session-1", ["tools"])
    assert :error = Mcp.session_id(mid, "tools")
    assert Mcp.release_pending?(mid, "session-1")

    {done, []} = Mcp.commit_existing(mid, "load-b", "session-1", [])
    refute Mcp.release_pending?(done, "session-1")
    assert :error = Mcp.session_id(done, "tools")
    assert {:ok, _reclaimed} = Mcp.begin_new(done, "open-2", ["tools"])

    {:ok, reserved} = Mcp.begin_existing(Mcp.new(), "session-1", "load-c", ["tools"])
    {:ok, both} = Mcp.begin_existing(reserved, "session-1", "load-d", [])
    {waiting, []} = Mcp.release_session(both, "session-1")
    {mid, []} = Mcp.abort(waiting, "load-c")
    assert Mcp.release_pending?(mid, "session-1")
    {aborted, []} = Mcp.abort(mid, "load-d")
    refute Mcp.release_pending?(aborted, "session-1")
    assert :error = Mcp.session_id(aborted, "tools")
  end

  test "a lifecycle call that starts after a close does not inherit it" do
    {:ok, pending} = Mcp.begin_existing(Mcp.new(), "session-1", "load-a", [])
    {waiting, []} = Mcp.release_session(pending, "session-1")
    assert Mcp.release_pending?(waiting, "session-1")

    {:ok, resume} = Mcp.begin_existing(waiting, "session-1", "resume-b", ["fresh"])
    {bound, []} = Mcp.commit_existing(resume, "resume-b", "session-1", ["fresh"])
    assert {:ok, "session-1"} = Mcp.session_id(bound, "fresh")

    {settled, []} = Mcp.commit_existing(bound, "load-a", "session-1", [])
    assert {:ok, "session-1"} = Mcp.session_id(settled, "fresh")
    refute Mcp.release_pending?(settled, "session-1")
  end

  test "a close during a held load drops in-flight requests immediately" do
    table =
      Mcp.new()
      |> commit_new("open-1", "session-1", ["tools"])
      |> track!("session-1", "tools", "req-tools", 1)

    {:ok, held} = Mcp.begin_existing(table, "session-1", "load-1", ["tools"])
    {waiting, dropped} = Mcp.release_session(held, "session-1")

    assert [%{request_id: "req-tools", outer_id: 1}] = dropped
    assert Mcp.lookup(waiting, "tools", "req-tools") == nil
    assert {:ok, "session-1"} = Mcp.session_id(waiting, "tools")

    assert {:error, :unknown_mcp_server} =
             Mcp.track(waiting, entry("session-1", "tools", "req-next", 2), true)

    {released, []} = Mcp.commit_existing(waiting, "load-1", "session-1", ["tools"])
    assert :error = Mcp.session_id(released, "tools")
    refute Mcp.release_pending?(released, "session-1")
  end

  test "closing a session does not cancel a session/new reservation" do
    {:ok, reserved} = Mcp.begin_new(Mcp.new(), "open-1", ["tools"])
    {released, []} = Mcp.release_session(reserved, "session-1")
    assert {:pending, nil} = Mcp.session_id(released, "tools")
    refute Mcp.release_pending?(released, "session-1")
  end

  test "a load's pending id serves its session, and an abort or a close drops the requests" do
    {:ok, loading} = Mcp.begin_existing(Mcp.new(), "session-1", "load-1", ["tools"])

    assert {:error, :unknown_mcp_server} =
             Mcp.track(loading, entry("other", "tools", "req-other", 1), true)

    tracked = track!(loading, "session-1", "tools", "req-1", 1)
    {bound, []} = Mcp.commit_existing(tracked, "load-1", "session-1", ["tools"])
    assert %{session_id: "session-1"} = Mcp.lookup(bound, "tools", "req-1")

    {:ok, failing} = Mcp.begin_existing(Mcp.new(), "session-1", "load-2", ["tools"])
    failing = track!(failing, "session-1", "tools", "req-2", 2)
    {aborted, dropped} = Mcp.abort(failing, "load-2")
    assert [%{request_id: "req-2", outer_id: 2}] = dropped
    assert :error = Mcp.session_id(aborted, "tools")

    {:ok, closing} = Mcp.begin_existing(Mcp.new(), "session-1", "load-3", ["tools"])
    closing = track!(closing, "session-1", "tools", "req-3", 3)
    {closed, dropped} = Mcp.release_session(closing, "session-1")
    assert [%{request_id: "req-3", outer_id: 3}] = dropped

    assert {:error, :unknown_mcp_server} =
             Mcp.track(closed, entry("session-1", "tools", "req-4", 4), true)
  end

  test "a session/new reservation serves requests and hands them to the new session" do
    {:ok, opening} = Mcp.begin_new(Mcp.new(), "open-1", ["tools"])

    assert {:error, :unknown_mcp_server} =
             Mcp.track(opening, entry("session-1", "tools", "req-early", 1), true)

    tracked = track!(opening, nil, "tools", "req-1", 1)
    bound = Mcp.commit_new(tracked, "open-1", "session-1", ["tools"])
    assert %{session_id: "session-1"} = Mcp.lookup(bound, "tools", "req-1")
    assert {:ok, "session-1"} = Mcp.session_id(bound, "tools")

    {:ok, failing} = Mcp.begin_new(Mcp.new(), "open-2", ["tools"])
    failing = track!(failing, nil, "tools", "req-2", 2)
    {aborted, dropped} = Mcp.abort(failing, "open-2")
    assert [%{request_id: "req-2", outer_id: 2}] = dropped
    assert aborted == Mcp.new()
  end

  test "a load that started before a close serves nothing, even after a later call accepts the session" do
    {:ok, stale} = Mcp.begin_existing(Mcp.new(), "session-1", "load-a", ["tools"])
    {closed, []} = Mcp.release_session(stale, "session-1")
    {:ok, resuming} = Mcp.begin_unchanged(closed, "session-1", "resume-b")
    {accepted, []} = Mcp.finish_unchanged(resuming, "resume-b", "session-1")

    assert {:pending, "session-1"} = Mcp.session_id(accepted, "tools")

    assert {:error, :unknown_mcp_server} =
             Mcp.track(accepted, entry("session-1", "tools", "req-1", 1), true)

    {done, []} = Mcp.commit_existing(accepted, "load-a", "session-1", ["tools"])
    assert :error = Mcp.session_id(done, "tools")
    assert done.requests == %{}
    assert done.by_outer == %{}
  end

  test "a load that starts after a close serves its ids while an earlier load is in flight" do
    {:ok, stale} = Mcp.begin_existing(Mcp.new(), "session-1", "load-a", ["tools"])
    {closed, []} = Mcp.release_session(stale, "session-1")
    {:ok, fresh} = Mcp.begin_existing(closed, "session-1", "load-b", ["docs"])

    assert {:error, :unknown_mcp_server} =
             Mcp.track(fresh, entry("session-1", "tools", "req-stale", 1), true)

    tracked = track!(fresh, "session-1", "docs", "req-1", 2)
    {bound, []} = Mcp.commit_existing(tracked, "load-b", "session-1", ["docs"])
    assert %{session_id: "session-1"} = Mcp.lookup(bound, "docs", "req-1")

    assert {:error, :unknown_mcp_server} =
             Mcp.track(bound, entry("session-1", "tools", "req-stale", 3), true)

    {done, []} = Mcp.commit_existing(bound, "load-a", "session-1", ["tools"])
    assert %{session_id: "session-1"} = Mcp.lookup(done, "docs", "req-1")
    assert {:ok, "session-1"} = Mcp.session_id(done, "docs")
    assert :error = Mcp.session_id(done, "tools")
  end

  test "a failed load drops requests on its new id and keeps those on a bound id" do
    table = commit_new(Mcp.new(), "open-1", "session-1", ["tools"])
    {:ok, loading} = Mcp.begin_existing(table, "session-1", "load-1", ["tools", "docs"])
    loading = track!(loading, "session-1", "tools", "req-bound", 1)
    loading = track!(loading, "session-1", "docs", "req-new", 2)

    {aborted, dropped} = Mcp.abort(loading, "load-1")
    assert [%{request_id: "req-new", outer_id: 2}] = dropped
    assert %{session_id: "session-1"} = Mcp.lookup(aborted, "tools", "req-bound")
    assert :error = Mcp.session_id(aborted, "docs")
  end

  test "a session/new commit claims only the requests on its own ids" do
    {:ok, table} = Mcp.begin_new(Mcp.new(), "open-1", ["a"])
    {:ok, table} = Mcp.begin_new(table, "open-2", ["b"])
    table = track!(table, nil, "a", "req-a", 1)
    table = track!(table, nil, "b", "req-b", 2)

    table = Mcp.commit_new(table, "open-1", "session-a", ["a"])
    assert %{session_id: "session-a"} = Mcp.lookup(table, "a", "req-a")
    assert %{session_id: nil} = Mcp.lookup(table, "b", "req-b")

    {table, dropped} = Mcp.release_session(table, "session-a")
    assert [%{request_id: "req-a"}] = dropped
    assert %{session_id: nil} = Mcp.lookup(table, "b", "req-b")
  end

  test "an id held across a close is not restored by a later call that reopens the session" do
    table = commit_new(Mcp.new(), "open-1", "session-1", ["tools"])
    {:ok, held} = Mcp.begin_existing(table, "session-1", "load-a", ["tools"])
    {closed, []} = Mcp.release_session(held, "session-1")
    refute Mcp.declared?(closed, "session-1", "tools")

    {:ok, resuming} = Mcp.begin_unchanged(closed, "session-1", "resume-b")
    {reopened, []} = Mcp.finish_unchanged(resuming, "resume-b", "session-1")

    assert {:ok, "session-1"} = Mcp.session_id(reopened, "tools")
    refute Mcp.serving?(reopened, "session-1", "tools")
    refute Mcp.declared?(reopened, "session-1", "tools")

    assert {:error, :unknown_mcp_server} =
             Mcp.track(reopened, entry("session-1", "tools", "req-1", 1), true)

    assert {:error, :mcp_server_id_in_use} = Mcp.begin_new(reopened, "open-2", ["tools"])

    {done, []} = Mcp.commit_existing(reopened, "load-a", "session-1", ["tools"])
    assert :error = Mcp.session_id(done, "tools")
    assert done.sessions == %{}
    assert {:ok, _table} = Mcp.begin_new(done, "open-2", ["tools"])
  end

  test "an id closed under a resume that holds nothing is not restored either" do
    table = commit_new(Mcp.new(), "open-1", "session-1", ["tools", "docs"])
    {:ok, resuming} = Mcp.begin_unchanged(table, "session-1", "resume-a")
    {closed, []} = Mcp.release_session(resuming, "session-1")

    {:ok, loading} = Mcp.begin_existing(closed, "session-1", "load-b", ["docs", "extra"])
    assert {:pending, "session-1"} = Mcp.session_id(loading, "docs")
    assert Mcp.serving?(loading, "session-1", "docs")
    assert Mcp.serving?(loading, "session-1", "extra")
    refute Mcp.serving?(loading, "session-1", "tools")
    loading = track!(loading, "session-1", "docs", "req-setup", 1)

    {aborted, dropped} = Mcp.abort(loading, "load-b")
    assert [%{request_id: "req-setup"}] = dropped
    assert :error = Mcp.session_id(aborted, "docs")
    assert {:ok, "session-1"} = Mcp.session_id(aborted, "tools")

    {reopened, []} = Mcp.commit_existing(loading, "load-b", "session-1", ["docs", "extra"])

    assert :error = Mcp.session_id(reopened, "tools")
    assert Mcp.serving?(reopened, "session-1", "docs")
    assert Mcp.serving?(reopened, "session-1", "extra")

    assert %{session_id: "session-1"} = Mcp.lookup(reopened, "docs", "req-setup")

    {done, []} = Mcp.finish_unchanged(reopened, "resume-a", "session-1")
    assert Mcp.serving?(done, "session-1", "docs")
    assert Mcp.declared?(done, "session-1", "extra")
    assert done.sessions == %{"session-1" => MapSet.new(["docs", "extra"])}
  end

  test "a closed id a later load leaves out goes when the earlier call finishes first" do
    table = commit_new(Mcp.new(), "open-1", "session-1", ["tools", "docs"])
    {:ok, table} = Mcp.begin_unchanged(table, "session-1", "resume-a")
    {table, []} = Mcp.release_session(table, "session-1")
    {:ok, table} = Mcp.begin_existing(table, "session-1", "load-b", ["docs"])

    {table, []} = Mcp.finish_unchanged(table, "resume-a", "session-1")
    assert :error = Mcp.session_id(table, "tools")
    assert {:pending, "session-1"} = Mcp.session_id(table, "docs")
    assert table.sessions == %{}

    {table, []} = Mcp.commit_existing(table, "load-b", "session-1", ["docs"])
    assert table.sessions == %{"session-1" => MapSet.new(["docs"])}
    assert Map.keys(table.servers) == ["docs"]
    assert Mcp.serving?(table, "session-1", "docs")
  end

  test "a closed id goes when the last call from before the close finishes" do
    table = commit_new(Mcp.new(), "open-1", "session-1", ["tools"])
    {:ok, table} = Mcp.begin_unchanged(table, "session-1", "resume-a")
    {:ok, table} = Mcp.begin_unchanged(table, "session-1", "resume-b")
    {table, []} = Mcp.release_session(table, "session-1")
    {:ok, table} = Mcp.begin_unchanged(table, "session-1", "resume-c")
    {table, []} = Mcp.finish_unchanged(table, "resume-c", "session-1")

    {table, []} = Mcp.finish_unchanged(table, "resume-a", "session-1")
    assert {:ok, "session-1"} = Mcp.session_id(table, "tools")
    refute Mcp.serving?(table, "session-1", "tools")

    {table, []} = Mcp.abort(table, "resume-b")
    assert :error = Mcp.session_id(table, "tools")
    assert table.servers == %{}
  end

  test "tracks an in-flight request until it finishes" do
    table = commit_new(Mcp.new(), "open-1", "session-1", ["tools"])
    ref = make_ref()

    assert {:error, :unknown_mcp_server} =
             Mcp.track(table, entry("session-1", "missing", "req-1", 1), true)

    assert {:error, :too_many_pending_requests} =
             Mcp.track(table, entry("session-1", "tools", "req-1", 1), false)

    {:ok, tracked} = Mcp.track(table, entry("session-1", "tools", "req-1", 1, ref), true)

    assert {:error, :duplicate_request_id} =
             Mcp.track(tracked, entry("session-1", "tools", "req-1", 2), true)

    assert {:error, :duplicate_request_id} =
             Mcp.track(tracked, entry("session-1", "tools", "req-2", 1), true)

    assert %{outer_id: 1, ref: ^ref, token: ^ref} = Mcp.lookup(tracked, "tools", "req-1")
    assert %{request_id: "req-1"} = Mcp.lookup_outer(tracked, 1)

    {finished, open} = Mcp.finish(tracked, "tools", "req-1")
    assert finished.request_id == "req-1"
    assert Mcp.lookup(open, "tools", "req-1") == nil
    assert {nil, ^open} = Mcp.finish(open, "tools", "req-1")

    {:ok, again} = Mcp.track(open, entry("session-1", "tools", "req-1", 3), true)
    {by_outer, done} = Mcp.finish_outer(again, 3)
    assert by_outer.outer_id == 3
    assert Mcp.lookup_outer(done, 3) == nil
  end

  defp commit_new(table, token, session_id, ids) do
    {:ok, pending} = Mcp.begin_new(table, token, ids)
    Mcp.commit_new(pending, token, session_id, ids)
  end

  defp track!(table, session_id, server_id, request_id, outer_id) do
    {:ok, tracked} = Mcp.track(table, entry(session_id, server_id, request_id, outer_id), true)
    tracked
  end

  defp entry(session_id, server_id, request_id, outer_id, ref \\ nil) do
    %{
      session_id: session_id,
      server_id: server_id,
      request_id: request_id,
      outer_id: outer_id,
      ref: ref
    }
  end

  test "closed session ids do not accumulate history after lifecycle settlement" do
    table =
      Enum.reduce(1..500, Mcp.new(), fn n, table ->
        id = "session-#{n}"
        ids = if rem(n, 2) == 0, do: ["server"], else: []
        table = Mcp.commit_new(table, "new-#{n}", id, ids)
        {table, []} = Mcp.release_session(table, id)
        table
      end)

    assert table == Mcp.new()
  end

  test "closed epoch is retained until every older lifecycle token settles" do
    table = Mcp.commit_new(Mcp.new(), "open", "s", ["server"])
    {:ok, table} = Mcp.begin_existing(table, "s", "old", [])
    {table, []} = Mcp.release_session(table, "s")
    assert Mcp.token_closed?(table, "s", "old")
    {table, []} = Mcp.abort(table, "old")
    assert table == Mcp.new()
    {:ok, table} = Mcp.begin_existing(table, "s", "new", [])
    refute Mcp.token_closed?(table, "s", "new")
  end
end
