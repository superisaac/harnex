defmodule Harnex.Web.Session do
  @moduledoc "Owns the local web conversation and consumes runtime events."
  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  def state, do: GenServer.call(__MODULE__, :state)
  def prompt(prompt), do: GenServer.call(__MODULE__, {:prompt, prompt})
  def cancel, do: GenServer.call(__MODULE__, :cancel)
  def clear, do: GenServer.call(__MODULE__, :clear)

  @impl true
  def init(opts) do
    {:ok,
     %{
       session: Harnex.TUI.Session.new(run_opts: opts, subscriber: self()),
       workspace: opts[:workspace],
       model: model(opts[:adapter]),
       status: :idle,
       messages: [],
       blocks: [],
       block_seq: 0,
       partial: "",
       thinking: "",
       events: [],
       turns: 0,
       tool_calls: 0,
       usage: %{input: 0, output: 0, cached: 0},
       error: nil
     }}
  end

  @impl true
  def handle_call(:state, _from, state) do
    state = sync_metrics(state)

    public =
      Map.take(state, [
        :workspace,
        :model,
        :status,
        :messages,
        :blocks,
        :partial,
        :thinking,
        :events,
        :turns,
        :tool_calls,
        :usage,
        :error
      ])

    {:reply, Map.put(public, :run_id, state.session.run_id), state}
  end

  def handle_call({:prompt, prompt}, _from, state) do
    cond do
      state.status == :running ->
        {:reply, {:error, :run_in_progress}, state}

      String.trim(prompt) == "" ->
        {:reply, {:error, :empty_prompt}, state}

      true ->
        {session, result} = Harnex.TUI.Session.handle(state.session, {:prompt, prompt})

        if result == :ok do
          state = %{
            state
            | session: session,
              status: :running,
              partial: "",
              thinking: "",
              events: [],
              turns: 0,
              tool_calls: 0,
              error: nil
          }

          state = append_block(state, %{type: :user, content: prompt})

          {:reply, :ok, %{state | messages: state.messages ++ [%{role: :user, content: prompt}]}}
        else
          {:reply, result, state}
        end
    end
  end

  def handle_call(:cancel, _from, state) do
    result = if state.status == :running, do: Harnex.cancel(state.session.run_id), else: :ok
    {:reply, result, state}
  end

  def handle_call(:clear, _from, %{status: :running} = state),
    do: {:reply, {:error, :run_in_progress}, state}

  def handle_call(:clear, _from, state) do
    {:reply, :ok,
     %{
       state
       | session: %{state.session | run_id: nil},
         status: :idle,
         messages: [],
         blocks: [],
         block_seq: 0,
         partial: "",
         thinking: "",
         events: [],
         turns: 0,
         tool_calls: 0,
         usage: %{input: 0, output: 0, cached: 0},
         error: nil
     }}
  end

  @impl true
  def handle_info({:harnex, %{run_id: run_id} = event}, %{session: %{run_id: run_id}} = state) do
    state = consume(event, state)

    events =
      if event.type in [:message_delta, :thinking_delta] do
        state.events
      else
        [Harnex.Events.Event.to_map(event) | state.events] |> Enum.take(100)
      end

    {:noreply, %{state | events: events}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp consume(%{type: :message_delta, payload: %{text: text}}, state),
    do: %{state | partial: state.partial <> text}

  defp consume(%{type: :thinking_delta, payload: %{text: text}}, state),
    do: %{state | thinking: state.thinking <> text}

  defp consume(%{type: :thinking_completed, payload: payload}, state) do
    text = payload[:text] || ""

    if String.trim(text) == "" do
      %{state | thinking: ""}
    else
      state
      |> append_block(%{type: :thinking, content: text})
      |> Map.put(:thinking, "")
    end
  end

  defp consume(%{type: :message_completed, payload: %{text: text}}, state) do
    state = flush_thinking(state)

    state =
      if String.trim(text) == "",
        do: state,
        else: append_block(state, %{type: :assistant, content: text})

    %{
      state
      | partial: "",
        messages: state.messages ++ [%{role: :assistant, content: text}],
        turns: state.turns + 1
    }
  end

  defp consume(%{type: :tool_call_started, payload: payload} = event, state) do
    state = flush_thinking(state)

    block = %{
      type: :tool,
      tool_call_id: event.tool_call_id || payload[:id],
      name: payload[:name] || "tool",
      args: payload[:args],
      status: :running,
      result: nil
    }

    state |> append_block(block) |> Map.update!(:tool_calls, &(&1 + 1))
  end

  defp consume(%{type: :tool_call_completed, payload: payload} = event, state) do
    update_tool_block(state, event.tool_call_id || payload[:id], :ok, payload[:result])
  end

  defp consume(%{type: :tool_call_failed, payload: payload} = event, state) do
    update_tool_block(state, event.tool_call_id || payload[:id], :error, payload[:result])
  end

  defp consume(%{type: :run_completed, payload: payload}, state) do
    usage = normalize_usage(payload[:usage] || payload["usage"])

    state
    |> flush_thinking()
    |> Map.merge(%{status: :completed, usage: add_usage(state.usage, usage)})
  end

  defp consume(%{type: :run_cancelled}, state) do
    state =
      state
      |> flush_thinking()
      |> close_running_tools(:error, "Run cancelled before completion")
      |> append_block(%{type: :notice, content: "Run cancelled"})

    %{state | status: :cancelled}
  end

  defp consume(%{type: :run_failed, payload: payload}, state) do
    message = inspect(payload[:reason])

    state
    |> flush_thinking()
    |> close_running_tools(:error, "Run failed before completion")
    |> append_block(%{type: :error, content: message})
    |> Map.merge(%{status: :failed, error: message})
  end

  defp consume(_event, state), do: state

  defp append_block(state, block) do
    id = state.block_seq + 1
    %{state | blocks: state.blocks ++ [Map.put(block, :id, id)], block_seq: id}
  end

  defp flush_thinking(%{thinking: ""} = state), do: state

  defp flush_thinking(state) do
    state
    |> append_block(%{type: :thinking, content: state.thinking, partial: true})
    |> Map.put(:thinking, "")
  end

  defp close_running_tools(state, status, result) do
    blocks =
      Enum.map(state.blocks, fn
        %{type: :tool, status: :running} = block -> %{block | status: status, result: result}
        block -> block
      end)

    %{state | blocks: blocks}
  end

  defp update_tool_block(state, tool_call_id, status, result) do
    index =
      state.blocks
      |> Enum.with_index()
      |> Enum.filter(fn {block, _index} ->
        block.type == :tool and block[:tool_call_id] == tool_call_id
      end)
      |> List.last()
      |> case do
        nil -> nil
        {_block, index} -> index
      end

    if index do
      block = fn block ->
        block
        |> Map.put(:status, status)
        |> Map.put(:result, format_tool_result(result))
      end

      %{state | blocks: List.update_at(state.blocks, index, block)}
    else
      state
    end
  end

  defp format_tool_result(nil), do: nil

  defp format_tool_result(result),
    do: inspect(result, pretty: true, limit: 200, printable_limit: 20_000)

  defp normalize_usage(nil), do: %{input: 0, output: 0, cached: 0}

  defp normalize_usage(usage) when is_map(usage) do
    details = usage[:prompt_tokens_details] || usage["prompt_tokens_details"] || %{}

    %{
      input: usage_value(usage, [:input_tokens, "input_tokens", :prompt_tokens, "prompt_tokens"]),
      output:
        usage_value(usage, [
          :output_tokens,
          "output_tokens",
          :completion_tokens,
          "completion_tokens"
        ]),
      cached:
        usage_value(details, [:cached_tokens, "cached_tokens"], nil) ||
          usage_value(
            usage,
            [
              :cached_tokens,
              "cached_tokens",
              :cache_read_input_tokens,
              "cache_read_input_tokens"
            ],
            0
          )
    }
  end

  defp normalize_usage(_usage), do: %{input: 0, output: 0, cached: 0}

  defp usage_value(usage, keys, default \\ 0),
    do: Enum.find_value(keys, default, &Map.get(usage, &1))

  defp add_usage(total, current) do
    %{
      input: total.input + current.input,
      output: total.output + current.output,
      cached: total.cached + current.cached
    }
  end

  defp sync_metrics(%{session: %{run_id: nil}} = state), do: state

  defp sync_metrics(state) do
    case Harnex.get_run(state.session.run_id) do
      {:ok, run} -> %{state | turns: run.turns, tool_calls: run.tool_calls}
      _ -> state
    end
  end

  defp model(%{model: model}), do: model
  defp model(_), do: "Custom adapter"
end
