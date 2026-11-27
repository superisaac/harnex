defmodule Harnex.TUI.Adapter do
  @moduledoc """
  Translates stable agent events into TUI state updates.
  """

  alias Harnex.TUI.{Event, State}

  @spec apply(State.t(), Event.t()) :: State.t()
  def apply(state, %Event{kind: :session_started, data: data}) do
    %{
      state
      | workspace: Map.get(data, :workspace, state.workspace),
        session_id: state.session_id || Map.get(data, :session_id),
        model: Map.get(data, :model, state.model),
        permission: Map.get(data, :permission, state.permission),
        settings: Map.get(data, :settings, state.settings),
        status: :idle
    }
  end

  def apply(state, %Event{kind: :user_message, data: %{content: content}}),
    do: State.append(state, :user_message, content)

  def apply(state, %Event{kind: :turn_started}), do: State.status(state, :working)

  def apply(state, %Event{kind: :thinking_delta, data: %{content: content}}) do
    append_or_extend(state, :thinking, content)
  end

  def apply(state, %Event{kind: :thinking_completed, data: data}) do
    complete_streaming(state, :thinking, :thinking_completed, Map.get(data, :content, ""))
  end

  def apply(state, %Event{kind: :assistant_delta, data: %{content: content}}) do
    append_or_extend(state, :assistant_message, content)
  end

  def apply(state, %Event{kind: :assistant_message_completed, data: %{content: content}}) do
    complete_streaming(
      state,
      :assistant_message,
      :assistant_message_completed,
      content
    )
  end

  def apply(state, %Event{kind: :tool_started, data: data}) do
    State.append(state, :tool_started, tool_call_text(data), data)
  end

  def apply(state, %Event{kind: :tool_output, data: data}),
    do: State.append(state, :tool_output, Map.get(data, :content, ""), data)

  def apply(state, %Event{kind: :tool_completed, data: data}) do
    state
    |> complete_tool(data, :tool_completed)
    |> append_tool_result(data, :tool_output)
    |> State.status(:working)
  end

  def apply(state, %Event{kind: :tool_failed, data: data}) do
    state
    |> complete_tool(data, :tool_failed)
    |> append_tool_result(data, :tool_error)
    |> State.status(:working)
  end

  def apply(state, %Event{kind: :diff, data: data}),
    do: State.append(state, :diff, Map.get(data, :content, ""), data)

  def apply(state, %Event{kind: :approval_requested, data: data}) do
    state
    |> State.append(:approval_requested, Map.get(data, :reason, "Approval required"), data)
    |> State.status(:waiting_for_approval)
  end

  def apply(state, %Event{kind: :approval_resolved, data: data}) do
    decision = Map.get(data, :decision, "resolved")
    status = if decision in [:deny, :cancel, "deny", "cancel"], do: :failed, else: :working

    state
    |> State.append(:approval_resolved, to_string(decision), data)
    |> State.status(status)
  end

  def apply(state, %Event{kind: :turn_completed}), do: State.status(state, :completed)

  def apply(state, %Event{kind: :turn_failed, data: data}) do
    state
    |> State.append(:turn_failed, Map.get(data, :reason, "Turn failed"), data)
    |> State.status(:failed)
  end

  def apply(state, %Event{kind: :turn_cancelled}) do
    state
    |> State.append(:turn_cancelled, "Turn cancelled")
    |> State.status(:failed)
  end

  def apply(state, %Event{kind: :window_resized, data: %{width: width}}),
    do: State.append(state, :window_resized, "terminal width: #{width}", %{width: width})

  def apply(state, %Event{kind: :runtime_event, data: data}),
    do: State.append(state, :runtime_event, inspect(data), data)

  @tool_output_lines 10
  @tool_output_chars 4_000

  defp append_or_extend(state, kind, content) do
    case List.last(state.blocks) do
      %{kind: ^kind, content: previous} ->
        blocks =
          List.replace_at(state.blocks, -1, %{
            kind: kind,
            content: [previous, content],
            metadata: %{streaming: true}
          })

        %{state | blocks: blocks}

      _ ->
        State.append(state, kind, content, %{streaming: true})
    end
  end

  defp complete_streaming(state, kind, completed_kind, content) do
    case find_block_index(state.blocks, fn
           %{kind: ^kind, metadata: %{streaming: true}} -> true
           _ -> false
         end) do
      nil ->
        if content == "", do: state, else: State.append(state, completed_kind, content)

      index ->
        block = Enum.at(state.blocks, index)
        content = if content == "", do: IO.iodata_to_binary(block.content), else: content

        updated = %{
          block
          | kind: completed_kind,
            content: content,
            metadata: Map.delete(block.metadata, :streaming)
        }

        %{state | blocks: List.replace_at(state.blocks, index, updated)}
    end
  end

  defp complete_tool(state, data, kind) do
    tool_call_id = Map.get(data, :tool_call_id)

    case find_block_index(state.blocks, fn
           %{kind: :tool_started} = block ->
             is_nil(tool_call_id) or Map.get(block.metadata, :tool_call_id) == tool_call_id

           _ ->
             false
         end) do
      nil ->
        State.append(state, kind, tool_call_text(data), data)

      index ->
        block = Enum.at(state.blocks, index)

        content =
          if Map.has_key?(data, :args),
            do: tool_call_text(data),
            else: IO.iodata_to_binary(block.content)

        updated = %{
          block
          | kind: kind,
            content: content,
            metadata: Map.merge(block.metadata, data)
        }

        %{state | blocks: List.replace_at(state.blocks, index, updated)}
    end
  end

  defp find_block_index(blocks, predicate) do
    blocks
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.find_value(fn {block, index} -> if predicate.(block), do: index end)
  end

  defp append_tool_result(state, data, kind) do
    case tool_result_text(data) do
      "" -> state
      text -> State.append(state, kind, text, data)
    end
  end

  defp tool_call_text(data) do
    name = Map.get(data, :name) || "tool"

    case format_tool_args(Map.get(data, :args)) do
      "" -> name
      args -> "#{name}(#{args})"
    end
  end

  defp format_tool_args(nil), do: ""
  defp format_tool_args(args) when args == %{}, do: ""

  defp format_tool_args(args) when is_map(args) do
    args
    |> Enum.map_join(", ", fn {key, value} -> "#{key}=#{format_arg(value)}" end)
    |> limit_line(240)
  end

  defp format_tool_args(args) when is_binary(args), do: limit_line(args, 240)
  defp format_tool_args(args), do: args |> inspect(limit: 20, printable_limit: 240)

  defp format_arg(value) when is_binary(value), do: value |> inspect(printable_limit: 80)

  defp format_arg(value),
    do: inspect(value, limit: 20, printable_limit: 80)

  defp tool_result_text(data) do
    case Map.fetch(data, :result) do
      {:ok, result} -> result |> format_tool_result() |> limit_lines(@tool_output_lines)
      :error -> ""
    end
  end

  defp format_tool_result({:ok, value}), do: format_value(value)
  defp format_tool_result({:error, reason}), do: "error: " <> format_value(reason)
  defp format_tool_result(result), do: format_value(result)

  defp format_value(value) when is_binary(value) do
    if String.length(value) > @tool_output_chars,
      do: String.slice(value, 0, @tool_output_chars) <> "…",
      else: value
  end

  defp format_value(value),
    do: inspect(value, pretty: true, limit: 200, printable_limit: @tool_output_chars)

  defp limit_line(text, max_chars) do
    text = String.replace(text, "\n", "\\n")

    if String.length(text) > max_chars,
      do: String.slice(text, 0, max_chars) <> "…",
      else: text
  end

  defp limit_lines(text, max_lines) do
    {shown, rest} = text |> String.split("\n", trim: false) |> Enum.split(max_lines)

    if rest == [],
      do: Enum.join(shown, "\n"),
      else: Enum.join(shown ++ ["… (#{length(rest)} more lines)"], "\n")
  end
end
