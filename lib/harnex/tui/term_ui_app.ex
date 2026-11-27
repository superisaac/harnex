defmodule Harnex.TUI.TermUIApp do
  use TermUI.Elm

  alias Harnex.TUI.{Adapter, ApprovalPicker, Command, EventBridge, Selection, Session, State}
  alias TermUI.Style

  defstruct session: nil,
            lines: [],
            input: nil,
            dimensions: {80, 24},
            scroll: 0,
            status: "Ready",
            tui_state: nil,
            approval: nil,
            exit_reporter: nil,
            verbose: false,
            transcript_limit: 200,
            selection: nil,
            dragging: false

  def init(opts) do
    dimensions = Keyword.get(opts, :dimensions, {80, 24})
    app_opts = Keyword.get(opts, :ear_runtime_opts, [])
    session_opts = Keyword.put(Keyword.get(app_opts, :session_opts, []), :subscriber, self())
    workspace = Keyword.get(app_opts, :workspace, File.cwd!())
    {tui_state, session_opts} = restore_session(app_opts, workspace, session_opts)

    %__MODULE__{
      session: Session.new(session_opts),
      input: new_input(),
      tui_state: tui_state,
      exit_reporter: Keyword.get(app_opts, :exit_reporter),
      dimensions: dimensions,
      verbose: Keyword.get(app_opts, :verbose, false),
      transcript_limit: Keyword.get(app_opts, :transcript_limit, 200)
    }
  end

  defp restore_session(app_opts, workspace, session_opts) do
    case Keyword.get(app_opts, :resume) do
      nil ->
        {initial_state(workspace, session_opts), session_opts}

      run_id ->
        path = Harnex.TUI.SessionStore.path(run_id)
        session_opts = restore_run_options(path, session_opts)
        workspace = Keyword.get(Keyword.get(session_opts, :run_opts, []), :workspace, workspace)
        initial = initial_state(workspace, session_opts)

        case Harnex.TUI.SessionStore.resume(path, initial) do
          {:ok, state, _metadata} ->
            messages = Harnex.TUI.SessionStore.messages(state)
            state = %{state | session_id: run_id}
            run_opts = Keyword.put(Keyword.get(session_opts, :run_opts, []), :messages, messages)

            session_opts =
              session_opts |> Keyword.put(:run_id, run_id) |> Keyword.put(:run_opts, run_opts)

            {state, session_opts}

          _ ->
            {initial, session_opts}
        end
    end
  end

  defp initial_state(workspace, session_opts) do
    run_opts = Keyword.get(session_opts, :run_opts, [])
    opts = [mode: :fullscreen, workspace: workspace]

    opts =
      case Keyword.get(run_opts, :model) do
        model when is_binary(model) and model != "" -> Keyword.put(opts, :model, model)
        _ -> opts
      end

    opts =
      case permission_label(Keyword.get(run_opts, :permission)) do
        nil -> opts
        label -> Keyword.put(opts, :permission, label)
      end

    State.new(opts)
  end

  defp permission_label(nil), do: nil

  defp permission_label(mode)
       when mode in [:read_only, :on_request, :auto, :danger_full_access],
       do: Harnex.TUI.Approval.label(mode)

  defp permission_label(label) when is_binary(label) do
    case Harnex.TUI.Permissions.parse(label) do
      {:ok, mode} -> Harnex.TUI.Approval.label(mode)
      _ -> label
    end
  end

  defp permission_label(mode) when is_atom(mode), do: Atom.to_string(mode)

  defp restore_run_options(path, session_opts) do
    stored =
      case Harnex.TUI.SessionStore.session_info(path) do
        {:ok, metadata} -> Harnex.TUI.SessionStore.session_options(metadata)
        _ -> []
      end

    current = Keyword.get(session_opts, :run_opts, [])
    Keyword.put(session_opts, :run_opts, Keyword.merge(stored, current))
  end

  def event_to_msg(%TermUI.Event.Key{key: key, modifiers: modifiers}, _),
    do: {:msg, {:key, key, modifiers}}

  def event_to_msg(%TermUI.Event.Text{text: text}, _), do: {:msg, {:text, text}}
  def event_to_msg(%TermUI.Event.Paste{content: text}, _), do: {:msg, {:text, text}}

  def event_to_msg(%TermUI.Event.Resize{width: width, height: height}, _),
    do: {:msg, {:resize, width, height}}

  def event_to_msg(%TermUI.Event.Mouse{action: :scroll_up}, _), do: {:msg, {:scroll, :up}}
  def event_to_msg(%TermUI.Event.Mouse{action: :scroll_down}, _), do: {:msg, {:scroll, :down}}

  def event_to_msg(%TermUI.Event.Mouse{action: action, x: x, y: y}, _)
      when action in [:press, :drag, :release],
      do: {:msg, {:mouse, action, x, y}}

  def event_to_msg(_, _), do: :ignore

  def handle_info({:harnex, event}, state), do: apply_event(state, event)

  def handle_info({:harnex_approval_request, pid, ref, name, args}, state) do
    state = %{state | approval: %{pid: pid, ref: ref, name: name, args: args, index: 0}}

    %{
      state
      | lines:
          state.lines ++
            [
              "Approval required: #{name} #{inspect(args)}",
              "Choose: " <> Enum.join(ApprovalPicker.labels(), " | ")
            ]
    }
  end

  def handle_info(_, _state), do: :noreply

  def update({:text, text}, state), do: update_input(state, TermUI.Event.text(text))

  def update({:clipboard_result, :ok}, state), do: {%{state | status: "Copied"}, []}

  def update({:clipboard_result, _reason}, state),
    do: {%{state | status: "Clipboard unavailable"}, []}

  def update({:key, :ctrl_c, _modifiers}, state), do: cancel_or_exit(state)

  def update({:mouse, :press, x, y}, state) do
    position = selection_position(state, x, y)
    {%{state | selection: Selection.start(Selection.new(), position), dragging: true}, []}
  end

  def update({:mouse, :drag, x, y}, %{dragging: true, selection: selection} = state) do
    position = selection_position(state, x, y)
    {%{state | selection: Selection.extend(selection, position)}, []}
  end

  def update({:mouse, :release, _x, _y}, %{dragging: true} = state) do
    state = %{state | dragging: false}

    case Selection.extract(row_graphemes_list(state), state.selection) do
      "" ->
        {state, []}

      text ->
        command = TermUI.Clipboard.copy(text, on_result: &{:clipboard_result, &1})
        {%{state | status: "Copied selection"}, [command]}
    end
  end

  def update({:key, :escape, _modifiers}, %{selection: selection} = state)
      when not is_nil(selection),
      do: {%{state | selection: nil, dragging: false}, []}

  def update({:key, key, _modifiers}, %{approval: approval} = state)
      when is_map(approval) and key in [:up, :down, :enter],
      do: update_approval(state, approval, key)

  def update({:key, key, modifiers}, state)
      when key in ["o", :o] and modifiers in [[:ctrl], [:control]],
      do: {state, [TermUI.Clipboard.copy(copy_text(state), on_result: &{:clipboard_result, &1})]}

  def update({:key, :page_up, _modifiers}, state),
    do: {%{state | scroll: state.scroll + page_size(state)}, []}

  def update({:key, :page_down, _modifiers}, state),
    do: {%{state | scroll: max(state.scroll - page_size(state), 0)}, []}

  def update({:scroll, :up}, state), do: {%{state | scroll: state.scroll + 3}, []}
  def update({:scroll, :down}, state), do: {%{state | scroll: max(state.scroll - 3, 0)}, []}

  def update({:key, key, modifiers}, state)
      when key in ["c", :c] and (modifiers == [:ctrl] or modifiers == [:control]),
      do: cancel_or_exit(state)

  def update({:key, key, modifiers}, state),
    do: update_input(state, TermUI.Event.key(key, modifiers: modifiers))

  def update({:key, key}, state), do: update_input(state, TermUI.Event.key(key))
  def update({:resize, width, height}, state), do: %{state | dimensions: {width, height}}
  def update(_, state), do: state

  defp update_approval(state, approval, :up) do
    %{state | approval: %{approval | index: ApprovalPicker.move(approval.index, :up)}}
  end

  defp update_approval(state, approval, :down) do
    %{state | approval: %{approval | index: ApprovalPicker.move(approval.index, :down)}}
  end

  defp update_approval(state, approval, :enter) do
    decision = ApprovalPicker.selected(approval.index)
    send(approval.pid, {:harnex_approval_response, approval.ref, decision_to_runtime(decision)})

    %{
      state
      | approval: nil,
        lines: state.lines ++ ["Approval: #{ApprovalPicker.labels() |> Enum.at(approval.index)}"]
    }
  end

  defp decision_to_runtime(:allow_once), do: :allow
  defp decision_to_runtime(:allow_session), do: :allow
  defp decision_to_runtime(:deny), do: :deny
  defp decision_to_runtime(:cancel), do: :deny

  defp apply_event(state, event) do
    persist_runtime_event(event, state)

    projected =
      case event do
        %Harnex.Events.Event{} = runtime_event ->
          Adapter.apply(state.tui_state, EventBridge.from_runtime(runtime_event))

        _ ->
          state.tui_state
      end

    state
    |> Map.put(:tui_state, projected)
    |> apply_event_legacy(event)
    |> sync_projection(projected)
  end

  defp sync_projection(state, %State{status: status, blocks: blocks}) do
    status =
      if is_binary(state.status) and
           (String.starts_with?(state.status, "Tool") or state.status == "Thinking"),
         do: state.status,
         else: status |> Atom.to_string() |> String.capitalize()

    projected_lines = Enum.map(blocks, &IO.iodata_to_binary(&1.content))
    %{state | status: status, lines: Enum.take(projected_lines, -state.transcript_limit)}
  end

  defp cancel_or_exit(%{session: %{run_id: nil}} = state) do
    {%{state | session: %{state.session | running: false}}, [TermUI.Command.shutdown()]}
  end

  defp cancel_or_exit(state) do
    print_resume_hint(state.session.run_id)
    {session, _result} = Session.handle(state.session, {:command, "cancel", ""})
    {%{state | session: session, status: "Cancelled"}, []}
  end

  defp update_input(state, event) do
    {input, messages} = TermUI.Widget.TextInput.update(event, state.input)
    state = %{state | input: input}

    Enum.reduce(messages, {state, []}, fn
      {:submit, prompt}, {_state, _commands} -> submit(state, prompt)
      _, {state, commands} -> {state, commands}
    end)
  end

  defp submit(state, ""), do: {state, []}

  defp submit(state, prompt) do
    new_session? = is_nil(state.tui_state.session_id)
    {session, result} = Session.handle(state.session, Command.parse(prompt))

    state = %{
      state
      | session: session,
        input: new_input(),
        tui_state: State.submit(state.tui_state, prompt)
    }

    if new_session?, do: persist_session_start(state, session)

    if match?({:prompt, _}, Command.parse(prompt)),
      do: persist_user_message(session, prompt, state.tui_state)

    state =
      if not session.running,
        do: append_resume_hint(state, state.tui_state.session_id || session.run_id),
        else: state

    if session.running,
      do:
        {state
         |> append("You: #{prompt}")
         |> append_stream("\nAssistant: ")
         |> apply_result(result), []},
      else: {state, [TermUI.Command.shutdown()]}
  end

  def view(%__MODULE__{} = state) do
    layout = layout(state)
    body = body_rows(state.selection, layout)

    rows =
      layout.header ++
        body ++
        [input_row_row(layout.input_row, layout.width)] ++ layout.approval ++ layout.footer

    TermUI.Frame.from_rows(rows, layout.width, layout.height,
      cursor:
        {min(layout.cursor_column + 2, layout.width),
         min(layout.header_rows + length(body) + 1, layout.height)}
    )
  end

  defp layout(%__MODULE__{dimensions: {width, height}} = state) do
    width = max(width, 1)
    height = max(height, 1)
    header = header_rows(state, width)
    footer = footer_rows(state, width)
    approval = approval_rows(state, width)
    visible = max(height - length(header) - length(footer) - length(approval) - 1, 1)
    wrapped = transcript_rows(state, width)
    offset = max(length(wrapped) - visible - state.scroll, 0)
    {input_row, cursor_column} = TermUI.Widget.TextInput.row(state.input, max(width - 2, 1))

    %{
      width: width,
      height: height,
      header: header,
      header_rows: length(header),
      footer: footer,
      approval: approval,
      visible: visible,
      wrapped: wrapped,
      offset: offset,
      input_row: input_row,
      cursor_column: cursor_column
    }
  end

  defp body_rows(selection, layout) do
    body = Enum.slice(layout.wrapped, layout.offset, layout.visible)
    body = body ++ List.duplicate("", max(layout.visible - length(body), 0))

    body
    |> Enum.with_index()
    |> Enum.map(fn {row, index} -> highlight(selection, row, layout.offset + index) end)
  end

  defp header_rows(state, width) do
    tui = state.tui_state
    workspace = Path.basename(tui.workspace || File.cwd!())
    title = " Harnex  #{workspace}  ·  #{tui.model}  ·  #{tui.permission}"

    [
      styled_row(title, width, Style.new(fg: :cyan, attrs: [:bold])),
      styled_row(String.duplicate("─", width), width, Style.new(fg: :bright_black))
    ]
  end

  defp footer_rows(state, width) do
    status = state.status |> to_string() |> String.upcase()
    scroll = if state.scroll > 0, do: "  ↑ scroll #{state.scroll}", else: ""

    [
      styled_row(
        " #{status}#{scroll}  Drag select+copy  Ctrl-O copy all  Ctrl-C cancel  Wheel/PgUp/PgDn scroll",
        width,
        Style.new(fg: :bright_black)
      )
    ]
  end

  defp input_row_row(input, width),
    do: styled_row("❯ " <> input, width, Style.new(fg: :bright_white, attrs: [:bold]))

  defp approval_rows(%{approval: nil}, _width), do: []

  defp approval_rows(%{approval: approval}, width) do
    labels = ApprovalPicker.labels()

    choices =
      labels
      |> Enum.with_index()
      |> Enum.map(fn {label, index} ->
        marker = if index == approval.index, do: "❯ ", else: "  "

        style =
          if index == approval.index,
            do: Style.new(fg: :black, bg: :cyan, attrs: [:bold]),
            else: Style.new(fg: :yellow)

        styled_row(marker <> label, width, style)
      end)

    [
      styled_row(
        " Approval required: #{approval.name}",
        width,
        Style.new(fg: :yellow, attrs: [:bold])
      )
      | choices
    ]
  end

  defp transcript_rows(%{tui_state: %State{blocks: blocks}}, width) when blocks != [] do
    Enum.flat_map(blocks, &block_rows(&1, width))
  end

  defp transcript_rows(state, width),
    do: Enum.flat_map(state.lines, &styled_wrap(&1, width, Style.new()))

  defp block_rows(%{kind: kind, content: content}, width) do
    {prefix, style} = block_style(kind)
    content = IO.iodata_to_binary(content)

    content
    |> String.split("\n", trim: false)
    |> Enum.flat_map(&styled_wrap(prefix <> &1, width, style))
  end

  defp block_style(:user_message), do: {"› ", Style.new(fg: :cyan, attrs: [:bold])}
  defp block_style(:thinking), do: {"✻ ", Style.new(fg: :bright_black, attrs: [:italic])}

  defp block_style(:thinking_completed),
    do: {"✻ ", Style.new(fg: :bright_black, attrs: [:italic])}

  defp block_style(:assistant_message), do: {"  ", Style.new(fg: :white)}
  defp block_style(:assistant_message_completed), do: {"  ", Style.new(fg: :bright_white)}
  defp block_style(:tool_started), do: {"▸ ", Style.new(fg: :yellow, attrs: [:bold])}
  defp block_style(:tool_output), do: {"│ ", Style.new(fg: :bright_black)}
  defp block_style(:tool_completed), do: {"✓ ", Style.new(fg: :green)}
  defp block_style(:tool_failed), do: {"✗ ", Style.new(fg: :red, attrs: [:bold])}
  defp block_style(:tool_error), do: {"│ ", Style.new(fg: :red)}
  defp block_style(:approval_requested), do: {"⚠ ", Style.new(fg: :yellow, attrs: [:bold])}
  defp block_style(:turn_failed), do: {"✗ ", Style.new(fg: :red, attrs: [:bold])}
  defp block_style(:turn_cancelled), do: {"! ", Style.new(fg: :yellow)}
  defp block_style(_), do: {"  ", Style.new()}

  defp highlight(selection, row, row_index) do
    case Selection.row_span(selection, row_index, length(row_graphemes(row))) do
      nil -> row
      {start, finish} -> highlight_span(row, start, finish)
    end
  end

  defp highlight_span([{text, style}], start, finish) do
    graphemes = text |> IO.iodata_to_binary() |> String.graphemes()
    selected = Enum.slice(graphemes, start, finish - start) |> Enum.join()
    before = Enum.slice(graphemes, 0, start) |> Enum.join()
    rest = graphemes |> Enum.drop(finish) |> Enum.join()
    selected_style = Style.merge(style, Style.new(attrs: [:reverse]))

    [{before, style}, {selected, selected_style}, {rest, style}]
    |> Enum.reject(fn {text, _style} -> text == "" end)
  end

  defp highlight_span(row, _start, _finish), do: row

  defp selection_position(state, x, y) do
    layout = layout(state)
    last_row = max(length(layout.wrapped) - 1, 0)
    row = (layout.offset + max(y - layout.header_rows, 0)) |> max(0) |> min(last_row)
    graphemes = row_graphemes(Enum.at(layout.wrapped, row, []))

    {row, grapheme_at(graphemes, x)}
  end

  defp row_graphemes_list(state) do
    state |> layout() |> Map.fetch!(:wrapped) |> Enum.map(&row_graphemes/1)
  end

  defp row_graphemes(row) when is_binary(row), do: String.graphemes(row)

  defp row_graphemes(row) do
    row
    |> Enum.map(fn
      {text, _style} -> IO.iodata_to_binary(text)
      text -> to_string(text)
    end)
    |> IO.iodata_to_binary()
    |> String.graphemes()
  end

  defp grapheme_at(_graphemes, column) when column <= 0, do: 0

  defp grapheme_at(graphemes, column), do: grapheme_at(graphemes, column, 0, 0)

  defp grapheme_at([], _column, index, _width), do: index

  defp grapheme_at([grapheme | rest], column, index, width) do
    next = width + display_width(grapheme)
    if next > column, do: index, else: grapheme_at(rest, column, index + 1, next)
  end

  defp display_width(grapheme) do
    if Code.ensure_loaded?(TermUI.DisplayWidth),
      do: TermUI.DisplayWidth.width(grapheme),
      else: 1
  end

  defp styled_row(text, width, style), do: [{TermUI.Frame.fit(text, width), style}]

  defp styled_wrap(text, width, style) do
    rows = text |> String.graphemes() |> Enum.chunk_every(max(width, 1))
    if rows == [], do: [[{"", style}]], else: Enum.map(rows, &[{Enum.join(&1), style}])
  end

  defp page_size(%{dimensions: {_width, height}}), do: max(height - 3, 1)

  defp copy_text(state), do: Enum.join(state.lines, "\n")

  defp apply_result(state, :clear), do: %{state | lines: []}
  defp apply_result(state, {:message, text}), do: append(state, text)
  defp apply_result(state, {:error, error}), do: append(state, "Error: #{inspect(error)}")

  defp apply_result(state, {:help, commands}),
    do:
      append(
        state,
        Enum.map_join(Enum.sort(commands), "\n", fn {name, description} ->
          "/#{name} - #{description}"
        end)
      )

  defp apply_result(state, {:skills, skills, errors}),
    do:
      append(
        state,
        Enum.map_join(skills, "\n", &"#{&1.name} - #{&1.path}") <>
          if(errors == [], do: "", else: "\nSkill warnings: #{length(errors)}")
      )

  defp apply_result(state, _), do: state

  defp apply_event_legacy(state, %{type: :message_delta, payload: %{text: text}}),
    do: append_stream(state, text)

  defp apply_event_legacy(state, %Harnex.Events.Event{type: :tool_call_started, payload: payload}) do
    name = Map.get(payload, :name, "tool")
    %{state | status: "Tool: #{name}"}
  end

  defp apply_event_legacy(state, %Harnex.Events.Event{type: :tool_call_completed}),
    do: %{state | status: "Tool completed"}

  defp apply_event_legacy(
         state,
         %Harnex.Events.Event{type: :tool_call_failed, payload: payload}
       ) do
    name = Map.get(payload, :name, "tool")
    %{state | status: "Tool failed: #{name}"}
  end

  defp apply_event_legacy(state, %Harnex.Events.Event{type: :thinking_delta}),
    do: %{state | status: "Thinking"}

  defp apply_event_legacy(state, %Harnex.Events.Event{type: :thinking_completed}),
    do: %{state | status: "Working"}

  defp apply_event_legacy(state, %Harnex.Events.Event{type: :message_delta}),
    do: %{state | status: "Working"}

  defp apply_event_legacy(state, %{type: :run_started}), do: %{state | status: "Running"}
  defp apply_event_legacy(state, %{type: :run_completed}), do: %{state | status: "Ready"}
  defp apply_event_legacy(state, %{type: :run_cancelled}), do: %{state | status: "Cancelled"}

  defp apply_event_legacy(state, %{type: :run_failed, payload: %{reason: reason}}),
    do: %{state | status: "Failed: #{inspect(reason)}"}

  defp apply_event_legacy(state, _), do: state

  defp append(state, text),
    do: %{
      state
      | lines: Enum.take(state.lines ++ String.split(text, "\n"), -state.transcript_limit)
    }

  defp append_stream(state, text) do
    {prefix, tail} =
      case Enum.split(state.lines, -1) do
        {prefix, [tail]} -> {prefix, tail}
        _ -> {[], ""}
      end

    lines = prefix ++ String.split(tail <> text, "\n", trim: false)
    %{state | lines: Enum.take(lines, -state.transcript_limit)}
  end

  defp new_input, do: TermUI.Widget.TextInput.init(placeholder: "Type a prompt or /command")

  defp persist_runtime_event(%Harnex.Events.Event{run_id: run_id} = event, state) do
    session_id = state.tui_state.session_id || run_id
    path = Harnex.TUI.SessionStore.path(state.tui_state.workspace, session_id)
    _ = Harnex.TUI.SessionStore.append(path, EventBridge.from_runtime(event))
  end

  defp persist_runtime_event(_, _), do: :ok

  defp persist_session_start(state, %Session{run_id: run_id}) when is_binary(run_id) do
    path = Harnex.TUI.SessionStore.path(run_id)

    _ =
      Harnex.TUI.SessionStore.start_session(path, run_id, state.tui_state, state.session.run_opts)
  end

  defp persist_session_start(_state, _session), do: :ok

  defp persist_user_message(%{run_id: run_id}, prompt, tui_state) when is_binary(run_id) do
    session_id = tui_state.session_id || run_id

    event =
      Harnex.TUI.Event.new(
        :user_message,
        Integer.to_string(System.unique_integer([:positive])),
        %{content: prompt}
      )

    _ =
      Harnex.TUI.SessionStore.append(
        Harnex.TUI.SessionStore.path(tui_state.workspace, session_id),
        event
      )
  end

  defp persist_user_message(_, _, _), do: :ok

  defp print_resume_hint(run_id) when is_binary(run_id),
    do: IO.puts("to resume run mix harnex.tui --resume #{run_id}")

  defp print_resume_hint(_), do: :ok

  defp append_resume_hint(state, run_id) when is_binary(run_id) do
    report_resume_hint(state.exit_reporter, run_id)
    hint = "to resume run mix harnex.tui --resume #{run_id}"
    %{append(state, hint) | tui_state: State.append(state.tui_state, :runtime_event, hint)}
  end

  defp append_resume_hint(state, _), do: state

  defp report_resume_hint({pid, ref}, run_id) when is_pid(pid) and is_reference(ref) do
    send(pid, {:harnex_tui_resume_hint, ref, run_id})
  end

  defp report_resume_hint(_reporter, run_id), do: print_resume_hint(run_id)
end
