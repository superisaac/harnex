defmodule Harnex.TUIRuntimeAdapterTest do
  use ExUnit.Case, async: true

  alias Harnex.TUI.RuntimeAdapter

  test "identifies terminal runtime events" do
    assert RuntimeAdapter.terminal?(%{type: :run_completed})
    assert RuntimeAdapter.terminal?(%{type: :run_failed})
    refute RuntimeAdapter.terminal?(%{type: :message_delta})
  end

  test "delegates approval decisions to the configured callback" do
    assert RuntimeAdapter.approve("run", "shell", %{command: "mix test"}, fn name, _args ->
             if name == "shell", do: :allow, else: :deny
           end) == :allow
  end

  test "projects collected runtime events into TUI events" do
    Code.ensure_loaded!(RuntimeAdapter)
    assert function_exported?(RuntimeAdapter, :run_with_tui_events, 2)
  end

  test "auto-approves workspace file reads" do
    root = Path.join(System.tmp_dir!(), "harnex-tui-read-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    File.write!(Path.join(root, "hello.txt"), "hello")

    adapter =
      Harnex.Model.Scripted.new([
        %{tool_calls: [%{id: "read", name: "file_read", args: %{"path" => "hello.txt"}}]},
        %{text: "done"}
      ])

    tools = Harnex.Tools.Registry.new([Harnex.Tools.FileRead])

    assert {:ok, run_id, _pid} =
             RuntimeAdapter.start("read it",
               adapter: adapter,
               tools: tools,
               workspace: root,
               subscriber: self()
             )

    assert_receive {:harnex, %{run_id: ^run_id, type: :run_completed}}, 1_000
    refute_receive {:harnex_approval_request, _, _, "file_read", _}, 50
  end

  test "registers git_diff as a default read-only inspection tool" do
    names = Enum.map(Harnex.TUI.default_tool_modules(), & &1.name())

    assert "git_diff" in names
    assert :ok = Harnex.Tools.Registry.validate(Harnex.TUI.default_tool_modules())
  end

  test "auto-approves git_diff inspection in the workspace" do
    root = Path.join(System.tmp_dir!(), "harnex-tui-diff-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    git = System.find_executable("git")

    if git do
      run_git!(git, root, ["init", "-q"])
      run_git!(git, root, ["config", "user.email", "harnex@example.com"])
      run_git!(git, root, ["config", "user.name", "Harnex Test"])
      File.write!(Path.join(root, "hello.txt"), "hello\n")
      run_git!(git, root, ["add", "hello.txt"])
      run_git!(git, root, ["commit", "-q", "-m", "initial"])
      File.write!(Path.join(root, "hello.txt"), "hello\nworld\n")

      adapter =
        Harnex.Model.Scripted.new([
          %{tool_calls: [%{id: "diff", name: "git_diff", args: %{"path" => "hello.txt"}}]},
          %{text: "done"}
        ])

      tools = Harnex.Tools.Registry.new([Harnex.Tools.GitDiff])

      assert {:ok, run_id, _pid} =
               RuntimeAdapter.start("diff it",
                 adapter: adapter,
                 tools: tools,
                 workspace: root,
                 subscriber: self()
               )

      assert_receive {:harnex,
                      %{
                        run_id: ^run_id,
                        type: :tool_call_completed,
                        payload: %{result: {:ok, diff}}
                      }},
                     1_000

      assert diff =~ "+world"
      refute_receive {:harnex_approval_request, _, _, "git_diff", _}, 50
      assert_receive {:harnex, %{run_id: ^run_id, type: :run_completed}}, 1_000
    end
  end

  defp run_git!(git, root, args) do
    {output, status} = System.cmd(git, args, cd: root, stderr_to_stdout: true)
    if status != 0, do: flunk("git #{Enum.join(args, " ")} failed: #{output}")
    output
  end
end
