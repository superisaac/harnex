defmodule Harnex.TUITermUIProjectionTest do
  use ExUnit.Case, async: true

  test "TermUIApp keeps the experimental TUI state in sync with runtime events" do
    state = Harnex.TUI.TermUIApp.init(dimensions: {80, 24}, ear_runtime_opts: [])
    event = Harnex.Events.Event.new("run-1", 1, :message_delta, %{text: "hello"})
    projected = Harnex.TUI.TermUIApp.handle_info({:harnex, event}, state)

    assert projected.tui_state.blocks != []
    assert projected.lines == ["hello"]
  end

  test "completed streamed output replaces the temporary assistant block" do
    state = Harnex.TUI.TermUIApp.init(dimensions: {80, 24}, ear_runtime_opts: [])
    delta = Harnex.Events.Event.new("run-1", 1, :message_delta, %{text: "hello"})
    complete = Harnex.Events.Event.new("run-1", 2, :message_completed, %{text: "hello"})

    projected = Harnex.TUI.TermUIApp.handle_info({:harnex, delta}, state)
    projected = Harnex.TUI.TermUIApp.handle_info({:harnex, complete}, projected)

    assert Enum.map(projected.tui_state.blocks, & &1.kind) == [:assistant_message_completed]
    assert projected.lines == ["hello"]
  end

  test "thinking and assistant blocks complete in place when thinking finishes late" do
    state = Harnex.TUI.TermUIApp.init(dimensions: {80, 24}, ear_runtime_opts: [])

    projected =
      Harnex.TUI.TermUIApp.handle_info(
        {:harnex, Harnex.Events.Event.new("run-1", 1, :thinking_delta, %{text: "plan"})},
        state
      )

    projected =
      Harnex.TUI.TermUIApp.handle_info(
        {:harnex, Harnex.Events.Event.new("run-1", 2, :message_delta, %{text: "answer"})},
        projected
      )

    projected =
      Harnex.TUI.TermUIApp.handle_info(
        {:harnex, Harnex.Events.Event.new("run-1", 3, :thinking_completed, %{text: "plan"})},
        projected
      )

    projected =
      Harnex.TUI.TermUIApp.handle_info(
        {:harnex, Harnex.Events.Event.new("run-1", 4, :message_completed, %{text: "answer"})},
        projected
      )

    assert Enum.map(projected.tui_state.blocks, & &1.kind) == [
             :thinking_completed,
             :assistant_message_completed
           ]

    assert projected.lines == ["plan", "answer"]
  end

  test "thinking blocks render in italic" do
    state = Harnex.TUI.TermUIApp.init(dimensions: {60, 12}, ear_runtime_opts: [])

    projected =
      Harnex.TUI.TermUIApp.handle_info(
        {:harnex, Harnex.Events.Event.new("run-1", 1, :thinking_completed, %{text: "plan"})},
        state
      )

    frame = Harnex.TUI.TermUIApp.view(projected)
    row = Enum.find(1..12, &(TermUI.Frame.row_text(frame, &1) =~ "plan"))
    assert row != nil
    assert :italic in TermUI.Frame.cell(frame, row, 3).attrs
  end

  test "tool calls include arguments and a bounded result preview" do
    state = Harnex.TUI.TermUIApp.init(dimensions: {80, 24}, ear_runtime_opts: [])

    started =
      Harnex.Events.Event.new(
        "run-1",
        1,
        :tool_call_started,
        %{name: "file_read", args: %{path: "README.md"}},
        tool_call_id: "call-1"
      )

    completed =
      Harnex.Events.Event.new(
        "run-1",
        2,
        :tool_call_completed,
        %{name: "file_read", result: {:ok, "contents"}},
        tool_call_id: "call-1"
      )

    projected = Harnex.TUI.TermUIApp.handle_info({:harnex, started}, state)
    assert Enum.map(projected.tui_state.blocks, & &1.kind) == [:tool_started]
    assert projected.lines == ["file_read(path=\"README.md\")"]

    projected = Harnex.TUI.TermUIApp.handle_info({:harnex, completed}, projected)

    assert Enum.map(projected.tui_state.blocks, & &1.kind) == [:tool_completed, :tool_output]
    assert projected.lines == ["file_read(path=\"README.md\")", "contents"]
  end

  test "resumed session id survives the next run" do
    state = Harnex.TUI.TermUIApp.init(dimensions: {80, 24}, ear_runtime_opts: [])
    state = %{state | tui_state: %{state.tui_state | session_id: "session-1"}}
    event = Harnex.Events.Event.new("run-2", 1, :run_started, %{run_id: "run-2"})

    projected = Harnex.TUI.TermUIApp.handle_info({:harnex, event}, state)

    assert projected.tui_state.session_id == "session-1"
  end

  test "tool lifecycle events appear in the transcript and status line" do
    state = Harnex.TUI.TermUIApp.init(dimensions: {80, 24}, ear_runtime_opts: [])
    started = Harnex.Events.Event.new("run-1", 1, :tool_call_started, %{name: "file_list"})
    completed = Harnex.Events.Event.new("run-1", 2, :tool_call_completed, %{name: "file_list"})

    state = Harnex.TUI.TermUIApp.handle_info({:harnex, started}, state)
    assert Enum.map(state.tui_state.blocks, & &1.kind) == [:tool_started]
    assert state.lines == ["file_list"]
    assert state.status == "Tool: file_list"

    state = Harnex.TUI.TermUIApp.handle_info({:harnex, completed}, state)
    assert Enum.map(state.tui_state.blocks, & &1.kind) == [:tool_completed]
    assert state.lines == ["file_list"]
    assert state.status == "Tool completed"
  end

  test "TermUIApp renders structured failure reasons without crashing" do
    state = Harnex.TUI.TermUIApp.init(dimensions: {80, 24}, ear_runtime_opts: [])
    event = Harnex.Events.Event.new("run-1", 1, :run_failed, %{reason: {:transport, :timeout}})

    projected = Harnex.TUI.TermUIApp.handle_info({:harnex, event}, state)

    assert projected.lines == ["{:transport, :timeout}"]
    assert projected.status == "Failed"
  end

  test "TermUIApp handles resize, paging, and transcript copy in fullscreen mode" do
    state = Harnex.TUI.TermUIApp.init(dimensions: {20, 6}, ear_runtime_opts: [])
    state = %{state | lines: Enum.map(1..20, &"line #{&1}")}

    {paged, []} = Harnex.TUI.TermUIApp.update({:key, :page_up, []}, state)
    assert paged.scroll > 0

    {copied, [clipboard]} =
      Harnex.TUI.TermUIApp.update({:key, "o", [:ctrl]}, paged)

    assert copied == paged
    assert %TermUI.Command{kind: :clipboard} = clipboard

    resized = Harnex.TUI.TermUIApp.update({:resize, 40, 10}, state)
    assert resized.dimensions == {40, 10}
    assert %TermUI.Frame{} = Harnex.TUI.TermUIApp.view(resized)
  end

  test "TermUIApp maps mouse wheel events to transcript scrolling" do
    state = Harnex.TUI.TermUIApp.init(dimensions: {20, 6}, ear_runtime_opts: [])

    assert {:msg, {:scroll, :up}} =
             Harnex.TUI.TermUIApp.event_to_msg(TermUI.Event.mouse(:scroll_up, nil, 0, 0), nil)

    {scrolled, []} = Harnex.TUI.TermUIApp.update({:scroll, :up}, state)
    assert scrolled.scroll == 3

    {scrolled, []} = Harnex.TUI.TermUIApp.update({:scroll, :down}, scrolled)
    assert scrolled.scroll == 0
  end

  test "TermUIApp maps drag mouse events to a copied transcript selection" do
    state = Harnex.TUI.TermUIApp.init(dimensions: {20, 8}, ear_runtime_opts: [])
    state = %{state | lines: ["alpha", "beta", "gamma"]}

    assert {:msg, {:mouse, :press, 0, 2}} =
             Harnex.TUI.TermUIApp.event_to_msg(TermUI.Event.mouse(:press, :left, 0, 2), nil)

    {pressed, []} = Harnex.TUI.TermUIApp.update({:mouse, :press, 0, 2}, state)
    assert Harnex.TUI.Selection.active?(pressed.selection)

    {dragged, []} = Harnex.TUI.TermUIApp.update({:mouse, :drag, 2, 3}, pressed)
    assert Harnex.TUI.Selection.range(dragged.selection) == {{0, 0}, {1, 2}}

    {released, [clipboard]} = Harnex.TUI.TermUIApp.update({:mouse, :release, 2, 3}, dragged)
    assert %TermUI.Command{kind: :clipboard, value: {operation, _mapper}} = clipboard
    assert operation.content == "alpha\nbe"
    assert released.status == "Copied selection"
    refute released.dragging
  end

  test "TermUIApp highlights the dragged selection and clears it with escape" do
    state = Harnex.TUI.TermUIApp.init(dimensions: {20, 8}, ear_runtime_opts: [])
    state = %{state | lines: ["alpha", "beta", "gamma"]}

    {state, []} = Harnex.TUI.TermUIApp.update({:mouse, :press, 0, 2}, state)
    {state, []} = Harnex.TUI.TermUIApp.update({:mouse, :drag, 2, 2}, state)

    frame = Harnex.TUI.TermUIApp.view(state)
    assert TermUI.Frame.cell(frame, 3, 1).attrs == MapSet.new([:reverse])
    assert TermUI.Frame.cell(frame, 3, 3).attrs == MapSet.new()

    {state, []} = Harnex.TUI.TermUIApp.update({:key, :escape, []}, state)
    assert state.selection == nil

    assert Harnex.TUI.TermUIApp.view(state) |> TermUI.Frame.cell(3, 1) |> Map.fetch!(:attrs) ==
             MapSet.new()
  end

  test "TermUIApp does not copy an empty selection" do
    state = Harnex.TUI.TermUIApp.init(dimensions: {20, 8}, ear_runtime_opts: [])

    {state, []} = Harnex.TUI.TermUIApp.update({:mouse, :press, 3, 3}, state)
    assert {_state, []} = Harnex.TUI.TermUIApp.update({:mouse, :release, 3, 3}, state)
  end

  test "TermUIApp ignores mouse drags without a press" do
    state = Harnex.TUI.TermUIApp.init(dimensions: {20, 8}, ear_runtime_opts: [])

    assert Harnex.TUI.TermUIApp.update({:mouse, :drag, 3, 3}, state) == state
    assert Harnex.TUI.TermUIApp.update({:mouse, :release, 3, 3}, state) == state
  end

  test "TermUIApp prints a resume hint for the /exit command" do
    state = Harnex.TUI.TermUIApp.init(dimensions: {20, 6}, ear_runtime_opts: [])
    state = %{state | tui_state: %{state.tui_state | session_id: "run-exit"}}

    output =
      ExUnit.CaptureIO.capture_io(fn ->
        {state, []} = Harnex.TUI.TermUIApp.update({:text, "/exit"}, state)
        Harnex.TUI.TermUIApp.update({:key, :enter, []}, state)
      end)

    assert output =~ "to resume run mix harnex.tui --resume run-exit"
  end

  test "TermUIApp reports the resume hint after the terminal is restored" do
    ref = make_ref()

    state =
      Harnex.TUI.TermUIApp.init(
        dimensions: {20, 6},
        ear_runtime_opts: [exit_reporter: {self(), ref}]
      )

    state = %{state | tui_state: %{state.tui_state | session_id: "run-exit"}}
    {state, []} = Harnex.TUI.TermUIApp.update({:text, "/exit"}, state)
    Harnex.TUI.TermUIApp.update({:key, :enter, []}, state)

    assert_receive {:harnex_tui_resume_hint, ^ref, "run-exit"}
  end

  test "exit keeps the resumed session id after a new run starts" do
    ref = make_ref()

    state =
      Harnex.TUI.TermUIApp.init(
        dimensions: {20, 6},
        ear_runtime_opts: [exit_reporter: {self(), ref}]
      )

    session = %{state.session | run_id: "new-run"}

    state = %{
      state
      | session: session,
        tui_state: %{state.tui_state | session_id: "original-run"}
    }

    {state, []} = Harnex.TUI.TermUIApp.update({:text, "/exit"}, state)
    Harnex.TUI.TermUIApp.update({:key, :enter, []}, state)

    assert_receive {:harnex_tui_resume_hint, ^ref, "original-run"}
  end

  test "fullscreen view exposes the new header, styled transcript, and footer" do
    state = Harnex.TUI.TermUIApp.init(dimensions: {60, 12}, ear_runtime_opts: [])
    state = %{state | tui_state: Harnex.TUI.State.submit(state.tui_state, "list files")}
    frame = Harnex.TUI.TermUIApp.view(state)

    assert TermUI.Frame.row_text(frame, 1) =~ "Harnex"
    assert TermUI.Frame.row_text(frame, 1) =~ "workspace-write"
    assert Enum.any?(1..12, &(TermUI.Frame.row_text(frame, &1) =~ "list files"))
    assert Enum.any?(1..12, &(TermUI.Frame.row_text(frame, &1) =~ "Ctrl-O copy"))
  end
end
