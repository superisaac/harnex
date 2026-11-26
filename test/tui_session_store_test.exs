defmodule Harnex.TUISessionStoreTest do
  use ExUnit.Case, async: false

  alias Harnex.TUI.{Adapter, Event, SessionStore, State, TermUIApp}

  setup do
    directory =
      Path.join(System.tmp_dir!(), "harnex-sessions-#{System.unique_integer([:positive])}")

    previous = Application.get_env(:harnex, :session_directory)
    Application.put_env(:harnex, :session_directory, directory)

    on_exit(fn ->
      if previous do
        Application.put_env(:harnex, :session_directory, previous)
      else
        Application.delete_env(:harnex, :session_directory)
      end

      File.rm_rf(directory)
    end)

    {:ok, session_directory: directory}
  end

  test "captures resumable settings without credentials or runtime handles" do
    state =
      State.new(
        workspace: "/tmp/project",
        model: "gpt-test",
        permission: "workspace-write + auto"
      )

    run_opts = [
      model: "gpt-test",
      provider: "openai",
      endpoint: "https://example.test/v1",
      api_key: "secret-key",
      adapter: %{api_key: "secret-key"},
      subscriber: self(),
      stream: true,
      ansi: false,
      fullscreen: true,
      skill_roots: ["/tmp/skills"],
      max_turns: 4,
      max_tool_calls: 9
    ]

    metadata = SessionStore.capture_session(state, run_opts)

    assert metadata.workspace == "/tmp/project"
    assert metadata.model == "gpt-test"
    assert metadata.permission == "workspace-write + auto"
    assert metadata.settings.provider == "openai"
    assert metadata.settings.max_turns == 4
    refute Map.has_key?(metadata.settings, :api_key)
    refute Map.has_key?(metadata.settings, :adapter)
    refute Map.has_key?(metadata.settings, :subscriber)
    refute inspect(metadata) =~ "secret-key"

    restored = SessionStore.session_options(metadata)

    assert restored[:workspace] == "/tmp/project"
    assert restored[:model] == "gpt-test"
    assert restored[:permission] == "workspace-write + auto"
    assert restored[:endpoint] == "https://example.test/v1"
    assert restored[:max_turns] == 4
    refute Keyword.has_key?(restored, :api_key)
    refute Keyword.has_key?(restored, :adapter)
  end

  test "stores session metadata once and resumes it from the log" do
    path = temp_session_path("resume")
    state = State.new(workspace: "/tmp/project", model: "gpt-test")
    run_opts = [provider: "openai", model: "gpt-test", max_turns: 3]

    assert :ok = SessionStore.start_session(path, "run-1", state, run_opts)

    assert :ok =
             SessionStore.ensure_session(path, "run-1", %{
               workspace: "/tmp/other",
               model: "other",
               permission: "read-only",
               settings: %{}
             })

    assert {:ok, metadata} = SessionStore.session_info(path)
    assert metadata.session_id == "run-1"
    assert metadata.workspace == "/tmp/project"
    assert metadata.model == "gpt-test"

    assert {:ok, events, _recovery} = SessionStore.load(path)

    assert Enum.count(events, &(&1.kind == :session_started)) == 1

    assert {:ok, restored, _recovery} = SessionStore.resume(path, State.new())
    assert restored.workspace == "/tmp/project"
    assert restored.model == "gpt-test"
    assert restored.settings.max_turns == 3
  end

  test "session-start events restore workspace, model, permission, and settings" do
    event =
      Event.new(:session_started, "run-1", %{
        session_id: "run-1",
        workspace: "/tmp/project",
        model: "gpt-test",
        permission: "read-only",
        settings: %{max_turns: 5, stream: false}
      })

    state = Adapter.apply(State.new(), event)

    assert state.workspace == "/tmp/project"
    assert state.model == "gpt-test"
    assert state.permission == "read-only"
    assert state.settings == %{max_turns: 5, stream: false}
  end

  test "full-screen resume restores the saved workspace and run options" do
    state =
      State.new(
        workspace: "/tmp/resume-project",
        model: "gpt-test",
        permission: "read-only"
      )

    :ok =
      SessionStore.start_session(SessionStore.path("run-resume"), "run-resume", state,
        provider: "openai",
        model: "gpt-test",
        max_turns: 7,
        stream: false
      )

    app =
      TermUIApp.init(
        dimensions: {80, 24},
        ear_runtime_opts: [resume: "run-resume", workspace: "/tmp/current-project"]
      )

    assert app.tui_state.workspace == "/tmp/resume-project"
    assert app.tui_state.model == "gpt-test"
    assert app.tui_state.permission == "read-only"
    assert app.tui_state.settings.max_turns == 7
    assert app.session.run_opts[:workspace] == "/tmp/resume-project"
    assert app.session.run_opts[:max_turns] == 7
    assert app.session.run_opts[:stream] == false
  end

  test "resume refuses a workspace that differs from the session log" do
    state = State.new(workspace: "/tmp/resume-project", model: "gpt-test")
    :ok = SessionStore.start_session(SessionStore.path("run-mismatch"), "run-mismatch", state, [])

    assert {:error, {:workspace_mismatch, "/tmp/resume-project", "/tmp/other-project"}} =
             Harnex.TUI.start(
               resume: "run-mismatch",
               workspace: "/tmp/other-project",
               config: false
             )

    assert {:error, {:workspace_mismatch, "/tmp/resume-project", requested}} =
             Harnex.TUI.start(resume: "run-mismatch", config: false)

    assert requested == Path.expand(File.cwd!())

    assert {:error, message} =
             Harnex.CLI.run(
               ["--resume", "run-mismatch", "--workspace", "/tmp/other-project"],
               start_app: fn -> :ok end,
               info: fn _ -> :ok end
             )

    assert message ==
             "session workspace mismatch: session uses /tmp/resume-project, requested /tmp/other-project"
  end

  defp temp_session_path(name) do
    unique = System.unique_integer([:positive])
    Path.join(System.tmp_dir!(), "harnex-session-#{name}-#{unique}.log")
  end
end
